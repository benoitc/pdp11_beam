# pdp11_beam

A PDP-11 that boots 2.11BSD, running on
[erlang_wasm](https://github.com/benoitc/erlang_wasm), a WebAssembly runtime
written in Erlang. The PDP-11 is [SIMH](https://simh.trailing-edge.com)'s
simulator compiled to one WebAssembly module, `priv/pdp11.wasm`.

It exists to check erlang_wasm. The emulator is deterministic, so a native
build of the same sources says exactly which console bytes and how many
cycles a run must give, and erlang_wasm has to give the same, interpreted
and compiled. The emulator also uses `setjmp`/`longjmp`, which in
WebAssembly are exceptions that cross compiled code.

```text
2.11 BSD UNIX #13: Wed May 29 22:05:40 PDT 2019
    root@w11a:/usr/src/sys/RETRONFPNW
...
# cc h.c
# ./a.out
six times seven is 42
```

## State

The checks work; the machine you can type at does not exist yet. There is
no console on your terminal and no API beyond `pdp11_emu`, which wraps the
module's entry points one call at a time.

## Run the checks

You need Erlang/OTP 29, rebar3 and curl. No C or WebAssembly toolchain.

```sh
make fetch                      # the 2.11BSD disk image, 36 MB, once
make unit                       # optional: compile the emulator ahead of time
scripts/workload.sh w1 unit     # boot, run ls /, halt
```

`make unit` takes about a minute and 5 GB of memory. Without it, use
`tier`, which lets erlang_wasm compile in the background, or `interpreted`.
The workloads are `w0` (a small program, no disk), `w1` and `w2` (boot to
multi-user, log in, compile and run a C program, shut down). A run prints
its verdict, its time and its speed, and exits 0 only when it equals the
reference in `test/ref/`:

```text
w1 unit: ok ok wall_ms=29496 total_ms=29876 ips=846725 unit=ok entered=417 reentered=2028
stop=16 cycles=40171812 instructions=24975028 aborts=9 steps=3/3
```

## What to expect

On an Apple M5 Pro with OTP 29 and erlang_wasm 0.15.1, booting 2.11BSD to
its single-user prompt, listing a directory and halting (25 million PDP-11
instructions) takes:

| mode | time | PDP-11 instructions a second |
| --- | ---: | ---: |
| interpreted | 375 s | 66,585 |
| compiled in the background | 79.5 s | 314,202 |
| compiled ahead of time | 29.5 s | 846,725 |
| compiled ahead of time, 2 MiB heap floor | 15.8 s | 1,580,197 |

The same emulator built natively does it in 0.3 s.
[test/audit/PERF.md](test/audit/PERF.md) has the protocol, the ranges and
the raw files.

## Rebuild the emulator or the reference

```sh
make wasm     # priv/pdp11.wasm, with the WASI SDK
make ref      # build the native reference and check test/ref/ against it
```

`scripts/build-pdp11.sh` says what each needs.

## License

Apache-2.0 for this project. `priv/pdp11.wasm` is built from SIMH, and the
disk image is 2.11BSD: [NOTICE](NOTICE) has their licenses.
