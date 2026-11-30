import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_sign_in/google_sign_in.dart';
import '../../core/api_client.dart';
import '../../core/api_endpoint.dart';
import '../../core/user_profile.dart';
import '../../core/session_store.dart';
import 'login_presentation.dart';
import 'google_button_stub.dart'
    if (dart.library.js_interop) 'google_button_web.dart';

class GoogleLoginScreen extends StatefulWidget {
  const GoogleLoginScreen({super.key, required this.onAuthenticated});
  final Future<void> Function(String token, bool seller, UserProfile profile)
  onAuthenticated;
  @override
  State<GoogleLoginScreen> createState() => _GoogleLoginScreenState();
}

class _GoogleLoginScreenState extends State<GoogleLoginScreen>
    with WidgetsBindingObserver {
  Timer? sessionExpiry;
  DateTime? sessionExpiresAt;
  static Future<void>? initialization;
  StreamSubscription<GoogleSignInAuthenticationEvent>? subscription;
  bool ready = false;
  bool busy = false;
  String? error;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(initialize());
  }

  Future<void> initialize() async {
    try {
      const webClientId = String.fromEnvironment(
        'GOOGLE_WEB_CLIENT_ID',
        defaultValue:
            '965632441479-ivdt904eif0bh4202ntiua0vn1blj8av.apps.googleusercontent.com',
      );
      await (initialization ??= GoogleSignIn.instance.initialize(
        clientId: kIsWeb ? webClientId : null,
        serverClientId: kIsWeb ? null : webClientId,
      ));
      if (!mounted) return;
      if (kIsWeb) {
        subscription = GoogleSignIn.instance.authenticationEvents.listen((
          event,
        ) {
          if (!busy && event is GoogleSignInAuthenticationEventSignIn) {
            unawaited(enter(event.user));
          }
        }, onError: (Object _) => showSignInError());
      }
      setState(() => ready = true);
      await restore();
    } catch (_) {
      if (mounted) {
        setState(
          () => error =
              'Não foi possível carregar o login. Reabra o ORCEX e tente novamente.',
        );
      }
    }
  }

  void showSignInError() {
    if (!mounted) return;
    setState(() {
      error = 'Não foi possível entrar com Google. Tente novamente.';
      busy = false;
    });
  }

  Future<void> authenticate() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final account = await GoogleSignIn.instance.authenticate();
      if (mounted) await enter(account);
    } on GoogleSignInException catch (exception) {
      if (!mounted) return;
      if (exception.code == GoogleSignInExceptionCode.canceled) {
        setState(() => busy = false);
      } else {
        showSignInError();
      }
    } catch (_) {
      showSignInError();
    }
  }

  Future<void> enter(GoogleSignInAccount user) async {
    setState(() {
      busy = true;
      error = null;
    });
    ApiClient? api;
    try {
      final token = user.authentication.idToken;
      if (token == null) {
        throw const ApiException(
          'O Google não devolveu uma identificação válida.',
        );
      }
      api = ApiClient(baseUrl: apiBaseUrl(authenticated: true), token: token);
      final me = await api.get('/v1/me');
      if (!mounted) return;
      final issued = await api.post('/v1/session', {});
      final expiresAt = DateTime.parse(issued['expiresAt'] as String);
      await SessionStore.write('orcex.login', issued);
      armExpiry(expiresAt);
      await widget.onAuthenticated(
        issued['token'] as String,
        me['role'] == 'seller' && me['sellerApproved'] == true,
        UserProfile(
          name: user.displayName ?? '',
          email: user.email,
          photoUrl: user.photoUrl,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(
          () => error = e is ApiException
              ? e.message
              : 'Não foi possível concluir o acesso. Tente novamente.',
        );
      }
    } finally {
      sessionExpiry?.cancel();
      sessionExpiresAt = null;
      await SessionStore.delete('orcex.login');
      api?.close();
      try {
        await GoogleSignIn.instance.signOut();
      } catch (_) {
        /* Local session has already been cleared. */
      }
      if (mounted) setState(() => busy = false);
    }
  }

  void armExpiry(DateTime expiresAt) {
    if (!DateTime.now().isBefore(expiresAt)) {
      throw const ApiException('Sessão expirada. Entre novamente.');
    }
    sessionExpiresAt = expiresAt;
    sessionExpiry?.cancel();
    sessionExpiry = Timer(expiresAt.difference(DateTime.now()), expire);
  }

  void expire() {
    unawaited(SessionStore.delete('orcex.login'));
    if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        sessionExpiresAt != null &&
        !DateTime.now().isBefore(sessionExpiresAt!)) {
      expire();
    }
  }

  Future<void> restore() async {
    ApiClient? api;
    setState(() => busy = true);
    try {
      final local = kIsWeb ? null : await SessionStore.read('orcex.login');
      if (!kIsWeb && local == null) return;
      api = ApiClient(
        baseUrl: apiBaseUrl(authenticated: true),
        token: kIsWeb ? 'cookie-session' : local!['token'] as String,
      );
      final saved = await api.get('/v1/session');
      final token = saved['token'] as String;
      if (!mounted) return;
      armExpiry(DateTime.parse(saved['expiresAt'] as String));
      await widget.onAuthenticated(
        token,
        saved['seller'] == true,
        UserProfile(
          name: saved['name'] as String,
          email: saved['email'] as String,
          photoUrl: saved['photoUrl'] as String?,
        ),
      );
      await SessionStore.delete('orcex.login');
    } on ApiException catch (e) {
      if (e.status == 401 || e.status == 403) {
        await SessionStore.delete('orcex.login');
      }
      if (mounted && e.status != 401) {
        setState(
          () =>
              error = 'Não foi possível restaurar sua sessão. Entre novamente.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              error = 'Não foi possível restaurar sua sessão. Entre novamente.',
        );
      }
    } finally {
      sessionExpiry?.cancel();
      sessionExpiresAt = null;
      api?.close();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    sessionExpiry?.cancel();
    unawaited(subscription?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LoginPresentation(
    ready: ready,
    busy: busy,
    error: error,
    signInButton: ready && !busy ? googleButton(onPressed: authenticate) : null,
  );
}
