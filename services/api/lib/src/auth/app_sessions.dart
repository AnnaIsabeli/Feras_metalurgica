import 'dart:convert';
import 'package:crypto/crypto.dart';

/// Short lived, purpose-bound envelope around a Google token. Identity and roles
/// are still verified against Google and PostgreSQL on every API request.
class AppSessions {
  AppSessions(List<int> key, {DateTime Function()? clock})
    : _key = Hmac(
        sha256,
        key,
      ).convert(utf8.encode('orcex-app-session-v1')).bytes,
      now = clock ?? DateTime.now;
  final List<int> _key;
  final DateTime Function() now;
  String sign(String text) => base64Url
      .encode(Hmac(sha256, _key).convert(utf8.encode(text)).bytes)
      .replaceAll('=', '');
  Map<String, dynamic> issue(String googleToken) {
    final claims =
        jsonDecode(
              utf8.decode(
                base64Url.decode(
                  base64Url.normalize(googleToken.split('.')[1]),
                ),
              ),
            )
            as Map;
    final googleExpiry = DateTime.fromMillisecondsSinceEpoch(
      (claims['exp'] as int) * 1000,
    );
    final deadline = now().add(const Duration(minutes: 10));
    final expiry = googleExpiry.isBefore(deadline) ? googleExpiry : deadline;
    if (!expiry.isAfter(now())) throw const FormatException('Expired identity');
    final payload = base64Url
        .encode(
          utf8.encode(
            jsonEncode({
              'google': googleToken,
              'expiresAt': expiry.toUtc().toIso8601String(),
            }),
          ),
        )
        .replaceAll('=', '');
    return {
      'token': 'orcex.$payload.${sign(payload)}',
      'expiresAt': expiry.toUtc().toIso8601String(),
      'name': claims['name'] ?? '',
      'email': claims['email'] ?? '',
      'photoUrl': claims['picture'],
    };
  }

  Map<String, dynamic>? read(String? token) {
    try {
      if (token == null || token.length > 8000) return null;
      final parts = token.split('.');
      if (parts.length != 3 || parts[0] != 'orcex') return null;
      final expected = sign(parts[1]);
      if (expected.length != parts[2].length) return null;
      var difference = 0;
      for (var i = 0; i < expected.length; i++) {
        difference |= expected.codeUnitAt(i) ^ parts[2].codeUnitAt(i);
      }
      if (difference != 0) return null;
      final data =
          jsonDecode(
                utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
              )
              as Map<String, dynamic>;
      if (!now().isBefore(DateTime.parse(data['expiresAt'] as String))) {
        return null;
      }
      if (data['google'] is! String) return null;
      return data;
    } catch (_) {
      return null;
    }
  }
}
