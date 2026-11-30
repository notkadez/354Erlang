%% The supervision tree. Every node runs exactly this:
%%
%%   beam_relay_sup (one_for_one)
%%     |- relay_core (rest_for_one)
%%     |    |- relay_room       history + everyone watching this node's room
%%     |    |- relay_peers      watches and redials the other BEAM nodes
%%     |    |- relay_conn_sup   one child process per open browser connection
%%     |    `- relay_http       accepts TCP connections and hands them over
%%     `- relay_gui             the desktop window (only when there is a display)
%%
%% rest_for_one: if a core child crashes, it and the children started after it
%% restart. Everything below relay_room depends on it, so this order keeps a
%% restarted room from being used by processes that remember the old one.
%% The window sits beside the core, not inside it: a crashed room does not
%% close the window (it rejoins the new room), and a crashed window does not
%% touch the room.
-module(beam_relay_sup).
-behaviour(supervisor).
-export([start_link/0, start_core/0, start_conn_sup/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, tree).

start_core() ->
    supervisor:start_link({local, relay_core}, ?MODULE, core).

start_conn_sup() ->
    supervisor:start_link({local, relay_conn_sup}, ?MODULE, connections).

init(tree) ->
    Children =
        [#{id => relay_core, start => {?MODULE, start_core, []}, type => supervisor},
         %% transient: closing the window ends it normally (and stops the node).
         #{id => relay_gui, start => {relay_gui, start_link, []}, restart => transient}],
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10}, Children}};
init(core) ->
    Children =
        [#{id => relay_room, start => {relay_room, start_link, []}},
         #{id => relay_peers, start => {relay_peers, start_link, []}},
         #{id => relay_conn_sup, start => {?MODULE, start_conn_sup, []}, type => supervisor},
         #{id => relay_http, start => {relay_http, start_link, []}}],
    {ok, {#{strategy => rest_for_one, intensity => 5, period => 10}, Children}};
init(connections) ->
    %% A browser connection that crashes is simply gone; the browser reconnects.
    Conn = #{id => conn, start => {relay_http, start_connection, []},
             restart => temporary, shutdown => brutal_kill},
    {ok, {#{strategy => simple_one_for_one}, [Conn]}}.
