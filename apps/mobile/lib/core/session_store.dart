import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Device credentials never go into preferences, backups or browser storage.
class SessionStore {
  static const _storage = FlutterSecureStorage();
  static Future<Map<String, dynamic>?> read(String key) async {
    if (kIsWeb) return null;
    final text = await _storage.read(key: key);
    if (text == null) return null;
    try {
      final data = jsonDecode(text) as Map<String, dynamic>;
      final expires = DateTime.parse(data['expiresAt'] as String);
      if (DateTime.now().isBefore(expires)) return data;
    } catch (_) {
      // Corrupt or expired credentials must never restore access.
    }
    await delete(key);
    return null;
  }

  static Future<void> write(String key, Map<String, dynamic> value) async {
    if (!kIsWeb) await _storage.write(key: key, value: jsonEncode(value));
  }

  static Future<void> delete(String key) async {
    if (!kIsWeb) await _storage.delete(key: key);
  }

  static Future<void> clearDevice() async {
    if (!kIsWeb) await _storage.deleteAll();
  }

  static String adminKey(String userId) => 'orcex.admin.$userId';
}
