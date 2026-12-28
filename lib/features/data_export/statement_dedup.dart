import '../../core/money.dart';
import '../../data/database.dart';
import '../../data/tables.dart';
import 'csv_import.dart';

/// Explains why a statement row looks like an already-logged transaction.
class StatementDuplicateMatch {
  const StatementDuplicateMatch({
    required this.transactionId,
    required this.reason,
    required this.score,
  });

  final int transactionId;
  final String reason;

  /// Higher means stronger match (100 = ref/UTR, 85 = amount+date+text,
  /// 65 = exact amount+same day, 50 = exact amount within window).
  final int score;
}

/// Result of comparing expected post-import balance against a statement's
/// reported closing balance.
class BalanceReconciliation {
  const BalanceReconciliation({
    required this.currentBalance,
    required this.selectedDelta,
    required this.projectedBalance,
    required this.statementClosingBalance,
  });

  final Money currentBalance;
  final Money selectedDelta;
  final Money projectedBalance;
  final Money statementClosingBalance;

  Money get difference => statementClosingBalance - projectedBalance;
  bool get isReconciled => difference.isZero;
}

/// Detects likely duplicates between parsed bank statement [rows] and
/// [existing] transactions in [accountId]. Uses amount equality, a small
/// date window (default ±2 days for bank posting lag vs SMS timestamp),
/// and token/reference overlap in narration/notes/payee.
///
/// Each existing transaction can only match one imported row so two
/// genuine identical ₹50 coffees on the same day aren't both collapsed
/// onto a single existing row.
Map<int, StatementDuplicateMatch> findStatementDuplicates({
  required List<CsvImportRow> rows,
  required List<TransactionRow> existing,
  required int accountId,
  Duration dateWindow = const Duration(days: 2),
}) {
  final accountTxns = existing
      .where((t) => t.accountId == accountId || t.toAccountId == accountId)
      .toList();
  if (accountTxns.isEmpty || rows.isEmpty) return const {};

  final usedTxIds = <int>{};
  final matches = <int, StatementDuplicateMatch>{};
  final windowHours = dateWindow.inHours;

  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    final date = row.date;
    final amount = row.amount;
    if (date == null || amount == null) continue;

    final rowIsOut = amount.isNegative;
    final rowAbs = amount.abs;
    final rowNote = (row.note ?? '').trim().toLowerCase();
    final rowRef = _extractRefToken(rowNote);
    final rowTokens = _significantTokens(rowNote);

    StatementDuplicateMatch? best;
    for (final tx in accountTxns) {
      if (usedTxIds.contains(tx.id)) continue;

      final txSigned = _signedAmountForAccount(tx, accountId);
      if (txSigned == null || txSigned.isZero) continue;
      if (txSigned.isNegative != rowIsOut) continue;
      if (txSigned.abs != rowAbs) continue;

      final diffHours = (date.difference(tx.date).inHours).abs();
      if (diffHours > windowHours) continue;

      final txText = '${tx.payee ?? ''} ${tx.note ?? ''}'.trim().toLowerCase();
      final txRef = _extractRefToken(txText);

      int score;
      String reason;
      if (rowRef != null && txRef != null && rowRef == txRef) {
        score = 100;
        reason = 'Same reference ($rowRef) & amount';
      } else {
        final txTokens = _significantTokens(txText);
        final overlap = rowTokens.intersection(txTokens);
        final sameDay = _isSameDay(date, tx.date);
        if (overlap.isNotEmpty && sameDay) {
          score = 85;
          reason = 'Same day, amount & narration';
        } else if (overlap.isNotEmpty) {
          score = 75;
          reason = 'Same amount & narration (±${(diffHours / 24).ceil()}d)';
        } else if (sameDay) {
          score = 65;
          reason = 'Same day & amount';
        } else {
          score = 50;
          reason = 'Same amount within ${dateWindow.inDays} days';
        }
      }

      if (best == null || score > best.score) {
        best = StatementDuplicateMatch(
          transactionId: tx.id,
          reason: reason,
          score: score,
        );
      }
    }

    if (best != null) {
      usedTxIds.add(best.transactionId);
      matches[i] = best;
    }
  }

  return matches;
}

/// Computes whether importing [selectedRows] brings [currentBalance] in line
/// with [statementClosingBalance].
BalanceReconciliation reconcileClosingBalance({
  required Money currentBalance,
  required Iterable<CsvImportRow> selectedRows,
  required Money statementClosingBalance,
}) {
  var delta = const Money.zero();
  for (final row in selectedRows) {
    final amount = row.amount;
    if (amount != null) delta += amount;
  }
  return BalanceReconciliation(
    currentBalance: currentBalance,
    selectedDelta: delta,
    projectedBalance: currentBalance + delta,
    statementClosingBalance: statementClosingBalance,
  );
}

Money? _signedAmountForAccount(TransactionRow tx, int accountId) {
  switch (tx.type) {
    case TxType.income:
    case TxType.personIn:
    case TxType.correctionIn:
      return tx.accountId == accountId ? tx.amount : null;
    case TxType.expense:
    case TxType.personOut:
    case TxType.correctionOut:
      return tx.accountId == accountId ? Money(-tx.amount.paise) : null;
    case TxType.transfer:
      if (tx.accountId == accountId) return Money(-tx.amount.paise);
      if (tx.toAccountId == accountId) return tx.toAmount ?? tx.amount;
      return null;
  }
}

bool _isSameDay(DateTime a, DateTime b) =>
    a.year == b.year && a.month == b.month && a.day == b.day;

final _refRe = RegExp(r'\b(?:utr|rrn|ref|txn)?[:\-/\s]*([0-9]{10,18})\b');

String? _extractRefToken(String lower) => _refRe.firstMatch(lower)?.group(1);

const _stopWords = {
  'upi',
  'imps',
  'neft',
  'rtgs',
  'pos',
  'atm',
  'txn',
  'ref',
  'paid',
  'payment',
  'from',
  'bank',
  'card',
  'debit',
  'credit',
  'purchase',
  'transfer',
  'india',
  'pvt',
  'ltd',
};

Set<String> _significantTokens(String lower) {
  final out = <String>{};
  for (final token in lower.split(RegExp(r'[^a-z0-9]+'))) {
    if (token.length < 3) continue;
    if (_stopWords.contains(token)) continue;
    if (RegExp(r'^\d+$').hasMatch(token)) continue;
    out.add(token);
  }
  return out;
}
