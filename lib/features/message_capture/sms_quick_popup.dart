import 'dart:async';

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
import '../../data/investments_db.dart';
import '../../data/modes_db.dart';
import '../../data/providers.dart';
import '../../data/tables.dart';
import 'merchant_alias.dart';
import 'merchant_alias_store.dart';
import 'parser/bank_message.dart';
import 'parser/category_guesser.dart';
import 'parser/investment_detector.dart';
import 'smart_capture_analyzers.dart';
import 'uncategorized_service.dart';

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
  bool _logToInvestments = false;
  int? _selectedHoldingId;
  InvestmentMatch? _investmentMatch;
  bool _markAsTransfer = false;
  int? _transferToAccountId;
  bool _splitWithPerson = false;
  int? _splitPersonId;
  bool _splitHalf = true;
  bool _reimbursable = false;

  late final TextEditingController _payeeController = TextEditingController(
    text: MerchantAlias.clean(widget.pending.parsedMerchant),
  );
  final TextEditingController _newCategoryController = TextEditingController();
  late final TextEditingController _holdingNameController =
      TextEditingController();
  final TextEditingController _unitsController = TextEditingController();

  PendingTxnRow get _p => widget.pending;
  bool get _isOut => _p.parsedDirection != TxDirection.credit;
  bool get _isMandate => SubscriptionDetector.isMandateMessage(_p.rawBody);
  String? get _merchant {
    final t = _payeeController.text.trim();
    return t.isEmpty ? null : t;
  }

  @override
  void initState() {
    super.initState();
    _investmentMatch = _p.parsedAmount == null || _p.parsedDirection == null
        ? InvestmentDetector.detectText(
            '${_p.parsedMerchant ?? ''} ${_p.rawBody}',
            isCredit: !_isOut,
          )
        : InvestmentDetector.detect(
            ParsedMessage(
              amount: _p.parsedAmount!,
              direction: _p.parsedDirection!,
              confidence: _p.confidence,
              merchant: _p.parsedMerchant,
            ),
            rawBody: _p.rawBody,
          );
    _holdingNameController.text =
        _investmentMatch?.suggestedHoldingName ??
        (_p.parsedMerchant?.trim().isNotEmpty == true
            ? _p.parsedMerchant!.trim()
            : 'Investment');
    unawaited(_applyCustomAlias());
    if (_categoryId == null) {
      _prefillCategory();
    } else {
      _checkIfRemembered();
    }
  }

  Future<void> _applyCustomAlias() async {
    final raw = _p.parsedMerchant;
    if (raw == null || raw.trim().isEmpty) return;
    final aliases = await MerchantAliasStore.load();
    if (!mounted || aliases.isEmpty) return;
    final cleaned = MerchantAlias.clean(raw, customAliases: aliases);
    final defaultCleaned = MerchantAlias.clean(raw);
    if (cleaned != defaultCleaned && _payeeController.text == defaultCleaned) {
      setState(() => _payeeController.text = cleaned);
    }
  }

  @override
  void dispose() {
    _payeeController.dispose();
    _newCategoryController.dispose();
    _holdingNameController.dispose();
    _unitsController.dispose();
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

    if (_markAsTransfer) {
      final toAccountId = _transferToAccountId;
      if (toAccountId == null || toAccountId == accountId) {
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Choose a different destination account'))),
        );
        return;
      }
      final amount = _p.parsedAmount;
      if (amount == null || !amount.isPositive) {
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Missing transaction amount'))),
        );
        return;
      }
      setState(() => _saving = true);
      try {
        final db = ref.read(dbProvider);
        await db.addTransaction(
          type: TxType.transfer,
          amount: amount,
          accountId: _isOut ? accountId : toAccountId,
          toAccountId: _isOut ? toAccountId : accountId,
          date: _p.receivedAt,
          note: _merchant ?? 'Transfer from SMS',
        );
        await db.setPendingStatus(_p.id, PendingStatus.approved);
        if (!mounted) return;
        navigator.pop(true);
        messenger.showSnackBar(
          SnackBar(content: Text(tr('Saved as Transfer'))),
        );
      } catch (e) {
        if (mounted) {
          setState(() => _saving = false);
          messenger.showSnackBar(SnackBar(content: Text(e.toString())));
        }
      }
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
      if (_reimbursable) {
        final allTags = await db.watchTags().first;
        var reimbId = allTags
            .where((t) => t.name.trim().toLowerCase() == 'reimbursable')
            .firstOrNull
            ?.id;
        reimbId ??= await db.addTag(
          name: 'Reimbursable',
          colorValue: 0xFFF59E0B,
        );
        currentTags.add(reimbId);
      }
      await db.setTransactionTags(txId, currentTags);

      if (_splitWithPerson &&
          _splitPersonId != null &&
          _isOut &&
          (_p.parsedAmount?.isPositive ?? false)) {
        final fullPaise = _p.parsedAmount!.paise;
        final owedPaise = _splitHalf ? (fullPaise / 2).round() : fullPaise;
        if (owedPaise > 0) {
          // Intentionally omits accountId: the real SMS expense already
          // deducted the account balance.
          await db.addPersonEntry(
            personId: _splitPersonId!,
            direction: PersonDirection.theyOwe,
            amount: Money(owedPaise),
            date: _p.receivedAt,
            note: payee == null
                ? 'Split from SMS'
                : (_splitHalf ? '50/50 split: $payee' : 'Paid for: $payee'),
          );
        }
      }

      var holdingSynced = false;
      if (_logToInvestments && (_p.parsedAmount?.isPositive ?? false)) {
        holdingSynced = await _syncHoldingIfRequested(db, _p.parsedAmount!);
      }

      RetroCategorizeResult retro = const RetroCategorizeResult();
      if (_remember && payee != null) {
        final kind = _isOut ? CategoryKind.expense : CategoryKind.income;
        retro = await UncategorizedService.retroCategorizeForMerchant(
          db,
          merchant: payee,
          categoryId: categoryId,
          kind: kind,
          excludeTransactionId: txId,
          excludePendingIds: {_p.id},
        );
      }

      if (!mounted) return;
      navigator.pop(true);
      final baseText = holdingSynced
          ? tr('Saved to {0} & Investments', [_profile])
          : tr('Saved to {0}', [_profile]);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 4),
            content: Text(
              retro.isEmpty
                  ? baseText
                  : '$baseText · ${tr('+{0} matching updated', [retro.totalAffected])}',
            ),
            action: retro.isEmpty
                ? null
                : SnackBarAction(
                    label: tr('Undo'),
                    onPressed: () =>
                        UncategorizedService.undoRetroCategorize(db, retro),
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

  Future<bool> _syncHoldingIfRequested(AppDatabase db, Money amount) async {
    final rupees = amount.paise / 100.0;
    final parsedUnits = double.tryParse(_unitsController.text.trim());
    final qty = (parsedUnits != null && parsedUnits > 0) ? parsedUnits : 1.0;
    final unitPrice = rupees / qty;

    if (_selectedHoldingId != null) {
      if (_isOut) {
        await db.buyMore(
          _selectedHoldingId!,
          quantity: qty,
          price: unitPrice,
          at: _p.receivedAt,
        );
      } else {
        await db.sellHolding(
          _selectedHoldingId!,
          quantity: qty,
          price: unitPrice,
          at: _p.receivedAt,
        );
      }
      return true;
    }

    if (!_isOut) return false;
    final groupName =
        _investmentMatch?.kind.defaultGroupName ?? 'Investments';
    final groups = await db.watchInvestmentGroups().first;
    var groupId = groups
        .where((g) => g.name.trim().toLowerCase() == groupName.toLowerCase())
        .firstOrNull
        ?.id;
    groupId ??= await db.addInvestmentGroup(
      name: groupName,
      colorValue: 0xFF4F46E5,
      iconKey: 'stocks',
    );
    final holdingName = _holdingNameController.text.trim().isNotEmpty
        ? _holdingNameController.text.trim()
        : (_investmentMatch?.suggestedHoldingName ?? 'Investment');
    await db.addHolding(
      groupId: groupId,
      name: holdingName,
      quantity: qty,
      buyPrice: unitPrice,
      boughtAt: _p.receivedAt,
      note: 'Logged from SMS',
    );
    return true;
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
              if (_isOut && _categoryId != null && !_markAsTransfer) ...[
                const SizedBox(height: 10),
                _budgetNudgeCard(theme, _categoryId!, amount),
              ],
              const SizedBox(height: 12),
              _newCategoryInput(theme),
              if (_merchant != null) ...[
                const SizedBox(height: 12),
                _rememberTile(theme),
              ],
              if (_isMandate) ...[
                const SizedBox(height: 12),
                _mandateBadge(theme),
              ],
              const SizedBox(height: 12),
              _quickActionsCard(theme),
              if (!_markAsTransfer) ...[
                const SizedBox(height: 12),
                _investmentLinkCard(theme),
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

  Widget _investmentLinkCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final inv = _investmentMatch;
    final title = inv != null
        ? tr('Investment detected: {0}', [inv.badgeLabel])
        : tr('Also log in Investments');
    final subtitle = _isOut
        ? tr('Add this buy/SIP to a holding in your Investments tab.')
        : tr('Record this redemption/sale on an existing holding.');

    return AppCard(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            value: _logToInvestments,
            onChanged: (v) => setState(() => _logToInvestments = v),
            secondary: AppIcon(
              Icons.trending_up_rounded,
              color: inv != null ? const Color(0xFF4F46E5) : cs.onSurfaceVariant,
            ),
            title: Text(
              title,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            subtitle: Text(
              subtitle,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          if (_logToInvestments)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: StreamBuilder<List<HoldingRow>>(
                stream: ref.read(dbProvider).watchHoldings(),
                builder: (context, snapshot) {
                  final holdings = (snapshot.data ?? const <HoldingRow>[])
                      .where((h) => !h.isClosed)
                      .toList();
                  final validSelected = holdings.any(
                    (h) => h.id == _selectedHoldingId,
                  )
                      ? _selectedHoldingId
                      : null;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DropdownButtonFormField<int?>(
                        initialValue: validSelected,
                        decoration: InputDecoration(
                          labelText: tr('Holding'),
                          isDense: true,
                        ),
                        items: [
                          if (_isOut)
                            DropdownMenuItem<int?>(
                              value: null,
                              child: Text(tr('+ Create new holding')),
                            ),
                          for (final h in holdings)
                            DropdownMenuItem<int?>(
                              value: h.id,
                              child: Text(h.name),
                            ),
                        ],
                        onChanged: (v) =>
                            setState(() => _selectedHoldingId = v),
                      ),
                      if (validSelected == null && _isOut) ...[
                        const SizedBox(height: 10),
                        TextField(
                          controller: _holdingNameController,
                          textCapitalization: TextCapitalization.words,
                          decoration: InputDecoration(
                            labelText: tr('New holding name'),
                            isDense: true,
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),
                      TextField(
                        controller: _unitsController,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        decoration: InputDecoration(
                          labelText: tr('Units (optional, defaults to 1)'),
                          isDense: true,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _mandateBadge(ThemeData theme) {
    final cs = theme.colorScheme;
    return AppCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            AppIcon(
              Icons.autorenew_rounded,
              size: 18,
              color: cs.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                tr('Recurring / UPI Autopay mandate detected — consider adding an Auto rule.'),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _budgetNudgeCard(ThemeData theme, int categoryId, Money thisAmount) {
    final cs = theme.colorScheme;
    final budgets = ref.watch(budgetsProvider).valueOrNull ?? const <BudgetRow>[];
    final budget = budgets
        .where((b) => b.isActive && b.categoryId == categoryId)
        .firstOrNull;
    if (budget == null) return const SizedBox.shrink();

    final txns =
        ref.watch(allTransactionsProvider).valueOrNull ?? const <TransactionRow>[];
    final now = _p.receivedAt;
    var spent = const Money.zero();
    for (final t in txns) {
      if (t.type != TxType.expense || t.categoryId != categoryId) continue;
      if (t.date.year == now.year && t.date.month == now.month) {
        spent += t.amount;
      }
    }
    final projected = _p.createdTransactionId == null ? spent + thisAmount : spent;
    final remaining = budget.amount - projected;
    final over = remaining.isNegative;

    return AppCard(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            AppIcon(
              over ? Icons.warning_amber_rounded : Icons.pie_chart_outline_rounded,
              size: 18,
              color: over ? AppColors.expense : AppColors.income,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                over
                    ? tr('After this: over budget by {0}', [
                        MoneyFormat.symbol(remaining.abs),
                      ])
                    : tr('After this: {0} left in this month\'s budget', [
                        MoneyFormat.symbol(remaining),
                      ]),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                  color: over ? AppColors.expense : cs.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _quickActionsCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final accounts =
        ref.watch(balanceAccountsProvider).valueOrNull ?? const <AccountRow>[];
    final otherAccounts = accounts.where((a) => a.id != _accountId).toList();
    final persons =
        ref.watch(personsProvider).valueOrNull ?? const <PersonRow>[];

    return AppCard(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            value: _markAsTransfer,
            onChanged: (v) => setState(() {
              _markAsTransfer = v;
              if (v) {
                _splitWithPerson = false;
                _logToInvestments = false;
              }
            }),
            secondary: AppIcon(
              Icons.swap_horiz_rounded,
              color: cs.onSurfaceVariant,
            ),
            title: const Tr('Mark as self-transfer / CC bill'),
            subtitle: Tr(
              'Moves money between two accounts instead of spending.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          if (_markAsTransfer)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: DropdownButtonFormField<int?>(
                initialValue: otherAccounts.any((a) => a.id == _transferToAccountId)
                    ? _transferToAccountId
                    : null,
                decoration: InputDecoration(
                  labelText: _isOut
                      ? tr('To account')
                      : tr('From account'),
                  isDense: true,
                ),
                items: [
                  for (final a in otherAccounts)
                    DropdownMenuItem<int?>(
                      value: a.id,
                      child: Text(a.name),
                    ),
                ],
                onChanged: (v) => setState(() => _transferToAccountId = v),
              ),
            ),
          if (!_markAsTransfer) ...[
            const Divider(height: 1),
            SwitchListTile(
              value: _reimbursable,
              onChanged: (v) => setState(() => _reimbursable = v),
              secondary: AppIcon(
                Icons.receipt_long_outlined,
                color: cs.onSurfaceVariant,
              ),
              title: const Tr('Reimbursable'),
              subtitle: Tr(
                'Adds the "Reimbursable" tag for pending work/expense claims.',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            if (_isOut && persons.isNotEmpty) ...[
              const Divider(height: 1),
              SwitchListTile(
                value: _splitWithPerson,
                onChanged: (v) => setState(() => _splitWithPerson = v),
                secondary: AppIcon(
                  Icons.group_outlined,
                  color: cs.onSurfaceVariant,
                ),
                title: const Tr('Split / They owe me'),
                subtitle: Tr(
                  'Adds a receivable entry under Persons without double-deducting.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              if (_splitWithPerson)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DropdownButtonFormField<int?>(
                        initialValue: persons.any((p) => p.id == _splitPersonId)
                            ? _splitPersonId
                            : null,
                        decoration: InputDecoration(
                          labelText: tr('Person'),
                          isDense: true,
                        ),
                        items: [
                          for (final p in persons)
                            DropdownMenuItem<int?>(
                              value: p.id,
                              child: Text(p.name),
                            ),
                        ],
                        onChanged: (v) => setState(() => _splitPersonId = v),
                      ),
                      const SizedBox(height: 10),
                      SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment(value: true, label: Tr('50 / 50')),
                          ButtonSegment(
                            value: false,
                            label: Tr('Full (they owe all)'),
                          ),
                        ],
                        selected: {_splitHalf},
                        showSelectedIcon: false,
                        onSelectionChanged: (s) =>
                            setState(() => _splitHalf = s.first),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ],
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
