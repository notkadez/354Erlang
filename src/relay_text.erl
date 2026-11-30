%% Checks and slash commands for outgoing text, shared by the browser route
%% and the desktop window. The sending node applies them before a message goes
%% out, so peers just display the result. This module has no process and no state,
%% which makes it the easiest thing to upgrade while the cluster is running:
%% see demo/hot-upgrade.patch and ./relay hot.
-module(relay_text).
-export([check/2, format/1]).

-define(MAX_NAME, 24).
-define(MAX_TEXT, 500).

check(Name0, Text0) ->
    Name = string:trim(Name0),
    Text = string:trim(Text0),
    case {string:length(Name), string:length(Text)} of
        {0, _} -> {error, <<"Enter your name first.">>};
        {_, 0} -> {error, <<"Write a message first.">>};
        {N, _} when N > ?MAX_NAME -> {error, <<"Names can be up to 24 characters.">>};
        {_, T} when T > ?MAX_TEXT -> {error, <<"Messages can be up to 500 characters.">>};
        _ -> {ok, Name, Text}
    end.


format(<<"/shrug", Rest/binary>>) ->
    {ok, string:trim(<<(string:trim(Rest))/binary, " ¯\\_(ツ)_/¯"/utf8>>)};
format(<<"/", _/binary>> = Text) ->
    [Command | _] = string:split(Text, " "),
    {error, <<"Node ", (relay_peers:label(node()))/binary, " doesn't know ", Command/binary, " yet.">>};
format(Text) ->
    {ok, Text}.
