-module(pdp11_console).
-moduledoc """
The machine's console: where its output goes, and what you type into it.

The console has one terminal end, or none:

- `stdio` is the terminal `erl` runs in, switched to raw mode so every
  keystroke reaches the guest as it is typed; 2.11BSD does the echoing and
  the line editing;
- `{tcp, Port}` listens on the loopback interface instead and serves one
  connection; connect with `socat -,raw,echo=0 TCP:127.0.0.1:Port`;
- `none` has no terminal: you write with `pdp11_beam:write/2` and read by
  subscribing.

Ctrl-] on a terminal end ends the session.

Any process can subscribe: it gets `{pdp11_output, Vm, Bytes}`, first what
was kept since boot (the last MiB), then the output as it comes.

A program that drives the console reads it with `await/3` instead: the
console keeps what no `await/3` has returned yet, so nothing printed between
a key and the wait for its answer is lost.
""".

-export([start_link/2, write/2, subscribe/2, unsubscribe/2, await/3]).

%% Ctrl-]
-define(QUIT, 16#1D).
%% How much output is kept for subscribers that come later.
-define(BACKLOG, 1 bsl 20).

-record(st, {dev, vm, owner, subs = #{}, backlog = queue:new(), kept = 0,
             %% Output no await/3 has returned yet, and who waits for what.
             unread = <<>>, waiter}).

-doc """
Start the console of machine `Vm`, the calling process unless `Opts` has
`vm`. `Mode`: `stdio`, `{tcp, Port}` or `none`. `Opts`: `owner`, told
`pdp11_console_quit` on Ctrl-]; `output`, a pid subscribed from the start.
""".
-spec start_link(none | stdio | {tcp, inet:port_number()}, map()) -> {ok, pid()}.
start_link(Mode, Opts) ->
    Self = self(),
    Pid = spawn_link(fun() -> init(Mode, Opts, Self) end),
    receive {Pid, ready} -> {ok, Pid} end.

-doc "Hand over output of the guest. It is written in the order it is sent.".
-spec write(pid(), binary()) -> ok.
write(Pid, Bytes) ->
    Pid ! {write, Bytes},
    ok.

-spec subscribe(pid(), pid()) -> ok.
subscribe(Pid, Sub) -> Pid ! {subscribe, Sub}, ok.

-spec unsubscribe(pid(), pid()) -> ok.
unsubscribe(Pid, Sub) -> Pid ! {unsubscribe, Sub}, ok.

-doc """
Wait until the console has printed `Pattern`, and return everything it
printed up to and including it since the last `await/3` returned. What comes
after stays for the next call. The console keeps the last MiB of what was
not read.

One process waits at a time: a second one gets `{error, busy}`.
""".
-spec await(pid(), binary(), timeout()) ->
          {ok, binary()} | {error, timeout | busy | ended}.
await(Pid, Pattern, Timeout) ->
    Ref = monitor(process, Pid),
    Pid ! {await, self(), Ref, Pattern},
    receive
        {Ref, Reply} ->
            demonitor(Ref, [flush]),
            Reply;
        {'DOWN', Ref, process, Pid, _} ->
            {error, ended}
    after Timeout ->
        Pid ! {cancel_await, Ref},
        demonitor(Ref, [flush]),
        %% It may have matched while this gave up.
        receive {Ref, Reply} -> Reply
        after 0 -> {error, timeout}
        end
    end.

%%% ---------------------------------------------------------------- loop ---

init(Mode, Opts, Parent) ->
    Owner = maps:get(owner, Opts, undefined),
    Vm = maps:get(vm, Opts, Parent),
    Dev = device(Mode, Owner, Vm),
    St0 = #st{dev = Dev, vm = Vm, owner = Owner},
    St = case maps:get(output, Opts, undefined) of
             undefined -> St0;
             Sub -> add_sub(Sub, St0)
         end,
    Parent ! {self(), ready},
    loop(St).

device(stdio, Owner, Vm) ->
    _ = shell:start_interactive({noshell, raw}),
    ok = io:setopts(standard_io, [binary, {encoding, latin1}]),
    spawn_link(fun() -> stdio_reader(Owner, Vm) end),
    stdio;
device(none, _Owner, _Vm) ->
    none;
device({tcp, Port}, _Owner, _Vm) ->
    {ok, L} = gen_tcp:listen(Port, [binary, {active, false}, {reuseaddr, true},
                                    {ip, loopback}]),
    io:format("[pdp11_beam] console on 127.0.0.1:~b; "
              "connect with: socat -,raw,echo=0 TCP:127.0.0.1:~b~n",
              [Port, Port]),
    Self = self(),
    spawn_link(fun() -> accept(L, Self) end),
    {tcp, undefined}.

loop(#st{dev = Dev, subs = Subs, vm = Vm} = St) ->
    receive
        {write, Bytes} ->
            ok = put_out(Dev, Bytes),
            _ = [S ! {pdp11_output, Vm, Bytes} || S <- maps:keys(Subs)],
            loop(unread(Bytes, keep(Bytes, St)));
        {await, From, Ref, _Pattern} when St#st.waiter =/= undefined ->
            From ! {Ref, {error, busy}},
            loop(St);
        {await, From, Ref, Pattern} ->
            Mon = monitor(process, From),
            loop(match(0, St#st{waiter = {From, Ref, Pattern, Mon}}));
        {cancel_await, Ref} ->
            case St#st.waiter of
                {_, Ref, _, Mon} ->
                    demonitor(Mon, [flush]),
                    loop(St#st{waiter = undefined});
                _ ->
                    loop(St)
            end;
        {'DOWN', Mon, process, _, _}
          when element(4, St#st.waiter) =:= Mon ->
            loop(St#st{waiter = undefined});
        {subscribe, Sub} ->
            loop(add_sub(Sub, St));
        {unsubscribe, Sub} ->
            case maps:take(Sub, Subs) of
                {Mon, Subs1} ->
                    demonitor(Mon, [flush]),
                    loop(St#st{subs = Subs1});
                error ->
                    loop(St)
            end;
        {'DOWN', _, process, Sub, _} ->
            loop(St#st{subs = maps:remove(Sub, Subs)});
        {connected, S} ->
            %% Everything kept so far, then live.
            _ = gen_tcp:send(S, queue:to_list(St#st.backlog)),
            ok = inet:setopts(S, [{active, true}]),
            loop(St#st{dev = {tcp, S}});
        {tcp, S, Data} when Dev =:= {tcp, S} ->
            case binary:split(Data, <<?QUIT>>) of
                [Before, _] -> send_input(Vm, Before), quit(St);
                [All] -> send_input(Vm, All)
            end,
            loop(St);
        {tcp_closed, S} when Dev =:= {tcp, S} ->
            quit(St),
            loop(St#st{dev = {tcp, undefined}})
    end.

put_out(stdio, Bytes) -> io:put_chars(standard_io, Bytes);
put_out({tcp, undefined}, _Bytes) -> ok;
put_out({tcp, S}, Bytes) -> _ = gen_tcp:send(S, Bytes), ok;
put_out(none, _Bytes) -> ok.

add_sub(Sub, #st{subs = Subs, vm = Vm, backlog = B} = St) ->
    case maps:is_key(Sub, Subs) of
        true ->
            St;
        false ->
            _ = [Sub ! {pdp11_output, Vm, Bytes} || Bytes <- queue:to_list(B)],
            St#st{subs = Subs#{Sub => monitor(process, Sub)}}
    end.

%% The last MiB or so: whole writes, the oldest dropped first, the newest
%% always kept.
keep(Bytes, #st{backlog = B, kept = K} = St) ->
    trim(St#st{backlog = queue:in(Bytes, B), kept = K + byte_size(Bytes)}).

trim(#st{kept = K, backlog = B} = St) when K > ?BACKLOG ->
    case queue:out(B) of
        {{value, Old}, B1} ->
            case queue:is_empty(B1) of
                true -> St;
                false -> trim(St#st{backlog = B1, kept = K - byte_size(Old)})
            end
    end;
trim(St) ->
    St.

%% New output: keep it for await/3, the last MiB, and see whether it ends a
%% wait. Only the end of the buffer can hold a new match.
unread(Bytes, #st{unread = Unread0} = St) ->
    Unread1 = <<Unread0/binary, Bytes/binary>>,
    Unread = case byte_size(Unread1) > ?BACKLOG of
                 true -> binary:part(Unread1, byte_size(Unread1) - ?BACKLOG,
                                     ?BACKLOG);
                 false -> Unread1
             end,
    match(byte_size(Unread) - byte_size(Bytes), St#st{unread = Unread}).

match(_NewFrom, #st{waiter = undefined} = St) ->
    St;
match(NewFrom, #st{waiter = {From, Ref, Pattern, Mon}, unread = Unread} = St) ->
    Start = max(0, NewFrom - byte_size(Pattern) + 1),
    case binary:match(Unread, Pattern,
                      [{scope, {Start, byte_size(Unread) - Start}}]) of
        {Pos, Len} ->
            <<Before:(Pos + Len)/binary, Rest/binary>> = Unread,
            demonitor(Mon, [flush]),
            From ! {Ref, {ok, Before}},
            St#st{waiter = undefined, unread = Rest};
        nomatch ->
            St
    end.

quit(#st{owner = Owner}) -> tell_quit(Owner).

%%% ------------------------------------------------------------- readers ---

stdio_reader(Owner, Vm) ->
    case io:get_chars(standard_io, "", 1) of
        <<?QUIT>> ->
            tell_quit(Owner);
        Bytes when is_binary(Bytes) ->
            send_input(Vm, Bytes),
            stdio_reader(Owner, Vm);
        eof ->
            tell_quit(Owner);
        {error, _} ->
            tell_quit(Owner)
    end.

tell_quit(undefined) -> ok;
tell_quit(Owner) -> Owner ! pdp11_console_quit, ok.

accept(L, Console) ->
    {ok, S} = gen_tcp:accept(L),
    ok = gen_tcp:controlling_process(S, Console),
    Console ! {connected, S}.

%% Keys typed faster than the guest reads them, beyond what the machine
%% queues, are dropped: a terminal has no one to tell.
send_input(_Vm, <<>>) -> ok;
send_input(Vm, Bytes) -> _ = pdp11_vm:write(Vm, Bytes), ok.
