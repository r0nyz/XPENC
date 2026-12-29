import '../../core/money.dart';
import '../../data/database.dart';
import '../../data/modes_db.dart';
import '../../data/tables.dart';
import 'merchant_alias.dart';
import 'merchant_alias_store.dart';
import 'parser/bank_message.dart';
import 'parser/category_guesser.dart';

const kUncategorizedExpenseName = 'Uncategorized';
const kUncategorizedIncomeName = 'Uncategorized Income';

/// Generic tokens that must never trigger broad substring retroactive matching
/// (exact cleaned-merchant matches still work for short unique names like "KFC").
const _genericMerchantTokens = <String>{
  'upi',
  'pay',
  'paid',
  'payment',
  'transfer',
  'neft',
  'imps',
  'rtgs',
  'atm',
  'pos',
  'card',
  'bank',
  'cash',
  'mr',
  'mrs',
  'ms',
  'dr',
  'unknown',
  'sms',
  'debit',
  'credit',
  'txn',
  'ref',
  'bill',
  'online',
  'order',
  'india',
  'store',
  'shop',
  'merchant',
  'self',
  'account',
  'other',
};

/// One merchant bucket inside the grouped `Uncategorized` hub.
class UncategorizedGroup {
  const UncategorizedGroup({
    required this.key,
    required this.displayName,
    required this.kind,
    required this.transactions,
    required this.totalAmount,
  });

  final String key;
  final String displayName;
  final CategoryKind kind;
  final List<TransactionRow> transactions;
  final Money totalAmount;

  int get count => transactions.length;
  DateTime get latestDate => transactions
      .map((t) => t.date)
      .reduce((a, b) => a.isAfter(b) ? a : b);
}

/// Snapshot of a retroactive category update so the user can Undo in 1 tap.
class RetroCategorizeResult {
  const RetroCategorizeResult({
    this.previousCategories = const <({TransactionRow tx, int? oldCategoryId})>[],
    this.approvedPendingIds = const <int>[],
  });

  final List<({TransactionRow tx, int? oldCategoryId})> previousCategories;
  final List<int> approvedPendingIds;

  int get updatedTransactions => previousCategories.length;
  int get approvedPending => approvedPendingIds.length;
  int get totalAffected => updatedTransactions + approvedPending;
  bool get isEmpty => totalAffected == 0;
}

/// Summary returned by bulk Review Inbox approval actions.
class BulkApproveResult {
  const BulkApproveResult({
    this.approved = 0,
    this.skippedNoAccount = 0,
    this.skippedNoCategory = 0,
    this.skippedOther = 0,
    this.firstError,
  });

  final int approved;
  final int skippedNoAccount;
  final int skippedNoCategory;
  final int skippedOther;
  final String? firstError;
}

/// Manages `Uncategorized` buckets, bulk Review Inbox approval, duplicate
/// dismissal, and retroactive merchant auto-categorization (zero schema changes).
class UncategorizedService {
  const UncategorizedService._();

  static bool isUncategorizedCategory(CategoryRow? c) {
    if (c == null) return true;
    final lower = c.name.trim().toLowerCase();
    return lower == 'uncategorized' || lower == 'uncategorized income';
  }

  static Set<int> uncategorizedCategoryIds(List<CategoryRow> categories) => {
    for (final c in categories)
      if (isUncategorizedCategory(c)) c.id,
  };

  /// Returns a cleaned, lowercase merchant name for grouping and matching.
  static String normalizedMerchantKey(
    String? raw, {
    Map<String, String> customAliases = const {},
  }) => MerchantAlias.clean(raw, customAliases: customAliases).trim().toLowerCase();

  /// True when [normalized] is specific enough for substring matching without
  /// risking false positives on generic banking terms.
  static bool isSpecificPattern(String normalized) {
    final p = normalized.trim().toLowerCase();
    if (p.length < 4) return false;
    if (_genericMerchantTokens.contains(p)) return false;
    if (RegExp(r'^\d+$').hasMatch(p)) return false;
    return true;
  }

  /// Checks whether a transaction (`payee`/`note`) matches [pattern] safely:
  /// - Exact cleaned-merchant equality always matches (even short names like `KFC`).
  /// - Substring match on cleaned payee/raw payee/note runs only when
  ///   [isSpecificPattern] returns `true`.
  static bool matchesPattern({
    required String pattern,
    required String? payee,
    required String? note,
    Map<String, String> customAliases = const {},
  }) {
    final needle = normalizedMerchantKey(pattern, customAliases: customAliases);
    if (needle.isEmpty) return false;

    final cleanedPayee = normalizedMerchantKey(
      payee,
      customAliases: customAliases,
    );
    if (cleanedPayee.isNotEmpty && cleanedPayee == needle) return true;

    final cleanedNote = normalizedMerchantKey(
      note,
      customAliases: customAliases,
    );
    if (cleanedNote.isNotEmpty && cleanedNote == needle) return true;

    if (!isSpecificPattern(needle)) return false;

    final rawPayee = (payee ?? '').trim().toLowerCase();
    final rawNote = (note ?? '').trim().toLowerCase();
    return cleanedPayee.contains(needle) ||
        rawPayee.contains(needle) ||
        cleanedNote.contains(needle) ||
        rawNote.contains(needle);
  }

  /// Groups `Uncategorized` expense/income transactions by `(kind, cleaned merchant)`.
  /// Sorted by count descending, then total amount descending.
  static List<UncategorizedGroup> groupTransactions(
    List<TransactionRow> txns, {
    required Set<int> uncategorizedCatIds,
    Map<String, String> customAliases = const {},
  }) {
    final buckets = <String, List<TransactionRow>>{};
    final displayNames = <String, String>{};
    final kinds = <String, CategoryKind>{};

    for (final tx in txns) {
      if (tx.type != TxType.expense && tx.type != TxType.income) continue;
      final isUncat =
          tx.categoryId == null || uncategorizedCatIds.contains(tx.categoryId);
      if (!isUncat) continue;

      final kind = tx.type == TxType.income
          ? CategoryKind.income
          : CategoryKind.expense;
      final rawName = (tx.payee?.trim().isNotEmpty == true)
          ? tx.payee!.trim()
          : (tx.note?.trim().isNotEmpty == true ? tx.note!.trim() : 'Unknown');
      final cleaned = MerchantAlias.clean(
        rawName,
        customAliases: customAliases,
      );
      final display = cleaned.isEmpty ? 'Unknown' : cleaned;
      final key = '${kind.name}|${display.toLowerCase()}';

      buckets.putIfAbsent(key, () => []).add(tx);
      displayNames.putIfAbsent(key, () => display);
      kinds.putIfAbsent(key, () => kind);
    }

    final groups = <UncategorizedGroup>[];
    for (final entry in buckets.entries) {
      var total = const Money.zero();
      for (final t in entry.value) {
        total += t.amount;
      }
      groups.add(
        UncategorizedGroup(
          key: entry.key,
          displayName: displayNames[entry.key]!,
          kind: kinds[entry.key]!,
          transactions: entry.value,
          totalAmount: total,
        ),
      );
    }

    groups.sort((a, b) {
      final byCount = b.count.compareTo(a.count);
      if (byCount != 0) return byCount;
      final byTotal = b.totalAmount.paise.compareTo(a.totalAmount.paise);
      if (byTotal != 0) return byTotal;
      return a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
    });
    return groups;
  }

  /// Ensures `Uncategorized` (expense) or `Uncategorized Income` (income) exists.
  static Future<int> ensureUncategorizedCategory(
    AppDatabase db,
    CategoryKind kind,
  ) async {
    final name = kind == CategoryKind.income
        ? kUncategorizedIncomeName
        : kUncategorizedExpenseName;
    final target = name.toLowerCase();
    final existing = await db.watchCategories(kind).first;
    for (final c in existing) {
      if (!c.isArchived && c.name.trim().toLowerCase() == target) {
        return c.id;
      }
    }
    return db.addCategory(
      name: name,
      kind: kind,
      colorValue: 0xFF64748B, // slate
      iconKey: 'bills',
    );
  }

  /// Updates every existing `Uncategorized` transaction (same direction) and
  /// matching open pending SMS card that matches [merchant] to [categoryId].
  /// Never overwrites categories that the user already set manually.
  static Future<RetroCategorizeResult> retroCategorizeForMerchant(
    AppDatabase db, {
    required String merchant,
    required int categoryId,
    required CategoryKind kind,
    int? excludeTransactionId,
    Set<int> excludePendingIds = const {},
    Map<String, String>? customAliases,
  }) async {
    final aliases = customAliases ?? await MerchantAliasStore.load();
    final cleanedNeedle = normalizedMerchantKey(
      merchant,
      customAliases: aliases,
    );
    if (cleanedNeedle.isEmpty) return const RetroCategorizeResult();

    final expenseCats = await db.watchCategories(CategoryKind.expense).first;
    final incomeCats = await db.watchCategories(CategoryKind.income).first;
    final uncatIds = uncategorizedCategoryIds([...expenseCats, ...incomeCats]);

    final expectedTxType = kind == CategoryKind.income
        ? TxType.income
        : TxType.expense;
    final allTxns = await db.watchTransactions().first;
    final changed = <({TransactionRow tx, int? oldCategoryId})>[];

    for (final tx in allTxns) {
      if (tx.id == excludeTransactionId) continue;
      if (tx.type != expectedTxType) continue;
      final isUncat = tx.categoryId == null || uncatIds.contains(tx.categoryId);
      if (!isUncat) continue;
      if (tx.categoryId == categoryId) continue;

      if (!matchesPattern(
        pattern: merchant,
        payee: tx.payee,
        note: tx.note,
        customAliases: aliases,
      )) {
        continue;
      }

      changed.add((tx: tx, oldCategoryId: tx.categoryId));
      await db.updateTransaction(
        id: tx.id,
        type: tx.type,
        amount: tx.amount,
        accountId: tx.accountId,
        toAccountId: tx.toAccountId,
        categoryId: categoryId,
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

    // Also auto-approve still-open pending SMS matching the same merchant.
    final allPending = await db.watchAllPendingTxns().first;
    final expectedDir = kind == CategoryKind.income
        ? TxDirection.credit
        : TxDirection.debit;
    final modeId = await db.activeModeId();
    final approvedPendingIds = <int>[];

    for (final p in allPending) {
      if (excludePendingIds.contains(p.id)) continue;
      if (p.status != PendingStatus.pending) continue;
      if (p.matchedAccountId == null) continue;
      if (p.parsedDirection != expectedDir) continue;
      if (!matchesPattern(
        pattern: merchant,
        payee: p.parsedMerchant,
        note: p.rawBody,
        customAliases: aliases,
      )) {
        continue;
      }

      try {
        await db.approvePending(
          p.id,
          categoryId: categoryId,
          accountId: p.matchedAccountId!,
          autoFilled: true,
          payee: MerchantAlias.clean(p.parsedMerchant, customAliases: aliases),
          modeId: modeId,
        );
        approvedPendingIds.add(p.id);
      } on ArgumentError {
        // Leave card in inbox if validation fails.
      }
    }

    return RetroCategorizeResult(
      previousCategories: changed,
      approvedPendingIds: approvedPendingIds,
    );
  }

  /// Restores transactions and auto-approved pending cards changed by
  /// [retroCategorizeForMerchant].
  static Future<void> undoRetroCategorize(
    AppDatabase db,
    RetroCategorizeResult result,
  ) async {
    for (final item in result.previousCategories) {
      final tx = item.tx;
      await db.updateTransaction(
        id: tx.id,
        type: tx.type,
        amount: tx.amount,
        accountId: tx.accountId,
        toAccountId: tx.toAccountId,
        categoryId: item.oldCategoryId,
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
    for (final pendingId in result.approvedPendingIds) {
      try {
        await db.undoPending(pendingId);
      } catch (_) {
        // Card may already have been deleted or modified.
      }
    }
  }

  /// Re-checks every `Uncategorized` transaction against learned merchant rules,
  /// custom aliases, `CategoryGuesser`, and `InvestmentDetector`.
  static Future<int> rescanUncategorized(
    AppDatabase db, {
    Map<String, String>? customAliases,
  }) async {
    final aliases = customAliases ?? await MerchantAliasStore.load();
    final expenseCats = await db.watchCategories(CategoryKind.expense).first;
    final incomeCats = await db.watchCategories(CategoryKind.income).first;
    final allCats = [...expenseCats, ...incomeCats];
    final uncatIds = uncategorizedCategoryIds(allCats);
    final rules = await db.watchMerchantRules().first;
    final catById = {for (final c in allCats) c.id: c};
    final txns = await db.watchTransactions().first;

    var updated = 0;
    for (final tx in txns) {
      if (tx.type != TxType.expense && tx.type != TxType.income) continue;
      final isUncat = tx.categoryId == null || uncatIds.contains(tx.categoryId);
      if (!isUncat) continue;

      final kind = tx.type == TxType.income
          ? CategoryKind.income
          : CategoryKind.expense;
      final dir = tx.type == TxType.income
          ? TxDirection.credit
          : TxDirection.debit;

      int? nextCatId;
      for (final r in rules) {
        final cat = catById[r.categoryId];
        if (cat == null || cat.kind != kind || cat.isArchived) continue;
        if (isUncategorizedCategory(cat)) continue;
        if (matchesPattern(
          pattern: r.matchPattern,
          payee: tx.payee,
          note: tx.note,
          customAliases: aliases,
        )) {
          nextCatId = cat.id;
          break;
        }
      }

      if (nextCatId == null) {
        final cleanedPayee = MerchantAlias.clean(
          tx.payee,
          customAliases: aliases,
        );
        final guessed = CategoryGuesser.matchCategory(
          ParsedMessage(
            amount: tx.amount,
            direction: dir,
            confidence: 80,
            merchant: cleanedPayee.isNotEmpty ? cleanedPayee : tx.note,
          ),
          allCats,
          rawBody: tx.note,
        );
        if (guessed != null && !isUncategorizedCategory(guessed)) {
          nextCatId = guessed.id;
        }
      }

      if (nextCatId == null || nextCatId == tx.categoryId) continue;

      await db.updateTransaction(
        id: tx.id,
        type: tx.type,
        amount: tx.amount,
        accountId: tx.accountId,
        toAccountId: tx.toAccountId,
        categoryId: nextCatId,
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
      updated++;
    }
    return updated;
  }

  /// Resolves the best matched category ID for a pending SMS card (learned
  /// merchant rule first, then `CategoryGuesser` including investments).
  static int? resolveMatchedCategoryId({
    required PendingTxnRow pending,
    required List<CategoryRow> allCats,
    required List<MerchantRuleRow> rules,
    Map<String, String> customAliases = const {},
  }) {
    final amount = pending.parsedAmount;
    final direction = pending.parsedDirection;
    if (amount == null || direction == null) return null;

    final kind = direction == TxDirection.credit
        ? CategoryKind.income
        : CategoryKind.expense;
    final catById = {for (final c in allCats) c.id: c};

    for (final r in rules) {
      final cat = catById[r.categoryId];
      if (cat == null || cat.kind != kind || cat.isArchived) continue;
      if (isUncategorizedCategory(cat)) continue;
      if (matchesPattern(
        pattern: r.matchPattern,
        payee: pending.parsedMerchant,
        note: pending.rawBody,
        customAliases: customAliases,
      )) {
        return cat.id;
      }
    }

    final cleaned = MerchantAlias.clean(
      pending.parsedMerchant,
      customAliases: customAliases,
    );
    final guessed = CategoryGuesser.matchCategory(
      ParsedMessage(
        amount: amount,
        direction: direction,
        confidence: pending.confidence,
        merchant: cleaned.isNotEmpty ? cleaned : pending.parsedMerchant,
      ),
      allCats,
      rawBody: pending.rawBody,
    );
    if (guessed != null && !isUncategorizedCategory(guessed)) {
      return guessed.id;
    }
    return null;
  }

  /// Bulk-approves every `PendingStatus.pending` card that has an account and
  /// a confidently matched category (learned rule or `CategoryGuesser`).
  ///
  /// Runs inside a single SQLite transaction so Drift only emits once at the
  /// end instead of triggering hundreds of full UI rebuilds mid-loop.
  static Future<BulkApproveResult> bulkApproveMatched(
    AppDatabase db,
    List<PendingTxnRow> pending, {
    int? fallbackAccountId,
    List<CategoryRow>? categories,
    List<MerchantRuleRow>? rules,
    Map<String, String>? customAliases,
    Set<int>? validAccountIds,
  }) async {
    final aliases = customAliases ?? await MerchantAliasStore.load();
    final allCats =
        categories ??
        [
          ...await db.watchCategories(CategoryKind.expense).first,
          ...await db.watchCategories(CategoryKind.income).first,
        ];
    final loadedRules = rules ?? await db.watchMerchantRules().first;
    final modeId = await db.activeModeId();

    var approved = 0;
    var skippedNoAccount = 0;
    var skippedNoCategory = 0;
    var skippedOther = 0;
    String? firstError;

    await db.transaction(() async {
      for (final p in pending) {
        if (p.status != PendingStatus.pending) continue;
        if (p.parsedAmount == null ||
            p.parsedDirection == null ||
            p.createdTransactionId != null) {
          skippedOther++;
          continue;
        }
        final rawAccountId = p.matchedAccountId;
        final accountId =
            (rawAccountId != null &&
                (validAccountIds == null ||
                    validAccountIds.contains(rawAccountId)))
            ? rawAccountId
            : fallbackAccountId;
        if (accountId == null) {
          skippedNoAccount++;
          continue;
        }
        final catId = resolveMatchedCategoryId(
          pending: p,
          allCats: allCats,
          rules: loadedRules,
          customAliases: aliases,
        );
        if (catId == null) {
          skippedNoCategory++;
          continue;
        }
        final cleaned = MerchantAlias.clean(
          p.parsedMerchant,
          customAliases: aliases,
        );
        try {
          await db.approvePending(
            p.id,
            categoryId: catId,
            accountId: accountId,
            autoFilled: true,
            payee: cleaned.isEmpty ? null : cleaned,
            modeId: modeId,
          );
          approved++;
        } on Object catch (e) {
          skippedOther++;
          firstError ??= e.toString();
        }
      }
    });

    return BulkApproveResult(
      approved: approved,
      skippedNoAccount: skippedNoAccount,
      skippedNoCategory: skippedNoCategory,
      skippedOther: skippedOther,
      firstError: firstError,
    );
  }

  /// Moves all remaining `PendingStatus.pending` cards with an account into
  /// `Uncategorized` / `Uncategorized Income` so the inbox clears immediately.
  ///
  /// Runs inside a single SQLite transaction so moving hundreds of SMS cards
  /// completes quickly with a single UI update.
  static Future<BulkApproveResult> bulkMoveToUncategorized(
    AppDatabase db,
    List<PendingTxnRow> pending, {
    int? fallbackAccountId,
    List<CategoryRow>? categories,
    List<MerchantRuleRow>? rules,
    Map<String, String>? customAliases,
    Set<int>? validAccountIds,
  }) async {
    final aliases = customAliases ?? await MerchantAliasStore.load();
    final expenseUncatId = await ensureUncategorizedCategory(
      db,
      CategoryKind.expense,
    );
    final incomeUncatId = await ensureUncategorizedCategory(
      db,
      CategoryKind.income,
    );
    final allCats =
        categories ??
        [
          ...await db.watchCategories(CategoryKind.expense).first,
          ...await db.watchCategories(CategoryKind.income).first,
        ];
    final loadedRules = rules ?? await db.watchMerchantRules().first;
    final modeId = await db.activeModeId();

    var approved = 0;
    var skippedNoAccount = 0;
    var skippedOther = 0;
    String? firstError;

    await db.transaction(() async {
      for (final p in pending) {
        if (p.status != PendingStatus.pending) continue;
        if (p.parsedAmount == null ||
            p.parsedDirection == null ||
            p.createdTransactionId != null) {
          skippedOther++;
          continue;
        }
        final rawAccountId = p.matchedAccountId;
        final accountId =
            (rawAccountId != null &&
                (validAccountIds == null ||
                    validAccountIds.contains(rawAccountId)))
            ? rawAccountId
            : fallbackAccountId;
        if (accountId == null) {
          skippedNoAccount++;
          continue;
        }
        final matched = resolveMatchedCategoryId(
          pending: p,
          allCats: allCats,
          rules: loadedRules,
          customAliases: aliases,
        );
        final fallbackCat = p.parsedDirection == TxDirection.credit
            ? incomeUncatId
            : expenseUncatId;
        final cleaned = MerchantAlias.clean(
          p.parsedMerchant,
          customAliases: aliases,
        );
        try {
          await db.approvePending(
            p.id,
            categoryId: matched ?? fallbackCat,
            accountId: accountId,
            autoFilled: true,
            payee: cleaned.isEmpty ? null : cleaned,
            modeId: modeId,
          );
          approved++;
        } on Object catch (e) {
          skippedOther++;
          firstError ??= e.toString();
        }
      }
    });

    return BulkApproveResult(
      approved: approved,
      skippedNoAccount: skippedNoAccount,
      skippedOther: skippedOther,
      firstError: firstError,
    );
  }

  /// Dismisses all `PendingStatus.duplicate` cards and returns their IDs for Undo.
  static Future<List<int>> dismissAllDuplicates(
    AppDatabase db,
    List<PendingTxnRow> pending,
  ) async {
    final dismissedIds = <int>[];
    await db.transaction(() async {
      for (final p in pending) {
        if (p.status != PendingStatus.duplicate) continue;
        await db.setPendingStatus(p.id, PendingStatus.dismissed);
        dismissedIds.add(p.id);
      }
    });
    return dismissedIds;
  }
}
