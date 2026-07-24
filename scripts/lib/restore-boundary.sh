#!/usr/bin/env bash
# Temporary recovery guard. Automatic readers must source this file.

agmsg_restore_boundary_file() {
  printf '%s\n' "${AGMSG_RESTORE_BOUNDARY_FILE:-$HOME/.agents/skills/agent-bridge/log/agmsg-dispatcher-state/restore-min-message-id}"
}

agmsg_restore_maintenance_file() {
  printf '%s\n' "${AGMSG_MAINTENANCE_GATE_FILE:-$HOME/.agents/skills/agent-bridge/log/agmsg-dispatcher-state/maintenance.lock}"
}

agmsg_restore_maintenance_gate() {
  local marker
  marker="$(agmsg_restore_maintenance_file)"
  [[ ! -e "$marker" ]] || {
    printf 'agmsg: maintenance gate is closed (%s)\n' "$marker" >&2
    return 1
  }
}

agmsg_restore_min_id() {
  local file value
  file="$(agmsg_restore_boundary_file)"
  [[ -f "$file" ]] || {
    printf 'agmsg: restore boundary is missing (%s)\n' "$file" >&2
    return 1
  }
  IFS= read -r value < "$file" || true
  case "$value" in
    ''|*[!0-9]*)
      printf 'agmsg: restore boundary is invalid (%s)\n' "$file" >&2
      return 1
      ;;
  esac
  printf '%s\n' "$value"
}

agmsg_restore_sql_predicate() {
  local column="${1:-id}" min_id
  case "$column" in
    id|message_id|messages.id|m.id) ;;
    *) printf 'agmsg: unsafe boundary column: %s\n' "$column" >&2; return 1 ;;
  esac
  min_id="$(agmsg_restore_min_id)" || return 1
  printf '%s > %s\n' "$column" "$min_id"
}
