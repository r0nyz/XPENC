import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Pure-Dart `.xlsx` (Office Open XML) reader with zero external dependencies.
/// Reads ZIP entries via `dart:io`'s `ZLibCodec(raw: true)` and extracts the
/// first worksheet as a matrix of cell strings matching `Csv().decode` shape.
class XlsxStatementReader {
  const XlsxStatementReader._();

  /// Parses raw `.xlsx` bytes into rows of strings.
  /// Throws [FormatException] when the bytes are not a readable `.xlsx` zip.
  static List<List<String>> readRows(Uint8List bytes) {
    final entries = _readZipEntries(bytes);
    if (entries.isEmpty) {
      throw const FormatException('Not a valid .xlsx archive.');
    }

    final sharedStrings = _parseSharedStrings(entries['xl/sharedStrings.xml']);
    final sheetKey = _firstWorksheetPath(entries);
    if (sheetKey == null) {
      throw const FormatException('No worksheet found in this .xlsx file.');
    }
    final sheetBytes = entries[sheetKey]!;
    final xml = utf8.decode(sheetBytes, allowMalformed: true);
    return _parseSheetXml(xml, sharedStrings);
  }

  static String? _firstWorksheetPath(Map<String, Uint8List> entries) {
    for (final preferred in [
      'xl/worksheets/sheet1.xml',
      'xl/worksheets/sheet.xml',
    ]) {
      if (entries.containsKey(preferred)) return preferred;
    }
    final keys =
        entries.keys
            .where(
              (k) =>
                  k.startsWith('xl/worksheets/') &&
                  k.toLowerCase().endsWith('.xml'),
            )
            .toList()
          ..sort();
    return keys.isEmpty ? null : keys.first;
  }

  /// Minimal central-directory ZIP reader supporting Stored (0) and Deflate (8).
  static Map<String, Uint8List> _readZipEntries(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    final eocdOffset = _findEocdOffset(bytes);
    if (eocdOffset < 0) return const {};

    final totalEntries = data.getUint16(eocdOffset + 10, Endian.little);
    var cdOffset = data.getUint32(eocdOffset + 16, Endian.little);
    final out = <String, Uint8List>{};
    final rawDeflate = ZLibCodec(raw: true);

    for (var i = 0; i < totalEntries; i++) {
      if (cdOffset + 46 > bytes.length) break;
      final sig = data.getUint32(cdOffset, Endian.little);
      if (sig != 0x02014b50) break;

      final method = data.getUint16(cdOffset + 10, Endian.little);
      final compressedSize = data.getUint32(cdOffset + 20, Endian.little);
      final nameLen = data.getUint16(cdOffset + 28, Endian.little);
      final extraLen = data.getUint16(cdOffset + 30, Endian.little);
      final commentLen = data.getUint16(cdOffset + 32, Endian.little);
      final localHeaderOffset = data.getUint32(cdOffset + 42, Endian.little);

      final nameStart = cdOffset + 46;
      final nameEnd = nameStart + nameLen;
      if (nameEnd > bytes.length) break;
      final name = utf8.decode(bytes.sublist(nameStart, nameEnd));
      cdOffset = nameEnd + extraLen + commentLen;

      // Only decompress the XML parts needed for statement extraction.
      final needed =
          name == 'xl/sharedStrings.xml' ||
          (name.startsWith('xl/worksheets/') &&
              name.toLowerCase().endsWith('.xml'));
      if (!needed) continue;

      if (localHeaderOffset + 30 > bytes.length) continue;
      if (data.getUint32(localHeaderOffset, Endian.little) != 0x04034b50) {
        continue;
      }
      final lhNameLen = data.getUint16(localHeaderOffset + 26, Endian.little);
      final lhExtraLen = data.getUint16(localHeaderOffset + 28, Endian.little);
      final dataStart = localHeaderOffset + 30 + lhNameLen + lhExtraLen;
      final dataEnd = dataStart + compressedSize;
      if (dataEnd > bytes.length) continue;

      final slice = bytes.sublist(dataStart, dataEnd);
      if (method == 0) {
        out[name] = slice;
      } else if (method == 8) {
        out[name] = Uint8List.fromList(rawDeflate.decode(slice));
      }
    }
    return out;
  }

  static int _findEocdOffset(Uint8List bytes) {
    final minOffset = bytes.length > 65557 ? bytes.length - 65557 : 0;
    for (var i = bytes.length - 22; i >= minOffset; i--) {
      if (bytes[i] == 0x50 &&
          bytes[i + 1] == 0x4b &&
          bytes[i + 2] == 0x05 &&
          bytes[i + 3] == 0x06) {
        return i;
      }
    }
    return -1;
  }

  static final _siRe = RegExp(r'<si\b[^>]*>([\s\S]*?)</si>');
  static final _tRe = RegExp(r'<t\b[^>]*>([\s\S]*?)</t>');
  static final _rowRe = RegExp(r'<row\b[^>]*>([\s\S]*?)</row>');
  static final _cellRe = RegExp(
    r'<c\b([^>]*?)(?:/>|>([\s\S]*?)</c>)',
  );
  static final _attrR = RegExp(r'\br="([A-Z]+)\d+"');
  static final _attrT = RegExp(r'\bt="([^"]+)"');
  static final _vRe = RegExp(r'<v\b[^>]*>([\s\S]*?)</v>');

  static List<String> _parseSharedStrings(Uint8List? bytes) {
    if (bytes == null) return const [];
    final xml = utf8.decode(bytes, allowMalformed: true);
    final result = <String>[];
    for (final m in _siRe.allMatches(xml)) {
      final body = m.group(1) ?? '';
      final buffer = StringBuffer();
      for (final t in _tRe.allMatches(body)) {
        buffer.write(_unescapeXml(t.group(1) ?? ''));
      }
      result.add(buffer.toString());
    }
    return result;
  }

  static List<List<String>> _parseSheetXml(
    String xml,
    List<String> sharedStrings,
  ) {
    final rows = <List<String>>[];
    for (final rm in _rowRe.allMatches(xml)) {
      final rowXml = rm.group(1) ?? '';
      final rowCells = <int, String>{};
      var maxCol = -1;
      var fallbackCol = 0;

      for (final cm in _cellRe.allMatches(rowXml)) {
        final attrs = cm.group(1) ?? '';
        final body = cm.group(2) ?? '';
        final ref = _attrR.firstMatch(attrs)?.group(1);
        final colIndex = ref != null ? _columnLettersToIndex(ref) : fallbackCol;
        fallbackCol = colIndex + 1;
        if (colIndex > maxCol) maxCol = colIndex;

        final type = _attrT.firstMatch(attrs)?.group(1);
        String value;
        if (type == 'inlineStr') {
          final buf = StringBuffer();
          for (final t in _tRe.allMatches(body)) {
            buf.write(_unescapeXml(t.group(1) ?? ''));
          }
          value = buf.toString();
        } else {
          final rawVal = _unescapeXml(_vRe.firstMatch(body)?.group(1) ?? '');
          if (type == 's') {
            final idx = int.tryParse(rawVal);
            value = (idx != null && idx >= 0 && idx < sharedStrings.length)
                ? sharedStrings[idx]
                : '';
          } else {
            value = _maybeExcelSerialDate(rawVal);
          }
        }
        rowCells[colIndex] = value.trim();
      }

      if (maxCol < 0) continue;
      final dense = List<String>.generate(
        maxCol + 1,
        (i) => rowCells[i] ?? '',
      );
      if (dense.any((c) => c.isNotEmpty)) {
        rows.add(dense);
      }
    }
    return rows;
  }

  /// Excel stores dates as days since 1899-12-30; leave regular amounts alone.
  static String _maybeExcelSerialDate(String raw) => raw;

  static int _columnLettersToIndex(String letters) {
    var index = 0;
    for (var i = 0; i < letters.length; i++) {
      index = index * 26 + (letters.codeUnitAt(i) - 64);
    }
    return index - 1;
  }

  static String _unescapeXml(String input) => input
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}
