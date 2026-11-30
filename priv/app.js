// The browser talks only to the node that served this page:
// EventSource brings live updates in, fetch sends messages out.
const $ = id => document.getElementById(id);
const clock = ms => new Date(ms).toLocaleTimeString([], { hour12: false });
const receipts = new Map(); // message id -> receipt, for messages sent from this tab
let here = location.port;   // becomes the node letter after the first snapshot
let sending = false;
const MAX_SHOWN = 400;      // a swarm can send hundreds; keep the page light

// Inside the wall page, report what this node tells us so the wall can draw
// the whole cluster. Only the three node origins may receive it.
const wall = (() => {
  if (window.parent === window) return null;
  const base = Math.floor(Number(location.port) / 10) * 10;
  const allowed = [1, 2, 3].map(n => `http://127.0.0.1:${base + n}`);
  let origin = "";
  try { origin = new URL(document.referrer).origin; } catch {}
  return allowed.includes(origin) ? origin : null;
})();
const tell = (kind, data) => wall && window.parent.postMessage({ beam: kind, node: here, data }, wall);
if (wall) document.documentElement.classList.add("embedded");

function el(tag, className, text) {
  const node = document.createElement(tag);
  node.className = className;
  node.textContent = text; // never innerHTML: names and messages are untrusted
  return node;
}

function drawTrunk(peers) {
  const station = (letter, caption, cls) => {
    const box = el("div", `station ${letter} ${cls}`, "");
    box.append(el("b", "", letter), el("span", "", caption));
    return box;
  };
  const line = up => el("div", up ? "line" : "line lost", "");
  const [left, right] = peers;
  const peer = p => station(p.node, p.up ? "connected" : "unreachable", p.up ? "" : "lost");
  $("trunk").replaceChildren(
    ...(left ? [peer(left), line(left.up)] : []),
    station(here, "this node", "here"),
    ...(right ? [line(right.up), peer(right)] : []));
  $("trunk").setAttribute("aria-label", `Node ${here}. ` +
    peers.map(p => `${p.node} ${p.up ? "connected" : "unreachable"}`).join(", "));
}

function addEntry(entry) {
  const log = $("log");
  const atBottom = log.scrollHeight - log.scrollTop - log.clientHeight < 60;
  if (entry.type === "message") {
    const box = el("div", `msg ${entry.node}`, "");
    box.dataset.id = entry.id;
    const head = el("div", "", "");
    head.append(el("span", "who", entry.name), el("span", "where", ` from node ${entry.node}, ${clock(entry.at)}`));
    box.append(head, el("div", "body", entry.text));
    log.append(box);
    if (receipts.has(entry.id)) showReceipt(receipts.get(entry.id));
  } else if (entry.type === "sync") {
    log.append(el("div", "note sync", `${clock(entry.at)}  Caught up: ${entry.count} missed message${entry.count === 1 ? "" : "s"} recovered from node ${entry.node}.`));
  } else if (entry.type === "up") {
    log.append(el("div", "note up", `${clock(entry.at)}  Node ${entry.node} connected.`));
  } else {
    log.append(el("div", "note down", `${clock(entry.at)}  Lost node ${entry.node} (${entry.reason}). Messages still reach connected nodes.`));
  }
  while (log.childElementCount > MAX_SHOWN) log.firstElementChild.remove();
  if (atBottom) log.scrollTop = log.scrollHeight;
}

const compact = n => n >= 1e6 ? `${(n / 1e6).toFixed(1)}M` : n >= 1e3 ? `${(n / 1e3).toFixed(1)}k` : String(n);
const duration = ms => {
  const s = Math.floor(ms / 1000), m = Math.floor(s / 60), h = Math.floor(m / 60);
  return h ? `${h}h ${m % 60}m` : m ? `${m}m ${String(s % 60).padStart(2, "0")}s` : `${s}s`;
};

function showVitals(v) {
  $("vitals").textContent = `${v.processes} processes · ${(v.memory / 1048576).toFixed(1)} MB · ` +
    `${compact(v.reductions)} reductions/s · up ${duration(v.uptime)} · code ${v.code}`;
}

function showHistory(entries) {
  $("log").replaceChildren(el("div", "note", `Node ${here}'s history, merged with what its peers remembered:`));
  entries.forEach(addEntry);
  $("log").scrollTop = $("log").scrollHeight;
}

function showReceipt(r) {
  receipts.set(r.id, r);
  const log = $("log");
  const box = document.querySelector(`[data-id="${CSS.escape(r.id)}"]`);
  if (!box || box.querySelector(".receipt")) return;
  const got = `Received by ${[here, ...r.delivered].join(", ")}`;
  box.append(r.unconfirmed.length
    ? el("div", "receipt partial", `${got}. Not confirmed by ${r.unconfirmed.join(" and ")}.`)
    : el("div", "receipt", got));
  if (box === log.lastElementChild) log.scrollTop = log.scrollHeight;
}

function setOnline(online) {
  document.body.classList.toggle("offline", !online);
  $("link").textContent = online
    ? `Your browser is connected to node ${here}`
    : `Your browser lost node ${here}. Retrying…`;
  $("send").disabled = !online || sending;
  // Without our node we no longer know the state of its peers.
  if (!online) for (const s of document.querySelectorAll(".station:not(.here) span")) s.textContent = "unknown";
}

function fail(why) {
  $("error").textContent = why;
  $("error").hidden = !why;
}

function connect() {
  const events = new EventSource("/events");
  events.addEventListener("snapshot", e => {
    const s = JSON.parse(e.data);
    here = s.node;
    document.title = `Node ${here} | Beam Relay`;
    $("identity").textContent = `${s.erlang_name}, OS process ${s.os_pid}`;
    drawTrunk(s.peers);
    $("log").replaceChildren(el("div", "note", `Node ${here} started at ${clock(s.started)}.`));
    s.history.forEach(addEntry);
    showVitals(s.vitals);
    setOnline(true);
    fail("");
    tell("snapshot", { peers: s.peers, vitals: s.vitals, erlang_name: s.erlang_name, os_pid: s.os_pid });
  });
  events.addEventListener("peers", e => {
    const peers = JSON.parse(e.data);
    drawTrunk(peers);
    tell("peers", peers);
  });
  events.addEventListener("entry", e => {
    const entry = JSON.parse(e.data);
    addEntry(entry);
    tell("entry", entry);
  });
  events.addEventListener("history", e => {
    const entries = JSON.parse(e.data);
    showHistory(entries);
    const sync = entries.findLast(x => x.type === "sync");
    if (sync) tell("sync", sync);
  });
  events.addEventListener("vitals", e => {
    const v = JSON.parse(e.data);
    showVitals(v);
    tell("vitals", v);
  });
  events.onerror = () => {
    setOnline(false);
    tell("offline", null);
    // Browsers usually retry by themselves; start over if this one gave up.
    if (events.readyState === EventSource.CLOSED) setTimeout(connect, 1000);
  };
}

$("composer").addEventListener("submit", async e => {
  e.preventDefault();
  if (sending || $("send").disabled) return;
  sending = true;
  $("send").disabled = true;
  fail("");
  try {
    const response = await fetch("/say", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: $("name").value, text: $("text").value }),
    });
    const result = await response.json();
    if (!response.ok) throw new Error(result.error);
    showReceipt(result);
    $("text").value = "";
  } catch (error) {
    // A failed fetch throws TypeError; anything else carries the server's reason.
    fail(error instanceof TypeError
      ? `Node ${here} did not answer, so delivery is unknown. Your text is still here.`
      : error.message);
  } finally {
    sending = false;
    $("send").disabled = document.body.classList.contains("offline");
    $("text").focus();
  }
});

// Remember the name per node. Storage can be blocked, which is fine.
try { $("name").value = localStorage.getItem("name") ?? ""; } catch {}
$("name").addEventListener("input", () => { try { localStorage.setItem("name", $("name").value); } catch {} });
connect();
