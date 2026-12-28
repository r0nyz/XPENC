import '../../core/money.dart';
import '../../data/database.dart';
import '../../data/tables.dart';
import 'parser/bank_message.dart';

/// Suggested merge of an outgoing debit and an incoming credit into one Transfer.
class TransferPairSuggestion {
  const TransferPairSuggestion({
    required this.debitPendingId,
    required this.creditPendingId,
    required this.amount,
    required this.fromAccountId,
    required this.toAccountId,
    required this.reason,
    required this.isCreditCardBill,
  });

  final int debitPendingId;
  final int creditPendingId;
  final Money amount;
  final int fromAccountId;
  final int toAccountId;
  final String reason;
  final bool isCreditCardBill;
}

/// Detected UPI Autopay / mandate / recurring debit candidate.
class SubscriptionCandidate {
  const SubscriptionCandidate({
    required this.merchant,
    required this.amount,
    required this.lastDate,
    required this.estimatedIntervalDays,
    required this.reason,
    this.isMandateKeyword = false,
  });

  final String merchant;
  final Money amount;
  final DateTime lastDate;
  final int estimatedIntervalDays;
  final String reason;
  final bool isMandateKeyword;
}

/// Links a refund/reversal credit back to an earlier expense transaction.
class RefundLinkSuggestion {
  const RefundLinkSuggestion({
    required this.refundTransactionId,
    required this.originalExpenseId,
    required this.originalCategoryId,
    required this.reason,
  });

  final int refundTransactionId;
  final int originalExpenseId;
  final int? originalCategoryId;
  final String reason;
}

/// Flags when an account's latest bank SMS `Avl Bal` disagrees with XPENC.
class BalanceDriftAlert {
  const BalanceDriftAlert({
    required this.accountId,
    required this.accountName,
    required this.ledgerBalance,
    required this.smsBalance,
    required this.smsAt,
  });

  final int accountId;
  final String accountName;
  final Money ledgerBalance;
  final Money smsBalance;
  final DateTime smsAt;

  /// Positive means SMS shows more money than XPENC; negative means XPENC
  /// is missing an outflow (e.g. unparsed debit or cash withdrawal).
  Money get drift => smsBalance - ledgerBalance;
}

/// Finds matching debit + credit pending SMS cards across different accounts
/// that represent self-transfers or credit-card bill payments.
class SelfTransferPairer {
  const SelfTransferPairer._();

  static final _ccBillRe = RegExp(
    r'credit\s+card\s+bill|cc\s+bill|cc\s+payment|card\s+payment|\bcred\b',
    caseSensitive: false,
  );

  static List<TransferPairSuggestion> findPairs(
    List<PendingTxnRow> pending, {
    Duration fastWindow = const Duration(minutes: 30),
    Duration billWindow = const Duration(hours: 24),
  }) {
    final open = pending
        .where(
          (p) =>
              p.status == PendingStatus.pending &&
              p.parsedAmount != null &&
              p.parsedAmount!.isPositive &&
              p.matchedAccountId != null,
        )
        .toList();

    final debits = open
        .where((p) => p.parsedDirection == TxDirection.debit)
        .toList();
    final credits = open
        .where((p) => p.parsedDirection == TxDirection.credit)
        .toList();

    final usedCredits = <int>{};
    final out = <TransferPairSuggestion>[];

    for (final d in debits) {
      final isCcHint = _ccBillRe.hasMatch('${d.parsedMerchant ?? ''} ${d.rawBody}');
      final maxGap = isCcHint ? billWindow : fastWindow;

      PendingTxnRow? bestCredit;
      Duration? bestGap;
      for (final c in credits) {
        if (usedCredits.contains(c.id)) continue;
        if (c.matchedAccountId == d.matchedAccountId) continue;
        if (c.parsedAmount != d.parsedAmount) continue;

        final gap = d.receivedAt.difference(c.receivedAt).abs();
        if (gap > maxGap) continue;
        if (bestGap == null || gap < bestGap) {
          bestGap = gap;
          bestCredit = c;
        }
      }

      if (bestCredit != null && bestGap != null) {
        usedCredits.add(bestCredit.id);
        final ccMatch =
            isCcHint ||
            _ccBillRe.hasMatch(
              '${bestCredit.parsedMerchant ?? ''} ${bestCredit.rawBody}',
            );
        out.add(
          TransferPairSuggestion(
            debitPendingId: d.id,
            creditPendingId: bestCredit.id,
            amount: d.parsedAmount!,
            fromAccountId: d.matchedAccountId!,
            toAccountId: bestCredit.matchedAccountId!,
            isCreditCardBill: ccMatch,
            reason: ccMatch
                ? 'Likely credit card bill payment (matched within ${bestGap.inMinutes}m)'
                : 'Same amount across two accounts within ${bestGap.inMinutes}m',
          ),
        );
      }
    }
    return out;
  }
}

/// Detects UPI Autopay / mandate alerts and repeated monthly/weekly debits
/// that are good candidates for XPENC Auto recurring rules.
class SubscriptionDetector {
  const SubscriptionDetector._();

  static final _mandateRe = RegExp(
    r'\bautopay\b|auto[\s\-]?debit|\bmandate\b|standing\s+instruction|\bsi\s+debit\b|\bnach\b|\becs\b|subscription\s+renew|recurring\s+payment',
    caseSensitive: false,
  );

  /// Checks whether a single SMS body explicitly describes a mandate/autopay.
  static bool isMandateMessage(String body) => _mandateRe.hasMatch(body);

  /// Scans historical transactions for repeated same-merchant / same-amount
  /// debits with regular cadence (weekly, monthly, quarterly, yearly).
  static List<SubscriptionCandidate> detectFromTransactions(
    List<TransactionRow> transactions,
  ) {
    final grouped = <String, List<TransactionRow>>{};
    for (final tx in transactions) {
      if (tx.type != TxType.expense) continue;
      final merchant = (tx.payee ?? tx.note ?? '').trim().toLowerCase();
      if (merchant.isEmpty) continue;
      final key = '$merchant|${tx.amount.paise}';
      grouped.putIfAbsent(key, () => []).add(tx);
    }

    final candidates = <SubscriptionCandidate>[];
    for (final entries in grouped.values) {
      if (entries.length < 2) continue;
      entries.sort((a, b) => a.date.compareTo(b.date));

      final gaps = <int>[];
      for (var i = 1; i < entries.length; i++) {
        gaps.add(entries[i].date.difference(entries[i - 1].date).inDays);
      }
      final avgGap = (gaps.reduce((a, b) => a + b) / gaps.length).round();

      String? cadence;
      if (avgGap >= 6 && avgGap <= 8) {
        cadence = 'weekly';
      } else if (avgGap >= 25 && avgGap <= 35) {
        cadence = 'monthly';
      } else if (avgGap >= 85 && avgGap <= 96) {
        cadence = 'quarterly';
      } else if (avgGap >= 355 && avgGap <= 375) {
        cadence = 'yearly';
      }
      if (cadence == null) continue;

      final last = entries.last;
      candidates.add(
        SubscriptionCandidate(
          merchant: (last.payee ?? last.note ?? '').trim(),
          amount: last.amount,
          lastDate: last.date,
          estimatedIntervalDays: avgGap,
          reason: '${entries.length} matching debits (~$cadence)',
        ),
      );
    }
    return candidates;
  }

  /// Checks a single incoming SMS for mandate/autopay phrasing.
  static SubscriptionCandidate? fromMessage(
    ParsedMessage parsed,
    String rawBody,
    DateTime receivedAt,
  ) {
    if (parsed.direction != TxDirection.debit) return null;
    if (!isMandateMessage(rawBody)) return null;
    return SubscriptionCandidate(
      merchant: parsed.merchant?.trim().isNotEmpty == true
          ? parsed.merchant!.trim()
          : 'Auto-debit',
      amount: parsed.amount,
      lastDate: receivedAt,
      estimatedIntervalDays: 30,
      isMandateKeyword: true,
      reason: 'UPI Autopay / mandate keyword detected',
    );
  }
}

/// Pairs incoming refund/reversal credits with recent expense transactions so
/// category spending reports can reflect net spend accurately.
class RefundLinker {
  const RefundLinker._();

  static final _refundRe = RegExp(
    r'\brefund(?:ed)?\b|\breversal\b|\breversed\b|\bchargeback\b|failed\s+txn',
    caseSensitive: false,
  );

  static bool looksLikeRefund(String text) => _refundRe.hasMatch(text);

  static List<RefundLinkSuggestion> findLinks(
    List<TransactionRow> transactions, {
    Duration lookback = const Duration(days: 30),
  }) {
    final expenses = transactions
        .where((t) => t.type == TxType.expense)
        .toList();
    final credits = transactions
        .where(
          (t) =>
              t.type == TxType.income &&
              looksLikeRefund('${t.payee ?? ''} ${t.note ?? ''}'),
        )
        .toList();

    final usedExpenses = <int>{};
    final links = <RefundLinkSuggestion>[];

    for (final c in credits) {
      final cText = '${c.payee ?? ''} ${c.note ?? ''}'.toLowerCase();
      TransactionRow? best;
      var bestScore = 0;

      for (final e in expenses) {
        if (usedExpenses.contains(e.id)) continue;
        if (e.accountId != c.accountId) continue;
        if (e.date.isAfter(c.date)) continue;
        final days = c.date.difference(e.date).inDays;
        if (days > lookback.inDays) continue;

        final exactAmount = e.amount == c.amount;
        final samePayee =
            e.payee != null &&
            e.payee!.trim().isNotEmpty &&
            cText.contains(e.payee!.trim().toLowerCase());
        final partialSamePayee =
            samePayee && c.amount.paise <= e.amount.paise;

        int score = 0;
        if (exactAmount && samePayee) {
          score = 100;
        } else if (exactAmount) {
          score = 70;
        } else if (partialSamePayee) {
          score = 60;
        }
        if (score == 0) continue;

        if (score > bestScore || (score == bestScore && e.date.isAfter(best!.date))) {
          bestScore = score;
          best = e;
        }
      }

      if (best != null) {
        usedExpenses.add(best.id);
        links.add(
          RefundLinkSuggestion(
            refundTransactionId: c.id,
            originalExpenseId: best.id,
            originalCategoryId: best.categoryId,
            reason: bestScore >= 100
                ? 'Exact refund matching ${best.payee}'
                : (bestScore >= 70
                      ? 'Exact amount match within ${lookback.inDays}d'
                      : 'Partial refund from ${best.payee}'),
          ),
        );
      }
    }
    return links;
  }
}

/// Compares each non-card account's ledger balance against the newest SMS
/// `availableBalance` reported for that account.
class BalanceDriftChecker {
  const BalanceDriftChecker._();

  static List<BalanceDriftAlert> check({
    required List<AccountRow> accounts,
    required Map<int, ({Money balance, DateTime at})> latestSmsBalances,
    Money tolerance = const Money(100), // ₹1
  }) {
    final alerts = <BalanceDriftAlert>[];
    for (final acc in accounts) {
      if (acc.isArchived || acc.type == AccountType.card) continue;
      final latest = latestSmsBalances[acc.id];
      if (latest == null) continue;
      final diff = (latest.balance - acc.currentBalance).abs;
      if (diff.paise > tolerance.paise) {
        alerts.add(
          BalanceDriftAlert(
            accountId: acc.id,
            accountName: acc.name,
            ledgerBalance: acc.currentBalance,
            smsBalance: latest.balance,
            smsAt: latest.at,
          ),
        );
      }
    }
    return alerts;
  }
}
