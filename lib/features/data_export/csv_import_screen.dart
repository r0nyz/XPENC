import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/app_icons.dart';
import '../../core/money.dart';
import '../../core/widgets/app_surfaces.dart';
import '../../data/database.dart';
import '../../data/providers.dart';
import '../../data/tables.dart';
import '../message_capture/parser/bank_message.dart';
import '../message_capture/parser/category_guesser.dart';
import 'csv_import.dart';
import 'pdf_statement_reader.dart';
import 'statement_dedup.dart';
import 'xlsx_statement_reader.dart';
import '../../core/widgets/nav_bar_inset.dart';
import '../../core/l10n/l10n.dart';

/// Preset colours assigned round-robin to categories the importer creates
/// on the fly — same palette `CategoriesScreen` offers by hand.
const _presetColors = <int>[
  0xFF16A34A,
  0xFF2563EB,
  0xFFDC2626,
  0xFFA855F7,
  0xFFF97316,
  0xFF0EA5E9,
  0xFF78716C,
  0xFFEC4899,
];

/// Import transactions from a bank-exported CSV statement. See
/// `csv_import.dart` for the parsing/mapping logic this screen is a thin
/// wrapper around, and GitHub #17.
class CsvImportScreen extends ConsumerStatefulWidget {
  const CsvImportScreen({super.key});

  @override
  ConsumerState<CsvImportScreen> createState() => _CsvImportScreenState();
}

class _CsvImportScreenState extends ConsumerState<CsvImportScreen> {
  String? _fileName;
  List<dynamic>? _headers;
  List<List<dynamic>>? _dataRows;

  int? _dateColumn;
  int? _noteColumn;
  int? _categoryColumn;
  bool _twoColumnMode = false;
  int? _amountColumn;
  int? _debitColumn;
  int? _creditColumn;
  CsvDecimalSeparator _decimalSeparator = CsvDecimalSeparator.dot;

  int? _accountId;
  bool _busy = false;
  bool _autoCategorize = true;
  bool _skipDuplicates = true;
  bool _showAllRows = false;
  Set<int> _excludedRows = <int>{};
  final TextEditingController _closingBalanceController =
      TextEditingController();
  _ImportSummary? _summary;

  @override
  void dispose() {
    _closingBalanceController.dispose();
    super.dispose();
  }

  CsvColumnMapping? get _mapping {
    final dateColumn = _dateColumn;
    if (dateColumn == null) return null;
    if (_twoColumnMode) {
      if (_debitColumn == null && _creditColumn == null) return null;
      return CsvColumnMapping(
        dateColumn: dateColumn,
        noteColumn: _noteColumn,
        categoryColumn: _categoryColumn,
        debitColumn: _debitColumn,
        creditColumn: _creditColumn,
        decimalSeparator: _decimalSeparator,
      );
    }
    if (_amountColumn == null) return null;
    return CsvColumnMapping(
      dateColumn: dateColumn,
      noteColumn: _noteColumn,
      categoryColumn: _categoryColumn,
      amountColumn: _amountColumn,
      decimalSeparator: _decimalSeparator,
    );
  }

  /// Re-reads the separator from whichever amount columns are now mapped —
  /// run after any change to them, so pointing at a different column
  /// re-detects instead of keeping a stale guess. GitHub #207.
  void _redetectDecimalSeparator() {
    final mapping = _mapping;
    final rows = _dataRows;
    if (mapping == null || rows == null) return;
    _decimalSeparator = detectDecimalSeparatorForRows(rows, mapping);
  }

  Future<void> _pickFile() async {
    final messenger = ScaffoldMessenger.of(context);
    final FilePickerResult? picked;
    try {
      picked = await FilePicker.platform.pickFiles(
        withData: true,
        type: FileType.custom,
        allowedExtensions: ['csv', 'xlsx', 'xls', 'pdf'],
      );
    } catch (e) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(tr("Couldn't open a file: {0}", [e]))),
        );
      return;
    }
    if (picked == null || picked.files.isEmpty) return;

    final file = picked.files.single;
    final ext = (file.extension ?? '').toLowerCase();
    if (ext == 'xls') {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Tr(
              'Legacy binary .xls is not supported directly — re-save as .xlsx or .csv from Excel/Sheets.',
            ),
          ),
        );
      return;
    }

    Uint8List bytes;
    try {
      if (file.bytes != null) {
        bytes = file.bytes!;
      } else if (file.path != null) {
        bytes = await File(file.path!).readAsBytes();
      } else {
        throw FormatException(tr('empty selection'));
      }
    } catch (_) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Tr("Couldn't read that file.")));
      return;
    }

    List<List<dynamic>> rows;
    String? detectedClosingBalance;
    try {
      if (ext == 'xlsx') {
        rows = XlsxStatementReader.readRows(bytes);
      } else if (ext == 'pdf') {
        final pdfResult = PdfStatementReader.read(bytes);
        switch (pdfResult) {
          case PdfStatementPasswordProtected():
            if (!mounted) return;
            messenger
              ..hideCurrentSnackBar()
              ..showSnackBar(
                const SnackBar(
                  content: Tr(
                    'This PDF is password-protected. Unlock/save an unencrypted copy or export CSV/XLSX from your bank.',
                  ),
                ),
              );
            return;
          case PdfStatementUnreadable(:final reason):
            if (!mounted) return;
            messenger
              ..hideCurrentSnackBar()
              ..showSnackBar(SnackBar(content: Text(reason)));
            return;
          case PdfStatementRows(
            rows: final pdfRows,
            detectedClosingBalance: final pdfClosing,
          ):
            rows = pdfRows;
            detectedClosingBalance = pdfClosing;
        }
      } else {
        final content = utf8.decode(bytes, allowMalformed: true);
        rows = Csv().decode(content);
      }
    } catch (e) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(tr("Couldn't parse that file: {0}", [e]))),
        );
      return;
    }

    if (rows.length < 2) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Tr('That file has no data rows below the header.'),
          ),
        );
      return;
    }

    final headers = rows.first;
    final guess = guessMapping(headers);
    setState(() {
      _fileName = file.name;
      _headers = headers;
      _dataRows = rows.skip(1).toList();
      _summary = null;
      _excludedRows = <int>{};
      _showAllRows = false;
      _dateColumn = guess?.dateColumn;
      _noteColumn = guess?.noteColumn;
      _categoryColumn = guess?.categoryColumn;
      _twoColumnMode = guess?.isTwoColumn ?? false;
      _amountColumn = guess?.amountColumn;
      _debitColumn = guess?.debitColumn;
      _creditColumn = guess?.creditColumn;
      _decimalSeparator = CsvDecimalSeparator.dot;
      _closingBalanceController.text = detectedClosingBalance ?? '';
      _redetectDecimalSeparator();
    });
  }

  String? _effectiveCategoryName(CsvImportRow row) {
    if (row.category != null && row.category!.trim().isNotEmpty) {
      return row.category!.trim();
    }
    if (!_autoCategorize || row.amount == null) return null;
    final dir = row.amount!.isNegative
        ? TxDirection.debit
        : TxDirection.credit;
    return CategoryGuesser.guessCategoryName(
      ParsedMessage(
        amount: row.amount!.abs,
        direction: dir,
        confidence: 80,
        merchant: row.note,
      ),
      rawBody: row.note,
    );
  }

  Future<void> _import({
    required List<CsvImportRow> parsedRows,
    required Map<int, StatementDuplicateMatch> duplicates,
  }) async {
    final mapping = _mapping;
    final accountId = _accountId;
    if (mapping == null || accountId == null) return;

    setState(() => _busy = true);
    final db = ref.read(dbProvider);
    var imported = 0;
    var skippedNoDate = 0;
    var skippedNoAmount = 0;
    var skippedDuplicates = 0;
    var skippedOther = 0;
    var categoriesCreated = 0;

    // Seeded once from the current categories and grown in place as unmapped
    // names turn up, so repeats of the same name within one file share a
    // single new category instead of creating a duplicate per row.
    final categoryIdsByKind = {
      TxType.expense: {
        for (final c in await db.watchCategories(CategoryKind.expense).first)
          c.name.trim().toLowerCase(): c.id,
      },
      TxType.income: {
        for (final c in await db.watchCategories(CategoryKind.income).first)
          c.name.trim().toLowerCase(): c.id,
      },
    };

    for (var i = 0; i < parsedRows.length; i++) {
      final row = parsedRows[i];
      if (_excludedRows.contains(i)) {
        skippedOther++;
        continue;
      }
      if (_skipDuplicates && duplicates.containsKey(i)) {
        skippedDuplicates++;
        continue;
      }
      if (row.date == null) {
        skippedNoDate++;
        continue;
      }
      final amount = row.amount;
      if (amount == null) {
        skippedNoAmount++;
        continue;
      }
      final type = amount.isNegative ? TxType.expense : TxType.income;

      int? categoryId;
      final categoryName = _effectiveCategoryName(row);
      if (categoryName != null) {
        final categoryIds = categoryIdsByKind[type]!;
        final key = categoryName.toLowerCase();
        categoryId = categoryIds[key];
        if (categoryId == null) {
          categoryId = await db.addCategory(
            name: categoryName,
            kind: type == TxType.expense
                ? CategoryKind.expense
                : CategoryKind.income,
            colorValue: _presetColors[categoriesCreated % _presetColors.length],
            iconKey: categoryName == CategoryGuesser.investmentsCategoryName ||
                    categoryName ==
                        CategoryGuesser.investmentReturnsCategoryName
                ? 'stocks'
                : AppIcons.allKeys.first,
          );
          categoryIds[key] = categoryId;
          categoriesCreated++;
        }
      }

      try {
        await db.addTransaction(
          type: type,
          amount: amount.abs,
          accountId: accountId,
          categoryId: categoryId,
          date: row.date!,
          note: row.note,
        );
        imported++;
      } on ArgumentError {
        skippedOther++;
      }
    }

    if (!mounted) return;
    setState(() {
      _busy = false;
      _summary = _ImportSummary(
        imported: imported,
        skippedNoDate: skippedNoDate,
        skippedNoAmount: skippedNoAmount,
        skippedDuplicates: skippedDuplicates,
        skippedOther: skippedOther,
        categoriesCreated: categoriesCreated,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final headers = _headers;
    final summary = _summary;
    final mapping = _mapping;
    final parsedRows = (mapping == null || _dataRows == null)
        ? const <CsvImportRow>[]
        : _dataRows!.map((r) => parseCsvRow(r, mapping)).toList();

    final allTxns =
        ref.watch(allTransactionsProvider).valueOrNull ??
        const <TransactionRow>[];
    final duplicates = (_accountId == null || parsedRows.isEmpty)
        ? const <int, StatementDuplicateMatch>{}
        : findStatementDuplicates(
            rows: parsedRows,
            existing: allTxns,
            accountId: _accountId!,
          );

    final accounts =
        ref.watch(balanceAccountsProvider).valueOrNull ?? const <AccountRow>[];
    final selectedAccount = accounts
        .where((a) => a.id == _accountId)
        .firstOrNull;
    final closingRaw = _closingBalanceController.text.trim();
    final closingMoney = closingRaw.isEmpty
        ? null
        : parseCsvAmount(closingRaw, decimal: _decimalSeparator);

    final selectedValidRows = <CsvImportRow>[];
    for (var i = 0; i < parsedRows.length; i++) {
      if (_excludedRows.contains(i)) continue;
      if (_skipDuplicates && duplicates.containsKey(i)) continue;
      final r = parsedRows[i];
      if (r.date == null || r.amount == null) continue;
      selectedValidRows.add(r);
    }

    final reconciliation = (selectedAccount != null && closingMoney != null)
        ? reconcileClosingBalance(
            currentBalance: selectedAccount.currentBalance,
            selectedRows: selectedValidRows,
            statementClosingBalance: closingMoney,
          )
        : null;

    return Scaffold(
      appBar: AppTopBar(title: const Tr('Import Bank Statement')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 32).plusNavBar(context),
        children: [
          if (summary != null)
            _SummaryCard(summary: summary, fileName: _fileName!)
          else if (headers == null)
            _PickFileCard(busy: _busy, onPick: _pickFile)
          else
            _MappingForm(
              fileName: _fileName!,
              headers: headers,
              rowCount: _dataRows!.length,
              selectedCount: selectedValidRows.length,
              dateColumn: _dateColumn,
              noteColumn: _noteColumn,
              categoryColumn: _categoryColumn,
              twoColumnMode: _twoColumnMode,
              amountColumn: _amountColumn,
              debitColumn: _debitColumn,
              creditColumn: _creditColumn,
              decimalSeparator: _decimalSeparator,
              accountId: _accountId,
              busy: _busy,
              canImport:
                  mapping != null &&
                  _accountId != null &&
                  selectedValidRows.isNotEmpty,
              autoCategorize: _autoCategorize,
              skipDuplicates: _skipDuplicates,
              showAllRows: _showAllRows,
              parsedRows: parsedRows,
              duplicates: duplicates,
              excludedRows: _excludedRows,
              guessedCategoryFor: _effectiveCategoryName,
              closingBalanceController: _closingBalanceController,
              reconciliation: reconciliation,
              onDateColumnChanged: (v) => setState(() => _dateColumn = v),
              onNoteColumnChanged: (v) => setState(() => _noteColumn = v),
              onCategoryColumnChanged: (v) =>
                  setState(() => _categoryColumn = v),
              onTwoColumnModeChanged: (v) => setState(() {
                _twoColumnMode = v;
                _redetectDecimalSeparator();
              }),
              onAmountColumnChanged: (v) => setState(() {
                _amountColumn = v;
                _redetectDecimalSeparator();
              }),
              onDebitColumnChanged: (v) => setState(() {
                _debitColumn = v;
                _redetectDecimalSeparator();
              }),
              onCreditColumnChanged: (v) => setState(() {
                _creditColumn = v;
                _redetectDecimalSeparator();
              }),
              onDecimalSeparatorChanged: (v) =>
                  setState(() => _decimalSeparator = v),
              onAccountChanged: (v) => setState(() => _accountId = v),
              onAutoCategorizeChanged: (v) =>
                  setState(() => _autoCategorize = v),
              onSkipDuplicatesChanged: (v) =>
                  setState(() => _skipDuplicates = v),
              onShowAllRowsChanged: (v) => setState(() => _showAllRows = v),
              onToggleRow: (index, included) => setState(() {
                if (included) {
                  _excludedRows.remove(index);
                } else {
                  _excludedRows.add(index);
                }
              }),
              onClosingBalanceChanged: (_) => setState(() {}),
              onImport: () => _import(
                parsedRows: parsedRows,
                duplicates: duplicates,
              ),
              onPickDifferentFile: _pickFile,
            ),
        ],
      ),
    );
  }
}

class _ImportSummary {
  const _ImportSummary({
    required this.imported,
    required this.skippedNoDate,
    required this.skippedNoAmount,
    required this.skippedDuplicates,
    required this.skippedOther,
    required this.categoriesCreated,
  });

  final int imported;
  final int skippedNoDate;
  final int skippedNoAmount;
  final int skippedDuplicates;
  final int skippedOther;
  final int categoriesCreated;

  int get skipped =>
      skippedNoDate + skippedNoAmount + skippedDuplicates + skippedOther;
}

class _PickFileCard extends StatelessWidget {
  const _PickFileCard({required this.busy, required this.onPick});

  final bool busy;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppIcon(
              Icons.table_chart_outlined,
              size: 40,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Tr(
              'Pick a bank-exported .csv, .xlsx, or unencrypted .pdf statement. '
              'Most banks\' formats are detected automatically — you can check '
              'duplicates, categories, and the closing balance before importing.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: busy ? null : onPick,
              icon: const AppIcon(Icons.file_open_outlined),
              label: const Tr('Choose statement file'),
            ),
          ],
        ),
      ),
    );
  }
}

class _MappingForm extends StatelessWidget {
  const _MappingForm({
    required this.fileName,
    required this.headers,
    required this.rowCount,
    required this.selectedCount,
    required this.dateColumn,
    required this.noteColumn,
    required this.categoryColumn,
    required this.twoColumnMode,
    required this.amountColumn,
    required this.debitColumn,
    required this.creditColumn,
    required this.decimalSeparator,
    required this.accountId,
    required this.busy,
    required this.canImport,
    required this.autoCategorize,
    required this.skipDuplicates,
    required this.showAllRows,
    required this.parsedRows,
    required this.duplicates,
    required this.excludedRows,
    required this.guessedCategoryFor,
    required this.closingBalanceController,
    required this.reconciliation,
    required this.onDateColumnChanged,
    required this.onNoteColumnChanged,
    required this.onCategoryColumnChanged,
    required this.onTwoColumnModeChanged,
    required this.onAmountColumnChanged,
    required this.onDebitColumnChanged,
    required this.onCreditColumnChanged,
    required this.onDecimalSeparatorChanged,
    required this.onAccountChanged,
    required this.onAutoCategorizeChanged,
    required this.onSkipDuplicatesChanged,
    required this.onShowAllRowsChanged,
    required this.onToggleRow,
    required this.onClosingBalanceChanged,
    required this.onImport,
    required this.onPickDifferentFile,
  });

  final String fileName;
  final List<dynamic> headers;
  final int rowCount;
  final int selectedCount;
  final int? dateColumn;
  final int? noteColumn;
  final int? categoryColumn;
  final bool twoColumnMode;
  final int? amountColumn;
  final int? debitColumn;
  final int? creditColumn;
  final CsvDecimalSeparator decimalSeparator;
  final int? accountId;
  final bool busy;
  final bool canImport;
  final bool autoCategorize;
  final bool skipDuplicates;
  final bool showAllRows;
  final List<CsvImportRow> parsedRows;
  final Map<int, StatementDuplicateMatch> duplicates;
  final Set<int> excludedRows;
  final String? Function(CsvImportRow row) guessedCategoryFor;
  final TextEditingController closingBalanceController;
  final BalanceReconciliation? reconciliation;
  final ValueChanged<int?> onDateColumnChanged;
  final ValueChanged<int?> onNoteColumnChanged;
  final ValueChanged<int?> onCategoryColumnChanged;
  final ValueChanged<bool> onTwoColumnModeChanged;
  final ValueChanged<int?> onAmountColumnChanged;
  final ValueChanged<int?> onDebitColumnChanged;
  final ValueChanged<int?> onCreditColumnChanged;
  final ValueChanged<CsvDecimalSeparator> onDecimalSeparatorChanged;
  final ValueChanged<int?> onAccountChanged;
  final ValueChanged<bool> onAutoCategorizeChanged;
  final ValueChanged<bool> onSkipDuplicatesChanged;
  final ValueChanged<bool> onShowAllRowsChanged;
  final void Function(int index, bool included) onToggleRow;
  final ValueChanged<String> onClosingBalanceChanged;
  final VoidCallback onImport;
  final VoidCallback onPickDifferentFile;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Consumer(
      builder: (context, ref, _) {
        // Every imported row is money in or out — a goal only joins in with
        // its "Show in Money in / out" on (GitHub #173).
        final moneyInOutGoals = ref.watch(moneyInOutGoalIdsProvider);
        final accounts =
            (ref.watch(balanceAccountsProvider).valueOrNull ?? const [])
                .where(
                  (a) =>
                      a.type != AccountType.goal ||
                      moneyInOutGoals.contains(a.id),
                )
                .toList();

        final visibleCount = showAllRows
            ? parsedRows.length
            : (parsedRows.length > 20 ? 20 : parsedRows.length);

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('{0} · {1} rows', [fileName, rowCount]),
                    style: theme.textTheme.titleSmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton(
                  onPressed: busy ? null : onPickDifferentFile,
                  child: const Tr('Change file'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<int>(
              initialValue: accountId,
              decoration: InputDecoration(labelText: tr('Import into account')),
              items: [
                for (final a in accounts)
                  DropdownMenuItem(value: a.id, child: Text(a.name)),
              ],
              onChanged: busy ? null : onAccountChanged,
            ),
            const SizedBox(height: 16),
            AppCard(
              margin: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  SwitchListTile(
                    value: autoCategorize,
                    onChanged: busy ? null : onAutoCategorizeChanged,
                    title: const Tr('Auto-categorize transactions'),
                    subtitle: Tr(
                      'Matches narration keywords (including SIPs & investments).',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const Divider(height: 1),
                  SwitchListTile(
                    value: skipDuplicates,
                    onChanged: busy ? null : onSkipDuplicatesChanged,
                    title: Text(
                      duplicates.isEmpty
                          ? tr('Skip likely duplicates')
                          : tr('Skip {0} likely duplicate(s)', [
                              duplicates.length,
                            ]),
                    ),
                    subtitle: Tr(
                      'Matches amount, date (±2 days), and UTR/narration against this account.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: closingBalanceController,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              decoration: InputDecoration(
                labelText: tr('Statement closing balance (optional check)'),
                hintText: tr('e.g. 42,580.50'),
              ),
              onChanged: onClosingBalanceChanged,
            ),
            if (reconciliation != null) ...[
              const SizedBox(height: 8),
              AppCard(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      AppIcon(
                        reconciliation!.isReconciled
                            ? Icons.verified_outlined
                            : Icons.balance_outlined,
                        color: reconciliation!.isReconciled
                            ? const Color(0xFF16A34A)
                            : cs.error,
                        size: 20,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          reconciliation!.isReconciled
                              ? tr(
                                  'Reconciled! Projected balance matches {0}.',
                                  [
                                    MoneyFormat.symbol(
                                      reconciliation!.projectedBalance,
                                    ),
                                  ],
                                )
                              : tr(
                                  'Projected: {0} · Difference: {1}',
                                  [
                                    MoneyFormat.symbol(
                                      reconciliation!.projectedBalance,
                                    ),
                                    MoneyFormat.symbol(
                                      reconciliation!.difference,
                                    ),
                                  ],
                                ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: reconciliation!.isReconciled
                                ? const Color(0xFF16A34A)
                                : cs.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 20),
            Tr('Columns', style: theme.textTheme.labelLarge),
            const SizedBox(height: 8),
            _ColumnDropdown(
              label: tr('Date'),
              headers: headers,
              value: dateColumn,
              allowNone: false,
              onChanged: busy ? null : onDateColumnChanged,
            ),
            const SizedBox(height: 12),
            _ColumnDropdown(
              label: tr('Note / description (optional)'),
              headers: headers,
              value: noteColumn,
              allowNone: true,
              onChanged: busy ? null : onNoteColumnChanged,
            ),
            const SizedBox(height: 12),
            _ColumnDropdown(
              label: tr('Category (optional)'),
              headers: headers,
              value: categoryColumn,
              allowNone: true,
              onChanged: busy ? null : onCategoryColumnChanged,
            ),
            const SizedBox(height: 4),
            Tr(
              "Matched against your existing categories by name — anything "
              "that doesn't match is created automatically.",
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: false, label: Tr('Signed amount')),
                ButtonSegment(value: true, label: Tr('Debit & credit')),
              ],
              selected: {twoColumnMode},
              showSelectedIcon: false,
              onSelectionChanged: busy
                  ? null
                  : (s) => onTwoColumnModeChanged(s.first),
            ),
            const SizedBox(height: 12),
            if (twoColumnMode) ...[
              _ColumnDropdown(
                label: tr('Debit / withdrawal'),
                headers: headers,
                value: debitColumn,
                allowNone: true,
                onChanged: busy ? null : onDebitColumnChanged,
              ),
              const SizedBox(height: 12),
              _ColumnDropdown(
                label: tr('Credit / deposit'),
                headers: headers,
                value: creditColumn,
                allowNone: true,
                onChanged: busy ? null : onCreditColumnChanged,
              ),
            ] else
              _ColumnDropdown(
                label: tr('Amount (negative = money out, positive = money in)'),
                headers: headers,
                value: amountColumn,
                allowNone: false,
                onChanged: busy ? null : onAmountColumnChanged,
              ),
            const SizedBox(height: 16),
            Tr('Amounts are written as', style: theme.textTheme.labelLarge),
            const SizedBox(height: 8),
            SegmentedButton<CsvDecimalSeparator>(
              segments: const [
                ButtonSegment(
                  value: CsvDecimalSeparator.dot,
                  label: Text('1,234.56'),
                ),
                ButtonSegment(
                  value: CsvDecimalSeparator.comma,
                  label: Text('1.234,56'),
                ),
              ],
              selected: {decimalSeparator},
              showSelectedIcon: false,
              onSelectionChanged: busy
                  ? null
                  : (s) => onDecimalSeparatorChanged(s.first),
            ),
            const SizedBox(height: 4),
            Tr(
              'Picked from the file. Check the preview below: if an amount '
              'looks 100 times too big, switch this.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            if (parsedRows.isNotEmpty) ...[
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Preview ({0} selected)', [selectedCount]),
                      style: theme.textTheme.labelLarge,
                    ),
                  ),
                  if (parsedRows.length > 20)
                    TextButton(
                      onPressed: () => onShowAllRowsChanged(!showAllRows),
                      child: Text(
                        showAllRows
                            ? tr('Show first 20')
                            : tr('Show all ({0})', [parsedRows.length]),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              AppCard(
                child: Column(
                  children: [
                    for (var i = 0; i < visibleCount; i++) ...[
                      if (i > 0) const Divider(height: 1),
                      _PreviewRow(
                        row: parsedRows[i],
                        categoryLabel: guessedCategoryFor(parsedRows[i]),
                        duplicate: duplicates[i],
                        included:
                            !excludedRows.contains(i) &&
                            !(skipDuplicates && duplicates.containsKey(i)),
                        onToggle: busy ? null : (v) => onToggleRow(i, v),
                      ),
                    ],
                  ],
                ),
              ),
            ],
            const SizedBox(height: 24),
            FilledButton(
              onPressed: busy || !canImport ? null : onImport,
              child: busy
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(tr('Import {0} rows', [selectedCount])),
            ),
          ],
        );
      },
    );
  }
}

class _ColumnDropdown extends StatelessWidget {
  const _ColumnDropdown({
    required this.label,
    required this.headers,
    required this.value,
    required this.allowNone,
    required this.onChanged,
  });

  final String label;
  final List<dynamic> headers;
  final int? value;
  final bool allowNone;
  final ValueChanged<int?>? onChanged;

  @override
  Widget build(BuildContext context) {
    return DropdownButtonFormField<int?>(
      initialValue: value,
      decoration: InputDecoration(labelText: label),
      items: [
        if (allowNone) const DropdownMenuItem(value: null, child: Tr('None')),
        for (var i = 0; i < headers.length; i++)
          DropdownMenuItem(value: i, child: Text('${headers[i]}')),
      ],
      onChanged: onChanged,
    );
  }
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({
    required this.row,
    required this.included,
    this.categoryLabel,
    this.duplicate,
    this.onToggle,
  });

  final CsvImportRow row;
  final bool included;
  final String? categoryLabel;
  final StatementDuplicateMatch? duplicate;
  final ValueChanged<bool>? onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final ok = row.date != null && row.amount != null;
    final subtitle = [
      if (row.note != null) row.note!,
      if (categoryLabel != null) '#$categoryLabel',
      if (duplicate != null) 'Duplicate? (${duplicate!.reason})',
    ].join(' · ');
    return AppListTile(
      dense: true,
      leading: Checkbox(
        value: included && ok,
        onChanged: (!ok || onToggle == null)
            ? null
            : (v) => onToggle!(v ?? false),
      ),
      title: Text(
        row.date == null
            ? tr('Unrecognised date')
            : row.date!.toIso8601String().split('T').first,
        style: TextStyle(
          decoration: (!included && ok) ? TextDecoration.lineThrough : null,
        ),
      ),
      subtitle: subtitle.isEmpty
          ? null
          : Text(
              subtitle,
              style: duplicate != null
                  ? TextStyle(color: theme.colorScheme.tertiary)
                  : null,
            ),
      trailing: Text(
        row.amount == null ? '—' : MoneyFormat.symbol(row.amount!),
        style: TextStyle(
          color: row.amount == null
              ? theme.colorScheme.error
              : (row.amount!.isNegative
                    ? theme.colorScheme.error
                    : theme.colorScheme.primary),
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.summary, required this.fileName});

  final _ImportSummary summary;
  final String fileName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AppCard(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppIcon(
              Icons.check_circle_outline,
              size: 40,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text(
              tr(
                '{0} transaction'
                '{1} imported from {2}',
                [summary.imported, summary.imported == 1 ? '' : 's', fileName],
              ),
              style: theme.textTheme.titleMedium,
            ),
            if (summary.categoriesCreated > 0) ...[
              const SizedBox(height: 8),
              Text(
                tr(
                  '{0} new categor'
                  '{1} created automatically.',
                  [
                    summary.categoriesCreated,
                    summary.categoriesCreated == 1 ? 'y' : 'ies',
                  ],
                ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            if (summary.skipped > 0) ...[
              const SizedBox(height: 8),
              Text(
                '${[
                  summary.skipped == 1 ? tr('1 row skipped') : tr('{0} rows skipped', [summary.skipped]),
                  if (summary.skippedDuplicates > 0) tr('{0} duplicate(s)', [summary.skippedDuplicates]),
                  if (summary.skippedNoDate > 0) tr('{0} with no readable date', [summary.skippedNoDate]),
                  if (summary.skippedNoAmount > 0) tr('{0} with no readable amount', [summary.skippedNoAmount]),
                  if (summary.skippedOther > 0) tr('{0} excluded/rejected', [summary.skippedOther]),
                ].join(' — ')}.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Tr('Done'),
            ),
          ],
        ),
      ),
    );
  }
}
