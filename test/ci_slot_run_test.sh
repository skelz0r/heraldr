#!/usr/bin/env bash
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WRAPPER="${PROJECT_DIR}/bin/ci-slot-run"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

UDID="0000-TEST-SIMULATOR"
FAKE_BIN="${WORKDIR}/bin"
CALLS="${WORKDIR}/xcrun-calls"
failures=0

mkdir -p "${FAKE_BIN}"
cat > "${FAKE_BIN}/xcrun" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_XCRUN_CALLS}"
if [[ "$*" == "simctl list devices -j" ]]; then
    [[ -z "${FAKE_XCRUN_LIST_FAILS:-}" ]] || exit 1
    printf '{"devices":{"iOS":[{"udid":"%s","name":"Heraldr test","state":"Booted"}]}}\n' "${FAKE_UDID}"
fi
if [[ "$*" == "simctl --set testing list devices -j" ]]; then
    printf '{"devices":{"iOS":[%s,%s,%s]}}\n' \
        '{"udid":"CLONE-OWN","name":"Clone 1 of Heraldr test","state":"Booted"}' \
        '{"udid":"CLONE-OWN-DOWN","name":"Clone 2 of Heraldr test","state":"Shutdown"}' \
        '{"udid":"CLONE-OTHER","name":"Clone 1 of Heraldr test-other","state":"Booted"}'
fi
FAKE
chmod +x "${FAKE_BIN}/xcrun"

without_ci_slot_path() {
    local directory path=""
    IFS=: read -ra directories <<< "${PATH}"
    for directory in "${directories[@]}"; do
        [[ -x "${directory}/ci-slot" ]] || path+="${directory}:"
    done
    printf '%s%s' "${FAKE_BIN}:" "${path%:}"
}

run_wrapper() {
    FAKE_XCRUN_CALLS="${CALLS}" FAKE_UDID="${UDID}" "${WRAPPER}" "$@" >"${WORKDIR}/out" 2>"${WORKDIR}/err"
}

check() {
    if [[ "$3" == "$2" ]] && eval "$4"; then
        printf '  ok: %s\n' "$1"
    else
        printf "  FAIL: %s (status %s, expected %s)\n%s\n" "$1" "$3" "$2" "$(cat "${WORKDIR}/out" "${WORKDIR}/err" 2>/dev/null)"
        failures=$((failures + 1))
    fi
}

process_alive() {
    pgrep -f "$1" >/dev/null
}

shut_down() {
    grep -qx "simctl shutdown ${UDID}" "${CALLS}"
}

signals=(TERM:143:wrapper TERM:143:group)
if [[ -z "$(trap -p INT)" ]]; then
    signals+=(INT:130:group)
else
    printf '  skipped: INT to the wrapper, ignored by this shell (run in the background, as under ci-slot-run)\n'
fi

modes=(fallback)
command -v ci-slot >/dev/null 2>&1 && modes+=(ci-slot)

for mode in "${modes[@]}"; do
    if [[ "$mode" == fallback ]]; then
        path="$(without_ci_slot_path)"
    else
        path="${FAKE_BIN}:${PATH}"
        export CI_SLOT_HELD=1
    fi
    printf '%s\n' "${mode}:"

    : > "${CALLS}"
    PATH="$path" run_wrapper --simulator "$UDID" 1 1s "slow step" -- sleep 20
    check "a step past its timeout exits 124 naming itself and shuts its simulator down" 124 "$?" \
        'grep -q "slow step timed out" "${WORKDIR}/err" && shut_down'
    check "it shuts down the booted test clones of its simulator only, not another worktree's" 124 124 \
        'grep -qx "simctl --set testing shutdown CLONE-OWN" "${CALLS}" && ! grep -q "CLONE-OTHER\|CLONE-OWN-DOWN" "${CALLS}"'

    : > "${CALLS}"
    : > "${WORKDIR}/stubborn"
    PATH="$path" run_wrapper --simulator "$UDID" 1 2s "stubborn step" -- bash -c 'trap "" TERM; echo ready > "$1"; sleep 20' bash "${WORKDIR}/stubborn"
    check "a step ignoring TERM past its timeout still exits 124 and shuts its simulator down" 124 "$?" \
        '[[ -s "${WORKDIR}/stubborn" ]] && shut_down'

    : > "${CALLS}"
    PATH="$path" FAKE_XCRUN_LIST_FAILS=1 run_wrapper --simulator "$UDID" 1 1s "unlisted step" -- sleep 20
    check "a simulator list failure still shuts the simulator down and keeps 124" 124 "$?" \
        'shut_down'

    PATH="$path" run_wrapper 1 30s "fast step" -- sh -c 'echo on-stdout; echo on-stderr >&2'
    check "a step under its timeout passes, its stderr folded into its stdout" 0 "$?" \
        'grep -q on-stdout "${WORKDIR}/out" && grep -q on-stderr "${WORKDIR}/out" && ! grep -q on-stderr "${WORKDIR}/err"'

    for signal in "${signals[@]}"; do
        IFS=: read -r signal expected target <<< "$signal"
        : > "${CALLS}"
        seconds="3600.$$${RANDOM}"
        marker="sleep ${seconds}"
        set -m
        PATH="$path" FAKE_XCRUN_CALLS="${CALLS}" FAKE_UDID="${UDID}" \
            "${WRAPPER}" --simulator "$UDID" 1 1m "signalled step" -- sleep "${seconds}" >"${WORKDIR}/out" 2>&1 &
        wrapper=$!
        set +m
        started=false
        for _ in $(seq 1 100); do process_alive "^${marker}$" && started=true && break; sleep 0.1; done
        if [[ "$target" == group ]]; then
            kill -"$signal" -- "-$wrapper"
        else
            kill -"$signal" "$wrapper"
        fi
        wait "$wrapper"
        status=$?
        $started || status="never started"
        for _ in $(seq 1 50); do process_alive "^${marker}$" || break; sleep 0.1; done
        check "a ${signal} to the ${target/group/wrapper and its process group} stops the step and shuts its simulator down" "$expected" "$status" \
            '! process_alive "^${marker}$" && shut_down'
        pkill -f "^${marker}$" 2>/dev/null
    done
done

if [[ "$failures" -gt 0 ]]; then
    printf '%s ci-slot-run test(s) failed\n' "$failures" >&2
    exit 1
fi
