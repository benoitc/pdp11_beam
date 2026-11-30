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

## Run it

You need Erlang/OTP 29, rebar3 and curl. No C or WebAssembly toolchain.

```sh
make fetch    # the 2.11BSD disk image, 36 MB, once
make run      # the console is this terminal; Ctrl-] quits
```

The first `make run` compiles the emulator ahead of time, once: about a
minute and 5 GB of memory. Then:

```text
70Boot from xp(0,0,0) at 0176700
:                                   press Enter
...
erase, kill ^U, intr ^C
#                                   a root shell, single-user
```

At `#`, Ctrl-D goes on to multi-user and a `login:` prompt; log in as
`root`, there is no password. `halt`, or `shutdown -h now` in multi-user,
stops 2.11BSD and ends the machine. Ctrl-] ends it at once, which to
2.11BSD is a power cut: it checks its disk at the next boot. `make
reset-disk` puts the disk image back as it was downloaded.

`make tcp` puts the console on a TCP port instead:

```sh
socat -,raw,echo=0 TCP:127.0.0.1:2311
```

## Use it from Erlang

```erlang
{ok, Vm} = pdp11_beam:boot(#{output => self()}),
receive {pdp11_output, Vm, Bytes} -> Bytes end,
ok = pdp11_beam:write(Vm, ~"\r"),
#{instructions := _} = pdp11_beam:info(Vm),
ok = pdp11_beam:stop(Vm).
```

`boot/1` returns once the machine runs. The console's output comes as
`{pdp11_output, Vm, Bytes}` messages, and `{pdp11_exit, Vm, halt}` when the
guest halts. A node runs one machine at a time. The module docs of
`pdp11_beam` have the options and the errors.

## How long it takes

The shell prompt comes about 20 s after launch, and `login:` about 15 s
after Ctrl-D, on an Apple M4 Pro that was busy with other work. Reaching the
shell prompt takes 24.6 million PDP-11 instructions, as it did on the real
machine: 9.3 million for the boot program to read the kernel, 7.5 million
for the kernel to start, 5 million for `init` to configure the devices. The
machine runs about 1.5 million instructions a second here, against 70
million for the same emulator built natively: every PDP-11 instruction is
on the order of a hundred WebAssembly instructions, and the emulator keeps
the whole CPU in memory, which erlang_wasm reaches through a function call
for each read and write. 2.11BSD also sleeps for about 5 s on its way to the
prompt, and in real time that is 5 s.

## Run the checks

```sh
make fetch unit
scripts/workload.sh w1 unit     # boot, run ls /, halt
```

Without the unit, use `tier`, which lets erlang_wasm compile in the
background, or `interpreted`. A check runs on a copy of the disk image and
on a clock that ticks by instruction count, so that it is exact. The
workloads are `w0` (a small program, no disk), `w1` and `w2` (boot to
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
