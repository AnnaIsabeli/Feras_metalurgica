-- Preserve the audit trail when administrators change roles or reset MFA.
ALTER TABLE admin_audit_events DROP CONSTRAINT admin_audit_events_action_check;
ALTER TABLE admin_audit_events ADD CONSTRAINT admin_audit_events_action_check
  CHECK (action IN ('mfa_activated','session_opened','mfa_rejected','seller_approved','seller_revoked','seller_invited','admin_invited','invitation_cancelled','access_changed','mfa_reset'));
