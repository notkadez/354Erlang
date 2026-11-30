%% Control commands behind ./relay hot, crash and swarm. ./relay starts a short-
%% lived hidden Erlang node that connects to the running nodes over Erlang
%% distribution, does its work there and exits. Hidden means the nodes do not
%% list it as a peer, so it never shows up in the chat UI.
-module(relay_ctl).
-export([main/1, crash_here/0, swarm_here/1]).

-define(MODULES, [beam_relay_app, beam_relay_sup, relay_room, relay_peers, relay_http, relay_text, relay_gui]).

main([Command, Prefix | Args]) ->
    %% The test pushes a patched module from its own directory, so that it
    %% never has to edit src/ or ebin/.
    case os:getenv("RELAY_HOT_EBIN") of
        false -> ok;
        Dir -> code:add_patha(Dir)
    end,
    Nodes = [N || L <- "abc", pong =:= net_adm:ping(N = node_name(Prefix, L))],
    Code = try run(Command, Nodes, Prefix, Args), 0
           catch throw:Why -> io:format("relay: ~ts~n", [Why]), 1
           end,
    halt(Code).

node_name(Prefix, Letter) -> list_to_atom(Prefix ++ [$_, Letter | "@127.0.0.1"]).
label(Node) -> relay_peers:label(Node).

%% --- hot code upgrade ----------------------------------------------------------

%% Read the freshly compiled .beam files here and send the bytes to every node,
%% which loads them while its processes keep running. Browsers stay connected,
%% the OS process and its uptime stay the same, only the code changes.
run("hot", [], _, _) -> throw("no nodes are running");
run("hot", Nodes, _, _) ->
    Beams = [{M, beam(M)} || M <- ?MODULES],
    lists:foreach(fun(Node) ->
        Before = rpc:call(Node, erlang, statistics, [wall_clock]),
        Loaded = [M || {M, {Bin, File}} <- Beams, push(Node, M, Bin, File)],
        %% The room's subscribers are the browser connections plus the window.
        Watching = map_size(maps:get(browsers, rpc:call(Node, sys, get_state, [relay_room]))),
        Kept = case is_pid(rpc:call(Node, erlang, whereis, [relay_gui])) of
                   true -> io_lib:format("window and ~b browser connection(s) kept", [Watching - 1]);
                   false -> io_lib:format("~b browser connection(s) kept", [Watching])
               end,
        io:format("~ts  ~-34ts  OS pid ~ts unchanged, up ~bs, ~ts~n",
                  [label(Node), describe(Loaded), rpc:call(Node, os, getpid, []),
                   element(1, Before) div 1000, Kept])
    end, Nodes);

%% --- crash the room process inside one node -----------------------------------

run("crash", Nodes, Prefix, [[Letter]]) ->
    Node = node_name(Prefix, Letter),
    lists:member(Node, Nodes) orelse throw(["node ", string:uppercase([Letter]), " is not running"]),
    {Old, New, Micros} = rpc:call(Node, ?MODULE, crash_here, []),
    io:format("~ts: killed relay_room ~ts; its supervisor started ~ts ~b microseconds later.~n"
              "OS pid ~ts never changed. The new room is refilling from its peers.~n",
              [label(Node), pid_to_list(Old), pid_to_list(New), Micros, rpc:call(Node, os, getpid, [])]);

%% --- a swarm of senders ---------------------------------------------------------

run("swarm", [], _, _) -> throw("no nodes are running");
run("swarm", Nodes, _, [Count]) ->
    Each = max(1, list_to_integer(Count) div length(Nodes)),
    Self = self(),
    T0 = erlang:monotonic_time(millisecond),
    [spawn(fun() -> Self ! {Node, rpc:call(Node, ?MODULE, swarm_here, [Each], 60000)} end) || Node <- Nodes],
    Results = [receive {Node, R} -> {Node, R} end || Node <- Nodes],
    Took = erlang:monotonic_time(millisecond) - T0,
    Sent = lists:sum([S || {_, {S, _}} <- Results]),
    Full = lists:sum([F || {_, {_, F}} <- Results]),
    io:format("~b Erlang processes on ~ts each sent one message at the same moment.~n"
              "~b of ~b were confirmed by every connected node, in ~b ms.~n",
              [Sent, lists:join(", ", [label(N) || N <- Nodes]), Full, Sent, Took]).

%% These two run *on the target node*: it finds this module in its own ebin.
crash_here() ->
    Old = whereis(relay_room),
    Ref = monitor(process, Old),
    T0 = erlang:monotonic_time(microsecond),
    exit(Old, kill),
    receive {'DOWN', Ref, process, Old, _} -> ok end,
    New = wait_for_room(Old),
    {Old, New, erlang:monotonic_time(microsecond) - T0}.

wait_for_room(Old) ->
    case whereis(relay_room) of
        New when is_pid(New), New =/= Old -> New;
        _ -> erlang:yield(), wait_for_room(Old)
    end.

swarm_here(Count) ->
    Me = relay_peers:label(node()),
    Self = self(),
    Total = integer_to_binary(Count),
    Pids = [spawn(fun() ->
                Text = <<"message ", (integer_to_binary(I))/binary, " of ", Total/binary, " from ", Me/binary>>,
                Self ! {self(), relay_room:say(<<"swarm">>, Text)}
            end) || I <- lists:seq(1, Count)],
    Receipts = [receive {P, R} -> R end || P <- Pids],
    {Count, length([R || R = #{unconfirmed := []} <- Receipts])}.

%% --- helpers ------------------------------------------------------------------

beam(Module) ->
    {Module, Bin, File} = code:get_object_code(Module),
    {Bin, File}.

%% Load one module on one node, unless that node already runs exactly this code.
push(Node, Module, Bin, File) ->
    {ok, {Module, Md5}} = beam_lib:md5(Bin),
    case rpc:call(Node, erlang, get_module_info, [Module, md5]) of
        Md5 -> false;
        _ ->
            purge(Node, Module, 50),
            {module, Module} = rpc:call(Node, code, load_binary, [Module, File, Bin]),
            true
    end.

%% A process still running the version before last blocks loading. Ours move to
%% the newest version within a second (see relay_http), so wait a little.
purge(Node, Module, 0) -> throw(["a process on ", atom_to_list(Node), " is stuck in old ", atom_to_list(Module)]);
purge(Node, Module, Tries) ->
    case rpc:call(Node, code, soft_purge, [Module]) of
        true -> ok;
        false -> poke(Node), timer:sleep(100), purge(Node, Module, Tries - 1)
    end.

%% The HTTP acceptor waits inside gen_tcp:accept/1. One connection lets it come
%% around its loop and pick up the newest code.
poke(Node) ->
    {ok, Port} = rpc:call(Node, application, get_env, [beam_relay, port]),
    case gen_tcp:connect({127, 0, 0, 1}, Port, [], 1000) of
        {ok, Socket} -> gen_tcp:close(Socket);
        {error, _} -> ok
    end.

describe([]) -> "already running this code";
describe(Loaded) -> ["loaded ", lists:join(", ", [atom_to_list(M) || M <- Loaded])].
