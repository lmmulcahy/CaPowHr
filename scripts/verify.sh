#!/usr/bin/env bash
# verify.sh — the single source of truth for "does this tree work?"
#
# Steps: build (= typecheck), iOS app build, lint, unit tests, and
# optionally UI tests (watch, plus iOS when that target exists).
# Exits non-zero if any step fails. Full output, a timestamp and the commit
# hash go to .claude/last-verify.log; the summary block at the end of that
# log is the evidence pasted into PRs.
#
# Usage:
#   scripts/verify.sh                 build + lint + unit tests
#   VERIFY_UI=1 scripts/verify.sh     ...plus UI tests (used by /ship)
#   scripts/verify.sh --fingerprint   print the source fingerprint and exit
#
# Env:
#   VERIFY_DEST   xcodebuild -destination override, e.g. "id=<simulator udid>"
#   VERIFY_IOS_DEST  same, for the iOS app build (an iPhone simulator)
#   VERIFY_UI=1   also run the UI test target (slow: ~2 min)

set -uo pipefail

ROOT="$(git rev-parse --show-toplevel)"
# Optional preferred simulators: scripts/sim-pair.env, if present, sets
# SIM_PRIMARY_WATCH / SIM_PRIMARY_PHONE (UDIDs). Without it, or if those
# simulators aren't on this Mac, the newest runtime's first device is used.
if [[ -f "$ROOT/scripts/sim-pair.env" ]]; then
    # shellcheck source=/dev/null
    source "$ROOT/scripts/sim-pair.env"
fi
cd "$ROOT"

LOG="$ROOT/.claude/last-verify.log"
STATE_DIR="$ROOT/.claude/.verify-state"
PROJECT="CaPowHr.xcodeproj"
SCHEME="CaPowHr Watch App"
IOS_SCHEME="CaPowHr"
IOS_UI_TARGET="CaPowHr iOS UITests"
UNIT_TARGET="CaPowHr Watch AppTests"
UI_TARGET="CaPowHr Watch AppUITests"
DERIVED="$ROOT/build/DerivedData-verify"

# Fingerprint of everything that affects the build. The Stop and pre-commit
# hooks compare it against the last passing run to skip redundant verifies.
# Sorted, because ls-files lists tracked files before untracked ones and
# staging a new file would otherwise change the fingerprint.
fingerprint() {
    {
        git ls-files -co --exclude-standard -z -- \
            '*.swift' '*.pbxproj' '*.plist' '*.xcconfig' '*.entitlements' '*.xcscheme' \
            | sort -z | xargs -0 shasum 2>/dev/null
    } | shasum | cut -d' ' -f1
}

if [[ "${1:-}" == "--fingerprint" ]]; then
    fingerprint
    exit 0
fi

# Pick a watchOS simulator by UDID. Selecting by name is ambiguous when two
# runtimes share a version number, so resolve the newest runtime's first
# "Apple Watch Series" device unless VERIFY_DEST is set.
# True if the simulator with this UDID exists and is available.
sim_available() {
    [[ -n "$1" ]] && xcrun simctl list devices available -j |
        jq -e --arg u "$1" '[.devices[][] | select(.udid == $u)] | length > 0' >/dev/null
}

resolve_destination() {
    if [[ -n "${VERIFY_DEST:-}" ]]; then
        echo "$VERIFY_DEST"
        return
    fi
    # The preferred watch, if set and on this Mac.
    if sim_available "${SIM_PRIMARY_WATCH:-}"; then
        echo "id=$SIM_PRIMARY_WATCH"
        return
    fi
    local udid
    udid="$(xcrun simctl list devices available -j | jq -r '
        .devices
        | to_entries
        | map(select(.key | test("watchOS")))
        | sort_by(.key | capture("watchOS-(?<maj>[0-9]+)-(?<min>[0-9]+)") | [(.maj|tonumber), (.min|tonumber)])
        | last.value
        | (map(select(.name | test("Series"))) + .)
        | first.udid // empty')"
    if [[ -z "$udid" ]]; then
        echo "ERROR: no available watchOS simulator; set VERIFY_DEST" >&2
        exit 2
    fi
    echo "id=$udid"
}

# Same for the iOS app: newest iOS runtime's first iPhone, by UDID.
resolve_ios_destination() {
    if [[ -n "${VERIFY_IOS_DEST:-}" ]]; then
        echo "$VERIFY_IOS_DEST"
        return
    fi
    # The preferred iPhone, if set and on this Mac.
    if sim_available "${SIM_PRIMARY_PHONE:-}"; then
        echo "id=$SIM_PRIMARY_PHONE"
        return
    fi
    local udid
    udid="$(xcrun simctl list devices available -j | jq -r '
        .devices
        | to_entries
        | map(select(.key | test("iOS")))
        | sort_by(.key | capture("iOS-(?<maj>[0-9]+)-(?<min>[0-9]+)") | [(.maj|tonumber), (.min|tonumber)])
        | last.value
        | map(select(.name | test("iPhone")))
        | first.udid // empty')"
    if [[ -z "$udid" ]]; then
        echo "ERROR: no available iPhone simulator; set VERIFY_IOS_DEST" >&2
        exit 2
    fi
    echo "id=$udid"
}

mkdir -p "$(dirname "$LOG")" "$STATE_DIR"
: > "$LOG"

log() { echo "$*" | tee -a "$LOG"; }

COMMIT="$(git rev-parse --short HEAD)"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
DIRTY=""
[[ -n "$(git status --porcelain)" ]] && DIRTY=" + uncommitted changes"
DEST="$(resolve_destination)" || exit 2
IOS_DEST="$(resolve_ios_destination)" || exit 2
HAS_IOS_UI=0
xcodebuild -list -json -project "$PROJECT" 2>/dev/null |
    jq -e --arg t "$IOS_UI_TARGET" '.project.targets | index($t)' >/dev/null && HAS_IOS_UI=1
FP="$(fingerprint)"

log "=== verify.sh started $(date '+%Y-%m-%d %H:%M:%S %Z') ==="
log "commit: $COMMIT ($BRANCH)$DIRTY"
log "destination: $DEST"
log "ios destination: $IOS_DEST"
log ""

FAILED=0
declare -a SUMMARY

run_step() {
    local name="$1"; shift
    local start=$SECONDS
    log "--- $name: $* ---"
    "$@" >> "$LOG" 2>&1
    local rc=$?
    local secs=$((SECONDS - start))
    if [[ $rc -eq 0 ]]; then
        SUMMARY+=("$name: PASS (${secs}s)")
        echo "$name: PASS (${secs}s)"
    else
        SUMMARY+=("$name: FAIL exit $rc (${secs}s)")
        echo "$name: FAIL exit $rc (${secs}s)"
        FAILED=1
    fi
    return $rc
}

XCB=(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -destination "$DEST" -derivedDataPath "$DERIVED")

# 1. Build app + test bundles. The Swift compiler is the typechecker.
if run_step "build+typecheck" "${XCB[@]}" build-for-testing; then
    BUILD_OK=1
else
    BUILD_OK=0
fi

# 1b. iOS app (the container that embeds the watch app, or a companion). It
# counts as part of the build, but a failure here doesn't stop the watch unit
# tests from running.
if run_step "ios build" xcodebuild -project "$PROJECT" -scheme "$IOS_SCHEME" \
        -destination "$IOS_DEST" -derivedDataPath "$DERIVED-ios" build; then
    IOS_BUILD_OK=1
else
    IOS_BUILD_OK=0
fi
# Read by the Stop hook during the red phase, when only a broken build blocks.
echo "$([[ $BUILD_OK -eq 1 && $IOS_BUILD_OK -eq 1 ]] && echo PASS || echo FAIL)" > "$STATE_DIR/last-build-status"

# 2. Lint. No linter is configured in this repo yet (SwiftLint is not installed).
if command -v swiftlint >/dev/null 2>&1 && [[ -f "$ROOT/.swiftlint.yml" ]]; then
    run_step "lint" swiftlint lint --strict --quiet
else
    SUMMARY+=("lint: SKIP (no linter configured)")
    echo "lint: SKIP (no linter configured)"
fi

count_tests() {
    # Prints "<passed> passed, <failed> failed" for one test step.
    # $1: the step's log marker; $2: its .xcresult bundle.
    # The bundle's summary is exact. The log fallback can miss a result when
    # xcodebuild's own log lines split a "Test case" line, so it says "(from log)".
    local marker="$1" bundle="${2:-}"
    if [[ -n "$bundle" && -d "$bundle" ]]; then
        local counts
        counts="$(xcrun xcresulttool get test-results summary --path "$bundle" --format json 2>/dev/null |
            jq -r 'select(.passedTests != null) |
                "\(.passedTests) passed, \(.failedTests) failed" +
                (if (.skippedTests // 0) > 0 then ", \(.skippedTests) skipped" else "" end)' 2>/dev/null)"
        if [[ -n "$counts" ]]; then
            echo "$counts"
            return
        fi
    fi
    local section
    section="$(awk -v m="$marker" 'index($0, m) {found=1} found' "$LOG" | grep -v "^Test suite '")"
    local passed failed
    passed="$(grep -c "' passed on '" <<<"$section")"
    failed="$(grep -c "' failed on '" <<<"$section")"
    echo "$passed passed, $failed failed (from log)"
}

# 3. Unit tests.
if [[ $BUILD_OK -eq 1 ]]; then
    rm -rf "$DERIVED/unit-tests.xcresult"
    run_step "unit tests" "${XCB[@]}" test-without-building -only-testing:"$UNIT_TARGET" \
        -resultBundlePath "$DERIVED/unit-tests.xcresult"
    SUMMARY[${#SUMMARY[@]}-1]+=" — $(count_tests "--- unit tests:" "$DERIVED/unit-tests.xcresult")"
else
    SUMMARY+=("unit tests: NOT RUN (build failed)")
fi

# 4. UI tests (opt-in).
if [[ "${VERIFY_UI:-0}" == "1" ]]; then
    if [[ $BUILD_OK -eq 1 ]]; then
        rm -rf "$DERIVED/ui-tests.xcresult"
        run_step "ui tests" "${XCB[@]}" test-without-building -only-testing:"$UI_TARGET" \
            -resultBundlePath "$DERIVED/ui-tests.xcresult"
        SUMMARY[${#SUMMARY[@]}-1]+=" — $(count_tests "--- ui tests:" "$DERIVED/ui-tests.xcresult")"
    else
        SUMMARY+=("ui tests: NOT RUN (build failed)")
    fi
    # 4b. iOS UI tests, only if the project has that target.
    if [[ $HAS_IOS_UI -eq 0 ]]; then
        SUMMARY+=("ios ui tests: SKIP (no $IOS_UI_TARGET target)")
    elif [[ $IOS_BUILD_OK -eq 1 ]]; then
        rm -rf "$DERIVED-ios/ios-ui-tests.xcresult"
        run_step "ios ui tests" xcodebuild -project "$PROJECT" -scheme "$IOS_SCHEME" \
            -destination "$IOS_DEST" -derivedDataPath "$DERIVED-ios" \
            test -only-testing:"$IOS_UI_TARGET" -resultBundlePath "$DERIVED-ios/ios-ui-tests.xcresult"
        SUMMARY[${#SUMMARY[@]}-1]+=" — $(count_tests "--- ios ui tests:" "$DERIVED-ios/ios-ui-tests.xcresult")"
    else
        SUMMARY+=("ios ui tests: NOT RUN (ios build failed)")
    fi
else
    SUMMARY+=("ui tests: SKIP (set VERIFY_UI=1)")
fi

RESULT="PASS"
[[ $FAILED -ne 0 ]] && RESULT="FAIL"

{
    echo ""
    echo "=== VERIFY SUMMARY ==="
    echo "finished: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "commit: $COMMIT ($BRANCH)$DIRTY"
    echo "fingerprint: $FP"
    for line in "${SUMMARY[@]}"; do echo "$line"; done
    echo "RESULT: $RESULT"
} | tee -a "$LOG"

if [[ $FAILED -eq 0 ]]; then
    echo "$FP" > "$STATE_DIR/last-pass-fingerprint"
    # A green suite ends /build's red phase (tests written, implementation pending).
    rm -f "$STATE_DIR/red-phase"
    exit 0
fi
rm -f "$STATE_DIR/last-pass-fingerprint"
echo "Full output: .claude/last-verify.log" >&2
exit 1
