import 'package:flutter_test/flutter_test.dart';
import 'package:xpenc/core/money.dart';
import 'package:xpenc/data/database.dart';
import 'package:xpenc/data/tables.dart';
import 'package:xpenc/features/message_capture/uncategorized_service.dart';

TransactionRow _tx({
  required int id,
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
  accountId: 1,
  categoryId: categoryId,
  date: date,
  payee: payee,
  note: note,
  createdAt: date,
  updatedAt: date,
  needsAmountReview: false,
  isNct: false,
);

CategoryRow _cat({
  required int id,
  required String name,
  CategoryKind kind = CategoryKind.expense,
}) => CategoryRow(
  id: id,
  name: name,
  kind: kind,
  colorValue: 0xFF64748B,
  iconKey: 'bills',
  isArchived: false,
  sortOrder: id,
);

void main() {
  group('UncategorizedService.isSpecificPattern', () {
    test('rejects short and generic banking terms', () {
      expect(UncategorizedService.isSpecificPattern('upi'), isFalse);
      expect(UncategorizedService.isSpecificPattern('pay'), isFalse);
      expect(UncategorizedService.isSpecificPattern('mr'), isFalse);
      expect(UncategorizedService.isSpecificPattern('ab'), isFalse);
      expect(UncategorizedService.isSpecificPattern('12345'), isFalse);
    });

    test('accepts specific merchant names', () {
      expect(UncategorizedService.isSpecificPattern('goody bakery'), isTrue);
      expect(UncategorizedService.isSpecificPattern('swiggy'), isTrue);
    });
  });

  group('UncategorizedService.matchesPattern', () {
    test('allows exact match for short brand names like KFC', () {
      expect(
        UncategorizedService.matchesPattern(
          pattern: 'KFC',
          payee: 'KFC',
          note: null,
        ),
        isTrue,
      );
      expect(
        UncategorizedService.matchesPattern(
          pattern: 'KFC',
          payee: 'KFC Express Mall',
          note: null,
        ),
        isFalse,
      );
    });

    test('matches merchant variants by substring safely', () {
      expect(
        UncategorizedService.matchesPattern(
          pattern: 'Goody Bakery',
          payee: 'UPI/9988/GOODY BAKERY',
          note: null,
        ),
        isTrue,
      );
      expect(
        UncategorizedService.matchesPattern(
          pattern: 'Goody Bakery',
          payee: 'GOODY BAKERY*BLR',
          note: null,
        ),
        isTrue,
      );
    });

    test('never broad-matches generic tokens like upi', () {
      expect(
        UncategorizedService.matchesPattern(
          pattern: 'upi',
          payee: 'UPI/1234/RANDOM SHOP',
          note: null,
        ),
        isFalse,
      );
    });
  });

  group('UncategorizedService.uncategorizedCategoryIds', () {
    test('identifies Uncategorized and Uncategorized Income', () {
      final ids = UncategorizedService.uncategorizedCategoryIds([
        _cat(id: 1, name: 'Uncategorized'),
        _cat(id: 2, name: 'Food'),
        _cat(id: 3, name: 'Uncategorized Income', kind: CategoryKind.income),
      ]);
      expect(ids, {1, 3});
    });
  });

  group('UncategorizedService.groupTransactions', () {
    test('groups cleaned variants, skips categorized/transfers, sorts', () {
      final txns = [
        _tx(
          id: 1,
          type: TxType.expense,
          paise: 15000,
          date: DateTime(2026, 12, 1),
          categoryId: 99,
          payee: 'UPI/123/Goody Bakery',
        ),
        _tx(
          id: 2,
          type: TxType.expense,
          paise: 25000,
          date: DateTime(2026, 12, 2),
          categoryId: null,
          payee: 'Goody Bakery',
        ),
        _tx(
          id: 3,
          type: TxType.expense,
          paise: 50000,
          date: DateTime(2026, 12, 3),
          categoryId: 99,
          payee: 'Other Cafe',
        ),
        _tx(
          id: 4,
          type: TxType.expense,
          paise: 99900,
          date: DateTime(2026, 12, 3),
          categoryId: 2, // already categorized
          payee: 'Goody Bakery',
        ),
        _tx(
          id: 5,
          type: TxType.transfer,
          paise: 100000,
          date: DateTime(2026, 12, 3),
          categoryId: null,
          payee: 'Self',
        ),
      ];

      final groups = UncategorizedService.groupTransactions(
        txns,
        uncategorizedCatIds: {99},
      );

      expect(groups.length, 2);
      expect(groups.first.displayName.toLowerCase(), contains('goody bakery'));
      expect(groups.first.count, 2);
      expect(groups.first.totalAmount, const Money(40000));
      expect(groups.last.displayName.toLowerCase(), contains('other cafe'));
      expect(groups.last.count, 1);
    });
  });
}
