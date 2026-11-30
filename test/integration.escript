%% Integration check. Starts three real OS processes through ./relay, talks to
%% them the way a browser does (HTTP and server-sent events), kills one with
%% SIGKILL and checks what the survivors and the restarted node do, then
%% upgrades code in place, crashes a process inside a node and runs a swarm.
%% When there is a display, it also drives each node's desktop window.
%% Run it with:  ./relay test
-mode(compile).

main(_) ->
    relay("stop all"),
    Result =
        try run(), 0
        catch
            throw:{failed, Why} -> io:format("FAILED: ~ts~n", [Why]), 1;
            Class:Reason:Stack -> io:format("ERROR: ~p ~p~n~p~n", [Class, Reason, Stack]), 1
        end,
    [signal(N, "CONT") || N <- "abc", pid(N) =/= ""],
    net_kernel:stop(), % leave epmd, so that "stop all" may shut it down
    relay("stop all"),
    case Result of
        0 -> io:format("All checks passed.~n");
        1 -> io:format("Node logs are in run/test/~n")
    end,
    halt(Result).

run() ->
    relay("start all"),
    Pids = [{N, pid(N)} || N <- "abc"],
    check("three nodes are three separate OS processes",
          length(lists:usort([P || {_, P} <- Pids])) =:= 3
          andalso not lists:keymember("", 2, Pids)),
    A = listen($a), B = listen($b), C = listen($c),
    [wait_peers(L, "both peers connected", #{X => true, Y => true})
     || {L, X, Y} <- [{A, <<"B">>, <<"C">>}, {B, <<"A">>, <<"C">>}, {C, <<"A">>, <<"B">>}]],

    section("Delivery in both directions among three nodes"),
    [begin
         Text = <<"from ", N, " to all">>,
         Reply = say(N, Text),
         check([N, " gets receipts from both peers"],
               length(maps:get(<<"delivered">>, Reply)) =:= 2 andalso maps:get(<<"unconfirmed">>, Reply) =:= []),
         [wait_message(L, Text) || L <- [A, B, C]]
     end || N <- "abc"],

    section("Bad requests are refused and do not hurt the node"),
    check("empty name is refused", status(post($a, <<"{\"name\":\" \",\"text\":\"x\"}">>)) =:= 400),
    check("long text is refused",
          status(post($a, json:encode(#{name => <<"x">>, text => binary:copy(<<"y">>, 501)}))) =:= 400),
    check("invalid JSON is refused", status(post($a, <<"{oops">>)) =:= 400),
    check("a form post from another site is refused", status(post($a, <<"{}">>, "text/plain")) =:= 400),
    check("garbage bytes are refused", status(http($a, "garbage\r\n\r\n")) =:= 400),
    check("an unknown slash command is refused", status(post($a, json:encode(#{name => <<"x">>, text => <<"/flip">>}))) =:= 400),
    Say = say($a, <<"still fine">>),
    check("node A still delivers", length(maps:get(<<"delivered">>, Say)) =:= 2),

    section("SIGKILL node B"),
    OldB = pid($b),
    relay("kill b"),
    check("B's OS process is gone", not running(OldB)),
    wait_peers(A, "A sees B lost and C connected", #{<<"B">> => false, <<"C">> => true}),
    wait_peers(C, "C sees B lost and A connected", #{<<"B">> => false, <<"A">> => true}),
    R1 = say($a, <<"A after the crash">>),
    check("A's receipt names C as delivered and B as unconfirmed",
          {maps:get(<<"delivered">>, R1), maps:get(<<"unconfirmed">>, R1)} =:= {[<<"C">>], [<<"B">>]}),
    wait_message(C, <<"A after the crash">>),
    say($c, <<"C after the crash">>),
    wait_message(A, <<"C after the crash">>),

    section("Restart node B"),
    relay("start b"),
    check("B is a new OS process", pid($b) =/= OldB andalso pid($b) =/= ""),
    B2 = listen($b),
    wait_peers(B2, "B reconnects to both", #{<<"A">> => true, <<"C">> => true}),
    wait_peers(A, "A sees B again", #{<<"B">> => true, <<"C">> => true}),
    wait_peers(C, "C sees B again", #{<<"B">> => true, <<"A">> => true}),
    say($a, <<"welcome back B">>),
    wait_message(B2, <<"welcome back B">>),
    say($b, <<"B is back">>),
    [wait_message(L, <<"B is back">>) || L <- [A, C]],
    wait_message(B2, <<"A after the crash">>),
    wait_message(B2, <<"C after the crash">>),
    check("B caught up on both messages it missed while dead", has_sync(B2)),

    section("The other two nodes are not special either"),
    [begin
         relay("kill " ++ [Dead]),
         [S1, S2] = "abc" -- [Dead],
         L1 = listen(S1), L2 = listen(S2),
         Lost = string:uppercase(<<Dead>>),
         [wait_peers(L, ["survivor sees ", Lost, " lost"], #{Lost => false}) || L <- [L1, L2]],
         T1 = <<"pair without ", Dead, " 1">>, T2 = <<"pair without ", Dead, " 2">>,
         say(S1, T1), wait_message(L2, T1),
         say(S2, T2), wait_message(L1, T2),
         relay("start " ++ [Dead]),
         [wait_peers(L, [Lost, " rejoins"], #{Lost => true}) || L <- [L1, L2]]
     end || Dead <- "ac"],

    section("A frozen peer (SIGSTOP) cannot block a sender"),
    wait_peers(listen($a), "A has both peers", #{<<"B">> => true, <<"C">> => true}),
    signal($b, "STOP"),
    Start = erlang:monotonic_time(millisecond),
    R2 = say($a, <<"while B is frozen">>),
    Took = erlang:monotonic_time(millisecond) - Start,
    check(io_lib:format("the sender is answered in ~b ms and B is unconfirmed", [Took]),
          Took < 4000 andalso maps:get(<<"unconfirmed">>, R2) =:= [<<"B">>]),
    wait_peers(listen($c), "C drops frozen B after missed heartbeats", #{<<"B">> => false}),
    Frozen = listen($a),
    wait_peers(Frozen, "A has dropped B too", #{<<"B">> => false, <<"C">> => true}),
    timer:sleep(1500), % A is now in the middle of redialing the frozen B
    relay("kill c"),
    KilledAt = erlang:monotonic_time(millisecond),
    wait_peers(Frozen, "A still sees C die", #{<<"C">> => false}),
    Noticed = erlang:monotonic_time(millisecond) - KilledAt,
    check(io_lib:format("redialing B did not hold up that news (~b ms)", [Noticed]), Noticed < 1500),
    relay("start c"),
    signal($b, "CONT"),
    wait_peers(listen($a), "A reconnects to thawed B", #{<<"B">> => true}),

    section("Supervision inside one node"),
    {ok, _} = net_kernel:start('relaytest_check@127.0.0.1', #{name_domain => longnames, hidden => true}),
    NodeA = 'relaytest_a@127.0.0.1',
    OsPid = pid($a),
    Room = rpc:call(NodeA, erlang, whereis, [relay_room]),
    exit(Room, kill),
    wait("the supervisor starts a new room process", fun() ->
        New = rpc:call(NodeA, erlang, whereis, [relay_room]),
        is_pid(New) andalso New =/= Room
    end),
    check("the node itself never went down", pid($a) =:= OsPid),
    A3 = listen($a),
    wait_peers(A3, "the new room knows its peers", #{<<"B">> => true, <<"C">> => true}),
    wait_message(A3, <<"welcome back B">>),
    check("the new room refilled its history from its peers", has_sync(A3)),
    say($c, <<"to the new room">>),
    wait_message(A3, <<"to the new room">>),

    section("Desktop windows (wx)"),
    Nodes = [list_to_atom("relaytest_" ++ [N] ++ "@127.0.0.1") || N <- "abc"],
    Windows = [rpc:call(N, erlang, whereis, [relay_gui]) || N <- Nodes],
    Gui = lists:all(fun is_pid/1, Windows),
    case Gui of
        false -> io:format("  --  skipped: no display or no wxWidgets, so the nodes run without windows~n");
        true -> windows(Nodes)
    end,

    section("Hot code upgrade with browsers connected"),
    Streams = [listen(N) || N <- "abc"],
    Pids2 = [pid(N) || N <- "abc"],
    check("/flip is unknown before the upgrade", status(post($b, json:encode(#{name => <<"x">>, text => <<"/flip it">>}))) =:= 400),
    Code = fun(L) -> maps:get(<<"code">>, maps:get(vitals, view(L))) end,
    Old = [Code(L) || L <- Streams],
    %% Build the patched module on the side, so src/ and ebin/ never change.
    os:cmd("mkdir -p run/test/hot && patch -s -o run/test/hot/relay_text.erl src/relay_text.erl demo/hot-upgrade.patch"
           " && erlc -o run/test/hot run/test/hot/relay_text.erl"),
    Hot = os:cmd("RELAY_HOT_EBIN=$PWD/run/test/hot ./relay hot 2>&1"),
    check("every node loaded the new module", length(string:split(Hot, "loaded relay_text", all)) =:= 4),
    say($b, <<"/flip it">>),
    [wait_message(L, <<"(╯°□°)╯︵ ┻━┻ it"/utf8>>) || L <- Streams],
    wait("every node reports a new code fingerprint", fun() -> lists:all(fun({L, O}) -> Code(L) =/= O end, lists:zip(Streams, Old)) end),
    check("the same event streams stayed open throughout", not lists:any(fun(L) -> maps:is_key(closed, view(L)) end, Streams)),
    check("no OS process was restarted", [pid(N) || N <- "abc"] =:= Pids2),
    Gui andalso begin
        [WA, _, WC] = Nodes,
        ok = rpc:call(WA, relay_gui, type, [<<"Ana">>, <<"/flip from a window">>]),
        wait_window(WC, <<"(╯°□°)╯︵ ┻━┻ from a window"/utf8>>)
    end,
    os:cmd("./relay hot"), % back to the original code, still without a restart

    section("A swarm of concurrent senders"),
    Swarm = os:cmd("./relay swarm 300"),
    check(string:trim(Swarm), string:find(Swarm, "300 of 300 were confirmed") =/= nomatch),
    wait_message(hd(Streams), <<"message 100 of 100 from C">>).

%% --- desktop windows ---------------------------------------------------------

windows([WA, WB, WC] = Nodes) ->
    check("each node has its own window process", true),
    [wait_window(N, <<"to the new room">>) || N <- Nodes],
    ok = rpc:call(WC, relay_gui, type, [<<"Cy">>, <<"typed in C's window">>]),
    wait("C's window shows the receipt from all three nodes", fun() ->
        maps:get(status, rpc:call(WC, relay_gui, read, [])) =:= <<"Received by C, A, B.">>
    end),
    [wait_window(N, <<"typed in C's window">>) || N <- [WA, WB]],
    ok = rpc:call(WB, relay_gui, type, [<<" ">>, <<"no name">>]),
    wait("a window refuses an empty name, like the browser", fun() ->
        maps:get(status, rpc:call(WB, relay_gui, read, [])) =:= <<"Enter your name first.">>
    end),
    Window = rpc:call(WB, erlang, whereis, [relay_gui]),
    Room = rpc:call(WB, erlang, whereis, [relay_room]),
    exit(Room, kill),
    wait("B's room restarts", fun() ->
        New = rpc:call(WB, erlang, whereis, [relay_room]),
        is_pid(New) andalso New =/= Room
    end),
    say($a, <<"to B's window after its room crashed">>),
    wait_window(WB, <<"to B's window after its room crashed">>),
    check("B's window stayed open and rejoined the new room",
          rpc:call(WB, erlang, whereis, [relay_gui]) =:= Window).

wait_window(Node, Text) ->
    wait(["the window on ", relay_label(Node), " shows \"", Text, "\""], fun() ->
        case rpc:call(Node, relay_gui, read, []) of
            #{log := Log} -> binary:match(Log, Text) =/= nomatch;
            _ -> false
        end
    end).

relay_label(Node) -> string:uppercase(lists:last(string:split(hd(string:split(atom_to_list(Node), "@")), "_"))).

%% --- checks -------------------------------------------------------------------

section(Title) -> io:format("~n~ts~n", [Title]).

check(What, true) -> io:format("  ok  ~ts~n", [What]);
check(What, false) -> throw({failed, What}).

wait(What, Fun) -> wait(What, Fun, 200).
wait(What, _Fun, 0) -> throw({failed, What});
wait(What, Fun, N) ->
    case Fun() of
        true -> check(What, true);
        false -> timer:sleep(100), wait(What, Fun, N - 1)
    end.

wait_peers(L, What, Want) ->
    wait(What, fun() -> maps:with(maps:keys(Want), maps:get(peers, view(L))) =:= Want end).

wait_message(L, Text) ->
    #{node := Node} = view(L),
    wait([Node, "'s browser shows \"", Text, "\""], fun() -> has_message(L, Text) end).

has_sync(L) ->
    lists:any(fun(E) -> maps:get(<<"type">>, E) =:= <<"sync">> end, maps:get(entries, view(L))).

has_message(L, Text) ->
    lists:any(fun(E) -> maps:get(<<"text">>, E, none) =:= Text end, maps:get(entries, view(L))).

%% --- a stand-in for one browser tab -------------------------------------------

listen(N) ->
    Pid = spawn_link(fun() ->
        {ok, S} = connect(N),
        ok = gen_tcp:send(S, "GET /events HTTP/1.1\r\nHost: t\r\n\r\n"),
        browser(S, <<>>, #{node => unknown, peers => #{}, entries => [], vitals => #{}})
    end),
    wait_snapshot(Pid),
    Pid.

wait_snapshot(Pid) ->
    case view(Pid) of
        #{node := unknown} -> timer:sleep(20), wait_snapshot(Pid);
        _ -> ok
    end.

view(Pid) ->
    Pid ! {view, self()},
    receive {view, Pid, View} -> View after 3000 -> throw({failed, "event stream stopped"}) end.

browser(S, Buffer, View) ->
    receive
        {view, From} -> From ! {view, self(), View}, browser(S, Buffer, View);
        {tcp, S, Data} ->
            {Blocks, Rest} = blocks(<<Buffer/binary, Data/binary>>, []),
            browser(S, Rest, lists:foldl(fun apply_block/2, View, Blocks));
        {tcp_closed, S} -> browser(S, Buffer, View#{closed => true})
    end.

blocks(Data, Acc) ->
    case binary:split(Data, <<"\n\n">>) of
        [Block, Rest] -> blocks(Rest, [Block | Acc]);
        [Rest] -> {lists:reverse(Acc), Rest}
    end.

apply_block(Block, View = #{entries := Entries}) ->
    case re:run(Block, "event: (\\w+)\ndata: (.*)", [{capture, [1, 2], binary}]) of
        {match, [<<"snapshot">>, Json]} ->
            #{<<"node">> := Node, <<"peers">> := Peers, <<"history">> := History, <<"vitals">> := V} = json:decode(Json),
            View#{node := Node, peers := peers(Peers), entries := History, vitals := V};
        {match, [<<"history">>, Json]} -> View#{entries := json:decode(Json)};
        {match, [<<"vitals">>, Json]} -> View#{vitals := json:decode(Json)};
        {match, [<<"peers">>, Json]} -> View#{peers := peers(json:decode(Json))};
        {match, [<<"entry">>, Json]} -> View#{entries := [json:decode(Json) | Entries]};
        nomatch -> View
    end.

peers(List) -> maps:from_list([{N, Up} || #{<<"node">> := N, <<"up">> := Up} <- List]).

%% --- HTTP and processes -------------------------------------------------------

say(N, Text) ->
    Response = post(N, json:encode(#{name => <<"tester">>, text => Text})),
    200 = status(Response),
    [_, Body] = binary:split(Response, <<"\r\n\r\n">>),
    json:decode(Body).

post(N, Json) -> post(N, Json, "application/json").
post(N, Json, Type) ->
    http(N, ["POST /say HTTP/1.1\r\nHost: t\r\nContent-Type: ", Type, "\r\nContent-Length: ",
             integer_to_list(iolist_size(Json)), "\r\n\r\n", Json]).

http(N, Request) ->
    {ok, S} = connect(N),
    ok = gen_tcp:send(S, Request),
    read_all(S, <<>>).

read_all(S, Acc) ->
    receive
        {tcp, S, Data} -> read_all(S, <<Acc/binary, Data/binary>>);
        {tcp_closed, S} -> Acc;
        {tcp_error, S, _} -> read_all(S, Acc)
    after 8000 -> throw({failed, "no HTTP response"})
    end.

status(<<"HTTP/1.1 ", Code:3/binary, _/binary>>) -> binary_to_integer(Code).

connect(N) ->
    Port = list_to_integer(os:getenv("RELAY_BASE_PORT")) + (N - $a) + 1,
    gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, true}]).

relay(Args) ->
    Out = os:cmd("./relay " ++ Args ++ " 2>&1"),
    case string:find(Out, "relay: ") of
        nomatch -> ok;
        _ -> throw({failed, Out})
    end.

%% The node's pid, or "" when ./relay status says it is stopped.
pid(N) ->
    case re:run(os:cmd("./relay status"), [string:uppercase([N]), "  running  pid (\\d+)"],
                [{capture, [1], list}]) of
        {match, [Pid]} -> Pid;
        nomatch -> ""
    end.

%% A killed process has an empty command line until its parent collects it.
running(Pid) ->
    case file:read_file("/proc/" ++ Pid ++ "/cmdline") of
        {ok, <<_, _/binary>>} -> true;
        _ -> false
    end.

signal(N, Signal) -> os:cmd("kill -s " ++ Signal ++ " " ++ pid(N)).
