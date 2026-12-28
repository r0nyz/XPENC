import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xpenc/core/money.dart';
import 'package:xpenc/data/database.dart';
import 'package:xpenc/data/tables.dart';
import 'package:xpenc/features/data_export/csv_import.dart';
import 'package:xpenc/features/data_export/pdf_statement_reader.dart';
import 'package:xpenc/features/data_export/statement_dedup.dart';
import 'package:xpenc/features/data_export/xlsx_statement_reader.dart';

TransactionRow _tx({
  required int id,
  required int accountId,
  required TxType type,
  required int paise,
  required DateTime date,
  String? note,
  String? payee,
}) => TransactionRow(
  id: id,
  type: type,
  amount: Money(paise),
  accountId: accountId,
  date: date,
  note: note,
  payee: payee,
  createdAt: date,
  updatedAt: date,
  needsAmountReview: false,
  isNct: false,
);

Uint8List _storedZip(Map<String, List<int>> files) {
  final out = BytesBuilder();
  final central = BytesBuilder();
  var offset = 0;

  void writeU16(BytesBuilder b, int v) =>
      b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void writeU32(BytesBuilder b, int v) => b.add([
    v & 0xFF,
    (v >> 8) & 0xFF,
    (v >> 16) & 0xFF,
    (v >> 24) & 0xFF,
  ]);

  for (final entry in files.entries) {
    final nameBytes = utf8.encode(entry.key);
    final body = entry.value;

    writeU32(out, 0x04034b50);
    writeU16(out, 20);
    writeU16(out, 0);
    writeU16(out, 0); // stored
    writeU16(out, 0);
    writeU16(out, 0);
    writeU32(out, 0);
    writeU32(out, body.length);
    writeU32(out, body.length);
    writeU16(out, nameBytes.length);
    writeU16(out, 0);
    out.add(nameBytes);
    out.add(body);

    writeU32(central, 0x02014b50);
    writeU16(central, 20);
    writeU16(central, 20);
    writeU16(central, 0);
    writeU16(central, 0);
    writeU16(central, 0);
    writeU16(central, 0);
    writeU32(central, 0);
    writeU32(central, body.length);
    writeU32(central, body.length);
    writeU16(central, nameBytes.length);
    writeU16(central, 0);
    writeU16(central, 0);
    writeU16(central, 0);
    writeU16(central, 0);
    writeU32(central, 0);
    writeU32(central, offset);
    central.add(nameBytes);

    offset += 30 + nameBytes.length + body.length;
  }

  final cdBytes = central.toBytes();
  out.add(cdBytes);
  writeU32(out, 0x06054b50);
  writeU16(out, 0);
  writeU16(out, 0);
  writeU16(out, files.length);
  writeU16(out, files.length);
  writeU32(out, cdBytes.length);
  writeU32(out, offset);
  writeU16(out, 0);
  return out.toBytes();
}

void main() {
  group('statement_dedup', () {
    test('detects duplicates by ref/amount/date without collapsing twins', () {
      final d = DateTime(2026, 12, 10, 12);
      final existing = [
        _tx(
          id: 1,
          accountId: 1,
          type: TxType.expense,
          paise: 50000,
          date: d,
          note: 'UPI/Swiggy UTR 123456789012',
          payee: 'Swiggy',
        ),
        _tx(
          id: 2,
          accountId: 1,
          type: TxType.expense,
          paise: 5000,
          date: d,
          note: 'Tea',
        ),
      ];
      final rows = [
        CsvImportRow(
          date: d.add(const Duration(days: 1)),
          amount: const Money(-50000),
          note: 'UPI-SWIGGY-123456789012',
        ),
        CsvImportRow(date: d, amount: const Money(-5000), note: 'Chai'),
        CsvImportRow(date: d, amount: const Money(-5000), note: 'Chai 2'),
      ];

      final dups = findStatementDuplicates(
        rows: rows,
        existing: existing,
        accountId: 1,
      );
      expect(dups.containsKey(0), isTrue);
      expect(dups[0]!.score, 100);
      // Only one of the two identical ₹50 rows should match existing tx #2.
      expect(dups.containsKey(1), isTrue);
      expect(dups.containsKey(2), isFalse);
    });

    test('reconciles projected closing balance', () {
      final r = reconcileClosingBalance(
        currentBalance: const Money(100000),
        selectedRows: const [
          CsvImportRow(amount: Money(-25000)),
          CsvImportRow(amount: Money(50000)),
        ],
        statementClosingBalance: const Money(125000),
      );
      expect(r.isReconciled, isTrue);
      expect(r.difference, const Money.zero());
    });
  });

  group('XlsxStatementReader', () {
    test('reads shared strings and numeric cells from stored xlsx zip', () {
      final bytes = _storedZip({
        'xl/sharedStrings.xml': utf8.encode(
          '<sst><si><t>Date</t></si><si><t>Narration</t></si>'
          '<si><t>Debit</t></si><si><t>10/12/2026</t></si>'
          '<si><t>Groww SIP</t></si></sst>',
        ),
        'xl/worksheets/sheet1.xml': utf8.encode(
          '<worksheet><sheetData>'
          '<row><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c></row>'
          '<row><c r="A2" t="s"><v>3</v></c><c r="B2" t="s"><v>4</v></c><c r="C2"><v>5000.00</v></c></row>'
          '</sheetData></worksheet>',
        ),
      });

      final rows = XlsxStatementReader.readRows(bytes);
      expect(rows.length, 2);
      expect(rows[0], ['Date', 'Narration', 'Debit']);
      expect(rows[1], ['10/12/2026', 'Groww SIP', '5000.00']);
    });
  });

  group('PdfStatementReader', () {
    test('detects password-protected PDFs', () {
      final bytes = latin1.encode('%PDF-1.7\n<< /Encrypt 1 0 R >>\n%%EOF');
      expect(
        PdfStatementReader.read(Uint8List.fromList(bytes)),
        isA<PdfStatementPasswordProtected>(),
      );
    });

    test('extracts dated debit/credit rows and closing balance', () {
      const content =
          'BT\n'
          '(10/12/2026 Groww SIP 5,000.00 0.00 45,000.00) Tj T*\n'
          '(Closing Balance: 45,000.00) Tj\n'
          'ET';
      final pdf =
          '%PDF-1.4\n1 0 obj\n<< /Length ${content.length} >>\nstream\n'
          '$content\nendstream\nendobj\n%%EOF';
      final result = PdfStatementReader.read(
        Uint8List.fromList(latin1.encode(pdf)),
      );
      expect(result, isA<PdfStatementRows>());
      final rows = result as PdfStatementRows;
      expect(rows.rows.length, 2);
      expect(rows.rows[1][0], '10/12/2026');
      expect(rows.rows[1][2], '5,000.00');
      expect(rows.detectedClosingBalance, '45,000.00');
    });
  });
}
