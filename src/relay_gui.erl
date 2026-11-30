%% The desktop window, built with wx (Erlang's graphics system). Each node opens
%% its own window, so each user runs one peer and sees the room through it.
%%
%% The window is one more process that joins the room, exactly like a browser
%% connection: it gets a snapshot, then {room, Event, Data} messages. Sending
%% runs relay_room:say/2 in a helper process so a slow peer never freezes the
%% window. If the room process crashes, the window stays open and rejoins the
%% one the supervisor starts. Closing the window leaves the chat: the node
%% shuts down cleanly and its peers see it go.
-module(relay_gui).
-behaviour(gen_server).
-include_lib("wx/include/wx.hrl").
-export([start_link/0, read/0, fill/2, enter/0, type/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(KEEP, 300).      % entries kept on screen; a swarm sends hundreds
-define(WIDTH, 640).
-define(HEIGHT, 860).

-define(GROUND, {6, 26, 54}).
-define(PANEL, {13, 40, 80}).
-define(TEXT, {246, 249, 255}).
-define(SOFT, {185, 205, 236}).
-define(DOWN, {255, 122, 107}).
-define(SYNC, {159, 232, 255}).

%% Started by the supervisor only when ./relay found a display (gui = true).
start_link() ->
    case application:get_env(beam_relay, gui, false) of
        true -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []);
        false -> ignore
    end.

%% What the window shows right now, for the integration test.
read() ->
    gen_server:call(?MODULE, read).

%% Fill in the two fields and press Enter, through the same event a keyboard
%% would produce. The test and the recorded demo use these to drive the window.
fill(Name, Text) -> gen_server:call(?MODULE, {fill, Name, Text}).
enter() -> gen_server:call(?MODULE, enter).
type(Name, Text) -> fill(Name, Text), enter().

init([]) ->
    Me = relay_peers:label(node()),
    %% A missing display or library must never take the chat down with it.
    try
        wx:new(),
        State = window(Me),
        self() ! join,
        {ok, State}
    catch
        _:Why ->
            logger:warning("No desktop window (~p); the browser page still works.", [Why]),
            ignore
    end.

%% --- building the window ---------------------------------------------------------

window(Me) ->
    Index = binary:first(Me) - $A,
    Frame = wxFrame:new(wx:null(), ?wxID_ANY, <<"Node ", Me/binary, " · Beam Relay"/utf8>>,
                        [{pos, {40 + Index * (?WIDTH + 24), 40}}, {size, {?WIDTH, ?HEIGHT}}]),
    Panel = wxPanel:new(Frame),
    wxPanel:setBackgroundColour(Panel, ?GROUND),
    Big = font(30, bold), Bold = font(13, bold), Normal = font(13, normal),
    Small = font(11, normal), Mono = wxFont:new(11, ?wxFONTFAMILY_TELETYPE, ?wxFONTSTYLE_NORMAL, ?wxFONTWEIGHT_NORMAL),

    %% Header: who we are, our links to the two peers, and live vital signs.
    Header = wxPanel:new(Panel),
    wxPanel:setBackgroundColour(Header, ?PANEL),
    Letter = label(Header, Me, Big, colour(Me)),
    Title = label(Header, <<"Node ", Me/binary>>, Bold, ?TEXT),
    Identity = label(Header, atom_to_binary(node()), Small, ?SOFT),
    Peers = [{P, label(Header, <<"○ "/utf8, P/binary, "  connecting">>, Bold, ?SOFT)}
             || P <- [<<"A">>, <<"B">>, <<"C">>], P =/= Me],
    Vitals = label(Header, <<"starting…"/utf8>>, Mono, ?SOFT),
    Names = wxBoxSizer:new(?wxVERTICAL),
    wxSizer:add(Names, Title),
    wxSizer:add(Names, Identity),
    Top = wxBoxSizer:new(?wxHORIZONTAL),
    wxSizer:add(Top, Letter, [{flag, ?wxRIGHT bor ?wxALIGN_CENTER_VERTICAL}, {border, 14}]),
    wxSizer:add(Top, Names, [{flag, ?wxALIGN_CENTER_VERTICAL}]),
    Links = wxBoxSizer:new(?wxHORIZONTAL),
    [wxSizer:add(Links, L, [{flag, ?wxRIGHT}, {border, 28}]) || {_, L} <- Peers],
    HeaderSizer = wxBoxSizer:new(?wxVERTICAL),
    wxSizer:add(HeaderSizer, Top, [{flag, ?wxALL}, {border, 14}]),
    wxSizer:add(HeaderSizer, Links, [{flag, ?wxLEFT bor ?wxRIGHT}, {border, 14}]),
    wxSizer:add(HeaderSizer, Vitals, [{flag, ?wxALL}, {border, 14}]),
    wxPanel:setSizer(Header, HeaderSizer),

    %% The conversation.
    Log = wxTextCtrl:new(Panel, ?wxID_ANY,
                         [{style, ?wxTE_MULTILINE bor ?wxTE_READONLY bor ?wxTE_RICH2 bor ?wxBORDER_NONE}]),
    wxTextCtrl:setBackgroundColour(Log, ?GROUND),
    wxTextCtrl:setForegroundColour(Log, ?TEXT),
    wxTextCtrl:setFont(Log, Normal),

    %% Composer: name, message, send, and a line for receipts and errors.
    Footer = wxPanel:new(Panel),
    wxPanel:setBackgroundColour(Footer, ?PANEL),
    Name = field(Footer, 0, Normal),
    Input = field(Footer, ?wxTE_PROCESS_ENTER, Normal),
    Send = wxButton:new(Footer, ?wxID_ANY, [{label, "Send"}]),
    wxButton:setFont(Send, Bold),
    Status = label(Footer, <<"Enter sends to every connected node.">>, Small, ?SOFT),
    Row = wxFlexGridSizer:new(2, 3, 4, 8),
    wxFlexGridSizer:addGrowableCol(Row, 1),
    wxSizer:add(Row, label(Footer, <<"Your name">>, Small, ?SOFT)),
    wxSizer:add(Row, label(Footer, <<"Message (try /shrug)">>, Small, ?SOFT)),
    wxSizer:addSpacer(Row, 0),
    wxSizer:add(Row, Name, [{flag, ?wxEXPAND}]),
    wxSizer:add(Row, Input, [{flag, ?wxEXPAND}]),
    wxSizer:add(Row, Send),
    wxSizer:setItemMinSize(Row, Name, 150, -1),
    FooterSizer = wxBoxSizer:new(?wxVERTICAL),
    wxSizer:add(FooterSizer, Row, [{flag, ?wxEXPAND bor ?wxLEFT bor ?wxRIGHT bor ?wxTOP}, {border, 14}]),
    wxSizer:add(FooterSizer, Status, [{flag, ?wxALL}, {border, 14}]),
    wxPanel:setSizer(Footer, FooterSizer),

    Main = wxBoxSizer:new(?wxVERTICAL),
    wxSizer:add(Main, Header, [{flag, ?wxEXPAND}]),
    wxSizer:add(Main, Log, [{proportion, 1}, {flag, ?wxEXPAND bor ?wxALL}, {border, 14}]),
    wxSizer:add(Main, Footer, [{flag, ?wxEXPAND}]),
    wxPanel:setSizer(Panel, Main),

    wxFrame:connect(Frame, close_window),
    wxButton:connect(Send, command_button_clicked),
    wxTextCtrl:connect(Input, command_text_enter),
    wxFrame:show(Frame),
    wxTextCtrl:setFocus(Input),
    #{me => Me, frame => Frame, log => Log, name => Name, input => Input, send => Send,
      status => Status, peers => Peers, vitals => Vitals, header => Header,
      fonts => #{bold => Bold, normal => Normal, small => Small},
      entries => [], room => none, sending => false}.

font(Size, Weight) ->
    wxFont:new(Size, ?wxFONTFAMILY_SWISS, ?wxFONTSTYLE_NORMAL,
               case Weight of bold -> ?wxFONTWEIGHT_BOLD; normal -> ?wxFONTWEIGHT_NORMAL end).

label(Parent, Text, Font, Colour) ->
    L = wxStaticText:new(Parent, ?wxID_ANY, Text),
    wxStaticText:setFont(L, Font),
    wxStaticText:setForegroundColour(L, Colour),
    L.

field(Parent, Style, Font) ->
    F = wxTextCtrl:new(Parent, ?wxID_ANY, [{style, Style}]),
    wxTextCtrl:setBackgroundColour(F, ?GROUND),
    wxTextCtrl:setForegroundColour(F, ?TEXT),
    wxTextCtrl:setFont(F, Font),
    F.

colour(<<"A">>) -> {255, 206, 74};
colour(<<"B">>) -> {98, 227, 196};
colour(<<"C">>) -> {255, 166, 203};
colour(_) -> ?TEXT.

%% --- events ----------------------------------------------------------------------

handle_info(join, State = #{me := Me}) ->
    %% Right after a crash the supervisor may not have registered the new room yet.
    Pid = whereis(relay_room),
    Room = is_pid(Pid) andalso monitor(process, Pid),
    case Room =/= false andalso catch gen_server:call(Pid, join) of
        Snapshot = #{history := History, peers := Peers, vitals := Vitals} ->
            show_peers(Peers, State),
            show_vitals(Vitals, State),
            Start = #{type => started, node => Me, at => maps:get(started, Snapshot)},
            {noreply, redraw(State#{room := Room, entries := [Start | History]})};
        _ ->
            is_reference(Room) andalso demonitor(Room, [flush]),
            erlang:send_after(20, self(), join),
            {noreply, State}
    end;
handle_info({'DOWN', Room, process, _, Why}, State = #{room := Room}) ->
    Note = #{type => restarted, reason => Why, at => erlang:system_time(millisecond)},
    self() ! join,
    status("The room crashed and was restarted; this window rejoined it.", ?DOWN, State),
    {noreply, add([Note], State#{room := none})};
handle_info({room, entry, Entry}, State) ->
    {noreply, add([Entry | more_entries()], State)};
handle_info({room, history, History}, State = #{me := Me}) ->
    Note = #{type => merged, node => Me},
    {noreply, redraw(State#{entries := [Note | History]})};
handle_info({room, peers, Peers}, State) ->
    show_peers(Peers, State),
    {noreply, State};
handle_info({room, vitals, Vitals}, State) ->
    show_vitals(Vitals, State),
    {noreply, State};
handle_info({said, Result}, State = #{input := Input}) ->
    case Result of
        #{delivered := Got, unconfirmed := []} ->
            wxTextCtrl:clear(Input),
            status(["Received by ", received(Got, State), "."], ?SOFT, State);
        #{delivered := Got, unconfirmed := Missing} ->
            wxTextCtrl:clear(Input),
            status(["Received by ", received(Got, State), ". Not confirmed by ",
                    lists:join(" and ", Missing), "."], ?DOWN, State);
        {error, Why} ->
            status(Why, ?DOWN, State)
    end,
    {noreply, State#{sending := false}};
handle_info(#wx{event = #wxCommand{}}, State = #{sending := true}) ->
    {noreply, State};
handle_info(#wx{event = #wxCommand{}}, State = #{name := NameCtrl, input := Input}) ->
    case relay_text:check(text(NameCtrl), text(Input)) of
        {ok, Name, Text} ->
            Self = self(),
            spawn(fun() ->
                Self ! {said, try relay_room:say(Name, Text)
                              catch exit:_ -> {error, <<"The room did not answer, so delivery is unknown. Your text is still here.">>}
                              end}
            end),
            {noreply, State#{sending := true}};
        {error, Why} ->
            status(Why, ?DOWN, State),
            {noreply, State}
    end;
handle_info(#wx{event = #wxClose{}}, State) ->
    %% Leaving the chat: stop this node cleanly, so peers see it disconnect.
    init:stop(),
    {stop, normal, State};
handle_info(_Other, State) ->
    {noreply, State}.

handle_call(read, _From, State = #{log := Log, peers := Peers, vitals := Vitals, status := Status}) ->
    {reply, #{log => unicode:characters_to_binary(wxTextCtrl:getValue(Log)),
              peers => [unicode:characters_to_binary(wxStaticText:getLabel(L)) || {_, L} <- Peers],
              vitals => unicode:characters_to_binary(wxStaticText:getLabel(Vitals)),
              status => unicode:characters_to_binary(wxStaticText:getLabel(Status))}, State};

handle_call({fill, Name, Text}, _From, State = #{name := NameCtrl, input := Input}) ->
    wxTextCtrl:setValue(NameCtrl, Name),
    wxTextCtrl:setValue(Input, Text),
    {reply, ok, State};
handle_call(enter, _From, State = #{input := Input}) ->
    self() ! #wx{id = ?wxID_ANY, obj = Input, userData = [], event = #wxCommand{type = command_text_enter}},
    {reply, ok, State}.

handle_cast(_Request, State) -> {noreply, State}.

terminate(_Reason, _State) ->
    wx:destroy().

%% A swarm delivers hundreds of entries at once: draw them in one go.
more_entries() ->
    receive {room, entry, Entry} -> [Entry | more_entries()]
    after 0 -> []
    end.

%% --- drawing ---------------------------------------------------------------------

add(New, State = #{entries := Entries, log := Log}) ->
    All = Entries ++ New,
    case length(All) > 2 * ?KEEP of
        true -> redraw(State#{entries := All});
        false ->
            wxTextCtrl:freeze(Log),
            [draw(E, State) || E <- New],
            wxTextCtrl:thaw(Log),
            wxTextCtrl:showPosition(Log, wxTextCtrl:getLastPosition(Log)),
            State#{entries := All}
    end.

redraw(State = #{entries := Entries0, log := Log}) ->
    Entries = lists:nthtail(max(0, length(Entries0) - ?KEEP), Entries0),
    wxTextCtrl:freeze(Log),
    wxTextCtrl:clear(Log),
    [draw(E, State) || E <- Entries],
    wxTextCtrl:thaw(Log),
    wxTextCtrl:showPosition(Log, wxTextCtrl:getLastPosition(Log)),
    State#{entries := Entries}.

draw(#{type := message, name := Name, node := Node, text := Text, at := At}, State) ->
    put_text([Name], colour(Node), bold, State),
    put_text(["  from node ", Node, ", ", clock(At), "\n"], ?SOFT, small, State),
    put_text([Text, "\n\n"], ?TEXT, normal, State);
draw(#{type := sync, node := Node, count := Count, at := At}, State) ->
    put_text([clock(At), "  Caught up: ", integer_to_binary(Count), " missed message",
              plural(Count), " recovered from node ", Node, ".\n\n"], ?SYNC, bold, State);
draw(#{type := up, node := Node, at := At}, State) ->
    put_text([clock(At), "  Node ", Node, " connected.\n\n"], ?TEXT, bold, State);
draw(#{type := down, node := Node, reason := Why, at := At}, State) ->
    put_text([clock(At), "  Lost node ", Node, " (", Why, "). Messages still reach connected nodes.\n\n"],
             ?DOWN, bold, State);
draw(#{type := started, node := Node, at := At}, State) ->
    put_text(["Node ", Node, " started at ", clock(At), ".\n\n"], ?SOFT, small, State);
draw(#{type := merged, node := Node}, State) ->
    put_text(["Node ", Node, "'s history, merged with what its peers remembered:\n\n"], ?SOFT, small, State);
draw(#{type := restarted, at := At}, State) ->
    put_text([clock(At), "  The room process crashed. Its supervisor started a new one; "
              "this window stayed open and rejoined it.\n\n"], ?DOWN, bold, State).

put_text(Text, Colour, Font, #{log := Log, fonts := Fonts}) ->
    Attr = wxTextAttr:new(Colour, [{font, maps:get(Font, Fonts)}]),
    wxTextCtrl:setDefaultStyle(Log, Attr),
    wxTextCtrl:appendText(Log, unicode:characters_to_list(Text)),
    wxTextAttr:destroy(Attr).

show_peers(Peers, #{peers := Labels, header := Header}) ->
    lists:foreach(fun(#{node := P, up := Up}) ->
        case lists:keyfind(P, 1, Labels) of
            {P, L} when Up ->
                wxStaticText:setLabel(L, <<"● "/utf8, P/binary, "  connected">>),
                wxStaticText:setForegroundColour(L, colour(P));
            {P, L} ->
                wxStaticText:setLabel(L, <<"○ "/utf8, P/binary, "  unreachable">>),
                wxStaticText:setForegroundColour(L, ?DOWN);
            false -> ok
        end
    end, Peers),
    wxPanel:layout(Header),
    wxPanel:refresh(Header).

show_vitals(V, #{vitals := L}) ->
    #{processes := P, memory := M, reductions := R, uptime := U, code := Code} = V,
    wxStaticText:setLabel(L, io_lib:format("~b processes · ~.1f MB · ~ts reductions/s · up ~ts · code ~ts",
                                           [P, M / 1048576, compact(R), duration(U), Code])).

status(Text, Colour, #{status := L, frame := Frame}) ->
    wxStaticText:setLabel(L, unicode:characters_to_list(Text)),
    wxStaticText:setForegroundColour(L, Colour),
    wxFrame:layout(Frame).

received(Got, #{me := Me}) -> lists:join(", ", [Me | Got]).

text(Ctrl) -> unicode:characters_to_binary(wxTextCtrl:getValue(Ctrl)).

clock(Ms) ->
    {_, {H, M, S}} = calendar:system_time_to_local_time(Ms, millisecond),
    io_lib:format("~2..0b:~2..0b:~2..0b", [H, M, S]).

plural(1) -> "";
plural(_) -> "s".

compact(N) when N >= 1000000 -> io_lib:format("~.1fM", [N / 1000000]);
compact(N) when N >= 1000 -> io_lib:format("~.1fk", [N / 1000]);
compact(N) -> integer_to_list(N).

duration(Ms) ->
    S = Ms div 1000, M = S div 60, H = M div 60,
    if H > 0 -> io_lib:format("~bh ~bm", [H, M rem 60]);
       M > 0 -> io_lib:format("~bm ~2..0bs", [M, S rem 60]);
       true -> io_lib:format("~bs", [S])
    end.
