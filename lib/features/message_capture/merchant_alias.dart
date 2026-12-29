/// Cleans messy Indian UPI VPAs and bank gateway strings into readable
/// canonical merchant names, and applies optional user-defined aliases.
class MerchantAlias {
  const MerchantAlias._();

  static final List<(RegExp, String)> _builtinAliases = [
    (RegExp(r'\bswiggy\b|bundl\s*tech', caseSensitive: false), 'Swiggy'),
    (RegExp(r'\bzomato\b|eternal\s*ltd', caseSensitive: false), 'Zomato'),
    (RegExp(r'\bblinkit\b|grofers', caseSensitive: false), 'Blinkit'),
    (RegExp(r'\bzepto\b|kiranakart', caseSensitive: false), 'Zepto'),
    (RegExp(r'\bbigbasket\b|supermarket\s*grocery', caseSensitive: false), 'BigBasket'),
    (RegExp(r'\bamazon\b|amzn\b', caseSensitive: false), 'Amazon'),
    (RegExp(r'\bflipkart\b', caseSensitive: false), 'Flipkart'),
    (RegExp(r'\bmyntra\b', caseSensitive: false), 'Myntra'),
    (RegExp(r'\buber\b', caseSensitive: false), 'Uber'),
    (RegExp(r'\bola\s*(?:cabs|money)?\b|ani\s*tech', caseSensitive: false), 'Ola'),
    (RegExp(r'\brapido\b', caseSensitive: false), 'Rapido'),
    (RegExp(r'\birctc\b', caseSensitive: false), 'IRCTC'),
    (RegExp(r'\bnetflix\b', caseSensitive: false), 'Netflix'),
    (RegExp(r'\bspotify\b', caseSensitive: false), 'Spotify'),
    (RegExp(r'\bairtel\b|bharti\s*airtel', caseSensitive: false), 'Airtel'),
    (RegExp(r'\bjio\b|reliance\s*jio', caseSensitive: false), 'Jio'),
    (RegExp(r'\bgroww\b|nextbillion', caseSensitive: false), 'Groww'),
    (RegExp(r'\bzerodha\b|\bkite\b', caseSensitive: false), 'Zerodha'),
    (RegExp(r'\bupstox\b|rksv\b', caseSensitive: false), 'Upstox'),
    (RegExp(r'\bangel\s*one\b|\bangelone\b', caseSensitive: false), 'Angel One'),
    (RegExp(r'\bkuvera\b', caseSensitive: false), 'Kuvera'),
    (RegExp(r'\bindmoney\b', caseSensitive: false), 'INDmoney'),
    (RegExp(r'\bpaytm\s*money\b', caseSensitive: false), 'Paytm Money'),
    (RegExp(r'\bbookmyshow\b|bigtree\s*ent', caseSensitive: false), 'BookMyShow'),
    (RegExp(r'\bapollo\s*(?:pharmacy|hosp)?\b', caseSensitive: false), 'Apollo'),
    (RegExp(r'\b1mg\b', caseSensitive: false), 'Tata 1mg'),
    (RegExp(r'\bpharmeasy\b', caseSensitive: false), 'PharmEasy'),
    (RegExp(r'\bdmart\b|avenue\s*supermarts', caseSensitive: false), 'DMart'),
    (RegExp(r'\bcred\b|dreamplug', caseSensitive: false), 'CRED'),
    (RegExp(r'\bphonepe\b', caseSensitive: false), 'PhonePe'),
    (RegExp(r'\bopenai\b|chatgpt', caseSensitive: false), 'OpenAI'),
    (RegExp(r'\banthropic\b|\bclaude\b', caseSensitive: false), 'Anthropic'),
    (RegExp(r'\bgithub\b', caseSensitive: false), 'GitHub'),
    (RegExp(r'\baws\b|amazon\s*web\s*services', caseSensitive: false), 'AWS'),
  ];

  static final _vpaDomainRe = RegExp(r'@[a-z0-9.\-_]+$', caseSensitive: false);
  static final _qrNoiseRe = RegExp(
    r'^(?:upi|imps|neft|rtgs|pos|paytmqr|bharatpe|q\d+)[/\-\s*]+(?:(?:p2[ma]|\d+)[/\-\s*]+)*',
    caseSensitive: false,
  );
  static final _citySuffixRe = RegExp(
    r'\s*(?:\*|\-)\s*(?:bangalore|bengaluru|mumbai|delhi|hyderabad|pune|chennai|kolkata|gurgaon|noida|ind)\b.*$',
    caseSensitive: false,
  );

  /// Normalizes [raw] merchant/VPA text into a clean display name.
  /// Checks [customAliases] first (case-insensitive substring match), then
  /// built-in Indian merchant aliases, then strips UPI/QR noise.
  static String clean(
    String? raw, {
    Map<String, String> customAliases = const {},
  }) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return '';

    final lower = trimmed.toLowerCase();
    for (final entry in customAliases.entries) {
      final needle = entry.key.trim().toLowerCase();
      if (needle.isNotEmpty && lower.contains(needle)) {
        return entry.value.trim();
      }
    }

    for (final (re, canonical) in _builtinAliases) {
      if (re.hasMatch(trimmed)) return canonical;
    }

    var s = trimmed
        .replaceAll(_vpaDomainRe, '')
        .replaceAll(_qrNoiseRe, '')
        .replaceAll(_citySuffixRe, '')
        .replaceAll(RegExp(r'[_*]+'), ' ')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    if (s.isEmpty) return trimmed;
    return _titleCaseIfAllUpper(s);
  }

  static String _titleCaseIfAllUpper(String s) {
    final letters = s.replaceAll(RegExp(r'[^A-Za-z]'), '');
    if (letters.isEmpty || letters != letters.toUpperCase()) return s;
    return s
        .split(' ')
        .map(
          (w) => w.isEmpty
              ? w
              : '${w[0].toUpperCase()}${w.substring(1).toLowerCase()}',
        )
        .join(' ');
  }
}
