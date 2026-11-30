import 'dart:convert';
import 'package:postgres/postgres.dart';
import 'package:uuid/uuid.dart';
import '../auth/principal.dart';
import '../core/api_error.dart';
import 'admin_crypto.dart';

class AdminService {
  AdminService(this.pool, this.crypto, {DateTime Function()? now})
    : now = now ?? DateTime.now;
  final Pool pool;
  final AdminCrypto crypto;
  final DateTime Function() now;
  static const _uuid = Uuid();
  void eligible(Principal actor) {
    if (!actor.googleVerified || !actor.adminEligible) {
      throw const ApiError(
        403,
        'admin_required',
        'Acesso administrativo não autorizado.',
      );
    }
  }

  Future<void> _audit(
    Session tx,
    String actor,
    String action, {
    String? target,
    String? reason,
    Map<String, dynamic>? before,
    Map<String, dynamic>? after,
    String? command,
    String? hash,
  }) async {
    await tx.execute(
      Sql.named(
        '''INSERT INTO admin_audit_events(id,actor_id,target_id,action,reason,before_state,after_state,command_id,command_hash)
      VALUES(@id,@actor,@target,@action,@reason,@before::jsonb,@after::jsonb,@command,@hash)''',
      ),
      parameters: {
        'id': _uuid.v4(),
        'actor': actor,
        'target': target,
        'action': action,
        'reason': reason,
        'before': before == null ? null : jsonEncode(before),
        'after': after == null ? null : jsonEncode(after),
        'command': command,
        'hash': hash,
      },
    );
  }

  Future<Map<String, dynamic>> enroll(Principal actor) async {
    eligible(actor);
    return pool.runTx((tx) async {
      final user = (await tx.execute(
        Sql.named(
          'SELECT email FROM users WHERE id=@id AND google_subject IS NOT NULL FOR UPDATE',
        ),
        parameters: {'id': actor.id},
      ));
      if (user.isEmpty) {
        throw const ApiError(
          403,
          'admin_required',
          'Acesso administrativo não autorizado.',
        );
      }
      final email = user.single.first as String;
      final invitation = await tx.execute(
        Sql.named(
          '''SELECT 1 FROM access_invitations i WHERE i.email=lower(@email) AND i.role='admin' AND i.expires_at>now()
        AND (i.accepted_by IS NULL OR i.accepted_by=@id) AND (i.invited_by IS NULL OR EXISTS(SELECT 1 FROM admin_accounts a WHERE a.user_id=i.invited_by AND a.enabled AND a.activated_at IS NOT NULL)) FOR UPDATE''',
        ),
        parameters: {'email': email, 'id': actor.id},
      );
      if (invitation.isEmpty) {
        throw const ApiError(
          403,
          'invitation_required',
          'Convite de administrador ausente ou expirado.',
        );
      }
      final existing = await tx.execute(
        Sql.named(
          'SELECT activated_at,enabled FROM admin_accounts WHERE user_id=@id FOR UPDATE',
        ),
        parameters: {'id': actor.id},
      );
      if (existing.isNotEmpty &&
          (existing.single[0] != null || existing.single[1] != true)) {
        throw const ApiError(
          409,
          'already_enrolled',
          'Autenticador já configurado ou acesso suspenso.',
        );
      }
      if (existing.isNotEmpty) {
        final pending = await tx.execute(
          Sql.named(
            'SELECT enrollment_expires_at FROM admin_accounts WHERE user_id=@id',
          ),
          parameters: {'id': actor.id},
        );
        if ((pending.single.first as DateTime?)?.isAfter(now()) == true) {
          throw const ApiError(
            409,
            'setup_pending',
            'Configuração já iniciada. Use a chave exibida anteriormente ou aguarde 10 minutos para gerar outra.',
          );
        }
      }
      final secret = AdminCrypto.randomBytes(20);
      final encrypted = await crypto.encryptSecret(actor.id, secret);
      await tx.execute(
        Sql.named(
          '''INSERT INTO admin_accounts(user_id,totp_encrypted,enrollment_expires_at) VALUES(@id,@secret,now()+interval '10 minutes')
        ON CONFLICT(user_id) DO UPDATE SET totp_encrypted=EXCLUDED.totp_encrypted,enrollment_expires_at=EXCLUDED.enrollment_expires_at''',
        ),
        parameters: {'id': actor.id, 'secret': encrypted},
      );
      await tx.execute(
        Sql.named(
          "UPDATE access_invitations SET accepted_by=@id WHERE email=lower(@email) AND role='admin'",
        ),
        parameters: {'id': actor.id, 'email': email},
      );
      final uri = Uri(
        scheme: 'otpauth',
        host: 'totp',
        path: 'ORCEX:$email',
        queryParameters: {
          'secret': AdminCrypto.base32(secret),
          'issuer': 'ORCEX',
          'algorithm': 'SHA1',
          'digits': '6',
          'period': '30',
        },
      );
      return {
        'otpauthUri': uri.toString(),
        'manualKey': AdminCrypto.base32(secret),
        'expiresIn': 600,
      };
    });
  }

  Future<Map<String, dynamic>> unlock(Principal actor, String code) async {
    eligible(actor);
    final response = await pool.runTx((tx) async {
      final rows = await tx.execute(
        Sql.named(
          'SELECT * FROM admin_accounts WHERE user_id=@id AND enabled FOR UPDATE',
        ),
        parameters: {'id': actor.id},
      );
      if (rows.isEmpty) return <String, dynamic>{'error': 'setup_required'};
      final row = rows.single.toColumnMap();
      final blocked = row['blocked_until'] as DateTime?;
      if (blocked != null && blocked.isAfter(now())) {
        return <String, dynamic>{'error': 'locked'};
      }
      if (row['activated_at'] == null &&
          !((row['enrollment_expires_at'] as DateTime?)?.isAfter(now()) ??
              false)) {
        return <String, dynamic>{'error': 'setup_expired'};
      }
      if (row['activated_at'] == null) {
        final validInvite = await tx.execute(
          Sql.named(
            '''SELECT 1 FROM access_invitations i WHERE i.accepted_by=@id AND i.role='admin' AND i.expires_at>now()
          AND (i.invited_by IS NULL OR EXISTS(SELECT 1 FROM admin_accounts a WHERE a.user_id=i.invited_by AND a.enabled AND a.activated_at IS NOT NULL))''',
          ),
          parameters: {'id': actor.id},
        );
        if (validInvite.isEmpty) {
          return <String, dynamic>{'error': 'invitation_expired'};
        }
      }
      final secret = await crypto.decryptSecret(
        actor.id,
        row['totp_encrypted'] as String,
      );
      final counter = AdminCrypto.validCounter(
        secret,
        code,
        now(),
        row['last_counter'] as int,
      );
      if (counter == null) {
        await tx.execute(
          Sql.named(
            "UPDATE admin_accounts SET failed_attempts=CASE WHEN blocked_until<now() THEN 1 ELSE failed_attempts+1 END, blocked_until=CASE WHEN blocked_until<now() THEN NULL WHEN failed_attempts>=4 THEN now()+interval '15 minutes' ELSE blocked_until END WHERE user_id=@id",
          ),
          parameters: {'id': actor.id},
        );
        await _audit(tx, actor.id, 'mfa_rejected');
        return <String, dynamic>{'error': 'invalid_code'};
      }
      await tx.execute(
        Sql.named(
          'UPDATE admin_accounts SET activated_at=COALESCE(activated_at,now()),last_counter=@counter,failed_attempts=0,blocked_until=NULL WHERE user_id=@id',
        ),
        parameters: {'counter': counter, 'id': actor.id},
      );
      await tx.execute(
        Sql.named('DELETE FROM admin_sessions WHERE expires_at<now()'),
      );
      final token = AdminCrypto.newSession();
      await tx.execute(
        Sql.named(
          "INSERT INTO admin_sessions(token_hash,user_id,expires_at) VALUES(@hash,@id,now()+interval '7 days')",
        ),
        parameters: {'hash': AdminCrypto.digest(token), 'id': actor.id},
      );
      await _audit(
        tx,
        actor.id,
        row['activated_at'] == null ? 'mfa_activated' : 'session_opened',
      );
      return <String, dynamic>{'session': token, 'expiresIn': 604800};
    });
    switch (response['error']) {
      case 'invitation_expired':
        throw const ApiError(
          403,
          'invitation_required',
          'Convite de administrador ausente ou expirado.',
        );
      case 'locked':
        throw const ApiError(
          429,
          'admin_locked',
          'Muitas tentativas. Aguarde 15 minutos.',
        );
      case 'setup_required':
        throw const ApiError(
          409,
          'setup_required',
          'Configure seu autenticador primeiro.',
        );
      case 'setup_expired':
        throw const ApiError(
          409,
          'setup_expired',
          'Configuração expirada. Gere uma nova chave.',
        );
      case 'invalid_code':
        throw const ApiError(
          403,
          'invalid_code',
          'Código inválido ou já utilizado. Aguarde o próximo código.',
        );
    }
    return response;
  }

  Future<void> authorize(
    Principal actor,
    String? token, {
    bool recent = false,
    Session? transaction,
  }) async {
    eligible(actor);
    if (token == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
      throw const ApiError(
        401,
        'admin_session_required',
        'Desbloqueie a administração com seu autenticador.',
      );
    }
    final db = transaction ?? pool;
    final rows = await db.execute(
      Sql.named(
        '''UPDATE admin_sessions s SET
      request_count=CASE WHEN window_started_at<now()-interval '1 minute' THEN 1 ELSE request_count+1 END,
      window_started_at=CASE WHEN window_started_at<now()-interval '1 minute' THEN now() ELSE window_started_at END
      FROM admin_accounts a WHERE s.token_hash=@hash AND s.user_id=@id AND a.user_id=s.user_id AND a.enabled AND a.activated_at IS NOT NULL
      AND s.expires_at>now() AND (NOT @recent OR s.created_at>now()-interval '2 minutes') RETURNING request_count''',
      ),
      parameters: {
        'hash': AdminCrypto.digest(token),
        'id': actor.id,
        'recent': recent,
      },
    );
    if (rows.isEmpty) {
      throw const ApiError(
        401,
        'admin_session_required',
        'Sessão administrativa expirada. Confirme um novo código.',
      );
    }
    if ((rows.single.first as int) > 60) {
      throw const ApiError(
        429,
        'admin_rate_limit',
        'Muitas solicitações. Aguarde um minuto.',
      );
    }
  }

  Future<Map<String, dynamic>> overview(Principal actor, String? token) async {
    await authorize(actor, token);
    final users = await pool.execute(
      '''SELECT u.id,u.email,u.display_name,u.role,u.seller_approved,(EXISTS(SELECT 1 FROM admin_accounts a WHERE a.user_id=u.id AND a.enabled) OR EXISTS(SELECT 1 FROM access_invitations i WHERE i.email=lower(u.email) AND i.role='admin' AND i.expires_at>now() AND (i.accepted_by IS NULL OR i.accepted_by=u.id) AND (i.invited_by IS NULL OR EXISTS(SELECT 1 FROM admin_accounts a WHERE a.user_id=i.invited_by AND a.enabled AND a.activated_at IS NOT NULL)))) AS admin_eligible,EXISTS(SELECT 1 FROM admin_accounts a WHERE a.user_id=u.id AND a.enabled AND a.activated_at IS NOT NULL) AS mfa_active FROM users u WHERE google_subject IS NOT NULL ORDER BY lower(email) LIMIT 100''',
    );
    final invitations = await pool.execute(
      "SELECT email,role,expires_at,accepted_by FROM access_invitations WHERE expires_at>now() ORDER BY created_at DESC LIMIT 100",
    );
    final audit = await pool.execute(
      '''SELECT e.id,e.action,e.reason,e.created_at,u.email AS actor_email,t.email AS target_email,e.after_state FROM admin_audit_events e LEFT JOIN users u ON u.id=e.actor_id LEFT JOIN users t ON t.id=e.target_id ORDER BY e.created_at DESC,e.id DESC LIMIT 50''',
    );
    Map<String, dynamic> jsonRow(ResultRow row) => row.toColumnMap().map(
      (key, value) => MapEntry(
        key,
        value is DateTime ? value.toUtc().toIso8601String() : value,
      ),
    );
    final validity = await pool.execute(
      Sql.named(
        'SELECT expires_at FROM admin_sessions WHERE token_hash=@hash AND user_id=@id',
      ),
      parameters: {'hash': AdminCrypto.digest(token!), 'id': actor.id},
    );
    if (validity.isEmpty) {
      throw const ApiError(
        401,
        'admin_session_required',
        'Sessão administrativa encerrada.',
      );
    }
    return {
      'expiresAt': (validity.single.first as DateTime)
          .toUtc()
          .toIso8601String(),
      'users': users.map(jsonRow).toList(),
      'invitations': invitations.map(jsonRow).toList(),
      'audit': audit.map(jsonRow).toList(),
    };
  }

  Future<Map<String, dynamic>> invite(
    Principal actor,
    String? token,
    Map<String, dynamic> data,
  ) async {
    eligible(actor);
    final allowed = {'email', 'role', 'reason', 'commandId'};
    if (data.keys.any((k) => !allowed.contains(k))) {
      throw const ApiError(422, 'invalid_command', 'Campos não permitidos.');
    }
    final email = data['email'],
        role = data['role'],
        reason = data['reason'],
        command = data['commandId'];
    if (email is! String ||
        email.length > 254 ||
        !RegExp(
          r'^[A-Za-z0-9.!#$%&*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$',
        ).hasMatch(email) ||
        (role != 'seller' && role != 'admin') ||
        reason is! String ||
        reason.trim().length < 8 ||
        reason.length > 240 ||
        command is! String ||
        !Uuid.isValidUUID(fromString: command)) {
      throw const ApiError(
        422,
        'invalid_command',
        'Informe e-mail válido, perfil e motivo de 8 a 240 caracteres.',
      );
    }
    final normalized = email.toLowerCase();
    final hash = AdminCrypto.digest(
      jsonEncode([normalized, role, reason.trim()]),
    );
    return pool.runTx((tx) async {
      await authorize(actor, token, recent: role == 'admin', transaction: tx);
      final activeAdmin = await tx.execute(
        Sql.named(
          'SELECT user_id FROM admin_accounts WHERE user_id=@id AND enabled AND activated_at IS NOT NULL FOR UPDATE',
        ),
        parameters: {'id': actor.id},
      );
      if (activeAdmin.isEmpty) {
        throw const ApiError(
          403,
          'admin_required',
          'Acesso administrativo suspenso.',
        );
      }
      await tx.execute(
        Sql.named('SELECT pg_advisory_xact_lock(hashtext(@key))'),
        parameters: {'key': 'admin-command:$command'},
      );
      await tx.execute(
        Sql.named('SELECT pg_advisory_xact_lock(hashtext(@key))'),
        parameters: {'key': 'admin-email:$normalized'},
      );
      final prior = await tx.execute(
        Sql.named(
          'SELECT actor_id,command_hash,after_state FROM admin_audit_events WHERE command_id=@id',
        ),
        parameters: {'id': command},
      );
      if (prior.isNotEmpty) {
        if (prior.single[0] != actor.id || prior.single[1] != hash) {
          throw const ApiError(
            409,
            'command_conflict',
            'Identificador já utilizado em outra alteração.',
          );
        }
        return Map<String, dynamic>.from(prior.single[2] as Map);
      }
      final targets = await tx.execute(
        Sql.named(
          'SELECT id,role,seller_approved FROM users WHERE lower(email)=@email AND google_subject IS NOT NULL FOR UPDATE',
        ),
        parameters: {'email': normalized},
      );
      final target = targets.isEmpty ? null : targets.single[0] as String;
      if (target == actor.id) {
        throw const ApiError(
          422,
          'self_change',
          'Não altere o próprio acesso por este painel.',
        );
      }
      if (target != null) {
        final isAdmin = await tx.execute(
          Sql.named(
            'SELECT 1 FROM admin_accounts WHERE user_id=@id AND activated_at IS NOT NULL',
          ),
          parameters: {'id': target},
        );
        if (role == 'admin' && isAdmin.isNotEmpty) {
          throw const ApiError(
            409,
            'already_admin',
            'Esta conta já possui autorização administrativa.',
          );
        }
      }
      final pending = await tx.execute(
        Sql.named(
          "SELECT 1 FROM access_invitations WHERE email=@email AND role=@role AND expires_at>now() AND (accepted_by IS NULL OR @role='admin') FOR UPDATE",
        ),
        parameters: {'email': normalized, 'role': role},
      );
      if (pending.isNotEmpty) {
        throw const ApiError(
          409,
          'invitation_exists',
          'Já existe uma autorização pendente para este e-mail.',
        );
      }
      await tx.execute(
        Sql.named(
          "INSERT INTO access_invitations(email,role,invited_by,reason,expires_at,accepted_by) VALUES(@email,@role,@actor,@reason,now()+interval '7 days',@accepted) ON CONFLICT(email,role) DO UPDATE SET role=EXCLUDED.role,invited_by=EXCLUDED.invited_by,reason=EXCLUDED.reason,expires_at=EXCLUDED.expires_at,accepted_by=EXCLUDED.accepted_by,created_at=now()",
        ),
        parameters: {
          'email': normalized,
          'role': role,
          'actor': actor.id,
          'reason': reason.trim(),
          'accepted': role == 'seller' ? target : null,
        },
      );
      if (role == 'seller' && target != null) {
        await tx.execute(
          Sql.named(
            "UPDATE users SET role='seller',seller_approved=true WHERE id=@id",
          ),
          parameters: {'id': target},
        );
      }
      final result = <String, dynamic>{
        'email': normalized,
        'role': role,
        'status': role == 'seller' && target != null ? 'approved' : 'pending',
      };
      await _audit(
        tx,
        actor.id,
        role == 'admin'
            ? 'admin_invited'
            : target != null
            ? 'seller_approved'
            : 'seller_invited',
        target: target,
        reason: reason.trim(),
        before: targets.isEmpty
            ? null
            : {'role': targets.single[1], 'sellerApproved': targets.single[2]},
        after: result,
        command: command,
        hash: hash,
      );
      return result;
    });
  }

  Future<Map<String, dynamic>> manageUser(
    Principal actor,
    String? token,
    String target,
    Map<String, dynamic> data, {
    bool resetMfa = false,
  }) async {
    eligible(actor);
    final reason = data['reason'], command = data['commandId'];
    final seller = data['seller'], administrator = data['admin'];
    final allowed = resetMfa
        ? {'reason', 'commandId'}
        : {'reason', 'commandId', 'seller', 'admin'};
    if (!Uuid.isValidUUID(fromString: target) ||
        reason is! String ||
        reason.trim().length < 8 ||
        reason.length > 240 ||
        command is! String ||
        !Uuid.isValidUUID(fromString: command) ||
        data.keys.any((k) => !allowed.contains(k)) ||
        (!resetMfa && (seller is! bool || administrator is! bool))) {
      throw const ApiError(
        422,
        'invalid_command',
        'Informe os perfis e um motivo de 8 a 240 caracteres.',
      );
    }
    // Avoid self-demotion/accidental lockout. Self MFA reset is allowed only
    // following fresh MFA and creates a new, explicitly audited enrollment.
    if (!resetMfa && target == actor.id) {
      throw const ApiError(
        422,
        'self_change',
        'Peça a outro administrador para alterar seus perfis.',
      );
    }
    final hash = AdminCrypto.digest(
      jsonEncode([
        resetMfa ? 'resetMfa' : 'access',
        target,
        seller,
        administrator,
        reason.trim(),
      ]),
    );
    return pool.runTx((tx) async {
      await authorize(actor, token, recent: resetMfa, transaction: tx);
      // Serialize changes and actor revocation so permissions cannot race a
      // concurrent administrative command. No authentication secrets are read.
      await tx.execute(
        "SELECT pg_advisory_xact_lock(hashtext('orcex-admin-user-management'))",
      );
      final active = await tx.execute(
        Sql.named(
          'SELECT 1 FROM admin_accounts WHERE user_id=@id AND enabled AND activated_at IS NOT NULL FOR UPDATE',
        ),
        parameters: {'id': actor.id},
      );
      if (active.isEmpty) {
        throw const ApiError(
          403,
          'admin_required',
          'Acesso administrativo suspenso.',
        );
      }
      await tx.execute(
        Sql.named('SELECT pg_advisory_xact_lock(hashtext(@key))'),
        parameters: {'key': 'admin-command:$command'},
      );
      final prior = await tx.execute(
        Sql.named(
          'SELECT actor_id,command_hash,after_state FROM admin_audit_events WHERE command_id=@id',
        ),
        parameters: {'id': command},
      );
      if (prior.isNotEmpty) {
        if (prior.single[0] != actor.id || prior.single[1] != hash) {
          throw const ApiError(
            409,
            'command_conflict',
            'Identificador já utilizado em outra alteração.',
          );
        }
        return Map<String, dynamic>.from(prior.single[2] as Map);
      }
      final rows = await tx.execute(
        Sql.named(
          'SELECT id,email,role,seller_approved FROM users WHERE id=@id AND google_subject IS NOT NULL FOR UPDATE',
        ),
        parameters: {'id': target},
      );
      if (rows.isEmpty) {
        throw const ApiError(404, 'user_not_found', 'Usuário não encontrado.');
      }
      final row = rows.single.toColumnMap();
      final email = (row['email'] as String).toLowerCase();
      final accounts = await tx.execute(
        Sql.named(
          'SELECT enabled,activated_at FROM admin_accounts WHERE user_id=@id FOR UPDATE',
        ),
        parameters: {'id': target},
      );
      final invitations = await tx.execute(
        Sql.named(
          "SELECT 1 FROM access_invitations i WHERE email=@email AND role='admin' AND expires_at>now() AND (accepted_by IS NULL OR accepted_by=@id) AND (invited_by IS NULL OR EXISTS(SELECT 1 FROM admin_accounts a WHERE a.user_id=i.invited_by AND a.enabled AND a.activated_at IS NOT NULL))",
        ),
        parameters: {'email': email, 'id': target},
      );
      final hasAdmin =
          (accounts.isNotEmpty && accounts.single[0] == true) ||
          invitations.isNotEmpty;
      if (resetMfa && (accounts.isEmpty || accounts.single[0] != true)) {
        throw const ApiError(
          409,
          'mfa_not_configured',
          'Esta conta ainda não possui autenticador para redefinir.',
        );
      }
      if (resetMfa || administrator != hasAdmin) {
        await authorize(actor, token, recent: true, transaction: tx);
      }
      final before = {
        'seller': row['role'] == 'seller' && row['seller_approved'] == true,
        'admin': hasAdmin,
      };
      if (resetMfa || (administrator == true && !hasAdmin)) {
        if (accounts.isNotEmpty) {
          await tx.execute(
            Sql.named(
              "UPDATE admin_accounts SET enabled=true,activated_at=NULL,totp_encrypted='reset_requires_enrollment',enrollment_expires_at=NULL,last_counter=-1,failed_attempts=0,blocked_until=NULL WHERE user_id=@id",
            ),
            parameters: {'id': target},
          );
        }
        await tx.execute(
          Sql.named('DELETE FROM admin_sessions WHERE user_id=@id'),
          parameters: {'id': target},
        );
        await tx.execute(
          Sql.named(
            "INSERT INTO access_invitations(email,role,invited_by,reason,expires_at,accepted_by) VALUES(@email,'admin',@actor,@reason,now()+interval '7 days',@target) ON CONFLICT(email,role) DO UPDATE SET invited_by=EXCLUDED.invited_by,reason=EXCLUDED.reason,expires_at=EXCLUDED.expires_at,accepted_by=EXCLUDED.accepted_by,created_at=now()",
          ),
          parameters: {
            'email': email,
            'actor': target == actor.id ? null : actor.id,
            'reason': reason.trim(),
            'target': target,
          },
        );
      } else if (administrator == false && hasAdmin) {
        await tx.execute(
          Sql.named(
            'UPDATE admin_accounts SET enabled=false WHERE user_id=@id',
          ),
          parameters: {'id': target},
        );
        await tx.execute(
          Sql.named('DELETE FROM admin_sessions WHERE user_id=@id'),
          parameters: {'id': target},
        );
        await tx.execute(
          Sql.named(
            "UPDATE access_invitations SET expires_at=now() WHERE email=@email AND role='admin'",
          ),
          parameters: {'email': email},
        );
      }
      if (!resetMfa) {
        await tx.execute(
          Sql.named(
            'UPDATE users SET role=@role,seller_approved=@approved WHERE id=@id',
          ),
          parameters: {
            'role': seller == true ? 'seller' : 'buyer',
            'approved': seller,
            'id': target,
          },
        );
        // An old seller invitation must not silently re-grant access at login.
        await tx.execute(
          Sql.named(
            "UPDATE access_invitations SET expires_at=now() WHERE email=@email AND role='seller'",
          ),
          parameters: {'email': email},
        );
      }
      final result = <String, dynamic>{
        'id': target,
        'seller': resetMfa ? before['seller'] : seller,
        'admin': resetMfa ? true : administrator,
        'mfaReset': resetMfa,
      };
      await _audit(
        tx,
        actor.id,
        resetMfa ? 'mfa_reset' : 'access_changed',
        target: target,
        reason: reason.trim(),
        before: before,
        after: result,
        command: command,
        hash: hash,
      );
      return result;
    });
  }

  /// Possession of an opaque grant is sufficient to revoke that grant only.
  /// Logout remains effective even after the separate app login has expired.
  Future<void> revokeSession(String? token) async {
    if (token == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
      return;
    }
    await pool.execute(
      Sql.named('DELETE FROM admin_sessions WHERE token_hash=@hash'),
      parameters: {'hash': AdminCrypto.digest(token)},
    );
  }

  Future<void> lock(Principal actor, String? token) async {
    await authorize(actor, token);
    await pool.execute(
      Sql.named(
        'DELETE FROM admin_sessions WHERE token_hash=@hash AND user_id=@id',
      ),
      parameters: {'hash': AdminCrypto.digest(token!), 'id': actor.id},
    );
  }
}
