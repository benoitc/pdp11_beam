#!/bin/sh
# Build the emulator from SIMH 3.12-5 and the files in c_src/.
#
#   scripts/build-pdp11.sh native     the reference, _build/simh/pdp11-ref
#   scripts/build-pdp11.sh mutant     a reference with a wrong ADD, to prove
#                                     that a comparison fires:
#                                     _build/simh/pdp11-mutant
#   scripts/build-pdp11.sh wasm       priv/pdp11.wasm and its checksum
#
# The SIMH archive is downloaded once into _build/simh/ and checked against
# the SHA-256 below. Set SIMH_ZIP to use a copy you already have, and
# WASI_SDK to the WASI SDK's directory for the wasm build.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$ROOT/_build/simh
ZIP_NAME=simhv312-5.zip
ZIP_URL=https://simh.trailing-edge.com/sources/$ZIP_NAME
ZIP_SHA256=561524723b5979c4ba6d1ed58fd33749c47ac2934eba55d98c48f558b71f3ee8
WASI_SDK=${WASI_SDK:-$HOME/.local/opt/wasi-sdk-34.0-arm64-macos}

kind=${1:-}
case "$kind" in
    native|mutant|wasm) ;;
    *) echo "usage: $0 native|mutant|wasm" >&2; exit 2 ;;
esac

mkdir -p "$WORK"
zip=${SIMH_ZIP:-$WORK/$ZIP_NAME}
if [ ! -f "$zip" ]; then
    curl -fsSL -o "$zip" "$ZIP_URL"
fi
echo "$ZIP_SHA256  $zip" | shasum -a 256 -c - >/dev/null

# A fresh tree every time: unpack, Unix line endings, patch.
rm -rf "$WORK/src"
mkdir "$WORK/src"
unzip -q "$zip" -d "$WORK/src"
find "$WORK/src" -name '*.[ch]' -exec perl -pi -e 's/\r$//' {} +
(cd "$WORK" && patch -s -p0 < "$ROOT/c_src/simh.patch")
cp "$ROOT/c_src/pdp11_front.c" "$WORK/src/sim/"

S=$WORK/src/sim
P=$S/PDP11
SOURCES="$S/scp.c $S/sim_console.c $S/sim_fio.c $S/sim_timer.c
    $S/sim_tmxr.c $S/sim_ether.c $S/sim_tape.c
    $P/pdp11_fp.c $P/pdp11_cpu.c $P/pdp11_dz.c $P/pdp11_cis.c $P/pdp11_lp.c
    $P/pdp11_rk.c $P/pdp11_rl.c $P/pdp11_rp.c $P/pdp11_rx.c
    $P/pdp11_stddev.c $P/pdp11_sys.c $P/pdp11_tc.c $P/pdp11_tm.c
    $P/pdp11_ts.c $P/pdp11_io.c $P/pdp11_rq.c $P/pdp11_tq.c
    $P/pdp11_pclk.c $P/pdp11_ry.c $P/pdp11_pt.c $P/pdp11_hk.c
    $P/pdp11_xq.c $P/pdp11_xu.c $P/pdp11_vh.c $P/pdp11_rh.c $P/pdp11_tu.c
    $P/pdp11_cpumod.c $P/pdp11_cr.c $P/pdp11_rf.c $P/pdp11_dl.c
    $P/pdp11_ta.c $P/pdp11_rc.c $P/pdp11_kg.c $P/pdp11_ke.c $P/pdp11_dc.c
    $P/pdp11_rs.c $P/pdp11_io_lib.c $P/pdp11_ch.c
    $ROOT/c_src/pdp11_host.c"
# scp.c has SIMH's own main(); the host's entry points replace it.
DEFS="-DVM_PDP11 -DPDP11_HOST -Dmain=simh_main -I$S -I$P -I$ROOT/c_src
    -include $ROOT/c_src/pdp11_host.h"
WARN="-w"

case "$kind" in
    native|mutant)
        out=$WORK/pdp11-ref
        [ "$kind" = mutant ] && { out=$WORK/pdp11-mutant; DEFS="$DEFS -DPDP11_MUTANT"; }
        # The driver keeps its own main: compile it apart from -Dmain.
        cc -O2 -c -I"$ROOT/c_src" -o "$WORK/pdp11_ref.o" "$ROOT/c_src/pdp11_ref.c"
        # shellcheck disable=SC2086
        cc -O2 $WARN $DEFS $SOURCES "$WORK/pdp11_ref.o" -lm -o "$out"
        echo "$out"
        ;;
    wasm)
        out=$ROOT/priv/pdp11.wasm
        # A memory that cannot grow, of a power of two: erlang_wasm keeps
        # such a memory in one piece and compiled code reaches all of it on
        # its fast path. The machine's 4 MB and everything SIMH allocates
        # fit in 16 MiB.
        MEMORY=16777216
        # shellcheck disable=SC2086
        # --no-wasm-opt: clang runs Binaryen's wasm-opt on the linked module
        # when it finds one on the PATH. That would make the output depend on
        # what is installed, and it inlines the instruction loop back into
        # the function that calls setjmp (see simh.patch).
        # -ffile-prefix-map and --strip-debug keep this machine's paths, and
        # the SDK's own, out of the module: its bytes depend on the sources,
        # the SDK and these flags only. Function names stay.
        "$WASI_SDK/bin/clang" --target=wasm32-wasip1 -O2 $WARN $DEFS \
            -ffile-prefix-map="$WORK/src/"= -ffile-prefix-map="$ROOT/"= \
            -mexec-model=reactor --no-wasm-opt -Wl,--strip-debug \
            -Wl,--initial-memory=$MEMORY -Wl,--max-memory=$MEMORY \
            -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=false \
            -D_WASI_EMULATED_SIGNAL \
            $SOURCES -lsetjmp -lwasi-emulated-signal -lm -o "$out"
        (cd "$ROOT/priv" && shasum -a 256 pdp11.wasm > pdp11.wasm.sha256)
        ls -l "$out"
        ;;
esac
