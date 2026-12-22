# Architecture

## Overview

```text
iPhone ──SSH (LAN or Tailscale)──> Mac sshd
                                    ├─ direct-streamlocal → herdr.sock (JSON API)
                                    ├─ exec → herdr-dispatch (shared queue, detached runner)
                                    └─ exec → heraldr.sh (relay, attach, push, lexicon, journal)
```

No daemon and no extra port on the Mac. Same approach as Heeler
(Heeler ADR 0011: libssh2 `direct-streamlocal`).

## Mac side

Prerequisites already in place:

- Remote Login (sshd) on, port 22
- Tailscale SSH off (`RunSSH: false`), required because Heeler pairing
  relies on an OpenSSH forced `command=`
- `heeler` plugin installed and enabled
- herdr 0.9.3

Nothing else to install for the MVP. Notifications (V2) add one
prerequisite:

- Node in herdr's PATH (already required by the Heeler plugin)
- the team's APNs `.p8` key, copied as Apple downloads it to
  `~/.config/heraldr/AuthKey_<KEYID>.p8` (mode 600): the key id comes
  from the file name. One APNs key covers every app of the team, so
  the key of another app of the same team works

The rest comes from the app: bundle id (`<bundle id>`), team, APNs
environment (sandbox in Debug, production otherwise) and the herdr
plugin itself.

## Pairing

Reuses the Heeler plugin's `HERDR-PAIR:1` format as is
(`plugin/README.md`, section "Pairing Code envelope (v1)", test vectors
in `plugin/test-vectors/pairing-code-v1.json`):

1. on the Mac: `herdr plugin action invoke heeler.pair`, popup with a QR
2. the QR holds `HERDR-PAIR:1:<base64url(JSON)>`: `addrs`, `port`,
   `user`, `fp` (SHA256 fingerprint of the host key, pinned), `seed`
   (bootstrap Ed25519 key, single use, 2 min), `exp`
3. the app generates its Ed25519 Device Key (private part in the
   Keychain), connects with the bootstrap key, writes its public key on
   stdin
4. response `HERDR-ENROLL:OK:<fp>`, the bootstrap key is removed
5. the app remembers the address that answered, and tries the others
   on failure (LAN then Tailscale)

Heeler's test vectors become tests of the app-side parser (a consumed
public contract).

## SSH on iOS

`HeelerSSH` package (libssh2 + OpenSSL, Apache-2.0). It lives in a
subfolder of the Heeler repository (`Packages/HeelerSSH`, 20 MB
xcframework binaries): SPM cannot reference it directly. Heeler is
added as a git submodule `Vendor/Heeler`, pinned to a commit, and
XcodeGen declares the local package
`Vendor/Heeler/Packages/HeelerSSH`. Used for:

- `direct-streamlocal` to `herdr.sock`: herdr API JSON requests
  (reads: `workspace.list`, `tab.list`, `agent.list`)
- `exec`: running the dispatch script

Socket path: `~/.config/herdr/herdr.sock` (to be confirmed through the
default herdr session).

Both go through the `MacTransport` protocol (`Mac/`): `run` (exec of a
command, app-owned `CommandResult` with exit code and outputs) and
`exchangeWithHerdr` (one JSON request on `herdr.sock`). `MacLink`, the
SSH actor that holds the connection and dials it when there is none,
is its only real implementation: it turns the SSH errors of a dead
connection (`channelFailed`, `connectionInvalidated`,
`connectionFailed`, `unexpectedEOF`) into `MacLinkError.connectionLost`
and forgets that connection, only if it is still the cached one. Once
disconnected ("Forget this Mac"), a `MacLink` is closed for good: a
dial that ends afterwards is closed and remembers no address.
`AppModel` wraps the link in `RedialingTransport`, which on
`connectionLost` runs the command once more on a new connection,
unless the caller marked it `replayable: false` (`enqueue`,
`enqueue-pane`), so the fake Mac (a double of `MacLink`) goes through
the same redial.
`Dispatcher` and `HerdrClient` only know the protocol, and nothing
outside `Mac/` and `Pairing/` imports HeelerSSH.
`AppModel` receives an `AppEnvironment`: UserDefaults (history, paired
Mac), the lexicon file, the transport factory for a paired Mac
(`MacLink` and the Keychain key for real), pairing, the notification
authorization request and opening a link. It is the seam for the
`AppModel` tests and for the QA fake Mac (see *Fake Mac*).

## Dispatch

The send queue is `herdr-dispatch`, maintained in dotfiles
(`bin/herdr-dispatch`, contract in `docs/herdr-dispatch.md` there) and
used by every sender of the Mac: ags jobs, ci-dispatch, herdr-mains
and the app. One queue and one lock per agent, one state folder
(`~/.local/state/herdr-dispatch`): a send from the iPhone and a job of
the Mac never reach the same `-main` at the same time. Its internals
(resolving the `-main`, starting it with `dclaude` in the first tab,
Ctrl+C, `/clear`, the name given back after `/clear`, the wait for
herdr to see Claude working, ordering, purges) are documented and
tested there (bats); the app only relies on the protocol of §8.2 of
the spec.

```text
app ──exec command -v herdr-dispatch; version──> Mac (once per connection)
    ├─ same protocol, version >= copy: /bin/bash <Mac path> …
    └─ otherwise: heraldr.sh install-dispatch < copy, /bin/bash ~/.local/state/heraldr/herdr-dispatch …
app ──exec heraldr.sh configure-relay <path> < standard instructions with {{request}}
```

The app embeds a copy (`mac/herdr-dispatch`), synced from dotfiles by
`bin/vendor-dispatch <commit>`, which records the version output, the
commit and the sha256 in `mac/herdr-dispatch.version`; `bin/lint`
checks offline that the copy is the declared one. The app parses that
manifest for the version of its copy. `QueueResolver` (one per paired
Mac, renewed at each `attach`) runs the choice on the first command
that needs the queue and keeps it until the app reconnects to another
Mac or relaunches; commands asking at the same time share the choice
in flight; a failed choice is not kept, and a queue command answered
with code 127 (script gone) drops it. The Mac's path must be absolute
(`command -v` gives a bare name for a shell function), and the
variable holding it is not `path`, which zsh, the login shell of the
SSH exec, ties to `PATH`. Each `enqueue` follows a `heraldr.sh install`,
replayable: a connection gone stale while composing is redialed there,
never on the `enqueue`, which may have queued the request. The SSH exec runs the
user's login shell non interactively, so `command -v` sees the PATH of
`~/.zshenv` (`~/dotfiles/bin` there).

`Dispatcher` sends with the chosen script: `enqueue --workspace <id>
--label <label>` (the app always gives the label, no round trip to
herdr), `--pane <pane_id> [--keep-context]` for a tab, both with
`--bytes <size of the prompt>` since `sshd` closes the input of a cut
connection as if the prompt were complete, `--start` for
"Start Claude", `status` at each refresh, `read-answer`. The answer
command quoted in the instructions (`PromptEnvelope`) is the same
script, so Claude answers through the queue that holds its job.

`DispatchJob.parse` keeps only the jobs to a `-main` or to a pane
(`:` in `agent`): a `--new-tab` job of the Mac targets a Claude named
after its tab, which the app does not show.

`heraldr.sh` (`mac/heraldr.sh`, POSIX sh) holds what is the app's own:
it is written on stdin to `~/.local/state/heraldr/heraldr.sh` before
the commands that need it (always the version of the installed app).

`relay <workspace_id>` lets the Home `-main` forward a request to the
project it targets. It cannot go straight to `herdr-dispatch enqueue`:
the standard instructions it needs hold `{{job_id}}`, which
`herdr-dispatch` would replace with the id of the Home job if they
travelled inside the Home prompt. So the app writes them once per
choice with `configure-relay`, `{{request}}` in place of the text, and
`relay` reads the label with `herdr workspace get`, refuses Home
(workspace number 1), replaces `{{request}}` (`perl`, the text taken
from the environment, never interpreted) and pipes the result to
`herdr-dispatch enqueue --workspace <id> --label <label>`. The
standard instructions thus exist only in `PromptEnvelope.swift`; the
slug and the `-main` rule exist in `AgentName.swift` and in
`herdr-dispatch`, checked by the shared vectors
`mac/test/agent-names.tsv` (app tests and `heraldr_test.sh`, which
relays each label through the copy).

`attach <jpg|png>` receives a screenshot attached to a request: the
image arrives raw on stdin, is written to
`~/.local/state/heraldr/attachments/<timestamp>-<id>.<ext>` (through a
renamed `.tmp`) and the script answers with its absolute path. The app
runs one `attach` per image before the `enqueue`, then cites the paths
in the request: Claude Code reads an image by its path with Read,
there is neither SFTP nor attachment on the herdr side. Images are not
tied to the job: each `attach` deletes those older than a week, enough
for a send left in the queue or a session started later by /start.

## Dictation lexicon backup

```text
iPhone (dictation-lexicon.json) ──exec heraldr.sh lexicon-put──> ~/.config/heraldr/lexique.json
                                <──exec heraldr.sh lexicon-get── (after pairing, empty lexicon)
```

`LexiconKeeper` (`Voice` module) holds the lexicon for the whole app:
`AppModel.lexicon` reads and modifies it, the preview and Settings go
through it. Each change is written to the local file and raises
`lexicon-backup-needed` (UserDefaults); `sync` writes the whole
lexicon to the Mac and only lowers the flag if nothing changed during
the write. `AppModel` runs `sync` 2 s after a change and after each
successful refresh, on the already open `MacLink`, through
`Dispatcher.lexiconMirror` (`install` then `lexicon-get` or
`lexicon-put`).

`pair` calls `paired()`: empty lexicon, `lexicon-restore-pending` is
raised and `sync` reads the Mac before any write; otherwise the next
`sync` overwrites the Mac, unless a restore is already pending. The flag survives a relaunch, so that a
failed read never lets a write overwrite the backup; a backup that does
not decode keeps the flag raised too. `LexiconMirror`
(two closures) is the test seam, the tests simulate the Mac without
SSH.

## Dictation journal

```text
ComposeView.send ──record──> dictation-journal.jsonl (pending, iPhone)
                                 │ exec heraldr.sh journal-append
                                 v
                  ~/.config/heraldr/journal-dictees.jsonl (Mac, append only)
```

`TranscriptCleaner.clean` returns, with the burst, a `CleaningTrace`:
text after the first replacement, replacements made by
`DictationLexicon.replacements(in:)` before and after the model, hints
given and whether they were followed, judged on the model's answer
before the second replacement (the only moment it exists).
`DictatedText` keeps the bursts and their revisions; on a successful
send, `AppModel.recordDictation` turns them into a
`DictationJournalEntry` (nothing for Write or Paste) that
`DictationJournal` appends to its pending file, then uploads.
`upload` pushes all pending lines in a single `journal-append` and
only removes those sent, a line added during the upload staying for
the next one; it runs again on every successful refresh.
`DictationJournalMirror` (one closure) is the test seam. A cut after
the write on the Mac resends the entry: `heraldr.sh` ignores it
thanks to its `id`.

Reading the numbers: the journal is meant to be analyzed by a Claude
on the Mac, one line per send, ignoring versions above 1 and
deduplicating by `id` to be safe. For each burst, the comparison that
matters is `previewed` → `edited`, word by word like the learning
(case, accents and punctuation at word edges ignored):

- share of retouched words: words of `previewed` changed over its
  word count, per week; should go down if the lexicon helps
- undone replacement: a term of `replacements` found fewer times in
  `edited` than in `previewed`, or replaced by the heard form; to
  report per heard → term pair to spot false positives, notably
  two-word variants learned with a neighboring word
- followed hint: `applied` of `hints`; a hint followed then undone in
  `edited` is a model false positive
- the model output before the second replacement is not kept:
  comparing `proposed` with `replaced` shows the cleanup and the
  second replacement together

## Notifications

```text
herdr ──pane.agent_status_changed──> heraldr plugin (node notify-hook.mjs)
                                      └─ HTTP/2 + JWT ES256 → APNs → iPhone
```

Registration: on the first successful refresh of each launch, the app
(authorization granted) runs an SSH exec
`heraldr.sh register-push <token> <sandbox|production> <topic>
<team_id>`, with `mac/notify-hook.mjs` on stdin. The script:

1. writes the hook and a `herdr-plugin.toml` manifest to
   `~/.local/state/heraldr/plugin/` (always the app's version)
2. links it once with `herdr plugin link`, if it is not already in
   `herdr plugin list`
3. remembers the device in `~/.local/state/heraldr/push-device.json`
   (a single iPhone)
4. writes the `answered` hook of `herdr-dispatch`
   (`~/.local/state/herdr-dispatch/hooks/answered`), a two-line
   script that runs `node plugin/notify-hook.mjs answer <job_id>`

The hook, a short process per state change started by herdr:

1. `blocked`: 3 s debounce between two `herdr agent get <pane>`. No
   longer `blocked`: nothing to notify. `state_change_seq` changed in
   between: Claude resumed and asked something else, the debounce
   starts again for that question. Without that number, a question
   asked during the debounce of the previous one is notified at the
   end of that debounce
2. any other state rearms the pane: its markers
   (`~/.local/state/heraldr/notified/<pane>.<state_change_seq>`) are
   cleared if herdr says 3 s later that it is not `blocked`. A marker
   without a number, left by an older hook or written when herdr gives
   no `state_change_seq`, is cleared at once: nothing else tells the
   next question from the one notified
3. ignores any agent whose name does not end with `-main`
4. session URL: `~/.claude/sessions/*.json` whose `sessionId` is
   `agent_session.value`, `https://claude.ai/code/<bridgeSessionId>`
5. question: read from the screen (`herdr pane read <pane> --source
   recent-unwrapped`). AskUserQuestion: the lines between the last `─`
   rule and the last option `1.`, once a tab header (`☐`, `☒`, `✔`)
   is found there, without their `│` prefix; the options follow, a
   preview box (`┌`, `│`, `└`) on their right. Otherwise the
   permission request title (`Bash command`: description before the
   first `╌` rule) or the `Do you want to …` line (file edited,
   overwritten or created), then the last `⏺` message without a tool
   result (`⎿`). Not the transcript: Claude Code only writes the
   pending `tool_use` there once answered, the last readable
   `tool_use` is the one of the tool already run before. The screens
   of `mac/test/screens/` are real Claude Code renderings
6. ES256 JWT signed with the `.p8`, POST `/3/device/<token>` on
   `api.sandbox.push.apple.com` or `api.push.apple.com`,
   `apns-collapse-id` = agent name
7. the marker is created before the POST, atomically: one marker per
   pane and `state_change_seq`, so of several hooks awake for the same
   question only one notifies, and a new question never meets the
   marker of the previous one. It is removed when the notification did
   not go out. 410 or `BadDeviceToken`: the device is forgotten until
   the app's next launch. Errors go to stderr, readable with
   `herdr plugin log list --plugin heraldr`

Payload: `aps.alert` (title = workspace label, subtitle =
`terminal_title_stripped` of `herdr agent get`, the session topic
Claude Code sets as terminal title, body = question), `workspace_id`,
`agent`, `session_url`. On tap, the app targets the workspace, opens
`session_url` with `universalLinksOnly`, and shows an "Open in Claude"
card if opening fails or the URL is missing.

### Answering from the notification

```text
hook ── options, question_id, pane_id, mutable-content ──> APNs
iPhone: service extension → category with one action per option
action ──SSH──> heraldr.sh reply <pane> <question_id> <n>
                └─ node plugin/notify-hook.mjs reply → herdr pane send-text
```

- `question_id`: first 16 hex characters of the SHA-256 of the
  agent's `state_change_seq` (herdr), the tab header, the question
  lines and the option labels, never the cursor position.
  `state_change_seq` stays the same while the agent stays `blocked`,
  keystrokes included, and changes when it resumes then blocks again:
  the same question asked again later gets another id, and a stale
  notification never answers it. Within one AskUserQuestion, Claude
  Code requires distinct question texts
- `reply` reads the screen again just before typing: the pane must be
  a `-main` still `blocked` with the same `question_id`, otherwise
  nothing is typed (code 3). The tiny window between this reading and
  the keystroke is accepted
- a plain question takes the digit and moves on by itself; a question
  whose options show a preview only highlights it, so `reply` checks
  the highlight is on the option then sends `Enter`. The rendering
  decides, never a wait: an Enter sent after a digit that already
  answered would answer the next question
- the agent stays `blocked` when an AskUserQuestion has several
  questions, so herdr fires no event: `reply` notifies the next
  question itself, `apns-collapse-id` replacing the previous one. Once
  `state_change_seq` changed, herdr fired an event and the hook
  notifies instead of `reply`
- `reply` reinstalls the hook it receives on its standard input, as
  `register-push` does: an older hook on the Mac would not know
  `reply` and would exit 0 without typing anything

### Answers

```text
Claude -main ──herdr-dispatch answer <job_id>──> jobs/<job_id>/answer
                └─ hooks/answered <job_id> → node plugin/notify-hook.mjs answer → APNs → iPhone
iPhone ──SSH herdr-dispatch read-answer <job_id>──> full answer (tap or refresh)
```

`herdr-dispatch` replaces `{{job_id}}` in the prompt with the job id:
the instructions thus give Claude the exact command to answer. Once
the answer is written, it runs its `answered` hook with the job folder
in `HERDR_DISPATCH_JOB_DIR`; the Heraldr hook reads `agent`,
`workspace_id`, `label` and the first line of `answer` there, and
posts with `apns-collapse-id` = job id; same dead-token handling. A
failed hook keeps the answer. `status` has the `answered` column: the
app fetches through `read-answer` any answer to a send it follows and
does not have yet, whether the notification was missed or not. An
answered `sent` job escapes the one-hour purge and goes seven days
after its answer.

## Fake Mac

In Debug only (`ios/Heraldr/Debug/`, under `#if DEBUG`), a double of
the SSH + Mac boundary replaces `MacLink`: `FakeMac`, an actor
conforming to `MacTransport`, plays a scenario described as data
(`FakeMacScenario`, Codable): workspaces, tabs, agents and their
states, `queued`/`sent`/`failed` jobs, answers, starting history and
lexicon, failures per command (`enqueue`, `attach`, `tab.list`…) or
unreachable Mac. It interprets the commands `Dispatcher` sends to
`herdr-dispatch` (`version` through `command -v`, `enqueue` and its
`--pane`, `--keep-context`, `--bytes`, `--start`, `status`, `read-answer`) and to
`heraldr.sh` (`install-dispatch`, `configure-relay`, `attach`,
`reply`, `lexicon-get|put`), and answers herdr requests in the real
shape, extra fields included. Without `macDispatchVersion` in the
scenario, the Mac has no `herdr-dispatch` and the app installs its
copy. Its `enqueue` resolves the
workspace's `-main` with the same rule as the script, and like it
refuses several `-main` none of which is `<slug>-main`. A send goes
`sent` to a ready agent (which then becomes `working`), `queued` to a
busy or already queued agent, `failed` to an agent of another
workspace or a pane with no Claude, like `herdr-dispatch`.

The app turns it on at launch with `-HeraldrFakeMac <preset>` (`demo`,
`unpaired`, `unreachable`, `empty`) or with the `HERALDR_FAKE_MAC`
variable carrying a whole JSON scenario (UI tests). In this mode,
`AppEnvironment.fake` uses a dedicated UserDefaults suite, cleared at
launch, a temporary lexicon file, does not request notification
authorization (a system alert that would block XCUITest) and opens no
link. `AppModel` tests build it directly and drive its state between
two refreshes (`update`, `setJob`, `hold`/`release` to freeze a call
in flight).

## iOS app

- Swift 6, SwiftUI, iOS 26 minimum (Liquid Glass, SpeechAnalyzer,
  Foundation Models)
- modules:
  - `Pairing`: QR scan (VisionKit DataScanner), `HERDR-PAIR:1` parsing,
    enrollment, Keychain
  - `HerdrClient`: JSON requests over streamlocal, Codable models
  - `Dispatch`: prompt envelope, slug, script exec, attached
    screenshots (downscaled and converted to JPEG on the iPhone, sent
    by `attach`), history of the last 20 sends (UserDefaults)
  - `Voice`: `Dictation` (screen state) on a `SpeechListener`, one per
    dictation: `MicrophoneListener` (AVAudioEngine and SpeechAnalyzer)
    or `FakeSpeechListener` in tests and with a `dictation` in the fake
    Mac scenario. A cancelled listener can finish its preparation
    without touching the next one. `AVAudioSession` interruptions and
    `AVAudioEngineConfigurationChange` (the engine has then stopped
    itself) end the dictation, outside the notification handler, where
    Apple warns that tearing the engine down can deadlock. Foundation
    Models cleanup, dictation
    lexicon of terms and variants (JSON file in Application Support,
    `DictationLexiconStore`); the vocabulary goes through
    `AnalysisContext.contextualStrings`, which only
    `DictationTranscriber` uses today, not `SpeechTranscriber`: it is
    still given to both. Safe variants are replaced by code around
    the cleanup (`DictationLexicon.replacingKnownVariants`), the model
    going through `CleaningModel`, injectable in tests
  - `Push`: authorization, APNs token, notification taps
  - `App`: `DictateToHomeIntent` (Action button, Shortcuts, Siri), a
    foreground App Intent that gets the `AppModel` registered with
    `AppDependencyManager` and calls `dictateToHome()`; the model
    raises `homeDictationRequest`, which `HomeView` (compose closed)
    or `ComposeView` (compose open) takes. Under `#if DEBUG`, the
    Darwin notification `com.skelz0r.heraldr.debug.action-button`
    calls the same method, posted by `DictationTests`
  - `UI`: list, buttons, preview
- Foundation Models unavailable (Apple Intelligence off, model not
  ready): the raw transcript is kept and the preview says so
