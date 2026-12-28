import '../../../data/tables.dart';
import 'bank_message.dart';

/// Broad asset class detected from a bank SMS or statement line.
enum InvestmentKind {
  sip('SIP', 'Mutual Funds'),
  mutualFund('Mutual Fund', 'Mutual Funds'),
  stocks('Stocks / Equity', 'Stocks'),
  fdRd('FD / RD', 'Fixed Deposits'),
  retirement('PPF / NPS / EPF', 'Retirement'),
  goldBond('Gold / SGB', 'Gold & Bonds'),
  redemption('Redemption / Maturity', 'Mutual Funds'),
  dividend('Dividend', 'Stocks'),
  interest('Interest', 'Fixed Deposits'),
  other('Investment', 'Investments');

  const InvestmentKind(this.label, this.defaultGroupName);

  final String label;
  final String defaultGroupName;

  bool get isCreditKind =>
      this == redemption || this == dividend || this == interest;
}

/// Offline detection result for an investment debit or credit message.
class InvestmentMatch {
  const InvestmentMatch({
    required this.kind,
    this.platform,
    this.schemeHint,
    this.isCredit = false,
  });

  final InvestmentKind kind;

  /// Canonical platform/broker name (e.g. `Zerodha`, `Groww`, `Kuvera`).
  final String? platform;

  /// Optional folio / scheme / SIP fragment parsed from the SMS body.
  final String? schemeHint;

  final bool isCredit;

  /// Concise UI badge text, e.g. `Groww • SIP` or `FD / RD`.
  String get badgeLabel {
    final p = platform;
    if (p == null || p.isEmpty) return kind.label;
    return '$p • ${kind.label}';
  }

  /// Suggested name when creating a new holding from this SMS.
  String get suggestedHoldingName {
    if (schemeHint != null && schemeHint!.trim().isNotEmpty) {
      return schemeHint!.trim();
    }
    if (platform != null && platform!.trim().isNotEmpty) {
      return '${platform!.trim()} ${kind.label}';
    }
    return kind.label;
  }
}

/// Offline rule-based detector for Indian & common investment SMS/statement
/// entries (SIPs, mutual funds, brokers, RTAs, depositories, PPF/NPS/EPF,
/// SGB, FD/RD creation, redemptions, dividends, and interest payouts).
class InvestmentDetector {
  const InvestmentDetector._();

  static final List<(RegExp, String, InvestmentKind)> _platforms = [
    (RegExp(r'\bzerodha\b|\bkite\b', caseSensitive: false), 'Zerodha', InvestmentKind.stocks),
    (RegExp(r'\bcoin\s+by\s+zerodha\b|\bzerodha\s+coin\b|\bcoin\s+mf\b', caseSensitive: false), 'Zerodha Coin', InvestmentKind.mutualFund),
    (RegExp(r'\bgroww\b', caseSensitive: false), 'Groww', InvestmentKind.mutualFund),
    (RegExp(r'\bupstox\b', caseSensitive: false), 'Upstox', InvestmentKind.stocks),
    (RegExp(r'\bangel\s*one\b|\bangelone\b|\bangel\s*broking\b', caseSensitive: false), 'Angel One', InvestmentKind.stocks),
    (RegExp(r'\bicici\s*direct\b|\bicicidirect\b', caseSensitive: false), 'ICICI Direct', InvestmentKind.stocks),
    (RegExp(r'\bhdfc\s*sec(?:urities)?\b', caseSensitive: false), 'HDFC Securities', InvestmentKind.stocks),
    (RegExp(r'\bkotak\s*(?:neo|securities)\b', caseSensitive: false), 'Kotak Neo', InvestmentKind.stocks),
    (RegExp(r'\bsharekhan\b', caseSensitive: false), 'Sharekhan', InvestmentKind.stocks),
    (RegExp(r'\bmotilal\s*oswal\b', caseSensitive: false), 'Motilal Oswal', InvestmentKind.stocks),
    (RegExp(r'\b5paisa\b', caseSensitive: false), '5paisa', InvestmentKind.stocks),
    (RegExp(r'\bdhan\b', caseSensitive: false), 'Dhan', InvestmentKind.stocks),
    (RegExp(r'\bindmoney\b|\bind\s*money\b', caseSensitive: false), 'INDmoney', InvestmentKind.mutualFund),
    (RegExp(r'\bkuvera\b', caseSensitive: false), 'Kuvera', InvestmentKind.mutualFund),
    (RegExp(r'\bsmallcase\b', caseSensitive: false), 'smallcase', InvestmentKind.stocks),
    (RegExp(r'\bet\s*money\b|\betmoney\b', caseSensitive: false), 'ET Money', InvestmentKind.mutualFund),
    (RegExp(r'\bpaytm\s*money\b|\bpaytmmoney\b', caseSensitive: false), 'Paytm Money', InvestmentKind.mutualFund),
    (RegExp(r'\bscripbox\b', caseSensitive: false), 'Scripbox', InvestmentKind.mutualFund),
    (RegExp(r'\bfisdom\b', caseSensitive: false), 'Fisdom', InvestmentKind.mutualFund),
    (RegExp(r'\bdezerv\b', caseSensitive: false), 'Dezerv', InvestmentKind.mutualFund),
    (RegExp(r'\bvested\b', caseSensitive: false), 'Vested', InvestmentKind.stocks),
    (RegExp(r'\bcams\b|\bcamsonline\b', caseSensitive: false), 'CAMS', InvestmentKind.mutualFund),
    (RegExp(r'\bkfintech\b|\bkarvy\b', caseSensitive: false), 'KFintech', InvestmentKind.mutualFund),
    (RegExp(r'\bbse\s*star\b|\bbsestar\b|\biccl\b', caseSensitive: false), 'BSE Star MF', InvestmentKind.mutualFund),
    (RegExp(r'\bnse\s*mf\b|\bnsemf\b|\bnsccl\b', caseSensitive: false), 'NSE MF', InvestmentKind.mutualFund),
    (RegExp(r'\bcdsl\b', caseSensitive: false), 'CDSL', InvestmentKind.stocks),
    (RegExp(r'\bnsdl\b', caseSensitive: false), 'NSDL', InvestmentKind.stocks),
  ];

  static final _sipRe = RegExp(
    r'\bsip\b|systematic\s+investment',
    caseSensitive: false,
  );
  static final _mfRe = RegExp(
    r'mutual\s*fund|\bmf\s+(?:purchase|order|units|installment|debit|invest|auto)|units\s+allotted|\belss\b|\bnfo\b|\bnav\s*[:=]?\s*\d|folio\s*(?:no\.?|number)?\s*[:#]?\s*[a-z0-9/]+|asset\s+management|\bamc\b',
    caseSensitive: false,
  );
  static final _stocksRe = RegExp(
    r'\bdemat\b|\bequity\b|\betf\b|\bipo\b|\bnifty\b|\bsensex\b|clearing\s+corp|stock\s+brok|share\s+purchase|bse\b|nse\b',
    caseSensitive: false,
  );
  static final _retirementRe = RegExp(
    r'\bppf\b|\bnps\b|\bepf\b|\bvpf\b|\bapy\b|atal\s+pension|sukanya\s+samriddhi|\bssy\b|national\s+pension|provident\s+fund|public\s+provident',
    caseSensitive: false,
  );
  static final _goldBondRe = RegExp(
    r'sovereign\s+gold|\bsgb\b|gold\s+bond|g-?sec|t-?bill|treasury\s+bill|rbi\s+retail\s+direct|digital\s+gold|gold\s+etf',
    caseSensitive: false,
  );
  static final _fdRdRe = RegExp(
    r'fixed\s+deposit|term\s+deposit|recurring\s+deposit|\bfd\s+(?:opened|booked|created|creation|acct|a/c|account|deposit|renewed)|\brd\s+(?:installment|debit|acct|a/c|account|deposit|opened|booked)',
    caseSensitive: false,
  );
  static final _redemptionRe = RegExp(
    r'redemption|redeemed|\bmf\s+redemp|\bfd\s+(?:mat|maturity|closed|closure|proceeds)|\brd\s+(?:mat|maturity|closed|proceeds)|maturity\s+proceeds',
    caseSensitive: false,
  );
  static final _dividendRe = RegExp(r'\bdividend\b', caseSensitive: false);
  static final _interestRe = RegExp(
    r'\bfd\s+int\b|\bsb\s+int\b|\bint\.?\s*pd\b|interest\s+credited|coupon\s+payment',
    caseSensitive: false,
  );
  static final _folioSchemeRe = RegExp(
    r'(?:for|towards|in)\s+([A-Za-z0-9][A-Za-z0-9 &\-.]{2,36}?(?:Fund|ETF|SIP|ELSS|Bond|Plan|Scheme))',
    caseSensitive: false,
  );
  static final _folioRe = RegExp(
    r'folio\s*(?:no\.?|number)?\s*[:#]?\s*([a-z0-9/\-]{4,20})',
    caseSensitive: false,
  );

  /// Detects an investment signal from a parsed bank message.
  /// Returns `null` when the message doesn't look like an investment action.
  static InvestmentMatch? detect(ParsedMessage parsed, {String? rawBody}) {
    final merchant = parsed.merchant ?? '';
    final body = rawBody ?? '';
    final text = '$merchant $body'.trim();
    if (text.isEmpty) return null;
    final isCredit = parsed.direction == TxDirection.credit;
    return detectText(text, isCredit: isCredit);
  }

  /// Detects an investment signal from raw text (e.g. a CSV narration or SMS).
  static InvestmentMatch? detectText(String text, {required bool isCredit}) {
    if (text.trim().isEmpty) return null;

    String? platform;
    InvestmentKind? platformKind;
    for (final (re, name, kind) in _platforms) {
      if (re.hasMatch(text)) {
        platform = name;
        platformKind = kind;
        break;
      }
    }

    if (isCredit) {
      if (_redemptionRe.hasMatch(text)) {
        return InvestmentMatch(
          kind: InvestmentKind.redemption,
          platform: platform,
          schemeHint: _extractSchemeHint(text),
          isCredit: true,
        );
      }
      if (_dividendRe.hasMatch(text)) {
        return InvestmentMatch(
          kind: InvestmentKind.dividend,
          platform: platform,
          schemeHint: _extractSchemeHint(text),
          isCredit: true,
        );
      }
      if (_interestRe.hasMatch(text)) {
        return InvestmentMatch(
          kind: InvestmentKind.interest,
          platform: platform,
          schemeHint: _extractSchemeHint(text),
          isCredit: true,
        );
      }
      if (platform != null) {
        return InvestmentMatch(
          kind: InvestmentKind.redemption,
          platform: platform,
          schemeHint: _extractSchemeHint(text),
          isCredit: true,
        );
      }
      return null;
    }

    // Debit / outflow side.
    if (_sipRe.hasMatch(text)) {
      return InvestmentMatch(
        kind: InvestmentKind.sip,
        platform: platform,
        schemeHint: _extractSchemeHint(text),
      );
    }
    if (_retirementRe.hasMatch(text)) {
      return InvestmentMatch(
        kind: InvestmentKind.retirement,
        platform: platform ?? _retirementPlatform(text),
        schemeHint: _extractSchemeHint(text),
      );
    }
    if (_goldBondRe.hasMatch(text)) {
      return InvestmentMatch(
        kind: InvestmentKind.goldBond,
        platform: platform,
        schemeHint: _extractSchemeHint(text),
      );
    }
    if (_fdRdRe.hasMatch(text)) {
      return InvestmentMatch(
        kind: InvestmentKind.fdRd,
        platform: platform,
        schemeHint: _extractSchemeHint(text),
      );
    }
    if (_mfRe.hasMatch(text)) {
      return InvestmentMatch(
        kind: InvestmentKind.mutualFund,
        platform: platform,
        schemeHint: _extractSchemeHint(text),
      );
    }
    if (_stocksRe.hasMatch(text)) {
      return InvestmentMatch(
        kind: InvestmentKind.stocks,
        platform: platform,
        schemeHint: _extractSchemeHint(text),
      );
    }
    if (platform != null && platformKind != null) {
      return InvestmentMatch(
        kind: platformKind,
        platform: platform,
        schemeHint: _extractSchemeHint(text),
      );
    }
    return null;
  }

  static String? _retirementPlatform(String text) {
    final lower = text.toLowerCase();
    if (RegExp(r'\bppf\b|public\s+provident').hasMatch(lower)) return 'PPF';
    if (RegExp(r'\bnps\b|national\s+pension').hasMatch(lower)) return 'NPS';
    if (RegExp(r'\bepf\b|\bvpf\b|provident\s+fund').hasMatch(lower)) return 'EPF';
    if (RegExp(r'\bssy\b|sukanya').hasMatch(lower)) return 'SSY';
    if (RegExp(r'\bapy\b|atal\s+pension').hasMatch(lower)) return 'APY';
    return null;
  }

  static String? _extractSchemeHint(String text) {
    final scheme = _folioSchemeRe.firstMatch(text)?.group(1)?.trim();
    if (scheme != null && scheme.length >= 4) return scheme;
    final folio = _folioRe.firstMatch(text)?.group(1)?.trim();
    if (folio != null && folio.isNotEmpty) return 'Folio $folio';
    return null;
  }
}
