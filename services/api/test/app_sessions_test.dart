import 'dart:convert';
import 'package:fera_api/src/auth/app_sessions.dart';
import 'package:fera_api/src/auth/principal.dart';
import 'package:fera_api/src/http/app.dart';
import 'package:fera_api/src/quotes/quote_service.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'app_test.dart' show MemoryQuotes;

class VerifiedSessionIdentity implements IdentityVerifier {
  VerifiedSessionIdentity(this.token);
  final String token;
  @override
  Future<Principal?> verify(String value) async => value == token
      ? const Principal(
          'owner',
          UserRole.seller,
          sellerApproved: true,
          googleVerified: true,
        )
      : null;
}

void main() {
  late DateTime clock;
  late String google;
  late AppSessions sessions;
  late Handler handler;
  setUp(() {
    clock = DateTime.now();
    google =
        'test.${base64Url.encode(utf8.encode(jsonEncode({'exp': clock.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000, 'email': 'test@example.invalid', 'name': 'Test'})))}.test';
    sessions = AppSessions(List.filled(32, 5), clock: () => clock);
    handler = buildHandler(
      quotes: QuoteService(MemoryQuotes()),
      identity: VerifiedSessionIdentity(google),
      sessions: sessions,
      checkDatabase: () async {},
      allowedOrigin: 'https://orcex.shop',
    );
  });
  test(
    'signed session lasts ten minutes, cannot be changed, renewed or replayed after expiry',
    () async {
      final issued = sessions.issue(google);
      final token = issued['token'] as String;
      expect(
        DateTime.parse(issued['expiresAt'] as String).difference(clock),
        const Duration(minutes: 10),
      );
      expect(sessions.read(token)?['google'], google);
      expect(sessions.read('${token}x'), isNull);
      expect(AppSessions(List.filled(32, 6)).read(token), isNull);
      final renewal = await handler(
        Request(
          'POST',
          Uri.parse('https://orcex.shop/v1/session'),
          headers: {'authorization': 'Bearer $token'},
        ),
      );
      expect(renewal.statusCode, 401);
      clock = clock.add(const Duration(minutes: 10));
      expect(sessions.read(token), isNull);
      expect(
        (await handler(
          Request(
            'GET',
            Uri.parse('https://orcex.shop/v1/me'),
            headers: {'authorization': 'Bearer $token'},
          ),
        )).statusCode,
        401,
      );
    },
  );
  test(
    'browser credential is HttpOnly and restore keeps the original deadline',
    () async {
      final response = await handler(
        Request(
          'POST',
          Uri.parse('https://orcex.shop/v1/session'),
          headers: {
            'authorization': 'Bearer $google',
            'origin': 'https://orcex.shop',
            'x-orcex-browser': '1',
          },
        ),
      );
      expect(response.statusCode, 201);
      final cookie = response.headers['set-cookie']!;
      expect(cookie, contains('Secure; HttpOnly; SameSite=Strict'));
      final data = jsonDecode(await response.readAsString()) as Map;
      expect(data['token'], 'cookie-session');
      final restored = await handler(
        Request(
          'GET',
          Uri.parse('https://orcex.shop/v1/session'),
          headers: {'cookie': cookie.split(';').first, 'x-orcex-browser': '1'},
        ),
      );
      final restoredData = jsonDecode(await restored.readAsString()) as Map;
      expect(restored.statusCode, 200);
      expect(restoredData['expiresAt'], data['expiresAt']);
      expect(restoredData['token'], 'cookie-session');
      expect(restoredData['seller'], isTrue);
      final noFlag = await handler(
        Request(
          'GET',
          Uri.parse('https://orcex.shop/v1/session'),
          headers: {'cookie': cookie.split(';').first},
        ),
      );
      expect(
        (jsonDecode(await noFlag.readAsString()) as Map)['token'],
        'cookie-session',
      );
      clock = clock.add(const Duration(minutes: 11));
      final loggedOut = await handler(
        Request(
          'POST',
          Uri.parse('https://orcex.shop/v1/session/logout'),
          headers: {'cookie': cookie.split(';').first},
        ),
      );
      expect(loggedOut.statusCode, 200);
      expect(loggedOut.headersAll['set-cookie'], hasLength(2));
      expect(
        loggedOut.headersAll['set-cookie']!.every(
          (c) => c.contains('Max-Age=0'),
        ),
        isTrue,
      );
    },
  );
}
