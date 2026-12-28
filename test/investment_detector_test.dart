import 'package:flutter_test/flutter_test.dart';
import 'package:xpenc/core/money.dart';
import 'package:xpenc/data/tables.dart';
import 'package:xpenc/features/message_capture/parser/bank_message.dart';
import 'package:xpenc/features/message_capture/parser/category_guesser.dart';
import 'package:xpenc/features/message_capture/parser/investment_detector.dart';

ParsedMessage _msg({
  required TxDirection direction,
  String? merchant,
  int paise = 500000,
}) => ParsedMessage(
  amount: Money(paise),
  direction: direction,
  confidence: 90,
  merchant: merchant,
);

void main() {
  group('InvestmentDetector', () {
    test('detects Groww SIP debit and extracts platform + kind', () {
      final match = InvestmentDetector.detect(
        _msg(direction: TxDirection.debit, merchant: 'Groww'),
        rawBody:
            'Rs.5000.00 debited for SIP towards Parag Parikh Flexi Cap Fund',
      );
      expect(match, isNotNull);
      expect(match!.kind, InvestmentKind.sip);
      expect(match.platform, 'Groww');
      expect(match.isCredit, isFalse);
      expect(match.badgeLabel, 'Groww • SIP');
      expect(match.schemeHint, contains('Flexi Cap Fund'));
    });

    test('detects Zerodha Coin / Kite / Upstox / Kuvera / PPF / NPS / FD', () {
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit, merchant: 'Zerodha'),
          rawBody: 'Rs.10000 debited to Zerodha Broking',
        )?.kind,
        InvestmentKind.stocks,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit, merchant: 'Coin by Zerodha'),
          rawBody: 'Mutual fund purchase order',
        )?.kind,
        InvestmentKind.mutualFund,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit, merchant: 'PPF'),
          rawBody: 'Deposited Rs.15000 into PPF account',
        )?.kind,
        InvestmentKind.retirement,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit),
          rawBody: 'Fixed Deposit booked for Rs.50000',
        )?.kind,
        InvestmentKind.fdRd,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit),
          rawBody: 'Purchased Sovereign Gold Bond SGB tranche',
        )?.kind,
        InvestmentKind.goldBond,
      );
    });

    test('detects credit side redemptions, dividends, and FD interest', () {
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.credit),
          rawBody: 'MF redemption proceeds credited from CAMS',
        )?.kind,
        InvestmentKind.redemption,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.credit),
          rawBody: 'Interim dividend credited to A/c XX1234',
        )?.kind,
        InvestmentKind.dividend,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.credit),
          rawBody: 'FD int credited to A/c XX1234',
        )?.kind,
        InvestmentKind.interest,
      );
    });

    test('avoids false positives on regular words like gossip or coin', () {
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit, merchant: 'Gossip Cafe'),
          rawBody: 'Paid for gossip coffee and coins',
        ),
        isNull,
      );
      expect(
        InvestmentDetector.detect(
          _msg(direction: TxDirection.debit, merchant: 'Swiggy'),
          rawBody: 'Paid Rs.450 to Swiggy',
        ),
        isNull,
      );
    });
  });

  group('CategoryGuesser investment integration', () {
    test('prioritizes Investments over Transport/Bills keywords', () {
      expect(
        CategoryGuesser.guessCategoryName(
          _msg(direction: TxDirection.debit, merchant: 'Paytm Money'),
          rawBody: 'MF auto-debit of Rs.2500 via UPI',
        ),
        CategoryGuesser.investmentsCategoryName,
      );
      expect(
        CategoryGuesser.guessCategoryName(
          _msg(direction: TxDirection.credit),
          rawBody: 'FD maturity proceeds credited',
        ),
        CategoryGuesser.investmentReturnsCategoryName,
      );
      expect(
        CategoryGuesser.guessCategoryName(
          _msg(direction: TxDirection.credit),
          rawBody: 'Dividend credited for TCS',
        ),
        'Interest',
      );
    });
  });
}
