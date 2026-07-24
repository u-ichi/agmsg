#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  source "$SCRIPTS/lib/claims.sh"
  export TEST_TEAM=claims-team TEST_AGENT=grok-pane TEST_OWNER=daemon-a
  "$SCRIPTS/send.sh" "$TEST_TEAM" sender "$TEST_AGENT" "claim payload" --force >/dev/null
}

teardown() { teardown_test_env; }

@test "claim is exclusive until release" {
  run agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" "$TEST_OWNER" 60
  [ "$status" -eq 0 ]
  [ -n "$output" ]

  run agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" daemon-b 60
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "released claim can be claimed and acknowledged exactly once" {
  first="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" "$TEST_OWNER" 60)"
  id="${first%%$'\x1f'*}"
  agmsg_release_claim "$id" "$TEST_OWNER"

  second="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" daemon-b 60)"
  [ -n "$second" ]
  id="${second%%$'\x1f'*}"
  agmsg_ack_claim "$id" daemon-b

  run agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" daemon-c 60
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "wrong owner cannot acknowledge a claim" {
  first="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" "$TEST_OWNER" 60)"
  id="${first%%$'\x1f'*}"
  run agmsg_ack_claim "$id" wrong-owner
  [ "$status" -ne 0 ]
  run agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" daemon-b 60
  [ -z "$output" ]
}

@test "zero TTL claim stays unread, rejects old-owner ack, and is reclaimed by another owner" {
  expired="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" "$TEST_OWNER" 0)"
  [ -z "$expired" ]
  id="$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT id FROM messages WHERE body='claim payload';")"

  run agmsg_ack_claim "$id" "$TEST_OWNER"
  [ "$status" -ne 0 ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT CASE WHEN read_at IS NULL THEN 'unread' ELSE 'read' END FROM messages WHERE id=$id;")" = "unread" ]

  run agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" daemon-b 60
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  [ "${output%%$'\x1f'*}" = "$id" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT owner FROM claims WHERE message_id=$id;")" = "daemon-b" ]

  run agmsg_ack_claim "$id" "$TEST_OWNER"
  [ "$status" -ne 0 ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT CASE WHEN read_at IS NULL THEN 'unread' ELSE 'read' END FROM messages WHERE id=$id;")" = "unread" ]
}

@test "claim preserves multiline and tab bytes as hex" {
  "$SCRIPTS/send.sh" "$TEST_TEAM" sender "$TEST_AGENT" $'line one\nline two\tend' --force >/dev/null
  first="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" "$TEST_OWNER" 60)"
  body_hex="$(printf '%s' "$first" | cut -d $'\x1f' -f3)"
  [ "$body_hex" = "6C696E65206F6E650A6C696E652074776F09656E64" ]
}

@test "reserved claim reproduces naive dispatcher id mismatch; claim tuple stays aligned" {
  first="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" reserve-owner 60)"
  reserved_id="${first%%$'\x1f'*}"
  "$SCRIPTS/send.sh" "$TEST_TEAM" sender "$TEST_AGENT" "next payload" --force >/dev/null

  second="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" prompt-owner 60)"
  selected_id="${second%%$'\x1f'*}"
  naive_id="$(agmsg_sqlite "$(agmsg_db_path)" "SELECT MIN(id) FROM messages WHERE team='$TEST_TEAM' AND to_agent='$TEST_AGENT' AND read_at IS NULL;")"

  [ "$naive_id" = "$reserved_id" ]
  [ "$selected_id" != "$naive_id" ]
  [ "$(printf '%s' "$second" | cut -d $'\x1f' -f3)" = "6E657874207061796C6F6164" ]
}

@test "same owner retry returns one active claim without reserving the next row" {
  "$SCRIPTS/send.sh" "$TEST_TEAM" sender "$TEST_AGENT" "second payload" --force >/dev/null
  first="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" retry-owner 60)"
  second="$(agmsg_claim_next "$TEST_TEAM" "$TEST_AGENT" retry-owner 60)"

  [ "$first" = "$second" ]
  [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" "SELECT COUNT(*) FROM claims WHERE owner='retry-owner';")" = "1" ]
}
