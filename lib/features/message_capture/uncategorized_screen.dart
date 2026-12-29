import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../core/l10n/l10n.dart';
import '../../core/money.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/app_surfaces.dart';
import '../../core/widgets/nav_bar_inset.dart';
import '../../data/database.dart';
import '../../data/providers.dart';
import '../../data/tables.dart';
import 'merchant_alias_store.dart';
import 'uncategorized_service.dart';

enum _DirectionFilter { all, moneyOut, moneyIn }

/// Grouped hub for transactions sitting in `Uncategorized` /
/// `Uncategorized Income` (or without a category). Lets the user categorize a
/// whole merchant bucket at once, remember the rule, and retroactively update
/// matching past uncategorized entries and open pending SMS cards.
class UncategorizedScreen extends ConsumerStatefulWidget {
  const UncategorizedScreen({super.key});

  @override
  ConsumerState<UncategorizedScreen> createState() =>
      _UncategorizedScreenState();
}

class _UncategorizedScreenState extends ConsumerState<UncategorizedScreen> {
  _DirectionFilter _filter = _DirectionFilter.all;
  bool _rescanning = false;

  Future<void> _rescan() async {
    if (_rescanning) return;
    setState(() => _rescanning = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final db = ref.read(dbProvider);
      final updated = await UncategorizedService.rescanUncategorized(db);
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            updated == 0
                ? tr('No new matches found in Uncategorized')
                : tr('Auto-categorized {0} entries', [updated]),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _rescanning = false);
    }
  }

  void _openGroupSheet(UncategorizedGroup group) {
    showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useRootNavigator: true,
      builder: (_) => _GroupCategorySheet(group: group),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final txnsAsync = ref.watch(allTransactionsProvider);
    final expenseCats =
        ref.watch(categoriesProvider(CategoryKind.expense)).valueOrNull ??
        const <CategoryRow>[];
    final incomeCats =
        ref.watch(categoriesProvider(CategoryKind.income)).valueOrNull ??
        const <CategoryRow>[];
    final aliases =
        ref.watch(merchantAliasesProvider).valueOrNull ??
        const <String, String>{};

    return Scaffold(
      appBar: AppTopBar(
        title: Tr('Uncategorized'),
        actions: [
          IconButton(
            tooltip: tr('Re-scan with rules & keywords'),
            onPressed: _rescanning ? null : _rescan,
            icon: _rescanning
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const AppIcon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: txnsAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              "Couldn't load transactions.\n$e",
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(color: cs.error),
            ),
          ),
        ),
        data: (txns) {
          final uncatIds = UncategorizedService.uncategorizedCategoryIds([
            ...expenseCats,
            ...incomeCats,
          ]);
          final allGroups = UncategorizedService.groupTransactions(
            txns,
            uncategorizedCatIds: uncatIds,
            customAliases: aliases,
          );
          final groups = switch (_filter) {
            _DirectionFilter.all => allGroups,
            _DirectionFilter.moneyOut =>
              allGroups.where((g) => g.kind == CategoryKind.expense).toList(),
            _DirectionFilter.moneyIn =>
              allGroups.where((g) => g.kind == CategoryKind.income).toList(),
          };
          final totalEntries = groups.fold<int>(0, (sum, g) => sum + g.count);

          if (allGroups.isEmpty) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: AppCard(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(28, 32, 28, 32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AppIcon(
                          Icons.check_circle_outline_rounded,
                          size: 48,
                          color: AppColors.income,
                        ),
                        const SizedBox(height: 14),
                        Text(
                          tr('All caught up'),
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          tr(
                            'No uncategorized transactions left. Future unknown '
                            'entries will group here automatically.',
                          ),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }

          return CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SegmentedButton<_DirectionFilter>(
                        segments: [
                          ButtonSegment(
                            value: _DirectionFilter.all,
                            label: Tr('All'),
                          ),
                          ButtonSegment(
                            value: _DirectionFilter.moneyOut,
                            label: Tr('Money Out'),
                          ),
                          ButtonSegment(
                            value: _DirectionFilter.moneyIn,
                            label: Tr('Money In'),
                          ),
                        ],
                        selected: {_filter},
                        onSelectionChanged: (s) =>
                            setState(() => _filter = s.first),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        tr('{0} entries grouped into {1} merchants', [
                          totalEntries,
                          groups.length,
                        ]),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (groups.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Text(
                      tr('No uncategorized entries for this filter.'),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              else
                SliverList.builder(
                  itemCount: groups.length,
                  itemBuilder: (context, i) => _GroupCard(
                    group: groups[i],
                    onTap: () => _openGroupSheet(groups[i]),
                  ),
                ),
              const NavBarInsetSliver(),
            ],
          );
        },
      ),
    );
  }
}

class _GroupCard extends StatelessWidget {
  const _GroupCard({required this.group, required this.onTap});

  final UncategorizedGroup group;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isIncome = group.kind == CategoryKind.income;
    final tint = isIncome ? AppColors.income : AppColors.expense;
    final latest = DateFormat('d MMM yyyy').format(group.latestDate);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AppCard(
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: AppIcon(
                    isIncome
                        ? Icons.south_west_rounded
                        : Icons.north_east_rounded,
                    color: tint,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        group.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        group.count == 1
                            ? tr('1 entry · latest {0}', [latest])
                            : tr('{0} entries · latest {1}', [
                                group.count,
                                latest,
                              ]),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      MoneyFormat.symbol(group.totalAmount),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: tint,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr('Categorize'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: cs.primary,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _GroupCategorySheet extends ConsumerStatefulWidget {
  const _GroupCategorySheet({required this.group});

  final UncategorizedGroup group;

  @override
  ConsumerState<_GroupCategorySheet> createState() =>
      _GroupCategorySheetState();
}

class _GroupCategorySheetState extends ConsumerState<_GroupCategorySheet> {
  static const _newCategoryPalette = <int>[
    0xFF0EA5E9,
    0xFF8B5CF6,
    0xFFF97316,
    0xFF14B8A6,
    0xFFEC4899,
    0xFF84CC16,
    0xFF6366F1,
    0xFFEAB308,
  ];

  final _newCategoryController = TextEditingController();
  int? _selectedCategoryId;
  bool _remember = true;
  bool _showNewField = false;
  bool _creatingCategory = false;
  bool _saving = false;

  UncategorizedGroup get _g => widget.group;

  @override
  void dispose() {
    _newCategoryController.dispose();
    super.dispose();
  }

  Future<int?> _createOrSelectTypedCategory({bool quiet = false}) async {
    final rawName = _newCategoryController.text.trim();
    if (rawName.isEmpty || _creatingCategory) return null;
    final name = rawName.length <= 40 ? rawName : rawName.substring(0, 40);
    final db = ref.read(dbProvider);

    setState(() => _creatingCategory = true);
    try {
      final existing = await db.watchCategories(_g.kind).first;
      final lower = name.toLowerCase();
      for (final c in existing) {
        if (!c.isArchived && c.name.trim().toLowerCase() == lower) {
          if (mounted) {
            setState(() {
              _selectedCategoryId = c.id;
              _newCategoryController.clear();
              _showNewField = false;
            });
          }
          return c.id;
        }
      }
      final color =
          _newCategoryPalette[existing.length % _newCategoryPalette.length];
      final id = await db.addCategory(
        name: name,
        kind: _g.kind,
        colorValue: color,
        iconKey: _g.kind == CategoryKind.income ? 'profit' : 'bills',
      );
      if (mounted) {
        setState(() {
          _selectedCategoryId = id;
          _newCategoryController.clear();
          _showNewField = false;
        });
        if (!quiet) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('Added category "{0}"', [name]))),
          );
        }
      }
      return id;
    } finally {
      if (mounted) setState(() => _creatingCategory = false);
    }
  }

  Future<void> _apply() async {
    if (_saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    int? chosenId = _selectedCategoryId;
    if (_newCategoryController.text.trim().isNotEmpty) {
      chosenId = await _createOrSelectTypedCategory(quiet: true) ?? chosenId;
    }
    if (chosenId == null) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('Choose or type a category'))),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final db = ref.read(dbProvider);
      final cats = await db.watchCategories(_g.kind).first;
      final catName =
          cats.where((c) => c.id == chosenId).firstOrNull?.name ??
          tr('selected category');

      final previous = <({TransactionRow tx, int? oldCategoryId})>[];
      for (final tx in _g.transactions) {
        if (tx.categoryId == chosenId) continue;
        previous.add((tx: tx, oldCategoryId: tx.categoryId));
        await db.updateTransaction(
          id: tx.id,
          type: tx.type,
          amount: tx.amount,
          accountId: tx.accountId,
          toAccountId: tx.toAccountId,
          categoryId: chosenId,
          personId: tx.personId,
          date: tx.date,
          note: tx.note,
          payee: tx.payee,
          imagePath: tx.imagePath,
          foreignCurrencyCode: tx.foreignCurrencyCode,
          foreignAmount: tx.foreignAmount,
          customIcon: tx.customIcon,
          isNct: tx.isNct,
        );
      }

      var approvedPendingIds = const <int>[];
      if (_remember && _g.displayName.toLowerCase() != 'unknown') {
        await db.upsertMerchantRule(
          pattern: _g.displayName,
          categoryId: chosenId,
        );
        final retro = await UncategorizedService.retroCategorizeForMerchant(
          db,
          merchant: _g.displayName,
          categoryId: chosenId,
          kind: _g.kind,
        );
        previous.addAll(retro.previousCategories);
        approvedPendingIds = retro.approvedPendingIds;
      }

      final combined = RetroCategorizeResult(
        previousCategories: previous,
        approvedPendingIds: approvedPendingIds,
      );

      if (!mounted) return;
      navigator.pop();
      final totalTx = combined.updatedTransactions;
      final pendingCount = combined.approvedPending;
      final msg = pendingCount > 0
          ? tr('Categorized {0} entries as {1} (+{2} pending SMS)', [
              totalTx,
              catName,
              pendingCount,
            ])
          : tr('Categorized {0} entries as {1}', [totalTx, catName]);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 4),
            content: Text(msg),
            action: combined.isEmpty
                ? null
                : SnackBarAction(
                    label: tr('Undo'),
                    onPressed: () =>
                        UncategorizedService.undoRetroCategorize(db, combined),
                  ),
          ),
        );
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        messenger.showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final catsAsync = ref.watch(categoriesProvider(_g.kind));
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final samples = _g.transactions
        .map((t) => t.payee?.trim().isNotEmpty == true ? t.payee!.trim() : t.note?.trim() ?? '')
        .where((s) => s.isNotEmpty)
        .toSet()
        .take(3)
        .toList();

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                _g.displayName,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                tr('{0} entries · {1}', [
                  _g.count,
                  MoneyFormat.symbol(_g.totalAmount),
                ]),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (samples.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  samples.join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 16),
              Text(
                tr('Choose category'),
                style: theme.textTheme.titleSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              catsAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (e, _) => Text(e.toString()),
                data: (cats) {
                  final usable = cats
                      .where(
                        (c) =>
                            !c.isArchived &&
                            !UncategorizedService.isUncategorizedCategory(c),
                      )
                      .toList();
                  return Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final c in usable)
                        ChoiceChip(
                          selected: _selectedCategoryId == c.id,
                          onSelected: (_) =>
                              setState(() => _selectedCategoryId = c.id),
                          avatar: Container(
                            width: 18,
                            height: 18,
                            decoration: BoxDecoration(
                              color: Color(c.colorValue),
                              shape: BoxShape.circle,
                            ),
                            child: KeyIcon(
                              c.iconKey,
                              size: 11,
                              color: Colors.white,
                            ),
                          ),
                          label: Text(c.name),
                        ),
                      ActionChip(
                        avatar: const AppIcon(Icons.add_rounded, size: 18),
                        label: Tr('New category'),
                        onPressed: () =>
                            setState(() => _showNewField = !_showNewField),
                      ),
                    ],
                  );
                },
              ),
              if (_showNewField || _newCategoryController.text.isNotEmpty) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _newCategoryController,
                        autofocus: _showNewField,
                        textCapitalization: TextCapitalization.words,
                        textInputAction: TextInputAction.done,
                        decoration: InputDecoration(
                          hintText: tr('Type a new category name…'),
                          prefixIcon: const AppIcon(
                            Icons.add_circle_outline_rounded,
                          ),
                        ),
                        onSubmitted: (_) => _createOrSelectTypedCategory(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: _creatingCategory
                          ? null
                          : _createOrSelectTypedCategory,
                      child: const Tr('Add'),
                    ),
                  ],
                ),
              ],
              if (_g.displayName.toLowerCase() != 'unknown') ...[
                const SizedBox(height: 12),
                AppCard(
                  margin: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: CheckboxListTile(
                    value: _remember,
                    onChanged: (v) => setState(() => _remember = v ?? false),
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(
                      tr('Remember for "{0}"', [_g.displayName]),
                    ),
                    subtitle: Text(
                      tr(
                        'Also updates other matching Uncategorized entries and '
                        'open pending SMS automatically.',
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _saving ? null : _apply,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                ),
                child: _saving
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(tr('Apply to {0} entries', [_g.count])),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
