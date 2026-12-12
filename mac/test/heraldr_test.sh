#!/bin/bash
set -u

here="$(cd "$(dirname "$0")" && pwd)"
heraldr="$here/../heraldr.sh"
copy="$here/../herdr-dispatch"
failures=0
ORIGINAL_PATH="$PATH"

setup_world() {
  sandbox="$(mktemp -d)"
  export HOME="$sandbox/home"
  export FAKE_HERDR_WORLD="$sandbox/world"
  export HERALDR_STATE_DIR="$sandbox/state"
  export HERALDR_CONFIG_DIR="$sandbox/config"
  export HERDR_DISPATCH_STATE_DIR="$sandbox/queue"
  export HERDR_DISPATCH_SETTLE_SECONDS=0.1
  export HERDR_DISPATCH_START_TIMEOUT_MS=500
  mkdir -p "$HOME" "$sandbox/bin" "$FAKE_HERDR_WORLD/agents"
  ln -s "$here/fake-herdr" "$sandbox/bin/herdr"
  export PATH="$sandbox/bin:$ORIGINAL_PATH"
  /bin/sh "$heraldr" install < "$heraldr"
  /bin/sh "$HERALDR_STATE_DIR/heraldr.sh" install-dispatch < "$copy"
  printf 'Standard instructions for {{request}}, answer with {{job_id}}.' \
    | /bin/sh "$HERALDR_STATE_DIR/heraldr.sh" configure-relay "$HERALDR_STATE_DIR/herdr-dispatch"
}

teardown_world() {
  pkill -f "$HERALDR_STATE_DIR/herdr-dispatch" 2>/dev/null
  pkill -f "$sandbox/bin/herdr" 2>/dev/null
  rm -rf "$sandbox"
}

heraldr() {
  /bin/sh "$HERALDR_STATE_DIR/heraldr.sh" "$@"
}

queue_status() {
  /bin/bash "$HERALDR_STATE_DIR/herdr-dispatch" status
}

add_workspace() {
  mkdir -p "$FAKE_HERDR_WORLD/workspaces"
  printf '%s\t%s' "$2" "$3" > "$FAKE_HERDR_WORLD/workspaces/$1"
}

relay() {
  printf '%s' "$2" | heraldr relay "$1" > /dev/null 2>&1
}

add_agent() {
  mkdir -p "$FAKE_HERDR_WORLD/agents/$1"
  echo "$2" > "$FAKE_HERDR_WORLD/agents/$1/workspace_id"
  echo "$2:p1" > "$FAKE_HERDR_WORLD/agents/$1/pane_id"
  echo "$3" > "$FAKE_HERDR_WORLD/agents/$1/status"
  echo session-initial > "$FAKE_HERDR_WORLD/agents/$1/session"
}

prompts_of() {
  cat "$FAKE_HERDR_WORLD/agents/$1/prompts" 2>/dev/null
}

job_states() {
  queue_status | cut -f4 | tr '\n' ' '
}

wait_until() {
  deadline=$((SECONDS + $1))
  shift
  while [ $SECONDS -lt $deadline ]; do
    eval "$*" && return 0
    sleep 0.3
  done
  return 1
}

check() {
  if [ "$2" = "$3" ]; then
    echo "  ok: $1"
  else
    echo "  FAIL: $1"
    echo "    expected: $(printf '%q' "$3")"
    echo "    actual:   $(printf '%q' "$2")"
    failures=$((failures + 1))
  fi
}

echo "the iPhone registers its token and installs the notification hook"
setup_world
token="$(printf 'ab%.0s' $(seq 32))"
echo "// hook" | heraldr register-push "$token" sandbox com.example.heraldr.dev ABCDE12345
echo "// hook v2" | heraldr register-push "$token" sandbox com.example.heraldr.dev ABCDE12345
check "the token, the APNs environment, the topic and the team are kept" "$(cat "$HERALDR_STATE_DIR/push-device.json")" "{\"token\":\"$token\",\"env\":\"sandbox\",\"topic\":\"com.example.heraldr.dev\",\"team\":\"ABCDE12345\"}"
check "the hook is always the version sent by the app" "$(cat "$HERALDR_STATE_DIR/plugin/notify-hook.mjs")" "// hook v2"
check "the herdr plugin is linked only once" "$(cat "$FAKE_HERDR_WORLD/plugin_links")" "plugin link $HERALDR_STATE_DIR/plugin"
check "herdr-dispatch runs the hook of the app once an answer is handed in" "$([ -x "$HERDR_DISPATCH_STATE_DIR/hooks/answered" ] && grep -c "notify-hook.mjs' answer" "$HERDR_DISPATCH_STATE_DIR/hooks/answered")" "1"
check "a malformed token is refused" "$(echo x | heraldr register-push 'abc;rm' sandbox t ABCDE12345 2>&1; echo $?)" "invalid token
2"
teardown_world

echo "Home relays a request to the -main of the project workspace, wrapped as the app wraps a send"
setup_world
add_workspace w5 5 'Naïve search'
add_agent naive-search-main w5 idle
relay w5 "
  Add a subtitle
"
check "the relayed send goes out" "$(wait_until 15 '[ "$(job_states)" = "sent " ]' && echo sent)" "sent"
check "it gets /clear then the request without its surrounding blanks, in the instructions of the app, with its own job id" "$(prompts_of naive-search-main)" "idle|/clear
idle|Standard instructions for Add a subtitle, answer with $(queue_status | cut -f1)."
check "the send shows up in the project workspace" "$(queue_status | cut -f2,3)" "w5	naive-search-main"
teardown_world

echo "a relay to Home, to an unknown workspace, or before the app configured it, is refused"
setup_world
add_workspace w1 1 'Home'
relay w1 "Loop"
check "relay to Home, workspace 1, refused" "$?" "2"
relay w404 "Lost"
check "relay to an unknown workspace refused" "$?" "2"
add_workspace w7 '' 'Unnumbered'
relay w7 "Maybe Home"
check "relay to a workspace whose number cannot be read refused" "$?" "2"
add_workspace w5 5 'Naïve search'
rm -rf "$HERALDR_STATE_DIR/relay"
check "relay never configured by the app refused" "$(printf 'x' | heraldr relay w5 2>&1; echo "code $?")" "relay not configured: open the app once
code 2"
check "no send created" "$(job_states)" ""
teardown_world

echo "Home relays to the same agent the app would target for this workspace"
setup_world
number=2
while IFS="$(printf '\t')" read -r label agent; do
  add_workspace "w$number" "$number" "$label"
  relay "w$number" "Request"
  check "$label → $agent" "$(queue_status | awk -F '\t' -v w="w$number" '$2 == w { print $3 }')" "$agent"
  number=$((number + 1))
done < "$here/agent-names.tsv"
teardown_world

echo "a screenshot sent by the iPhone is kept on the Mac, readable by its path"
setup_world
printf 'fake jpeg' > "$sandbox/capture.jpg"
path="$(heraldr attach jpg < "$sandbox/capture.jpg")"
check "the returned path is absolute, under the state folder, with the extension" "$(printf '%s' "$path" | grep -Ec "^$HERALDR_STATE_DIR/attachments/[^/]+\.jpg$")" "1"
check "the file is the received image, intact" "$(cat "$path")" "fake jpeg"
check "an empty image or an unknown extension are refused" "$(heraldr attach jpg < /dev/null 2>&1; echo $?)|$(echo x | heraldr attach 'sh;rm' 2>&1; echo $?)" "invalid attachment size: 0
2|invalid extension: sh;rm
2"
teardown_world

echo "a screenshot the Mac could not write is never announced as stored"
setup_world
mkdir -p "$HERALDR_STATE_DIR/attachments"
chmod 500 "$HERALDR_STATE_DIR/attachments"
output="$(echo image | heraldr attach jpg 2>/dev/null)"
status=$?
chmod 700 "$HERALDR_STATE_DIR/attachments"
check "failure reported to the app, without path" "$status|$output" "1|"
teardown_world

echo "a screenshot stays available for a week, for a waiting send or a session started by /start"
setup_world
recent="$(echo recent | heraldr attach png)"
old="$(echo old | heraldr attach png)"
touch -t "$(date -v-6d +%Y%m%d%H%M)" "$recent"
touch -t "$(date -v-8d +%Y%m%d%H%M)" "$old"
heraldr install < "$heraldr"
check "the six-day screenshot is kept, the eight-day one deleted" "$([ -f "$recent" ] && echo kept)|$([ -f "$old" ] && echo kept)" "kept|"
teardown_world

echo "the iPhone lexicon is backed up on the Mac and read back as is"
setup_world
lexicon() {
  heraldr "lexicon-$1"
}
check "without backup, nothing is read and it is not an error" "$(lexicon get; echo "code $?")" "code 0"
cat > "$sandbox/lexicon.json" <<'JSON'
{
  "terms" : [
    {
      "source" : "typed",
      "text" : "Acme",
      "updatedAt" : "2026-10-12T09:00:00Z",
      "variants" : [
        { "count" : 2, "heard" : "ack me", "source" : "learned", "updatedAt" : "2026-10-12T09:00:00Z" }
      ]
    }
  ],
  "version" : 1
}
JSON
lexicon put < "$sandbox/lexicon.json"
check "the write succeeds" "$?" "0"
lexicon get > "$sandbox/read-back.json"
check "read back byte for byte" "$(cmp -s "$sandbox/lexicon.json" "$sandbox/read-back.json" && echo identical)" "identical"
check "stored in ~/.config/heraldr" "$(cmp -s "$sandbox/lexicon.json" "$HERALDR_CONFIG_DIR/lexique.json" && echo identical)" "identical"
printf '{"version":1,"terms":[]}' | lexicon put
check "a new backup overwrites the previous one" "$(lexicon get)" '{"version":1,"terms":[]}'
check "a truncated upload is refused" "$(printf '{"version":1,"ter' | lexicon put 2>&1; echo "code $?")" "unreadable lexicon
code 2"
check "a version that is not an integer is refused" "$(printf '{"version":"1","terms":[]}' | lexicon put 2>&1; echo "code $?")" "unreadable lexicon
code 2"
check "an empty upload is refused" "$(lexicon put < /dev/null 2>&1; echo "code $?")" "unreadable lexicon
code 2"
check "the previous backup stays intact, without temporary file" "$(lexicon get; ls "$HERALDR_CONFIG_DIR")" '{"version":1,"terms":[]}lexique.json'
teardown_world

echo "the dictation journal is appended on the Mac, without duplicate or damaged entry"
setup_world
journal_append() {
  heraldr journal-append
}
journal="$HERALDR_CONFIG_DIR/journal-dictees.jsonl"
first='{"id":"A1","salves":[{"edited":"Run Acme.","proposed":"Run Acme.","raw":"run ack me"}],"sent":"Run Acme.","version":1}'
second='{"id":"B2","salves":[],"sent":"Open the PR.","version":1}'
check "without journal, the first upload creates it" "$(printf '%s\n' "$first" | journal_append; echo "code $?"; cat "$journal")" "code 0
$first"
check "a next upload is appended at the end, an entry already received is not duplicated" "$(printf '%s\n%s\n' "$first" "$second" | journal_append; echo "code $?"; cat "$journal")" "code 0
$first
$second"
check "a truncated entry refuses the whole upload" "$(printf '%s\n{"id":"C3","version":1,"se\n' '{"id":"D4","version":1}' | journal_append 2>&1; echo "code $?")" "unreadable journal
code 2"
check "an entry without an integer version is refused" "$(printf '{"id":"C3","version":"1"}\n' | journal_append 2>&1; echo "code $?")" "unreadable journal
code 2"
check "an entry without a readable id is refused" "$(printf '{"id":"a b","version":1}\n' | journal_append 2>&1; echo "code $?")" "unreadable journal
code 2"
check "an empty upload is refused" "$(journal_append < /dev/null 2>&1; echo "code $?")" "unreadable journal
code 2"
check "an entry whose id holds a line break is refused" "$(printf '{"id":"A1\\n.*","version":1}\n' | journal_append 2>&1; echo "code $?")" "unreadable journal
code 2"
check "an entry that is not JSON is refused" "$(printf '<plist version="1.0"><dict><key>version</key><integer>1</integer><key>id</key><string>X1</string></dict></plist>\n' | journal_append 2>&1; echo "code $?")" "unreadable journal
code 2"
check "the journal stays intact, without temporary file" "$(cat "$journal"; ls "$HERALDR_CONFIG_DIR")" "$first
$second
journal-dictees.jsonl"
printf '%s' "$first" > "$journal"
printf '%s\n' "$second" | journal_append
check "a journal without final line break stays one line per entry" "$(cat "$journal")" "$first
$second"
rm "$journal"
for n in 1 2 3 4 5 6 7 8; do
  printf '{"id":"P%s","version":1}\n' "$n" | journal_append &
done
wait
check "simultaneous appends keep every entry" "$(sort "$journal" | tr -d '\n')" '{"id":"P1","version":1}{"id":"P2","version":1}{"id":"P3","version":1}{"id":"P4","version":1}{"id":"P5","version":1}{"id":"P6","version":1}{"id":"P7","version":1}{"id":"P8","version":1}'
teardown_world

if [ $failures -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all cases pass"
