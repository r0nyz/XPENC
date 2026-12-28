import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Outcome of reading a PDF bank statement entirely on-device.
sealed class PdfStatementResult {
  const PdfStatementResult();
}

class PdfStatementRows extends PdfStatementResult {
  const PdfStatementRows(this.rows, {this.detectedClosingBalance});

  /// First row is always a normalized header (`Date`, `Narration`, `Debit`,
  /// `Credit`, `Balance`) so the standard mapping UI handles it cleanly.
  final List<List<String>> rows;
  final String? detectedClosingBalance;
}

class PdfStatementPasswordProtected extends PdfStatementResult {
  const PdfStatementPasswordProtected();
}

class PdfStatementUnreadable extends PdfStatementResult {
  const PdfStatementUnreadable(this.reason);
  final String reason;
}

/// Pure-Dart text-stream extractor for unencrypted bank statement PDFs
/// (supports plain and `FlateDecode` compressed content streams).
/// Password-protected or scanned image-only PDFs return explicit outcomes
/// instead of silently dropping rows.
class PdfStatementReader {
  const PdfStatementReader._();

  static final _encryptRe = RegExp(r'/Encrypt\b');
  static final _streamRe = RegExp(
    r'<<([\s\S]*?)>>\s*stream\r?\n([\s\S]*?)\r?\nendstream',
  );
  static final _textTokenRe = RegExp(
    r'\(([^()\\]*(?:\\.[^()\\]*)*)\)\s*Tj|\[((?:[^\[\]]|\([^()]*\))*)\]\s*TJ|\bT\*|\b(?:Td|TD|Tm)\b',
  );
  static final _parenStringRe = RegExp(r'\(([^()\\]*(?:\\.[^()\\]*)*)\)');

  static final _dateStartRe = RegExp(
    r'^(\d{1,2}[/\-.]\d{1,2}[/\-.]\d{2,4}|\d{4}[/\-.]\d{1,2}[/\-.]\d{1,2}|\d{1,2}[\s\-][A-Za-z]{3}[\s\-]\d{2,4})\s+(.+)$',
  );
  static final _amountTokenRe = RegExp(
    r'-?(?:₹|INR|Rs\.?)?\s*\d{1,3}(?:,\d{2,3})*\.\d{2}(?:\s*(?:CR|DR|Cr|Dr))?',
  );
  static final _closingBalRe = RegExp(
    r'(?:closing\s+balance|end(?:ing)?\s+balance|balance\s+as\s+on)[^0-9\-]{0,20}(-?(?:₹|INR|Rs\.?)?\s*\d{1,3}(?:,\d{2,3})*\.\d{2})',
    caseSensitive: false,
  );

  /// Parses raw PDF bytes into statement rows matching CSV/XLSX shape.
  static PdfStatementResult read(Uint8List bytes) {
    final raw = latin1.decode(bytes, allowInvalid: true);
    if (!raw.contains('%PDF-')) {
      return const PdfStatementUnreadable('That file is not a valid PDF.');
    }
    if (_encryptRe.hasMatch(raw)) {
      return const PdfStatementPasswordProtected();
    }

    final lines = <String>[];
    for (final match in _streamRe.allMatches(raw)) {
      final dict = match.group(1) ?? '';
      final streamStr = match.group(2) ?? '';
      if (streamStr.isEmpty) continue;

      String decoded;
      if (dict.contains('/FlateDecode')) {
        try {
          final compressed = latin1.encode(streamStr);
          final inflated = zlib.decode(compressed);
          decoded = latin1.decode(inflated, allowInvalid: true);
        } catch (_) {
          continue;
        }
      } else {
        decoded = streamStr;
      }

      if (!decoded.contains('BT') &&
          !decoded.contains('Tj') &&
          !decoded.contains('TJ')) {
        continue;
      }
      lines.addAll(_extractLinesFromContentStream(decoded));
    }

    if (lines.isEmpty) {
      return const PdfStatementUnreadable(
        'No selectable text found (this PDF may be scanned or use custom font encoding). Try exporting CSV or XLSX from your bank.',
      );
    }

    String? closingBalance;
    final parsedRows = <List<String>>[
      const ['Date', 'Narration', 'Debit', 'Credit', 'Balance'],
    ];

    for (final line in lines) {
      final normalized = line.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (normalized.isEmpty) continue;

      if (closingBalance == null) {
        final cm = _closingBalRe.firstMatch(normalized);
        if (cm != null) {
          closingBalance = cm.group(1)?.replaceAll(RegExp(r'[^0-9.,\-]'), '');
        }
      }

      final parsed = _parseStatementLine(normalized);
      if (parsed != null) {
        parsedRows.add(parsed);
      }
    }

    if (parsedRows.length < 2) {
      return const PdfStatementUnreadable(
        'Could not detect dated transaction rows in this PDF. Try exporting CSV or XLSX from your bank.',
      );
    }
    return PdfStatementRows(parsedRows, detectedClosingBalance: closingBalance);
  }

  /// Parses one extracted text line starting with a date and ending with 1–3
  /// decimal monetary columns (debit/credit/balance or signed amount).
  static List<String>? _parseStatementLine(String line) {
    final dm = _dateStartRe.firstMatch(line);
    if (dm == null) return null;
    final date = dm.group(1)!.trim();
    final rest = dm.group(2)!.trim();

    final amounts = _amountTokenRe.allMatches(rest).toList();
    if (amounts.isEmpty) return null;

    final firstAmtStart = amounts.first.start;
    var narration = rest.substring(0, firstAmtStart).trim();
    narration = narration.replaceAll(RegExp(r'[-|]+$'), '').trim();

    final values = amounts.map((m) => m.group(0)!.trim()).toList();
    String debit = '';
    String credit = '';
    String balance = '';

    if (values.length >= 3) {
      // Common Indian bank statement shape: Debit, Credit, Balance.
      debit = _cleanNum(values[values.length - 3]);
      credit = _cleanNum(values[values.length - 2]);
      balance = _cleanNum(values[values.length - 1]);
    } else if (values.length == 2) {
      // Common shape: Amount [Cr/Dr], Running Balance.
      final first = values[0];
      final lower = first.toLowerCase();
      final cleaned = _cleanNum(first);
      if (lower.contains('cr') ||
          (!lower.contains('dr') &&
              RegExp(r'\b(credited|refund|salary|deposit|interest|dividend)\b', caseSensitive: false)
                  .hasMatch(narration))) {
        credit = cleaned;
      } else {
        debit = cleaned;
      }
      balance = _cleanNum(values[1]);
    } else {
      final only = values[0];
      final lower = only.toLowerCase();
      final cleaned = _cleanNum(only);
      if (lower.contains('cr') ||
          (only.startsWith('+') && !lower.contains('dr'))) {
        credit = cleaned;
      } else if (cleaned.startsWith('-')) {
        debit = cleaned.substring(1);
      } else {
        debit = cleaned;
      }
    }

    return [date, narration, debit, credit, balance];
  }

  static String _cleanNum(String raw) =>
      raw.replaceAll(RegExp(r'[^0-9.,\-]'), '').trim();

  static List<String> _extractLinesFromContentStream(String stream) {
    final lines = <String>[];
    final current = StringBuffer();

    void flush() {
      final s = current.toString().trim();
      if (s.isNotEmpty) lines.add(s);
      current.clear();
    }

    for (final m in _textTokenRe.allMatches(stream)) {
      final tj = m.group(1);
      final tjArray = m.group(2);
      if (tj != null) {
        current.write(_unescapePdfString(tj));
        current.write(' ');
      } else if (tjArray != null) {
        for (final sm in _parenStringRe.allMatches(tjArray)) {
          current.write(_unescapePdfString(sm.group(1) ?? ''));
        }
        current.write(' ');
      } else {
        flush();
      }
    }
    flush();
    return lines;
  }

  static String _unescapePdfString(String input) => input
      .replaceAll(r'\(', '(')
      .replaceAll(r'\)', ')')
      .replaceAll(r'\\', r'\')
      .replaceAll(r'\n', ' ')
      .replaceAll(r'\r', ' ')
      .replaceAll(r'\t', ' ');
}
