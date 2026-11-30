%% Supervises chat_server. If the networking process crashes, it is
%% restarted at once and the window stays open: chat_gui monitors the
%% server, and when a new one appears it rejoins its rooms (peers come back
%% on their own through the hello handshake in chat_server:init/1).
%%
%% Started by chat_gui after sign-in, so the GUI is the supervisor's
%% parent: closing the window shuts the supervisor and server down too.
%% More than 5 crashes in 10 seconds and the supervisor gives up, which
%% stops the app instead of looping forever.
-module(chat_sup).
-behaviour(supervisor).

-export([start_link/2]).
-export([init/1]).

start_link(Username, Subscriber) ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, {Username, Subscriber}).

init({Username, Subscriber}) ->
    Flags = #{strategy => one_for_one, intensity => 5, period => 10},
    Server = #{id => chat_server,
               start => {chat_server, start_link, [Username, Subscriber]}},
    {ok, {Flags, [Server]}}.
