#!/bin/sh
# Run the workloads on the native reference and check that the reference
# means something, before anything is compared with it:
#
#   null     the same run twice gives the same console bytes and cycles
#   slices   a run in slices and a run in one piece give the same
#   mutant   an emulator with a wrong ADD is reported as different
#
# With "record" as the first argument the results are written to test/ref/;
# without it they are compared with what is there.
#
#   scripts/ref.sh [record] [w0 w1 ...]
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
REF=$ROOT/_build/simh/pdp11-ref
MUT=$ROOT/_build/simh/pdp11-mutant
DISK=$ROOT/priv/disks/211bsd_rp.dsk
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

record=no
if [ "${1:-}" = record ]; then record=yes; shift; fi
[ $# -gt 0 ] || set -- w0 w1

# The image as downloaded, and nothing a machine has booted from.
(cd "$ROOT/priv/disks" && shasum -a 256 -c "$ROOT/test/ref/disk.sha256" >/dev/null)

[ -x "$REF" ] || "$ROOT/scripts/build-pdp11.sh" native >/dev/null
[ -x "$MUT" ] || "$ROOT/scripts/build-pdp11.sh" mutant >/dev/null

# run BINARY WORKLOAD SLICE NAME: console bytes in $TMP/NAME.out, the result
# line in $TMP/NAME.result. Every run gets its own copy of the disk.
run() {
    bin=$1; w=$2; slice=$3; name=$4
    # A wrong emulator may never halt: it gets fewer cycles before giving up.
    cap=20000000000
    [ "$bin" = "$MUT" ] && cap=2000000000
    if grep -q '%DISK%' "$ROOT/test/ref/$w.ini"; then
        cp -c "$DISK" "$TMP/$name.dsk" 2>/dev/null || cp "$DISK" "$TMP/$name.dsk"
        chmod u+w "$TMP/$name.dsk"
    fi
    "$bin" -o "$TMP/$name.out" -d "$TMP/$name.dsk" -s "$slice" -c "$cap" \
        "$ROOT/test/ref/$w.ini" "$ROOT/test/ref/$w.script" \
        2>&1 >/dev/null | tail -1 > "$TMP/$name.result"
    rm -f "$TMP/$name.dsk"
}

same() {
    cmp -s "$TMP/$1.out" "$TMP/$2.out" && cmp -s "$TMP/$1.result" "$TMP/$2.result"
}

status=0
for w in "$@"; do
    run "$REF" "$w" 100000 a
    run "$REF" "$w" 100000 b
    run "$REF" "$w" 0 whole
    run "$REF" "$w" 7919 odd
    run "$MUT" "$w" 100000 mutant
    result=$(cat "$TMP/a.result")
    same a b      && null=ok   || { null=FAILED; status=1; }
    same a whole && same a odd && slices=ok || { slices=FAILED; status=1; }
    same a mutant && { mutant="FAILED (not detected)"; status=1; } || mutant=ok
    if [ "$record" = yes ]; then
        cp "$TMP/a.out" "$ROOT/test/ref/$w.out"
        cp "$TMP/a.result" "$ROOT/test/ref/$w.result"
        stored=recorded
    elif cmp -s "$TMP/a.out" "$ROOT/test/ref/$w.out" &&
         cmp -s "$TMP/a.result" "$ROOT/test/ref/$w.result"; then
        stored=ok
    else
        stored=FAILED; status=1
    fi
    echo "$w: $result"
    echo "$w: null=$null slices=$slices mutant=$mutant stored=$stored"
    echo "$w: mutant gave: $(cat "$TMP/mutant.result")"
done
exit $status
