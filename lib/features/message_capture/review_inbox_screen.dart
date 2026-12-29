import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../core/connector/ai/ai_snapshot.dart';
import '../../core/l10n/l10n.dart';
import '../../core/money.dart';
import '../../core/platform/stored_images.dart';
import '../../core/theme/app_colors.dart';
import '../../core/widgets/app_surfaces.dart';
import '../../core/widgets/custom_icon_badge.dart';
import '../../core/widgets/money_text.dart';
import '../../data/database.dart';
import '../../data/modes_db.dart';
import '../../data/providers.dart';
import '../../data/tables.dart';
import '../../core/widgets/nav_bar_inset.dart';
import '../add_transaction/date_time_combine.dart';
import '../add_transaction/when_sheet.dart';
import '../connector/ai_suggestion_card.dart';
import 'merchant_alias_store.dart';
import 'parser/message_date.dart';
import 'smart_capture_analyzers.dart';
import 'uncategorized_service.dart';

/// Warning tint for the "possible duplicate" banner. Amber is neither money-in
/// nor money-out — it's a caution, so it deliberately sits outside the semantic
/// income/expense palette. Readable on both light and true-black surfaces.
const _amber = Color(0xFFB45309);

/// The review queue for auto-captured bank messages. Everything here was read
/// on-device; nothing posts to the ledger without a tap (except a card the user
/// already taught us to auto-fill, which is shown afterwards so it can be
/// checked and undone).
///
/// What AI apps suggest through CONECTR waits here too, on top — see
/// [AiSuggestionCard].
class ReviewInboxScreen extends ConsumerStatefulWidget {
  const ReviewInboxScreen({super.key, this.autoAccept});

  /// The AI suggestion accepted on Connector's notification (and confirmed
  /// with it): applied as soon as it's in the list.
  final String? autoAccept;

  @override
  ConsumerState<ReviewInboxScreen> createState() => _ReviewInboxScreenState();
}

class _ReviewInboxScreenState extends ConsumerState<ReviewInboxScreen> {
  bool _bulkBusy = false;

  @override
  void initState() {
    super.initState();
    // Connector fetches what AI apps suggested since; the list follows.
    if (!ref.read(decoyActiveProvider)) unawaited(_refresh());
  }

  /// The top bar's count keeps the list alive, so opening the inbox has to
  /// ask for it to be read again.
  Future<void> _refresh() async {
    await AiBridge.sync();
    if (mounted) ref.invalidate(aiSuggestionsProvider);
  }

  Future<int?> _pickFallbackAccount(List<AccountRow> accounts) {
    final spendable = accounts
        .where((a) => !a.isArchived && a.type != AccountType.goal)
        .toList();
    if (spendable.isEmpty) return Future.value(null);
    return showAppSheet<int>(
      context: context,
      showDragHandle: true,
      useRootNavigator: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: Text(
                  tr('Default account for unmatched SMS'),
                  style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                child: Text(
                  tr(
                    'Some pending messages do not match an account yet. Pick '
                    'where to post them:',
                  ),
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                    color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: spendable.length,
                  itemBuilder: (_, i) {
                    final acc = spendable[i];
                    return ListTile(
                      leading: _iconCircle(
                        acc.iconKey,
                        acc.colorValue,
                        size: 36,
                      ),
                      title: Text(acc.name),
                      onTap: () => Navigator.of(ctx).pop(acc.id),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _approveMatched(
    List<PendingTxnRow> pendingOnly, {
    required List<CategoryRow> allCats,
    required List<MerchantRuleRow> rules,
    required Map<String, String> aliases,
    required Set<int> validAccountIds,
  }) async {
    if (_bulkBusy || pendingOnly.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _bulkBusy = true);
    try {
      final db = ref.read(dbProvider);
      final result = await UncategorizedService.bulkApproveMatched(
        db,
        pendingOnly,
        categories: allCats,
        rules: rules,
        customAliases: aliases,
        validAccountIds: validAccountIds,
      );
      if (!mounted) return;
      final skipped =
          result.skippedNoAccount +
          result.skippedNoCategory +
          result.skippedOther;
      final msg = result.approved == 0
          ? (result.firstError != null
                ? tr('Could not approve: {0}', [result.firstError!])
                : tr('No matched messages ready to approve'))
          : skipped > 0
          ? tr('Approved {0} matched ({1} left for review)', [
              result.approved,
              skipped,
            ])
          : tr('Approved {0} matched messages', [result.approved]);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 4),
            content: Text(msg),
          ),
        );
    } on Object catch (e) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 5),
            content: Text(tr('Could not approve: {0}', [e.toString()])),
          ),
        );
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _moveUnknownToUncategorized(
    List<PendingTxnRow> pendingOnly,
    List<AccountRow> accounts, {
    required List<CategoryRow> allCats,
    required List<MerchantRuleRow> rules,
    required Map<String, String> aliases,
    required Set<int> validAccountIds,
  }) async {
    if (_bulkBusy || pendingOnly.isEmpty) return;
    int? fallbackAccountId;
    final hasUnmatchedAccount = pendingOnly.any(
      (p) =>
          p.matchedAccountId == null ||
          !validAccountIds.contains(p.matchedAccountId),
    );
    if (hasUnmatchedAccount) {
      fallbackAccountId = await _pickFallbackAccount(accounts);
      if (fallbackAccountId == null || !mounted) return;
    }

    final messenger = ScaffoldMessenger.of(context);
    setState(() => _bulkBusy = true);
    try {
      final db = ref.read(dbProvider);
      final result = await UncategorizedService.bulkMoveToUncategorized(
        db,
        pendingOnly,
        fallbackAccountId: fallbackAccountId,
        categories: allCats,
        rules: rules,
        customAliases: aliases,
        validAccountIds: validAccountIds,
      );
      if (!mounted) return;
      final skipped = result.skippedNoAccount + result.skippedOther;
      final msg = result.approved == 0
          ? (result.firstError != null
                ? tr('Could not move: {0}', [result.firstError!])
                : tr('No messages could be moved'))
          : skipped > 0
          ? tr('Moved {0} to ledger ({1} skipped)', [
              result.approved,
              skipped,
            ])
          : tr('Moved {0} messages to ledger', [result.approved]);
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 4),
            content: Text(msg),
            action: result.approved == 0
                ? null
                : SnackBarAction(
                    label: tr('Open'),
                    onPressed: () => context.push('/uncategorized'),
                  ),
          ),
        );
    } on Object catch (e) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 5),
            content: Text(tr('Could not move: {0}', [e.toString()])),
          ),
        );
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  Future<void> _dismissDuplicates(List<PendingTxnRow> dupOnly) async {
    if (_bulkBusy || dupOnly.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _bulkBusy = true);
    try {
      final db = ref.read(dbProvider);
      final dismissedIds = await UncategorizedService.dismissAllDuplicates(
        db,
        dupOnly,
      );
      if (!mounted || dismissedIds.isEmpty) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 4),
            content: Text(tr('Dismissed {0} duplicates', [dismissedIds.length])),
            action: SnackBarAction(
              label: tr('Undo'),
              onPressed: () async {
                for (final id in dismissedIds) {
                  await db.setPendingStatus(id, PendingStatus.duplicate);
                }
              },
            ),
          ),
        );
    } on Object catch (e) {
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 5),
            content: Text(tr('Could not dismiss: {0}', [e.toString()])),
          ),
        );
    } finally {
      if (mounted) setState(() => _bulkBusy = false);
    }
  }

  // The "Scan messages" action lived here until 1.1.0. With SMS capture
  // paused (no source ships in this build) a scan can never find anything, so
  // the button is gone rather than left to no-op.

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pendingAsync = ref.watch(allPendingProvider);
    final waiting = ref.watch(aiSuggestionsProvider).valueOrNull ?? const [];
    // The one being accepted first, so it's sure to be built.
    final auto = widget.autoAccept;
    final suggestions = [
      for (final s in waiting)
        if (s.id == auto) s,
      for (final s in waiting)
        if (s.id != auto) s,
    ];

    return Scaffold(
      appBar: AppTopBar(title: const Text('Review Inbox')),
      body: pendingAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              "Couldn't load the inbox.\n$e",
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: theme.colorScheme.error),
            ),
          ),
        ),
        data: (all) {
          final accounts =
              ref.watch(balanceAccountsProvider).valueOrNull ??
              const <AccountRow>[];
          final txns =
              ref.watch(allTransactionsProvider).valueOrNull ??
              const <TransactionRow>[];
          final expenseCats =
              ref.watch(categoriesProvider(CategoryKind.expense)).valueOrNull ??
              const <CategoryRow>[];
          final incomeCats =
              ref.watch(categoriesProvider(CategoryKind.income)).valueOrNull ??
              const <CategoryRow>[];
          final allCats = [...expenseCats, ...incomeCats];
          final rules =
              ref.watch(merchantRulesProvider).valueOrNull ??
              const <MerchantRuleRow>[];
          final aliases =
              ref.watch(merchantAliasesProvider).valueOrNull ??
              const <String, String>{};

          final uncatIds = UncategorizedService.uncategorizedCategoryIds(
            allCats,
          );
          final uncatCount = txns
              .where(
                (t) =>
                    (t.type == TxType.expense || t.type == TxType.income) &&
                    (t.categoryId == null || uncatIds.contains(t.categoryId)),
              )
              .length;

          final needsReview = all
              .where((p) =>
                  p.status == PendingStatus.pending ||
                  p.status == PendingStatus.duplicate)
              .toList();
          final pendingOnly = needsReview
              .where((p) => p.status == PendingStatus.pending)
              .toList();
          final dupOnly = needsReview
              .where((p) => p.status == PendingStatus.duplicate)
              .toList();
          final allLiveAccounts = ref.watch(accountMapProvider).values;
          final validAccountIds = <int>{
            for (final a in allLiveAccounts)
              if (!a.isArchived &&
                  a.type != AccountType.goal &&
                  a.type != AccountType.loan)
                a.id,
          };
          final matchedCount = pendingOnly
              .where(
                (p) =>
                    p.matchedAccountId != null &&
                    validAccountIds.contains(p.matchedAccountId) &&
                    UncategorizedService.resolveMatchedCategoryId(
                          pending: p,
                          allCats: allCats,
                          rules: rules,
                          customAliases: aliases,
                        ) !=
                        null,
              )
              .length;
          final autoFilled = all
              .where((p) => p.status == PendingStatus.autoFilled)
              .toList();

          final transferPairs = SelfTransferPairer.findPairs(needsReview);
          final latestSmsBalances = <int, ({Money balance, DateTime at})>{};
          for (final p in all) {
            final accId = p.matchedAccountId;
            final bal = p.parsedBalance;
            if (accId == null || bal == null) continue;
            final prev = latestSmsBalances[accId];
            if (prev == null || p.receivedAt.isAfter(prev.at)) {
              latestSmsBalances[accId] = (balance: bal, at: p.receivedAt);
            }
          }
          final driftAlerts = BalanceDriftChecker.check(
            accounts: accounts,
            latestSmsBalances: latestSmsBalances,
          );
          final refundLinks = RefundLinker.findLinks(txns).where((link) {
            final refundTx = txns
                .where((t) => t.id == link.refundTransactionId)
                .firstOrNull;
            return refundTx != null &&
                link.originalCategoryId != null &&
                refundTx.categoryId != link.originalCategoryId;
          }).toList();
          final subscriptionCandidates =
              SubscriptionDetector.detectFromTransactions(txns).take(3).toList();

          final hasSmartCards =
              uncatCount > 0 ||
              transferPairs.isNotEmpty ||
              driftAlerts.isNotEmpty ||
              refundLinks.isNotEmpty ||
              subscriptionCandidates.isNotEmpty;

          if (suggestions.isEmpty &&
              needsReview.isEmpty &&
              autoFilled.isEmpty &&
              !hasSmartCards) {
            return const _EmptyInbox();
          }

          return CustomScrollView(
            slivers: [
              if (uncatCount > 0) ...[
                _sectionHeader(theme, tr('Uncategorized hub')),
                SliverToBoxAdapter(
                  child: _UncategorizedHubCard(count: uncatCount),
                ),
              ],
              if (driftAlerts.isNotEmpty) ...[
                _sectionHeader(theme, tr('Balance drift detected')),
                SliverList.builder(
                  itemCount: driftAlerts.length,
                  itemBuilder: (context, i) =>
                      _BalanceDriftCard(alert: driftAlerts[i]),
                ),
              ],
              if (transferPairs.isNotEmpty) ...[
                _sectionHeader(theme, tr('Possible self-transfers / CC bills')),
                SliverList.builder(
                  itemCount: transferPairs.length,
                  itemBuilder: (context, i) => _TransferPairCard(
                    pair: transferPairs[i],
                    accounts: accounts,
                  ),
                ),
              ],
              if (refundLinks.isNotEmpty) ...[
                _sectionHeader(theme, tr('Refunds to match')),
                SliverList.builder(
                  itemCount: refundLinks.length,
                  itemBuilder: (context, i) => _RefundLinkCard(
                    link: refundLinks[i],
                    txns: txns,
                  ),
                ),
              ],
              if (subscriptionCandidates.isNotEmpty) ...[
                _sectionHeader(theme, tr('Detected recurring debits')),
                SliverList.builder(
                  itemCount: subscriptionCandidates.length,
                  itemBuilder: (context, i) => _SubscriptionCandidateCard(
                    candidate: subscriptionCandidates[i],
                  ),
                ),
              ],
              if (suggestions.isNotEmpty) ...[
                _sectionHeader(theme, tr('Suggested by AI')),
                SliverList.builder(
                  itemCount: suggestions.length,
                  itemBuilder: (context, i) => AiSuggestionCard(
                    key: ValueKey(suggestions[i].id),
                    suggestion: suggestions[i],
                    autoAccept: suggestions[i].id == auto,
                  ),
                ),
              ],
              if (needsReview.isNotEmpty) ...[
                _sectionHeader(theme, 'Needs review'),
                if (pendingOnly.isNotEmpty || dupOnly.isNotEmpty)
                  SliverToBoxAdapter(
                    child: _BulkActionsCard(
                      busy: _bulkBusy,
                      pendingCount: pendingOnly.length,
                      matchedCount: matchedCount,
                      duplicateCount: dupOnly.length,
                      onApproveMatched: () => _approveMatched(
                        pendingOnly,
                        allCats: allCats,
                        rules: rules,
                        aliases: aliases,
                        validAccountIds: validAccountIds,
                      ),
                      onMoveToUncategorized: () => _moveUnknownToUncategorized(
                        pendingOnly,
                        accounts,
                        allCats: allCats,
                        rules: rules,
                        aliases: aliases,
                        validAccountIds: validAccountIds,
                      ),
                      onDismissDuplicates: () => _dismissDuplicates(dupOnly),
                    ),
                  ),
                SliverList.builder(
                  itemCount: needsReview.length,
                  itemBuilder: (context, i) =>
                      PendingCard(pending: needsReview[i]),
                ),
              ],
              if (autoFilled.isNotEmpty) ...[
                _sectionHeader(theme, 'Recently auto-filled'),
                SliverList.builder(
                  itemCount: autoFilled.length,
                  itemBuilder: (context, i) =>
                      PendingCard(pending: autoFilled[i]),
                ),
              ],
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(28, 16, 28, 32),
                  child: Text(
                    needsReview.isEmpty && autoFilled.isEmpty
                        ? tr('Nothing is added until you accept it.')
                        : 'Low-confidence messages never post by themselves.',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              const NavBarInsetSliver(),
            ],
          );
        },
      ),
    );
  }

  Widget _sectionHeader(ThemeData theme, String label) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
        child: Text(
          label,
          style: theme.textTheme.titleSmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

/// Shown when there is nothing to review. Doubles as a privacy reassurance —
/// the whole point of on-device capture is that nothing leaves the phone.
class _EmptyInbox extends ConsumerWidget {
  const _EmptyInbox();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final access = ref.watch(aiAccessProvider).valueOrNull;
    final ai = access != null && access.read && access.suggest;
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
                  Icons.inbox_outlined,
                  size: 48,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(height: 16),
                Text(
                  'Nothing to review.',
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  ai
                      ? tr(
                          'Ask an AI app connected to CONECTR to add an '
                          'expense or a reminder, and it shows up here for '
                          'you to accept.',
                        )
                      : 'Bank-SMS auto-capture is coming soon — cards '
                            'detected by earlier versions appear here until '
                            'then.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One detected transaction. Public and self-contained so the dashboard can
/// drop it straight into its own list.
///
/// Direction is the source of truth for colour and meaning: a `debit` is money
/// leaving (red, arrow out); a `credit` is money arriving (green, arrow in).
class PendingCard extends ConsumerWidget {
  const PendingCard({required this.pending, super.key});

  final PendingTxnRow pending;

  bool get _isOut => pending.parsedDirection == TxDirection.debit;

  Future<void> _undo(BuildContext context, WidgetRef ref) async {
    final messenger = ScaffoldMessenger.of(context);
    await ref.read(dbProvider).undoPending(pending.id);
    messenger.showSnackBar(
      const SnackBar(content: Text('Undone — transaction reversed')),
    );
  }

  void _dismiss(BuildContext context, WidgetRef ref) {
    final messenger = ScaffoldMessenger.of(context);
    final db = ref.read(dbProvider);
    db.setPendingStatus(pending.id, PendingStatus.dismissed);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          duration: const Duration(seconds: 4),
          content: const Text('Dismissed'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () =>
                db.setPendingStatus(pending.id, PendingStatus.pending),
          ),
        ),
      );
  }

  void _notDuplicate(WidgetRef ref) {
    ref.read(dbProvider).setPendingStatus(pending.id, PendingStatus.pending);
  }

  void _openApproveSheet(BuildContext context) {
    showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _ApproveSheet(pending: pending),
    );
  }

  /// The third subtitle line: which account this hit, or a hint to pick one.
  String _accountLine(Map<int, AccountRow> accountMap) {
    final matched = pending.matchedAccountId;
    if (matched != null) {
      final name = accountMap[matched]?.name;
      if (name != null) return name;
    }
    final hint = pending.parsedAccountHint;
    if (matched == null && hint != null) {
      return 'Account •••• $hint — tap to pick';
    }
    return 'Account not identified';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final accountMap = ref.watch(accountMapProvider);

    final color = _isOut ? AppColors.expense : AppColors.income;
    final icon =
        _isOut ? Icons.north_east_rounded : Icons.south_west_rounded;
    final amount = pending.parsedAmount ?? const Money.zero();
    final merchant = pending.parsedMerchant;
    final mutedSmall =
        theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant);

    return AppCard(
      margin: const EdgeInsets.fromLTRB(20, 6, 20, 6),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _leadingVisual(color, icon),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      MoneyText(
                        amount,
                        color: color,
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        merchant ?? 'Unknown merchant',
                        style: theme.textTheme.bodyMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        DateFormat('d MMM, h:mm a')
                            .format(pending.receivedAt),
                        style: mutedSmall,
                      ),
                      const SizedBox(height: 1),
                      Text(
                        _accountLine(accountMap),
                        style: mutedSmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _statusStrip(context, ref, theme),
            _MessageDisclosure(pending: pending),
          ],
        ),
      ),
    );
  }

  /// A thumbnail of the source screenshot for a [MessageSourceKind.screenshot]
  /// card — so it reads as "detected from this image" at a glance — falling
  /// back to the plain direction icon for every other source, or if the file
  /// is gone (best-effort, same tolerance the rest of receipt handling has).
  Widget _leadingVisual(Color color, IconData icon) {
    final imagePath = pending.sourceImagePath;
    if (imagePath != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Image(
          image: StoredImages.provider(imagePath),
          width: 44,
          height: 44,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => _iconCircle44(color, icon),
        ),
      );
    }
    return _iconCircle44(color, icon);
  }

  Widget _iconCircle44(Color color, IconData icon) => Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          shape: BoxShape.circle,
        ),
        child: IconWell(icon, color: color, size: 22),
      );

  Widget _statusStrip(
    BuildContext context,
    WidgetRef ref,
    ThemeData theme,
  ) {
    switch (pending.status) {
      case PendingStatus.autoFilled:
        return _Banner(
          color: AppColors.income,
          icon: Icons.check_circle_outline_rounded,
          text: 'Auto-filled — already added. Tap Undo if this is wrong.',
          action: TextButton(
            onPressed: () => _undo(context, ref),
            child: const Text('Undo'),
          ),
        );
      case PendingStatus.duplicate:
        return _Banner(
          color: _amber,
          icon: Icons.copy_rounded,
          text: 'Looks like a duplicate of another message',
          action: TextButton(
            onPressed: () => _notDuplicate(ref),
            child: const Text('Not a duplicate'),
          ),
        );
      case PendingStatus.pending:
        return Row(
          children: [
            Expanded(
              child: FilledButton(
                onPressed: () => _openApproveSheet(context),
                child: const Text('Categorise'),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: () => _dismiss(context, ref),
              child: const Text('Dismiss'),
            ),
          ],
        );
      case PendingStatus.approved:
      case PendingStatus.dismissed:
        return const SizedBox.shrink();
    }
  }
}

/// A rounded, tinted info strip with a trailing action button.
class _Banner extends StatelessWidget {
  const _Banner({
    required this.color,
    required this.icon,
    required this.text,
    required this.action,
  });

  final Color color;
  final IconData icon;
  final String text;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          AppIcon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(color: color),
            ),
          ),
          action,
        ],
      ),
    );
  }
}

/// A collapsible "Show message" row revealing the raw body + sender. Stateless
/// on purpose (ExpansionTile owns its open/closed state) so [PendingCard] can
/// stay a plain [ConsumerWidget].
class _MessageDisclosure extends StatelessWidget {
  const _MessageDisclosure({required this.pending});

  final PendingTxnRow pending;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isScreenshot = pending.source == MessageSourceKind.screenshot;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      shape: const Border(),
      collapsedShape: const Border(),
      childrenPadding: const EdgeInsets.only(bottom: 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: Text(
        isScreenshot ? 'Show recognised text' : 'Show message',
        style: theme.textTheme.labelLarge?.copyWith(
          color: cs.onSurfaceVariant,
        ),
      ),
      children: [
        Text(
          pending.rawBody,
          style: theme.textTheme.bodySmall?.copyWith(
            fontFamily: 'monospace',
            color: cs.onSurface,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'From ${pending.sender}',
          style: theme.textTheme.labelSmall?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// The "Categorise this transaction" sheet. Local state only — the account,
/// category and the "remember" choice — committed atomically by
/// `approvePending`.
class _ApproveSheet extends ConsumerStatefulWidget {
  const _ApproveSheet({required this.pending});

  final PendingTxnRow pending;

  @override
  ConsumerState<_ApproveSheet> createState() => _ApproveSheetState();
}

class _ApproveSheetState extends ConsumerState<_ApproveSheet> {
  int? _accountId;
  int? _categoryId;
  bool _remember = true;
  final _payeeController = TextEditingController();
  final _noteController = TextEditingController();
  final _newCategoryController = TextEditingController();
  bool _showNewCategoryField = false;
  bool _creatingCategory = false;

  /// When it happened (GitHub #259): when the message arrived, until changed.
  late DateTime _when = _p.receivedAt;

  /// The day the message's own text gives, when it isn't the day it reached
  /// XPENC — a shared message is stamped with the moment it was shared.
  late final DateTime? _messageDay = () {
    final day = dateInMessage(_p.rawBody, _p.receivedAt);
    return day == null || DateUtils.isSameDay(day, _p.receivedAt) ? null : day;
  }();

  /// [_categoryId] was preselected from a remembered payee, until the user
  /// picks one themself.
  bool _remembered = false;

  PendingTxnRow get _p => widget.pending;
  bool get _isOut => _p.parsedDirection == TxDirection.debit;

  /// The payee actually being posted — the user's edit if they made one,
  /// which is what "remember this merchant" should key off of too, not
  /// whatever was auto-extracted (a corrected OCR misread should be what
  /// gets learned, not the misread itself).
  String? get _merchant {
    final t = _payeeController.text.trim();
    return t.isEmpty ? null : t;
  }

  @override
  void initState() {
    super.initState();
    _accountId = _p.matchedAccountId;
    _payeeController.text = _p.parsedMerchant ?? '';
    _suggestCategory();
  }

  /// Preselects the category the user taught XPENC for this payee
  /// ("Remember this merchant"), if there is one. Only ever a starting
  /// point — tapping another replaces it, and nothing is added until
  /// "Add transaction".
  Future<void> _suggestCategory() async {
    final db = ref.read(dbProvider);
    final kind = _isOut ? CategoryKind.expense : CategoryKind.income;
    final rule = await db.suggestMerchantRule(_p.parsedMerchant);
    if (!mounted || _categoryId != null) return;
    if (rule != null) {
      final category = await db.categoryById(rule.categoryId);
      if (!mounted || _categoryId != null) return;
      if (category != null && category.kind == kind && !category.isArchived) {
        setState(() {
          _categoryId = category.id;
          _remembered = true;
          _accountId ??= rule.accountId;
        });
      }
    }
  }

  Future<void> _pickWhen() async {
    final picked = await showAppSheet<({DateTime at, bool now})>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      // Never follows the clock, so there's no "Now" to go back to.
      builder: (_) => WhenSheet(initial: _when, isNow: true),
    );
    if (picked != null && mounted) setState(() => _when = picked.at);
  }

  @override
  void dispose() {
    _payeeController.dispose();
    _noteController.dispose();
    _newCategoryController.dispose();
    super.dispose();
  }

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

  Future<int?> _createOrSelectTypedCategory({bool quiet = false}) async {
    final rawName = _newCategoryController.text.trim();
    if (rawName.isEmpty || _creatingCategory) return null;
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

  Future<void> _add() async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final accountId = _accountId;

    if (accountId == null) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Choose an account')),
      );
      return;
    }
    int? categoryId = _categoryId;
    if (_newCategoryController.text.trim().isNotEmpty) {
      categoryId = await _createOrSelectTypedCategory(quiet: true) ?? categoryId;
    }
    if (categoryId == null) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Choose a category')),
      );
      return;
    }

    final db = ref.read(dbProvider);
    final int txId;
    try {
      final modeId = await db.activeModeId();
      txId = await db.approvePending(
        _p.id,
        categoryId: categoryId,
        accountId: accountId,
        learnMerchantRule: _remember && _merchant != null,
        payee: _merchant,
        note: _noteController.text,
        date: _when,
        modeId: modeId,
      );
      await db.applyStartingTags(txId, modeId);
    } on ArgumentError catch (e) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(e.message?.toString() ?? 'Could not add transaction'),
        ),
      );
      return;
    }

    RetroCategorizeResult retro = const RetroCategorizeResult();
    if (_remember && _merchant != null) {
      try {
        final kind = _isOut ? CategoryKind.expense : CategoryKind.income;
        retro = await UncategorizedService.retroCategorizeForMerchant(
          db,
          merchant: _merchant!,
          categoryId: categoryId,
          kind: kind,
          excludeTransactionId: txId,
          excludePendingIds: {_p.id},
        );
      } on Object {
        // Keep the primary transaction approval successful even if retro fails.
      }
    }

    navigator.pop();
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          persist: false,
          duration: Duration(seconds: retro.isEmpty ? 3 : 4),
          content: Text(
            retro.isEmpty
                ? 'Added'
                : tr('Added (+{0} matching updated)', [retro.totalAffected]),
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
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final color = _isOut ? AppColors.expense : AppColors.income;
    final amount = _p.parsedAmount ?? const Money.zero();
    final kind =
        _isOut ? CategoryKind.expense : CategoryKind.income;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.9,
        ),
        child: SingleChildScrollView(
          // Clear of the keyboard, for the payee and the note.
          padding: EdgeInsets.fromLTRB(
            20,
            4,
            20,
            16 + MediaQuery.viewInsetsOf(context).bottom,
          ).plusNavBar(context),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Categorise this transaction',
                style: theme.textTheme.titleLarge,
              ),
              const SizedBox(height: 16),
              // Coloured amount + direction header.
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
                    _isOut ? 'Money Out' : 'Money In',
                    style: theme.textTheme.labelLarge?.copyWith(color: color),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              Text(
                'Payee',
                style: theme.textTheme.titleSmall
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _payeeController,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(hintText: 'Who was this with?'),
                // Keeps the "remember this merchant" tile below in sync with
                // what's actually about to be posted as it's typed.
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 20),
              Tr(
                'Note',
                style: theme.textTheme.titleSmall
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              TextField(
                key: const Key('reviewNote'),
                controller: _noteController,
                textCapitalization: TextCapitalization.sentences,
                minLines: 1,
                maxLines: 3,
                decoration: InputDecoration(hintText: tr('Note (optional)')),
              ),
              const SizedBox(height: 20),
              Tr(
                'Date & time',
                style: theme.textTheme.titleSmall
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ActionChip(
                    key: const Key('reviewWhen'),
                    avatar: const AppIcon(Icons.event_outlined, size: 18),
                    label: Text(
                      DateFormat('d MMM yyyy, h:mm a').format(_when),
                    ),
                    onPressed: _pickWhen,
                  ),
                  if (_messageDay case final day?
                      when !DateUtils.isSameDay(day, _when))
                    ActionChip(
                      key: const Key('reviewMessageDay'),
                      avatar: const AppIcon(Icons.sms_outlined, size: 18),
                      label: Text(
                        tr('{0}, from the message', [
                          DateFormat('d MMM yyyy').format(day),
                        ]),
                      ),
                      onPressed: () => setState(
                        () => _when = combineDateAndTime(
                          day,
                          TimeOfDay.fromDateTime(_when),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 20),
              Text(
                'Account',
                style: theme.textTheme.titleSmall
                    ?.copyWith(color: cs.onSurfaceVariant),
              ),
              const SizedBox(height: 8),
              _accountPicker(theme),
              const SizedBox(height: 20),
              Text(
                'Category',
                style: theme.textTheme.titleSmall
                    ?.copyWith(color: cs.onSurfaceVariant),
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
              if (_showNewCategoryField ||
                  _newCategoryController.text.isNotEmpty) ...[
                const SizedBox(height: 12),
                _newCategoryInput(theme),
              ],
              if (_merchant != null) ...[
                const SizedBox(height: 12),
                _rememberTile(theme),
              ],
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _add,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
                child: const Text('Add transaction'),
              ),
            ],
          ),
        ),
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
        // A captured message always posts as income or expense, never a
        // transfer — a goal isn't a spendable account, so keep it out
        // unless its "Show in Money in / out" is on (#173).
        final moneyInOutGoals = ref.watch(moneyInOutGoalIdsProvider);
        final accounts = allAccounts
            .where(
              (a) =>
                  a.type != AccountType.goal || moneyInOutGoals.contains(a.id),
            )
            .toList();
        if (accounts.isEmpty) {
          return Text(
            'No accounts yet — add one first.',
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
                if (i > 0)
                  Divider(
                    height: 1,
                    indent: 64,
                  ),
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
      data: (cats) {
        if (cats.isEmpty) {
          return Text(
            'No categories yet.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          );
        }
        return GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 4,
            mainAxisSpacing: 12,
            crossAxisSpacing: 12,
            childAspectRatio: 0.78,
          ),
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
}

/// A round badge showing an account/category icon on its own stored colour.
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

class _UncategorizedHubCard extends StatelessWidget {
  const _UncategorizedHubCard({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AppCard(
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => context.push('/uncategorized'),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                AppIcon(Icons.folder_open_rounded, color: cs.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        count == 1
                            ? tr('1 uncategorized transaction')
                            : tr('{0} uncategorized transactions', [count]),
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        tr('Grouped by merchant — categorize once to update all'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                const AppIcon(Icons.chevron_right_rounded),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BulkActionsCard extends StatelessWidget {
  const _BulkActionsCard({
    required this.busy,
    required this.pendingCount,
    required this.matchedCount,
    required this.duplicateCount,
    required this.onApproveMatched,
    required this.onMoveToUncategorized,
    required this.onDismissDuplicates,
  });

  final bool busy;
  final int pendingCount;
  final int matchedCount;
  final int duplicateCount;
  final VoidCallback onApproveMatched;
  final VoidCallback onMoveToUncategorized;
  final VoidCallback onDismissDuplicates;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: AppCard(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  AppIcon(Icons.done_all_rounded, color: cs.primary, size: 18),
                  const SizedBox(width: 8),
                  Text(
                    tr('Quick cleanup'),
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (busy) ...[
                    const SizedBox(width: 10),
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (matchedCount > 0)
                    FilledButton.tonalIcon(
                      onPressed: busy ? null : onApproveMatched,
                      icon: const AppIcon(Icons.check_rounded, size: 18),
                      label: Text(tr('Approve matched ({0})', [matchedCount])),
                    ),
                  if (pendingCount > 0)
                    OutlinedButton.icon(
                      onPressed: busy ? null : onMoveToUncategorized,
                      icon: const AppIcon(
                        Icons.drive_file_move_outlined,
                        size: 18,
                      ),
                      label: Text(
                        tr('Move to Uncategorized ({0})', [pendingCount]),
                      ),
                    ),
                  if (duplicateCount > 0)
                    OutlinedButton.icon(
                      onPressed: busy ? null : onDismissDuplicates,
                      icon: const AppIcon(Icons.layers_clear_outlined, size: 18),
                      label: Text(
                        tr('Dismiss duplicates ({0})', [duplicateCount]),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BalanceDriftCard extends ConsumerStatefulWidget {
  const _BalanceDriftCard({required this.alert});

  final BalanceDriftAlert alert;

  @override
  ConsumerState<_BalanceDriftCard> createState() => _BalanceDriftCardState();
}

class _BalanceDriftCardState extends ConsumerState<_BalanceDriftCard> {
  bool _syncing = false;

  Future<void> _syncToSms() async {
    if (_syncing) return;
    final accounts = ref.read(balanceAccountsProvider).valueOrNull ?? const [];
    final acc = accounts
        .where((a) => a.id == widget.alert.accountId)
        .firstOrNull;
    if (acc == null) return;

    final oldOpening = acc.openingBalance;
    final newOpening = oldOpening + widget.alert.drift;
    final messenger = ScaffoldMessenger.of(context);
    final db = ref.read(dbProvider);

    setState(() => _syncing = true);
    try {
      await db.setAccountOpeningBalance(acc.id, newOpening);
      if (!mounted) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            duration: const Duration(seconds: 4),
            content: Text(
              tr('Synced {0} to {1}', [
                acc.name,
                MoneyFormat.symbol(widget.alert.smsBalance),
              ]),
            ),
            action: SnackBarAction(
              label: tr('Undo'),
              onPressed: () => db.setAccountOpeningBalance(acc.id, oldOpening),
            ),
          ),
        );
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final alert = widget.alert;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AppCard(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              const AppIcon(
                Icons.balance_outlined,
                color: _amber,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      alert.accountName,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      tr(
                        'SMS: {0} · XPENC: {1} (diff {2})',
                        [
                          MoneyFormat.symbol(alert.smsBalance),
                          MoneyFormat.symbol(alert.ledgerBalance),
                          MoneyFormat.symbol(alert.drift),
                        ],
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: _syncing ? null : _syncToSms,
                child: _syncing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Tr('Sync'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TransferPairCard extends ConsumerStatefulWidget {
  const _TransferPairCard({required this.pair, required this.accounts});

  final TransferPairSuggestion pair;
  final List<AccountRow> accounts;

  @override
  ConsumerState<_TransferPairCard> createState() => _TransferPairCardState();
}

class _TransferPairCardState extends ConsumerState<_TransferPairCard> {
  bool _busy = false;

  Future<void> _merge() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final db = ref.read(dbProvider);
      final debit = await db.pendingById(widget.pair.debitPendingId);
      await db.addTransaction(
        type: TxType.transfer,
        amount: widget.pair.amount,
        accountId: widget.pair.fromAccountId,
        toAccountId: widget.pair.toAccountId,
        date: debit?.receivedAt ?? DateTime.now(),
        note: widget.pair.isCreditCardBill
            ? 'Credit card bill payment'
            : 'Self-transfer',
      );
      await db.setPendingStatus(
        widget.pair.debitPendingId,
        PendingStatus.approved,
      );
      await db.setPendingStatus(
        widget.pair.creditPendingId,
        PendingStatus.approved,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Merged as Transfer'))),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final fromName =
        widget.accounts
            .where((a) => a.id == widget.pair.fromAccountId)
            .firstOrNull
            ?.name ??
        tr('Account');
    final toName =
        widget.accounts
            .where((a) => a.id == widget.pair.toAccountId)
            .firstOrNull
            ?.name ??
        tr('Account');

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AppCard(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              AppIcon(Icons.swap_horiz_rounded, color: cs.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '$fromName → $toName · ${MoneyFormat.symbol(widget.pair.amount)}',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.pair.reason,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: _busy ? null : _merge,
                child: const Tr('Merge'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RefundLinkCard extends ConsumerStatefulWidget {
  const _RefundLinkCard({required this.link, required this.txns});

  final RefundLinkSuggestion link;
  final List<TransactionRow> txns;

  @override
  ConsumerState<_RefundLinkCard> createState() => _RefundLinkCardState();
}

class _RefundLinkCardState extends ConsumerState<_RefundLinkCard> {
  bool _busy = false;

  Future<void> _matchCategory() async {
    if (_busy) return;
    final refundTx = widget.txns
        .where((t) => t.id == widget.link.refundTransactionId)
        .firstOrNull;
    if (refundTx == null || widget.link.originalCategoryId == null) return;
    setState(() => _busy = true);
    try {
      await ref
          .read(dbProvider)
          .updateTransaction(
            id: refundTx.id,
            type: refundTx.type,
            amount: refundTx.amount,
            accountId: refundTx.accountId,
            toAccountId: refundTx.toAccountId,
            categoryId: widget.link.originalCategoryId,
            personId: refundTx.personId,
            date: refundTx.date,
            note: refundTx.note,
            payee: refundTx.payee,
            imagePath: refundTx.imagePath,
            foreignCurrencyCode: refundTx.foreignCurrencyCode,
            foreignAmount: refundTx.foreignAmount,
            customIcon: refundTx.customIcon,
            isNct: refundTx.isNct,
          );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Matched refund to original category'))),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final refundTx = widget.txns
        .where((t) => t.id == widget.link.refundTransactionId)
        .firstOrNull;
    final label = refundTx == null
        ? tr('Refund detected')
        : '${refundTx.payee ?? tr('Refund')} · ${MoneyFormat.symbol(refundTx.amount)}';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AppCard(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              AppIcon(Icons.replay_rounded, color: AppColors.income),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.link.reason,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: _busy ? null : _matchCategory,
                child: const Tr('Match'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SubscriptionCandidateCard extends StatelessWidget {
  const _SubscriptionCandidateCard({required this.candidate});

  final SubscriptionCandidate candidate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: AppCard(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              AppIcon(Icons.autorenew_rounded, color: cs.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${candidate.merchant} · ${MoneyFormat.symbol(candidate.amount)}',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      candidate.reason,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                onPressed: () => context.push('/more/auto'),
                child: const Tr('Auto'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
