import 'package:flutter_localizations/flutter_localizations.dart';
import 'core/theme/orcex_theme.dart';
import 'features/home_screen.dart';
import 'features/auth/google_login_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'core/api_client.dart';
import 'core/api_endpoint.dart';
import 'core/user_profile.dart';
import 'core/session_store.dart';
import 'features/pricing/pricing_screen.dart';
import 'features/account_screen.dart';
import 'features/quotes/quote_repository.dart';
import 'features/quotes/quote_screen.dart';
import 'features/quotes/quote_view_model.dart';

class FeraApp extends StatelessWidget {
  const FeraApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Fera Metalúrgica',
    debugShowCheckedModeBanner: false,
    theme: orcexDarkTheme(),
    locale: const Locale('pt', 'BR'),
    supportedLocales: const [Locale('pt', 'BR')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    home: const AccessScreen(),
  );
}

class AccessScreen extends StatelessWidget {
  const AccessScreen({super.key});
  static const _demo = bool.fromEnvironment('ENABLE_DEMO', defaultValue: false);
  @override
  Widget build(BuildContext context) => !_demo
      ? GoogleLoginScreen(
          onAuthenticated: (token, seller, profile) async {
            await Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) =>
                    AppShell(seller: seller, token: token, profile: profile),
              ),
            );
          },
        )
      : Scaffold(
          appBar: AppBar(title: const Text('Fera Metalúrgica')),
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      'Bem-vindo ao ORCEX',
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      _demo
                          ? 'Demonstração local • acesso Google ainda não integrado.'
                          : 'O acesso com Google será disponibilizado na próxima etapa.',
                    ),
                    if (_demo) ...[
                      const SizedBox(height: 24),
                      FilledButton(
                        onPressed: () => _open(context, false),
                        child: const Text('Demonstração: comprador'),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: () => _open(context, true),
                        child: const Text('Demonstração: vendedor'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
  void _open(BuildContext context, bool seller) => Navigator.push(
    context,
    MaterialPageRoute<void>(builder: (_) => AppShell(seller: seller)),
  );
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.seller, this.token, this.profile});
  final String? token;
  final UserProfile? profile;
  final bool seller;
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  late final ApiClient api;
  late final QuoteViewModel quotes;
  int index = 0;
  @override
  void initState() {
    super.initState();
    api = ApiClient(
      baseUrl: apiBaseUrl(authenticated: widget.token != null),
      token: widget.token ?? (widget.seller ? 'demo-seller' : 'demo-buyer'),
    );
    quotes = QuoteViewModel(ApiQuoteRepository(api));
    quotes.load();
  }

  @override
  void dispose() {
    quotes.dispose();
    api.close();
    super.dispose();
  }

  void select(int value) {
    setState(() => index = value);
    if (value == 1) quotes.load();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: kIsWeb || widget.token == null,
    onPopInvokedWithResult: (didPop, result) {
      if (!didPop && !kIsWeb) SystemNavigator.pop();
    },
    child: Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        title: const Text('ORCEX'),
        actions: [
          IconButton(
            onPressed: () => select(2),
            tooltip: 'Minha conta',
            icon: ProfileAvatar(profile: widget.profile, size: 32),
          ),
          IconButton(
            onPressed: () async {
              final leave = await showDialog<bool>(
                context: context,
                builder: (context) => AlertDialog(
                  title: const Text('Sair da conta?'),
                  content: const Text(
                    'Você precisará entrar com Google novamente.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Continuar aqui'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: const Text('Sair'),
                    ),
                  ],
                ),
              );
              if (leave == true && context.mounted) {
                final saved = await SessionStore.read('orcex.login');
                await SessionStore.delete('orcex.login');
                String? grant;
                try {
                  final id =
                      saved?['userId'] ?? (await api.get('/v1/me'))['id'];
                  final key = SessionStore.adminKey(id as String);
                  grant = (await SessionStore.read(key))?['session'] as String?;
                  await SessionStore.delete(key);
                } catch (_) {
                  /* No stored grant for this account. */
                }
                await SessionStore.clearDevice();
                try {
                  await api.post(
                    '/v1/session/logout',
                    {},
                    headers: {'x-admin-session': ?grant},
                  );
                } catch (_) {
                  /* Local credentials have already been removed. */
                }
                if (!context.mounted) return;
                Navigator.pop(context);
              }
            },
            tooltip: widget.token == null ? 'Sair da demonstração' : 'Sair',
            icon: const Icon(Icons.logout),
          ),
        ],
      ),
      body: switch (index) {
        0 => Theme(
          data: orcexTheme(),
          child: HomeScreen(
            model: quotes,
            seller: widget.seller,
            profile: widget.profile,
            onList: () => select(1),
            onCreate: () => Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => widget.seller
                    ? PricingScreen(api: api, onSaved: quotes.load)
                    : NewQuoteScreen(model: quotes),
              ),
            ),
          ),
        ),
        1 => QuoteScreen(model: quotes, seller: widget.seller, api: api),
        _ => Theme(
          data: orcexDarkTheme(),
          child: AccountScreen(
            api: api,
            demonstration: widget.token == null,
            profile: widget.profile,
          ),
        ),
      },
      bottomNavigationBar: NavigationBar(
        selectedIndex: index,
        onDestinationSelected: select,
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.home_outlined),
            label: 'Início',
          ),
          const NavigationDestination(
            icon: Icon(Icons.request_quote_outlined),
            label: 'Orçamentos',
          ),
          const NavigationDestination(
            icon: Icon(Icons.account_circle_outlined),
            label: 'Conta',
          ),
        ],
      ),
    ),
  );
}
