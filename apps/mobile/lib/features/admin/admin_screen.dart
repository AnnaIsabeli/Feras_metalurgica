import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:uuid/uuid.dart';
import '../../core/api_client.dart';
import '../../core/session_store.dart';

class AdminScreen extends StatefulWidget {
  const AdminScreen({super.key, required this.api});
  final ApiClient api;
  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> with WidgetsBindingObserver {
  final _code = TextEditingController();
  final _email = TextEditingController();
  final _reason = TextEditingController();
  final _form = GlobalKey<FormState>();
  String _role = 'seller';
  String _userSearch = '';
  String? _userId;
  String? _session, _error, _notice, _setupUri, _manualKey;
  String? _pendingCommand;
  String? _pendingUserCommand, _pendingUserPayload;
  String? _commandPayload;
  DateTime? _expiresAt;
  Map<String, dynamic>? _data;
  bool _busy = false;
  Timer? _expiry;
  Map<String, String> get _headers =>
      kIsWeb ? {} : {'x-admin-session': _session!};
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_restore());
  }

  void _clear({String? message}) {
    _expiry?.cancel();
    if (_userId != null) {
      unawaited(SessionStore.delete(SessionStore.adminKey(_userId!)));
    }
    _session = null;
    _data = null;
    _expiresAt = null;
    _setupUri = null;
    _manualKey = null;
    _code.clear();
    _notice = message;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _expiresAt != null &&
        !DateTime.now().isBefore(_expiresAt!)) {
      setState(
        () => _clear(
          message: 'Sessão administrativa encerrada. Confirme um novo código.',
        ),
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _expiry?.cancel();
    _code.dispose();
    _email.dispose();
    _reason.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      await task();
    } catch (e) {
      if (mounted) {
        setState(() {
          if (e is ApiException &&
              {
                'admin_session_required',
                'admin_required',
                'unauthorized',
              }.contains(e.code)) {
            _clear();
          }
          _error = e.toString();
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _enroll() => _run(() async {
    final result = await widget.api.post('/v1/admin/enrollment', {});
    if (mounted) {
      setState(() {
        _setupUri = result['otpauthUri'] as String;
        _manualKey = result['manualKey'] as String;
      });
    }
  });
  Future<void> _unlock() => _run(() async {
    await _establishSession(_code.text.trim());
    await _load();
  });
  void _armExpiry(Duration duration) {
    _expiry?.cancel();
    _expiry = Timer(duration, () {
      if (mounted) {
        setState(
          () => _clear(
            message:
                'Sessão administrativa encerrada. Confirme um novo código.',
          ),
        );
      }
    });
  }

  Future<void> _restore() => _run(() async {
    final me = await widget.api.get('/v1/me');
    if (!mounted) return;
    _userId = me['id'] as String;
    if (kIsWeb) {
      _session = 'cookie-session';
      try {
        await _load();
      } on ApiException catch (e) {
        if (e.code != 'admin_session_required') rethrow;
        _clear();
      }
      return;
    }
    final saved = await SessionStore.read(SessionStore.adminKey(_userId!));
    if (saved == null || !mounted) return;
    _session = saved['session'] as String;
    _expiresAt = DateTime.parse(saved['expiresAt'] as String);
    _armExpiry(_expiresAt!.difference(DateTime.now()));
    await _load(); // Server rejects revoked, expired or other-user grants.
  });

  Future<void> _load() async {
    final result = await widget.api.get(
      '/v1/admin/overview',
      headers: _headers,
    );
    if (mounted) {
      if (result['expiresAt'] is String) {
        _expiresAt = DateTime.parse(result['expiresAt'] as String);
        _armExpiry(_expiresAt!.difference(DateTime.now()));
      }
      setState(() => _data = result);
    }
  }

  Future<void> _lock() => _run(() async {
    try {
      await widget.api.post('/v1/admin/lock', {}, headers: _headers);
    } finally {
      if (mounted) setState(() => _clear(message: 'Administração bloqueada.'));
    }
  });
  Future<void> _invite() async {
    if (_busy || !_form.currentState!.validate()) return;
    final email = _email.text.trim().toLowerCase();
    final role = _role;
    final reason = _reason.text.trim();
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          role == 'admin' ? 'Convidar administrador?' : 'Autorizar vendedor?',
        ),
        content: Text(
          '$email\n\n${role == 'admin' ? 'Essa pessoa poderá autorizar vendedores e outros administradores após configurar seu autenticador.' : 'Essa pessoa poderá criar e precificar orçamentos após entrar com o Google.'}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Voltar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Confirmar autorização'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    final freshCode = role == 'admin' ? await _confirmMfa() : null;
    if (!mounted || (role == 'admin' && freshCode == null)) return;
    final payload = '$email\n$role\n$reason';
    if (_commandPayload != payload) {
      _pendingCommand = const Uuid().v4();
      _commandPayload = payload;
    }
    await _run(() async {
      if (freshCode != null) await _establishSession(freshCode);
      final result = await widget.api.post('/v1/admin/invitations', {
        'email': email,
        'role': role,
        'reason': reason,
        'commandId': _pendingCommand,
      }, headers: _headers);
      if (!mounted) return;
      _pendingCommand = null;
      _commandPayload = null;
      _email.clear();
      _reason.clear();
      _notice = result['status'] == 'approved'
          ? 'Vendedor autorizado. A pessoa deve sair e entrar novamente.'
          : 'Autorização registrada por 7 dias. A pessoa deve entrar com o Google usando esse e-mail${role == 'admin' ? ' e configurar o próprio autenticador' : ''}. Nenhum e-mail foi enviado automaticamente.';
      await _load();
    });
  }

  Future<void> _establishSession(String code) async {
    final result = await widget.api.post('/v1/admin/session', {'code': code});
    if (!mounted) return;
    _session = result['session'] as String;
    _code.clear();
    _setupUri = null;
    _manualKey = null;
    final duration = Duration(seconds: result['expiresIn'] as int);
    _expiresAt = DateTime.now().add(duration);
    _armExpiry(duration);
    _userId ??= (await widget.api.get('/v1/me'))['id'] as String;
    await SessionStore.write(SessionStore.adminKey(_userId!), {
      'session': _session,
      'expiresAt': _expiresAt!.toUtc().toIso8601String(),
    });
  }

  Future<String?> _confirmMfa() async {
    final controller = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Confirme com seu autenticador'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Esta alteração exige um novo código do seu autenticador. Se acabou de usar um código, aguarde o próximo.',
            ),
            const SizedBox(height: 16),
            TextField(
              controller: controller,
              obscureText: true,
              autofocus: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: const InputDecoration(
                labelText: 'Seu código do autenticador',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('Confirmar'),
          ),
        ],
      ),
    );
    // Let the dialog finish its closing animation before disposing its field.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    controller.dispose();
    return code;
  }

  Future<void> _manageUser(Map user, {bool resetMfa = false}) async {
    var seller = user['role'] == 'seller' && user['seller_approved'] == true;
    var admin = user['admin_eligible'] == true;
    final oldAdmin = admin;
    final reason = TextEditingController();
    final form = GlobalKey<FormState>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: Text(
            resetMfa ? 'Redefinir autenticador?' : 'Editar perfis de acesso',
          ),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Form(
                key: form,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('${user['display_name']}\n${user['email']}'),
                    const SizedBox(height: 16),
                    if (resetMfa)
                      const Text(
                        'O autenticador antigo deixará de funcionar e todas as liberações administrativas dessa pessoa serão encerradas. Ela precisará configurar um novo autenticador pelo próprio acesso Google.',
                      )
                    else ...[
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Vendedor'),
                        value: seller,
                        onChanged: (v) => update(() => seller = v!),
                      ),
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Administrador'),
                        subtitle: const Text(
                          'Exige autenticador próprio. Não concede acesso de vendedor automaticamente.',
                        ),
                        value: admin,
                        onChanged: (v) => update(() => admin = v!),
                      ),
                      const Text(
                        'Sem esses perfis, a conta continua como cliente.',
                      ),
                    ],
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: reason,
                      maxLength: 240,
                      decoration: const InputDecoration(
                        labelText: 'Motivo da alteração',
                      ),
                      validator: (v) => v == null || v.trim().length < 8
                          ? 'Descreva o motivo com ao menos 8 caracteres.'
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) Navigator.pop(context, true);
              },
              child: Text(resetMfa ? 'Continuar redefinição' : 'Salvar perfis'),
            ),
          ],
        ),
      ),
    );
    final justification = reason.text.trim();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    reason.dispose();
    if (confirmed != true || !mounted) return;
    final code = resetMfa || admin != oldAdmin ? await _confirmMfa() : null;
    if (!mounted || ((resetMfa || admin != oldAdmin) && code == null)) return;
    await _run(() async {
      if (code != null) await _establishSession(code);
      final payload = '${user['id']}:$resetMfa:$seller:$admin:$justification';
      if (_pendingUserPayload != payload) {
        _pendingUserPayload = payload;
        _pendingUserCommand = const Uuid().v4();
      }
      final result = await widget.api.post(
        '/v1/admin/users/${user['id']}/${resetMfa ? 'reset-mfa' : 'access'}',
        {
          'reason': justification,
          'commandId': _pendingUserCommand,
          if (!resetMfa) 'seller': seller,
          if (!resetMfa) 'admin': admin,
        },
        headers: _headers,
      );
      if (!mounted) return;
      _pendingUserPayload = null;
      _pendingUserCommand = null;
      if (resetMfa && result['id'] == _userId) {
        setState(
          () => _clear(
            message:
                'Seu autenticador foi redefinido. Use Primeiro acesso para configurar o novo.',
          ),
        );
        return;
      }
      _notice = resetMfa
          ? 'Autenticador redefinido. A pessoa deve configurar um novo no próprio acesso Google.'
          : 'Perfis atualizados. As permissões são verificadas pelo servidor a cada acesso.';
      await _load();
    });
  }

  Widget _userCard(Map user) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            user['display_name'] as String,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 4),
          Text(user['email'] as String),
          const SizedBox(height: 8),
          Text(
            '${user['admin_eligible'] == true ? 'Administrador autorizado • ' : ''}${user['role'] == 'seller' && user['seller_approved'] == true ? 'Vendedor aprovado' : 'Cliente'}',
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _busy || user['id'] == _userId
                    ? null
                    : () => _manageUser(user),
                icon: const Icon(Icons.manage_accounts_outlined),
                label: const Text('Editar perfis'),
              ),
              if (user['mfa_active'] == true)
                TextButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _manageUser(user, resetMfa: true),
                  icon: const Icon(Icons.lock_reset),
                  label: const Text('Redefinir MFA'),
                ),
            ],
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Administração'),
      actions: [
        if (_session != null)
          IconButton(
            onPressed: _busy ? null : _lock,
            tooltip: 'Bloquear administração',
            icon: const Icon(Icons.lock_outline),
          ),
      ],
    ),
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Semantics(liveRegion: true, child: Text(_notice!)),
                ),
              if (_session == null) ...[
                const Icon(Icons.admin_panel_settings_outlined, size: 48),
                const SizedBox(height: 16),
                Text(
                  'Confirme seu acesso',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 12),
                const Text(
                  'Sua conta Google precisa estar autorizada. Use o código do seu autenticador para liberar a administração por 7 dias neste aparelho.',
                ),
                const SizedBox(height: 20),
                if (_setupUri != null) ...[
                  const Text(
                    'Adicione esta conta ao seu aplicativo autenticador. Não compartilhe a chave ou o QR code.',
                  ),
                  const SizedBox(height: 16),
                  Center(
                    child: QrImageView(
                      data: _setupUri!,
                      size: 220,
                      backgroundColor: Colors.white,
                      semanticsLabel:
                          'QR code para configurar seu autenticador pessoal',
                    ),
                  ),
                  ExpansionTile(
                    title: const Text('Digitar chave manualmente'),
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: SelectableText(
                          _manualKey!,
                          style: const TextStyle(letterSpacing: 2),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                ],
                TextField(
                  controller: _code,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  inputFormatters: [
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(6),
                  ],
                  decoration: const InputDecoration(
                    labelText: 'Código do autenticador',
                  ),
                  onSubmitted: (_) => _busy ? null : _unlock(),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: _busy ? null : _unlock,
                  icon: const Icon(Icons.lock_open_outlined),
                  label: const Text('Desbloquear administração'),
                ),
                const SizedBox(height: 16),
                if (_setupUri == null)
                  OutlinedButton(
                    onPressed: _busy ? null : _enroll,
                    child: const Text(
                      'Primeiro acesso: configurar autenticador',
                    ),
                  ),
              ] else ...[
                Text(
                  'Gerenciar acessos',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 8),
                const Text(
                  'Vendedor e administrador são permissões distintas. Autorize apenas os acessos necessários.',
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Contas cadastradas',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      onPressed: _busy ? null : () => _run(_load),
                      icon: const Icon(Icons.refresh),
                      tooltip: 'Atualizar acessos',
                    ),
                  ],
                ),
                TextField(
                  decoration: const InputDecoration(
                    labelText: 'Buscar usuário por nome ou e-mail',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (value) =>
                      setState(() => _userSearch = value.trim().toLowerCase()),
                ),
                const SizedBox(height: 12),
                for (final raw in (_data?['users'] as List? ?? []))
                  if ('${(raw as Map)['display_name']} ${raw['email']}'
                      .toLowerCase()
                      .contains(_userSearch))
                    _userCard(raw),
                const SizedBox(height: 24),
                ExpansionTile(
                  title: const Text('Convidar pessoa por e-mail'),
                  subtitle: const Text(
                    'Para quem ainda não está na lista de usuários',
                  ),
                  children: [
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Form(
                          key: _form,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                'Convidar quem ainda não está na lista',
                                style: Theme.of(context).textTheme.titleLarge,
                              ),
                              const SizedBox(height: 16),
                              TextFormField(
                                controller: _email,
                                keyboardType: TextInputType.emailAddress,
                                autocorrect: false,
                                maxLength: 254,
                                decoration: const InputDecoration(
                                  labelText: 'E-mail da conta Google',
                                ),
                                validator: (value) =>
                                    value == null ||
                                        !RegExp(
                                          r'^[^\s@]+@[^\s@]+\.[^\s@]+$',
                                        ).hasMatch(value.trim())
                                    ? 'Informe um e-mail válido.'
                                    : null,
                              ),
                              const SizedBox(height: 12),
                              DropdownButtonFormField<String>(
                                initialValue: _role,
                                decoration: const InputDecoration(
                                  labelText: 'Acesso',
                                ),
                                items: const [
                                  DropdownMenuItem(
                                    value: 'seller',
                                    child: Text('Vendedor'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'admin',
                                    child: Text('Administrador'),
                                  ),
                                ],
                                onChanged: _busy
                                    ? null
                                    : (value) => setState(() => _role = value!),
                              ),
                              const SizedBox(height: 16),
                              TextFormField(
                                controller: _reason,
                                maxLength: 240,
                                decoration: const InputDecoration(
                                  labelText: 'Motivo da autorização',
                                ),
                                validator: (value) =>
                                    value == null || value.trim().length < 8
                                    ? 'Descreva o motivo com ao menos 8 caracteres.'
                                    : null,
                              ),
                              const SizedBox(height: 12),
                              FilledButton(
                                onPressed: _busy ? null : _invite,
                                child: const Text('Revisar autorização'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 24),
                  ],
                ),
                const SizedBox(height: 24),
                Text(
                  'Autorizações recentes',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                for (final raw in (_data?['invitations'] as List? ?? []))
                  Card(
                    child: ListTile(
                      title: Text((raw as Map)['email'] as String),
                      subtitle: Text(
                        '${raw['role'] == 'admin' ? 'Administrador' : 'Vendedor'} • ${raw['accepted_by'] == null ? 'Aguardando primeiro acesso' : 'Vinculada à conta'}',
                      ),
                    ),
                  ),
                const SizedBox(height: 24),
                Text(
                  'Histórico de segurança',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                for (final raw in (_data?['audit'] as List? ?? []))
                  ListTile(
                    title: Text(_actionLabel((raw as Map)['action'] as String)),
                    subtitle: Text(
                      '${raw['actor_email'] ?? 'Provisionamento inicial'}${raw['target_email'] == null ? '' : ' → ${raw['target_email']}'}\n${raw['reason'] ?? ''}\n${_date(raw['created_at'] as String)}',
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
  String _date(String text) {
    final d = DateTime.parse(text).toLocal();
    return '${d.day}/${d.month}/${d.year} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  String _actionLabel(String action) => switch (action) {
    'mfa_reset' => 'Autenticador redefinido',
    'access_changed' => 'Perfis de acesso alterados',
    'mfa_activated' => 'Autenticador confirmado',
    'session_opened' => 'Administração desbloqueada',
    'mfa_rejected' => 'Tentativa de autenticação recusada',
    'seller_approved' => 'Vendedor autorizado',
    'seller_invited' => 'Vendedor convidado',
    'admin_invited' => 'Administrador convidado',
    'seller_revoked' => 'Acesso de vendedor revogado',
    'invitation_cancelled' => 'Convite cancelado',
    _ => 'Alteração administrativa',
  };
}
