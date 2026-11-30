#!/bin/sh
# Run the timed gates: workload W1 in each of the three modes, every run in
# a fresh emulator, ROUNDS times, the order of the modes reversed every
# other round. Raw output goes to OUTDIR, one file per mode, with a manifest
# of what was measured.
#
#   scripts/gates.sh OUTDIR [ROUNDS] [WORKLOAD]
#
# Run it on a quiet machine: the load average is written before each round
# so that a noisy one can be thrown away. Build the unit first (make unit),
# or the unit arm fails.
set -eu
cd "$(dirname "$0")/.."

out=${1:?usage: scripts/gates.sh OUTDIR [ROUNDS] [WORKLOAD]}
rounds=${2:-5}
w=${3:-w1}
mkdir -p "$out"

{
    date -u +"date %Y-%m-%dT%H:%M:%SZ"
    echo "host $(uname -srm)"
    echo "cpu $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
    echo "otp $(erl -noshell -eval 'io:format("~s erts ~s", [erlang:system_info(otp_release), erlang:system_info(version)]), halt().')"
    echo "erlang_wasm $(sed -n 's/.*{vsn, *"\([^"]*\)".*/\1/p' _build/default/lib/wasm/ebin/wasm.app)"
    echo "module $(shasum -a 256 priv/pdp11.wasm | cut -d' ' -f1)"
    echo "unit $(shasum -a 256 priv/pdp11.wasm.unit 2>/dev/null | cut -d' ' -f1)"
    echo "commit $(git rev-parse HEAD 2>/dev/null || echo none)"
    echo "workload $w rounds $rounds"
} > "$out/manifest.txt"

i=1
while [ "$i" -le "$rounds" ]; do
    if [ $((i % 2)) -eq 1 ]; then modes="interpreted tier unit"
    else modes="unit tier interpreted"; fi
    echo "round $i load $(uptime | sed 's/.*load averages*: //')" >> "$out/manifest.txt"
    for m in $modes; do
        { echo "round $i"; scripts/workload.sh "$w" "$m" || echo "exit $?"; } \
            >> "$out/$w-$m.txt" 2>&1
    done
    i=$((i + 1))
done
echo done >> "$out/manifest.txt"
