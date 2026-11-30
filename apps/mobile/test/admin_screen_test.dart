import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:fera_mobile/core/api_client.dart';
import 'package:fera_mobile/features/admin/admin_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class FakeAdminServer {
  final invitations = <Map<String, dynamic>>[];
  final userChanges = <Map<String, dynamic>>[];
  final users = <Map<String, dynamic>>[];
  int confirmations = 0;
  Future<http.Response> handle(http.Request request) async {
    expect(request.headers['authorization'], 'Bearer owner-google');
    Object result = {};
    if (request.url.path == '/v1/me') {
      result = {'id': 'owner-id'};
    } else if (request.url.path == '/v1/admin/session') {
      confirmations++;
      expect(jsonDecode(request.body), {'code': '123456'});
      result = {'session': List.filled(43, 'a').join(), 'expiresIn': 604800};
    } else {
      expect(request.headers['x-admin-session'], List.filled(43, 'a').join());
      if (request.url.path == '/v1/admin/overview') {
        result = {'users': users, 'invitations': [], 'audit': []};
      }
      if (request.url.path.startsWith('/v1/admin/users/')) {
        userChanges.add({
          'path': request.url.path,
          ...jsonDecode(request.body) as Map<String, dynamic>,
        });
        result = {'id': 'teammate-id'};
      }
      if (request.url.path == '/v1/admin/invitations') {
        invitations.add(jsonDecode(request.body) as Map<String, dynamic>);
        result = {'status': 'pending'};
      }
    }
    return http.Response(
      jsonEncode(result),
      200,
      headers: {'content-type': 'application/json'},
    );
  }
}

Future<void> open(WidgetTester tester, FakeAdminServer server) async {
  await tester.binding.setSurfaceSize(const Size(1100, 1400));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final api = ApiClient(
    baseUrl: 'http://localhost',
    token: 'owner-google',
    client: MockClient(server.handle),
  );
  addTearDown(api.close);
  await tester.pumpWidget(MaterialApp(home: AdminScreen(api: api)));
  await tester.pumpAndSettle();
}

Future<void> unlock(WidgetTester tester) async {
  await tester.enterText(
    find.widgetWithText(TextField, 'Código do autenticador'),
    '123456',
  );
  await tester.tap(find.text('Desbloquear administração'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  testWidgets(
    'permissions cannot be submitted before MFA or before confirmation',
    (tester) async {
      final server = FakeAdminServer();
      await open(tester, server);
      expect(find.text('Revisar autorização'), findsNothing);
      await unlock(tester);
      await tester.ensureVisible(find.text('Convidar pessoa por e-mail'));
      await tester.tap(find.text('Convidar pessoa por e-mail'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'E-mail da conta Google'),
        'teammate@example.invalid',
      );
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Motivo da autorização'),
        'Acesso da equipe autorizado',
      );
      await tester.ensureVisible(find.text('Revisar autorização'));
      await tester.tap(find.text('Revisar autorização'));
      await tester.pumpAndSettle();
      expect(server.invitations, isEmpty);
      expect(find.textContaining('teammate@example.invalid'), findsWidgets);
      await tester.tap(find.text('Confirmar autorização'));
      await tester.pumpAndSettle();
      expect(server.invitations.single['email'], 'teammate@example.invalid');
      expect(server.invitations.single['role'], 'seller');
      expect(server.invitations.single['commandId'], isNotEmpty);
    },
  );
  testWidgets('expiring the administrative session hides access management', (
    tester,
  ) async {
    final server = FakeAdminServer();
    await open(tester, server);
    await unlock(tester);
    expect(find.text('Gerenciar acessos'), findsOneWidget);
    await tester.pump(const Duration(days: 7));
    await tester.pumpAndSettle();
    expect(find.text('Gerenciar acessos'), findsNothing);
    expect(find.text('Confirme seu acesso'), findsOneWidget);
    expect(find.text('Revisar autorização'), findsNothing);
  });
  testWidgets(
    'closing and reopening admin restores grant; explicit lock removes it',
    (tester) async {
      final server = FakeAdminServer();
      await open(tester, server);
      await unlock(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await open(tester, server);
      expect(find.text('Gerenciar acessos'), findsOneWidget);
      await tester.tap(find.byTooltip('Bloquear administração'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await open(tester, server);
      expect(find.text('Confirme seu acesso'), findsOneWidget);
    },
  );
  testWidgets('existing user roles can be changed without retyping email', (
    tester,
  ) async {
    final server = FakeAdminServer();
    server.users.add({
      'id': 'teammate-id',
      'display_name': 'Integrante',
      'email': 'teammate@example.invalid',
      'role': 'buyer',
      'seller_approved': false,
      'admin_eligible': false,
      'mfa_active': false,
    });
    await open(tester, server);
    await unlock(tester);
    await tester.ensureVisible(find.text('Editar perfis'));
    await tester.tap(find.text('Editar perfis'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Vendedor'));
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Motivo da alteração'),
      'Acesso comercial autorizado',
    );
    await tester.tap(find.text('Salvar perfis'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(server.userChanges.single['seller'], true);
    expect(server.userChanges.single['admin'], false);
    expect(
      server.userChanges.single['path'],
      '/v1/admin/users/teammate-id/access',
    );
    expect(server.userChanges.single.containsKey('email'), false);
  });
  testWidgets(
    'reset MFA asks for fresh operator code before submitting target command',
    (tester) async {
      final server = FakeAdminServer();
      server.users.add({
        'id': 'teammate-id',
        'display_name': 'Integrante',
        'email': 'teammate@example.invalid',
        'role': 'buyer',
        'seller_approved': false,
        'admin_eligible': true,
        'mfa_active': true,
      });
      await open(tester, server);
      await unlock(tester);
      await tester.ensureVisible(find.text('Redefinir MFA'));
      await tester.tap(find.text('Redefinir MFA'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Motivo da alteração'),
        'Autenticador perdido pelo usuario',
      );
      await tester.tap(find.text('Continuar redefinição'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(server.userChanges, isEmpty);
      await tester.enterText(
        find.widgetWithText(TextField, 'Seu código do autenticador'),
        '123456',
      );
      await tester.tap(find.text('Confirmar'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(server.confirmations, 2);
      expect(
        server.userChanges.single['path'],
        '/v1/admin/users/teammate-id/reset-mfa',
      );
      expect(server.userChanges.single.containsKey('code'), false);
    },
  );
}
