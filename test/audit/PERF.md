# Measurements

This page is the record every speed or correctness claim about pdp11_beam
cites. Read it before you quote a number, and add to it in the commit that
changes one. Raw output is under `raw/`, one directory per day, each with a
`manifest.txt` saying what was measured: machine, OTP, erlang_wasm, the
SHA-256 of the module and of the unit, the commit, and the load average
before each round.

## Words used here

- **Cycle**: one step of SIMH's clock. An instruction is one cycle; so is one
  pass of the guest waiting for an interrupt.
- **Instruction**: a PDP-11 instruction the guest really executed.
- **ips**: instructions per second of wall time, over the run alone (from the
  first slice to the halt).
- **Reference**: the same emulator sources built natively
  (`scripts/build-pdp11.sh native`). `test/ref/` holds what it printed and
  counted for each workload.
- **Workload**: `w0` is a 22-instruction program that prints, adds with a
  carry, takes a bus error and halts. `w1` boots 2.11BSD to the single-user
  prompt, runs `ls /` and halts. `w2` boots to multi-user, logs in, compiles
  and runs a C program and shuts down.
- **Mode**: `interpreted` is erlang_wasm's interpreter alone; `tier` lets
  erlang_wasm compile in the background what the machine has run; `unit`
  runs on `priv/pdp11.wasm.unit`, every function that can compile, built
  ahead of time by `make unit`.
- **Launch**: one run in a fresh emulator (`scripts/workload.sh`).

## How a run is checked

`scripts/workload.sh` exits 0 only when both hold:

1. the console bytes and the result line (stop code, cycles, instructions,
   faults taken, script steps) equal the reference's;
2. the run ran the way it was asked to: an `interpreted` run that entered
   compiled code fails, and a `tier` or `unit` run that never entered it
   fails. `w0 tier` fails this on purpose: the program is over before
   erlang_wasm compiles anything.

The reference is checked before it is trusted (`scripts/ref.sh`): the same
run twice, a run in slices of 100,000 and of 7,919 cycles against a run in
one piece, and an emulator with a wrong `ADD` (`build-pdp11.sh mutant`),
which must be reported as different. It is, on all three workloads.

## The gates, as written in the plan on 2026-11-29

| gate | line | result |
| --- | --- | --- |
| G0, same answer | every workload equals the reference, interpreted and compiled | pass, see below |
| G1, the loop compiles | `wasm_core:can_compile/2` accepts the instruction loop | pass: 1,044 of 1,046 functions; the loop is 43,725 IR words with 12 locals |
| G2, speed | 100,000 ips or more compiled on `w1`: real time is the default | pass: 846,725 on the unit, 314,202 on the tier (medians) |
| G3, unit | `make unit` is kept if `w1` with the unit takes at most 0.8 of the time without it | pass: 0.31 to 0.38 in the five rounds |

The plan moved G2's line if one clock tick cost the guest more than 200
instructions. It costs about 293 (below), so the line is 146,500 ips. Both
compiled modes are above it.

The two functions that do not compile are `sim_instr`, which holds the
`try_table` of `setjmp`, and `__wasm_longjmp`, which holds the `throw`. That
is the intent of the patch.

## 2026-11-30: G0, G2 and G3

Machine: the Mac mini (Apple M5 Pro, OTP 29 erts 17.1.2, erlang_wasm 0.15.1).
Module `36eb489d...`, unit `fd839650...`. Another benchmark ran on the same
machine: the load average was 2.4 to 2.8 for `gates-w1` and `gates-w2`, and
1.5 to 1.7 for `heap-w1`. Five rounds, each mode in a fresh emulator, the
order reversed every other round. Raw: `raw/2026-11-30/`.

G0. Every run below equals the reference:

| workload | cycles | instructions | faults | interpreted | tier | unit |
| --- | ---: | ---: | ---: | --- | --- | --- |
| `w0` | 526 | 526 | 1 | equal | does not apply | equal |
| `w1` | 40,171,812 | 24,975,028 | 9 | equal, 5 of 5 | equal, 5 of 5 | equal, 5 of 5 |
| `w2` | 94,396,778 | 75,592,266 | 46 | equal, 1 run | equal, 1 run | equal, 1 run |

`w0` was run by hand on the same machine and module, not by the gate script.

G2 and G3, `w1`:

| mode | run, median (range), s | ips, median (range) | from launch to halt, median, s |
| --- | ---: | ---: | ---: |
| interpreted | 375.1 (355.8 to 393.6) | 66,585 (63,457 to 70,203) | 375.4 |
| tier | 79.5 (76.7 to 97.2) | 314,202 (256,831 to 325,615) | 79.7 |
| unit | 29.5 (25.5 to 30.2) | 846,725 (828,221 to 978,415) | 29.9 |

`w2`, one run each: interpreted 897.0 s (84,269 ips), tier 147.0 s
(514,184), unit 76.8 s (983,672).

The time from launch to halt also counts loading the module and the unit,
instantiating and the set-up commands: about 0.35 s with the unit, 0.2 s
without.

## 2026-11-30: a heap floor on the process that runs the machine

A profile of one `w1` on the unit (`msacc`, the busy development machine)
put 54.5% of the running scheduler's time in the emulator and 42.9% in
garbage collection. The emulator allocates on the heap of the process that
calls it. With a minimum heap of 262,144 words on that process the same
profile showed 92.3% emulator and no measurable collection.

Paired on the Mac mini, `w1` on the unit, five rounds (`raw/2026-11-30/heap-w1`):

| arm | run, median (range), s | ips, median (range) |
| --- | ---: | ---: |
| no floor | 25.4 (24.8 to 28.6) | 982,224 (871,941 to 1,005,071) |
| 262,144 words | 15.8 (15.6 to 18.4) | 1,580,197 (1,358,224 to 1,600,963) |

The floor's run took 0.55 to 0.72 of the other's in every round, median
0.63. A floor of 4,194,304 words was tried once on the development machine
and was not faster than 262,144; it is not measured here. The node was 92 MB
with the small floor.

## 2026-11-30: smaller facts

- **One clock tick costs the idle guest about 293 instructions.** Native
  reference, single-user prompt, no key typed: 1,757,139 instructions between
  cycle 100 M and 200 M, and 3,513,872 between 200 M and 400 M, at 60 ticks
  per million cycles.
- **Building the unit**: 1,044 functions at `full` quality, 72.6 s and 5.3 GB
  peak on the Mac mini; a 10.3 MB file.
- **Boot time**, one run on the development machine (load 7), unit and the
  262,144-word floor: machine set up 0.6 s after launch, single-user prompt
  at 18.7 s, multi-user `login:` at 34.2 s after 43.9 million instructions.
  Not a gate and not repeated.
- **The native reference** runs `w1` in about 0.3 s.

## What bit, and is fixed

- **clang ran Binaryen's `wasm-opt` on the linked module** because one was on
  the PATH. It inlined the instruction loop back into the function that calls
  `setjmp`, so the tier refused the one function that matters (85,043 IR
  words, `try_table`). The build passes `--no-wasm-opt`.
- **`w0` did not use `ADD`**, so the wrong-`ADD` emulator passed it. The
  program now adds with a carry and branches on it.
- **A script line starting with `#` was read as a comment**, which dropped
  every step that waits for the shell prompt. Comments start with `;`.
- **The checks copied the disk the machine writes.** After one `make run`
  session `w1` differed from the reference: another boot date on the
  console, 24,974,341 instructions for 24,975,028. Nothing was wrong with
  the run. The download is now read-only and has its SHA-256 in
  `test/ref/disk.sha256`, which a check verifies before it starts; the
  machine writes `priv/disks/root.dsk`, a copy.

## 2026-11-30: where a boot goes

**In instructions.** A timeline from the native reference
(`pdp11-ref -t`, workload `w2`), in millions, cumulative:

| the console prints | cycles | instructions |
| --- | ---: | ---: |
| `70Boot from xp(0,0,0)`, the boot program's prompt | 0.3 | 0.3 |
| `Boot: bootdev=...`, the kernel is read and starts | 9.6 | 9.6 |
| `attaching sl`, the kernel has set itself up | 17.5 | 17.1 |
| `init: configure system` | 17.7 | 17.3 |
| the last device line of `autoconfig` | 23.1 | 22.7 |
| `erase, kill ^U, intr ^C`, root's shell starts | 27.9 | 23.3 |
| `#`, the single-user prompt | 29.2 | 24.6 |
| `login:`, after Ctrl-D | 50.3 | 43.9 |

So the single-user prompt costs 24.6 million instructions: 9.3 for the boot
program to read the kernel, 7.5 for the kernel to start, 5.4 for `init` and
`autoconfig`, 1.9 for the shell. Between the last device line and the shell
the guest waits 4.8 million cycles and runs 0.6 million instructions: with a
50 Hz clock that is about 4.8 seconds of its own time. What it waits for was
not looked into; `/.profile` does not sleep. Slices of 997 cycles ended in
kernel mode 57% of the time, in user mode 22%, waiting 20%.

**In erlang_wasm.** The runner's stack sampled every millisecond during `w1`
on the unit with the heap floor, on the development machine, 9,102 samples,
one run, before the fixed memory:

| where | share |
| --- | ---: |
| generated code of the module's functions | 62.9% |
| of which the instruction loop | 32.4% |
| the linear memory helpers of generated code (`wasm_m_load_4_u32` alone 19%) | 28.3% |
| `wasm_exec:set_global_at/4` and `global_at/2`, the C stack pointer | 6.2% |
| everything else | 2.6% |

## 2026-11-30: three changes on the emulator's side

Each is paired on the Mac mini: `w1`, unit, 262,144-word heap floor, five
rounds, a fresh emulator per run, order reversed every other round. Every
run equals the reference.

| change | before, median (range), s | after, median (range), s | after / before, per round |
| --- | ---: | ---: | --- |
| a waiting CPU goes to the next event (`raw/2026-11-30/idle-w1`) | 15.97 (15.70 to 17.16) | 13.98 (13.65 to 14.83) | 0.84 to 0.88 |
| a 16 MiB memory that cannot grow (`raw/2026-11-30/fixed-w1`) | 13.54 (13.36 to 13.63) | 11.88 (11.72 to 11.96) | 0.86 to 0.89 |

With both, `w1` runs at 2,101,567 instructions a second (2,088,387 to
2,131,884). The first change does nothing in real time: with a wall clock a
waiting CPU sleeps or counts, as in SIMH, because jumping fed the clock's
own calibration (the guest counted 111 billion cycles in 20 seconds).

The module's memory was 10 pages that grow. erlang_wasm 0.15 keeps a memory
whose maximum is its size, a power of two above 1 MiB, in one piece.

## 2026-11-30: boot time in real time

From launch to the single-user prompt, through `pdp11_beam:boot/1`, unit,
Mac mini, three launches each:

| build | seconds |
| --- | --- |
| commit 8b6ec8a | 18.9, 19.9, 18.6 |
| commit 02f43c3, the fixed memory | 16.5, 16.6, 17.3 |

About 4.8 s of that is the guest's own wait (above), which in real time is
wall time. The machine is set up 0.4 s after launch and the boot program's
prompt is there at 0.55 s. `halt` takes about 13 s more: 2.11BSD sleeps
before it halts. An idle guest at its prompt ran about 73,000 instructions
in 5 s, its 250 clock ticks, and the runner slept in between.

## 2026-11-30: erlang_wasm 0.16.0

The project moved from 0.15.1 to 0.16.0 the day it was released. On the Mac
mini, same module, each version with its own unit:

- **Same answer.** `w0` interpreted and on the unit, `w1` on the unit (five
  runs) and on the tier, `w2` on the unit and on the tier equal the
  reference. `w1` and `w2` were not run interpreted on 0.16.0.
- **`w1`, unit, 262,144-word heap floor, five pairs**
  (`raw/2026-11-30/v016-w1`): 0.15.1 took 11.77 s (11.69 to 12.09), 0.16.0
  11.11 s (11.07 to 11.22); 0.16.0 took 0.92 to 0.95 of 0.15.1's time in
  every round, and runs 2,247,774 instructions a second (2,225,343 to
  2,256,100).
- **Building the unit**: 76 s and 8.2 GB peak, an 11.3 MB file (72.6 s,
  5.3 GB and 10.3 MB on 0.15.1, before the fixed memory).

A profile of `w1` taken on 0.15.1 after the fixed memory (development
machine, 8,948 samples, one run) had put 78.3% of the time in generated
code, 9.8% in the memory helpers and 7.4% in `wasm_exec:set_global_at/4`,
the C stack pointer, which 0.16.0 makes cheaper.

## 2026-11-30: the background tier against the unit, window by window

One run per mode and version on the Mac mini, a longer workload (131.6
million instructions), the time of each window of 5 million instructions
(`raw/2026-11-30/tier-windows.txt`):

| | first window | second | every later window |
| --- | ---: | ---: | --- |
| unit, 0.15.1 | 2.40 s | 2.38 s | 2.12 to 2.57 s, mostly 2.33 |
| tier, 0.15.1 | 18.94 s | 4.48 s | 2.16 to 3.24 s, mostly 2.94 |
| unit, 0.16.0 | 2.26 s | 2.27 s | 2.06 to 2.43 s, mostly 2.21 |
| tier, 0.16.0 | 18.99 s | 6.70 s | 2.06 to 2.83 s, mostly 2.55 |

The tier is there after about 25 s and 10 million instructions. Once there
it stays slower than the unit: about 26% on 0.15.1 and about 15% on 0.16.0.
On 0.16.0 the tier compiled 231 functions and the process ran 269: the
functions that first ran after the tier chose what to compile, which it does
once, stay interpreted. That is a reading of two counters, not a measured
cause.

## 2026-12-08: erlang_wasm 0.22.0

The project moved from 0.16.0 to 0.22.0 the day it was released. 0.22.0
lets compiled code reach a memory that can never change shape directly,
which is what the module's 16 MiB fixed memory is. Measured on the
development machine (Apple M4 Pro, OTP 29), busy, load 11 to 25, so these
times do not compare with the Mac mini's above; the ratio between the two
versions does. Same module, each version with its own unit:

- **Same answer.** On 0.22.0, `w0` interpreted and on the unit, `w1` on the
  unit (five runs) and on the tier, `w2` on the unit and on the tier equal
  the reference (`raw/2026-12-08/v022-modes.txt`).
- **`w1`, unit, 262,144-word heap floor, five pairs**
  (`raw/2026-12-08/v022-w1`): 0.16.0 took 13.95 s (13.72 to 15.25), 0.22.0
  10.46 s (10.35 to 10.62); 0.22.0 took 0.68 to 0.76 of 0.16.0's time in
  every round, median 0.75, and runs 2,387,441 instructions a second
  (2,351,919 to 2,413,979).
- **Building the unit**, one build each: 0.16.0 147 s (97 s of CPU), 4.6 GB
  peak, an 11.3 MB file; 0.22.0 72 s (54 s of CPU), 3.7 GB peak, a 6.4 MB
  file. Both compile 1,047 functions and leave out the same 2.

The 0.16.0 unit rebuilt here is byte for byte the one committed on
2026-11-30, so the baseline is what the project shipped.

## 2026-12-10: erlang_wasm 0.23.0

The project moved from 0.22.0 to 0.23.0. Nothing in 0.23.0 touches this
module's path: its new functions build a unit from what requests run, and
its slower paths are on OTP 29.2, where this machine runs 29.1.3. The unit
built by 0.22.0 would still load (same ABI), but `make unit` builds it
again for a new runtime version. Development machine (Apple M4 Pro), load 7
to 11:

- **Same answer.** On 0.23.0, `w0` interpreted and on the unit, `w1` on the
  unit (five runs) and on the tier, `w2` on the unit and on the tier equal
  the reference (`raw/2026-12-10/v023-modes.txt`).
- **`w1`, unit, 262,144-word heap floor, five pairs**
  (`raw/2026-12-10/v023-w1`): 0.22.0 took 10.42 s (10.31 to 10.69), 0.23.0
  10.50 s (10.46 to 10.64); 0.23.0 took 0.98 to 1.02 of 0.22.0's time,
  median 1.01, which is no change at this load. 0.23.0 runs 2,379,027
  instructions a second (2,346,615 to 2,388,583).
- **Building the unit**: 77 s (56 s of CPU), 3.5 GB peak, the same 6.4 MB
  and 1,047 functions as on 0.22.0.
