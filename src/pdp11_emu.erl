-module(pdp11_emu).
-moduledoc """
The emulator module, one call at a time.

`priv/pdp11.wasm` is SIMH's PDP-11 built as a WebAssembly reactor. This module
instantiates it on erlang_wasm and wraps each of its entry points; it holds no
process and no loop. The instance lives in the process that called `open/1`,
and every other function must be called from that process.

The order of calls is the module's contract (`c_src/pdp11_front.c`):
`open/1`, then `command/2` for each set-up line, then `boot/2` or `go/1`,
then `run/2` again and again, then `close/1`.

A failure is a value. `{error, {emulator, Code}}` carries SIMH's own status
code, an integer; `{error, Map}` is an erlang_wasm error, a trap for example.
""".

-export([open/1, command/2, boot/2, go/1, run/2, close/1]).
-export([cycles/1, instructions/1, aborts/1, unit/1, wasm_file/0]).
-export_type([emu/0, opts/0]).

-doc "An open emulator. Use it only in the process that opened it.".
-opaque emu() :: #{inst := wasm:instance(), buf := non_neg_integer(),
                   size := pos_integer(),
                   unit := ok | none | {miss, atom()}}.

-doc """
- `wasm`: the module's file (default: `priv/pdp11.wasm` of this application).
- `disk_dir`: a host directory the emulator sees as `/disks`, read and write.
  Without it the emulator has no file at all.
- `deterministic`: the guest clock ticks every fixed number of instructions
  and wall time never paces the guest (default `false`).
- `compile`: let erlang_wasm run the module on compiled code (default
  `true`).
- `unit`: the module's compiled code built ahead of time, or `none`. The
  default is the `.unit` file beside the module, when there is one. Without a
  unit erlang_wasm compiles in the background what the machine has run.
- `con_out`: called with each byte the guest prints on its console.
- `con_poll`: asked for a key; answers a byte, or -1 when none is waiting.
- `idle`: told that the guest waits for the given number of milliseconds.
- `log`: called with what SIMH itself prints (its messages, not the guest's).

The four funs run in the calling process, inside `run/2`.
""".
-type opts() :: #{wasm => file:name_all(),
                  disk_dir => file:name_all(),
                  deterministic => boolean(),
                  compile => boolean(),
                  unit => file:name_all() | none,
                  con_out => fun((byte()) -> term()),
                  con_poll => fun(() -> -1..255),
                  idle => fun((non_neg_integer()) -> term()),
                  log => fun((binary()) -> term())}.

%% SIMH's SCPE_STEP: the slice ran out and the machine is still running.
-define(SLICE_OVER, 73).

-doc "The emulator module that ships with this application.".
-spec wasm_file() -> file:filename().
wasm_file() ->
    filename:join(code:priv_dir(pdp11_beam), "pdp11.wasm").

-doc "Load and instantiate the emulator, and initialise SIMH.".
-spec open(opts()) -> {ok, emu()} | {error, term()}.
open(Opts) ->
    File = maps:get(wasm, Opts, wasm_file()),
    maybe
        {ok, Bin} ?= read(File),
        {ok, Mod} ?= wasm:load(Bin),
        Unit = preload(Opts, File),
        Imports = maps:merge(wasi_preview1:imports(wasi(Opts)), host(Opts)),
        {ok, Inst} ?= wasm:instantiate(
                        Mod, Imports,
                        #{compile => maps:get(compile, Opts, true),
                          fuel => infinity, timeout => infinity}),
        {ok, []} ?= wasm:call(Inst, ~"_initialize", []),
        {ok, [Buf]} ?= wasm:call(Inst, ~"pdp11_cmdbuf", []),
        {ok, [Size]} ?= wasm:call(Inst, ~"pdp11_cmdbuf_size", []),
        Flags = case maps:get(deterministic, Opts, false) of
                    true -> 1;
                    false -> 0
                end,
        ok ?= status(wasm:call(Inst, ~"pdp11_init", [Flags])),
        {ok, #{inst => Inst, buf => Buf, size => Size, unit => Unit}}
    end.

%% Before the instance exists, so that its first call already runs on the
%% unit's code. The calling process holds the unit for as long as it lives.
preload(#{compile := false}, _File) ->
    none;
preload(Opts, File) ->
    case maps:get(unit, Opts, default) of
        none -> none;
        default -> preload_file(unicode:characters_to_list(File) ++ ".unit");
        Unit -> preload_file(Unit)
    end.

preload_file(Unit) ->
    case filelib:is_regular(Unit) of
        true -> wasm:preload(Unit);
        false -> none
    end.

read(File) ->
    case file:read_file(File) of
        {ok, _} = Ok -> Ok;
        {error, _} -> {error, {no_emulator, File}}
    end.

wasi(Opts) ->
    Log = maps:get(log, Opts, fun(_) -> ok end),
    Dirs = case Opts of
               #{disk_dir := Dir} -> [{~"/disks", Dir, write}];
               #{} -> []
           end,
    #{args => [~"pdp11"], dirs => Dirs, stdout => Log, stderr => Log}.

host(Opts) ->
    Out = maps:get(con_out, Opts, fun(_) -> ok end),
    Poll = maps:get(con_poll, Opts, fun() -> -1 end),
    Idle = maps:get(idle, Opts, fun(_) -> ok end),
    #{{~"pdp11", ~"con_out"} =>
          fun(_Ctx, [Byte]) -> Out(Byte band 255), {ok, []} end,
      {~"pdp11", ~"con_poll"} =>
          fun(_Ctx, []) -> {ok, [Poll()]} end,
      {~"pdp11", ~"idle"} =>
          fun(_Ctx, [Ms]) -> Idle(max(Ms, 0)), {ok, []} end}.

-doc """
Run one SIMH command, `set cpu 11/70` for example.

The commands that run the machine or read a command file are refused with
`{error, {emulator, 89}}`: use `boot/2`, `go/1` and `run/2`.
""".
-spec command(emu(), iodata()) -> ok | {error, term()}.
command(Emu, Line) ->
    with_line(Emu, Line, ~"pdp11_cmd").

-doc "Reset the machine and load the bootstrap of a unit, `rp0` for example.".
-spec boot(emu(), iodata()) -> ok | {error, term()}.
boot(Emu, Unit) ->
    with_line(Emu, Unit, ~"pdp11_boot").

-doc "Get ready to run from the current program counter, without a reset.".
-spec go(emu()) -> ok | {error, term()}.
go(#{inst := Inst}) ->
    status(call(Inst, ~"pdp11_go", [])).

with_line(#{inst := Inst, buf := Buf, size := Size}, Line0, Export) ->
    Line = iolist_to_binary(Line0),
    case byte_size(Line) < Size andalso binary:match(Line, <<0>>) =:= nomatch of
        false ->
            {error, {bad_line, Line}};
        true ->
            maybe
                ok ?= wasm:write_memory(Inst, Buf, <<Line/binary, 0>>),
                status(call(Inst, Export, []))
            end
    end.

-doc """
Run at most `Cycles` simulated cycles.

`slice` means the slice ran out and the machine is still running: call again.
`{stop, Code}` means SIMH stopped; `Code` is its stop code, 16 when the guest
executed HALT.
""".
-spec run(emu(), pos_integer()) -> slice | {stop, integer()} | {error, term()}.
run(#{inst := Inst}, Cycles) when is_integer(Cycles), Cycles > 0 ->
    case call(Inst, ~"pdp11_run", [Cycles]) of
        {ok, [?SLICE_OVER]} -> slice;
        {ok, [Code]} -> {stop, Code};
        {error, _} = Error -> Error
    end.

-doc """
Simulated cycles since `open/1`: instructions executed, plus the cycles the
guest spent waiting for an interrupt.
""".
-spec cycles(emu()) -> non_neg_integer().
cycles(#{inst := Inst}) ->
    {ok, [Cycles]} = call(Inst, ~"pdp11_cycles", []),
    trunc(Cycles).

-doc "Instructions the guest really executed since `open/1`.".
-spec instructions(emu()) -> non_neg_integer().
instructions(#{inst := Inst}) ->
    {ok, [N]} = call(Inst, ~"pdp11_instructions", []),
    trunc(N).

-doc "Faults the guest CPU took: each one is a `longjmp` inside the emulator.".
-spec aborts(emu()) -> non_neg_integer().
aborts(#{inst := Inst}) ->
    {ok, [N]} = call(Inst, ~"pdp11_aborts", []),
    N.

-doc """
Whether the emulator runs on a unit built ahead of time: `ok`, `none` when no
unit file was there or asked for, `{miss, Reason}` when erlang_wasm refused
the file, one built for another version for example.
""".
-spec unit(emu()) -> ok | none | {miss, atom()}.
unit(#{unit := Unit}) ->
    Unit.

-doc "Flush and close every file the emulator has open.".
-spec close(emu()) -> ok | {error, term()}.
close(#{inst := Inst}) ->
    status(call(Inst, ~"pdp11_stop", [])).

%% A call that cannot raise. erlang_wasm returns a guest failure as a value;
%% a host fun of the caller that raises comes back as a trap. The `try' is
%% for what is left.
call(Inst, Export, Args) ->
    try
        wasm:call(Inst, Export, Args)
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

status({ok, [0]}) -> ok;
status({ok, [Code]}) -> {error, {emulator, Code}};
status({error, _} = Error) -> Error.
