%% Keeps this node connected to its peers. The runtime tells us when a node
%% appears or disappears (nodeup/nodedown); once a second we redial whoever
%% is missing, which is how a restarted node gets back into the mesh. Each
%% time a peer appears, the room asks it for any messages we missed.
-module(relay_peers).
-behaviour(gen_server).
-export([start_link/0, split/0, label/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(REDIAL, 1000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% {Connected, NotConnected} among the configured peers, right now.
split() ->
    Connected = nodes(),
    lists:partition(fun(P) -> lists:member(P, Connected) end, peers()).

%% 'relay_a@127.0.0.1' -> <<"A">>
label(Node) ->
    [Short, _Host] = string:split(atom_to_binary(Node), "@"),
    string:uppercase(lists:last(string:split(Short, "_", all))).

init([]) ->
    ok = net_kernel:monitor_nodes(true, [nodedown_reason]),
    relay_room:peers_changed(status(), none),
    %% Peers already connected produce no nodeup, so catch up with them now.
    %% This is also what refills a room the supervisor has just restarted.
    {Up, _} = split(),
    [relay_room:sync(P) || P <- Up],
    self() ! redial,
    {ok, #{}}.

handle_info(redial, State) ->
    {_Up, Down} = split(),
    %% Dialing an unresponsive host can block for seconds, so each attempt gets
    %% its own process and this one stays free to hear about other nodes.
    [spawn(net_kernel, connect_node, [P]) || P <- Down],
    erlang:send_after(?REDIAL, self(), redial),
    {noreply, State};
handle_info({nodeup, Node, _Info}, State) ->
    report(Node, up, <<"connected">>),
    lists:member(Node, peers()) andalso relay_room:sync(Node),
    {noreply, State};
handle_info({nodedown, Node, Info}, State) ->
    report(Node, down, reason(proplists:get_value(nodedown_reason, Info))),
    {noreply, State};
handle_info(_Other, State) ->
    {noreply, State}.

handle_call(_Request, _From, State) -> {reply, ignored, State}.
handle_cast(_Request, State) -> {noreply, State}.

report(Node, Change, Reason) ->
    case lists:member(Node, peers()) of
        false -> ok;
        true ->
            relay_room:peers_changed(status(),
                #{type => Change, node => label(Node), reason => Reason,
                  at => erlang:system_time(millisecond)})
    end.

status() ->
    {Up, _} = split(),
    [#{node => label(P), erlang_name => P, up => lists:member(P, Up)} || P <- peers()].

peers() ->
    {ok, Peers} = application:get_env(beam_relay, peers),
    Peers.

reason(connection_closed) -> <<"connection closed">>;
reason(net_tick_timeout) -> <<"no heartbeat">>;
reason(Other) -> iolist_to_binary(io_lib:format("~0p", [Other])).
