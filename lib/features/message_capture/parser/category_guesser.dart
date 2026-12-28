import '../../../data/database.dart';
import '../../../data/tables.dart';
import 'bank_message.dart';
import 'investment_detector.dart';

/// Offline keyword matcher that suggests a default XPENC category and a
/// Personal/Work profile from a parsed bank SMS. Never touches the network.
class CategoryGuesser {
  const CategoryGuesser._();

  static const personalProfile = 'Personal';
  static const workProfile = 'Work';

  static const _expenseRules = <String, List<String>>{
    'Food': [
      'swiggy',
      'zomato',
      'dominos',
      'domino\'s',
      'pizza hut',
      'mcdonald',
      'kfc',
      'burger king',
      'subway',
      'starbucks',
      'cafe',
      'coffee',
      'restaurant',
      'biryani',
      'dineout',
      'eazydiner',
      'food',
      'bakery',
      'tea',
      'chai',
      'haldiram',
      'bikaner',
      'barbeque',
      'talabat',
    ],
    'Groceries': [
      'bigbasket',
      'blinkit',
      'zepto',
      'instamart',
      'dmart',
      'd-mart',
      'jiomart',
      'reliance smart',
      'reliance fresh',
      'more supermarket',
      'nature\'s basket',
      'spencer',
      'kirana',
      'supermarket',
      'general store',
      'grocery',
      'groceries',
      'dairy',
      'milk',
      'vegetable',
      'fruits',
      'meat',
      'bbdaily',
      'country delight',
      'milkbasket',
      'licious',
      'freshmenu',
      'carrefour',
    ],
    'Transport': [
      'uber',
      'ola',
      'rapido',
      'namma yatri',
      'blusmart',
      'irctc',
      'metro',
      'bmrc',
      'dmrc',
      'fastag',
      'toll',
      'parking',
      'indianoil',
      'indian oil',
      'hpcl',
      'bpcl',
      'bharat petroleum',
      'hindustan petroleum',
      'shell',
      'petrol',
      'diesel',
      'fuel',
      'cng',
      'redbus',
      'indigo',
      'air india',
      'vistara',
      'akasa',
      'spicejet',
      'makemytrip',
      'goibibo',
      'cleartrip',
      'ixigo',
      'yatra',
      'rail',
      'cab',
      'auto',
    ],
    'Bills': [
      'airtel',
      'jio',
      'vodafone',
      'vi prepaid',
      'vi postpaid',
      'bsnl',
      'act fibernet',
      'excitel',
      'hathway',
      'broadband',
      'wifi',
      'recharge',
      'postpaid',
      'prepaid',
      'electricity',
      'bescom',
      'mseb',
      'tata power',
      'adani power',
      'power',
      'water bill',
      'gas bill',
      'indane',
      'hp gas',
      'bharat gas',
      'igl',
      'mgl',
      'dth',
      'tata play',
      'dishtv',
      'dish tv',
      'insurance',
      'lic',
      'utility',
      'billdesk',
      'bbps',
      'mobile bill',
      'telecom',
    ],
    'Shopping': [
      'amazon',
      'flipkart',
      'myntra',
      'ajio',
      'nykaa',
      'meesho',
      'snapdeal',
      'tata cliq',
      'croma',
      'reliance digital',
      'vijay sales',
      'decathlon',
      'ikea',
      'zara',
      'h&m',
      'uniqlo',
      'westside',
      'pantaloons',
      'shoppers stop',
      'lifestyle',
      'apple store',
      'samsung',
      'firstcry',
      'lenskart',
      'titan',
      'tanishq',
      'mall',
      'apparel',
      'clothing',
      'electronics',
    ],
    'Health': [
      'apollo',
      '1mg',
      'tata 1mg',
      'pharmeasy',
      'netmeds',
      'medplus',
      'pharmacy',
      'medical',
      'chemist',
      'clinic',
      'hospital',
      'diagnostics',
      'pathlabs',
      'dr lal',
      'thyrocare',
      'practo',
      'doctor',
      'dental',
      'health',
      'lab',
      'fortis',
      'max health',
      'manipal',
      'narayana',
      'medanta',
      'cult.fit',
      'curefit',
      'gym',
    ],
    'Entertainment': [
      'netflix',
      'spotify',
      'prime video',
      'amazon prime',
      'hotstar',
      'disney',
      'sonyliv',
      'zee5',
      'jiocinema',
      'youtube',
      'apple music',
      'bookmyshow',
      'pvr',
      'inox',
      'cinepolis',
      'cinema',
      'movie',
      'steam',
      'playstation',
      'xbox',
      'nintendo',
      'google play',
      'gaming',
      'club',
      'concert',
    ],
    'EMI': [
      'emi',
      'loan',
      'bajaj finserv',
      'hdfc ltd',
      'home loan',
      'car loan',
      'personal loan',
      'instalment',
      'installment',
      'lazypay',
      'simpl',
      'zestmoney',
      'slice',
      'cred club',
      'credit card bill',
    ],
    'Rent': [
      'rent',
      'nobroker',
      'housing',
      'cred rent',
      'landlord',
      'lease',
      'maintenance',
      'society',
    ],
  };

  static const _incomeRules = <String, List<String>>{
    'Salary': [
      'salary',
      'payroll',
      'stipend',
      'wages',
      'neft cr',
      'sal cr',
    ],
    'Refund': [
      'refund',
      'reversal',
      'reversed',
      'cashback',
      'chargeback',
      'return',
    ],
    'Interest': [
      'interest',
      'int.pd',
      'int pd',
      'dividend',
      'fd int',
      'sb int',
    ],
    'Gift': [
      'gift',
      'bonus',
      'reward',
    ],
  };

  static const _workKeywords = <String>[
    'aws',
    'amazon web services',
    'azure',
    'google cloud',
    'digitalocean',
    'cloudflare',
    'vercel',
    'netlify',
    'heroku',
    'github',
    'gitlab',
    'openai',
    'anthropic',
    'claude',
    'chatgpt',
    'cursor',
    'notion',
    'slack',
    'zoom',
    'microsoft 365',
    'workspace',
    'atlassian',
    'jira',
    'figma',
    'canva',
    'adobe',
    'linear',
    'wework',
    'awfis',
    'cowork',
    'office',
    'client',
    'vendor',
    'consulting',
    'linkedin',
    'godaddy',
    'namecheap',
    'domain',
    'hosting',
    'server',
    'software',
    'saas',
    'reimburse',
    'corporate',
    'business',
    'conference',
  ];

  static String _searchText(ParsedMessage parsed, String? rawBody) {
    final parts = <String>[?parsed.merchant, ?rawBody];
    return parts.join(' ').toLowerCase();
  }

  static const investmentsCategoryName = 'Investments';
  static const investmentReturnsCategoryName = 'Investment Returns';

  /// Detects an investment debit/credit (SIP, MF, broker, PPF/NPS/EPF, FD/RD,
  /// redemption, dividend, interest payout).
  static InvestmentMatch? guessInvestment(
    ParsedMessage parsed, {
    String? rawBody,
  }) => InvestmentDetector.detect(parsed, rawBody: rawBody);

  /// Suggests a category name matching XPENC's default categories, or `null`
  /// when no strong keyword matched. Checks investment patterns first so
  /// e.g. "MF auto-debit" or "Paytm Money" isn't misread as Transport/Bills,
  /// then checks merchant (higher signal) before falling back to SMS body.
  static String? guessCategoryName(ParsedMessage parsed, {String? rawBody}) {
    final inv = InvestmentDetector.detect(parsed, rawBody: rawBody);
    if (inv != null) {
      if (parsed.direction == TxDirection.credit) {
        if (inv.kind == InvestmentKind.redemption) {
          return investmentReturnsCategoryName;
        }
        return 'Interest';
      }
      return investmentsCategoryName;
    }

    final rules = parsed.direction == TxDirection.credit
        ? _incomeRules
        : _expenseRules;

    final merchant = parsed.merchant?.toLowerCase() ?? '';
    if (merchant.isNotEmpty) {
      for (final entry in rules.entries) {
        if (entry.value.any(merchant.contains)) return entry.key;
      }
    }

    final body = rawBody?.toLowerCase() ?? '';
    if (body.isNotEmpty) {
      for (final entry in rules.entries) {
        if (entry.value.any(body.contains)) return entry.key;
      }
    }
    return null;
  }

  /// Matches a guessed category name against the user's actual categories
  /// (case-insensitive, matching direction, not archived).
  static CategoryRow? matchCategory(
    ParsedMessage parsed,
    List<CategoryRow> categories, {
    String? rawBody,
  }) {
    final kind = parsed.direction == TxDirection.credit
        ? CategoryKind.income
        : CategoryKind.expense;
    final guessed = guessCategoryName(parsed, rawBody: rawBody);
    if (guessed == null) return null;
    final target = guessed.toLowerCase();
    for (final c in categories) {
      if (c.kind == kind &&
          !c.isArchived &&
          c.name.trim().toLowerCase() == target) {
        return c;
      }
    }
    return null;
  }

  /// Suggests `'Work'` or `'Personal'`. Defaults to `'Personal'`.
  static String guessProfileName(ParsedMessage parsed, {String? rawBody}) {
    final text = _searchText(parsed, rawBody);
    if (_workKeywords.any(text.contains)) return workProfile;
    return personalProfile;
  }

  /// Heuristic for whether a bank SMS refers to a credit card rather than a
  /// bank savings/checking account.
  static bool isCreditCardMessage(String body) {
    final lower = body.toLowerCase();
    return lower.contains('credit card') ||
        lower.contains('cc ending') ||
        lower.contains('card no') ||
        lower.contains('card ending') ||
        RegExp(r'\bcc\s*[x*]*\d{4}\b').hasMatch(lower) ||
        lower.contains('credit limit');
  }
}
