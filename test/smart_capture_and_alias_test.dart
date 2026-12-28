import 'package:flutter_test/flutter_test.dart';
import 'package:xpenc/core/money.dart';
import 'package:xpenc/data/database.dart';
import 'package:xpenc/data/tables.dart';
import 'package:xpenc/features/message_capture/merchant_alias.dart';
import 'package:xpenc/features/message_capture/smart_capture_analyzers.dart';

PendingTxnRow _pending({
  required int id,
  required TxDirection direction,
  required int paise,
  required int accountId,
  required DateTime at,
  String rawBody = 'Txn',
  String? merchant,
}) => PendingTxnRow(
  id: id,
  source: MessageSourceKind.sms,
  rawBody: rawBody,
  sender: 'HDFCBK',
  receivedAt: at,
  parsedAmount: Money(paise),
  parsedDirection: direction,
  parsedMerchant: merchant,
  confidence: 90,
  status: PendingStatus.pending,
  matchedAccountId: accountId,
  dedupeKey: 'k-$id',
  createdAt: at,
);

TransactionRow _txn({
  required int id,
  required int accountId,
  required TxType type,
  required int paise,
  required DateTime date,
  int? categoryId,
  String? payee,
  String? note,
}) => TransactionRow(
  id: id,
  type: type,
  amount: Money(paise),
  accountId: accountId,
  categoryId: categoryId,
  date: date,
  payee: payee,
  note: note,
  createdAt: date,
  updatedAt: date,
  needsAmountReview: false,
  isNct: false,
);

AccountRow _account({
  required int id,
  required String name,
  required AccountType type,
  required int balancePaise,
}) => AccountRow(
  id: id,
  name: name,
  type: type,
  colorValue: 0xFF2563EB,
  iconKey: 'bank',
  openingBalance: const Money.zero(),
  currentBalance: Money(balancePaise),
  isArchived: false,
  sortOrder: 0,
  createdAt: DateTime(2026, 1, 1),
  envelopeMode: false,
  showTransferIn: true,
  showTransferOut: true,
  showOnAddPage: true,
  includeInNetWorth: true,
);

void main() {
  group('SelfTransferPairer', () {
    test('pairs matching debit and credit across two accounts', () {
      final t = DateTime(2026, 12, 10, 14, 0);
      final pairs = SelfTransferPairer.findPairs([
        _pending(
          id: 1,
          direction: TxDirection.debit,
          paise: 1000000,
          accountId: 1,
          at: t,
          rawBody: 'Rs.10000 debited for credit card bill payment',
          merchant: 'CRED',
        ),
        _pending(
          id: 2,
          direction: TxDirection.credit,
          paise: 1000000,
          accountId: 2,
          at: t.add(const Duration(hours: 2)),
          rawBody: 'Rs.10000 received towards credit card',
        ),
      ]);
      expect(pairs.length, 1);
      expect(pairs.first.isCreditCardBill, isTrue);
      expect(pairs.first.fromAccountId, 1);
      expect(pairs.first.toAccountId, 2);
    });
  });

  group('SubscriptionDetector', () {
    test('detects mandate keywords and monthly cadence', () {
      expect(
        SubscriptionDetector.isMandateMessage(
          'UPI Autopay mandate debited Rs.649 for Netflix',
        ),
        isTrue,
      );
      final candidates = SubscriptionDetector.detectFromTransactions([
        _txn(
          id: 1,
          accountId: 1,
          type: TxType.expense,
          paise: 64900,
          date: DateTime(2026, 10, 5),
          payee: 'Netflix',
        ),
        _txn(
          id: 2,
          accountId: 1,
          type: TxType.expense,
          paise: 64900,
          date: DateTime(2026, 11, 5),
          payee: 'Netflix',
        ),
        _txn(
          id: 3,
          accountId: 1,
          type: TxType.expense,
          paise: 64900,
          date: DateTime(2026, 12, 5),
          payee: 'Netflix',
        ),
      ]);
      expect(candidates.length, 1);
      expect(candidates.first.merchant, 'Netflix');
    });
  });

  group('RefundLinker', () {
    test('links refund credit to matching expense and preserves category', () {
      final links = RefundLinker.findLinks([
        _txn(
          id: 1,
          accountId: 1,
          type: TxType.expense,
          paise: 149900,
          date: DateTime(2026, 12, 1),
          categoryId: 7,
          payee: 'Amazon',
        ),
        _txn(
          id: 2,
          accountId: 1,
          type: TxType.income,
          paise: 149900,
          date: DateTime(2026, 12, 5),
          payee: 'Amazon',
          note: 'Refund credited',
        ),
      ]);
      expect(links.length, 1);
      expect(links.first.originalExpenseId, 1);
      expect(links.first.originalCategoryId, 7);
    });
  });

  group('BalanceDriftChecker', () {
    test('flags non-card account drift over tolerance and skips cards', () {
      final alerts = BalanceDriftChecker.check(
        accounts: [
          _account(
            id: 1,
            name: 'HDFC ••1234',
            type: AccountType.bank,
            balancePaise: 100000,
          ),
          _account(
            id: 2,
            name: 'HDFC Card ••5678',
            type: AccountType.card,
            balancePaise: -50000,
          ),
        ],
        latestSmsBalances: {
          1: (balance: const Money(85000), at: DateTime(2026, 12, 10)),
          2: (balance: const Money(2000000), at: DateTime(2026, 12, 10)),
        },
      );
      expect(alerts.length, 1);
      expect(alerts.first.accountId, 1);
      expect(alerts.first.drift, const Money(-15000));
    });
  });

  group('MerchantAlias', () {
    test('normalizes UPI handles, built-in merchants, and custom aliases', () {
      expect(MerchantAlias.clean('SWIGGY*BANGALORE'), 'Swiggy');
      expect(MerchantAlias.clean('PAYTMQR123456@paytm'), 'Paytmqr123456');
      expect(MerchantAlias.clean('BUNDL TECHNOLOGIES'), 'Swiggy');
      expect(
        MerchantAlias.clean(
          'XYZ COFFEE ROASTERS',
          customAliases: {'xyz coffee': 'Local Cafe'},
        ),
        'Local Cafe',
      );
    });
  });
}
