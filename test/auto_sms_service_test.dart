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

    test('auto-discovers senders, creates accounts, syncs balance, tags profiles', () async {
      final sms1 = RawMessage(
        sender: 'VM-CANBNK-S',
        receivedAt: now.subtract(const Duration(days: 5)),
        body: 'Rs.400.00 debited from A/c XX7788 at SWIGGY on 20-12-26. '
            'Ref 112233445566. Avl Bal Rs.9,600.00',
      );
      final sms2 = RawMessage(
        sender: 'VM-CANBNK-S',
        receivedAt: now.subtract(const Duration(days: 2)),
        body: 'Rs.1,000.00 debited from A/c XX7788 at AWS on 23-12-26. '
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
      expect(result.autoPosted, 1, reason: 'SWIGGY matches Food; AWS waits');
      expect(result.needsReview, 1);
      expect(result.balancesSynced, 1);

      final acc = await db.accountByLast4('7788');
      expect(acc, isNotNull);
      // Opening = 8600 - (-400) = 9000, so after -400 posted balance is 8600.
      expect(acc!.currentBalance, Money.fromRupees(8600));

      final profiles = await db.ensureProfileTags();
      final tx = (await db.watchTransactions().first).single;
      final txTags = await db.tagIdsForTransaction(tx.id);
      expect(txTags, contains(profiles.personalId));

      // Re-running is idempotent.
      final rerun = await service.runAutoSetup();
      expect(rerun.accountsCreated, 0);
      expect(rerun.ingested, 0);
    });

    test('ingestIncomingSms returns pre-filled category and Work profile', () async {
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
    });
  });
}
