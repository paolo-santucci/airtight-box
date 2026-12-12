#!/usr/bin/env bash
# Tests for airtight-box against fake Podman and herdr-core (tests/fake).
# Usage: bash tests/run.sh   (as a regular user; as root it drops to UID 1000)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
script=$(dirname "$here")/airtight-box

if (( EUID == 0 )); then
    command -v setpriv >/dev/null || { echo 'Run the tests as a regular user.' >&2; exit 2; }
    work=$(mktemp -d)
    chown 1000:1000 "$work"
    exec setpriv --reuid=1000 --regid=1000 --clear-groups --inh-caps=-all --bounding-set=-all \
        env TEST_WORK="$work" bash "$0" "$@"
fi
work=${TEST_WORK:-$(mktemp -d)}
trap 'rm -rf "$work"' EXIT
export HOME=$work/home XDG_RUNTIME_DIR=$work/run FAKE_PODMAN=$work/podman FAKE_HERDR=$work/herdr
export PATH="$here/fake:$PATH" LC_ALL=C
unset FAKE_SELINUX
mkdir -p "$HOME" "$FAKE_PODMAN/containers" "$FAKE_HERDR"
mkdir -m 700 "$XDG_RUNTIME_DIR"
lockdir=$XDG_RUNTIME_DIR/podman-isolated-maintenance

passed=0 failed=0
pass() { passed=$((passed + 1)); printf 'ok   %s\n' "$1"; }
fail() {
    failed=$((failed + 1)); printf 'FAIL %s\n' "$1"
    printf '     rc=%s\n     stdout: %s\n     stderr: %s\n' "${rc:-}" "${out:-}" "${err:-}"
}
check() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
# run CMD...: sets out, err and rc.
run() { out=$("$@" 2>"$work/stderr"); rc=$?; err=$(<"$work/stderr"); }
has() { [[ $1 == *"$2"* ]]; }

status_ok=$'Name:\tsh\nUid:\t1000\t1000\t1000\t1000\nGid:\t1000\t1000\t1000\t1000\nCapInh:\t0000000000000000\nCapPrm:\t0000000000000000\nCapEff:\t0000000000000000\nCapBnd:\t0000000000000000\nCapAmb:\t0000000000000000\nNoNewPrivs:\t1\nSeccomp:\t2\n'
selabel='system_u:system_r:container_t:s0:c12,c345'
# make_box NAME [FILE=VALUE...]: a running managed box; FILE is relative to its
# directory (labels/io.podman-isolated.KEY, running, status:FIELD, ...).
make_box() {
    local dir=$FAKE_PODMAN/containers/$1 setting file value; shift || true
    rm -rf "$dir"; mkdir -p "$dir/labels" "$dir/home"
    sha256sum <<<"${dir##*/}" | cut -c1-64 > "$dir/id"
    echo true > "$dir/running"; echo false > "$dir/privileged"; echo 4096 > "$dir/pids"
    echo "$selabel" > "$dir/process_label"; printf '%s' "$selabel" > "$dir/attr"
    printf '%s' "$status_ok" > "$dir/status"
    printf '%s\n' 1000:1000 > "$dir/labels/io.podman-isolated.user"
    printf '/home/%s\n' "${dir##*/}" > "$dir/labels/io.podman-isolated.home"
    printf '%s\n' "${dir##*/}" > "$dir/labels/io.podman-isolated.login"
    echo isolated > "$dir/labels/io.podman-isolated.home-mode"
    echo none > "$dir/labels/io.podman-isolated.gui"
    echo false > "$dir/labels/io.podman-isolated.packages"
    for setting in "$@"; do
        file=${setting%%=*}; value=${setting#*=}
        case $file in
            status:*) sed -i "s/^${file#status:}:.*/${file#status:}:\t$value/" "$dir/status";;
            -*) rm -f "$dir/${file#-}";;
            *) printf '%s\n' "$value" > "$dir/$file";;
        esac
    done
}
box_id() { cat "$FAKE_PODMAN/containers/$1/id"; }
reset_herdr() { echo '{"machines":[]}' > "$FAKE_HERDR/machines.json"; }
exec_calls() { grep -c ' exec ' "$FAKE_PODMAN/log" 2>/dev/null || true; }
via_of() { printf '%s --herdr-via %s' "$script" "$1"; }

printf '# syntax and help\n'
check 'bash -n' bash -n "$script"
for file in "$here"/fake/*; do check "bash -n ${file##*/}" bash -n "$file"; done
run "$script" --help
check 'help lists the Herdr actions' has "$out" '--herdr-add NAME [MACHINE]'

printf '# --herdr-via: transport\n'
make_box alpha
bytes() { printf 'A\000B\020\021C\r\nD\377\020'; }
expected=$(bytes | od -An -tx1)
got=$(bytes | "$script" --herdr-via alpha cat 2>"$work/stderr" | od -An -tx1)
check 'bytes pass unchanged: NUL, CR LF, 0xff, Ctrl-P Ctrl-Q' test "$got" = "$expected"
check 'exec by container ID, UID 1000, detach keys off' \
    grep -qF -- "exec -i --detach-keys= --user 1000:1000 $(box_id alpha) /bin/sh -c" "$FAKE_PODMAN/log"
got=$(bytes | podman exec -i "$(box_id alpha)" cat | od -An -tx1)
check 'the fake podman ends the session on Ctrl-P Ctrl-Q, like Podman' test "$got" != "$expected"
run "$script" --herdr-via alpha "printf '%s|' 'a b' \"c'd\" \"\$HOME\""
check 'the line reaches the box intact' test "$out" = "a b|c'd|$FAKE_PODMAN/containers/alpha/home|"
run "$script" --herdr-via alpha 'sh -c '\''p=$(command -v herdr-core) || p=$HOME/.local/bin/herdr-core; [ -x "$p" ] || exit 127; exec "$p" connect'\'
check 'the herdr-core connect line runs' test "$out" = "hello from $(id -u)"
run "$script" --herdr-via alpha 'echo out; echo diag >&2; exit 3'
check 'stderr stays apart and the exit status comes back' test "$out" = out -a "$err" = diag -a "$rc" = 3

printf '# --herdr-via: refusals (nothing on stdout, no exec)\n'
refused() {
    local name=$1 message=$2 before; shift 2
    before=$(exec_calls)
    run "$@"
    check "$name" test "$rc" -ne 0 -a -z "$out" -a "$(exec_calls)" = "$before"
    check "$name: says why" has "$err" "$message"
}
make_box stopped running=false
refused 'stopped box' 'stopped' "$script" --herdr-via stopped true
check 'a stopped box is not started' grep -qx false "$FAKE_PODMAN/containers/stopped/running"
refused 'missing box' 'No box named' "$script" --herdr-via nobox true
make_box plain -labels/io.podman-isolated.user
refused 'container not made by airtight-box' 'not a box managed' "$script" --herdr-via plain true
make_box elsewhere labels/io.podman-isolated.home=/root
refused 'unexpected home label' 'not a box managed' "$script" --herdr-via elsewhere true
make_box priv privileged=true
refused 'privileged container' 'privileged' "$script" --herdr-via priv true
refused 'invalid name' 'Invalid container name' "$script" --herdr-via '-x' true
refused 'empty line' 'Usage' "$script" --herdr-via alpha ''
refused 'missing line' 'Usage' "$script" --herdr-via alpha
mkdir -p -m 700 "$lockdir"
flock -x "$lockdir/$(box_id alpha).lock" -c "touch '$work/held'; sleep 3" &
holder=$!
while [[ ! -e $work/held ]]; do sleep 0.05; done
refused 'maintenance in progress' 'Maintenance in progress' "$script" --herdr-via alpha true
wait "$holder"; rm -f "$work/held"

printf '# --herdr-via: security check in the box\n'
insecure() {
    local name=$1; shift
    make_box bad "$@"
    run "$script" --herdr-via bad 'echo reached'
    check "$name" test "$rc" -ne 0 -a -z "$out"
    check "$name: says why" has "$err" 'security check failed'
}
insecure 'effective capabilities' status:CapEff=0000000000000400
insecure 'ambient capabilities' status:CapAmb=0000000000000001
insecure 'NoNewPrivs off' status:NoNewPrivs=0
insecure 'no seccomp filter' status:Seccomp=0
insecure 'not UID 1000' $'status:Uid=0\t0\t0\t0'
insecure 'bounding set of a --packages box on a plain box' status:CapBnd=00000000800000db
insecure 'plain bounding set on a --packages box' labels/io.podman-isolated.packages=true
make_box pkg labels/io.podman-isolated.packages=true status:CapBnd=00000000800000db
run "$script" --herdr-via pkg 'echo reached'
check 'a --packages box with its bounding set passes' test "$out" = reached
export FAKE_SELINUX=Enforcing
run "$script" --herdr-via alpha 'echo reached'
check 'SELinux enforcing: matching label passes' test "$out" = reached
make_box relabel attr=system_u:system_r:spc_t:s0
run "$script" --herdr-via relabel 'echo reached'
check 'SELinux enforcing: another label in the box is refused' test "$rc" -ne 0 -a -z "$out"
check 'SELinux enforcing: says why' has "$err" 'unexpected SELinux label'
make_box spc process_label=system_u:system_r:spc_t:s0 attr=system_u:system_r:spc_t:s0
refused 'SELinux enforcing: unconfined container type' 'SELinux label' "$script" --herdr-via spc true
unset FAKE_SELINUX

printf '# connections hold the lock\n'
mkfifo "$work/fifo"
"$script" --herdr-via alpha 'cat >/dev/null' <"$work/fifo" 2>"$work/via.err" &
via=$!
exec 7>"$work/fifo"
for _ in $(seq 200); do
    run "$script" --herdr-status alpha
    if has "$out" 'Herdr connections: 1'; then break; fi
    sleep 0.05
done
check 'an open connection blocks an exclusive lock' \
    sh -c '! flock -n -x "$1" true' sh "$lockdir/$(box_id alpha).lock"
run "$script" --herdr-status alpha
check 'status counts the open connection' has "$out" 'Herdr connections: 1'
if command -v script >/dev/null; then
    make_box alpha labels/io.podman-isolated.packages=true status:CapBnd=00000000800000db running=false
    run script -qec "$(printf '%q ' "$script" --sudo-session alpha)" /dev/null
    check '--sudo-session names the Herdr connection' has "$out" 'Herdr is connected to alpha (1 connection(s))'
    make_box alpha
else
    printf 'skip --sudo-session message (no script command)\n'
fi
run "$script" --stop alpha
check '--stop warns that the agents end' has "$err" 'Herdr is connected to alpha (1 connection(s))'
check '--stop still stops' test "$rc" = 0 -a "$(<"$FAKE_PODMAN/containers/alpha/running")" = false
exec 7>&-
wait "$via"
check 'the lock is free once the connection ends' flock -n -x "$lockdir/$(box_id alpha).lock" true
make_box alpha
run "$script" --stop alpha
check '--stop without connections says nothing about Herdr' test "$rc" = 0 -a -z "$err"
make_box alpha

printf '# --herdr-add\n'
reset_herdr
run "$script" --herdr-add alpha
check 'registers the box' test "$rc" = 0
check 'with this script as the transport' \
    test "$(jq -r '.machines[] | select(.name == "alpha") | .target' "$FAKE_HERDR/machines.json")" = "$(via_of alpha)"
check 'with --install' grep -qF -- '--install' "$FAKE_HERDR/log"
check 'prints the --no-parent advice' has "$out" '--no-parent'
run "$script" --herdr-add alpha
check 'a second run changes nothing' test "$rc" = 0 -a "$(jq '.machines | length' "$FAKE_HERDR/machines.json")" = 1
check 'and says so' has "$out" 'Already registered'
make_box beta running=false
run "$script" --herdr-add beta
check 'starts a stopped box' test "$rc" = 0 -a "$(<"$FAKE_PODMAN/containers/beta/running")" = true
reset_herdr
jq '.machines += [{name: "gamma", target: "gamma.example", via: false, state: "connected", version: "0.1.23"}]' \
    "$FAKE_HERDR/machines.json" > "$work/m" && mv "$work/m" "$FAKE_HERDR/machines.json"
make_box gamma
run "$script" --herdr-add gamma
check 'refuses a machine name Herdr already uses' test "$rc" -ne 0 -a "$(jq '.machines | length' "$FAKE_HERDR/machines.json")" = 1
check 'and says so' has "$err" 'already has a machine named gamma'
run "$script" --herdr-add gamma gamma-box
check 'accepts another machine name' \
    test "$rc" = 0 -a "$(jq -r '.machines[] | select(.name == "gamma-box") | .target' "$FAKE_HERDR/machines.json")" = "$(via_of gamma)"
reset_herdr
jq --arg t "/opt/old/airtight-box --herdr-via gamma" '.machines += [{name: "old", target: $t, via: true, state: "connected", version: "0.1.22"}]' \
    "$FAKE_HERDR/machines.json" > "$work/m" && mv "$work/m" "$FAKE_HERDR/machines.json"
run "$script" --herdr-add gamma
check 'refuses a second registration of the same box' test "$rc" -ne 0
check 'and points to --herdr-remove' has "$err" '--herdr-remove gamma'
make_box Upper labels/io.podman-isolated.home=/home/Upper
run "$script" --herdr-add Upper
check 'refuses a box name Herdr does not accept' test "$rc" -ne 0 -a -z "$out"
check 'and suggests MACHINE' has "$err" 'Not a valid Herdr machine name'
reset_herdr
make_box small pids=512
run "$script" --herdr-add small
check 'warns about a low --pids limit' has "$err" '--pids 4096'
reset_herdr
make_box bad status:NoNewPrivs=0
run "$script" --herdr-add bad
check 'fails when the box fails the security check' test "$rc" -ne 0 -a "$(jq '.machines | length' "$FAKE_HERDR/machines.json")" = 0

printf '# --herdr-remove and --herdr-status\n'
reset_herdr
jq --arg a "$(via_of alpha)" --arg b "/opt/old/airtight-box --herdr-via beta" '.machines += [
    {name: "alpha", target: $a, via: true, state: "connected", version: "0.1.23"},
    {name: "beta", target: $b, via: true, state: "unreachable", version: "0.1.22", why: "beta is stopped"},
    {name: "manual", target: "/home/u/.local/bin/airtight-herdr-via alpha", via: true, state: "connected", version: "0.1.23"},
    {name: "vps", target: "vps", via: false, state: "connected", version: "0.1.23"}]' \
    "$FAKE_HERDR/machines.json" > "$work/m" && mv "$work/m" "$FAKE_HERDR/machines.json"
run "$script" --herdr-status alpha
check 'status: box, lock, check, versions' \
    sh -c 'for l in "Box: alpha (running)" "Maintenance: no" "Herdr connections: 0" "Security check: passed" "Box herdr-core: herdr-core 0.1.23" "Host herdr-core: herdr-core 0.1.23"; do case $1 in *"$l"*) ;; *) exit 1;; esac; done' sh "$out"
check 'status: registration' has "$out" 'Herdr machine: alpha (connected, hc 0.1.23)'
run "$script" --herdr-status beta
check 'status: why it is not connected' has "$out" 'Herdr machine: beta (unreachable, hc 0.1.22): beta is stopped'
run "$script" --herdr-status gamma
check 'status: not registered' has "$out" 'not registered (airtight-box --herdr-add gamma)'
make_box bad status:Seccomp=0
run "$script" --herdr-status bad
check 'status: failed security check' has "$out" 'Security check: FAILED'
run "$script" --herdr-remove alpha
check 'remove: only the registration made by airtight-box' \
    test "$rc" = 0 -a "$(jq -c '[.machines[].name]' "$FAKE_HERDR/machines.json")" = '["beta","manual","vps"]'
run "$script" --herdr-remove beta
check 'remove: also through another copy of the script' \
    test "$rc" = 0 -a "$(jq -c '[.machines[].name]' "$FAKE_HERDR/machines.json")" = '["manual","vps"]'
run "$script" --herdr-remove alpha
check 'remove: nothing left to remove' test "$rc" = 0
check 'remove: says so' has "$out" 'No Herdr machine reaches alpha'
run "$script" --herdr-remove deleted-box
check 'remove: works for a box that no longer exists' test "$rc" = 0

printf '# completion\n'
complete_words() {
    bash -c 'source <("$1" --completion bash); shift; COMP_WORDS=("$@"); COMP_CWORD=$(($# - 1)); _airtight_box_complete; printf "%s\n" "${COMPREPLY[@]}"' \
        _ "$script" "$@"
}
check 'completes --herdr-status' test "$(complete_words airtight-box --herdr-st)" = --herdr-status
check 'does not offer --herdr-via' test -z "$(complete_words airtight-box --herdr-v)"
check 'completes box names after --herdr-add' has "$(complete_words airtight-box --herdr-add al)" alpha

printf '\n%d passed, %d failed\n' "$passed" "$failed"
(( failed == 0 ))
