#!/bin/sh
set -u

PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$HOME/.cargo/bin"
export PATH

STATE_DIR="${HERALDR_STATE_DIR:-$HOME/.local/state/heraldr}"
DISPATCH_STATE_DIR="${HERDR_DISPATCH_STATE_DIR:-$HOME/.local/state/herdr-dispatch}"
LOCKS_DIR="$STATE_DIR/locks"
ATTACHMENTS_DIR="$STATE_DIR/attachments"
SCRIPT_PATH="$STATE_DIR/heraldr.sh"
DISPATCH_COPY_PATH="$STATE_DIR/herdr-dispatch"
RELAY_DIR="$STATE_DIR/relay"
PLUGIN_DIR="$STATE_DIR/plugin"
PUSH_DEVICE_PATH="$STATE_DIR/push-device.json"
ANSWERED_HOOK_PATH="$DISPATCH_STATE_DIR/hooks/answered"
LEXICON_PATH="${HERALDR_CONFIG_DIR:-$HOME/.config/heraldr}/lexique.json"
JOURNAL_PATH="${HERALDR_CONFIG_DIR:-$HOME/.config/heraldr}/journal-dictees.jsonl"
JOURNAL_LOCK="journal.dictees"
ATTACHMENT_RETENTION_MINUTES=10080
ATTACHMENT_MAX_BYTES=20000000

json_value() {
  plutil -extract "$1" raw -o - - 2>/dev/null
}

fail_usage() {
  echo "usage: heraldr.sh install | install-dispatch | configure-relay <herdr_dispatch_path> | relay <workspace_id> | attach <jpg|png> | register-push <token> <sandbox|production> <topic> <team_id> | reply <pane_id> <question_id> <option> | lexicon-get | lexicon-put | journal-append" >&2
  exit 2
}

shell_quoted() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

install_file() {
  mkdir -p "$(dirname "$1")" || exit 1
  temporary="$1.$$"
  cat > "$temporary" || { rm -f "$temporary"; exit 1; }
  if [ ! -s "$temporary" ]; then
    rm -f "$temporary"
    echo "empty file" >&2
    exit 2
  fi
  if ! { chmod 755 "$temporary" && mv "$temporary" "$1"; }; then
    rm -f "$temporary"
    exit 1
  fi
}

configure_relay() {
  [ -x "$1" ] || { echo "not an executable herdr-dispatch: $1" >&2; exit 2; }
  install_file "$RELAY_DIR/envelope"
  printf '%s' "$1" > "$RELAY_DIR/dispatcher.tmp" && mv "$RELAY_DIR/dispatcher.tmp" "$RELAY_DIR/dispatcher"
}

trimmed_input() {
  LC_ALL=en_US.UTF-8 awk 'BEGIN { RS = "\001" } { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); printf "%s", $0 }'
}

relay_job() {
  workspace_id="$1"
  dispatcher="$(cat "$RELAY_DIR/dispatcher" 2>/dev/null)"
  [ -n "$dispatcher" ] && [ -f "$RELAY_DIR/envelope" ] || { echo "relay not configured: open the app once" >&2; exit 2; }
  workspace="$(herdr workspace get "$workspace_id" 2>&1)" || { echo "workspace not found: $workspace_id" >&2; exit 2; }
  label="$(printf '%s' "$workspace" | json_value result.workspace.label)" || { echo "workspace without label: $workspace_id" >&2; exit 2; }
  number="$(printf '%s' "$workspace" | json_value result.workspace.number)" || { echo "workspace without number: $workspace_id" >&2; exit 2; }
  [ "$number" != "1" ] || { echo "cannot relay to Home" >&2; exit 2; }
  request="$(trimmed_input)"
  [ -n "$request" ] || { echo "empty prompt" >&2; exit 2; }
  HERALDR_REQUEST="$request" perl -0pe 's/\{\{request\}\}/$ENV{HERALDR_REQUEST}/g' "$RELAY_DIR/envelope" \
    | /bin/bash "$dispatcher" enqueue --workspace "$workspace_id" --label "$label"
}

prune_attachments() {
  [ ! -d "$ATTACHMENTS_DIR" ] || find "$ATTACHMENTS_DIR" -type f -mmin +"$ATTACHMENT_RETENTION_MINUTES" -delete 2>/dev/null
  return 0
}

store_attachment() {
  case "$1" in jpg|png) ;; *) echo "invalid extension: $1" >&2; exit 2 ;; esac
  mkdir -p "$ATTACHMENTS_DIR" || { echo "attachments dir unavailable" >&2; exit 1; }
  prune_attachments
  attachment="$ATTACHMENTS_DIR/$(date -u +%Y%m%d%H%M%S)-$$-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n').$1"
  cat > "$attachment.tmp" || { rm -f "$attachment.tmp"; echo "attachment write failed" >&2; exit 1; }
  size="$(wc -c < "$attachment.tmp" | tr -d ' ')"
  if [ "$size" -eq 0 ] || [ "$size" -gt "$ATTACHMENT_MAX_BYTES" ]; then
    rm -f "$attachment.tmp"
    echo "invalid attachment size: $size" >&2
    exit 2
  fi
  mv "$attachment.tmp" "$attachment" || { rm -f "$attachment.tmp"; echo "attachment write failed" >&2; exit 1; }
  echo "$attachment"
}

acquire_lock() {
  lock="$LOCKS_DIR/$1"
  mkdir -p "$LOCKS_DIR"
  if mkdir "$lock" 2>/dev/null; then
    echo $$ > "$lock/pid"
    return 0
  fi
  holder="$(cat "$lock/pid" 2>/dev/null)"
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
    return 1
  fi
  rm -rf "$lock"
  mkdir "$lock" 2>/dev/null || return 1
  echo $$ > "$lock/pid"
}

release_lock() {
  rm -rf "${LOCKS_DIR:?}/$1"
}

install_notify_plugin() {
  mkdir -p "$PLUGIN_DIR"
  cat > "$PLUGIN_DIR/notify-hook.mjs.tmp" || return 1
  if [ ! -s "$PLUGIN_DIR/notify-hook.mjs.tmp" ]; then
    rm -f "$PLUGIN_DIR/notify-hook.mjs.tmp"
    echo "empty hook" >&2
    exit 2
  fi
  mv "$PLUGIN_DIR/notify-hook.mjs.tmp" "$PLUGIN_DIR/notify-hook.mjs"
  cat > "$PLUGIN_DIR/herdr-plugin.toml" <<'MANIFEST'
id = "heraldr"
name = "Heraldr"
version = "0.1.0"
min_herdr_version = "0.9.3"
description = "Heraldr push when a -main agent is waiting for an answer"
platforms = ["macos"]

[[events]]
on = "pane.agent_status_changed"
command = ["node", "notify-hook.mjs"]
MANIFEST
  herdr plugin list 2>/dev/null | grep -q '^- heraldr ' && return 0
  linked="$(herdr plugin link "$PLUGIN_DIR" 2>&1)" || { echo "plugin link: $linked" >&2; return 1; }
}

install_answered_hook() {
  mkdir -p "$(dirname "$ANSWERED_HOOK_PATH")" || return 1
  {
    echo '#!/bin/sh'
    echo "HERALDR_STATE_DIR=$(shell_quoted "$STATE_DIR") exec node $(shell_quoted "$PLUGIN_DIR/notify-hook.mjs") answer \"\$1\""
  } > "$ANSWERED_HOOK_PATH.tmp" && chmod 755 "$ANSWERED_HOOK_PATH.tmp" && mv "$ANSWERED_HOOK_PATH.tmp" "$ANSWERED_HOOK_PATH"
}

register_push_device() {
  printf '%s' "$1" | grep -Eq '^[0-9a-f]{64,200}$' || { echo "invalid token" >&2; exit 2; }
  case "$2" in sandbox|production) ;; *) echo "invalid environment: $2" >&2; exit 2 ;; esac
  printf '%s' "$3" | grep -Eq '^[A-Za-z0-9.-]+$' || { echo "invalid topic: $3" >&2; exit 2; }
  printf '%s' "$4" | grep -Eq '^[A-Z0-9]{10}$' || { echo "invalid team id: $4" >&2; exit 2; }
  install_notify_plugin || exit 1
  install_answered_hook || exit 1
  mkdir -p "$STATE_DIR"
  printf '{"token":"%s","env":"%s","topic":"%s","team":"%s"}\n' "$1" "$2" "$3" "$4" > "$PUSH_DEVICE_PATH.tmp"
  mv "$PUSH_DEVICE_PATH.tmp" "$PUSH_DEVICE_PATH"
}

reply_to_question() {
  install_notify_plugin || exit 1
  node "$PLUGIN_DIR/notify-hook.mjs" reply "$1" "$2" "$3"
}

print_lexicon() {
  [ ! -f "$LEXICON_PATH" ] || cat "$LEXICON_PATH"
}

store_lexicon() {
  mkdir -p "$(dirname "$LEXICON_PATH")"
  temporary="$LEXICON_PATH.$$"
  cat > "$temporary"
  if ! plutil -type version -expect integer "$temporary" > /dev/null 2>&1; then
    rm -f "$temporary"
    echo "unreadable lexicon" >&2
    exit 2
  fi
  mv "$temporary" "$LEXICON_PATH" || { rm -f "$temporary"; exit 1; }
}

reject_journal() {
  rm -f "$incoming" "$entry" "$fresh"
  release_lock "$JOURNAL_LOCK"
  echo "unreadable journal" >&2
  exit 2
}

fail_journal() {
  rm -f "$incoming" "$entry" "$fresh"
  release_lock "$JOURNAL_LOCK"
  exit 1
}

append_journal() {
  mkdir -p "$(dirname "$JOURNAL_PATH")"
  incoming="$JOURNAL_PATH.in.$$"
  entry="$JOURNAL_PATH.entry.$$"
  fresh="$JOURNAL_PATH.new.$$"
  cat > "$incoming"
  attempts=0
  until acquire_lock "$JOURNAL_LOCK"; do
    attempts=$((attempts + 1))
    [ $attempts -lt 50 ] || { rm -f "$incoming"; echo "journal busy" >&2; exit 1; }
    sleep 0.2
  done
  [ -s "$incoming" ] || reject_journal
  { touch "$JOURNAL_PATH" && : > "$fresh"; } || fail_journal
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "{"*) ;; *) reject_journal ;; esac
    printf '%s' "$line" > "$entry" || fail_journal
    plutil -type version -expect integer "$entry" > /dev/null 2>&1 || reject_journal
    id="$(plutil -extract id raw -expect string -o - "$entry" 2>/dev/null)"
    case "$id" in "" | *[!A-Za-z0-9-]*) reject_journal ;; esac
    [ ${#id} -le 64 ] || reject_journal
    grep -Eq "\"id\" *: *\"$id\"" "$JOURNAL_PATH" "$fresh"
    case $? in
      0) ;;
      1) printf '%s\n' "$line" >> "$fresh" || fail_journal ;;
      *) fail_journal ;;
    esac
  done < "$incoming"
  if [ -s "$JOURNAL_PATH" ] && [ "$(tail -c 1 "$JOURNAL_PATH" | od -An -c | tr -d ' ')" != '\n' ]; then
    printf '\n' >> "$JOURNAL_PATH" || fail_journal
  fi
  cat "$fresh" >> "$JOURNAL_PATH" || fail_journal
  rm -f "$incoming" "$entry" "$fresh"
  release_lock "$JOURNAL_LOCK"
}

[ $# -ge 1 ] || fail_usage
command="$1"
shift
case "$command" in
  install) install_file "$SCRIPT_PATH"; prune_attachments ;;
  install-dispatch) [ $# -eq 0 ] || fail_usage; install_file "$DISPATCH_COPY_PATH" ;;
  configure-relay) [ $# -eq 1 ] || fail_usage; configure_relay "$1" ;;
  relay) [ $# -eq 1 ] || fail_usage; relay_job "$1" ;;
  attach) [ $# -eq 1 ] || fail_usage; store_attachment "$1" ;;
  register-push) [ $# -eq 4 ] || fail_usage; register_push_device "$@" ;;
  reply) [ $# -eq 3 ] || fail_usage; reply_to_question "$@" ;;
  lexicon-get) [ $# -eq 0 ] || fail_usage; print_lexicon ;;
  lexicon-put) [ $# -eq 0 ] || fail_usage; store_lexicon ;;
  journal-append) [ $# -eq 0 ] || fail_usage; append_journal ;;
  *) fail_usage ;;
esac
