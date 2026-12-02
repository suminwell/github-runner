#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/runner-status.XXXXXX")
trap 'rm -rf "$fixture"' EXIT
assert() { "$@" || { printf 'FAIL: %s\n' "$*" >&2; exit 1; }; }
# The runners printed under organization $1, one per line, without the branch.
# The overview table row for item $1 with value $2.
field() { printf '%-26s %s' "$1" "$2"; }
block() { awk -v org="$1" '$0==org {on=1; next} on && /^(\|--|`--) / {print; next} {on=0}' "$fixture/report"; }
export LC_ALL=C
for platform in linux macos; do
    export LOCAL_RUNNER_ROOT=$fixture/$platform
    ROOT=$LOCAL_RUNNER_ROOT
    mkdir -p "$ROOT/conf"
    command -v jq > "$ROOT/conf/jq-path"
    printf '/usr/bin/false\n' > "$ROOT/conf/gh-path"
    old_work=$fixture/"old work $platform"; new_work=$fixture/"new work $platform"
    jq -n --arg work "$new_work" '{arch:"arm64",work_dir:$work}' > "$ROOT/conf/settings.json"
    . "$repo/$platform/service.sh"
    init control
    record_pid "$ROOT/conf/manager.pid" "$$"
    record_pid "$ROOT/conf/children/1.pid" "$$"
    record_pid "$ROOT/conf/workers/2.pid" "$$"
    printf '%s\n' "$old_work" > "$ROOT/conf/active-work-dir"
    jq -n --arg name "$PREFIX-1" --arg second "$PREFIX-2" '{"1.2":{login:"alpha",runner_id:204,runner_name:$second},"1":{login:"alpha",runner_id:101,runner_name:$name},"2":{login:"beta",runner_id:102,runner_name:$name},"3":{login:"gamma",runner_id:103,runner_name:$name,active:false},"4":{login:"denied",runner_id:104,runner_name:$name}}' > "$ROOT/conf/organizations.json"
    deny=true
    list_runners() {
        case "$1" in
            alpha) jq -n --arg name "$PREFIX-1" --arg second "$PREFIX-2" '[{id:204,name:$second,status:"online",busy:false},{id:203,name:"zeta-manual",status:"online",busy:false},{id:101,name:$name,status:"online",busy:true},{id:201,name:"Build-box",status:"online",busy:true},{id:202,name:"local-macos-arm64-1",status:"offline",busy:null}]' ;;
            beta) jq -n --arg name "$PREFIX-1" '[{id:102,name:$name,status:"offline",busy:false}]' ;;
            gamma) jq -n --arg name "$PREFIX-1" '[{id:999,name:$name,status:"online",busy:false}]' ;;
            denied) if $deny; then return 1; else printf '[]\n'; fi ;;
            *) return 2 ;;
        esac
    }
    before=$(cat "$ROOT/conf/organizations.json")
    result=0; status > "$fixture/report" || result=$?
    assert test "$result" = 1
    assert grep -Fxq "$(field Manager "running (PID $$)")" "$fixture/report"
    assert grep -Fxq "$(field 'Install directory' "$ROOT")" "$fixture/report"
    assert grep -Fxq "$(field 'Jobs directory' "$old_work/jobs")" "$fixture/report"
    assert grep -Fxq "$(field 'Logs directory' "$old_work/logs")" "$fixture/report"
    assert grep -Fq "$(field Configuration "pending; next start uses $new_work/jobs")" "$fixture/report"
    assert grep -Eq '^ITEM +VALUE$' "$fixture/report"
    # Three tables: overview, runners, then counts.
    assert test "$(grep -n '^ITEM' "$fixture/report" | cut -d: -f1)" -lt "$(grep -n '^ORGANIZATION' "$fixture/report" | cut -d: -f1)"
    assert test "$(grep -n '^Configuration ' "$fixture/report" | cut -d: -f1)" -lt "$(grep -n '^ORGANIZATION' "$fixture/report" | cut -d: -f1)"
    assert grep -Eq '^SUMMARY +VALUE$' "$fixture/report"
    assert test "$(grep -n '^ORGANIZATION' "$fixture/report" | cut -d: -f1)" -lt "$(grep -n '^SUMMARY' "$fixture/report" | cut -d: -f1)"
    assert test "$(grep -n '^SUMMARY' "$fixture/report" | cut -d: -f1)" -lt "$(grep -n '^Organizations ' "$fixture/report" | cut -d: -f1)"
    assert grep -Eq '^ORGANIZATION / RUNNER +GITHUB +BUSY +LOCAL +PID$' "$fixture/report"
    block alpha | head -n 1 | grep -Eq "^\|-- $PREFIX-1 +online +true +running +[0-9]+$"
    assert test "$(block beta)" = "$(block beta | grep -E '^`-- [^ ]+ +offline +false +restarting +[0-9]+$')"
    assert test "$(block beta | wc -l | tr -d ' ')" = 1
    block gamma | head -n 1 | grep -Eq '^\|-- [^ ]+ +missing +- +paused +-$'
    block gamma | tail -n 1 | grep -Eq '^`-- [^ ]+ +online +false +other +-$'
    block denied | grep -Eq '^`-- [^ ]+ +unknown +\? +stopped +-$'
    # Columns line up with the header whatever the runner name.
    assert test "$(awk '/^ORGANIZATION/ {print index($0,"GITHUB")}' "$fixture/report")" = "$(block alpha | head -n 1 | awk '{print index($0,"online")}')"
    assert grep -Fxq "$(field GitHub '2 online, 1 offline, 1 missing, 1 unknown; 1 busy')" "$fixture/report"
    # This installation's runners come first, in order, then all other runners sorted by name.
    assert test "$(block alpha | awk '{print $2}' | paste -sd, -)" = "$PREFIX-1,$PREFIX-2,Build-box,local-macos-arm64-1,zeta-manual"
    block alpha | sed -n 2p | grep -Eq "^\|-- $PREFIX-2 +online +false +stopped +-$"
    assert grep -Fxq "$(field Organizations 4)" "$fixture/report"
    assert grep -Fxq "$(field Runners 5)" "$fixture/report"
    assert grep -Fxq "$(field 'Runners per organization' 1)" "$fixture/report"
    block alpha | grep -Eq '^\|-- Build-box +online +true +other +-$'
    block alpha | grep -Eq '^\|-- local-macos-arm64-1 +offline +\? +other +-$'
    block alpha | tail -n 1 | grep -Eq '^`-- zeta-manual +online +false +other +-$'
    assert grep -Fxq "$(field 'Other runners' '4 (3 online, 1 offline); 1 busy')" "$fixture/report"
    assert grep -Fxq "$(field Local '1 running, 1 restarting, 3 stopped/paused')" "$fixture/report"
    assert test "$(cat "$ROOT/conf/organizations.json")" = "$before"
    LC_ALL=en_US.UTF-8 status > "$fixture/report" 2>/dev/null || :
    assert grep -Fq "├── $PREFIX-1" "$fixture/report"
    assert grep -Fq '└── zeta-manual' "$fixture/report"
    deny=false
    rm "$ROOT/conf/manager.pid"
    touch "$ROOT/conf/stopped"
    status > "$fixture/report"
    assert grep -Fxq "$(field Manager 'stopped (run ghr start to resume)')" "$fixture/report"
    assert grep -Fq "$old_work (last run; manager stopped)" "$fixture/report"
    record_pid "$ROOT/conf/manager.pid" "$$"
    rm "$ROOT/conf/stopped"
    printf '%s\n' "$new_work" > "$ROOT/conf/active-work-dir"
    status > "$fixture/report"
    assert grep -Fxq "$(field 'Jobs directory' "$new_work/jobs")" "$fixture/report"
    assert grep -Fxq "$(field Configuration 'no pending directory change')" "$fixture/report"
    printf '{}\n' > "$ROOT/conf/organizations.json"
    rm "$ROOT/conf/manager.pid" "$ROOT/conf/active-work-dir"
    status > "$fixture/report"
    assert grep -Fq 'configured; not started yet' "$fixture/report"
    assert grep -Fq 'No runners registered yet.' "$fixture/report"
    assert grep -Fxq "$(field Organizations 0)" "$fixture/report"
    # A refused request prints its error body on stdout; it must not reach the runner parser,
    # and a missing admin:org scope points at the installer instead of gh auth refresh.
    printf 'token\n' > "$ROOT/conf/github-token"
    printf '#!/bin/sh\necho "{\\"message\\":\\"forbidden\\"}"\necho "gh: This API operation needs the \\"admin:org\\" scope." >&2\nexit 1\n' > "$fixture/gh"
    chmod +x "$fixture/gh"; GH=$fixture/gh
    unset -f list_runners; . "$repo/$platform/service.sh"; GH=$fixture/gh
    if list_runners alpha > "$fixture/out" 2> "$fixture/err"; then echo 'Accepted a refused runner list' >&2; exit 1; fi
    if grep -q 'jq: error' "$fixture/err"; then cat "$fixture/err" >&2; exit 1; fi
    assert grep -q 'Run the installer again' "$fixture/err"
    # A dropped connection is retried for reads only; a write may already have reached GitHub.
    cat > "$fixture/gh" <<'GH'
#!/bin/sh
count=$(cat "$GH_FIXTURE_COUNT" 2>/dev/null || echo 0); echo $((count + 1)) > "$GH_FIXTURE_COUNT"
if [ "$count" = 0 ]; then echo 'Get "https://api.github.com/orgs/alpha/actions/runners": EOF' >&2; exit 1; fi
echo '[{"runners":[{"id":7,"name":"x","status":"online"}]}]'
GH
    export GH_FIXTURE_COUNT=$fixture/count
    remote=$(list_runners alpha 2> "$fixture/err")
    assert test "$(printf '%s' "$remote" | jq -c 'map(.id)')" = '[7]'
    assert test "$(cat "$fixture/count")" = 2
    rm -f "$fixture/count"
    if api orgs/alpha/actions/runners/registration-token --method POST > /dev/null 2>&1; then echo 'Write accepted after a dropped connection' >&2; exit 1; fi
    assert test "$(cat "$fixture/count")" = 1
    unset GH_FIXTURE_COUNT
    # stamp() must force the C locale for ps, so a timestamp recorded under one locale
    # matches record_alive() under another (e.g. a zh-Hans terminal reading an English record).
    # Mock ps reports the locale it was called with as its stdout. stamp() must
    # force LC_ALL=C, so the output is the English token regardless of the
    # ambient locale. No files/env vars shared with the child shell are needed,
    # which keeps the test portable across Linux, macOS and Git Bash on Windows.
    cat > "$fixture/ps" <<'PS'
#!/bin/sh
printf '%s\n' "${LC_ALL-unset}"
PS
    chmod +x "$fixture/ps"
    if [ "$platform" = linux ] && [ -r /proc/self/stat ]; then
        # Linux reads boot-relative ticks from procfs, which no locale can change.
        assert test "$(LC_ALL=C stamp "$$")" = "$(LC_ALL=zh_CN.UTF-8 stamp "$$" 2>/dev/null)"
    else
        stamp_out=$(PATH="$fixture:$PATH" stamp 123) || :
        assert test "$stamp_out" = C
    fi
    rm -f "$fixture/ps"
    printf 'PASS %s status: directories, pending config, process states, GitHub results and locale-stable stamp\n' "$platform"
done
