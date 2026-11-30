-module(pdp11_vm).
-moduledoc """
The machine: one process that answers for it, and one that runs it.

`pdp11_vm` is a registered `gen_server`, so a node runs one machine at a
time and two machines can never write the same disk image from one node. It
starts the console and the runner, and tells the process that booted it how
the machine ended.

The runner owns the emulator (`pdp11_emu`). It runs the guest in slices of
about 50 ms; between two slices the machine is at rest, which is when a stop
request is taken and the disk file is closed. Keys reach the runner as
messages and the guest finds them when it polls its keyboard. An idle guest
makes the runner sleep until its next clock tick, or until a key arrives.

The runner has a heap floor: the emulator allocates on the heap of the
process that calls it, and without a floor a third of the time went to
garbage collection (`test/audit/PERF.md`).
""".
-behaviour(gen_server).

-export([start_link/1, stop/1, write/2, subscribe/2, unsubscribe/2, info/1]).
-export([await/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% Keys waiting for the guest, at most.
-define(MAX_KEYS, 65536).
%% Words. See the moduledoc.
-define(RUNNER_HEAP, 262144).
%% A slice is steered towards this many milliseconds.
-define(SLICE_MS, 50).
-define(MIN_SLICE, 1000).
-define(MAX_SLICE, 4000000).
%% SIMH's stop code for a HALT instruction.
-define(STOP_HALT, 16).
%% How much of what SIMH itself prints is kept, for an error report.
-define(LOG_KEPT, 4096).

%% The shared counters: keys waiting, cycles, instructions.
-define(IX_KEYS, 1).
-define(IX_CYCLES, 2).
-define(IX_INSTRUCTIONS, 3).

-record(st, {owner, runner, console, shared, unit, started, ended = false}).

-spec start_link(map()) -> {ok, pid()} | {error, term()}.
start_link(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts,
                          [{timeout, infinity}]).

-spec stop(pid()) -> ok.
stop(Vm) ->
    try gen_server:call(Vm, stop, infinity)
    catch exit:_ -> ok
    end.

-spec write(pid(), iodata()) -> ok | {error, full}.
write(Vm, Bytes) ->
    gen_server:call(Vm, {write, iolist_to_binary(Bytes)}, infinity).

-spec subscribe(pid(), pid()) -> ok.
subscribe(Vm, Pid) -> gen_server:call(Vm, {subscribe, Pid}, infinity).

-spec unsubscribe(pid(), pid()) -> ok.
unsubscribe(Vm, Pid) -> gen_server:call(Vm, {unsubscribe, Pid}, infinity).

-spec info(pid()) -> map().
info(Vm) -> gen_server:call(Vm, info, infinity).

-spec await(pid(), binary(), timeout()) ->
          {ok, binary()} | {error, timeout | busy | ended}.
await(Vm, Pattern, Timeout) ->
    try gen_server:call(Vm, console, infinity) of
        Console -> pdp11_console:await(Console, Pattern, Timeout)
    catch
        exit:_ -> {error, ended}
    end.

%%% ---------------------------------------------------------- gen_server ---

init(Opts) ->
    process_flag(trap_exit, true),
    Shared = atomics:new(3, [{signed, false}]),
    Self = self(),
    {ok, Console} = pdp11_console:start_link(
                      maps:get(console, Opts, none),
                      maps:with([owner, output], Opts)),
    Runner = spawn_opt(fun() -> runner(Self, Console, Shared, Opts) end,
                       [link, {min_heap_size, ?RUNNER_HEAP}]),
    receive
        {Runner, started, Unit} ->
            {ok, #st{owner = maps:get(owner, Opts, undefined),
                     runner = Runner, console = Console, shared = Shared,
                     unit = Unit,
                     started = erlang:monotonic_time(millisecond)}};
        {Runner, failed, Reason} ->
            {error, Reason};
        {'EXIT', Runner, Reason} ->
            {error, Reason}
    end.

handle_call({write, Bytes}, _From, #st{shared = Shared, runner = Runner} = St) ->
    Size = byte_size(Bytes),
    case atomics:get(Shared, ?IX_KEYS) + Size > ?MAX_KEYS of
        true ->
            {reply, {error, full}, St};
        false ->
            ok = atomics:add(Shared, ?IX_KEYS, Size),
            Runner ! {keys, Bytes},
            {reply, ok, St}
    end;
handle_call({subscribe, Pid}, _From, #st{console = Console} = St) ->
    {reply, pdp11_console:subscribe(Console, Pid), St};
handle_call({unsubscribe, Pid}, _From, #st{console = Console} = St) ->
    {reply, pdp11_console:unsubscribe(Console, Pid), St};
handle_call(console, _From, #st{console = Console} = St) ->
    {reply, Console, St};
handle_call(info, _From, #st{shared = Shared, unit = Unit, started = T0} = St) ->
    {reply, #{cycles => atomics:get(Shared, ?IX_CYCLES),
              instructions => atomics:get(Shared, ?IX_INSTRUCTIONS),
              keys_waiting => atomics:get(Shared, ?IX_KEYS),
              compiled => Unit,
              uptime_ms => erlang:monotonic_time(millisecond) - T0}, St};
handle_call(stop, _From, #st{runner = Runner} = St) ->
    %% The runner takes it between two slices, closes the disk file and
    %% answers; a runner that is gone has nothing left to close.
    Runner ! stop,
    receive
        {Runner, ended, _Reason} -> ok;
        {'EXIT', Runner, _} -> ok
    end,
    {stop, normal, ok, St#st{ended = true}}.

handle_cast(_Msg, St) ->
    {noreply, St}.

handle_info({Runner, ended, Reason}, #st{runner = Runner} = St) ->
    {stop, normal, tell(Reason, St)};
handle_info({'EXIT', Runner, Reason}, #st{runner = Runner} = St) ->
    {stop, normal, tell({error, Reason}, St)};
handle_info({'EXIT', Console, Reason}, #st{console = Console} = St) ->
    {stop, normal, tell({error, {console, Reason}}, St)};
handle_info(_Msg, St) ->
    {noreply, St}.

terminate(_Reason, #st{runner = Runner, console = Console}) ->
    exit(Runner, kill),
    exit(Console, kill),
    ok.

tell(_Reason, #st{ended = true} = St) -> St;
tell(_Reason, #st{owner = undefined} = St) -> St#st{ended = true};
tell(Reason, #st{owner = Owner} = St) ->
    Owner ! {pdp11_exit, self(), Reason},
    St#st{ended = true}.

%%% -------------------------------------------------------------- runner ---

%% The runner's own state is in its process dictionary, because the three
%% host functions are called from inside the emulator with nothing but
%% their arguments.
runner(Vm, Console, Shared, Opts) ->
    put(pdp11_console, Console),
    put(pdp11_shared, Shared),
    put(pdp11_keys, <<>>),
    put(pdp11_out, []),
    put(pdp11_log, <<>>),
    Disk = maps:get(disk, Opts),
    Deterministic = maps:get(deterministic, Opts, false),
    EmuOpts = maps:merge(
                maps:with([wasm, unit, compile], Opts),
                #{disk_dir => filename:dirname(Disk),
                  deterministic => Deterministic,
                  con_out => fun con_out/1, con_poll => fun con_poll/0,
                  idle => fun idle/1, log => fun log/1}),
    maybe
        {ok, Lines} ?= setup_lines(maps:get(setup, Opts), Disk, Deterministic),
        {ok, Emu} ?= pdp11_emu:open(EmuOpts),
        ok ?= setup(Emu, Lines),
        Vm ! {self(), started, pdp11_emu:unit(Emu)},
        Reason = loop(Emu, 10000),
        flush_out(),
        _ = pdp11_emu:close(Emu),
        Vm ! {self(), ended, Reason}
    else
        {error, Why} -> Vm ! {self(), failed, Why}
    end.

setup_lines(File, Disk, Deterministic) ->
    case file:read_file(File) of
        {ok, Bin} ->
            Guest = <<"/disks/", (unicode:characters_to_binary(
                                    filename:basename(Disk)))/binary>>,
            Lines = [binary:replace(L, ~"%DISK%", Guest)
                     || L0 <- binary:split(Bin, ~"\n", [global]),
                        L <- [string:trim(L0, trailing, "\r")],
                        L =/= <<>>, binary:first(L) =/= $;],
            %% Real time: let the guest's WAIT instruction sleep.
            Idle = [~"set cpu idle" || not Deterministic],
            {ok, Idle ++ Lines};
        {error, _} ->
            {error, {no_setup, File}}
    end.

setup(Emu, [<<"boot ", Unit/binary>>]) ->
    emulator(~"boot", pdp11_emu:boot(Emu, Unit));
setup(Emu, [Line | Rest]) ->
    case emulator(Line, pdp11_emu:command(Emu, Line)) of
        ok -> setup(Emu, Rest);
        {error, _} = Error -> Error
    end;
setup(_Emu, []) ->
    {error, {no_setup, no_boot_line}}.

emulator(_Line, ok) -> ok;
emulator(Line, {error, {emulator, Code}}) ->
    {error, {emulator, Line, Code, get(pdp11_log)}};
emulator(_Line, {error, _} = Error) -> Error.

loop(Emu, Slice) ->
    flush_out(),
    receive
        stop -> stop
    after 0 ->
        T0 = erlang:monotonic_time(millisecond),
        case pdp11_emu:run(Emu, Slice) of
            slice ->
                counters(Emu),
                loop(Emu, steer(Slice, erlang:monotonic_time(millisecond) - T0));
            {stop, ?STOP_HALT} ->
                counters(Emu),
                halt;
            {stop, Code} ->
                counters(Emu),
                {stopped, Code};
            {error, Reason} ->
                {error, Reason}
        end
    end.

%% Twice as long when a slice came back early, half when it overran. An idle
%% guest sleeps inside its slice, so its slices are long in wall time and
%% short in work: both ends are bounded.
steer(Slice, Ms) when Ms < ?SLICE_MS div 2 -> min(Slice * 2, ?MAX_SLICE);
steer(Slice, Ms) when Ms > ?SLICE_MS * 2 -> max(Slice div 2, ?MIN_SLICE);
steer(Slice, _Ms) -> Slice.

counters(Emu) ->
    Shared = get(pdp11_shared),
    atomics:put(Shared, ?IX_CYCLES, pdp11_emu:cycles(Emu)),
    atomics:put(Shared, ?IX_INSTRUCTIONS, pdp11_emu:instructions(Emu)).

%% The host functions.

con_out(Byte) ->
    put(pdp11_out, [Byte | get(pdp11_out)]).

%% The guest polls its keyboard at every clock tick: output goes out at
%% least that often.
con_poll() ->
    flush_out(),
    take_keys(),
    case get(pdp11_keys) of
        <<Key, Rest/binary>> ->
            put(pdp11_keys, Rest),
            ok = atomics:sub(get(pdp11_shared), ?IX_KEYS, 1),
            Key;
        <<>> ->
            -1
    end.

idle(Ms) ->
    flush_out(),
    take_keys(),
    case get(pdp11_keys) of
        <<>> ->
            receive
                {keys, Bytes} -> put(pdp11_keys, Bytes);
                stop -> self() ! stop
            after Ms -> ok
            end;
        _ ->
            ok
    end.

take_keys() ->
    receive
        {keys, Bytes} ->
            put(pdp11_keys, <<(get(pdp11_keys))/binary, Bytes/binary>>),
            take_keys()
    after 0 -> ok
    end.

flush_out() ->
    case get(pdp11_out) of
        [] -> ok;
        Out ->
            put(pdp11_out, []),
            pdp11_console:write(get(pdp11_console),
                                list_to_binary(lists:reverse(Out)))
    end.

log(Bytes) ->
    Log = <<(get(pdp11_log))/binary, Bytes/binary>>,
    Kept = case byte_size(Log) > ?LOG_KEPT of
               true -> binary:part(Log, byte_size(Log) - ?LOG_KEPT, ?LOG_KEPT);
               false -> Log
           end,
    put(pdp11_log, Kept).
