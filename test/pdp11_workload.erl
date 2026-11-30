-module(pdp11_workload).
-moduledoc """
Run one of the reference workloads on erlang_wasm and compare it with what
the native reference recorded in `test/ref/`.

A workload is two files: `NAME.ini`, SIMH commands ending in `boot UNIT` or
`go`, and `NAME.script`, the keys to type: `EXPECT <tab> SEND` a line, taken
in order. The console here follows exactly the rule of the reference's driver
(`c_src/pdp11_ref.c`), which is what makes the two runs comparable cycle for
cycle. A run is deterministic and never sleeps.
""".

-export([run/2, check/2, main/1]).

-define(TAIL, 256).
-define(STATE, pdp11_workload_state).

-doc """
Run workload `Name` (`"w0"`, `"w1"`, `"w2"`) from the directory `root`.

Options: `root` (the project directory, default the current one), `mode`
(`interpreted`, `tier`: compiled in the background by erlang_wasm, or `unit`:
on the unit built ahead of time; default `unit` when the unit file exists and
`tier` otherwise), `slice` (cycles per call, default 100000), `disk` (the
disk image to copy, default `priv/disks/211bsd_rp.dsk` under `root`),
`heap_words` (run in a process of its own with this minimum heap size, in
words; default: run in the calling process).

The result holds the console bytes, the result line in the reference's
format, and two wall times in milliseconds: `wall_ms` for the run alone, from
the first slice to the halt, and `total_ms` from before the module is loaded,
which also counts loading the unit, instantiating and the set-up commands.
""".
-spec run(string(), map()) -> {ok, map()} | {error, term()}.
run(Name, #{heap_words := Words} = Opts) ->
    %% The emulator allocates on the heap of the process that calls it. With
    %% a small heap that process collects all the time.
    {Pid, Ref} = spawn_opt(fun() ->
                                   exit({ran, run(Name, maps:remove(heap_words,
                                                                    Opts))})
                           end,
                           [monitor, {min_heap_size, Words}]),
    receive
        {'DOWN', Ref, process, Pid, {ran, Result}} -> Result;
        {'DOWN', Ref, process, Pid, Reason} -> {error, Reason}
    end;
run(Name, Opts) ->
    Root = maps:get(root, Opts, "."),
    Ref = filename:join([Root, "test", "ref"]),
    {ok, Ini} = file:read_file(filename:join(Ref, Name ++ ".ini")),
    {ok, Script} = file:read_file(filename:join(Ref, Name ++ ".script")),
    Steps = steps(Script),
    Dir = scratch(),
    try
        Disk = maps:get(disk, Opts,
                        filename:join([Root, "priv", "disks", "211bsd_rp.dsk"])),
        EmuOpts0 = maps:merge(
                     #{deterministic => true,
                       con_out => fun con_out/1, con_poll => fun con_poll/0},
                     mode(maps:get(mode, Opts, default))),
        NeedsDisk = binary:match(Ini, ~"%DISK%") =/= nomatch,
        EmuOpts = case NeedsDisk of
                      false -> EmuOpts0;
                      true -> EmuOpts0#{disk_dir => Dir}
                  end,
        put(?STATE, #{steps => Steps, cur => 0, tail => <<>>, keys => <<>>,
                      out => []}),
        Start = erlang:monotonic_time(millisecond),
        maybe
            ok ?= copy_disk(NeedsDisk, Disk, Ref, Dir),
            {ok, Emu} ?= pdp11_emu:open(EmuOpts),
            ok ?= setup(Emu, lines(Ini)),
            T0 = erlang:monotonic_time(millisecond),
            {ok, Stop} ?= loop(Emu, maps:get(slice, Opts, 100000)),
            T1 = erlang:monotonic_time(millisecond),
            Wall = T1 - T0,
            #{cur := Cur, out := Out} = get(?STATE),
            Result = #{unit => pdp11_emu:unit(Emu),
                       out => iolist_to_binary(lists:reverse(Out)),
                       result => result_line(Emu, Stop, Cur, length(Steps)),
                       instructions => pdp11_emu:instructions(Emu),
                       wall_ms => Wall,
                       total_ms => T1 - Start,
                       jit => wasm_jit:counts()},
            _ = pdp11_emu:close(Emu),
            {ok, Result}
        end
    after
        erase(?STATE),
        file:del_dir_r(Dir)
    end.

-doc "Compare a result with the reference's files. `ok`, or what differs.".
-spec check(string(), map()) -> ok | {different, [atom()]}.
check(Name, #{out := Out, result := Line} = Result) ->
    Root = maps:get(root, Result, "."),
    Ref = filename:join([Root, "test", "ref"]),
    {ok, RefOut} = file:read_file(filename:join(Ref, Name ++ ".out")),
    {ok, RefLine} = file:read_file(filename:join(Ref, Name ++ ".result")),
    case [What || {What, false} <- [{console, Out =:= RefOut},
                                    {result, Line =:= RefLine}]] of
        [] -> ok;
        Different -> {different, Different}
    end.

-doc """
`erl -noshell -pa ... -run pdp11_workload main NAME [MODE [HEAP_WORDS]]`, from
the project directory. Prints the verdict and the result line, and exits 0 when the run
equals the reference and ran the way it was asked to: an `interpreted` run
that entered compiled code, or a `tier` or `unit` run that never did, fails.
""".
-spec main([string()]) -> no_return().
main([Name | Rest]) ->
    {ok, _} = application:ensure_all_started(wasm),
    {Mode, Opts} = case Rest of
                       [] -> {default, #{}};
                       [M] -> {list_to_existing_atom(M), #{}};
                       [M, W] -> {list_to_existing_atom(M),
                                  #{heap_words => list_to_integer(W)}}
                   end,
    case run(Name, Opts#{mode => Mode}) of
        {ok, #{result := Line, wall_ms := Wall, total_ms := Total,
               instructions := N,
               jit := #{entered := Entered, reentered := Reentered},
               unit := Unit} = Result} ->
            Verdict = check(Name, Result),
            Ran = ran_as_asked(Mode, Unit, Entered + Reentered),
            io:format("~s ~s~s: ~p ~p wall_ms=~b total_ms=~b ips=~b unit=~p "
                      "entered=~b reentered=~b~n~s",
                      [Name, Mode, heap(Opts), Verdict, Ran, Wall, Total,
                       N * 1000 div max(Wall, 1), Unit, Entered, Reentered,
                       Line]),
            halt(case {Verdict, Ran} of {ok, ok} -> 0; _ -> 1 end);
        {error, Reason} ->
            io:format("~s ~s: error ~p~n", [Name, Mode, Reason]),
            halt(2)
    end.

heap(#{heap_words := Words}) -> " heap=" ++ integer_to_list(Words);
heap(#{}) -> "".

mode(interpreted) -> #{compile => false};
mode(tier) -> #{compile => true, unit => none};
mode(unit) -> #{compile => true};
mode(default) -> #{}.

ran_as_asked(interpreted, _Unit, 0) -> ok;
ran_as_asked(interpreted, _Unit, _) -> entered_compiled_code;
ran_as_asked(unit, Unit, _) when Unit =/= ok -> {no_unit, Unit};
ran_as_asked(default, _Unit, _) -> ok;
ran_as_asked(_, _Unit, 0) -> never_entered_compiled_code;
ran_as_asked(_, _Unit, _) -> ok.

setup(Emu, [~"go"]) ->
    pdp11_emu:go(Emu);
setup(Emu, [<<"boot ", Unit/binary>>]) ->
    pdp11_emu:boot(Emu, Unit);
setup(Emu, [Line | Rest]) ->
    Cmd = binary:replace(Line, ~"%DISK%", ~"/disks/w.dsk"),
    case pdp11_emu:command(Emu, Cmd) of
        ok -> setup(Emu, Rest);
        {error, Reason} -> {error, {Line, Reason}}
    end;
setup(_Emu, []) ->
    {error, no_boot_or_go}.

loop(Emu, Slice) ->
    case pdp11_emu:run(Emu, Slice) of
        slice -> loop(Emu, Slice);
        {stop, Code} -> {ok, Code};
        {error, _} = Error -> Error
    end.

result_line(Emu, Stop, Cur, Total) ->
    iolist_to_binary(
      io_lib:format("stop=~b cycles=~b instructions=~b aborts=~b steps=~b/~b~n",
                    [Stop, pdp11_emu:cycles(Emu), pdp11_emu:instructions(Emu),
                     pdp11_emu:aborts(Emu), Cur, Total])).

%% The scripted console: the reference driver's rule, byte for byte.

con_out(Byte) ->
    #{steps := Steps, cur := Cur, tail := Tail0, keys := Keys, out := Out} =
        S = get(?STATE),
    S1 = S#{out := [Byte | Out]},
    case Cur < length(Steps) of
        false ->
            put(?STATE, S1);
        true ->
            Tail1 = case byte_size(Tail0) of
                        ?TAIL -> binary:part(Tail0, 1, ?TAIL - 1);
                        _ -> Tail0
                    end,
            Tail = <<Tail1/binary, Byte>>,
            {Expect, Send} = lists:nth(Cur + 1, Steps),
            ELen = byte_size(Expect),
            case byte_size(Tail) >= ELen andalso
                 binary:part(Tail, byte_size(Tail) - ELen, ELen) =:= Expect of
                true ->
                    put(?STATE, S1#{cur := Cur + 1, tail := <<>>,
                                    keys := <<Keys/binary, Send/binary>>});
                false ->
                    put(?STATE, S1#{tail := Tail})
            end
    end.

con_poll() ->
    case get(?STATE) of
        #{keys := <<Key, Rest/binary>>} = S ->
            put(?STATE, S#{keys := Rest}),
            Key;
        #{} ->
            -1
    end.

lines(Bin) ->
    [L || L0 <- binary:split(Bin, ~"\n", [global]),
          L <- [string:trim(L0, trailing, "\r")],
          L =/= <<>>, binary:first(L) =/= $;].

steps(Script) ->
    [begin
         [Expect, Send] = binary:split(L, ~"\t"),
         {unescape(Expect), unescape(Send)}
     end || L <- lines(Script)].

unescape(<<$\\, $r, R/binary>>) -> <<$\r, (unescape(R))/binary>>;
unescape(<<$\\, $n, R/binary>>) -> <<$\n, (unescape(R))/binary>>;
unescape(<<$\\, $t, R/binary>>) -> <<$\t, (unescape(R))/binary>>;
unescape(<<$\\, $e, R/binary>>) -> <<27, (unescape(R))/binary>>;
unescape(<<$\\, $x, H:2/binary, R/binary>>) ->
    <<(binary_to_integer(H, 16)), (unescape(R))/binary>>;
unescape(<<$\\, C, R/binary>>) -> <<C, (unescape(R))/binary>>;
unescape(<<C, R/binary>>) -> <<C, (unescape(R))/binary>>;
unescape(<<>>) -> <<>>.

%% A run is only comparable with the reference when it starts from the image
%% the reference started from: a disk a machine has booted from carries
%% another date and another instruction count.
copy_disk(false, _Disk, _Ref, _Dir) ->
    ok;
copy_disk(true, Disk, Ref, Dir) ->
    {ok, Line} = file:read_file(filename:join(Ref, "disk.sha256")),
    [Expected | _] = binary:split(Line, ~" "),
    Copy = filename:join(Dir, "w.dsk"),
    maybe
        {ok, _} ?= file:copy(Disk, Copy),
        ok ?= file:change_mode(Copy, 8#600),
        {ok, Bytes} ?= file:read_file(Copy),
        Sha = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
        case Sha of
            Expected -> ok;
            _ -> {error, {not_the_reference_disk, Disk}}
        end
    else
        {error, Reason} -> {error, {no_disk, Disk, Reason}}
    end.

scratch() ->
    Base = filename:basedir(user_cache, "pdp11_beam"),
    Dir = filename:join(Base, "run-" ++ integer_to_list(
                                           erlang:unique_integer([positive]))
                              ++ "-" ++ os:getpid()),
    ok = filelib:ensure_path(Dir),
    Dir.
