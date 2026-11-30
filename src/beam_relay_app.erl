%% The OTP application callback: starting the app starts the supervisor.
-module(beam_relay_app).
-behaviour(application).
-export([start/2, stop/1]).

start(_Type, _Args) ->
    beam_relay_sup:start_link().

stop(_State) ->
    ok.
