#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/../lib/storage.sh"
DB="$(agmsg_db_path)"
DB_DIR="$(dirname "$DB")"
mkdir -p "$DB_DIR"

# Idempotent and safe to run concurrently. When a leader fans a job out to N
# members against a fresh/override store (see #106), every send.sh races to
# initialize. Running unconditionally with IF NOT EXISTS (rather than guarding
# on the file's existence) means a process that sees the DB file but not yet
# its schema still ends up with a usable table. See #114.

# WAL is a persistent, one-time DB property and only an optimization. Changing
# the journal mode wants exclusive access, so a concurrent set on a brand-new
# DB can return "database is locked" even with a busy_timeout — set it
# best-effort; whichever initializer wins makes it stick for everyone.
agmsg_sqlite "$DB" "PRAGMA journal_mode=WAL;" >/dev/null 2>&1 || true

# Schema. IF NOT EXISTS + the busy_timeout from agmsg_sqlite make a concurrent
# first-time creation a no-op for the losers rather than an "already exists"
# abort.
agmsg_sqlite "$DB" <<'SQL'
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  team TEXT NOT NULL,
  from_agent TEXT NOT NULL,
  to_agent TEXT NOT NULL,
  body TEXT NOT NULL,
  request_id TEXT,
  topic_id TEXT,
  content_fingerprint TEXT,
  delivery_state TEXT NOT NULL DEFAULT 'accepted',
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
  read_at TEXT,
  handed_off_at TEXT,
  received_at TEXT,
  handled_at TEXT,
  wake_attempts INTEGER NOT NULL DEFAULT 0,
  wake_clear_attempts INTEGER NOT NULL DEFAULT 0,
  wake_revision INTEGER,
  wake_clear_due INTEGER
);

CREATE INDEX IF NOT EXISTS idx_unread ON messages(team, to_agent, read_at) WHERE read_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_history ON messages(team, created_at DESC);

CREATE TABLE IF NOT EXISTS claims (
  message_id INTEGER PRIMARY KEY,
  owner TEXT NOT NULL,
  expires_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_claims_expiry ON claims(expires_at);
SQL

# Existing stores predate the explicit delivery-state columns. SQLite does not
# support ADD COLUMN IF NOT EXISTS, so inspect each column and tolerate a
# concurrent initializer winning the ALTER race before verifying the result.
_agmsg_add_message_column() {
  local name="$1" definition="$2"
  if [ "$(agmsg_sqlite "$DB" "SELECT COUNT(*) FROM pragma_table_info('messages') WHERE name='$name';")" = "1" ]; then
    return 0
  fi
  agmsg_sqlite "$DB" "ALTER TABLE messages ADD COLUMN $name $definition;" >/dev/null 2>&1 || true
  [ "$(agmsg_sqlite "$DB" "SELECT COUNT(*) FROM pragma_table_info('messages') WHERE name='$name';")" = "1" ]
}

_agmsg_add_message_column request_id 'TEXT'
_agmsg_add_message_column topic_id 'TEXT'
_agmsg_add_message_column content_fingerprint 'TEXT'
_agmsg_add_message_column delivery_state "TEXT NOT NULL DEFAULT 'accepted'"
_agmsg_add_message_column handed_off_at 'TEXT'
_agmsg_add_message_column received_at 'TEXT'
_agmsg_add_message_column handled_at 'TEXT'
_agmsg_add_message_column wake_attempts 'INTEGER NOT NULL DEFAULT 0'
_agmsg_add_message_column wake_clear_attempts 'INTEGER NOT NULL DEFAULT 0'
_agmsg_add_message_column wake_revision 'INTEGER'
_agmsg_add_message_column wake_clear_due 'INTEGER'

agmsg_sqlite "$DB" <<'SQL'
UPDATE messages
   SET delivery_state='received',
       received_at=COALESCE(received_at, read_at)
 WHERE read_at IS NOT NULL AND delivery_state='accepted';

CREATE UNIQUE INDEX IF NOT EXISTS idx_messages_request
  ON messages(team, from_agent, request_id)
  WHERE request_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_messages_delivery
  ON messages(team, to_agent, delivery_state, id);

CREATE TABLE IF NOT EXISTS coordinator_lease (
  singleton INTEGER PRIMARY KEY CHECK(singleton=1),
  owner TEXT NOT NULL,
  generation INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
SQL
