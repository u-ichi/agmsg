#!/usr/bin/env bash
set -euo pipefail

# Usage: send.sh <team> <from> <to> <message> [--force] [--request-id ID] [--topic-id ID] [--json]

TEAM="${1:?Usage: send.sh <team> <from> <to> <message> [--force] [--request-id ID] [--topic-id ID] [--json]}"
FROM="${2:?Missing from agent}"
TO="${3:?Missing to agent}"
BODY="${4:?Missing message body}"
shift 4

FORCE=0
REQUEST_ID="${AGMSG_REQUEST_ID:-}"
TOPIC_ID="${AGMSG_TOPIC_ID:-}"
JSON_OUTPUT=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force)
      FORCE=1
      shift
      ;;
    --request-id)
      [ "$#" -ge 2 ] || { echo "send: --request-id requires a value" >&2; exit 2; }
      REQUEST_ID="$2"
      shift 2
      ;;
    --topic-id)
      [ "$#" -ge 2 ] || { echo "send: --topic-id requires a value" >&2; exit 2; }
      TOPIC_ID="$2"
      shift 2
      ;;
    --json)
      JSON_OUTPUT=true
      shift
      ;;
    *)
      echo "send: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

case "$REQUEST_ID" in
  "") ;;
  *[!A-Za-z0-9._:-]* ) echo "send: request_id contains unsupported characters" >&2; exit 2 ;;
esac
[ "${#REQUEST_ID}" -le 128 ] || { echo "send: request_id is too long" >&2; exit 2; }
[ "${#TOPIC_ID}" -le 256 ] || { echo "send: topic_id is too long" >&2; exit 2; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/validate.sh"

# #414: TEAM becomes a path segment (teams/$TEAM/config.json) below whether or
# not --force is given, so validate it unconditionally, before any config-path
# resolution or DB init. --force bypasses roster *membership* only — it must
# never bypass team-name path safety.
agmsg_validate_team_name "$TEAM" || exit 1

DB="$(agmsg_db_path)"

[ -f "$DB" ] || bash "$SCRIPT_DIR/internal/init-db.sh" >/dev/null

# #355: reject a from/to that isn't registered in <team> — an unnoticed typo
# (e.g. a stray send to "dummy") used to insert successfully with exit 0,
# landing an undeliverable message and polluting history. Validation lives
# here (the front door), not in storage.sh, so other entry points (api.sh)
# can keep their own policy. --force bypasses this for intentional
# pre-registration sends (e.g. notifying a role before its own join.sh runs).
if [ "$FORCE" -ne 1 ]; then
  TEAM_CONFIG="$SCRIPT_DIR/../teams/$TEAM/config.json"

  _agmsg_roster_check() {
    local role="$1" name="$2"
    if [ ! -f "$TEAM_CONFIG" ]; then
      echo "Error: team '$TEAM' has no registered agents — cannot send as $role '$name' (use --force to bypass)." >&2
      return 1
    fi
    local cfg_sql name_sql found roster
    cfg_sql=$(agmsg_sql_readfile_path "$TEAM_CONFIG")
    name_sql=$(printf '%s' "$name" | sed "s/'/''/g")
    found=$(agmsg_sqlite_mem "
      WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
      cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
      SELECT value
      FROM cfg, json_each(json_extract(cfg.json, '\$.agents'))
      WHERE key = '$name_sql';
    ")
    if [ -z "$found" ]; then
      roster=$(agmsg_sqlite_mem "
        WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
        cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
        SELECT group_concat(key, ', ')
        FROM cfg, json_each(json_extract(cfg.json, '\$.agents'));
      ")
      echo "Error: $role agent '$name' is not registered in team '$TEAM' (registered: ${roster:-none}). Use --force to bypass." >&2
      return 1
    fi
    return 0
  }

  _agmsg_roster_check "from" "$FROM" || exit 1
  _agmsg_roster_check "to" "$TO" || exit 1
fi

# Escape EVERY interpolated value as a SQL string literal, not just body: a
# team/agent name containing a single quote would otherwise break the INSERT
# (correctness) or change its meaning (injection surface).
_agmsg_sqlesc() { printf %s "$1" | sed "s/'/''/g"; }
_agmsg_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 | awk '{print $NF}'
  else
    echo "send: no SHA-256 implementation is available" >&2
    return 127
  fi
}
_agmsg_hex() {
  # -v がないと od は同一の 16-byte 行を '*' 1 文字へ省略し、body に 16-byte 境界で
  # 揃った繰り返し (長い path の重複など) があると hex literal が壊れて INSERT ごと
  # 失敗する。全 byte を省略なしで出す。
  LC_ALL=C od -An -tx1 -v | tr -d '[:space:]'
}

FINGERPRINT="$({ printf '%s\0' "$TEAM" "$FROM" "$TO" "$TOPIC_ID" "$BODY"; } | _agmsg_sha256)"
TEAM_SQL="$(_agmsg_sqlesc "$TEAM")"
FROM_SQL="$(_agmsg_sqlesc "$FROM")"
TO_SQL="$(_agmsg_sqlesc "$TO")"
BODY_HEX="$(printf '%s' "$BODY" | _agmsg_hex)"
TOPIC_SQL="$(_agmsg_sqlesc "$TOPIC_ID")"
REQUEST_SQL="$(_agmsg_sqlesc "$REQUEST_ID")"

if [ -n "$REQUEST_ID" ]; then
  INSERT="BEGIN IMMEDIATE;
INSERT OR IGNORE INTO messages
  (team, from_agent, to_agent, body, request_id, topic_id, content_fingerprint, delivery_state)
VALUES
  ('$TEAM_SQL', '$FROM_SQL', '$TO_SQL', CAST(X'$BODY_HEX' AS TEXT), '$REQUEST_SQL', NULLIF('$TOPIC_SQL', ''), '$FINGERPRINT', 'accepted');
SELECT changes() || char(31) || id || char(31) || content_fingerprint || char(31) || delivery_state
  FROM messages
 WHERE team='$TEAM_SQL' AND from_agent='$FROM_SQL' AND request_id='$REQUEST_SQL';
COMMIT;"
else
  INSERT="BEGIN IMMEDIATE;
INSERT INTO messages
  (team, from_agent, to_agent, body, topic_id, content_fingerprint, delivery_state)
VALUES
  ('$TEAM_SQL', '$FROM_SQL', '$TO_SQL', CAST(X'$BODY_HEX' AS TEXT), NULLIF('$TOPIC_SQL', ''), '$FINGERPRINT', 'accepted');
SELECT 1 || char(31) || last_insert_rowid() || char(31) || '$FINGERPRINT' || char(31) || 'accepted';
COMMIT;"
fi

# Retry once only for a concurrent first-write schema race. A busy/locked DB is
# an acceptance failure, not evidence that the schema is missing; retrying init
# and INSERT for that case multiplies the sender's timeout.
# Pipe the SQL via stdin (not as an argv) so a large body cannot overflow the
# OS command-line limit (the "Argument list too long" crash).
ERROR_FILE="$(mktemp "${TMPDIR:-/tmp}/agmsg-send-error.XXXXXX")"
_agmsg_send_cleanup() { rm -f "$ERROR_FILE"; }
trap _agmsg_send_cleanup EXIT
if RECEIPT="$(printf '%s
' "$INSERT" | agmsg_sqlite "$DB" 2>"$ERROR_FILE")"; then
  :
else
  sqlite_status=$?
  if ! grep -Fq 'no such table: messages' "$ERROR_FILE"; then
    cat "$ERROR_FILE" >&2
    exit "$sqlite_status"
  fi
  bash "$SCRIPT_DIR/internal/init-db.sh" >/dev/null
  RECEIPT="$(printf '%s
' "$INSERT" | agmsg_sqlite "$DB")"
fi

IFS=$'\x1f' read -r INSERTED MESSAGE_ID STORED_FINGERPRINT DELIVERY_STATE <<EOF
$RECEIPT
EOF
if [ -z "$MESSAGE_ID" ] || [ "$STORED_FINGERPRINT" != "$FINGERPRINT" ]; then
  echo "send: request_id conflict: $REQUEST_ID" >&2
  exit 3
fi

if [ "$JSON_OUTPUT" = true ]; then
  if [ "$INSERTED" = "1" ]; then DEDUPLICATED=false; else DEDUPLICATED=true; fi
  printf '{"message_id":%s,"state":"%s","deduplicated":%s}\n' \
    "$MESSAGE_ID" "$DELIVERY_STATE" "$DEDUPLICATED"
else
  echo "Sent to $TO in team $TEAM (message_id=$MESSAGE_ID state=$DELIVERY_STATE)"
fi
