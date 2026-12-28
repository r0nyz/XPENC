import '../../core/money.dart';
import '../../core/permissions/app_permissions.dart';
import '../../data/database.dart';
import '../../data/modes_db.dart';
import '../../data/tables.dart';
import 'parser/bank_message.dart';
import 'parser/bank_templates.dart';
import 'parser/category_guesser.dart';
import 'parser/investment_detector.dart';
import 'parser/message_parser.dart';
import 'sms_inbox.dart';

/// Summary of an automated past-SMS onboarding/sync run.
class AutoSmsResult {
  const AutoSmsResult({
    this.sendersEnabled = 0,
    this.accountsCreated = 0,
    this.scanned = 0,
    this.ingested = 0,
    this.autoPosted = 0,
    this.needsReview = 0,
    this.balancesSynced = 0,
    this.investmentsDetected = 0,
    this.reason,
  });

  final int sendersEnabled;
  final int accountsCreated;
  final int scanned;
  final int ingested;
  final int autoPosted;
  final int needsReview;
  final int balancesSynced;
  final int investmentsDetected;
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
    this.suggestedInvestment,
  });

  final PendingTxnRow pending;
  final ParsedMessage parsed;
  final bool createdAccount;
  final int? suggestedCategoryId;
  final String suggestedProfile;
  final InvestmentMatch? suggestedInvestment;
}

/// Automates XPENC's SMS reader end-to-end (100% on-device):
/// - discovers and enables bank senders seen in the last 90 days
/// - scans past 90 days of SMS in batches (no 500-msg cutoff)
/// - auto-creates missing bank/credit-card accounts using bank + last 4 digits
/// - computes opening balances from the latest SMS `availableBalance`
/// - auto-categorizes & posts confident transactions with Undo and
///   `Personal`/`Work` profile tags
/// - handles live incoming SMS so the quick popup opens with pre-fills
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

  /// Full one-tap setup: discover senders -> scan past [window] -> create
  /// accounts -> auto-post confident entries -> sync opening balances.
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

    // 2) Scan past 90 days in chronological batches.
    var cursorSince = sinceStart;
    var scanned = 0;
    var ingested = 0;
    var autoPosted = 0;
    var needsReview = 0;
    var accountsCreated = 0;
    var investmentsDetected = 0;
    DateTime? latestProcessed;

    // Remember newly created account IDs and the latest SMS balance seen per
    // account so openingBalance can be derived right after auto-posting.
    final createdAccountIds = <int>{};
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

        final investment = InvestmentDetector.detect(
          parsed,
          rawBody: msg.body,
        );
        if (investment != null) {
          investmentsDetected++;
          await _ensureInvestmentCategoryFor(
            investment: investment,
            allCats: allCats,
          );
        }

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
            createdAccountIds.add(matchedAccountId);
            accountsCreated++;
          }

          if (parsed.availableBalance != null) {
            final prev = latestBalanceByAccount[matchedAccountId];
            if (prev == null || msg.receivedAt.isAfter(prev.at)) {
              latestBalanceByAccount[matchedAccountId] = (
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
      // Move strictly past the batch tail (minus 0s; ingest is idempotent via
      // dedupeKey so overlapping boundary messages are harmless).
      if (!latestProcessed.isAfter(cursorSince)) break;
      cursorSince = latestProcessed;
    }

    if (latestProcessed != null) {
      await db.setLastMessageScanAt(latestProcessed);
    }

    // 3) Sync opening balances for newly created non-card accounts so their
    //    current balance immediately matches the latest SMS balance.
    var balancesSynced = 0;
    if (createdAccountIds.isNotEmpty) {
      final accounts = await db.watchAccounts().first;
      final txns = await db.watchTransactions().first;
      for (final id in createdAccountIds) {
        final latest = latestBalanceByAccount[id];
        if (latest == null) continue;
        final acc = accounts.where((a) => a.id == id).firstOrNull;
        if (acc == null || acc.type == AccountType.card) continue;

        var netDelta = const Money.zero();
        for (final t in txns) {
          if (t.accountId != id && t.toAccountId != id) continue;
          switch (t.type) {
            case TxType.income:
            case TxType.personIn:
            case TxType.correctionIn:
              if (t.accountId == id) netDelta += t.amount;
            case TxType.expense:
            case TxType.personOut:
            case TxType.correctionOut:
              if (t.accountId == id) netDelta -= t.amount;
            case TxType.transfer:
              if (t.accountId == id) netDelta -= t.amount;
              if (t.toAccountId == id) netDelta += t.toAmount ?? t.amount;
          }
        }
        final opening = latest.balance - netDelta;
        await db.setAccountOpeningBalance(id, opening);
        balancesSynced++;
      }
    }

    return AutoSmsResult(
      sendersEnabled: sendersEnabled,
      accountsCreated: accountsCreated,
      scanned: scanned,
      ingested: ingested,
      autoPosted: autoPosted,
      needsReview: needsReview,
      balancesSynced: balancesSynced,
      investmentsDetected: investmentsDetected,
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
  Future<IncomingSmsOutcome?> ingestIncomingSms(RawMessage msg) async {
    final parsed = parser.parse(msg);
    if (parsed is! ParsedMessage) return null;

    final rules = await db.watchSenderRules().first;
    final bankName = _bankNameFor(msg.sender, rules);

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
        // Initialize opening balance from the SMS balance, adjusted for this
        // transaction once the user saves it (or immediately if known).
        if (parsed.availableBalance != null) {
          final acc = (await db.watchAccounts().first)
              .where((a) => a.id == matchedAccountId)
              .firstOrNull;
          if (acc != null && acc.type != AccountType.card) {
            final adjustment = parsed.direction == TxDirection.credit
                ? -parsed.amount
                : parsed.amount;
            await db.setAccountOpeningBalance(
              matchedAccountId,
              parsed.availableBalance! + adjustment,
            );
          }
        }
      }
    }

    final pendingId = await db.ingestMessage(msg, parsed);
    if (pendingId == null) return null;
    if (matchedAccountId != null) {
      await db.setPendingMatchedAccount(pendingId, matchedAccountId);
    }

    final pending = await db.pendingById(pendingId);
    if (pending == null) return null;

    final investment = InvestmentDetector.detect(parsed, rawBody: msg.body);

    // Determine best category suggestion: learned merchant rule first, then
    // offline keyword guesser.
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
      if (suggestedCategoryId == null && investment != null) {
        suggestedCategoryId = await _ensureInvestmentCategoryFor(
          investment: investment,
          allCats: cats,
        );
      }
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
      suggestedInvestment: investment,
    );
  }

  Future<int?> _ensureInvestmentCategoryFor({
    required InvestmentMatch investment,
    required List<CategoryRow> allCats,
  }) async {
    final kind = investment.isCredit
        ? CategoryKind.income
        : CategoryKind.expense;
    final name = investment.isCredit
        ? (investment.kind == InvestmentKind.redemption
              ? CategoryGuesser.investmentReturnsCategoryName
              : 'Interest')
        : CategoryGuesser.investmentsCategoryName;
    final target = name.toLowerCase();
    for (final c in allCats) {
      if (c.kind == kind &&
          !c.isArchived &&
          c.name.trim().toLowerCase() == target) {
        return c.id;
      }
    }
    final existing = await db.watchCategories(kind).first;
    for (final c in existing) {
      if (!c.isArchived && c.name.trim().toLowerCase() == target) {
        if (!allCats.any((e) => e.id == c.id)) allCats.add(c);
        return c.id;
      }
    }
    final id = await db.addCategory(
      name: name,
      kind: kind,
      colorValue: investment.isCredit ? 0xFF059669 : 0xFF4F46E5,
      iconKey: 'stocks',
    );
    final created = await db.categoryById(id);
    if (created != null && !allCats.any((e) => e.id == created.id)) {
      allCats.add(created);
    }
    return id;
  }

  Future<bool> _trySmartPost({
    required PendingTxnRow card,
    required ParsedMessage parsed,
    required String rawBody,
    required int? matchedAccountId,
    required List<CategoryRow> categories,
    required ({int personalId, int workId}) profiles,
  }) async {
    if (parsed.confidence < kAutoApproveMinConfidence) return false;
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
