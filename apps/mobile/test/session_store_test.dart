import 'package:fera_mobile/core/session_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'login survives a new read until its original ten-minute deadline',
    () async {
      final expiry = DateTime.now()
          .add(const Duration(minutes: 10))
          .toUtc()
          .toIso8601String();
      await SessionStore.write('orcex.login', {
        'token': 'test-only',
        'expiresAt': expiry,
      });
      expect((await SessionStore.read('orcex.login'))?['expiresAt'], expiry);
      await SessionStore.write('orcex.login', {
        'token': 'test-only',
        'expiresAt': DateTime.now()
            .subtract(const Duration(seconds: 1))
            .toIso8601String(),
      });
      expect(await SessionStore.read('orcex.login'), isNull);
      expect(
        await const FlutterSecureStorage().read(key: 'orcex.login'),
        isNull,
      );
    },
  );
  test(
    'admin grants are account specific and explicit removal persists',
    () async {
      final key = SessionStore.adminKey('one');
      await SessionStore.write(key, {
        'session': 'test-only',
        'expiresAt': DateTime.now()
            .add(const Duration(days: 7))
            .toIso8601String(),
      });
      expect(await SessionStore.read(SessionStore.adminKey('two')), isNull);
      expect(await SessionStore.read(key), isNotNull);
      await SessionStore.clearDevice();
      expect(await SessionStore.read(key), isNull);
    },
  );
}
