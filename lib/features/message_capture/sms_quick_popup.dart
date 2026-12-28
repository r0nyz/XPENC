import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../core/l10n/l10n.dart';
import '../../core/money.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/app_surfaces.dart';
import '../../core/widgets/money_text.dart';
import '../../core/widgets/nav_bar_inset.dart';
import '../../data/database.dart';
import '../../data/modes_db.dart';
import '../../data/providers.dart';
import '../../data/tables.dart';
import 'auto_sms_service.dart';
import 'parser/bank_message.dart';
import 'parser/category_guesser.dart';

/// Opens the quick transaction popup for a newly arrived (or queued) bank SMS
/// styled to match XPENC's original Review Inbox sheet (`_ApproveSheet`),
/// with **Personal / Work** profile selection and an inline **typeable new
/// category** field that saves the category and learns it for future SMS.
Future<bool?> showSmsQuickPopup(
  BuildContext context, {
  required PendingTxnRow pending,
  int? initialCategoryId,
  String initialProfile = CategoryGuesser.personalProfile,
  bool createdAccount = false,
}) {
  return showAppSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useRootNavigator: true,
    builder: (_) => SmsQuickPopupSheet(
      pending: pending,
      initialCategoryId: initialCategoryId,
      initialProfile: initialProfile,
      createdAccount: createdAccount,
    ),
  );
}

/// Prompts the user when a bank SMS includes `availableBalance` that differs
/// from XPENC's current balance for that account. Never modifies the ledger
/// unless the user taps **Update balance** (posts an auditable Correction row).
Future<bool> showBalanceCrossCheckDialog(
  BuildContext context, {
  required AppDatabase db,
  required SmsBalanceMismatch mismatch,
}) async {
  final theme = Theme.of(context);
  final cs = theme.colorScheme;
  final diff = mismatch.difference;
  final diffColor = diff.isPositive ? AppColors.income : AppColors.expense;

  final shouldUpdate = await showAppDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Tr('Balance mismatch'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            tr('The bank SMS for {0} reports a different balance than XPENC.', [
              mismatch.accountName,
            ]),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 14),
          AppCard(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: [
                  _balanceLine(
                    theme,
                    tr('Bank SMS balance'),
                    mismatch.bankBalance,
                    cs.onSurface,
                  ),
                  const Divider(height: 16),
                  _balanceLine(
                    theme,
                    tr('XPENC balance'),
                    mismatch.ledgerBalance,
                    cs.onSurfaceVariant,
                  ),
                  const Divider(height: 16),
                  _balanceLine(
                    theme,
                    tr('Difference'),
                    diff,
                    diffColor,
                    signed: true,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),
          Text(
            tr(
              'Updating posts a Correction entry so your earlier history stays '
              'untouched.',
            ),
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Tr('Keep mine'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 44),
          ),
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(
            tr('Update to {0}', [MoneyFormat.symbol(mismatch.bankBalance)]),
          ),
        ),
      ],
    ),
  );

  if (shouldUpdate ?? false) {
    await db.correctAccountBalance(
      accountId: mismatch.accountId,
      actualBalance: mismatch.bankBalance,
      date: mismatch.smsDate,
      note: tr('Cross-checked from bank SMS'),
    );
    return true;
  }
  return false;
}

/// Steps through multiple [mismatches] one account at a time and returns how
/// many accounts were updated.
Future<int> showBalanceCrossCheckBatchDialog(
  BuildContext context, {
  required AppDatabase db,
  required List<SmsBalanceMismatch> mismatches,
}) async {
  var updated = 0;
  for (final mismatch in mismatches) {
    if (!context.mounted) break;
    final didUpdate = await showBalanceCrossCheckDialog(
      context,
      db: db,
      mismatch: mismatch,
    );
    if (didUpdate) updated++;
  }
  return updated;
}

Widget _balanceLine(
  ThemeData theme,
  String label,
  Money amount,
  Color valueColor, {
  bool signed = false,
}) {
  return Row(
    mainAxisAlignment: MainAxisAlignment.spaceBetween,
    children: [
      Text(
        label,
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      MoneyText(
        amount,
        color: valueColor,
        signed: signed,
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w700,
        ),
      ),
    ],
  );
}

class SmsQuickPopupSheet extends ConsumerStatefulWidget {
  const SmsQuickPopupSheet({
    super.key,
    required this.pending,
    this.initialCategoryId,
    this.initialProfile = CategoryGuesser.personalProfile,
    this.createdAccount = false,
  });

  final PendingTxnRow pending;
  final int? initialCategoryId;
  final String initialProfile;
  final bool createdAccount;

  @override
  ConsumerState<SmsQuickPopupSheet> createState() => _SmsQuickPopupSheetState();
}

class _SmsQuickPopupSheetState extends ConsumerState<SmsQuickPopupSheet> {
  static const _newCategoryPalette = <int>[
    0xFF0EA5E9, // sky
    0xFF8B5CF6, // violet
    0xFFF97316, // orange
    0xFF14B8A6, // teal
    0xFFEC4899, // pink
    0xFF84CC16, // lime
    0xFF6366F1, // indigo
    0xFFEAB308, // yellow
  ];

  late int? _accountId = widget.pending.matchedAccountId;
  late int? _categoryId = widget.initialCategoryId;
  late String _profile = widget.initialProfile;
  bool _remember = true;
  bool _remembered = false;
  bool _saving = false;
  bool _creatingCategory = false;
  bool _showNewCategoryField = false;

  late final TextEditingController _payeeController = TextEditingController(
    text: widget.pending.parsedMerchant ?? '',
  );
  final TextEditingController _newCategoryController = TextEditingController();

  PendingTxnRow get _p => widget.pending;
  bool get _isOut => _p.parsedDirection != TxDirection.credit;
  String? get _merchant {
    final t = _payeeController.text.trim();
    return t.isEmpty ? null : t;
  }

  @override
  void initState() {
    super.initState();
    if (_categoryId == null) {
      _prefillCategory();
    } else {
      _checkIfRemembered();
    }
  }

  @override
  void dispose() {
    _payeeController.dispose();
    _newCategoryController.dispose();
    super.dispose();
  }

  Future<void> _checkIfRemembered() async {
    final rule = await ref
        .read(dbProvider)
        .suggestMerchantRule(_p.parsedMerchant);
    if (!mounted) return;
    if (rule != null && rule.categoryId == _categoryId) {
      setState(() => _remembered = true);
    }
  }

  Future<void> _prefillCategory() async {
    final db = ref.read(dbProvider);
    final kind = _isOut ? CategoryKind.expense : CategoryKind.income;
    final rule = await db.suggestMerchantRule(_p.parsedMerchant);
    if (!mounted || _categoryId != null) return;
    if (rule != null) {
      final cat = await db.categoryById(rule.categoryId);
      if (!mounted || _categoryId != null) return;
      if (cat != null && cat.kind == kind && !cat.isArchived) {
        setState(() {
          _categoryId = cat.id;
          _remembered = true;
          _accountId ??= rule.accountId;
        });
        return;
      }
    }
    final cats = await db.watchCategories(kind).first;
    final guessed = _p.parsedAmount == null || _p.parsedDirection == null
        ? null
        : CategoryGuesser.guessCategoryName(
            ParsedMessage(
              amount: _p.parsedAmount!,
              direction: _p.parsedDirection!,
              confidence: _p.confidence,
              merchant: _p.parsedMerchant,
            ),
            rawBody: _p.rawBody,
          );
    if (!mounted || _categoryId != null || guessed == null) return;
    final target = guessed.toLowerCase();
    for (final c in cats) {
      if (!c.isArchived && c.name.trim().toLowerCase() == target) {
        setState(() => _categoryId = c.id);
        return;
      }
    }
  }

  /// Creates the typed category (or reuses an existing category of the same
  /// name) and immediately selects it so it also appears across the app and
  /// for future transactions.
  Future<int?> _createOrSelectTypedCategory({bool quiet = false}) async {
    final rawName = _newCategoryController.text.trim();
    if (rawName.isEmpty) return null;
    if (_creatingCategory) return null;

    final name = rawName.length <= 40 ? rawName : rawName.substring(0, 40);
    final kind = _isOut ? CategoryKind.expense : CategoryKind.income;
    final db = ref.read(dbProvider);

    setState(() => _creatingCategory = true);
    try {
      final existing = await db.watchCategories(kind).first;
      final lower = name.toLowerCase();
      for (final c in existing) {
        if (!c.isArchived && c.name.trim().toLowerCase() == lower) {
          if (mounted) {
            setState(() {
              _categoryId = c.id;
              _remembered = false;
              _newCategoryController.clear();
              _showNewCategoryField = false;
            });
          }
          return c.id;
        }
      }

      final color =
          _newCategoryPalette[existing.length % _newCategoryPalette.length];
      final id = await db.addCategory(
        name: name,
        kind: kind,
        colorValue: color,
        iconKey: _isOut ? 'bills' : 'profit',
      );
      if (mounted) {
        setState(() {
          _categoryId = id;
          _remembered = false;
          _newCategoryController.clear();
          _showNewCategoryField = false;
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

  Future<void> _save() async {
    if (_saving) return;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final accountId = _accountId;

    if (accountId == null) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('Choose an account'))),
      );
      return;
    }

    // If the user typed a new category name and tapped Save directly, create
    // it first so they don't need an extra tap.
    int? categoryId = _categoryId;
    if (_newCategoryController.text.trim().isNotEmpty) {
      categoryId = await _createOrSelectTypedCategory(quiet: true) ?? categoryId;
    }
    if (categoryId == null) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('Choose or type a category'))),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final db = ref.read(dbProvider);
      final profiles = await db.ensureProfileTags();
      final selectedTagId = _profile == CategoryGuesser.workProfile
          ? profiles.workId
          : profiles.personalId;
      final otherTagId = _profile == CategoryGuesser.workProfile
          ? profiles.personalId
          : profiles.workId;
      final payee = _merchant;

      final int txId;
      final existingTxId = _p.createdTransactionId;
      if (existingTxId != null) {
        final existing = await db.transactionById(existingTxId);
        if (existing != null) {
          await db.updateTransaction(
            id: existing.id,
            type: existing.type,
            amount: existing.amount,
            accountId: accountId,
            toAccountId: existing.toAccountId,
            categoryId: categoryId,
            personId: existing.personId,
            date: existing.date,
            note: existing.note,
            payee: payee ?? existing.payee,
            imagePath: existing.imagePath,
            foreignCurrencyCode: existing.foreignCurrencyCode,
            foreignAmount: existing.foreignAmount,
            customIcon: existing.customIcon,
            isNct: existing.isNct,
          );
          if (_remember && payee != null) {
            await db.upsertMerchantRule(
              pattern: payee,
              categoryId: categoryId,
              accountId: accountId,
            );
          }
          txId = existing.id;
        } else {
          final modeId = await db.activeModeId();
          txId = await db.approvePending(
            _p.id,
            categoryId: categoryId,
            accountId: accountId,
            learnMerchantRule: _remember && payee != null,
            payee: payee,
            modeId: modeId,
          );
          await db.applyStartingTags(txId, modeId);
        }
      } else {
        final modeId = await db.activeModeId();
        txId = await db.approvePending(
          _p.id,
          categoryId: categoryId,
          accountId: accountId,
          learnMerchantRule: _remember && payee != null,
          payee: payee,
          modeId: modeId,
        );
        await db.applyStartingTags(txId, modeId);
      }

      final currentTags = (await db.tagIdsForTransaction(txId)).toSet()
        ..remove(otherTagId)
        ..add(selectedTagId);
      await db.setTransactionTags(txId, currentTags);

      final smsBalance = _p.parsedBalance;
      if (smsBalance != null) {
        final mismatch = await AutoSmsService.checkAccountBalance(
          db,
          accountId: accountId,
          bankBalance: smsBalance,
          smsDate: _p.receivedAt,
        );
        if (mismatch != null && mounted) {
          await showBalanceCrossCheckDialog(
            context,
            db: db,
            mismatch: mismatch,
          );
        }
      }

      if (!mounted) return;
      navigator.pop(true);
      messenger.showSnackBar(
        SnackBar(content: Text(tr('Saved to {0}', [_profile]))),
      );
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        messenger.showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  Future<void> _dismiss() async {
    if (_p.createdTransactionId == null) {
      await ref.read(dbProvider).setPendingStatus(
        _p.id,
        PendingStatus.dismissed,
      );
    }
    if (mounted) Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final color = _isOut ? AppColors.expense : AppColors.income;
    final amount = _p.parsedAmount ?? const Money.zero();
    final kind = _isOut ? CategoryKind.expense : CategoryKind.income;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.9,
        ),
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            20,
            4,
            20,
            16 + MediaQuery.viewInsetsOf(context).bottom,
          ).plusNavBar(context),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Categorise this transaction'),
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                  Text(
                    DateFormat('d MMM, h:mm a').format(_p.receivedAt),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              // Matches `_ApproveSheet`: centered colored amount + direction.
              Column(
                children: [
                  MoneyText(
                    amount,
                    color: color,
                    style: theme.textTheme.headlineMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _isOut ? tr('Money Out') : tr('Money In'),
                    style: theme.textTheme.labelLarge?.copyWith(color: color),
                  ),
                ],
              ),
              if (widget.createdAccount) ...[
                const SizedBox(height: 14),
                AppCard(
                  margin: EdgeInsets.zero,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        AppIcon(
                          Icons.auto_awesome_rounded,
                          size: 18,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            tr('New account created automatically from SMS'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurface,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 20),
              Text(
                tr('Payee'),
                style: theme.textTheme.titleSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _payeeController,
                textCapitalization: TextCapitalization.words,
                decoration: InputDecoration(
                  hintText: tr('Who was this with?'),
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 20),
              Text(
                tr('Profile'),
                style: theme.textTheme.titleSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              _profilePicker(theme),
              const SizedBox(height: 20),
              Text(
                tr('Account'),
                style: theme.textTheme.titleSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              _accountPicker(theme),
              const SizedBox(height: 20),
              Text(
                tr('Category'),
                style: theme.textTheme.titleSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (_remembered) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    AppIcon(
                      Icons.history_rounded,
                      size: 16,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tr('Remembered for this payee — tap another to change'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              _categoryGrid(theme, kind),
              const SizedBox(height: 12),
              _newCategoryInput(theme),
              if (_merchant != null) ...[
                const SizedBox(height: 12),
                _rememberTile(theme),
              ],
              const SizedBox(height: 12),
              AppCard(
                margin: EdgeInsets.zero,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    _p.rawBody,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _saving ? null : _save,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
                child: _saving
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(
                        _p.createdTransactionId != null
                            ? tr('Update transaction')
                            : tr('Add transaction'),
                      ),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: _saving ? null : _dismiss,
                child: const Tr('Skip'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _profilePicker(ThemeData theme) {
    final cs = theme.colorScheme;
    return AppCard(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Row(
        children: [
          for (final (name, icon, color) in const [
            (
              CategoryGuesser.personalProfile,
              Icons.person_outline_rounded,
              0xFF16A34A,
            ),
            (
              CategoryGuesser.workProfile,
              Icons.work_outline_rounded,
              0xFF2563EB,
            ),
          ]) ...[
            if (name == CategoryGuesser.workProfile)
              Container(width: 1, height: 48, color: theme.dividerColor),
            Expanded(
              child: InkWell(
                onTap: () => setState(() => _profile = name),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: _profile == name
                              ? Color(color)
                              : Color(color).withValues(alpha: 0.14),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          icon,
                          size: 16,
                          color: _profile == name ? Colors.white : Color(color),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        tr(name),
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: _profile == name
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: _profile == name
                              ? cs.onSurface
                              : cs.onSurfaceVariant,
                        ),
                      ),
                      if (_profile == name) ...[
                        const SizedBox(width: 6),
                        AppIcon(
                          Icons.check_circle_rounded,
                          size: 16,
                          color: cs.primary,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _accountPicker(ThemeData theme) {
    final accountsAsync = ref.watch(accountsProvider);
    final accountMap = ref.watch(accountMapProvider);

    return accountsAsync.when(
      loading: () => const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (e, _) => Text(
        'Could not load accounts.\n$e',
        style: theme.textTheme.bodyMedium,
      ),
      data: (allAccounts) {
        final moneyInOutGoals = ref.watch(moneyInOutGoalIdsProvider);
        final accounts = allAccounts
            .where(
              (a) =>
                  !a.isArchived &&
                  (a.type != AccountType.goal ||
                      moneyInOutGoals.contains(a.id)),
            )
            .toList();
        if (accounts.isEmpty) {
          return Text(
            tr('No accounts yet — add one first.'),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          );
        }
        return AppCard(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (var i = 0; i < accounts.length; i++) ...[
                if (i > 0) const Divider(height: 1, indent: 64),
                _accountTile(theme, accounts[i], accountMap),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _accountTile(
    ThemeData theme,
    AccountRow account,
    Map<int, AccountRow> accountMap,
  ) {
    final selected = _accountId == account.id;
    final isDebitCard = account.linkedAccountId != null;
    final linkedName = account.linkedAccountId == null
        ? null
        : accountMap[account.linkedAccountId]?.name;

    return AppListTile(
      leading: _iconCircle(account.iconKey, account.colorValue),
      title: Text(account.name),
      subtitle: isDebitCard
          ? Text('Draws from ${linkedName ?? account.bankName ?? 'linked bank'}')
          : null,
      trailing: selected
          ? AppIcon(Icons.check_circle_rounded, color: theme.colorScheme.primary)
          : const AppIcon(Icons.circle_outlined),
      onTap: () => setState(() => _accountId = account.id),
    );
  }

  Widget _categoryGrid(ThemeData theme, CategoryKind kind) {
    final catsAsync = ref.watch(categoriesProvider(kind));
    return catsAsync.when(
      loading: () => const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (e, _) => Text(
        'Could not load categories.\n$e',
        style: theme.textTheme.bodyMedium,
      ),
      data: (rawCats) {
        final cats = rawCats.where((c) => !c.isArchived).toList();
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 4,
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 0.78,
          ),
          // +1 tile at the end for "+ New" inline category creation.
          itemCount: cats.length + 1,
          itemBuilder: (context, i) {
            if (i == cats.length) {
              return InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () => setState(
                  () => _showNewCategoryField = !_showNewCategoryField,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: _showNewCategoryField
                              ? theme.colorScheme.primary
                              : theme.colorScheme.outlineVariant,
                          width: 2,
                        ),
                      ),
                      padding: const EdgeInsets.all(2),
                      child: Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          shape: BoxShape.circle,
                        ),
                        child: AppIcon(
                          Icons.add_rounded,
                          color: theme.colorScheme.primary,
                          size: 24,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Flexible(
                      child: Text(
                        tr('New'),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }

            final c = cats[i];
            final selected = _categoryId == c.id;
            return InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () => setState(() {
                _categoryId = c.id;
                _remembered = false;
              }),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: selected
                            ? theme.colorScheme.primary
                            : Colors.transparent,
                        width: 2,
                      ),
                    ),
                    padding: const EdgeInsets.all(2),
                    child: _iconCircle(c.iconKey, c.colorValue, size: 48),
                  ),
                  const SizedBox(height: 6),
                  Flexible(
                    child: Text(
                      c.name,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: selected
                            ? theme.colorScheme.onSurface
                            : theme.colorScheme.onSurfaceVariant,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _newCategoryInput(ThemeData theme) {
    if (!_showNewCategoryField && _newCategoryController.text.isEmpty) {
      return const SizedBox.shrink();
    }
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _newCategoryController,
            autofocus: _showNewCategoryField,
            textCapitalization: TextCapitalization.words,
            textInputAction: TextInputAction.done,
            decoration: InputDecoration(
              hintText: tr('Type a new category name…'),
              prefixIcon: const AppIcon(Icons.add_circle_outline_rounded),
            ),
            onSubmitted: (_) => _createOrSelectTypedCategory(),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton.tonal(
          onPressed: _creatingCategory ? null : _createOrSelectTypedCategory,
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 16),
          ),
          child: _creatingCategory
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Tr('Add'),
        ),
      ],
    );
  }

  Widget _rememberTile(ThemeData theme) {
    return AppCard(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: CheckboxListTile(
        value: _remember,
        onChanged: (v) => setState(() => _remember = v ?? false),
        controlAffinity: ListTileControlAffinity.leading,
        title: Text('Remember: always categorise "$_merchant" as this'),
        subtitle: Text(
          'Next time this is auto-filled for you. The card still appears so '
          'you can check it.',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// A round badge showing an account/category icon on its own stored colour,
/// matching `_ApproveSheet` in Review Inbox.
Widget _iconCircle(String iconKey, int colorValue, {double size = 44}) {
  return Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: Color(colorValue),
      shape: BoxShape.circle,
    ),
    child: KeyIcon(iconKey, color: Colors.white, size: size * 0.5),
  );
}
