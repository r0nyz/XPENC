import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xpenc/core/money.dart';
import 'package:xpenc/core/permissions/app_permissions.dart';
import 'package:xpenc/data/database.dart';
import 'package:xpenc/data/tables.dart';
import 'package:xpenc/features/message_capture/auto_sms_service.dart';
import 'package:xpenc/features/message_capture/parser/bank_message.dart';
import 'package:xpenc/features/message_capture/parser/category_guesser.dart';
import 'package:xpenc/features/message_capture/sms_inbox.dart';

class _FakeInbox implements SmsInbox {
  _FakeInbox(this.items, {this.senderItems = const []});

  final List<RawMessage> items;
  final List<InboxSender> senderItems;

  @override
  Future<bool> declared() async => true;

  @override
  Future<PermissionState> permission() async => PermissionState.granted;

  @override
  Future<PermissionState> requestPermission() async => PermissionState.granted;

  @override
  Future<List<RawMessage>> messages({
    required DateTime since,
    required List<String> senders,
    int limit = 500,
    bool newestFirst = false,
  }) async {
    final matched = [
      for (final m in items)
        if (m.receivedAt.isAfter(since) &&
            senders.any((s) => m.sender.toUpperCase().contains(s)))
          m,
    ]..sort((a, b) => a.receivedAt.compareTo(b.receivedAt));
    return (newestFirst ? matched.reversed : matched).take(limit).toList();
  }

  @override
  Future<List<InboxSender>> senders({required DateTime since}) async =>
      senderItems;
}

void main() {
  group('CategoryGuesser', () {
    test('guesses common Indian expense and income categories', () {
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(350),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'SWIGGY',
          ),
        ),
        'Food',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(1200),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'BIGBASKET',
          ),
        ),
        'Groceries',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(50000),
            direction: TxDirection.credit,
            confidence: 90,
          ),
          rawBody: 'INR 50,000 credited towards salary for Dec',
        ),
        'Salary',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(250),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'CHAI POINT',
          ),
        ),
        'Food',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(850),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'DMART AVENUE',
          ),
        ),
        'Groceries',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(2000),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'IOCL PETROL',
          ),
        ),
        'Transport',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(1100),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'BESCOM',
          ),
        ),
        'Bills',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(999),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'ZUDIO',
          ),
        ),
        'Shopping',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(420),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'MEDPLUS',
          ),
        ),
        'Health',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(350),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'BOOKMYSHOW',
          ),
        ),
        'Entertainment',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(4500),
            direction: TxDirection.debit,
            confidence: 90,
          ),
          rawBody: 'Auto-debit for NACH mandate Rs.4,500 processed',
        ),
        'EMI',
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(18000),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'MYGATE',
          ),
        ),
        'Rent',
      );
    });

    test('avoids false positives on bank SMS boilerplate words', () {
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(500),
            direction: TxDirection.debit,
            confidence: 60,
          ),
          rawBody:
              'Alert message: Rs.500 debited from current a/c. Public service '
              'notice for premium blockchain device. Smart care.',
        ),
        isNull,
      );
      expect(
        CategoryGuesser.guessCategoryName(
          ParsedMessage(
            amount: Money.fromRupees(5000),
            direction: TxDirection.credit,
            confidence: 60,
          ),
          rawBody: 'NEFT Cr Rs.5,000 received. Disclaimer: report if unauthorized.',
        ),
        isNull,
      );
    });

    test('distinguishes Work vs Personal profiles and credit cards', () {
      expect(
        CategoryGuesser.guessProfileName(
          ParsedMessage(
            amount: Money.fromRupees(2500),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'AWS INDIA',
          ),
        ),
        CategoryGuesser.workProfile,
      );
      expect(
        CategoryGuesser.guessProfileName(
          ParsedMessage(
            amount: Money.fromRupees(200),
            direction: TxDirection.debit,
            confidence: 90,
            merchant: 'ZOMATO',
          ),
        ),
        CategoryGuesser.personalProfile,
      );
      expect(
        CategoryGuesser.isCreditCardMessage(
          'Rs.1,200 spent on HDFC Credit Card ending 4321 at AMAZON',
        ),
        isTrue,
      );
      expect(
        CategoryGuesser.isCreditCardMessage(
          'Rs.320 debited from A/c XX1234 at SWIGGY',
        ),
        isFalse,
      );
    });
  });

  group('AutoSmsService', () {
    late AppDatabase db;
    final now = DateTime.now();

    setUp(() => db = AppDatabase(NativeDatabase.memory()));
    tearDown(() => db.close());

    test('matches user custom category names before built-in keywords', () async {
      final coffeeId = await db.addCategory(
        name: 'Coffee',
        kind: CategoryKind.expense,
        colorValue: 0xFF8B5E3C,
        iconKey: 'food',
      );
      final cats = await db.watchCategories(CategoryKind.expense).first;
      final matched = CategoryGuesser.matchCategory(
        ParsedMessage(
          amount: Money.fromRupees(260),
          direction: TxDirection.debit,
          confidence: 90,
          merchant: 'BLUE TOKAI COFFEE',
        ),
        cats,
      );
      expect(matched?.id, coffeeId);
    });

    test('auto-discovers senders, creates accounts without overwriting balance, reports mismatches', () async {
      final sms1 = RawMessage(
        sender: 'VM-CANBNK-S',
        receivedAt: now.subtract(const Duration(days: 5)),
        body: 'Rs.400.00 debited from A/c XX7788 at SWIGGY on 20-12-26. '
            'Ref 112233445566. Avl Bal Rs.9,600.00',
      );
      final sms2 = RawMessage(
        sender: 'VM-CANBNK-S',
        receivedAt: now.subtract(const Duration(days: 2)),
        body: 'Rs.1,000.00 debited from A/c XX7788 at ARJUN KUMAR on 23-12-26. '
            'Ref 998877665544. Avl Bal Rs.8,600.00',
      );

      final service = AutoSmsService(
        db: db,
        inbox: _FakeInbox(
          [sms1, sms2],
          senderItems: [
            InboxSender(
              sender: 'VM-CANBNK-S',
              count: 2,
              last: sms2.receivedAt,
              samples: [sms2.body],
            ),
          ],
        ),
      );

      final result = await service.runAutoSetup();
      expect(result.didRun, isTrue);
      expect(result.sendersEnabled, 1);
      expect(result.accountsCreated, 1);
      expect(result.autoPosted, 1, reason: 'SWIGGY matches Food; ARJUN KUMAR waits');
      expect(result.needsReview, 1);

      final acc = await db.accountByLast4('7788');
      expect(acc, isNotNull);
      // Opening starts at 0 so only posted -400 affects balance; no silent overwrite.
      expect(acc!.currentBalance, Money.fromRupees(-400));

      // Mismatch reports bank SMS (8600) vs XPENC (-400).
      expect(result.balanceMismatches, hasLength(1));
      final mismatch = result.balanceMismatches.single;
      expect(mismatch.accountId, acc.id);
      expect(mismatch.bankBalance, Money.fromRupees(8600));
      expect(mismatch.ledgerBalance, Money.fromRupees(-400));
      expect(mismatch.difference, Money.fromRupees(9000));

      final profiles = await db.ensureProfileTags();
      final tx = (await db.watchTransactions().first).single;
      final txTags = await db.tagIdsForTransaction(tx.id);
      expect(txTags, contains(profiles.personalId));

      // Re-running is idempotent.
      final rerun = await service.runAutoSetup();
      expect(rerun.accountsCreated, 0);
      expect(rerun.ingested, 0);
    });

    test('autoCategorizePending sweeps waiting cards with sender fallback and bank confidence 60', () async {
      await db.addSenderRule('HDFCBK', 'HDFC Bank');
      final bankId = await db.addAccount(
        name: 'HDFC ••4821',
        type: AccountType.bank,
        bankName: 'HDFC Bank',
        last4: '4821',
        colorValue: 0xFF2563EB,
        iconKey: 'bank',
        openingBalance: Money.fromRupees(10000),
      );

      // No last4, no ref, verified bank sender -> confidence 60, merchant ZOMATO.
      await db.ingestMessage(
        RawMessage(
          sender: 'JD-HDFCBK-S',
          receivedAt: now.subtract(const Duration(days: 1)),
          body: 'Rs.350 debited at ZOMATO',
        ),
        ParsedMessage(
          amount: Money.fromRupees(350),
          direction: TxDirection.debit,
          confidence: 60,
          merchant: 'ZOMATO',
        ),
      );

      // Unmatched person-to-person transfer stays in Review Inbox.
      await db.ingestMessage(
        RawMessage(
          sender: 'JD-HDFCBK-S',
          receivedAt: now,
          body: 'Rs.900 debited to VIKAS VERMA. Avl Bal Rs.8,750.00',
        ),
        ParsedMessage(
          amount: Money.fromRupees(900),
          direction: TxDirection.debit,
          availableBalance: Money.fromRupees(8750),
          confidence: 60,
          merchant: 'VIKAS VERMA',
        ),
      );

      final service = AutoSmsService(db: db, inbox: _FakeInbox(const []));
      final summary = await service.autoCategorizePending();
      expect(summary.posted, 1);
      expect(summary.remaining, 1);

      final acc = await db.accountByLast4('4821');
      expect(acc!.id, bankId);
      // 10000 opening - 350 posted ZOMATO = 9650; never silently overwritten to 8750.
      expect(acc.currentBalance, Money.fromRupees(9650));
      expect(summary.balanceMismatches, hasLength(1));
      expect(summary.balanceMismatches.single.bankBalance, Money.fromRupees(8750));
    });

    test('checkAccountBalance ignores matches within tolerance and credit cards', () async {
      final bankId = await db.addAccount(
        name: 'HDFC ••4821',
        type: AccountType.bank,
        bankName: 'HDFC Bank',
        last4: '4821',
        colorValue: 0xFF2563EB,
        iconKey: 'bank',
        openingBalance: Money.fromRupees(10000),
      );
      final cardId = await db.addAccount(
        name: 'HDFC Card ••9999',
        type: AccountType.card,
        cardKind: CardKind.credit,
        bankName: 'HDFC Bank',
        last4: '9999',
        colorValue: 0xFF7C3AED,
        iconKey: 'card',
        openingBalance: const Money.zero(),
      );

      // Within ₹1 tolerance -> null.
      expect(
        await AutoSmsService.checkAccountBalance(
          db,
          accountId: bankId,
          bankBalance: const Money(1000050),
        ),
        isNull,
      );

      // Real mismatch -> returned.
      final mismatch = await AutoSmsService.checkAccountBalance(
        db,
        accountId: bankId,
        bankBalance: Money.fromRupees(10500),
      );
      expect(mismatch, isNotNull);
      expect(mismatch!.difference, Money.fromRupees(500));

      // Credit cards are skipped.
      expect(
        await AutoSmsService.checkAccountBalance(
          db,
          accountId: cardId,
          bankBalance: Money.fromRupees(50000),
        ),
        isNull,
      );
    });

    test('ingestIncomingSms keeps new account at zero until user saves or corrects', () async {
      final service = AutoSmsService(
        db: db,
        inbox: _FakeInbox(const []),
      );
      final incoming = RawMessage(
        sender: 'JD-HDFCBK-S',
        receivedAt: now,
        body: 'Rs.1,500.00 debited from A/c XX4821 at AIRTEL AWS on 28-12-26. '
            'Ref 556677889900. Avl Bal Rs.12,000.00',
      );
      final outcome = await service.ingestIncomingSms(incoming);
      expect(outcome, isNotNull);
      expect(outcome!.createdAccount, isTrue);
      expect(outcome.suggestedProfile, CategoryGuesser.workProfile);
      expect(outcome.suggestedCategoryId, isNotNull);

      final acc = await db.accountByLast4('4821');
      expect(acc!.currentBalance, const Money.zero());
    });
  });
}
