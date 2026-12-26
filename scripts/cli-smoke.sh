#!/usr/bin/env bash
# stiva CLI smoke tests — the only coverage src/main.cyr can have.
#
# main.cyr calls its own main() and exits with the result, so it
# cannot be included in a .tcyr unit: any test file that included it would run
# the CLI and exit before reaching its own assertions. Every other module is
# covered by `cyrius test tests/`; the CLI handlers are covered here or not at
# all. That gap is not theoretical — the v3.0.7 §C work shipped `logs` and
# `get_rootfs` resolving the container NAME where they needed the ID, and only a
# binary smoke test caught it.
#
# Usage:  ./scripts/cli-smoke.sh [path/to/stiva]
# Exits non-zero on the first failure, so it is CI-usable.

set -u

STIVA="${1:-build/stiva}"
if [ ! -x "$STIVA" ]; then
    echo "error: $STIVA is not executable — build it first:" >&2
    echo "  cyrius build src/main.cyr build/stiva" >&2
    exit 2
fi
STIVA="$(cd "$(dirname "$STIVA")" && pwd)/$(basename "$STIVA")"

ROOT="$(mktemp -d)"
WORK="$(mktemp -d)"
export STIVA_ROOT="$ROOT"
ODD=""
# As root every container that is left in a data root has its overlay mounted.
drop_root () {
    local m
    for m in "$1"/containers/*/merged; do umount "$m" 2>/dev/null; done
    rm -rf "$1"
}
cleanup () { drop_root "$ROOT"; rm -rf "$WORK" ${ODD:+"$ODD"}; }
trap cleanup EXIT

PASS=0
FAIL=0
SKIP=0

ok ()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad ()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; printf '       %s\n' "$2"; }
# A skip is counted and printed, because a quietly-skipped test reads like a pass.
skip () { SKIP=$((SKIP + 1)); printf '  skip %s\n' "$1"; }

# assert_contains <label> <needle> <haystack>
assert_contains () {
    case "$3" in
        *"$2"*) ok "$1" ;;
        *)      bad "$1" "expected to contain '$2', got: $(printf '%s' "$3" | head -3 | tr '\n' '|')" ;;
    esac
}

# assert_absent <label> <needle> <haystack>
assert_absent () {
    case "$3" in
        *"$2"*) bad "$1" "expected NOT to contain '$2'" ;;
        *)      ok "$1" ;;
    esac
}

# assert_exit <label> <expected-code> <actual-code>
assert_exit () {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected exit $2, got $3"; fi
}

# Run stiva with stderr folded in; INFO log lines are dropped so assertions see
# only the command's own output.
run () { "$STIVA" "$@" 2>&1 | grep -vE '^\[[0-9]+\] \[(INFO|DEBUG|WARN)\]'; }

group () { printf '\n=== %s ===\n' "$1"; }

# File $2 of container $1's rootfs: flattened for a user, an overlay for root.
in_rootfs () {
    local r="$ROOT/containers/$1/rootfs"
    [ -d "$r" ] || r="$ROOT/containers/$1/merged"
    cat "$r/$2" 2>/dev/null
}

# The host's pid of `/bin/stay <tag>`, whoever its parent is, or nothing and 1. Asked
# of /proc and not of stiva: an OCI runtime that was killed leaves its container
# running, and stiva's record names only one of the two.
stay_pid () {
    local p a b
    for p in /proc/[0-9]*/cmdline; do
        { IFS= read -r -d '' a && IFS= read -r -d '' b; } 2>/dev/null <"$p" || continue
        if [ "$a" = /bin/stay ] && [ "$b" = "$1" ]; then
            p="${p%/cmdline}"
            printf '%s\n' "${p#/proc/}"
            return 0
        fi
    done
    return 1
}
# Up to five seconds for that process to appear, or to go.
stay_runs () { for _ in $(seq 50); do stay_pid "$1" >/dev/null && return 0; sleep 0.1; done; return 1; }
stay_gone () { for _ in $(seq 50); do stay_pid "$1" >/dev/null || return 0; sleep 0.1; done; return 1; }
# The namespaces a process is in, as the host sees them. The process backend's
# rootfs has no /proc, so the payload could not say.
namespaces () { for n in user mnt pid net uts ipc; do readlink "/proc/$1/ns/$n"; done; }

# pause_check <label> <container> <its payload's pid>
#
# What is written to a cgroup applies to everything in it, so `pause` refuses one that holds anything
# but the container. Which of the two this container has is the kernel's to say. stiva makes none, and
# runc does where the user's own is delegated. Answers 1 where it had to refuse.
pause_check () {
    local cg
    cg="/sys/fs/cgroup$(sed -n 's/^0:://p' "/proc/$3/cgroup")"
    if [ "$(cat "$cg/cgroup.procs" 2>/dev/null)" != "$3" ]; then
        assert_contains "$1: pause refuses a cgroup it shares" "shares its cgroup" "$(run pause "$2")"
        return 1
    fi
    assert_contains "$1: stats counts the container alone" "PIDs:         1 " "$(run stats "$2")"
    "$STIVA" pause "$2" >/dev/null 2>&1
    assert_exit "$1: pause works on a cgroup of its own" 0 "$?"
    if frozen_is 1 "$cg"; then ok "$1: and the kernel has frozen it"
    else bad "$1: and the kernel has frozen it" "$(tr '\n' ' ' < "$cg/cgroup.events")"; fi
    "$STIVA" unpause "$2" >/dev/null 2>&1
    assert_exit "$1: unpause works" 0 "$?"
    if frozen_is 0 "$cg"; then ok "$1: and it runs again"
    else bad "$1: and it runs again" "$(tr '\n' ' ' < "$cg/cgroup.events")"; fi
    return 0
}
# Up to five seconds for cgroup $2 to be frozen (1) or not (0).
frozen_is () { for _ in $(seq 50); do grep -q "^frozen $1$" "$2/cgroup.events" && return 0; sleep 0.1; done; return 1; }

# ── fixture: a tiny image ────────────────────────────────
# Since v3.0.14 containers run INSIDE their rootfs, so a payload must exist in
# the IMAGE — a host path like /bin/sleep is no longer reachable. Build static
# binaries into the fixture; skip the run-dependent groups if there is no
# compiler rather than pretending to test them.
mkdir -p "$WORK/rootfs/bin"
echo 'hello-from-the-image' > "$WORK/rootfs/greeting.txt"
HAVE_PAYLOAD=0
if command -v cc >/dev/null 2>&1; then
    # `sleeper` doubles as the short-run payload — invoked with an argument it
    # exits immediately, so it serves both the run and detach groups.
    #
    # A SECOND binary is fine now. It was not before: two static binaries push
    # the layer past 1 MiB, and every layer over that boundary was written as
    # corrupt gzip until the batch-encoder defect was fixed (see the 3.0.14
    # CHANGELOG). Two payloads here therefore also regression-test that fix on
    # a real image.
    printf '#include <unistd.h>\nint main(int argc,char**argv){if(argc<2)sleep(30);return 0;}\n' > "$WORK/s.c"
    printf '#include <unistd.h>\nint main(void){write(1,"to-stdout\\n",10);write(2,"to-stderr\\n",10);return 3;}\n' > "$WORK/e.c"
    # `argvp` prints each argument it received between brackets, so a test reads
    # what the payload observed rather than what the spec carried.
    printf '#include <stdio.h>\nint main(int c,char**v){for(int i=1;i<c;i++)printf("[%%s]",v[i]);putchar(10);return 0;}\n' > "$WORK/a.c"
    # `secprobe` prints what the kernel says of the payload, through prctl because
    # the process backend's rootfs has no /proc. Given an argument it tries a mount,
    # which exits 1 if it merely fails: 159 can only be a filter's kill.
    printf '#include <stdio.h>\n#include <sys/mount.h>\n#include <sys/prctl.h>\nint main(int c,char**v){if(c>1)return mount("t","/","tmpfs",0,0)?1:0;printf("seccomp=%%d nnp=%%d\\n",prctl(PR_GET_SECCOMP,0,0,0,0),prctl(PR_GET_NO_NEW_PRIVS,0,0,0,0));return 0;}\n' > "$WORK/p.c"
    # `report` prints what a payload was handed: its working directory, two
    # variables and its arguments, so a test reads what reached it, not a spec.
    printf '#include <stdio.h>\n#include <stdlib.h>\n#include <unistd.h>\nstatic const char*g(const char*k){const char*v=getenv(k);return v?v:"-";}\nint main(int c,char**v){char d[256];if(!getcwd(d,256))d[0]=0;printf("cwd=%%s FOO=%%s BAR=%%s",d,g("FOO"),g("BAR"));for(int i=1;i<c;i++)printf(" [%%s]",v[i]);puts("");return 0;}\n' > "$WORK/r.c"
    # `stay` stays. It is given a tag, so a test can find that very process.
    printf '#include <unistd.h>\nint main(void){sleep(60);return 0;}\n' > "$WORK/n.c"
    if cc -static -o "$WORK/rootfs/bin/sleeper" "$WORK/s.c" 2>/dev/null \
       && cc -static -o "$WORK/rootfs/bin/errw" "$WORK/e.c" 2>/dev/null \
       && cc -static -o "$WORK/rootfs/bin/argvp" "$WORK/a.c" 2>/dev/null \
       && cc -static -o "$WORK/rootfs/bin/secprobe" "$WORK/p.c" 2>/dev/null \
       && cc -static -o "$WORK/rootfs/bin/stay" "$WORK/n.c" 2>/dev/null \
       && cc -static -o "$WORK/rootfs/bin/report" "$WORK/r.c" 2>/dev/null; then
        HAVE_PAYLOAD=1
    fi
fi
tar -cf "$WORK/rf.tar" -C "$WORK/rootfs" .

# ── what this host can run ───────────────────────
# Asked of the HOST, and never of stiva. A gate of "did `stiva run` work" turns a
# broken `run` into a green skip, so these are what stiva depends on, tested with
# no stiva in the way: past them a failure is stiva's. `unshare -Urm` is the test
# because both the process backend and rootless runc need a mount namespace inside
# a user namespace, and Ubuntu's AppArmor restriction lets the unshare through and
# denies the mount, so a bare `unshare -U` would read as fine.
HAVE_USERNS=0
if unshare -Urm true 2>/dev/null; then HAVE_USERNS=1; fi
HAVE_OCI=0
for rt in /usr/local/bin/runc /usr/bin/runc /usr/local/bin/crun /usr/bin/crun; do
    if [ -x "$rt" ]; then HAVE_OCI=1; fi
done
CAN_RUN=0
WHY_NOT='no static compiler for an in-image payload'
if [ "$HAVE_PAYLOAD" -eq 1 ]; then
    if [ "$HAVE_USERNS" -eq 1 ]; then CAN_RUN=1; else WHY_NOT='this host refuses user namespaces'; fi
fi

group "version + help"
out="$(run --version)"
assert_contains "--version reports a semver" "OCI container runtime" "$out"
out="$(run --help)"
assert_contains "--help lists commands" "pull" "$out"

group "import + images"
out="$(run import "$WORK/rf.tar" demo v1)"
assert_contains "import prints the image id" "sha256:" "$out"
IMG_ID="$(printf '%s' "$out" | tail -1)"
out="$(run images)"
assert_contains "images lists the imported ref" "local/demo:v1" "$out"

group "completions (cmdit-driven)"
out="$(run completions bash)"
assert_contains "bash script has the complete builtin" "complete -F" "$out"
assert_contains "bash script carries the verb list" "local verbs=" "$out"
# Driven by cmdit's verb table, so every registered verb must appear — this is
# what a hand-maintained list would silently drift from.
for v in pull push run ps stop rm images tag import export save load convert; do
    assert_contains "  completions mention '$v'" "$v" "$out"
done
if command -v bash >/dev/null 2>&1; then
    if printf '%s' "$out" | bash -n - 2>/dev/null; then
        ok "bash accepts the generated script (bash -n)"
    else
        bad "bash accepts the generated script (bash -n)" "syntax error"
    fi
else
    skip "bash completions (no bash here)"
fi
if command -v zsh >/dev/null 2>&1; then
    if run completions zsh | zsh -n - 2>/dev/null; then
        ok "zsh accepts the generated script (zsh -n)"
    else
        bad "zsh accepts the generated script (zsh -n)" "syntax error"
    fi
else
    skip "zsh completions (no zsh here)"
fi
out="$(run completions fish)"
assert_contains "fish script uses __fish_use_subcommand" "__fish_use_subcommand" "$out"
"$STIVA" completions elvish >/dev/null 2>&1; rc=$?
assert_exit "unsupported shell exits USAGE" 2 "$rc"
# Nothing may reach stdout for an unsupported shell — a half-written script
# redirected into a completions file would be worse than none.
out="$("$STIVA" completions elvish 2>/dev/null)"
if [ -z "$out" ]; then ok "unsupported shell writes nothing to stdout"
else bad "unsupported shell writes nothing to stdout" "got: $out"; fi

group "run + ps"
if [ "$HAVE_PAYLOAD" -eq 1 ]; then
    run run --name c1 local/demo:v1 "/bin/sleeper now" >/dev/null 2>&1
else
    run run --name c1 local/demo:v1 /nonexistent >/dev/null 2>&1
fi
out="$(run ps --all)"
assert_contains "ps --all shows the container" "c1" "$out"
assert_contains "ps --all shows its image" "local/demo:v1" "$out"

group "rename"
out="$(run rename c1 c2)"
assert_contains "rename echoes the new name" "c2" "$out"
# Assert on the NAME column only. Matching the whole `ps` table for "c1" is
# flaky: the row carries a 32-hex container ID, and "c1" is a valid hex bigram
# — measured ~11% false failures per run.
names="$(run ps --all | awk -F'\t' 'NR>1 {print $4}')"
assert_contains "ps reflects the rename" "c2" "$names"
assert_absent  "the old name is gone" "c1" "$names"
"$STIVA" rename c2 >/dev/null 2>&1; rc=$?
assert_exit "rename with one arg exits USAGE" 2 "$rc"

group "kill / top on a stopped container"
# Both must REFUSE with a message rather than failing silently — a bare
# non-zero exit with no output is the failure mode this group exists to catch.
out="$(run kill c2)"; rc=$?
assert_contains "kill on a stopped container explains itself" "not running" "$out"
out="$(run top c2)"
assert_contains "top on a stopped container explains itself" "not running" "$out"
out="$(run kill c2 -s 99)"
assert_contains "kill rejects an out-of-range signal" "out of range" "$out"
out="$(run kill)"
assert_contains "kill with no container reports it" "missing required argument" "$out"

group "cp guards"
# A ':' is legal in a Linux filename, so an unambiguous host path must never be
# read as <container>:<path>.
out="$(run cp /tmp/nonexistent-a:b/f.txt "$WORK/out.txt")"
assert_absent "an absolute host path with ':' is not split" "container not found" "$out"
out="$(run cp c2:../../../../../../../tmp/ESCAPED "$WORK/e.txt")"
assert_contains "cp refuses a container path with .." "escapes the container root" "$out"
out="$(run cp "$WORK/in0.txt" "c2:")"
assert_contains "cp refuses an empty container path" "empty path" "$out"

group "cp"
echo 'from-the-host' > "$WORK/in.txt"
echo x > "$WORK/in0.txt"
out="$(run cp "$WORK/in.txt" c2:/incoming.txt)"
assert_contains "cp host->container echoes the destination" "incoming.txt" "$out"
C2ID="$(run ps -a | awk -F'\t' '$4=="c2" {print $1}')"
assert_contains "and the file is in the container's rootfs" "from-the-host" "$(in_rootfs "$C2ID" incoming.txt)"
out="$(run cp c2:/incoming.txt "$WORK/back.txt")"
assert_contains "cp container->host echoes the destination" "back.txt" "$out"
if [ -f "$WORK/back.txt" ] && [ "$(cat "$WORK/back.txt")" = "from-the-host" ]; then
    ok "cp round-trips the file contents"
else
    bad "cp round-trips the file contents" "got: $(cat "$WORK/back.txt" 2>/dev/null)"
fi
out="$(run cp c2:/a c2:/b)"
assert_contains "cp refuses two container sides" "only one side" "$out"
out="$(run cp /tmp/a /tmp/b)"
assert_contains "cp refuses zero container sides" "must be" "$out"

group "an overlay rootfs"
# Where stiva may mount, which a user namespace of its own may, a container's rootfs is an overlay. The
# process that mounted it has ended by the time another verb wants it.
cat > "$WORK/overlay.sh" <<'OVERLAY'
q () { "$STIVA" "$@" 2>/dev/null; }
mounts () { grep -c " $STIVA_ROOT/" /proc/self/mounts; }
export STIVA_ROOT="$1/ovl"
mkdir "$STIVA_ROOT"
q import "$1/rf.tar" demo v1 >/dev/null
q run --name ov1 local/demo:v1 /bin/sleeper now >/dev/null
q run --name ov2 local/demo:v1 /bin/sleeper now >/dev/null
echo "mounted $(mounts)"
q cp ov1:/greeting.txt "$1/ov-out.txt" >/dev/null; echo "out $(cat "$1/ov-out.txt")"
echo into-the-overlay > "$1/ov-in.txt"
q cp "$1/ov-in.txt" ov1:/ov-in.txt >/dev/null; echo "diff $(q diff ov1 | grep ov-in)"
q export ov1 "$1/ov.tar" >/dev/null; echo "tar $(tar -xOf "$1/ov.tar" ./ov-in.txt ov-in.txt 2>/dev/null)"
q rm ov1 >/dev/null; echo "rm $(mounts) $(ls "$STIVA_ROOT/containers" | wc -l)"
# What a reboot leaves: the directory, and no mount on it.
umount "$STIVA_ROOT"/containers/*/merged
q export ov2 "$1/gone.tar" >/dev/null; echo "gone $? $(mounts) $(ls "$1" | grep -c gone)"
q run --name ov3 local/demo:v1 /bin/sleeper now >/dev/null; echo "again $(mounts)"
q prune >/dev/null; echo "prune $(mounts) $(ls "$STIVA_ROOT/containers" | wc -l)"
# Here stiva is uid 0, and owns no namespace but its own. The process backend leaves a container three of
# those stiva is in, and joining one of them again is refused.
q import "$1/rf.tar" demo v1 >/dev/null
q run -d --backend process --name ov4 local/demo:v1 /bin/sleeper >/dev/null
echo "exec $(q exec ov4 /bin/errw)"
q kill ov4 -s 9 >/dev/null; q prune >/dev/null
OVERLAY
OWN_NS="--user --map-root-user --mount"
if [ "$(id -u)" -eq 0 ]; then OWN_NS="--mount"; fi
# shellcheck disable=SC2086
out="$(STIVA="$(realpath "$STIVA")" unshare $OWN_NS bash "$WORK/overlay.sh" "$WORK" 2>&1)"
case "$out" in
*"mounted 2"*)
    assert_contains "cp reads from it" "out hello-from-the-image" "$out"
    assert_contains "cp writes to it, and diff shows that" "diff A /ov-in.txt" "$out"
    assert_contains "export archives it" "tar into-the-overlay" "$out"
    assert_contains "rm unmounts it and removes the directory" "rm 1 1" "$out"
    assert_contains "without its mount there is no empty archive" "gone 1 0 0" "$out"
    assert_contains "prune unmounts and removes too" "again 1|prune 0 0" "$(printf '%s' "$out" | tr '\n' '|')"
    if ! command -v nsenter >/dev/null 2>&1; then
        skip "exec as uid 0 of a user namespace (no nsenter here)"
    else
        assert_contains "exec works for uid 0 of a user namespace" "exec to-stdout" "$out"
    fi ;;
*)  skip "an overlay rootfs (no overlay mount here: $(printf '%s' "$out" | head -1))" ;;
esac

group "several at once"
# Every command is a process of its own, and they share one store. The first runs of an image unpack
# its layers, and each used to clear away what another had half written.
MANY="$WORK/many"
mkdir "$MANY"
if [ "$CAN_RUN" -eq 1 ]; then
    STIVA_ROOT="$MANY" "$STIVA" import "$WORK/rf.tar" demo v1 >/dev/null 2>&1
    for i in 1 2 3 4 5 6 7 8; do
        STIVA_ROOT="$MANY" "$STIVA" run local/demo:v1 -- /bin/argvp "whole" >"$WORK/many.$i" 2>/dev/null &
    done
    wait
    assert_exit "eight first runs of an image all run it" 8 "$(cat "$WORK"/many.[1-8] | grep -cF '[whole]')"
else
    skip "first runs at once ($WHY_NOT)"
fi
# Each read the index and wrote it back with its own image in it, and exited 0.
for i in 1 2 3 4 5 6 7 8; do
    mkdir "$WORK/many-rf$i"
    echo "$i" > "$WORK/many-rf$i/f"
    tar -cf "$WORK/many$i.tar" -C "$WORK/many-rf$i" .
done
for i in 1 2 3 4 5 6 7 8; do
    STIVA_ROOT="$MANY" "$STIVA" import "$WORK/many$i.tar" "many$i" v1 >/dev/null 2>&1 &
done
wait
assert_exit "eight imports at once are eight images" 8 "$(STIVA_ROOT="$MANY" run images | grep -c 'local/many')"
# What another process has stored for an image that the index does not name yet is not garbage. Holding
# the lock that such a process holds stands in for one that takes its time.
if command -v flock >/dev/null 2>&1; then
    echo junk > "$MANY/blobs/sha256/$(printf junk | sha256sum | cut -d' ' -f1)"
    out="$(STIVA_ROOT="$MANY" flock -s "$MANY/.store.lock" "$STIVA" gc 2>&1)"
    assert_exit "gc beside a pull fails" 1 "$?"
    assert_contains "and says why" "another stiva is adding an image" "$out"
    assert_contains "and by itself it collects" "Removed 1 unreferenced" "$(STIVA_ROOT="$MANY" run gc)"
else
    skip "gc beside a pull (no flock here)"
fi
drop_root "$MANY"

group "a data root however it is spelled"
# A runtime runs in its bundle and compares paths as text, so one of these reached it as another place or
# as a rootfs that its own mounts are outside of. `run -d` then printed an id for a payload that never
# ran, which is why its log is read. All of them name one root, and so find each other's containers.
#
# spelled <label> <backend> <STIVA_ROOT> [--root <root>]
spelled () {
    local label="$1: $2" how="$2" env="$3" id="" got=""
    shift 3
    n=$((n + 1))
    out="$(cd "$WORK" && STIVA_ROOT="$env" "$STIVA" "$@" run --backend "$how" local/demo:v1 -- /bin/argvp "front $n" 2>&1)"
    assert_contains "$label: run" "[front $n]" "$out"
    id="$(cd "$WORK" && STIVA_ROOT="$env" "$STIVA" "$@" run -d --backend "$how" local/demo:v1 -- /bin/argvp "back $n" 2>/dev/null)"
    # The id was printed when the payload had started, and it writes a moment later.
    for _ in $(seq 50); do
        got="$(cat "$WORK/rel/containers/${id:-none}/container.log" 2>/dev/null)"
        case "$got" in *"[back $n]"*) break ;; esac
        sleep 0.1
    done
    assert_contains "$label: run -d" "[back $n]" "$got"
}
if [ "$CAN_RUN" -eq 1 ]; then
    n=0
    ln -s rel "$WORK/rel-link"
    ln -s "$WORK" "$WORK/here"
    (cd "$WORK" && "$STIVA" --root ./rel/ import rf.tar demo v1) >/dev/null 2>&1
    for how in oci process; do
        if [ "$how" = oci ] && [ "$HAVE_OCI" -eq 0 ]; then
            skip "data roots on the OCI backend (no runc or crun here)"
            continue
        fi
        spelled "rel" "$how" /nonexistent --root rel
        spelled "./rel" "$how" /nonexistent --root ./rel
        spelled "rel/" "$how" /nonexistent --root rel/
        spelled "an absolute path" "$how" /nonexistent --root "$WORK/rel"
        spelled "an absolute path and a slash" "$how" /nonexistent --root "$WORK/rel/"
        spelled "a symlink" "$how" /nonexistent --root rel-link
        spelled "below a symlink" "$how" /nonexistent --root "$WORK/here/rel"
        spelled "STIVA_ROOT=./rel" "$how" ./rel
        spelled "STIVA_ROOT is a symlink and a slash" "$how" "$WORK/rel-link/"
        if command -v nsenter >/dev/null 2>&1; then
            (cd "$WORK" && "$STIVA" --root ./rel run -d --backend "$how" --name "s-$how" local/demo:v1 -- /bin/stay "s$$-$how") >/dev/null 2>&1
            assert_contains "$how: exec by another spelling of the root" "to-stdout" "$("$STIVA" --root "$WORK/rel-link/" exec "s-$how" /bin/errw 2>/dev/null)"
            "$STIVA" --root "$WORK/rel" kill "s-$how" -s 9 >/dev/null 2>&1
        else
            skip "$how: exec by another spelling of the root (no nsenter here)"
        fi
    done
    # A name that config.json cannot hold. There is no id for what cannot start.
    if [ "$HAVE_OCI" -eq 1 ]; then
        BAD="$WORK/$(printf 'not-utf8-\377')"
        "$STIVA" --root "$BAD" import "$WORK/rf.tar" demo v1 >/dev/null 2>&1
        out="$("$STIVA" --root "$BAD" run -d --backend oci local/demo:v1 -- /bin/argvp x 2>"$WORK/bad.err")"; rc=$?
        assert_exit "a root that an OCI runtime cannot take fails" 1 "$rc"
        assert_exit "and prints no id" 0 "${#out}"
        assert_contains "and says why" "no absolute path to give an OCI runtime" "$(cat "$WORK/bad.err")"
        drop_root "$BAD"
    fi
    drop_root "$WORK/rel"
else
    skip "data roots ($WHY_NOT)"
fi

group "logs --follow"
# -f must TERMINATE once the container is no longer running, the way
# `docker logs -f` does; a follow that hangs on a stopped container would wedge
# any script that uses it. The timeout is the assertion.
timeout 15 "$STIVA" logs c2 --follow >/dev/null 2>&1; rc=$?
assert_exit "logs --follow terminates on a stopped container" 0 "$rc"
out="$(run logs c2 --follow --scan)"
assert_contains "--follow refuses --scan" "cannot be combined" "$out"
out="$(run logs no-such-container --follow)"
assert_contains "--follow on an unknown container reports it" "not found" "$out"

group "events"
# By now the script has run a container and renamed it, so the log under
# $STIVA_ROOT holds at least a created + started pair.
out="$(run events)"
assert_contains "events replays the lifecycle log" '"event":"created"' "$out"
assert_contains "events records the start" '"event":"started"' "$out"
# One JSON object per line, verbatim — `stiva events | jq` is the point of the
# verb, so no "[HH:MM:SS] " prefix may creep in front of the payload.
first="$(run events | head -1)"
case "$first" in
    '{'*'}') ok "each line is a bare JSON object" ;;
    *)       bad "each line is a bare JSON object" "got: $first" ;;
esac
assert_contains "events stamps a wall-clock ts" '"ts":1' "$first"

n="$("$STIVA" events -n 1 2>/dev/null | wc -l)"
assert_exit "--count bounds the output" 1 "$n"
n="$("$STIVA" events --since "$(( $(date +%s) + 3600 ))" 2>/dev/null | wc -l)"
assert_exit "--since in the future matches nothing" 0 "$n"
n="$("$STIVA" events --until "$(( $(date +%s) - 3600 ))" 2>/dev/null | wc -l)"
assert_exit "--until in the past matches nothing" 0 "$n"
out="$(run events --since 200 --until 100)"
assert_contains "an inverted window is refused, not silently empty" "window is empty" "$out"
"$STIVA" events --since 200 --until 100 >/dev/null 2>&1; rc=$?
assert_exit "  and exits USAGE" 2 "$rc"
out="$(run events -n -1)"
assert_contains "a negative bound is refused" "must not be negative" "$out"

# The plain form must always terminate, and each -f terminator must actually
# terminate: an `events` that hangs is exactly the failure this verb was
# blocked on. The timeouts are the assertions.
timeout 15 "$STIVA" events >/dev/null 2>&1; rc=$?
assert_exit "events without -f terminates" 0 "$rc"
timeout 15 "$STIVA" events -f -n 1 >/dev/null 2>&1; rc=$?
assert_exit "--follow terminates on --count" 0 "$rc"
timeout 15 "$STIVA" events -f --until "$(( $(date +%s) - 3600 ))" >/dev/null 2>&1; rc=$?
assert_exit "--follow terminates on a past --until" 0 "$rc"

# A follower in one process must see events published by another — the whole
# reason this is a file and not the in-process pubsub bus.
FOLLOW_ROOT="$(mktemp -d)"
( STIVA_ROOT="$FOLLOW_ROOT" timeout 20 "$STIVA" events -f -n 2 >"$WORK/follow.out" 2>/dev/null ) &
follow_pid=$!
sleep 1
STIVA_ROOT="$FOLLOW_ROOT" "$STIVA" import "$WORK/rf.tar" followed v1 >/dev/null 2>&1
STIVA_ROOT="$FOLLOW_ROOT" "$STIVA" run local/followed:v1 /bin/true >/dev/null 2>&1
wait "$follow_pid"; rc=$?
assert_exit "a cross-process follow terminates on its count" 0 "$rc"
assert_contains "and saw the other process's events" '"event":"created"' "$(cat "$WORK/follow.out")"
drop_root "$FOLLOW_ROOT"

# An empty root reports itself on stderr and leaves stdout clean, so a
# `stiva events > file` on a fresh host produces an empty file, not a message.
EMPTY_ROOT="$(mktemp -d)"
out="$(STIVA_ROOT="$EMPTY_ROOT" "$STIVA" events 2>&1 >/dev/null)"
assert_contains "an empty root explains itself on stderr" "no lifecycle events" "$out"
out="$(STIVA_ROOT="$EMPTY_ROOT" "$STIVA" events 2>/dev/null)"
if [ -z "$out" ]; then ok "and writes nothing to stdout"
else bad "and writes nothing to stdout" "got: $out"; fi
rm -rf "$EMPTY_ROOT"

# STIVA_EVENTS=off must actually stop the writes.
OFF_ROOT="$(mktemp -d)"
STIVA_ROOT="$OFF_ROOT" "$STIVA" import "$WORK/rf.tar" quiet v1 >/dev/null 2>&1
STIVA_ROOT="$OFF_ROOT" STIVA_EVENTS=off "$STIVA" run local/quiet:v1 /bin/true >/dev/null 2>&1
if [ -f "$OFF_ROOT/events.jsonl" ]; then
    bad "STIVA_EVENTS=off writes no event log" "events.jsonl exists"
else
    ok "STIVA_EVENTS=off writes no event log"
fi
drop_root "$OFF_ROOT"

group "run -d (detached)"
if [ "$CAN_RUN" -eq 0 ]; then
    skip "run -d ($WHY_NOT)"
else
# The whole point of detach: the call returns while the process keeps running,
# and the state survives into a DIFFERENT stiva process. /bin/sleep is a host
# binary on purpose — see the rootfs caveat in docs/cli.md.
out="$(run run -d --name detached1 local/demo:v1 /bin/sleeper)"
DID="$(printf '%s' "$out" | tail -1)"
case "$DID" in
    [0-9a-f]*) ok "run -d returns a container id immediately" ;;
    *)         bad "run -d returns a container id immediately" "got: $out" ;;
esac
sleep 1
names="$(run ps | awk -F'\t' 'NR>1 {print $4}')"
assert_contains "a NEW process still sees it Running" "detached1" "$names"
DPID="$(python3 -c "
import json,sys
d=json.load(open('$ROOT/state.json'))
cs = d if isinstance(d, list) else d.get('containers', [])
print(next((c['pid'] for c in cs if c.get('name')=='detached1'), 0))" 2>/dev/null || echo 0)"
if [ "${DPID:-0}" -gt 0 ] && kill -0 "$DPID" 2>/dev/null; then
    ok "the detached process is genuinely alive"
else
    bad "the detached process is genuinely alive" "pid=$DPID"
fi
# stop from a different process has no in-memory handle — it must fall back to
# signalling the recorded pid, or the record says Stopped while the process runs.
run stop detached1 >/dev/null 2>&1
sleep 1
if [ "${DPID:-0}" -gt 0 ] && kill -0 "$DPID" 2>/dev/null; then
    bad "cross-process stop actually kills the process" "pid $DPID still alive"
else
    ok "cross-process stop actually kills the process"
fi
names="$(run ps | awk -F'\t' 'NR>1 {print $4}')"
assert_absent "and ps no longer reports it Running" "detached1" "$names"
fi

group "build"
# A base to derive from, then a Stivafile that copies a file into it. The
# decisive check is that the built image RUNS the copied payload — an image
# whose layer never made it into the rootfs still lists fine in `images`.
mkdir -p "$WORK/bctx/payload"
printf 'from-the-build-layer\n' > "$WORK/bctx/payload/marker.txt"
cat > "$WORK/Stivafile" <<'STIVAFILE'
[image]
base = "local/smokebase:v1"
name = "smokebuilt"
tag = "v1"

[[steps]]
type = "copy"
source = "payload"
destination = "/payload"

[[steps]]
type = "env"
key = "SMOKE"
value = "yes"

[config]
workdir = "/payload"
STIVAFILE
mkdir -p "$WORK/bbase/etc"
printf 'smoke\n' > "$WORK/bbase/etc/os-release"
tar -cf "$WORK/bbase.tar" -C "$WORK/bbase" . 2>/dev/null
run import "$WORK/bbase.tar" smokebase v1 >/dev/null 2>&1

out="$(run build -f "$WORK/Stivafile" -c "$WORK/bctx")"
assert_contains "build prints the image id" "sha256:" "$out"
out="$(run images)"
assert_contains "and the image is listed" "local/smokebuilt:v1" "$out"

# The copied file must be present in a container created from the built image.
run run --name builtc local/smokebuilt:v1 /bin/true >/dev/null 2>&1
BCID="$(run ps -a | awk -F'\t' '$4=="builtc" || $2=="builtc" {print $1}' | head -1)"
if [ -z "$BCID" ]; then BCID="$(run ps -a | tail -1 | awk '{print $1}')"; fi
if in_rootfs "$BCID" payload/marker.txt >/dev/null; then
    ok "the built layer's file is present in the container rootfs"
else
    bad "the built layer's file is present in the container rootfs" "no marker.txt under $BCID"
fi

# THE edit-rebuild-run loop. Two separate defects made this silently reuse the
# old bytes: a cache key that did not cover the source content, and an output
# ref carrying a digest, which made the digest-aware index dedup append a second
# entry under the same tag instead of moving it (so `run` kept resolving the
# original). Both are invisible in unit tests of a single build.
BUILT_ID_1="$(run build -f "$WORK/Stivafile" -c "$WORK/bctx" | tail -1)"
printf 'edited-in-place\n' > "$WORK/bctx/payload/marker.txt"
BUILT_ID_2="$(run build -f "$WORK/Stivafile" -c "$WORK/bctx" | tail -1)"
if [ -n "$BUILT_ID_1" ] && [ "$BUILT_ID_1" != "$BUILT_ID_2" ]; then
    ok "editing the context produces a different image"
else
    bad "editing the context produces a different image" "both builds gave $BUILT_ID_1"
fi
count="$(run images | grep -c 'local/smokebuilt:v1' || true)"
if [ "$count" = "1" ]; then
    ok "and the tag MOVES rather than duplicating"
else
    bad "and the tag MOVES rather than duplicating" "$count index entries for local/smokebuilt:v1"
fi
run run --name builtc2 local/smokebuilt:v1 /bin/true >/dev/null 2>&1
BCID2="$(run ps -a | tail -1 | awk '{print $1}')"
if in_rootfs "$BCID2" payload/marker.txt | grep -q 'edited-in-place'; then
    ok "and a container from the rebuilt tag sees the EDITED file"
else
    bad "and a container from the rebuilt tag sees the EDITED file" "stale or missing marker.txt"
fi

# A missing spec file must fail, not build an empty image.
out="$(run build -f "$WORK/nope.toml" -c "$WORK/bctx")"
assert_absent "a missing Stivafile does not print an image id" "sha256:" "$out"

# RUN steps are refused rather than silently emitting a marker-file layer.
cat > "$WORK/Stivafile.run" <<'STIVAFILE'
[image]
base = "local/smokebase:v1"
name = "smokerun"
tag = "v1"

[[steps]]
type = "run"
command = ["echo", "hi"]
STIVAFILE
out="$(run build -f "$WORK/Stivafile.run" -c "$WORK/bctx")"
assert_contains "a run step is refused with a reason" "not executed" "$out"
out="$(run images)"
assert_absent "and no image is indexed for it" "local/smokerun:v1" "$out"

# A repeated label or port once reached the config blob as a duplicate JSON key, which
# bayan 1.11.1 refuses whole: the build still printed an id, and only a read of the
# image failed. So the decisive check is deriving from it, which reads that blob.
cat > "$WORK/Stivafile.dup" <<'STIVAFILE'
[image]
base = "local/smokebase:v1"
name = "smokedup"
tag = "v1"

[[steps]]
type = "copy"
source = "payload"
destination = "/payload"

[[steps]]
type = "label"
key = "maintainer"
value = "first"

[[steps]]
type = "label"
key = "maintainer"
value = "second"

[config]
expose = [8080, 8080]
STIVAFILE
cat > "$WORK/Stivafile.child" <<'STIVAFILE'
[image]
base = "local/smokedup:v1"
name = "smokechild"
tag = "v1"

[[steps]]
type = "copy"
source = "payload"
destination = "/child"
STIVAFILE
out="$(run build -f "$WORK/Stivafile.dup" -c "$WORK/bctx")"
assert_contains "a repeated label and port still build" "sha256:" "$out"
out="$(run build -f "$WORK/Stivafile.child" -c "$WORK/bctx")"
assert_contains "and the image they built can be derived from" "sha256:" "$out"

group "arguments"
# Until kavach 3.14.3 stiva could only hand over one string, which was split on
# spaces and tabs: an argument could hold neither, and an empty one vanished, so
# `sh -c 'echo one; echo two'` ran `echo`. Each case reads what the payload received.
if [ "$CAN_RUN" -eq 1 ]; then
    TAB="$(printf '\t')"
    out="$(run run local/demo:v1 -- /bin/argvp "a  b" "" "c${TAB}d")"
    assert_contains "run keeps each argument whole" "[a  b][][c${TAB}d]" "$out"
    run run -d --name argd local/demo:v1 -- /bin/argvp "a  b" "" "c${TAB}d" >/dev/null 2>&1
    sleep 1
    out="$(run logs argd)"
    assert_contains "run -d keeps each argument whole" "[a  b][][c${TAB}d]" "$out"
    out="$(run run local/demo:v1 "/bin/argvp one two")"
    assert_contains "one quoted string is still a command line" "[one][two]" "$out"
else
    skip "arguments ($WHY_NOT)"
fi

group "confinement"
# What a payload reads from the kernel, on each path `run` can take. Through kavach
# 3.14.3 the OCI backend, the default where runc is installed, read seccomp=0 nnp=0
# and its mount succeeded, under every test here: they asserted the policy, and the
# spec dropped it. `exec` is left out: it has no filter yet (roadmap v3.2.3).
if [ "$CAN_RUN" -eq 1 ]; then
    out="$(run run local/demo:v1 /bin/secprobe)"
    assert_contains "the default path has both" "seccomp=2 nnp=1" "$out"
    out="$(run run --backend process local/demo:v1 /bin/secprobe)"
    assert_contains "process backend: a filter and no_new_privs" "seccomp=2 nnp=1" "$out"
    "$STIVA" run --backend process local/demo:v1 /bin/secprobe mount >/dev/null 2>&1
    assert_exit "process backend: a mount is killed" 159 "$?"
    run run -d --name confd local/demo:v1 /bin/secprobe >/dev/null 2>&1
    sleep 1
    out="$(run logs confd)"
    assert_contains "run -d: a filter and no_new_privs" "seccomp=2 nnp=1" "$out"
    if [ "$HAVE_OCI" -eq 1 ]; then
        out="$(run run --backend oci local/demo:v1 /bin/secprobe)"
        assert_contains "OCI backend: a filter and no_new_privs" "seccomp=2 nnp=1" "$out"
        "$STIVA" run --backend oci local/demo:v1 /bin/secprobe mount >/dev/null 2>&1
        assert_exit "OCI backend: a mount is killed, as the container's own exit" 159 "$?"
    else
        skip "confinement on the OCI backend (no runc or crun here)"
    fi
else
    skip "confinement ($WHY_NOT)"
fi

group "references"
# One rule for what a user may type. `tag` used to read `local/x` as a Hub user, so
# what it had just printed did not resolve, and `run` matched a stored name exactly.
out="$(run tag local/demo:v1 local/alias:v9)"
assert_contains "tag prints what it made" "local/alias:v9" "$out"
assert_contains "and images lists it as printed" "local/alias:v9" "$(run images)"
run tag demo:v1 bare:v8 >/dev/null 2>&1
assert_exit "tag takes a short source" 0 "$?"
out="$(run inspect alias:v9)"
assert_contains "inspect resolves a short name to an image" '"reference": "local/alias:v9"' "$out"
out="$(run inspect local/alias:v9)"
assert_contains "and the full one" '"image_config"' "$out"
out="$(run inspect no-such-thing)"
assert_contains "and still says so when there is neither" "not found" "$out"
"$STIVA" save alias:v9 "$WORK/alias.tar" >/dev/null 2>&1
assert_exit "save takes a short name" 0 "$?"
# rmi of a name removes that name. It went by id, so this used to delete the image
# under every other name as well, and sweep its blobs.
out="$(run rmi bare:v8)"
assert_contains "rmi of one name says so" "Untagged:" "$out"
assert_absent "and it is gone" "bare:v8" "$(run images)"
assert_contains "and the image keeps its other names" "local/alias:v9" "$(run images)"
assert_contains "all of them" "local/demo:v1" "$(run images)"
# Its last name takes the image, and that is reported as the deletion it is.
run tag demo:v1 local/last:v1 >/dev/null 2>&1
LAST_ROOT="$WORK/lastroot"
mkdir -p "$LAST_ROOT"
STIVA_ROOT="$LAST_ROOT" "$STIVA" import "$WORK/rf.tar" solo v1 >/dev/null 2>&1
out="$(STIVA_ROOT="$LAST_ROOT" "$STIVA" rmi solo:v1 2>&1 | grep -v '^\[[0-9]*\] \[')"
assert_contains "rmi of an image's last name reports the deletion" "Deleted:" "$out"
if [ "$CAN_RUN" -eq 1 ]; then
    out="$(run run alias:v9 /bin/argvp ok)"
    assert_contains "run takes a short name" "[ok]" "$out"
else
    skip "run by a short name ($WHY_NOT)"
fi

group "image config"
# What a real image carries, and neither `import` nor a Stivafile can write all of:
# a config rewritten into a saved archive, shaped as Docker writes one, nulls and all,
# and loaded back. Each case reads what the payload was handed, on each path `run` can
# take: the roadmap's rule, since `env` once shipped carried by a spec and read by nobody.
"$STIVA" save local/demo:v1 "$WORK/plain.tar" >/dev/null 2>&1
shape_image () {
    python3 - "$WORK/plain.tar" "$1" "$2" "$3" <<'PY'
import hashlib, io, json, sys, tarfile
src, dst, ref, conf = sys.argv[1:5]
with tarfile.open(src) as t:
    files = {m.name: t.extractfile(m).read() for m in t.getmembers() if m.isfile()}
def blob(digest):
    return files["blobs/sha256/" + digest.split(":")[1]]
def put(data):
    d = hashlib.sha256(data).hexdigest()
    files["blobs/sha256/" + d] = data
    return "sha256:" + d, len(data)
index = json.loads(files["index.json"])
desc = index["manifests"][0]
man = json.loads(blob(desc["digest"]))
cfg = json.loads(blob(man["config"]["digest"]))
cfg["config"] = json.loads(conf)
man["config"]["digest"], man["config"]["size"] = put(json.dumps(cfg).encode())
desc["digest"], desc["size"] = put(json.dumps(man).encode())
desc["annotations"] = {"org.opencontainers.image.ref.name": ref}
files["index.json"] = json.dumps(index).encode()
with tarfile.open(dst, "w") as t:
    for name, data in files.items():
        info = tarfile.TarInfo(name)
        info.size = len(data)
        t.addfile(info, io.BytesIO(data))
PY
    "$STIVA" load "$1" >/dev/null 2>&1
}
SHAPED='{"Entrypoint":null,"Cmd":["/bin/report","from-cmd"],"Env":["FOO=from-image","PATH=/opt/none:/bin"],"WorkingDir":"/made/by/image","User":"","Labels":null,"ExposedPorts":null}'
if [ "$CAN_RUN" -eq 1 ]; then
    shape_image "$WORK/shaped.tar" local/shaped:v1 "$SHAPED"
    assert_exit "a Docker-shaped config loads" 0 "$?"
    assert_contains "inspect shows what it says" "from-cmd" "$(run inspect shaped:v1)"
    for path in "--backend process" "default"; do
        flags=""
        [ "$path" = "default" ] || flags="$path"
        # shellcheck disable=SC2086
        out="$(run run $flags local/shaped:v1)"
        assert_contains "$path: Cmd runs with no command given" "[from-cmd]" "$out"
        assert_contains "$path: the image's Env reaches it" "FOO=from-image" "$out"
        assert_contains "$path: in the image's WorkingDir, made for it" "cwd=/made/by/image" "$out"
        # shellcheck disable=SC2086
        out="$(run run $flags local/shaped:v1 report bare)"
        assert_contains "$path: a bare name found on the image's PATH" "[bare]" "$out"
        assert_absent "$path: arguments replace Cmd" "from-cmd" "$out"
    done
    if [ "$HAVE_OCI" -eq 1 ]; then
        out="$(run run --backend oci local/shaped:v1)"
        assert_contains "OCI backend: all of it" "cwd=/made/by/image FOO=from-image BAR=- [from-cmd]" "$out"
    else
        skip "image config on the OCI backend (no runc or crun here)"
    fi
    run run -d --name cfgd local/shaped:v1 >/dev/null 2>&1
    sleep 1
    assert_contains "run -d: all of it" "cwd=/made/by/image FOO=from-image BAR=- [from-cmd]" "$(run logs cfgd)"

    # With no PATH in the image, `run -d img sleep 1` used to exit 127.
    run run -d --name barep local/demo:v1 report nopath >/dev/null 2>&1
    sleep 1
    assert_contains "a default PATH finds a bare name on run -d" "[nopath]" "$(run logs barep)"

    shape_image "$WORK/entry.tar" local/entry:v1 '{"Entrypoint":["/bin/report","fixed"],"Cmd":["default"]}'
    assert_contains "Entrypoint then Cmd" "[fixed] [default]" "$(run run local/entry:v1)"
    assert_contains "arguments replace Cmd, not Entrypoint" "[fixed] [mine]" "$(run run local/entry:v1 mine)"

    # Not applied yet, so it must say so rather than quietly run as root.
    shape_image "$WORK/user.tar" local/nobody:v1 '{"User":"nobody","Cmd":["/bin/report"]}'
    out="$("$STIVA" run local/nobody:v1 2>&1)"
    assert_contains "an image's User is not silently dropped" "runs as root" "$out"

    # A derived image keeps its base, and a step wins over it.
    mkdir -p "$WORK/dctx"
    cat > "$WORK/Derived" <<'STIVAFILE'
[image]
base = "shaped:v1"
name = "derived"
tag = "v1"

[[steps]]
type = "env"
key = "FOO"
value = "from-step"

[[steps]]
type = "env"
key = "BAR"
value = "from-step"
STIVAFILE
    "$STIVA" build -f "$WORK/Derived" -c "$WORK/dctx" >/dev/null 2>&1
    assert_exit "build derives from a short base name" 0 "$?"
    out="$(run run local/derived:v1)"
    assert_contains "a derived image keeps Cmd and WorkingDir" "cwd=/made/by/image" "$out"
    assert_contains "and takes its own steps over the base's Env" "FOO=from-step BAR=from-step [from-cmd]" "$out"
else
    skip "image config ($WHY_NOT)"
fi

group "output gate"
# A foreground container's output is its owner's. The gate used to quarantine at HIGH,
# and the text /bin/sh is HIGH, so a payload printing one failed with its output withheld
# and its exit status lost. It warns now, and still redacts. The key comes from the
# image's Env and not an argument, because the log line naming the command would hold
# an argument and the test could not say "nowhere".
KEY=AKIAIOSFODNN7EXAMPLE
if [ "$CAN_RUN" -eq 1 ]; then
    shape_image "$WORK/key.tar" local/haskey:v1 "{\"Env\":[\"FOO=$KEY\"],\"Cmd\":[\"/bin/report\",\"after\"]}"
    for path in "--backend process" "default"; do
        flags=""
        [ "$path" = "default" ] || flags="$path"
        # shellcheck disable=SC2086
        out="$("$STIVA" run $flags local/demo:v1 /bin/argvp /bin/show 2>&1)"
        assert_contains "$path: a shell path is printed" "[/bin/show]" "$out"
        assert_contains "$path: and warned about" "output scan: 1 finding(s), worst high" "$out"
        # shellcheck disable=SC2086
        "$STIVA" run $flags local/demo:v1 /bin/errw >/dev/null 2>&1
        assert_exit "$path: a payload's exit status survives" 3 "$?"
        # shellcheck disable=SC2086
        "$STIVA" run $flags local/demo:v1 /bin/argvp /bin/show >/dev/null 2>&1
        assert_exit "$path: flagged output is not a failure" 0 "$?"
        # shellcheck disable=SC2086
        out="$("$STIVA" run $flags local/haskey:v1 2>&1)"
        assert_absent "$path: a credential is on neither stream" "$KEY" "$out"
        assert_contains "$path: it is redacted" "FOO=[REDACTED:" "$out"
        assert_contains "$path: the rest of the output stands" "[after]" "$out"
        assert_contains "$path: and it is named" "cloud_credential" "$out"
        # shellcheck disable=SC2086
        out="$("$STIVA" run $flags local/demo:v1 /bin/argvp clean 2>&1)"
        assert_absent "$path: clean output says nothing" "output scan" "$out"
    done
    run run --name keylog local/haskey:v1 >/dev/null 2>&1
    assert_absent "and the stored log holds no credential" "$KEY" "$(run logs keylog)"
else
    skip "output gate ($WHY_NOT)"
fi

# A config that cannot be trusted refuses, rather than running without what it says.
if [ "$HAVE_PAYLOAD" -eq 1 ]; then
    shape_image "$WORK/bad.tar" local/badcfg:v1 '{"Env":"not a list"}'
    "$STIVA" run local/badcfg:v1 /bin/report >/dev/null 2>&1
    assert_exit "a malformed image config refuses to run" 1 "$?"
    # Refused before a layer is unpacked, so it leaves nothing for `rm` to find.
    shape_image "$WORK/blank.tar" local/blankcmd:v1 '{"Cmd":["/bin/report two"]}'
    before="$(find "$ROOT/containers" -maxdepth 1 | wc -l)"
    "$STIVA" run local/blankcmd:v1 >/dev/null 2>&1
    assert_exit "an image's command with a blank refuses to run" 1 "$?"
    assert_exit "and leaves no container directory" "$before" "$(find "$ROOT/containers" -maxdepth 1 | wc -l)"
else
    skip "a malformed image config ($WHY_NOT)"
fi

group "exec"
# Usage/validation cases run everywhere. The live-exec cases need nsenter AND a
# detached container, so they are gated — but the gate is NOT silent: a skip is
# reported, because a quietly-skipped test reads identically to a passing one.
out="$(run exec)"
assert_contains "exec with no args prints usage" "usage: exec" "$out"
out="$(run exec c2)"
assert_contains "exec with no command prints usage" "usage: exec" "$out"
# NOTE: `$STIVA` directly, not the `run` helper — `run` pipes through grep, so
# `$?` would be grep's status, and it folds 2>&1, which would defeat every
# stream-separation assertion below.
"$STIVA" exec -e JUSTNAME c2 /bin/true >/dev/null 2>&1
assert_exit "a bare --env NAME is a usage error" 2 "$?"
out="$(run exec definitely-no-such-container /bin/true 2>&1)"
assert_contains "exec on an unknown container says so" "not found" "$out"

if [ "$CAN_RUN" -eq 0 ]; then
    skip "exec into a live container ($WHY_NOT)"
elif ! command -v nsenter >/dev/null 2>&1; then
    skip "exec into a live container (no nsenter here)"
else
    run run -d --name execsmoke local/demo:v1 /bin/sleeper >/dev/null 2>&1
    sleep 1
    # The decisive case: run a binary that exists in the IMAGE. If exec were
    # execing on the host this would still pass for /bin/sh, which is why the
    # unit tests assert the primitive and this asserts the plumbing.
    # The image holds only the static payloads built above, so exec runs one of
    # those rather than a shell — which is also the stronger test: /bin/sleeper
    # exists ONLY in the image, so an exec that leaked to the host would fail.
    out="$(run exec execsmoke /bin/errw 2>/dev/null)"
    assert_contains "exec runs an IMAGE-only binary inside the container" "to-stdout" "$out"
    # Streams must be separate — the whole point of the dual-capture primitive.
    # Again `$STIVA` directly: the `run` helper merges them.
    outonly="$("$STIVA" exec execsmoke /bin/errw 2>/dev/null)"
    erronly="$("$STIVA" exec execsmoke /bin/errw 2>&1 >/dev/null | grep -v '^\[[0-9]*\] \[')"
    assert_contains "stdout carries the stdout line" "to-stdout" "$outonly"
    assert_absent "stdout does not carry stderr" "to-stderr" "$outonly"
    assert_contains "stderr carries the stderr line" "to-stderr" "$erronly"
    # The container's exit code becomes stiva's, the way docker exec behaves.
    "$STIVA" exec execsmoke /bin/errw >/dev/null 2>&1
    assert_exit "the command's exit code is stiva's exit code" 3 "$?"
    run stop execsmoke >/dev/null 2>&1
    # A stopped container must refuse, not hang or exec on the host.
    out="$(run exec execsmoke /bin/true 2>&1)"
    assert_contains "exec on a stopped container refuses" "not running" "$out"

    # `wait` used to answer at once for a running container, and say 0.
    run run -d --name waitsmoke local/demo:v1 /bin/sleeper >/dev/null 2>&1
    ( sleep 1; "$STIVA" stop waitsmoke >/dev/null 2>&1 ) &
    began=$SECONDS
    "$STIVA" wait waitsmoke >/dev/null 2>&1
    if [ $((SECONDS - began)) -ge 1 ]; then ok "wait waits for a detached container"
    else bad "wait waits for a detached container" "returned in $((SECONDS - began)) s"; fi
    wait
fi

group "pause"
if [ "$CAN_RUN" -eq 0 ]; then
    skip "pause ($WHY_NOT)"
else
    run run -d --name pausehere local/demo:v1 -- /bin/stay "here-$$" >/dev/null 2>&1
    pause_check "from this shell" pausehere "$(stay_pid "here-$$")"
    run kill pausehere -s 9 >/dev/null 2>&1
    # The same in a scope of the user's own manager, whose cgroup is theirs.
    if [ "$HAVE_OCI" -eq 0 ]; then
        skip "pause in a delegated cgroup (no runc or crun here)"
    elif ! systemd-run --user --scope --quiet true >/dev/null 2>&1; then
        skip "pause in a delegated cgroup (no user manager here)"
    else
        systemd-run --user --scope --quiet "$STIVA" run -d --backend oci --name pauseown \
            local/demo:v1 -- /bin/stay "own-$$" >/dev/null 2>&1
        # Beside it in that scope is the runtime, so alone is not a given.
        pause_check "delegated" pauseown "$(stay_pid "own-$$")" \
            || skip "pause in a cgroup of its own (the runtime made none)"
        run kill pauseown -s 9 >/dev/null 2>&1
    fi
fi

group "a detached container from another process"
# On the OCI backend the process stiva starts is the runtime, and the container is a
# child of it in namespaces of its own. Every command here has to reach the payload.
if [ "$CAN_RUN" -eq 0 ]; then
    skip "a detached container from another process ($WHY_NOT)"
else
    for how in oci process; do
        if [ "$how" = oci ] && [ "$HAVE_OCI" -eq 0 ]; then
            skip "a detached container on the OCI backend (no runc or crun here)"
            continue
        fi
        run run -d --backend "$how" --name "ns-$how" local/demo:v1 -- /bin/stay "tag-$how-$$" >/dev/null 2>&1
        PAYLOAD="$(stay_pid "tag-$how-$$")"
        assert_exit "$how: run -d returns with the payload running" 0 "$?"
        # Its config holds the container's environment, and nothing removed it once
        # the stiva that wrote it had exited.
        left="$(grep -ls -- "$ROOT" /tmp/kavach-oci-*/config.json)"
        assert_exit "$how: and with no bundle left in /tmp" "" "$left"
        out="$(run top "ns-$how")"
        assert_contains "$how: top lists the payload" "/bin/stay tag-$how-$$" "$out"
        assert_exit "$how: and nothing around it" 2 "$(printf '%s\n' "$out" | wc -l)"
        mine="$(namespaces self)"
        theirs="$(namespaces "$PAYLOAD")"
        assert_exit "$how: the payload's namespaces can be read" 6 "$(printf '%s\n' "$theirs" | wc -l)"
        # Which of them are the container's own is the backend's to say. The mount and
        # network ones are on both.
        for n in mnt net; do
            assert_absent "$how: its $n namespace is not the host's" "$(printf '%s\n' "$mine" | grep "^$n:")" "$theirs"
        done
        if command -v nsenter >/dev/null 2>&1; then
            run exec "ns-$how" /bin/stay "exec-$how-$$" >/dev/null 2>&1 &
            if stay_runs "exec-$how-$$"; then ok "$how: exec runs beside it"
            else bad "$how: exec runs beside it" "no such process"; fi
            EXECED="$(stay_pid "exec-$how-$$")"
            assert_exit "$how: and in the same namespaces" "$theirs" "$(namespaces "$EXECED")"
            if [ -n "$EXECED" ]; then kill -9 "$EXECED"; fi
            wait
        else
            skip "$how: exec in the container's namespaces (no nsenter here)"
        fi
        run kill "ns-$how" -s 9 >/dev/null 2>&1
        if stay_gone "tag-$how-$$"; then ok "$how: kill -s 9 ends the payload"
        else bad "$how: kill -s 9 ends the payload" "it still runs"; fi
    done
    # A payload that does not handle SIGTERM: as pid 1 of a namespace it never sees
    # one, so this is the SIGKILL after the grace.
    run run -d --name nsstop local/demo:v1 -- /bin/stay tag-stop-$$ >/dev/null 2>&1
    run stop nsstop >/dev/null 2>&1
    if stay_gone tag-stop-$$; then ok "stop ends the payload too"
    else bad "stop ends the payload too" "it still runs"; fi
fi
if [ "$CAN_RUN" -eq 1 ]; then
    # `run -d` waits for the payload to start, so it sees that this one did not. The code
    # is runc's own on the OCI backend, and the shell's "not found" on the other.
    for how in oci process; do
        want=127
        if [ "$how" = oci ]; then
            if [ "$HAVE_OCI" -eq 0 ]; then continue; fi
            want=1
        fi
        id="$("$STIVA" run -d --backend "$how" --name "absent-$how" local/demo:v1 /bin/no-such-program 2>/dev/null)"
        assert_exit "$how: run -d of a program the image does not have exits 0" 0 "$?"
        assert_exit "$how: and prints an id" 32 "$(printf '%s' "$id" | tr -d '\n' | tr -cd '0-9a-f' | wc -c)"
        out="$("$STIVA" wait "absent-$how" 2>/dev/null)"
        assert_exit "$how: and wait has the failure" "$want" "$out"
        assert_contains "$how: with an event" died "$(run events | grep -- "${id:-no id}")"
        if [ "$how" = oci ]; then
            assert_contains "$how: and the log says why" "/bin/no-such-program" "$(run logs "absent-$how")"
        fi
    done
fi

# This script names every container, and a verb given a name once wrote it into the event.
out="$("$STIVA" events 2>/dev/null | grep -vE '"container_id":"[0-9a-f]{32}"')"
assert_exit "every event has its container's id" "" "$out"

# A second root, for records a command should never have written itself.
ODD="$(mktemp -d)"
printf '[{"id":"odd1","name":"na\\u001b[2Jme","image_id":"","image_ref":"im\\u001b]0;x","state":"Stopped"}]' \
    > "$ODD/state.json"
out="$(STIVA_ROOT="$ODD" "$STIVA" ps -a 2>/dev/null)"
assert_contains "ps replaces control bytes in a name" "na?[2Jme" "$out"
assert_contains "and in an image reference" "im?]0;x" "$out"
assert_absent "so nothing reaches the terminal" "$(printf '\033')" "$out"

# One stray byte used to mean the next add or check wrote the whole schedule away.
printf '{"jobs":[{"name":5}]}' > "$ODD/cron.json"
STIVA_ROOT="$ODD" "$STIVA" cron ls >/dev/null 2>&1
assert_exit "cron ls refuses a schedule it cannot read" 1 "$?"
STIVA_ROOT="$ODD" "$STIVA" cron add --schedule '* * * * *' j img >/dev/null 2>&1
assert_exit "cron add refuses to save over it" 1 "$?"
STIVA_ROOT="$ODD" "$STIVA" cron check >/dev/null 2>&1
assert_exit "cron check refuses to run from it" 1 "$?"
assert_contains "and the file is as it was" '"name":5' "$(cat "$ODD/cron.json")"

# A failure used to exit 1 and say nothing.
out="$(STIVA_ROOT="$ODD" "$STIVA" export odd1 "$WORK/odd.tar" 2>&1 | grep -v '^\[[0-9]*\] \[')"
assert_contains "export says why it failed" "cannot read" "$out"

# A container that ended by itself still has its network helper, and its directory the only record of it.
mkdir -p "$ODD/containers/odd1"
sleep 20 &
helper=$!
printf '%s %s' "$helper" "$(awk '{print $22}' "/proc/$helper/stat")" > "$ODD/containers/odd1/rootless-net.pid"
STIVA_ROOT="$ODD" "$STIVA" prune >/dev/null 2>&1
wait "$helper" 2>/dev/null
assert_exit "prune ends a container's network helper" 143 "$?"
assert_exit "and removes its directory" "" "$(ls "$ODD/containers")"

printf '\n────────────────────────────\n'
printf '  %d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ] || exit 1
