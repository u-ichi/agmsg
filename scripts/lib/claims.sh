#!/usr/bin/env bash
# 自然な turn の hook 向け unread message claim API。

if ! type agmsg_db_path >/dev/null 2>&1; then
  _agmsg_claims_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  source "$_agmsg_claims_dir/storage.sh"
fi
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/restore-boundary.sh"

_agmsg_claim_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }

_agmsg_claim_init() {
  local scripts_dir
  scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  bash "$scripts_dir/internal/init-db.sh" >/dev/null
}

# stdout: id US from US body_hex US created_at。空 output は claim 対象なし。
# hex により、本文の改行とliteralな「\n」を区別したままhookへ渡す。
agmsg_claim_next() {
  local team="$1" agent="$2" owner="$3" ttl="${4:-30}" db boundary_sql claimed_boundary_sql claims_boundary_sql
  db="$(agmsg_db_path)"; _agmsg_claim_init
  agmsg_restore_maintenance_gate || return 1
  boundary_sql="$(agmsg_restore_sql_predicate id)" || return 1
  claimed_boundary_sql="$(agmsg_restore_sql_predicate m.id)" || return 1
  claims_boundary_sql="$(agmsg_restore_sql_predicate message_id)" || return 1
  agmsg_sqlite "$db" <<SQL
BEGIN IMMEDIATE;
UPDATE messages
   SET delivery_state='accepted'
 WHERE read_at IS NULL
   AND $boundary_sql
   AND id IN (SELECT message_id FROM claims WHERE expires_at <= strftime('%Y-%m-%dT%H:%M:%SZ', 'now') AND $claims_boundary_sql);
DELETE FROM claims WHERE expires_at <= strftime('%Y-%m-%dT%H:%M:%SZ', 'now') AND $claims_boundary_sql;
INSERT OR IGNORE INTO claims(message_id, owner, expires_at)
SELECT id, $(_agmsg_claim_quote "$owner"), strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '+${ttl} seconds')
FROM messages WHERE team=$(_agmsg_claim_quote "$team") AND to_agent=$(_agmsg_claim_quote "$agent") AND read_at IS NULL
AND $boundary_sql
AND NOT EXISTS (SELECT 1 FROM claims WHERE claims.message_id=messages.id)
AND NOT EXISTS (
  SELECT 1 FROM claims
   WHERE owner=$(_agmsg_claim_quote "$owner")
     AND expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
     AND $claims_boundary_sql
)
ORDER BY created_at, id LIMIT 1;
UPDATE messages
   SET delivery_state='handed_off',
       handed_off_at=COALESCE(handed_off_at, strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
 WHERE id IN (
   SELECT c.message_id FROM claims c JOIN messages claimed_message ON claimed_message.id=c.message_id
    WHERE c.owner=$(_agmsg_claim_quote "$owner")
      AND c.expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
      AND claimed_message.team=$(_agmsg_claim_quote "$team")
      AND claimed_message.to_agent=$(_agmsg_claim_quote "$agent")
 )
   AND read_at IS NULL
   AND $boundary_sql;
SELECT m.id || char(31) || m.from_agent || char(31) || hex(m.body) || char(31) || m.created_at
FROM messages m JOIN claims c ON c.message_id=m.id WHERE c.owner=$(_agmsg_claim_quote "$owner") AND m.read_at IS NULL
AND $claimed_boundary_sql
AND c.expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
AND m.team=$(_agmsg_claim_quote "$team") AND m.to_agent=$(_agmsg_claim_quote "$agent")
ORDER BY m.id LIMIT 1;
COMMIT;
SQL
}

agmsg_release_claim() {
  local id="$1" owner="$2" db min_id
  db="$(agmsg_db_path)"; _agmsg_claim_init
  agmsg_restore_maintenance_gate || return 1
  min_id="$(agmsg_restore_min_id)" || return 1
  case "$id" in ''|*[!0-9]*) return 1 ;; esac
  (( id > min_id )) || return 1
  agmsg_sqlite "$db" <<SQL
BEGIN IMMEDIATE;
UPDATE messages
   SET delivery_state='accepted'
 WHERE id=$(printf '%d' "$id") AND read_at IS NULL
   AND EXISTS (SELECT 1 FROM claims WHERE message_id=$(printf '%d' "$id") AND owner=$(_agmsg_claim_quote "$owner"));
DELETE FROM claims WHERE message_id=$(printf '%d' "$id") AND owner=$(_agmsg_claim_quote "$owner");
COMMIT;
SQL
}

agmsg_ack_claim() {
  local id="$1" owner="$2" db changed min_id
  db="$(agmsg_db_path)"; _agmsg_claim_init
  agmsg_restore_maintenance_gate || return 1
  min_id="$(agmsg_restore_min_id)" || return 1
  case "$id" in ''|*[!0-9]*) return 1 ;; esac
  (( id > min_id )) || return 1
  changed="$(agmsg_sqlite "$db" <<SQL
BEGIN IMMEDIATE;
UPDATE messages
   SET read_at=strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       delivery_state='received',
       received_at=strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE id=$(printf '%d' "$id")
AND EXISTS (
  SELECT 1 FROM claims
   WHERE message_id=$(printf '%d' "$id")
     AND owner=$(_agmsg_claim_quote "$owner")
     AND expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
);
SELECT changes();
DELETE FROM claims
 WHERE message_id=$(printf '%d' "$id")
   AND owner=$(_agmsg_claim_quote "$owner")
   AND changes()=1;
COMMIT;
SQL
)" || return 1
  [ "$changed" = "1" ]
}

agmsg_mark_handled() {
  local id="$1" db changed min_id
  db="$(agmsg_db_path)"; _agmsg_claim_init
  agmsg_restore_maintenance_gate || return 1
  min_id="$(agmsg_restore_min_id)" || return 1
  case "$id" in ''|*[!0-9]*) return 1 ;; esac
  (( id > min_id )) || return 1
  changed="$(agmsg_sqlite "$db" "
UPDATE messages
   SET delivery_state='handled', handled_at=strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE id=$(printf '%d' "$id") AND delivery_state='received';
SELECT changes();")" || return 1
  [ "$changed" = "1" ]
}
