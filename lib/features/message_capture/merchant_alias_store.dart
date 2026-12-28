import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

/// Persists user-defined merchant alias overrides (`pattern -> clean name`)
/// in a local JSON file (`merchant_aliases.json`) so no Drift schema
/// migration is required and everything stays 100% on-device.
class MerchantAliasStore {
  const MerchantAliasStore._();

  static const _fileName = 'merchant_aliases.json';

  static Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/$_fileName');
  }

  static Future<Map<String, String>> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return const {};
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return const {};
      final out = <String, String>{};
      for (final entry in raw.entries) {
        final k = entry.key?.toString().trim() ?? '';
        final v = entry.value?.toString().trim() ?? '';
        if (k.isNotEmpty && v.isNotEmpty) out[k] = v;
      }
      return out;
    } catch (_) {
      return const {};
    }
  }

  static Future<void> save(Map<String, String> aliases) async {
    final f = await _file();
    await f.writeAsString(jsonEncode(aliases));
  }

  static Future<Map<String, String>> upsert(String pattern, String name) async {
    final k = pattern.trim();
    final v = name.trim();
    if (k.isEmpty || v.isEmpty) return load();
    final current = Map<String, String>.from(await load())..[k] = v;
    await save(current);
    return current;
  }

  static Future<Map<String, String>> remove(String pattern) async {
    final current = Map<String, String>.from(await load())
      ..remove(pattern.trim());
    await save(current);
    return current;
  }
}

final merchantAliasesProvider = FutureProvider<Map<String, String>>(
  (_) => MerchantAliasStore.load(),
);
