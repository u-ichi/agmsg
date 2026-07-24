#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  printf '10814\n' > "$AGMSG_RESTORE_BOUNDARY_FILE"
  export PROJ="$TEST_SKILL_DIR/project"
  mkdir -p "$PROJ"
}

teardown() { teardown_test_env; }

seed_boundary_rows() {
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" <<'SQL'
INSERT INTO messages(id,team,from_agent,to_agent,body) VALUES
  (10813,'team','sender','alice','legacy-10813'),
  (10814,'team','sender','alice','legacy-10814'),
  (10825,'team','sender','alice','post-boundary-10825'),
  (10840,'team','sender','alice','post-boundary-10840'),
  (11164,'team','sender','alice','post-boundary-11164'),
  (11201,'team','sender','alice','post-boundary-11201'),
  (11204,'team','sender','alice','post-boundary-11204');
SQL
}

@test "claim excludes ids at or below restore boundary without inventing a Grok floor" {
  seed_boundary_rows
  source "$SCRIPTS/lib/claims.sh"

  row="$(agmsg_claim_next team alice owner-a 60)"
  [ "${row%%$'\x1f'*}" = "10825" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT group_concat(message_id) FROM claims;")" = "10825" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT group_concat(id) FROM messages WHERE id IN (10813,10814) AND read_at IS NULL AND delivery_state='accepted';")" = "10813,10814" ]
}

@test "release and ack reject boundary rows without mutating message or claim" {
  seed_boundary_rows
  source "$SCRIPTS/lib/claims.sh"
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "INSERT INTO claims(message_id,owner,expires_at) VALUES(10814,'legacy-owner','2999-01-01T00:00:00Z');"

  run agmsg_release_claim 10814 legacy-owner
  [ "$status" -ne 0 ]
  run agmsg_ack_claim 10814 legacy-owner
  [ "$status" -ne 0 ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM claims WHERE message_id=10814 AND owner='legacy-owner';")" = "1" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT delivery_state || '|' || CASE WHEN read_at IS NULL THEN 'unread' ELSE 'read' END FROM messages WHERE id=10814;")" = "accepted|unread" ]
}

@test "inbox displays and marks only post-boundary ids" {
  seed_boundary_rows
  run bash "$SCRIPTS/inbox.sh" team alice
  [ "$status" -eq 0 ]
  [[ "$output" != *"legacy-10813"* ]]
  [[ "$output" != *"legacy-10814"* ]]
  [[ "$output" == *"post-boundary-10825"* ]]
  [[ "$output" == *"post-boundary-11204"* ]]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages WHERE id IN (10813,10814) AND read_at IS NULL;")" = "2" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages WHERE id IN (10825,10840,11164,11201,11204) AND read_at IS NOT NULL;")" = "5" ]
}

@test "watch clamps an old watermark to the restore boundary" {
  skip_on_windows "watcher background launch under Git Bash (#182)"
  seed_boundary_rows
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  export AGMSG_AGENT_PID=""
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '10813\n' > "$TEST_SKILL_DIR/run/watch.boundary-session.watermark"

  AGMSG_WATCH_INTERVAL=1 bash "$SCRIPTS/watch.sh" boundary-session "$PROJ" claude-code >"$TEST_SKILL_DIR/watch.out" 2>/dev/null 3>&- &
  watcher=$!
  sleep 2
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true

  ! grep -q "legacy-1081" "$TEST_SKILL_DIR/watch.out"
  grep -q "post-boundary-10825" "$TEST_SKILL_DIR/watch.out"
  grep -q "post-boundary-11204" "$TEST_SKILL_DIR/watch.out"
  [ "$(cat "$TEST_SKILL_DIR/run/watch.boundary-session.watermark")" = "11204" ]
}

@test "running watch observes maintenance and a raised boundary before its next poll" {
  skip_on_windows "watcher background launch under Git Bash (#182)"
  printf '0\n' > "$AGMSG_RESTORE_BOUNDARY_FILE"
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  export AGMSG_AGENT_PID=""

  AGMSG_WATCH_INTERVAL=1 bash "$SCRIPTS/watch.sh" dynamic-boundary-session "$PROJ" claude-code >"$TEST_SKILL_DIR/watch-dynamic.out" 2>/dev/null 3>&- &
  watcher=$!
  watermark="$TEST_SKILL_DIR/run/watch.dynamic-boundary-session.watermark"
  for _ in 1 2 3 4 5; do
    [ -f "$watermark" ] && break
    sleep 1
  done
  [ -f "$watermark" ]
  before="$(cat "$watermark")"

  touch "$AGMSG_MAINTENANCE_GATE_FILE"
  printf '10814\n' > "$AGMSG_RESTORE_BOUNDARY_FILE"
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "INSERT INTO messages(id,team,from_agent,to_agent,body) VALUES(10814,'team','sender','alice','dynamic-legacy'),(10825,'team','sender','alice','dynamic-safe');"
  sleep 2

  [ ! -s "$TEST_SKILL_DIR/watch-dynamic.out" ]
  [ "$(cat "$watermark")" = "$before" ]

  rm -f "$AGMSG_MAINTENANCE_GATE_FILE"
  sleep 2
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true

  ! grep -q "dynamic-legacy" "$TEST_SKILL_DIR/watch-dynamic.out"
  grep -q "dynamic-safe" "$TEST_SKILL_DIR/watch-dynamic.out"
  [ "$(cat "$watermark")" = "10825" ]
}

@test "codex watch-once ignores legacy-only unread and reports post-boundary unread" {
  bash "$SCRIPTS/join.sh" team alice codex "$PROJ" >/dev/null
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "INSERT INTO messages(id,team,from_agent,to_agent,body) VALUES(10814,'team','sender','alice','legacy-only');"

  run bash "$SCRIPTS/drivers/types/codex/watch-once.sh" "$PROJ" codex --name alice --timeout 0
  [ "$status" -eq 2 ]
  [ "$output" = "status=timeout" ]

  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "INSERT INTO messages(id,team,from_agent,to_agent,body) VALUES(10825,'team','sender','alice','safe');"
  run bash "$SCRIPTS/drivers/types/codex/watch-once.sh" "$PROJ" codex --name alice --timeout 0
  [ "$status" -eq 0 ]
  [[ "$output" == "status=pending count=1 max_id=10825" ]]
}

@test "running codex watch-once fails closed when maintenance begins" {
  bash "$SCRIPTS/join.sh" team alice codex "$PROJ" >/dev/null
  (
    set +e
    bash "$SCRIPTS/drivers/types/codex/watch-once.sh" "$PROJ" codex --name alice --timeout 5 --interval 1 >"$TEST_SKILL_DIR/watch-once-maintenance.out" 2>&1
    printf '%s\n' "$?" > "$TEST_SKILL_DIR/watch-once-maintenance.status"
  ) &
  watcher=$!
  sleep 1

  touch "$AGMSG_MAINTENANCE_GATE_FILE"
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "INSERT INTO messages(id,team,from_agent,to_agent,body) VALUES(10825,'team','sender','alice','must-not-be-pending');"
  wait "$watcher"

  [ "$(cat "$TEST_SKILL_DIR/watch-once-maintenance.status")" = "1" ]
  ! grep -q "status=pending" "$TEST_SKILL_DIR/watch-once-maintenance.out"
}

@test "running codex watch-once observes a raised boundary before its next poll" {
  printf '0\n' > "$AGMSG_RESTORE_BOUNDARY_FILE"
  bash "$SCRIPTS/join.sh" team alice codex "$PROJ" >/dev/null
  (
    set +e
    bash "$SCRIPTS/drivers/types/codex/watch-once.sh" "$PROJ" codex --name alice --timeout 5 --interval 1 >"$TEST_SKILL_DIR/watch-once-boundary.out" 2>&1
    printf '%s\n' "$?" > "$TEST_SKILL_DIR/watch-once-boundary.status"
  ) &
  watcher=$!
  sleep 1

  printf '10814\n' > "$AGMSG_RESTORE_BOUNDARY_FILE"
  sqlite3 "$TEST_SKILL_DIR/db/messages.db" "INSERT INTO messages(id,team,from_agent,to_agent,body) VALUES(10814,'team','sender','alice','dynamic-legacy'),(10825,'team','sender','alice','dynamic-safe');"
  wait "$watcher"

  [ "$(cat "$TEST_SKILL_DIR/watch-once-boundary.status")" = "0" ]
  [ "$(cat "$TEST_SKILL_DIR/watch-once-boundary.out")" = "status=pending count=1 max_id=10825" ]
}

@test "missing boundary and maintenance gate fail closed" {
  seed_boundary_rows
  source "$SCRIPTS/lib/claims.sh"
  rm -f "$AGMSG_RESTORE_BOUNDARY_FILE"
  run agmsg_claim_next team alice missing-boundary 60
  [ "$status" -ne 0 ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM claims;")" = "0" ]

  printf '10814\n' > "$AGMSG_RESTORE_BOUNDARY_FILE"
  touch "$AGMSG_MAINTENANCE_GATE_FILE"
  run agmsg_claim_next team alice maintenance 60
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/inbox.sh" team alice
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}
