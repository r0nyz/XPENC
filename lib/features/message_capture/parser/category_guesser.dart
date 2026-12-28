import '../../../data/database.dart';
import '../../../data/tables.dart';
import 'bank_message.dart';

/// Offline keyword matcher that suggests a category and a Personal/Work
/// profile from a parsed bank SMS. Never touches the network.
///
/// Order of checks:
/// 1. User's own custom category names (if a category name appears in merchant/body)
/// 2. Specific merchant / keyword match in [ParsedMessage.merchant]
/// 3. Fallback keyword match in the raw SMS body
///
/// Short/ambiguous words use regex word boundaries (`\b`) so tokens like
/// `gas`, `lab`, `dr`, `pg`, `vi`, `si`, `cb` don't match inside unrelated words.
class CategoryGuesser {
  const CategoryGuesser._();

  static const personalProfile = 'Personal';
  static const workProfile = 'Work';

  static const _expenseRules = <String, List<String>>{
    'Food': [
      'swiggy',
      'zomato',
      'dominos',
      "domino's",
      'pizza hut',
      'pizza',
      'mcdonald',
      'kfc',
      'burger king',
      'burger',
      'wendys',
      'taco bell',
      'popeyes',
      'subway',
      'starbucks',
      'third wave',
      'blue tokai',
      'barista',
      'chaayos',
      'chai point',
      'cafe coffee',
      'ccd',
      'cafe',
      'coffee',
      'restaurant',
      'restaurent',
      'biryani',
      'dineout',
      'eazydiner',
      'food',
      'foods',
      'bakery',
      'bakers',
      'cake',
      'pastry',
      'haldiram',
      'bikaner',
      'barbeque',
      'bbq',
      'dhaba',
      'bhojanalay',
      'tiffin',
      'canteen',
      'kitchen',
      'juice',
      'lassi',
      'ice cream',
      'baskin',
      'kulfi',
      'sweets',
      'mithai',
      'udupi',
      'saravana',
      'behrouz',
      'faasos',
      'ovenstory',
      'box8',
      'eatfit',
      'rebel foods',
      'dosa',
      'idli',
      'paratha',
      'momos',
      'shawarma',
      'kebab',
      'tandoor',
      'curry',
      'noodle',
      'sushi',
      'brewery',
      'lounge',
      'liquor',
      'talabat',
      'hotel',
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
      "nature's basket",
      'spencer',
      'ratnadeep',
      'star bazaar',
      'vishal mega',
      'big bazaar',
      'kirana',
      'provision',
      'provisions',
      'supermarket',
      'supermart',
      'hypermarket',
      'general store',
      'departmental',
      'grocery',
      'groceries',
      'dairy',
      'amul',
      'nandini',
      'mother dairy',
      'aavin',
      'milk',
      'paneer',
      'vegetable',
      'sabzi',
      'fruits',
      'fruit',
      'bazaar',
      'bazar',
      'mandi',
      'meat',
      'chicken',
      'mutton',
      'fish',
      'seafood',
      'bbdaily',
      'country delight',
      'milkbasket',
      'licious',
      'freshtohome',
      'freshmenu',
      'organic',
      'carrefour',
    ],
    'Transport': [
      'uber',
      'rapido',
      'namma yatri',
      'blusmart',
      'indrive',
      'meru',
      'irctc',
      'train',
      'metro',
      'bmrc',
      'dmrc',
      'fastag',
      'nhai',
      'toll',
      'parking',
      'indianoil',
      'indian oil',
      'iocl',
      'hpcl',
      'bpcl',
      'bharat petro',
      'hindustan petro',
      'nayara',
      'essar',
      'petrol',
      'diesel',
      'fuel',
      'filling station',
      'fuel pump',
      'redbus',
      'abhibus',
      'ksrtc',
      'tsrtc',
      'apsrtc',
      'msrtc',
      'bmtc',
      'indigo',
      'air india',
      'vistara',
      'akasa',
      'spicejet',
      'makemytrip',
      'goibibo',
      'cleartrip',
      'ixigo',
      'easemytrip',
      'yatra',
      'airline',
      'flight',
      'taxi',
      'rickshaw',
      'garage',
      'tyre',
      'car wash',
      'ather',
      'ev charging',
      'travel',
      'travels',
      'motors',
      'service center',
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
      'spectranet',
      'broadband',
      'fiber',
      'wifi',
      'internet',
      'recharge',
      'postpaid',
      'prepaid',
      'electricity',
      'electric',
      'bescom',
      'mseb',
      'mahavitaran',
      'tsspdcl',
      'tsnpdcl',
      'apepdcl',
      'tangedco',
      'kseb',
      'uppcl',
      'cesc',
      'torrent power',
      'tata power',
      'adani power',
      'water bill',
      'bwssb',
      'hmwsb',
      'gas bill',
      'indane',
      'hp gas',
      'bharat gas',
      'adani gas',
      'gujarat gas',
      'tata play',
      'tata sky',
      'sun direct',
      'dishtv',
      'dish tv',
      'insurance',
      'hdfc life',
      'icici prudential',
      'sbi life',
      'max life',
      'star health',
      'bajaj allianz',
      'acko',
      'policybazaar',
      'utility',
      'billdesk',
      'bbps',
      'mobile bill',
      'telecom',
      'municipal',
      'property tax',
      'challan',
      'tuition',
      'school',
      'college',
      'university',
      'coursera',
      'udemy',
      'google cloud',
      'azure',
      'openai',
      'anthropic',
      'github',
      'cloudflare',
      'godaddy',
    ],
    'Shopping': [
      'amazon',
      'flipkart',
      'myntra',
      'ajio',
      'nykaa',
      'meesho',
      'snapdeal',
      'shopsy',
      'tata cliq',
      'croma',
      'reliance digital',
      'vijay sales',
      'bajaj electronics',
      'poorvika',
      'sangeetha',
      'decathlon',
      'ikea',
      'pepperfry',
      'urban ladder',
      'zara',
      'uniqlo',
      'westside',
      'zudio',
      'pantaloons',
      'shoppers stop',
      'lifestyle',
      'max fashion',
      'reliance trends',
      'fabindia',
      'biba',
      'allen solly',
      'peter england',
      'van heusen',
      'louis philippe',
      'puma',
      'nike',
      'adidas',
      'skechers',
      'bata',
      'apple store',
      'samsung',
      'oneplus',
      'xiaomi',
      'firstcry',
      'lenskart',
      'titan',
      'fastrack',
      'tanishq',
      'malabar',
      'kalyan',
      'joyalukkas',
      'caratlane',
      'urban company',
      'urbanclap',
      'salon',
      'parlour',
      'barber',
      'laundry',
      'dry clean',
      'tailor',
      'stationery',
      'stationary',
      'crossword',
      'books',
      'furniture',
      'hardware',
      'garment',
      'textile',
      'saree',
      'silk',
      'jewel',
      'apparel',
      'clothing',
      'fashion',
      'footwear',
      'shoes',
      'optical',
      'electronics',
      'ferns',
      'plaza',
      'emporium',
      'traders',
      'enterprises',
      'store',
      'shop',
    ],
    'Health': [
      'apollo',
      '1mg',
      'tata 1mg',
      'pharmeasy',
      'netmeds',
      'medplus',
      'wellness forever',
      'truemeds',
      'pharmacy',
      'pharma',
      'medical',
      'medicine',
      'chemist',
      'clinic',
      'hospital',
      'nursing home',
      'healthcare',
      'health care',
      'diagnostics',
      'diagnostic',
      'pathology',
      'pathlabs',
      'dr lal',
      'thyrocare',
      'metropolis',
      'practo',
      'doctor',
      'dental',
      'dentist',
      'physio',
      'health',
      'fortis',
      'max health',
      'manipal',
      'narayana',
      'medanta',
      'yashoda',
      'kims',
      'aster',
      'rainbow',
      'cloudnine',
      'cult.fit',
      'cultfit',
      'curefit',
      'anytime fitness',
      'fitness',
      'gym',
      'yoga',
      'ayurved',
      'homeo',
    ],
    'Entertainment': [
      'netflix',
      'spotify',
      'prime video',
      'amazon prime',
      'jiohotstar',
      'hotstar',
      'disney',
      'sonyliv',
      'zee5',
      'jiocinema',
      'youtube',
      'apple music',
      'apple tv',
      'jiosaavn',
      'gaana',
      'wynk',
      'bookmyshow',
      'paytm insider',
      'district.in',
      'zomato district',
      'pvr',
      'inox',
      'cinepolis',
      'cinema',
      'multiplex',
      'theatre',
      'theater',
      'movie',
      'steam',
      'playstation',
      'xbox',
      'nintendo',
      'epic games',
      'google play',
      'app store',
      'gaming',
      'arcade',
      'bowling',
      'wonderla',
      'imagica',
      'concert',
      'club',
    ],
    'EMI': [
      'loan',
      'bajaj finserv',
      'bajaj finance',
      'hdfc ltd',
      'home loan',
      'car loan',
      'auto loan',
      'personal loan',
      'gold loan',
      'instalment',
      'installment',
      'lazypay',
      'simpl',
      'zestmoney',
      'slice',
      'postpe',
      'cred club',
      'credit card bill',
      'card payment',
      'cc bill',
      'auto debit',
      'auto-debit',
      'autodebit',
      'auto pay',
      'autopay',
      'e-mandate',
      'emandate',
      'mandate',
      'standing instruction',
      'nach',
      'muthoot',
      'manappuram',
      'tata capital',
      'l&t finance',
      'repayment',
    ],
    'Rent': [
      'nobroker',
      'housing.com',
      'magicbricks',
      'cred rent',
      'landlord',
      'maintenance',
      'mygate',
      'nobrokerhood',
      'society',
      'apartment',
      'hostel',
      'coliving',
      'stanza',
      'zolo',
    ],
  };

  /// Word-boundary tokens that are too short/ambiguous for plain `contains`.
  /// Checked in order, so specific compound rules (e.g. `auto-debit` in EMI)
  /// still win before `\bauto\b` in Transport.
  static final _expenseBoundaryRules = <String, RegExp>{
    'Food': RegExp(r'\b(bar|tea|bun|chai|mess|pub|wine)\b'),
    'Groceries': RegExp(r'\bmart\b'),
    'Transport': RegExp(r'\b(ola|bus|ev|cab|auto|oil|rail|cng|shell)\b'),
    'Bills': RegExp(r'\b(gas|vi|tax|fee|fees|lic|ecs|sip|lpg|igl|mgl|dth|d2h|power|aws)\b'),
    'Health': RegExp(r'\b(dr|lab|labs|mri|xray|eye|ent)\b'),
    'EMI': RegExp(r'\bemi\b'),
    'Rent': RegExp(r'\b(rent|lease|pg|flat)\b'),
    'Shopping': RegExp(r'\b(mi|h&m|gift|shop|mall)\b'),
  };

  static const _incomeRules = <String, List<String>>{
    'Salary': [
      'salary',
      'payroll',
      'stipend',
      'wages',
      'sal cr',
      'sal credit',
      'salary cr',
      'infosys',
      'wipro',
      'accenture',
      'cognizant',
      'capgemini',
      'deloitte',
      'tech mahindra',
    ],
    'Refund': [
      'refund',
      'reversal',
      'reversed',
      'cashback',
      'chargeback',
      'reward credit',
      'claim settlement',
      'insurance claim',
    ],
    'Interest': [
      'interest',
      'int.pd',
      'int pd',
      'int cr',
      'dividend',
      'fd int',
      'rd int',
      'sb int',
    ],
    'Gift': [
      'bonus',
    ],
    'Profit': [
      'profit',
      'payout',
      'settlement',
      'commission',
      'freelance',
      'zerodha',
      'groww',
      'upstox',
      'mutual fund',
      'redemption',
    ],
  };

  static final _incomeBoundaryRules = <String, RegExp>{
    'Salary': RegExp(r'\b(tcs|hcl)\b'),
    'Refund': RegExp(r'\bclaim\b'),
    'Interest': RegExp(r'\bppf\b'),
    'Gift': RegExp(r'\b(gift|prize)\b'),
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

  static String? _matchRules(
    String text,
    Map<String, List<String>> rules, {
    Map<String, RegExp>? boundaryRules,
  }) {
    for (final entry in rules.entries) {
      if (entry.value.any(text.contains)) return entry.key;
    }
    if (boundaryRules != null) {
      for (final entry in boundaryRules.entries) {
        if (entry.value.hasMatch(text)) return entry.key;
      }
    }
    return null;
  }

  /// Suggests a category name matching XPENC's default categories, or `null`
  /// when no strong keyword matched. Checks merchant first (higher signal)
  /// before falling back to the full SMS body.
  static String? guessCategoryName(ParsedMessage parsed, {String? rawBody}) {
    final isIncome = parsed.direction == TxDirection.credit;
    final rules = isIncome ? _incomeRules : _expenseRules;
    final boundaries = isIncome ? _incomeBoundaryRules : _expenseBoundaryRules;

    final merchant = parsed.merchant?.toLowerCase() ?? '';
    if (merchant.isNotEmpty) {
      final hit = _matchRules(merchant, rules, boundaryRules: boundaries);
      if (hit != null) return hit;
    }

    final body = rawBody?.toLowerCase() ?? '';
    if (body.isNotEmpty) {
      final hit = _matchRules(body, rules, boundaryRules: boundaries);
      if (hit != null) return hit;
    }
    return null;
  }

  /// Matches a guessed category (or one of the user's own custom categories!)
  /// against the user's active categories matching [parsed.direction].
  static CategoryRow? matchCategory(
    ParsedMessage parsed,
    List<CategoryRow> categories, {
    String? rawBody,
  }) {
    final kind = parsed.direction == TxDirection.credit
        ? CategoryKind.income
        : CategoryKind.expense;
    final eligible = [
      for (final c in categories)
        if (c.kind == kind && !c.isArchived) c,
    ];
    if (eligible.isEmpty) return null;

    // 1) Check if any of the user's own category names (len >= 3) appear in
    //    the merchant name first, then SMS body.
    final merchant = parsed.merchant?.toLowerCase() ?? '';
    final body = rawBody?.toLowerCase() ?? '';
    if (merchant.isNotEmpty) {
      for (final c in eligible) {
        final name = c.name.trim().toLowerCase();
        if (name.length >= 3 && merchant.contains(name)) return c;
      }
    }

    // 2) Built-in keyword rules (merchant first, then body).
    final guessed = guessCategoryName(parsed, rawBody: rawBody);
    if (guessed != null) {
      final target = guessed.toLowerCase();
      for (final c in eligible) {
        if (c.name.trim().toLowerCase() == target) return c;
      }
    }

    // 3) Check user's custom category names in the SMS body.
    if (body.isNotEmpty) {
      for (final c in eligible) {
        final name = c.name.trim().toLowerCase();
        if (name.length >= 4 && body.contains(name)) return c;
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
