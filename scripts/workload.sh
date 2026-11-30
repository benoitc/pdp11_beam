#!/bin/sh
# Run a reference workload on erlang_wasm and compare it with test/ref/.
#
#   scripts/workload.sh w0|w1|w2 [interpreted|tier|unit [HEAP_WORDS]]
#
# interpreted  no compiled code at all
# tier         erlang_wasm compiles in the background what the machine ran
# unit         on priv/pdp11.wasm.unit, built ahead of time by `make unit'
#
# With HEAP_WORDS the run is a process of its own with that minimum heap
# size, in words.
#
# Prints the verdict, the wall time, the speed in PDP-11 instructions per
# second and the result line. Exits 0 when the run equals the reference and
# ran in the mode asked for.
set -eu
cd "$(dirname "$0")/.."
rebar3 as test compile >/dev/null
exec erl -noshell +sbwt none \
    -pa _build/test/lib/*/ebin _build/test/lib/pdp11_beam/test \
    -run pdp11_workload main "$@"
