#!/usr/bin/env bats

load test_helper

setup() { setup_test_env; }
teardown() { teardown_test_env; }

@test "send request-id deduplicates while preserving upstream force option" {
  run bash "$SCRIPTS/send.sh" team alice bob "payload" --force --request-id req-1 --topic-id topic-1 --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"deduplicated":false'* ]]
  first="$output"

  run bash "$SCRIPTS/send.sh" team alice bob "payload" --request-id req-1 --topic-id topic-1 --json --force
  [ "$status" -eq 0 ]
  [[ "$output" == *'"deduplicated":true'* ]]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages WHERE request_id='req-1';")" = "1" ]
  [ "$(printf '%s' "$first" | sed -n 's/.*"message_id":\([0-9][0-9]*\).*/\1/p')" = "$(printf '%s' "$output" | sed -n 's/.*"message_id":\([0-9][0-9]*\).*/\1/p')" ]
}

@test "send rejects reuse of a request-id for different content" {
  bash "$SCRIPTS/send.sh" team alice bob "payload-a" --force --request-id req-conflict >/dev/null
  run bash "$SCRIPTS/send.sh" team alice bob "payload-b" --force --request-id req-conflict --json
  [ "$status" -eq 3 ]
  [[ "$output" == *"request_id conflict"* ]]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM messages WHERE request_id='req-conflict';")" = "1" ]
}
