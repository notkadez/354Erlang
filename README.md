<img src="assets/icon.svg" width="64" height="64" alt="">

# Beam Relay

A peer-to-peer instant messaging app written in Erlang, with a desktop GUI built
on wx, Erlang's graphics system. Three equal nodes share one chat room. Each node
opens its own window and passes messages directly to the other nodes; there is
no server. Kill any one and the other two keep chatting.

This is one member's version for the CS 354 group project. The proposal chose AI
usage option 1: each person builds a version with AI, and the group combines the
best into a final one.

| The proposal asks for | Where it is |
| --- | --- |
| An instant messaging app in Erlang | One room shared by nodes A, B and C ([src/relay_room.erl](src/relay_room.erl)) |
| Peer-to-peer, because distributed communication is Erlang's main use | No server. Each node sends every message straight to its peers over Erlang distribution and collects their receipts |
| A graphical interface using Erlang's graphics system | A wx window per node ([src/relay_gui.erl](src/relay_gui.erl)) |
| The introduction's points: distributed, fault tolerant, hot swapping code | Kill a node, crash a process, upgrade code while running: all shown below and in the video |
| Slides: history, features, project background, demo, Q&A | [docs/slides.html](docs/slides.html), in that order |

Beyond chatting, it shows off the things the BEAM is famous for, live:

- **Self-healing memory.** A node that comes back, or a room process that
  crashes and is restarted, asks its peers for the messages it missed.
- **Hot code upgrade.** `./relay hot` sends new bytecode to all three running
  nodes over Erlang distribution. Browsers stay connected, OS processes and
  uptime stay the same, and a new chat command starts working everywhere.
- **Let it crash.** `./relay crash c` kills the room process inside node C. Its
  supervisor replaces it within milliseconds and the node never goes down.
- **Cheap processes.** `./relay swarm` spawns 900 Erlang processes that all send
  at once; every message is confirmed by every node in tens of milliseconds.
- **A browser view too.** Each node also serves a web page, and a live cluster
  wall at `/wall` with each node's vital signs (Erlang process
  count, reductions per second, memory, uptime, code fingerprint) and an animated
  dot for every delivery a node reports.

- Recorded demo (2:04, captioned, no sound): [demo/beam-relay-demo.mp4](demo/beam-relay-demo.mp4)
- Slides with speaker notes: [docs/slides.html](docs/slides.html) (arrow keys to move, N for notes)

![The three desktop windows, one per node, after Ana sent a message from node A](docs/img/windows.png)

| B killed: its window is gone, A and C carry on | B back and caught up; C's room crashed and its window rejoined |
| --- | --- |
| ![](docs/img/windows-b-down.png) | ![](docs/img/windows-catch-up.png) |

After `./relay hot`, every header shows a new code fingerprint while uptime keeps
counting, and `/flip` works on all three:

![After the live upgrade](docs/img/windows-hot-upgrade.png)

## Run it

You need Linux or WSL with bash and curl, Erlang/OTP 27 or newer (tested on
28.5.0.8; the app uses OTP 27's `json` module) with its wx application, the
wxWidgets 3.2 libraries, and a display. WSL 2 on Windows 11 has one built in
(WSLg). There are no other dependencies.

On Ubuntu 24.04 x86-64, `./relay setup` downloads a pinned, checksum-verified OTP
into `.otp/` and unpacks Ubuntu's wxWidgets packages into `.otp/wx/`, all inside
this folder and without sudo. Ubuntu's own `erlang` package is version 25, which
is too old. Elsewhere, install Erlang 27+ and wxWidgets with your package manager
(the Erlang installers for Windows and macOS include wx).

    ./relay setup      # once; skip if you already have Erlang 27+ with wx
    ./relay start      # builds, then starts A, B and C, each with its window
    ./relay test       # integration check, about 30 seconds

Three windows open side by side, one per node. Type a name and a message and
press Enter. Closing a window leaves the chat: that node shuts down cleanly and
the others see it go.

Without a display, or with `RELAY_GUI=0 ./relay start`, the nodes run without
windows and everything else still works. Each node also serves a browser page.
Open <http://127.0.0.1:4001/wall> to see all three side by side, or each node in
its own tab:

| Node | Browser address | Erlang name |
| --- | --- | --- |
| A | <http://127.0.0.1:4001> | `relay_a@127.0.0.1` |
| B | <http://127.0.0.1:4002> | `relay_b@127.0.0.1` |
| C | <http://127.0.0.1:4003> | `relay_c@127.0.0.1` |

Other commands:

    ./relay status
    ./relay kill b       # crash it with SIGKILL
    ./relay start b      # bring it back
    ./relay restart b    # clean stop, then start
    ./relay logs b
    ./relay crash c      # kill the room process inside C; its supervisor restarts it
    ./relay swarm 900    # 900 processes send at the same moment
    ./relay hot          # compile and load changed code into the running nodes
    ./relay stop         # stop everything

`RELAY_BASE_PORT` changes the ports (default 4000, so 4001 to 4003).

Everything listens on loopback. The nodes use a private epmd (Erlang's name
server) on port 4370 so they stay clear of any other Erlang on the machine, and
`./relay stop` shuts that down too. Erlang creates `~/.erlang.cookie` on first
run if you don't have one.

## The demo, step by step

This is what the recorded video shows.

1. `./relay start`. Three windows open.
2. Send from A's window. All three windows show it, and A's status line says
   "Received by A, B, C". Send from B and C too; try `/shrug`.
3. `./relay kill b`. B's window disappears with its OS process. A and C show
   "Lost node B" in red, and B turns red in their headers.
4. Send from A, then from C. Each receives the other's message. A's receipt says
   "Not confirmed by B".
5. `./relay start b`. B comes back as a new OS process with a new window, asks
   its peers what it missed, and shows "Caught up: 5 missed messages recovered".
6. `./relay crash c`. C's room process dies and the supervisor starts a new one
   (the terminal prints how many microseconds that took). C's window stays open,
   rejoins the new room, and its history refills from A and B.
7. `./relay swarm 900`. 900 messages pour into every window.
8. Type `/flip ship it` on B: "Node B doesn't know /flip yet."
9. `patch -p1 < demo/hot-upgrade.patch && ./relay hot`. The code fingerprint
   changes in every header while uptime keeps counting. Send `/flip ship it`
   again: everyone sees `(╯°□°)╯︵ ┻━┻ ship it`.
10. Undo with `patch -R -p1 < demo/hot-upgrade.patch && ./relay hot`.

The same steps work with the browser view; `/wall` then animates each delivery
and shows banners for "caught up", "code upgraded live" and "node gone".

## How it works

    window A          window B
        |                 |
        A =============== B         ===, \, / are Erlang distribution links
         \               /
          \             /
               C --- window C

Each window is an Erlang process inside its node. It joins that node's room
(`relay_room:join/0`), receives `{room, Event, Data}` messages, and sends with
`relay_room:say/2` from a helper process so a slow peer never freezes it. The
room records the message, sends it to each connected peer, and waits up to two
seconds for their receipts, which appear in the sender's status line. Every node
keeps its own copy of the history, up to the newest 200 entries, in memory.

A browser is just another subscriber. It talks only to the node that served it:
`GET /events` is a server-sent event stream coming in, `POST /say` sends a
message out. The room doesn't care whether it's notifying a window or a browser.

If a node disappears the Erlang runtime tells the others (`nodedown`). Each node
also tries to reconnect to missing peers every second. Nodes never depend on a
particular peer.

**Catching up.** Whenever a peer connects (`nodeup`), and whenever `relay_peers`
starts (after a node boots, or after the supervisor restarts the room), the room
asks each connected peer for its messages. Anything with an id it hasn't seen is
merged in, sorted by send time, and the browsers get the merged history plus a
"Caught up" note. Every message has a unique id, so merging twice is harmless.

**Hot upgrades.** `./relay hot` compiles, then starts a short-lived *hidden*
Erlang node (`src/relay_ctl.erl`) that connects to the cluster, compares each
module's MD5 with what each node is running, and sends the changed `.beam` bytes
with `code:load_binary/3`. The BEAM keeps two versions of a module; long-running
loops call themselves as `?MODULE:event_loop(...)`, which jumps to the newest
version on the next turn, so open event streams move to the new code without
disconnecting. The window is a `gen_server`, which does that by itself.

### Source walkthrough

Read in this order. It's about 950 lines of Erlang, including the control tool
and the window.

| File | What to look at |
| --- | --- |
| [src/beam_relay_sup.erl](src/beam_relay_sup.erl) | The supervision tree: why the core is `rest_for_one` in that order, and why the window sits beside it |
| [src/relay_gui.erl](src/relay_gui.erl) | The wx window. `window/1` builds it; `handle_info` shows that GUI events (`#wx{}`) and room events are both just messages. Look at the `'DOWN'` clause: the window survives a room crash and rejoins |
| [src/relay_room.erl](src/relay_room.erl) | `say/2`: deliver here, then `multi_call` every peer. `handle_call({deliver, ...})` handles local and remote messages identically |
| [src/relay_peers.erl](src/relay_peers.erl) | `nodeup`/`nodedown` messages and the one-second redial |
| [src/relay_http.erl](src/relay_http.erl) | Small HTTP server: one process per connection, with `event_loop/1` forwarding room messages to a browser. Note the `?MODULE:` calls and the tail call in `connection/1`: both exist so hot upgrades can reach long-lived processes |
| [src/relay_text.erl](src/relay_text.erl) | Name and text checks shared by the window and the browser route, and slash commands. The module `demo/hot-upgrade.patch` changes |
| [src/relay_ctl.erl](src/relay_ctl.erl) | `./relay hot`, `crash` and `swarm`: a hidden node that pushes code, kills a process remotely or spawns hundreds of senders |
| [priv/app.js](priv/app.js) | The browser: EventSource in, fetch out, text drawn with `textContent` |
| [priv/wall.html](priv/wall.html) | The cluster wall. It only watches: each frame reports what its own node told it, via `postMessage`, and no message passes through the page |
| [relay](relay) | Starts one OS process per node, finds a display for the windows, and only signals processes it can prove are ours |
| [test/integration.escript](test/integration.escript) | The integration check |

### Erlang ideas to point at

- **Processes and message passing:** each window and each browser connection is a
  process that receives `{room, Event, Data}`.
- **wx, Erlang's graphics system:** button clicks and key presses arrive in the
  window's mailbox as `#wx{}` messages, next to the chat events.
- **Location transparency:** `{deliver, Message}` goes to `relay_room` on this
  node or another one in the same way.
- **Monitors:** the room monitors each browser process; `net_kernel:monitor_nodes`
  monitors whole nodes.
- **Supervision:** kill `relay_room` and the supervisor restarts it, together with
  the processes started after it (`rest_for_one`). The node stays up, and the
  window, supervised separately, stays open.
- **Pattern matching:** request routes and messages are all matched in function heads.
- **Concurrency without locks:** one room process owns the history, so nothing races for it.
- **Hot code loading:** two versions of a module live side by side; a fully
  qualified call (`?MODULE:f()`) switches a running process to the new one.
- **Hidden nodes:** the control tool joins the cluster without appearing as a peer.
- **Cheap processes:** the swarm is one `spawn` per message.

## Verification

`./relay test` starts three separate nodes on ports 4101 to 4103, so it doesn't
touch a running demo. It speaks HTTP and server-sent events as a browser would,
drives the desktop windows when there is a display, and checks the following
(output is kept in `run/test/last-run.log`):

- messages from each node reach all three, with receipts from both peers
- bad requests get readable errors and don't hurt the node
- after SIGKILL of B, A and C still exchange new messages both ways
- restarted B has a new process id, rejoins, and exchanges new messages
- the same survival holds when A or C is the one killed
- a frozen node (SIGSTOP) can't block a sender, gets dropped, and rejoins when thawed
- redialing a frozen node doesn't delay the news that another node died
- a restarted node recovers the messages sent while it was dead
- a killed room process is restarted by its supervisor and refills its history
  from its peers
- `/flip` is refused, then a hot upgrade loads the patched module on all three
  nodes; `/flip` works everywhere, every node reports a new code fingerprint, the
  same event streams stay open throughout and no OS process changes
- 300 processes sending at once are all confirmed by every node
- each node has a window; a message typed in C's window reaches the windows on A
  and B, and C's window shows the receipt from all three nodes
- a window refuses an empty name, like the browser
- when B's room process is killed, B's window stays open (same process), rejoins
  the new room and shows the next message
- after the hot upgrade, `/flip` sent from A's window shows up in C's window

The window checks fill in the fields and press Enter through the same `#wx{}`
event the keyboard produces (`relay_gui:fill/2` and `enter/0`), then read the
text back from the window. Without a display they are skipped and reported.

The hot-upgrade check compiles the patched module into `run/test/hot/`, so the
test never edits `src/` or `ebin/`.

The browser UI was exercised in a real browser while recording an earlier demo:
typing and sending from all three nodes, peer loss, offline state, reconnecting
and receipts. For the windows, real key presses (sent with `xdotool`) were
checked in the focused window: typing, Enter, and the "Enter your name first"
error.

On this machine (WSL 2, Ubuntu 24.04, OTP 28.5.0.8, WSLg display) the final code
passed 6 runs in a row with windows, about 30 seconds each, and once more with
`RELAY_GUI=0`, where the window checks are skipped. The swarm of 300 took 5 to 9
ms across those runs (9 to 49 ms in earlier runs without windows). Problems worth
knowing:

- While adding hot upgrades, the test briefly patched `src/` in place, so a demo
  node started at the same moment came up running the patched code. The test now
  builds the patched module in `run/test/hot/` and never touches `src/` or `ebin/`.
- Don't edit `./relay` while it is running: bash reads scripts as it goes, and
  one soak run died that way with a syntax error.

- One run of an earlier version failed before the freeze test and its output
  wasn't kept, so its cause is unconfirmed. Looking for it exposed a real bug:
  dialing a frozen node blocked `relay_peers` for about 4.5 seconds. Each dial now
  runs in its own process and a check covers it. The failure has not come back.
- On this WSL install, connecting to a closed loopback port can hang for two
  minutes when it should be refused. `./relay` uses short timeouts because of that.

## Limitations

- WSLg decides which window has keyboard focus. Clicking a window yourself works
  normally; scripted clicks could not move focus between windows, which is why
  the tests and the recorded demo fill the fields through `relay_gui`.
- Windows open at fixed positions, side by side from the top left of the screen.

- Catch-up only reaches as far as a peer remembers: each node keeps the newest
  200 entries. If every node was down, the history is gone. Merged history is
  ordered by the sender's clock, which is fine on one machine; on several
  machines clock skew could reorder messages.
- Hot upgrades here keep the shape of every process's state. A change to a
  gen_server's state would need a `code_change/3` callback, and a production
  system would use OTP releases (appup/relup) instead of `./relay hot`.
- `./relay crash` restarts the room *and* the processes started after it
  (`rest_for_one`), so browsers on that node reconnect, about a second later.
  The window is outside that group and rejoins in a few milliseconds.
- Messages are sent once and not retried. "Not confirmed" means no receipt within
  two seconds. A node that was frozen may still show the message later, and a
  node that reconnects pulls what it missed.
- Each node shows messages in its own arrival order. Simultaneous messages can
  appear in a different order on different nodes.
- A browser doesn't fail over: if its node dies it waits for that node to return.
  A window lives inside its node, so it goes when the node goes.
- "Connected" means the Erlang nodes are linked. After a
  restart, peers showed B connected up to about 5 seconds before its chat app was
  ready. A message sent in that gap may be unconfirmed; B picks it up when it
  catches up from its peers a moment later.
- Network partitions, separate computers and heavy load were not tested. A dead
  node is noticed at once; a frozen one takes roughly 8 to 10 seconds.
- All three nodes share one machine, so they share its power, its disk and its epmd.
- There are no accounts, and anyone can pick any name. Joining is limited by the
  Erlang cookie, but the nodes use the default one in `~/.erlang.cookie` rather
  than asking for one. It is for localhost only: Erlang distribution here is
  unencrypted, and a connected node can run code on the others.

## Design choices

- **No web framework.** A 170-line HTTP server with one process per connection
  shows Erlang better than a dependency would, and needs no build tool. It covers
  only what this app needs.
- **Server-sent events over WebSockets:** less code, and browsers reconnect themselves.
- **Receipts over silent sends.** Waiting for a reply costs up to two seconds on
  failure but lets the UI say who confirmed a message.
- **Fixed peer list** rather than discovery: three known nodes, easy to explain.
- **`-connect_all false`:** every node dials its own peers, so losing one link doesn't
  affect others.
- **Pull-based catch-up.** The node that was away asks; nobody tracks who missed
  what. Unique ids make the merge safe to repeat.
- **Pushing bytecode over distribution** rather than restarting from disk: it is
  the point of the demo. The nodes could equally call `code:load_file/1` on the
  shared `ebin/`, but pushing works the same when nodes are on other machines.

- **The window joins the room like a browser does.** One subscriber API serves
  both, so the GUI added no new paths through the chat code.
- **The window sits beside the core supervisor, not inside it.** A crashed room
  shouldn't close anyone's window, and a crashed window shouldn't touch the room.

## Assumptions

This follows the group's proposal. The course rubric wasn't available. The
proposal says each member builds a version and the group combines them, so this
version doesn't try to match the others' code; it aims to cover the proposal and
show as much of Erlang as it can.
