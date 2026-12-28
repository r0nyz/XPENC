import '../../core/money.dart';
import '../../core/permissions/app_permissions.dart';
import '../../data/database.dart';
import '../../data/modes_db.dart';
import '../../data/tables.dart';
import 'parser/bank_message.dart';
import 'parser/bank_templates.dart';
import 'parser/category_guesser.dart';
import 'parser/message_parser.dart';
import 'sms_inbox.dart';

/// A detected difference between an account's current XPENC balance and the
/// latest `availableBalance` reported by a bank SMS (e.g. salary or transfer).
class SmsBalanceMismatch {
  const SmsBalanceMismatch({
    required this.accountId,
    required this.accountName,
    required this.ledgerBalance,
    required this.bankBalance,
    this.smsDate,
  });

  final int accountId;
  final String accountName;
  final Money ledgerBalance;
  final Money bankBalance;
  final DateTime? smsDate;

  /// Positive when the bank reports more than XPENC; negative when less.
  Money get difference => bankBalance - ledgerBalance;
}

/// Summary of an automated past-SMS onboarding/sync run.
class AutoSmsResult {
  const AutoSmsResult({
    this.sendersEnabled = 0,
    this.accountsCreated = 0,
    this.scanned = 0,
    this.ingested = 0,
    this.autoPosted = 0,
    this.needsReview = 0,
    this.balanceMismatches = const [],
    this.reason,
  });

  final int sendersEnabled;
  final int accountsCreated;
  final int scanned;
  final int ingested;
  final int autoPosted;
  final int needsReview;
  final List<SmsBalanceMismatch> balanceMismatches;
  final String? reason;

  bool get didRun => reason == null;
}

/// Result of ingesting a single live incoming SMS so the UI can pop up the
/// Category + Personal/Work sheet right away.
class IncomingSmsOutcome {
  const IncomingSmsOutcome({
    required this.pending,
    required this.parsed,
    required this.createdAccount,
    this.suggestedCategoryId,
    this.suggestedProfile = CategoryGuesser.personalProfile,
  });

  final PendingTxnRow pending;
  final ParsedMessage parsed;
  final bool createdAccount;
  final int? suggestedCategoryId;
  final String suggestedProfile;
}

/// Automates XPENC's SMS reader end-to-end (100% on-device):
/// - discovers and enables bank senders seen in the last 90 days
/// - scans past 90 days of SMS in batches (no 500-msg cutoff)
/// - auto-creates missing bank/credit-card accounts using bank + last 4 digits
///   (starting at ₹0 so you set your real balance once — never overwritten
///   silently)
/// - auto-categorizes & posts confident transactions with Undo and
///   `Personal`/`Work` profile tags
/// - cross-checks any SMS carrying `availableBalance` (e.g. salary / self
///   transfer) against the account's XPENC balance and surfaces mismatches
///   so you choose whether to post a Correction
class AutoSmsService {
  const AutoSmsService({
    required this.db,
    required this.inbox,
    this.parser = const MessageParser(),
  });

  final AppDatabase db;
  final SmsInbox inbox;
  final MessageParser parser;

  /// Default past-SMS lookback requested by the user.
  static const defaultWindow = Duration(days: 90);
  static const _batchSize = 500;
  static const _maxBatches = 10;

  /// Ignore sub-rupee rounding differences when cross-checking balances.
  static const defaultBalanceTolerance = Money(100);

  static const _accountPalette = <int>[
    0xFF2563EB, // blue
    0xFF0D9488, // teal
    0xFF7C3AED, // violet
    0xFFDB2777, // pink
    0xFFEA580C, // orange
    0xFF4F46E5, // indigo
    0xFF059669, // emerald
    0xFFB45309, // amber
  ];

  /// Compares [bankBalance] from an SMS against [accountId]'s current XPENC
  /// ledger balance (resolving linked debit cards to their parent bank).
  /// Returns `null` for credit cards, missing accounts, or matching balances.
  static Future<SmsBalanceMismatch?> checkAccountBalance(
    AppDatabase db, {
    required int accountId,
    required Money bankBalance,
    DateTime? smsDate,
    Money tolerance = defaultBalanceTolerance,
  }) async {
    final all = await db.watchAccounts().first;
    final byId = {for (final a in all) a.id: a};
    final raw = byId[accountId];
    if (raw == null) return null;
    final account = raw.linkedAccountId == null
        ? raw
        : (byId[raw.linkedAccountId!] ?? raw);
    // Credit card SMS typically show available credit limit, not bank balance.
    if (account.type == AccountType.card || account.linkedAccountId != null) {
      return null;
    }
    final diff = (bankBalance - account.currentBalance).abs;
    if (diff <= tolerance) return null;
    return SmsBalanceMismatch(
      accountId: account.id,
      accountName: account.name,
      ledgerBalance: account.currentBalance,
      bankBalance: bankBalance,
      smsDate: smsDate,
    );
  }

  /// Scans recent bank SMS (last [window]) and returns any bank accounts whose
  /// XPENC balance differs from the newest `availableBalance` reported by SMS.
  /// Read-only — never changes balances without user confirmation.
  Future<List<SmsBalanceMismatch>> crossCheckBalancesFromSms({
    Duration window = defaultWindow,
  }) async {
    if (!await inbox.declared()) return const [];
    if (await inbox.permission() != PermissionState.granted) return const [];

    final rules = await db.watchSenderRules().first;
    final tracked = [
      for (final r in rules)
        if (r.enabled) r.senderPattern,
    ];
    if (tracked.isEmpty) return const [];

    final accounts = await db.watchAccounts().first;
    final byId = {for (final a in accounts) a.id: a};
    final since = DateTime.now().subtract(window);
    final messages = await inbox.messages(
      since: since,
      senders: tracked,
      limit: _batchSize,
      newestFirst: true,
    );

    final latestByAccount = <int, ({DateTime at, Money balance})>{};
    for (final msg in messages) {
      if (!tracksSender(msg.sender, tracked)) continue;
      final parsed = parser.parse(msg);
      if (parsed is! ParsedMessage) continue;
      final bal = parsed.availableBalance;
      final hint = parsed.accountHint;
      if (bal == null || hint == null) continue;

      final matched = await db.accountByLast4(hint);
      if (matched == null) continue;
      final target = matched.linkedAccountId == null
          ? matched
          : (byId[matched.linkedAccountId!] ?? matched);
      if (target.type == AccountType.card) continue;

      final prev = latestByAccount[target.id];
      if (prev == null || msg.receivedAt.isAfter(prev.at)) {
        latestByAccount[target.id] = (at: msg.receivedAt, balance: bal);
      }
    }

    final mismatches = <SmsBalanceMismatch>[];
    for (final entry in latestByAccount.entries) {
      final mismatch = await checkAccountBalance(
        db,
        accountId: entry.key,
        bankBalance: entry.value.balance,
        smsDate: entry.value.at,
      );
      if (mismatch != null) mismatches.add(mismatch);
    }
    return mismatches;
  }

  /// Full one-tap setup: discover senders -> scan past [window] -> create
  /// accounts -> auto-post confident entries -> return any SMS balance
  /// mismatches for the user to confirm (never overwrites balances silently).
  Future<AutoSmsResult> runAutoSetup({
    Duration window = defaultWindow,
    bool autoPostConfident = true,
  }) async {
    if (!await inbox.declared()) {
      return const AutoSmsResult(reason: 'Not supported in this build');
    }
    if (await inbox.permission() != PermissionState.granted) {
      final after = await inbox.requestPermission();
      if (after != PermissionState.granted) {
        return const AutoSmsResult(reason: 'SMS permission not granted');
      }
    }

    await db.setMessageCaptureEnabled(true);
    if (autoPostConfident) await db.setAutoApprove(true);

    final now = DateTime.now();
    final sinceStart = now.subtract(window);

    // 1) Auto-discover & enable recognized bank senders.
    final sendersEnabled = await discoverAndEnableSenders(since: sinceStart);
    final rules = await db.watchSenderRules().first;
    final tracked = [
      for (final r in rules)
        if (r.enabled) r.senderPattern,
    ];
    if (tracked.isEmpty) {
      return const AutoSmsResult(
        reason: 'No bank senders found in the last 90 days',
      );
    }

    // Ensure Personal & Work profile tags exist up front.
    final profiles = await db.ensureProfileTags();
    final expenseCats = await db.watchCategories(CategoryKind.expense).first;
    final incomeCats = await db.watchCategories(CategoryKind.income).first;
    final allCats = <CategoryRow>[...expenseCats, ...incomeCats];
    var accounts = await db.watchAccounts().first;

    // 2) Scan past 90 days in chronological batches.
    var cursorSince = sinceStart;
    var scanned = 0;
    var ingested = 0;
    var autoPosted = 0;
    var needsReview = 0;
    var accountsCreated = 0;
    DateTime? latestProcessed;

    // Track the newest `availableBalance` reported by bank SMS per account so
    // we can offer a clean cross-check summary after posting (never silent).
    final latestBalanceByAccount = <int, ({DateTime at, Money balance})>{};

    for (var batch = 0; batch < _maxBatches; batch++) {
      final messages = await inbox.messages(
        since: cursorSince,
        senders: tracked,
        limit: _batchSize,
        newestFirst: false,
      );
      if (messages.isEmpty) break;
      scanned += messages.length;

      for (final msg in messages) {
        if (!tracksSender(msg.sender, tracked)) continue;

        final parsed = parser.parse(msg);
        if (parsed is! ParsedMessage) continue;

        // Auto-create account if last4 is present and doesn't exist yet.
        int? matchedAccountId;
        if (parsed.accountHint != null) {
          final existing = await db.accountByLast4(parsed.accountHint!);
          if (existing != null) {
            matchedAccountId = existing.id;
          } else {
            final bankName = _bankNameFor(msg.sender, rules);
            matchedAccountId = await _createAccountForSms(
              bankName: bankName,
              last4: parsed.accountHint!,
              body: msg.body,
            );
            accountsCreated++;
            accounts = await db.watchAccounts().first;
          }
        } else {
          // Many UPI debit SMS omit account last-4 digits; safely fall back
          // when this bank has exactly one active non-card account.
          matchedAccountId = _fallbackAccountForSender(
            msg.sender,
            rules,
            accounts,
          );
        }

        if (matchedAccountId != null && parsed.availableBalance != null) {
          final targetId = _resolveBankAccountId(matchedAccountId, accounts);
          if (targetId != null) {
            final prev = latestBalanceByAccount[targetId];
            if (prev == null || msg.receivedAt.isAfter(prev.at)) {
              latestBalanceByAccount[targetId] = (
                at: msg.receivedAt,
                balance: parsed.availableBalance!,
              );
            }
          }
        }

        final pendingId = await db.ingestMessage(msg, parsed);
        if (pendingId == null) continue;
        ingested++;

        if (matchedAccountId != null) {
          await db.setPendingMatchedAccount(pendingId, matchedAccountId);
        }

        final card = await db.pendingById(pendingId);
        if (card == null) continue;

        final posted = autoPostConfident
            ? await _trySmartPost(
                card: card,
                parsed: parsed,
                rawBody: msg.body,
                matchedAccountId: matchedAccountId,
                categories: allCats,
                profiles: profiles,
              )
            : false;

        if (posted) {
          autoPosted++;
        } else if (card.status == PendingStatus.pending) {
          needsReview++;
        }
      }

      latestProcessed = messages.last.receivedAt;
      if (messages.length < _batchSize) break;
      if (!latestProcessed.isAfter(cursorSince)) break;
      cursorSince = latestProcessed;
    }

    if (latestProcessed != null) {
      await db.setLastMessageScanAt(latestProcessed);
    }

    // 3) Cross-check balances without overwriting them automatically.
    final mismatches = <SmsBalanceMismatch>[];
    for (final entry in latestBalanceByAccount.entries) {
      final mismatch = await checkAccountBalance(
        db,
        accountId: entry.key,
        bankBalance: entry.value.balance,
        smsDate: entry.value.at,
      );
      if (mismatch != null) mismatches.add(mismatch);
    }

    return AutoSmsResult(
      sendersEnabled: sendersEnabled,
      accountsCreated: accountsCreated,
      scanned: scanned,
      ingested: ingested,
      autoPosted: autoPosted,
      needsReview: needsReview,
      balanceMismatches: mismatches,
    );
  }

  /// Sweeps cards currently sitting in Review Inbox (`PendingStatus.pending`)
  /// and auto-posts every card where both a category (learned rule, custom
  /// category name, or expanded keywords) and a bank account match safely.
  /// Never touches duplicates, screenshots, or account opening balances.
  Future<({int posted, int remaining, List<SmsBalanceMismatch> balanceMismatches})>
      autoCategorizePending() async {
    final allPending = await db.watchAllPendingTxns().first;
    final profiles = await db.ensureProfileTags();
    final expenseCats = await db.watchCategories(CategoryKind.expense).first;
    final incomeCats = await db.watchCategories(CategoryKind.income).first;
    final allCats = <CategoryRow>[...expenseCats, ...incomeCats];
    final rules = await db.watchSenderRules().first;
    final accounts = await db.watchAccounts().first;

    var posted = 0;
    var remaining = 0;
    final latestBalanceByAccount = <int, ({DateTime at, Money balance})>{};

    for (final card in allPending) {
      if (card.status != PendingStatus.pending) continue;
      if (card.source == MessageSourceKind.screenshot) {
        remaining++;
        continue;
      }

      final amount = card.parsedAmount;
      final direction = card.parsedDirection;
      if (amount == null || direction == null) {
        remaining++;
        continue;
      }

      final parsed = ParsedMessage(
        amount: amount,
        direction: direction,
        accountHint: card.parsedAccountHint,
        merchant: card.parsedMerchant,
        reference: card.parsedRef,
        availableBalance: card.parsedBalance,
        confidence: card.confidence,
      );

      int? matchedAccountId = card.matchedAccountId;
      if (matchedAccountId == null && parsed.accountHint != null) {
        matchedAccountId = (await db.accountByLast4(parsed.accountHint!))?.id;
      }
      matchedAccountId ??= _fallbackAccountForSender(
        card.sender,
        rules,
        accounts,
      );
      if (matchedAccountId != null && card.matchedAccountId == null) {
        await db.setPendingMatchedAccount(card.id, matchedAccountId);
      }

      if (matchedAccountId != null && parsed.availableBalance != null) {
        final targetId = _resolveBankAccountId(matchedAccountId, accounts);
        if (targetId != null) {
          final prev = latestBalanceByAccount[targetId];
          if (prev == null || card.receivedAt.isAfter(prev.at)) {
            latestBalanceByAccount[targetId] = (
              at: card.receivedAt,
              balance: parsed.availableBalance!,
            );
          }
        }
      }

      final didPost = await _trySmartPost(
        card: card,
        parsed: parsed,
        rawBody: card.rawBody,
        matchedAccountId: matchedAccountId,
        categories: allCats,
        profiles: profiles,
      );
      if (didPost) {
        posted++;
      } else {
        remaining++;
      }
    }

    final mismatches = <SmsBalanceMismatch>[];
    for (final entry in latestBalanceByAccount.entries) {
      final mismatch = await checkAccountBalance(
        db,
        accountId: entry.key,
        bankBalance: entry.value.balance,
        smsDate: entry.value.at,
      );
      if (mismatch != null) mismatches.add(mismatch);
    }

    return (
      posted: posted,
      remaining: remaining,
      balanceMismatches: mismatches,
    );
  }

  /// Scans recent inbox senders and automatically enables any non-promotional
  /// sender that matches a known bank template or sends parseable bank SMS.
  Future<int> discoverAndEnableSenders({required DateTime since}) async {
    final existing = await db.watchSenderRules().first;
    final byPattern = {
      for (final r in existing) r.senderPattern.toUpperCase(): r,
    };

    var enabledCount = 0;
    final senders = await inbox.senders(since: since);
    for (final s in senders) {
      if (isPromotionalSender(s.sender)) continue;
      final code = normalizeSenderPattern(s.sender);
      if (code == null) continue;

      final known = templateForSender(s.sender);
      final looksLikePayment = s.samples.any(
        (body) =>
            parser.parse(
              RawMessage(body: body, sender: s.sender, receivedAt: s.last),
            )
            is ParsedMessage,
      );
      if (known == null &&
          (!looksLikePayment || !MessageParser.looksLikeBankSender(s.sender))) {
        continue;
      }

      final existingRule = byPattern[code.toUpperCase()];
      if (existingRule != null) {
        if (!existingRule.enabled && (looksLikePayment || known != null)) {
          await db.setSenderRuleEnabled(existingRule.id, true);
          enabledCount++;
        }
      } else if (looksLikePayment) {
        await db.addSenderRule(code, known?.bank ?? code);
        byPattern[code.toUpperCase()] = (await db.watchSenderRules().first)
            .firstWhere((r) => r.senderPattern.toUpperCase() == code);
        enabledCount++;
      }
    }
    return enabledCount;
  }

  /// Processes a single live incoming SMS (from `SmsIncomingReceiver`) and
  /// returns the ingested card + pre-selected category/profile for the popup.
  /// Never touches account balances before the user actually saves — the
  /// cross-check runs right after saving instead.
  Future<IncomingSmsOutcome?> ingestIncomingSms(RawMessage msg) async {
    final parsed = parser.parse(msg);
    if (parsed is! ParsedMessage) return null;

    final rules = await db.watchSenderRules().first;
    final bankName = _bankNameFor(msg.sender, rules);
    final accounts = await db.watchAccounts().first;

    var createdAccount = false;
    int? matchedAccountId;
    if (parsed.accountHint != null) {
      final existing = await db.accountByLast4(parsed.accountHint!);
      if (existing != null) {
        matchedAccountId = existing.id;
      } else {
        matchedAccountId = await _createAccountForSms(
          bankName: bankName,
          last4: parsed.accountHint!,
          body: msg.body,
        );
        createdAccount = true;
      }
    } else {
      matchedAccountId = _fallbackAccountForSender(
        msg.sender,
        rules,
        accounts,
      );
    }

    final pendingId = await db.ingestMessage(msg, parsed);
    if (pendingId == null) return null;
    if (matchedAccountId != null) {
      await db.setPendingMatchedAccount(pendingId, matchedAccountId);
    }

    final pending = await db.pendingById(pendingId);
    if (pending == null) return null;

    final kind = parsed.direction == TxDirection.credit
        ? CategoryKind.income
        : CategoryKind.expense;
    int? suggestedCategoryId;
    final rule = await db.suggestMerchantRule(parsed.merchant);
    if (rule != null) {
      final cat = await db.categoryById(rule.categoryId);
      if (cat != null && cat.kind == kind && !cat.isArchived) {
        suggestedCategoryId = cat.id;
      }
    }
    if (suggestedCategoryId == null) {
      final cats = await db.watchCategories(kind).first;
      suggestedCategoryId = CategoryGuesser.matchCategory(
        parsed,
        cats,
        rawBody: msg.body,
      )?.id;
    }

    final suggestedProfile = CategoryGuesser.guessProfileName(
      parsed,
      rawBody: msg.body,
    );

    return IncomingSmsOutcome(
      pending: pending,
      parsed: parsed,
      createdAccount: createdAccount,
      suggestedCategoryId: suggestedCategoryId,
      suggestedProfile: suggestedProfile,
    );
  }

  /// Minimum confidence required to auto-post. Verified Indian bank sender
  /// IDs start at 60 (40 base + 20 bank sender), so UPI alerts without `last4`
  /// can still auto-post when both account and category match cleanly.
  static const _verifiedBankMinConfidence = 60;

  Future<bool> _trySmartPost({
    required PendingTxnRow card,
    required ParsedMessage parsed,
    required String rawBody,
    required int? matchedAccountId,
    required List<CategoryRow> categories,
    required ({int personalId, int workId}) profiles,
  }) async {
    final minConfidence = MessageParser.looksLikeBankSender(card.sender)
        ? _verifiedBankMinConfidence
        : kAutoApproveMinConfidence;
    if (parsed.confidence < minConfidence) return false;
    if (card.status == PendingStatus.duplicate) return false;
    if (card.source == MessageSourceKind.screenshot) return false;

    final expectedKind = parsed.direction == TxDirection.credit
        ? CategoryKind.income
        : CategoryKind.expense;

    int? categoryId;
    int? appliedRuleId;
    int? accountId = matchedAccountId ?? card.matchedAccountId;

    final rule = await db.findMerchantRule(parsed.merchant);
    if (rule != null) {
      final cat = await db.categoryById(rule.categoryId);
      if (cat != null && cat.kind == expectedKind && !cat.isArchived) {
        categoryId = cat.id;
        appliedRuleId = rule.id;
        accountId ??= rule.accountId;
      }
    }

    if (categoryId == null) {
      final guessed = CategoryGuesser.matchCategory(
        parsed,
        categories,
        rawBody: rawBody,
      );
      if (guessed != null) categoryId = guessed.id;
    }

    if (categoryId == null || accountId == null) return false;

    try {
      final modeId = await db.activeModeId();
      final txId = await db.approvePending(
        card.id,
        categoryId: categoryId,
        accountId: accountId,
        autoFilled: true,
        appliedRuleId: appliedRuleId,
        modeId: modeId,
      );
      final profileName = CategoryGuesser.guessProfileName(
        parsed,
        rawBody: rawBody,
      );
      final profileTagId = profileName == CategoryGuesser.workProfile
          ? profiles.workId
          : profiles.personalId;
      await db.applyStartingTags(txId, modeId);
      final existingTags = (await db.tagIdsForTransaction(txId)).toSet();
      await db.setTransactionTags(txId, {...existingTags, profileTagId});
      return true;
    } on ArgumentError {
      return false;
    }
  }

  /// Resolves a linked debit card to its parent bank account ID, or returns
  /// `null` for standalone credit cards whose SMS shows credit limit instead.
  static int? _resolveBankAccountId(int accountId, List<AccountRow> accounts) {
    final byId = {for (final a in accounts) a.id: a};
    final raw = byId[accountId];
    if (raw == null) return null;
    final target = raw.linkedAccountId == null
        ? raw
        : (byId[raw.linkedAccountId!] ?? raw);
    if (target.type == AccountType.card || target.linkedAccountId != null) {
      return null;
    }
    return target.id;
  }

  /// Fallback when an SMS omits account last-4 digits: match if the user has
  /// exactly one active non-card bank account with the sender's bank name.
  static int? _fallbackAccountForSender(
    String sender,
    List<SenderRuleRow> rules,
    List<AccountRow> accounts,
  ) {
    final bankName = _bankNameFor(sender, rules).trim().toLowerCase();
    if (bankName.isEmpty) return null;
    final matches = [
      for (final a in accounts)
        if (!a.isArchived &&
            a.type == AccountType.bank &&
            a.linkedAccountId == null &&
            (a.bankName ?? '').trim().toLowerCase() == bankName)
          a,
    ];
    return matches.length == 1 ? matches.single.id : null;
  }

  Future<int> _createAccountForSms({
    required String bankName,
    required String last4,
    required String body,
  }) async {
    final existing = await db.watchAccounts().first;
    final color = _accountPalette[existing.length % _accountPalette.length];
    final isCard = CategoryGuesser.isCreditCardMessage(body);
    final label = isCard ? '$bankName Card ••$last4' : '$bankName ••$last4';
    final name = label.length <= 60 ? label : label.substring(0, 60);

    return db.addAccount(
      name: name,
      type: isCard ? AccountType.card : AccountType.bank,
      cardKind: isCard ? CardKind.credit : null,
      bankName: bankName,
      last4: last4,
      colorValue: color,
      iconKey: isCard ? 'card' : 'bank',
      openingBalance: const Money.zero(),
    );
  }

  static String _bankNameFor(String sender, List<SenderRuleRow> rules) {
    final upper = sender.toUpperCase();
    for (final r in rules) {
      if (upper.contains(r.senderPattern.toUpperCase())) return r.bankName;
    }
    return templateForSender(sender)?.bank ??
        normalizeSenderPattern(sender) ??
        sender;
  }
}
