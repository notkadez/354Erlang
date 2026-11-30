%% A deliberately small HTTP server. One Erlang process accepts connections;
%% each browser connection then gets a process of its own. Four routes:
%%
%%   GET  /         the chat page          GET  /events   server-sent events
%%   GET  /wall     A, B and C in one tab  POST /say      send a message
-module(relay_http).
-export([start_link/0, start_connection/1]).
-export([listen/1, connection/1, accept/1, event_loop/1]).

-define(MAX_BODY, 8192).

%% --- acceptor ---------------------------------------------------------------

start_link() ->
    proc_lib:start_link(?MODULE, listen, [self()]).

listen(Parent) ->
    {ok, Port} = application:get_env(beam_relay, port),
    {ok, Listen} = gen_tcp:listen(Port, [binary, {packet, http_bin}, {active, false},
                                         {ip, {127, 0, 0, 1}}, {reuseaddr, true},
                                         {send_timeout, 5000}, {send_timeout_close, true}]),
    proc_lib:init_ack(Parent, {ok, self()}),
    accept(Listen).

accept(Listen) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    {ok, Pid} = supervisor:start_child(relay_conn_sup, [Socket]),
    %% The new process may touch the socket only once it owns it.
    case gen_tcp:controlling_process(Socket, Pid) of
        ok -> Pid ! go;
        {error, _} -> exit(Pid, kill)
    end,
    %% The ?MODULE: prefix makes each turn of the loop run the newest loaded
    %% version of this module, so ./relay hot reaches long-lived processes.
    ?MODULE:accept(Listen).

%% --- one process per connection ---------------------------------------------

start_connection(Socket) ->
    {ok, proc_lib:spawn_link(?MODULE, connection, [Socket])}.

connection(Socket) ->
    receive go -> ok end,
    case read_request(Socket) of
        %% A tail call, so no frame of this function stays on the stack of a
        %% long-lived event stream; ./relay hot could not unload it otherwise.
        {ok, 'GET', <<"/events">>, _} -> events(Socket);
        {ok, Method, Path, Headers} -> route(Method, Path, Headers, Socket), gen_tcp:close(Socket);
        error -> reply(Socket, 400, json, error_json(<<"Bad request.">>)), gen_tcp:close(Socket)
    end.

route('GET', <<"/">>, _, Socket) -> file(Socket, "index.html", html);
route('GET', <<"/wall">>, _, Socket) -> file(Socket, "wall.html", html);
route('GET', <<"/app.js">>, _, Socket) -> file(Socket, "app.js", js);
route('GET', <<"/style.css">>, _, Socket) -> file(Socket, "style.css", css);
route('POST', <<"/say">>, Headers, Socket) -> say(Headers, Socket);
route(_, _, _, Socket) -> reply(Socket, 404, json, error_json(<<"Not found.">>)).

%% Requiring a JSON content type means another website cannot post here from
%% the user's browser without a CORS preflight, which this server never grants.
say(#{'Content-Type' := <<"application/json", _/binary>>, 'Content-Length' := Length}, Socket) ->
    case read_body(Socket, Length) of
        {ok, Body} ->
            case check(Body) of
                {ok, Name, Text} ->
                    case relay_room:say(Name, Text) of
                        {error, Why} -> reply(Socket, 400, json, error_json(Why));
                        Receipt -> reply(Socket, 200, json, json:encode(Receipt))
                    end;
                {error, Why} -> reply(Socket, 400, json, error_json(Why))
            end;
        error -> reply(Socket, 413, json, error_json(<<"Message is too large.">>))
    end;
say(_, Socket) ->
    reply(Socket, 400, json, error_json(<<"Send JSON with a Content-Length.">>)).

check(Body) ->
    try json:decode(Body) of
        #{<<"name">> := Name, <<"text">> := Text} when is_binary(Name), is_binary(Text) ->
            relay_text:check(Name, Text);
        _ -> {error, <<"A message needs a name and text.">>}
    catch
        error:_ -> {error, <<"That was not valid JSON.">>}
    end.

%% --- live updates ------------------------------------------------------------

events(Socket) ->
    Snapshot = relay_room:join(),
    ok = gen_tcp:send(Socket, ["HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n"
                               "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
                               "retry: 1000\n\n"]),
    ok = event(Socket, snapshot, Snapshot),
    ok = inet:setopts(Socket, [{packet, raw}, {active, true}]),
    event_loop(Socket).

event_loop(Socket) ->
    receive
        {room, Event, Data} ->
            case event(Socket, Event, Data) of
                ok -> ?MODULE:event_loop(Socket); % newest code, as in accept/1
                {error, _} -> ok
            end;
        {tcp_closed, Socket} -> ok;
        {tcp_error, Socket, _} -> ok;
        {tcp, Socket, _} -> ?MODULE:event_loop(Socket)
    end.

event(Socket, Event, Data) ->
    gen_tcp:send(Socket, ["event: ", atom_to_list(Event), "\ndata: ", json:encode(Data), "\n\n"]).

%% --- HTTP plumbing -----------------------------------------------------------

read_request(Socket) ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, {http_request, Method, {abs_path, Target}, _}} ->
            [Path | _] = binary:split(Target, <<"?">>),
            case read_headers(Socket, #{}) of
                {ok, Headers} -> {ok, Method, Path, Headers};
                error -> error
            end;
        _ -> error
    end.

read_headers(Socket, Headers) when map_size(Headers) < 60 ->
    case gen_tcp:recv(Socket, 0, 5000) of
        {ok, {http_header, _, Name, _, Value}} -> read_headers(Socket, Headers#{Name => Value});
        {ok, http_eoh} -> {ok, Headers};
        _ -> error
    end;
read_headers(_, _) ->
    error.

read_body(Socket, Length) ->
    case string:to_integer(Length) of
        {N, <<>>} when N > 0, N =< ?MAX_BODY ->
            ok = inet:setopts(Socket, [{packet, raw}]),
            case gen_tcp:recv(Socket, N, 5000) of
                {ok, Body} -> {ok, Body};
                {error, _} -> error
            end;
        _ -> error
    end.

file(Socket, Name, Type) ->
    App = filename:dirname(filename:dirname(code:which(?MODULE))),
    {ok, Body} = file:read_file(filename:join([App, "priv", Name])),
    reply(Socket, 200, Type, Body).

error_json(Why) ->
    json:encode(#{error => Why}).

reply(Socket, Status, Type, Body) ->
    gen_tcp:send(Socket, ["HTTP/1.1 ", status(Status), "\r\nContent-Type: ", mime(Type),
                          "\r\nContent-Length: ", integer_to_list(iolist_size(Body)),
                          "\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff"
                          "\r\nConnection: close\r\n\r\n", Body]).

status(200) -> "200 OK";
status(400) -> "400 Bad Request";
status(404) -> "404 Not Found";
status(413) -> "413 Content Too Large".

mime(html) -> "text/html; charset=utf-8";
mime(js) -> "text/javascript; charset=utf-8";
mime(css) -> "text/css; charset=utf-8";
mime(json) -> "application/json".
