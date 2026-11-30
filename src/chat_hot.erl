%% Hot code swap across the whole chat: rebuild, then load the changed
%% modules into this node and every chat peer while everyone stays
%% connected. Nothing restarts and no history is lost.
%%
%% From the Erlang shell of any running node (start it without -noshell),
%% in the project root:
%%
%%     chat_hot:upgrade().
%%
%% This works because the long-running processes only reach our code through
%% fully qualified calls (gen_server and wx_object call Mod:handle_*, and
%% chat_gui calls chat_store:format_message/1), so the next call after a
%% load runs the new version. State records must keep their shape between
%% versions, since no code_change/3 conversion is done.
-module(chat_hot).

-export([upgrade/0, changed/0, push/1, install/3]).

%% Rebuilds with the Emakefile, then pushes every module whose compiled
%% file differs from the loaded code.
%%   {ok, [Module]} | {error, build_failed}
upgrade() ->
    case make:all() of
        up_to_date -> push(changed());
        error -> {error, build_failed}
    end.

%% Loaded modules in our ebin directory whose .beam on disk has changed.
changed() ->
    Ebin = filename:dirname(code:which(?MODULE)),
    [Mod || File <- filelib:wildcard(filename:join(Ebin, "*.beam")),
            {ok, {Mod, Md5}} <- [beam_lib:md5(File)],
            code:is_loaded(Mod) =/= false,
            Mod:module_info(md5) =/= Md5].

%% Loads Mods (from this node's code path) on this node and every chat
%% peer, then tells each node's chat_server so its window can say so.
%%   {ok, Mods}
push([]) ->
    {ok, []};
push(Mods) ->
    Nodes = [node() | [N || {N, _Name} <- chat_server:peers()]],
    [begin
         {Mod, Bin, File} = code:get_object_code(Mod),
         [{ok, ok} = R || R <- erpc:multicall(Nodes, ?MODULE, install,
                                              [Mod, File, Bin])]
     end || Mod <- Mods],
    [gen_server:cast({chat_server, N}, {upgraded, node(), Mods}) || N <- Nodes],
    {ok, Mods}.

%% Runs on each node. Old code is dropped first (only one old version may
%% exist); a process still running it, such as a ping in flight, is killed.
install(Mod, File, Bin) ->
    _ = code:soft_purge(Mod) orelse code:purge(Mod),
    {module, Mod} = code:load_binary(Mod, File, Bin),
    ok.
