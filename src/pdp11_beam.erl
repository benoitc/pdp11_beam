-module(pdp11_beam).
-moduledoc """
A PDP-11 that boots 2.11BSD, on erlang_wasm.

`start/0` gives you the machine's console in the terminal `erl` runs in;
`make run` does that. `boot/1` gives you the machine as a process: you read
its console by subscribing and you type with `write/2`.

```erlang
{ok, Vm} = pdp11_beam:boot(#{}),
{ok, _} = pdp11_beam:await(Vm, ~": ", 60_000),      % the boot program
ok = pdp11_beam:write(Vm, ~"\r"),
{ok, _} = pdp11_beam:await(Vm, ~"# ", 300_000),     % root's shell
{ok, #{stdout := ~"hello\n", exit_code := 0}} = pdp11_beam:exec(Vm, "echo hello"),
ok = pdp11_beam:stop(Vm).
```

The machine writes its disk image in place. `stop/1` closes the file, but
to the guest it is a power cut: 2.11BSD checks its disks at the next boot.
The clean way is `halt` or `shutdown -h now` in the guest; the CPU halts,
the machine ends by itself and the process that booted it gets
`{pdp11_exit, Vm, halt}`.

A node runs one machine at a time.
""".

-export([main/0, main_tcp/0, start/0, start/1]).
-export([boot/1, stop/1, write/2, subscribe/1, unsubscribe/1, info/1]).
-export([await/3, exec/2, exec/3]).
-export([default_disk/0]).
-export_type([vm/0, boot_opts/0, exit_reason/0, exec_result/0]).

-type vm() :: pid().

-doc """
- `disk`: the disk image to boot, written in place (default:
  `priv/disks/root.dsk`, the machine's copy `make fetch` makes of the image
  it downloads). The emulator can read and write the directory
  that holds it and nothing else: keep disk images in a directory of their
  own.
- `console`: `none` (the default), `stdio` or `{tcp, Port}`, see
  `m:pdp11_console`.
- `output`: a pid subscribed to the console from its first byte.
- `deterministic`: the guest's clock ticks every fixed number of
  instructions and the machine never sleeps, so two runs with the same keys
  at the same points do exactly the same. The default, `false`, is real
  time: the guest's clock follows the wall clock and an idle guest uses no
  CPU.
""".
-type boot_opts() :: #{disk => file:name_all(),
                       console => none | stdio | {tcp, inet:port_number()},
                       output => pid(),
                       deterministic => boolean()}.

-doc """
How a machine ended: `halt`, the guest halted its CPU; `{stopped, Code}`,
SIMH stopped for another reason, `Code` being its stop code; `{error, _}`,
the emulator or the runtime failed.
""".
-type exit_reason() :: halt | {stopped, integer()} | {error, term()}.

-doc "What a command printed, and its exit status; -1 when it could not be read.".
-type exec_result() :: #{stdout := binary(), exit_code := integer()}.

-doc "Boot with the console on this terminal, then halt the node.".
-spec main() -> no_return().
main() -> halt_with(start(#{console => stdio})).

-doc "Boot with the console on `127.0.0.1:2311`, then halt the node.".
-spec main_tcp() -> no_return().
main_tcp() -> halt_with(start(#{console => {tcp, 2311}})).

-doc #{equiv => start(#{})}.
-spec start() -> {exit, exit_reason()} | quit | {error, term()}.
start() -> start(#{}).

-doc """
Boot and wait. `Opts` are `boot/1`'s, with `console` `stdio` unless set.
Answers how it ended: `{exit, Reason}`, or `quit` after Ctrl-] or a closed
console connection, which stops the machine as `stop/1` does.
""".
-spec start(boot_opts()) -> {exit, exit_reason()} | quit | {error, term()}.
start(Opts0) ->
    Opts = maps:merge(#{console => stdio}, Opts0),
    hint(Opts),
    case boot(Opts) of
        {ok, Vm} ->
            unlink(Vm),
            receive
                {pdp11_exit, Vm, Reason} ->
                    {exit, Reason};
                pdp11_console_quit ->
                    ok = stop(Vm),
                    quit
            end;
        {error, _} = Error ->
            Error
    end.

hint(#{console := none}) ->
    ok;
hint(#{}) ->
    io:format("[pdp11_beam] booting 2.11BSD. At the \":\" prompt press Enter; "
              "at \"#\", Ctrl-D goes on to~n"
              "[pdp11_beam] multi-user (log in as root). \"halt\" stops the "
              "machine; Ctrl-] quits at once.\r~n").

halt_with(Result) ->
    io:format("\r~n[pdp11_beam] ~0p\r~n", [Result]),
    erlang:halt(case Result of
                    quit -> 0;
                    {exit, halt} -> 0;
                    _ -> 1
                end).

-doc """
Boot a machine, linked to the caller, and return it once it is running. The
caller gets `{pdp11_exit, Vm, Reason}` when the machine ends by itself.

Errors: `{bad_option, {Key, Value}}`, `{no_disk, Path}`,
`{no_emulator, Path}`, `{already_started, Pid}` when the node already runs a
machine, and `{emulator, Command, Code, Log}` when SIMH refuses a set-up
command.
""".
-spec boot(boot_opts()) -> {ok, vm()} | {error, term()}.
boot(Opts) when is_map(Opts) ->
    maybe
        ok ?= check(maps:to_list(Opts)),
        Disk = maps:get(disk, Opts, default_disk()),
        ok ?= readable(Disk),
        {ok, _} ?= application:ensure_all_started(wasm),
        pdp11_vm:start_link(Opts#{disk => Disk, owner => self(),
                                  setup => setup_file()})
    end;
boot(Opts) ->
    {error, {bad_option, Opts}}.

check([{disk, D} | Rest]) when is_list(D); is_binary(D) -> check(Rest);
check([{console, C} | Rest]) when C =:= none; C =:= stdio -> check(Rest);
check([{console, {tcp, P}} | Rest]) when is_integer(P), P >= 0, P =< 65535 ->
    check(Rest);
check([{output, P} | Rest]) when is_pid(P) -> check(Rest);
check([{deterministic, B} | Rest]) when is_boolean(B) -> check(Rest);
check([Option | _]) -> {error, {bad_option, Option}};
check([]) -> ok.

readable(Disk) ->
    case filelib:is_regular(Disk) of
        true -> ok;
        false -> {error, {no_disk, Disk}}
    end.

-doc """
The machine's disk: `priv/disks/root.dsk`, which `make fetch` copies from the
image it downloads. The download itself, `priv/disks/211bsd_rp.dsk`, is
never written.
""".
-spec default_disk() -> file:filename().
default_disk() ->
    filename:join([code:priv_dir(pdp11_beam), "disks", "root.dsk"]).

setup_file() ->
    filename:join(code:priv_dir(pdp11_beam), "211bsd.ini").

-doc """
Stop the machine and close its disk file. To the guest this is a power cut.
""".
-spec stop(vm()) -> ok.
stop(Vm) -> pdp11_vm:stop(Vm).

-doc """
Type at the console. `{error, full}` when 64 KiB of keys already wait for
the guest: it reads about fifty a second.
""".
-spec write(vm(), iodata()) -> ok | {error, full}.
write(Vm, Bytes) -> pdp11_vm:write(Vm, Bytes).

-doc """
Get the console's output as `{pdp11_output, Vm, Bytes}` messages: first
what was kept since boot (the last MiB), then the output as it comes.
""".
-spec subscribe(vm()) -> ok.
subscribe(Vm) -> pdp11_vm:subscribe(Vm, self()).

-spec unsubscribe(vm()) -> ok.
unsubscribe(Vm) -> pdp11_vm:unsubscribe(Vm, self()).

-doc """
Wait until the console has printed `Pattern`, and return what it printed up
to and including it since the last `await/3` or `exec/3` returned. Use it to
wait for a prompt before you type. `{error, busy}` when another process
already waits; `{error, ended}` when the machine is gone.
""".
-spec await(vm(), binary(), timeout()) ->
          {ok, binary()} | {error, timeout | busy | ended | term()}.
await(Vm, Pattern, Timeout) when is_binary(Pattern), Pattern =/= <<>> ->
    pdp11_vm:await(Vm, Pattern, Timeout);
await(_Vm, Pattern, _Timeout) ->
    {error, {bad_pattern, Pattern}}.

-doc #{equiv => exec(Vm, Command, 60_000)}.
-spec exec(vm(), iodata()) -> {ok, exec_result()} | {error, term()}.
exec(Vm, Command) -> exec(Vm, Command, 60_000).

-doc """
Run a shell command in the guest and return what it printed and its exit
status.

There is no agent in the guest: this types the command at the console,
followed by an `echo` of a mark and of `$?`, and reads the console up to
the mark and then to the next prompt. So it works when root's shell is
waiting at its `# ` prompt, and at no other time: wait for the prompt with
`await/3` first. `stdout` is what a terminal would show, standard error
included, with lines ending in `\n`; anything else the guest prints on the
console meanwhile, a message of `syslogd` for example, lands in it too.

The command is one line of at most 200 bytes, typed at the speed the guest
reads its keyboard. `Timeout` is for each of the three waits.

Errors: `{bad_command, Command}`, and those of `write/2` and `await/3`.
""".
-spec exec(vm(), iodata(), timeout()) -> {ok, exec_result()} | {error, term()}.
exec(Vm, Command0, Timeout) ->
    Command = iolist_to_binary(Command0),
    N = integer_to_binary(erlang:unique_integer([positive])),
    Mark = <<"@@", N/binary, "@@ ">>,
    %% The mark is typed in three quoted pieces, so that the echo of the
    %% typed line does not hold it and only the output of `echo' does.
    Typed = <<"\"@@\"\"", N/binary, "\"\"@@\" $?">>,
    maybe
        ok ?= one_line(Command),
        ok ?= write(Vm, [Command, "; echo ", Typed, "\r"]),
        {ok, Before} ?= await(Vm, Mark, Timeout),
        {ok, Status} ?= await(Vm, ~"\n", Timeout),
        {ok, _} ?= await(Vm, ~"# ", Timeout),
        {ok, #{stdout => printed(Before, Typed, Mark),
               exit_code => exit_code(Status)}}
    end.

one_line(Command) ->
    case byte_size(Command) =< 200 andalso Command =/= <<>> andalso
         binary:match(Command, [~"\r", ~"\n", <<0>>]) =:= nomatch of
        true -> ok;
        false -> {error, {bad_command, Command}}
    end.

%% What came between the echo of the typed line and the mark.
printed(Before, Typed, Mark) ->
    Body = binary:part(Before, 0, byte_size(Before) - byte_size(Mark)),
    Output = case binary:match(Body, Typed) of
                 {Pos, Len} ->
                     After = binary:part(Body, Pos + Len,
                                         byte_size(Body) - Pos - Len),
                     case binary:split(After, ~"\n") of
                         [_, Rest] -> Rest;
                         [_] -> <<>>
                     end;
                 nomatch ->
                     Body
             end,
    binary:replace(Output, ~"\r", <<>>, [global]).

exit_code(Status) ->
    case string:to_integer(string:trim(Status)) of
        {Code, _} when is_integer(Code) -> Code;
        _ -> -1
    end.

-doc """
Where the machine is: `cycles` and `instructions` since boot, `keys_waiting`,
`uptime_ms`, and `compiled`: `ok` when it runs on the unit built by `make
unit`, `none` when erlang_wasm compiles in the background, `{miss, Reason}`
when the unit file was refused.
""".
-spec info(vm()) -> map().
info(Vm) -> pdp11_vm:info(Vm).
