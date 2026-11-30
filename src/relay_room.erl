%% This node's copy of the room: message history, and the set of browser
%% connection processes to notify. State lives only in this process's memory;
%% no node can see another node's state except by sending it a message.
-module(relay_room).
-behaviour(gen_server).
-export([start_link/0, say/2, join/0, peers_changed/2, sync/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(HISTORY, 200).       % newest entries kept in memory
-define(PEER_TIMEOUT, 2000). % how long a sender waits for a peer's receipt
-define(TICK, 1000).         % how often browsers get this node's vital signs

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Send a chat message from this node to the whole room.
%%
%% Runs in the *caller* (the browser's connection process), so a slow peer
%% delays one sender and never blocks the room. It delivers locally, then
%% directly to every connected peer, and waits for each peer's receipt.
say(Name, Text0) ->
    case relay_text:format(Text0) of
        {error, Why} -> {error, Why};
        {ok, Text} ->
            Now = erlang:system_time(millisecond),
            Unique = integer_to_binary(erlang:unique_integer([positive])),
            Label = relay_peers:label(node()),
            Message = #{type => message,
                        id => <<Label/binary, "-", (integer_to_binary(Now))/binary, "-", Unique/binary>>,
                        name => Name, text => Text, node => Label, at => Now},
            ok = gen_server:call(?MODULE, {deliver, Message}),
            {Up, Down} = relay_peers:split(),
            {Receipts, NoReply} = gen_server:multi_call(Up, ?MODULE, {deliver, Message}, ?PEER_TIMEOUT),
            #{id => maps:get(id, Message),
              delivered => [relay_peers:label(N) || {N, ok} <- Receipts],
              unconfirmed => [relay_peers:label(N) || N <- NoReply ++ Down]}
    end.

%% Subscribe the calling process. It gets a snapshot now and
%% {room, Event, Data} messages from then on.
join() ->
    gen_server:call(?MODULE, join).

%% relay_peers reports the whole peer list plus the one change worth showing.
peers_changed(Peers, Notice) ->
    gen_server:cast(?MODULE, {peers, Peers, Notice}).

%% Ask a peer for its messages and keep any we missed: how a node that was
%% down, or a room process the supervisor just restarted, catches up. The ask
%% runs in its own process, so an unready or frozen peer never blocks the room.
sync(Peer) ->
    spawn(fun() ->
        try gen_server:call({?MODULE, Peer}, messages, ?PEER_TIMEOUT) of
            Messages -> gen_server:cast(?MODULE, {merge, relay_peers:label(Peer), Messages})
        catch
            exit:_ -> ok % not ready yet, or gone; the next nodeup tries again
        end
    end).

init([]) ->
    erlang:send_after(?TICK, self(), tick),
    {Reductions, _} = erlang:statistics(reductions),
    {ok, #{history => [], peers => [], browsers => #{}, delivered => 0,
           reductions => Reductions, started => erlang:system_time(millisecond)}}.

%% The same handler serves our own browsers' messages and those from peers:
%% location transparency means the sender's node makes no difference here.
handle_call({deliver, Message}, _From, State = #{delivered := Count}) ->
    {reply, ok, record(Message, State#{delivered := Count + 1})};
handle_call(messages, _From, State = #{history := History}) ->
    {reply, [E || E = #{type := message} <- History], State};
handle_call(join, {Pid, _}, State = #{browsers := Browsers}) ->
    Ref = monitor(process, Pid),
    #{history := History, peers := Peers, started := Started} = State,
    Snapshot = #{node => relay_peers:label(node()), erlang_name => node(),
                 os_pid => list_to_binary(os:getpid()), started => Started,
                 peers => Peers, history => lists:reverse(History), vitals => vitals(0, State)},
    {reply, Snapshot, State#{browsers := Browsers#{Pid => Ref}}}.

handle_cast({peers, Peers, Notice}, State) ->
    notify(peers, Peers, State),
    case Notice of
        none -> {noreply, State#{peers := Peers}};
        _ -> {noreply, record(Notice, State#{peers := Peers})}
    end;
handle_cast({merge, From, Messages}, State = #{history := History}) ->
    Known = #{Id => true || #{type := message, id := Id} <- History},
    case [M || M = #{id := Id} <- Messages, not is_map_key(Id, Known)] of
        [] -> {noreply, State};
        Missed ->
            Note = #{type => sync, node => From, count => length(Missed),
                     at => erlang:system_time(millisecond)},
            %% Newest first, by the time each message was sent.
            Merged = lists:sublist(lists:sort(fun newer/2, [Note | Missed ++ History]), ?HISTORY),
            notify(history, lists:reverse(Merged), State),
            {noreply, State#{history := Merged}}
    end.

handle_info(tick, State = #{reductions := Before}) ->
    erlang:send_after(?TICK, self(), tick),
    {Now, _} = erlang:statistics(reductions),
    notify(vitals, vitals(Now - Before, State), State),
    {noreply, State#{reductions := Now}};
%% A browser connection ended, for whatever reason.
handle_info({'DOWN', _Ref, process, Pid, _Reason}, State = #{browsers := Browsers}) ->
    {noreply, State#{browsers := maps:remove(Pid, Browsers)}};
handle_info(_Other, State) ->
    {noreply, State}.

record(Entry, State = #{history := History}) ->
    notify(entry, Entry, State),
    State#{history := lists:sublist([Entry | History], ?HISTORY)}.

notify(Event, Data, #{browsers := Browsers}) ->
    maps:foreach(fun(Pid, _Ref) -> Pid ! {room, Event, Data} end, Browsers).

newer(#{at := T1}, #{at := T2}) -> T1 >= T2.

%% What the BEAM is doing on this node right now, for the live dashboard.
vitals(ReductionsPerTick, #{browsers := Browsers, delivered := Delivered}) ->
    #{processes => erlang:system_info(process_count),
      memory => erlang:memory(total),
      reductions => ReductionsPerTick,
      run_queue => erlang:statistics(run_queue),
      schedulers => erlang:system_info(schedulers_online),
      uptime => element(1, erlang:statistics(wall_clock)),
      browsers => map_size(Browsers),
      delivered => Delivered,
      room => list_to_binary(pid_to_list(self())),
      code => code_version()}.

%% A short fingerprint of the code this node is running. It changes on every
%% node at once after ./relay hot, while uptime keeps counting.
code_version() ->
    Modules = [relay_room, relay_peers, relay_http, relay_text, relay_gui, beam_relay_sup],
    Sums = [M:module_info(md5) || M <- Modules],
    binary:encode_hex(binary:part(erlang:md5(Sums), 0, 3), lowercase).
