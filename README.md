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
minute and 4 GB of memory. Then:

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
2.11BSD is a power cut: it checks its disk at the next boot.

The machine writes its disk, `priv/disks/root.dsk`, so what you change is
there at the next `make run`. It is a copy: the image as downloaded,
`priv/disks/211bsd_rp.dsk`, is never written, and `make reset-disk` copies
it over the machine's disk again.

`make tcp` puts the console on a TCP port instead:

```sh
socat -,raw,echo=0 TCP:127.0.0.1:2311
```

## Use it from Erlang

Boot, get to a shell, and run commands:

```erlang
{ok, Vm} = pdp11_beam:boot(#{}),
{ok, _} = pdp11_beam:await(Vm, ~": ", 60_000),       % the boot program asks
ok = pdp11_beam:write(Vm, ~"\r"),
{ok, _} = pdp11_beam:await(Vm, ~"# ", 300_000),      % root's shell, single-user

{ok, #{stdout := ~"hello\n", exit_code := 0}} = pdp11_beam:exec(Vm, "echo hello"),

ok = pdp11_beam:write(Vm, <<4>>),                    % Ctrl-D: go multi-user
{ok, _} = pdp11_beam:await(Vm, ~"login: ", 300_000),
ok = pdp11_beam:write(Vm, ~"root\r"),
{ok, _} = pdp11_beam:await(Vm, ~"# ", 60_000),

{ok, #{stdout := Uname}} = pdp11_beam:exec(Vm, "uname -a"),
%% Uname is <<"BSD w11a 2.11 2.11 BSD UNIX #13: Wed May 29 22:05:40 PDT 2019
%%            root@w11a:/usr/src/sys/RETRONFPNW  pdp11\n">>

ok = pdp11_beam:write(Vm, ~"shutdown -h now\r"),
receive {pdp11_exit, Vm, halt} -> ok end.
```

- `await/3` waits until the console has printed something and returns what
  came before it. Wait for a prompt before you type.
- `exec/2,3` types one command line at root's `# ` prompt and returns what
  it printed and its exit status. There is no agent in the guest: it reads
  the console, so a message 2.11BSD prints meanwhile lands in `stdout`.
- `uname`, `cc` and most programs live under `/usr`, which is mounted in
  multi-user only. In single-user you have `/bin` and `/sbin`.
- `subscribe/1` gives you the raw console as `{pdp11_output, Vm, Bytes}`
  messages, `info/1` the instruction count, `stop/1` cuts the power.
- A node runs one machine at a time.

The module docs of `pdp11_beam` have the options and the errors.

## How long it takes

On an Apple M5 Pro the shell prompt comes 16.5 to 17.3 s after launch, and
the machine then runs about 2.1 million PDP-11 instructions a second, where
the same emulator built natively runs 70 million. Where the time goes:

- **Reaching the prompt takes 24.6 million PDP-11 instructions**, as it did
  on the real machine: 9.3 million for the boot program to read the kernel,
  7.5 million for the kernel to start, 5.4 million for `init` to configure
  the devices, the rest for the shell.
- **2.11BSD waits about 5 s of its own time** on the way, and in real time
  that is 5 s.
- **One PDP-11 instruction costs about half a microsecond.** It is on the
  order of a hundred WebAssembly instructions, and the emulator keeps the
  whole CPU (registers, flags, memory map) in WebAssembly memory. A profile
  put 63% of the time in the compiled code and 28% in the calls erlang_wasm
  makes for each read and write of that memory.

[test/audit/PERF.md](test/audit/PERF.md) has the timeline, the profile and
what each change so far was worth.

## Run the checks

```sh
make fetch unit
scripts/workload.sh w1 unit     # boot, run ls /, halt
```

Without the unit, use `tier`, which lets erlang_wasm compile in the
background, or `interpreted`. A check runs on a copy of the image as
downloaded, which it verifies, and on a clock that ticks by instruction
count, so that it is exact. The workloads are `w0` (a small program, no disk), `w1` and `w2` (boot to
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
| compiled ahead of time, as `make run` runs it | 11.9 s | 2,101,567 |

The first three rows are one build, run in the calling process. The last
adds a heap floor on the process that runs the machine, a CPU that does
not count its cycles while it waits, and a memory that cannot grow.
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
