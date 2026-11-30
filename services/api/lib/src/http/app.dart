import 'dart:convert';
import '../auth/app_sessions.dart';
import '../admin/admin_service.dart';
import '../documents/quote_pdf_service.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import '../auth/principal.dart';
import '../core/api_error.dart';
import '../quotes/quote_service.dart';
import 'pricing_endpoint.dart';
import '../quotes/pricing_service.dart';

Response jsonResponse(int status, Object body) => Response(
  status,
  body: jsonEncode(body),
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Handler buildHandler({
  required QuoteService quotes,
  PricingService? pricings,
  AdminService? admin,
  AppSessions? sessions,
  QuotePdfService? pdfs,
  required IdentityVerifier identity,
  required Future<void> Function() checkDatabase,
  required String allowedOrigin,
}) {
  String? cookie(Request request, String name) {
    for (final part in (request.headers['cookie'] ?? '').split(';')) {
      final pair = part.trim();
      if (pair.startsWith('$name=')) return pair.substring(name.length + 1);
    }
    return null;
  }

  bool browser(Request request) =>
      request.headers['x-orcex-browser'] == '1' ||
      request.headers.containsKey('origin') ||
      cookie(request, '__Host-orcex-login') != null;
  String? accessToken(Request request) {
    final header = request.headers['authorization'];
    return header != null && header.startsWith('Bearer ')
        ? header.substring(7)
        : cookie(request, '__Host-orcex-login');
  }

  String? adminToken(Request request) =>
      request.headers['x-admin-session'] ??
      cookie(request, '__Host-orcex-admin');
  String sessionCookie(String name, String value, int seconds) =>
      '$name=$value; Path=/; Max-Age=$seconds; Secure; HttpOnly; SameSite=Strict';
  Future<Principal> actor(Request request) async {
    var token = accessToken(request);
    if (token != null && token.startsWith('orcex.')) {
      token = sessions?.read(token)?['google'] as String?;
    }
    final principal = token == null ? null : await identity.verify(token);
    if (principal == null) {
      throw const ApiError(401, 'unauthorized', 'Autenticação necessária.');
    }
    return principal;
  }

  Future<Map<String, dynamic>> readJson(Request request) async {
    if (!(request.headers['content-type'] ?? '').toLowerCase().startsWith(
      'application/json',
    )) {
      throw const ApiError(
        415,
        'unsupported_media_type',
        'Envie application/json.',
      );
    }
    final bytes = <int>[];
    await for (final chunk in request.read()) {
      if (bytes.length + chunk.length > 16384) {
        throw const ApiError(
          413,
          'payload_too_large',
          'Solicitação muito grande.',
        );
      }
      bytes.addAll(chunk);
    }
    final Object? data;
    try {
      data = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const ApiError(400, 'invalid_json', 'JSON inválido.');
    }
    if (data is! Map<String, dynamic>) {
      throw const ApiError(400, 'invalid_json', 'Envie um objeto JSON.');
    }
    return data;
  }

  Future<Principal> adminActor(Request request) async {
    final origin = request.headers['origin'];
    if (origin != null && origin != 'https://orcex.shop') {
      throw const ApiError(
        403,
        'origin_denied',
        'Origem administrativa não permitida.',
      );
    }
    return actor(request);
  }

  final router = Router()
    ..get('/health', (Request _) => jsonResponse(200, {'status': 'ok'}))
    ..get('/ready', (Request _) async {
      try {
        await checkDatabase();
        return jsonResponse(200, {'status': 'ready'});
      } catch (_) {
        return jsonResponse(503, {'status': 'unavailable'});
      }
    })
    ..get('/v1/me', (Request request) async {
      final user = await actor(request);
      return jsonResponse(200, {
        'id': user.id,
        'role': user.role.name,
        'sellerApproved': user.sellerApproved,
        'adminEligible': admin != null && user.adminEligible,
      });
    })
    ..get('/v1/quote-requests', (Request request) async {
      final items = await quotes.list(
        await actor(request),
        filters: request.url.queryParameters,
      );
      return jsonResponse(200, {
        'items': items.map((q) => q.toJson()).toList(),
      });
    })
    ..post(
      '/v1/quote-requests/<id>/status',
      (Request request, String id) async => jsonResponse(
        200,
        (await quotes.changeStatus(
          await actor(request),
          id,
          await readJson(request),
        )).toJson(),
      ),
    )
    ..post('/v1/pricing/calculate', (Request request) async {
      final user = await actor(request);
      if (user.role != UserRole.seller || !user.sellerApproved) {
        throw const ApiError(
          403,
          'seller_required',
          'Somente vendedores aprovados podem calcular preços.',
        );
      }
      return jsonResponse(200, calculatePricing(await readJson(request)));
    })
    ..post('/v1/quote-requests', (Request request) async {
      final user = await actor(request);
      final data = await readJson(request);
      return jsonResponse(201, (await quotes.create(user, data)).toJson());
    });

  if (pricings != null) {
    router.post('/v1/quotes', (Request request) async {
      final user = await actor(request);
      return jsonResponse(
        201,
        await pricings.createQuote(user, await readJson(request), quotes),
      );
    });
    router.get(
      '/v1/materials',
      (Request request) async => jsonResponse(200, {
        'items': await pricings.materials(await actor(request)),
      }),
    );
    router.get(
      '/v1/quote-requests/<id>/pricing',
      (Request request, String id) async =>
          jsonResponse(200, await pricings.latest(await actor(request), id)),
    );
    router.post('/v1/quote-requests/<id>/pricing', (
      Request request,
      String id,
    ) async {
      final user = await actor(request);
      pricings.authorize(user);
      return jsonResponse(
        201,
        await pricings.save(user, id, await readJson(request)),
      );
    });
  }

  if (pdfs != null) {
    router.get('/v1/quote-requests/<id>/pdf', (
      Request request,
      String id,
    ) async {
      final user = await actor(request);
      pdfs.authorize(user);
      final download = request.url.queryParameters['download'];
      if (download != null && download != '0' && download != '1') {
        throw const ApiError(
          422,
          'invalid_download',
          'Use download=1 para baixar o arquivo.',
        );
      }
      final file = await pdfs.generate(
        user,
        id,
        pricingId: request.url.queryParameters['pricingId'],
      );
      return Response.ok(
        file.bytes,
        headers: {
          'content-type': 'application/pdf',
          'content-disposition':
              '${download == '1' ? 'attachment' : 'inline'}; filename="${file.filename}"',
          'content-length': file.bytes.length.toString(),
          'cache-control': 'private, no-store',
          'pragma': 'no-cache',
          'x-content-type-options': 'nosniff',
        },
      );
    });
  }

  if (sessions != null) {
    router.post('/v1/session', (Request request) async {
      final raw = accessToken(request);
      // A short app session cannot renew itself or stretch the deadline.
      if (raw == null || raw.startsWith('orcex.')) {
        throw const ApiError(
          401,
          'unauthorized',
          'Entre novamente com Google.',
        );
      }
      final user = await actor(request);
      if (!user.googleVerified) {
        throw const ApiError(401, 'unauthorized', 'Entre com Google.');
      }
      final issued = sessions.issue(raw);
      final response = jsonResponse(201, {
        ...issued,
        if (browser(request)) 'token': 'cookie-session',
        'userId': user.id,
        'seller': user.role == UserRole.seller && user.sellerApproved,
      });
      return browser(request)
          ? response.change(
              headers: {
                'set-cookie': sessionCookie(
                  '__Host-orcex-login',
                  issued['token'] as String,
                  DateTime.parse(
                    issued['expiresAt'] as String,
                  ).difference(DateTime.now()).inSeconds,
                ),
              },
            )
          : response;
    });
    router.get('/v1/session', (Request request) async {
      final saved = sessions.read(accessToken(request));
      if (saved == null) {
        throw const ApiError(401, 'unauthorized', 'Sessão expirada.');
      }
      final user = await actor(request);
      final claims =
          jsonDecode(
                utf8.decode(
                  base64Url.decode(
                    base64Url.normalize(
                      (saved['google'] as String).split('.')[1],
                    ),
                  ),
                ),
              )
              as Map;
      return jsonResponse(200, {
        'token': browser(request) ? 'cookie-session' : accessToken(request),
        'expiresAt': saved['expiresAt'],
        'userId': user.id,
        'name': claims['name'] ?? '',
        'email': claims['email'] ?? '',
        'photoUrl': claims['picture'],
        'seller': user.role == UserRole.seller && user.sellerApproved,
      });
    });
    router.post('/v1/session/logout', (Request request) async {
      final user = await actor(request);
      final grant = adminToken(request);
      if (admin != null && grant != null) {
        try {
          await admin.lock(user, grant);
        } on ApiError catch (_) {
          /* Already expired or revoked. */
        }
      }
      return jsonResponse(200, {'loggedOut': true}).change(
        headers: {
          'set-cookie': [
            sessionCookie('__Host-orcex-login', '', 0),
            sessionCookie('__Host-orcex-admin', '', 0),
          ],
        },
      );
    });
  }

  if (admin != null) {
    router.post(
      '/v1/admin/enrollment',
      (Request request) async =>
          jsonResponse(201, await admin.enroll(await adminActor(request))),
    );
    router.post('/v1/admin/session', (Request request) async {
      final user = await adminActor(request);
      admin.eligible(user);
      final data = await readJson(request);
      if (data.length != 1 ||
          data['code'] is! String ||
          !RegExp(r'^\d{6}$').hasMatch(data['code'] as String)) {
        throw const ApiError(
          422,
          'invalid_code',
          'Informe os seis dígitos do autenticador.',
        );
      }
      final unlocked = await admin.unlock(user, data['code'] as String);
      final response = jsonResponse(201, {
        ...unlocked,
        if (browser(request)) 'session': 'cookie-session',
      });
      return browser(request)
          ? response.change(
              headers: {
                'set-cookie': sessionCookie(
                  '__Host-orcex-admin',
                  unlocked['session'] as String,
                  unlocked['expiresIn'] as int,
                ),
              },
            )
          : response;
    });
    router.get(
      '/v1/admin/overview',
      (Request request) async => jsonResponse(
        200,
        await admin.overview(await adminActor(request), adminToken(request)),
      ),
    );
    router.post('/v1/admin/invitations', (Request request) async {
      final user = await adminActor(request);
      admin.eligible(user);
      return jsonResponse(
        201,
        await admin.invite(user, adminToken(request), await readJson(request)),
      );
    });
    router.post(
      '/v1/admin/users/<id>/access',
      (Request request, String id) async => jsonResponse(
        200,
        await admin.manageUser(
          await adminActor(request),
          adminToken(request),
          id,
          await readJson(request),
        ),
      ),
    );
    router.post(
      '/v1/admin/users/<id>/reset-mfa',
      (Request request, String id) async => jsonResponse(
        200,
        await admin.manageUser(
          await adminActor(request),
          adminToken(request),
          id,
          await readJson(request),
          resetMfa: true,
        ),
      ),
    );
    router.post('/v1/admin/lock', (Request request) async {
      await admin.lock(await adminActor(request), adminToken(request));
      return jsonResponse(200, {'locked': true}).change(
        headers: {'set-cookie': sessionCookie('__Host-orcex-admin', '', 0)},
      );
    });
  }

  final allowedOrigins = allowedOrigin
      .split(',')
      .map((value) => value.trim())
      .where((value) => value.isNotEmpty)
      .toSet();
  return (request) async {
    final origin = request.headers['origin'];
    if (origin != null && !allowedOrigins.contains(origin)) {
      return jsonResponse(403, {
        'error': {'code': 'origin_denied', 'message': 'Origem não permitida.'},
      });
    }
    final cors = <String, String>{
      'access-control-allow-origin': ?origin,
      'vary': 'Origin',
      'access-control-allow-methods': 'GET, POST, OPTIONS',
      'access-control-allow-headers':
          'Authorization, Content-Type, X-Admin-Session, X-Orcex-Browser',
      'access-control-expose-headers': 'Content-Disposition',
    };
    Response response;
    try {
      response = request.method == 'OPTIONS'
          ? Response(204)
          : await router.call(request);
    } on ApiError catch (e) {
      response = jsonResponse(e.status, {
        'error': {'code': e.code, 'message': e.message},
      });
    } catch (_) {
      // Avoid exposing SQL details, connection strings or tokens in responses.
      response = jsonResponse(500, {
        'error': {
          'code': 'internal_error',
          'message': 'Não foi possível concluir a operação.',
        },
      });
    }
    return response.change(
      headers: {
        ...cors,
        'cache-control': 'private, no-store',
        'x-content-type-options': 'nosniff',
        'referrer-policy': 'no-referrer',
      },
    );
  };
}
