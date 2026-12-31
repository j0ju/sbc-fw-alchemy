// (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
//
// The bmcli web GUI: one ES module, no build step, no CDN (CSP
// default-src 'self': no inline code or styles in the markup).
//  * the API below /api/v1, the session cookie of POST /api/v1/login;
//    X-Requested-With keeps the browser's Basic dialog away on a 401
//  * routes #/<section>/<sub>; a subsection is one entry in SUBS:
//    { section, sub, title, render(el) -> refresh() }; render builds the
//    page once (forms keep their input), refresh() reloads its data, also
//    every 5 s while the page is visible and no action runs
//  * switching actions ask first; errors as toasts; the answer log in
//    "Last actions"
//  * the header: the breadcrumb; the docs link, the theme switch and the
//    user with "log out" on the right
//  * a pending network change (board network set|vlan ... try) shows a
//    banner with its countdown and Confirm/Revert on every page

const API = "/api/v1";
const POLL_MS = 5000;
const PENDING_IDLE_MS = 30000;
const BAUD_RATES = [300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800,
  500000, 576000, 921600, 1000000, 1152000, 1500000, 2000000, 2500000, 3000000];
const BOND_MODES = ["802.3ad", "balance-xor"];
const AB_MODE = "active-backup";
const HASHES = ["layer2+3", "layer2"];
const LACP_RATES = ["slow", "fast"];
const TRY_S = { def: 120, min: 10, max: 3600 };

const $ = (sel) => document.querySelector(sel);

// h("div", { class: "x", onclick: f, text: "t" }, child, ...): children are
// nodes, strings, numbers or arrays of them; null/false/undefined skipped
function h(tag, attrs, ...kids) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === undefined || v === null || v === false) continue;
    if (k === "class") el.className = v;
    else if (k === "text") el.textContent = v;
    else if (k.startsWith("on")) el.addEventListener(k.slice(2), v);
    else if (["value", "checked", "disabled", "hidden", "selected"].includes(k)) el[k] = v;
    else el.setAttribute(k, v === true ? "" : v);
  }
  add(el, kids);
  return el;
}
function add(el, kids) {
  for (const k of kids.flat(Infinity)) {
    if (k === undefined || k === null || k === false) continue;
    el.append(k instanceof Node ? k : document.createTextNode(String(k)));
  }
  return el;
}
const card = (title, ...kids) => h("section", { class: "card" }, title && h("h2", {}, title), ...kids);
const kv = (pairs) => h("dl", { class: "kv" }, pairs.filter((p) => p && p[1] !== undefined && p[1] !== null && p[1] !== "")
  .map(([k, v]) => [h("dt", { text: k }), h("dd", {}, v)]));
const pill = (text, cls) => h("span", { class: "pill" + (cls ? " " + cls : ""), text });
const dot = (cls) => h("span", { class: "dot" + (cls ? " " + cls : "") });
function table(heads, rows, cls) {
  return h("div", { class: "scroll" }, h("table", { class: cls },
    h("thead", {}, h("tr", {}, heads.map((x) => h("th", { text: x })))),
    h("tbody", {}, rows.length ? rows : h("tr", {}, h("td", { colspan: heads.length, class: "muted", text: "none" })))));
}
const td = (x, cls) => h("td", { class: cls }, x);
const select = (name, opts, value) => h("select", { name },
  opts.map((o) => { const [v, t] = Array.isArray(o) ? o : [o, o]; return h("option", { value: v, selected: String(v) === String(value), text: t }); }));
function tile(k, v, s, frac) {
  let m = null;
  if (typeof frac === "number" && isFinite(frac)) {
    const bar = h("div", { class: frac > 0.9 ? "bad" : frac > 0.75 ? "warn" : "" });
    bar.style.width = Math.max(0, Math.min(100, frac * 100)).toFixed(1) + "%";
    m = h("div", { class: "meter" }, bar);
  }
  return h("div", { class: "tile" }, h("div", { class: "k", text: k }), h("div", { class: "v" }, v ?? "–"),
    s && h("div", { class: "s" }, s), m);
}

function bytes(n, dec) {
  if (n === undefined || n === null) return "–";
  const base = dec ? 1000 : 1024;
  const u = dec ? ["B", "kB", "MB", "GB", "TB"] : ["B", "KiB", "MiB", "GiB", "TiB"];
  let i = 0;
  while (n >= base && i < u.length - 1) { n /= base; i++; }
  return (i ? n.toFixed(n < 10 ? 1 : 0) : n) + "\u00a0" + u[i]; // no-break space: number and unit stay together
}
// a disk size as bmcli shows it: GiB with one decimal, below 0.9 GiB whole MiB
function diskSize(n) {
  if (n === undefined || n === null) return "–";
  return n < 0.9 * 2 ** 30 ? Math.round(n / 2 ** 20) + "\u00a0MiB" : (n / 2 ** 30).toFixed(1) + "\u00a0GiB";
}
function dur(s) {
  if (s === undefined || s === null) return "–";
  s = Math.max(0, Math.floor(s));
  const d = Math.floor(s / 86400), hh = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  if (d) return `${d}d ${hh}h`;
  if (hh) return `${hh}h ${m}m`;
  if (m) return `${m}m ${s % 60}s`;
  return `${s}s`;
}
const vids = (list) => (list && list.length ? list.join(",") : "none");
const pvidText = (p) => (p ? String(p) : "none");
// node maps come as an array when the keys are 1..n, else as an object
const byNode = (x, n) => (Array.isArray(x) ? x[n - 1] : x ? x[n] : undefined);

// metrics: the families of GET /api/v1/board/metrics
function metrics(fams) {
  const by = {};
  for (const f of fams || []) by[f.name] = f.samples || [];
  const lab = (s) => Object.fromEntries(s.labels || []);
  const match = (s, want) => { const l = lab(s); return Object.entries(want || {}).every(([k, v]) => l[k] === v); };
  return {
    has: (n) => !!by[n],
    all: (n) => (by[n] || []).map((s) => ({ ...lab(s), value: s.value })),
    get: (n, want) => { for (const s of by[n] || []) if (match(s, want)) return s.value; },
  };
}

//--- API ---

let busy = 0;
let user = sessionStorage.getItem("bmcli_user") || "";
let info = null; // GET /api/v1: board, model, nodes, limits

async function call(method, path, body) {
  const opt = { method, credentials: "same-origin", headers: { "X-Requested-With": "bmcli-gui", Accept: "application/json" } };
  if (method === "POST") {
    opt.headers["Content-Type"] = "application/json";
    opt.body = JSON.stringify(body || {});
  }
  let r, a;
  try {
    r = await fetch(path, opt);
  } catch (e) {
    return { ok: false, status: 0, error: { kind: "failed", message: "no answer from the BMC: " + e.message } };
  }
  try { a = await r.json(); } catch { a = { ok: false, error: { kind: "failed", message: `HTTP ${r.status} ${r.statusText}` } }; }
  a.status = r.status;
  if (r.status === 401 && path !== API + "/login") showLogin(a.error && a.error.message);
  return a;
}
const get = (path, q) => call("GET", path + (q ? "?" + new URLSearchParams(q) : ""));

function errText(a) {
  const parts = [];
  if (a.error) parts.push(a.error.message || a.error.kind);
  for (const n of (a.result && Array.isArray(a.result.nodes) ? a.result.nodes : [])) {
    if (n && n.error && n.error.errmsg && !parts.includes(n.error.errmsg)) parts.push(n.error.errmsg);
  }
  return parts.join("; ") || `HTTP ${a.status}`;
}

// a switching action: asks (text), posts, logs, toasts, refreshes
async function act(path, body, ask, done) {
  if (ask && !(await confirmDlg(ask))) return null;
  busy++;
  let a;
  try {
    a = await call("POST", path, body);
  } finally {
    busy--;
  }
  logAnswer(path, a);
  if (a.ok) toast(done || "done", "ok");
  else if (a.status !== 401) toast(errText(a), "err");
  refreshNow();
  refreshPending();
  return a;
}

//--- confirm, toasts, last actions ---

function confirmDlg(text, okText) {
  const d = $("#confirm");
  $("#confirm-text").textContent = text;
  $("#confirm-yes").textContent = okText || "OK";
  d.returnValue = "no";
  return new Promise((res) => {
    d.addEventListener("close", () => res(d.returnValue === "yes"), { once: true });
    d.showModal();
  });
}
function toast(text, cls) {
  const t = h("div", { class: "toast " + (cls || ""), role: cls === "err" ? "alert" : "status", text });
  $("#toasts").append(t);
  setTimeout(() => t.remove(), cls === "err" ? 9000 : 4000);
}
function logAnswer(path, a) {
  if (loginShown) return; // logged out: the sidebar stays empty
  const list = $("#actions");
  const time = new Date().toLocaleTimeString();
  const lines = (a.log || []).filter((l) => l.level !== "debug");
  if (!a.ok) lines.push({ level: "err", message: errText(a) });
  if (!lines.length) lines.push({ level: "info", message: path.replace(API + "/", "") + ": ok" });
  for (const l of lines) list.prepend(h("li", { class: l.level, title: time, text: `${time} ${l.message}` }));
  while (list.children.length > 40) list.lastChild.remove();
}

//--- the pending network change ---

let pending = null, pendingAt = 0, pendingTimer = null, pendingNext = 0;
async function refreshPending() {
  pendingNext = Date.now() + PENDING_IDLE_MS;
  const a = await get(API + "/board/network");
  if (!a.ok) return;
  pending = a.result.pending || null;
  pendingAt = Date.now();
  drawPending();
}
function drawPending() {
  const b = $("#pending");
  clearInterval(pendingTimer);
  if (!pending) { b.hidden = true; b.replaceChildren(); return; }
  const count = h("span", { class: "count" });
  const tick = () => {
    const left = Math.max(0, Math.round((pending.remaining ?? 0) - (Date.now() - pendingAt) / 1000));
    count.textContent = left + " s";
    if (left === 0) { clearInterval(pendingTimer); setTimeout(refreshPending, 2000); }
  };
  b.replaceChildren(
    h("span", { class: "grow" }, h("strong", { text: "Network change pending: " }), pending.what || "",
      " — reverts in ", count, " unless confirmed"),
    h("button", { class: "primary", type: "button", text: "Confirm",
      onclick: () => act(API + "/board/network/confirm", { id: pending.id }, null, "network change confirmed") }),
    h("button", { type: "button", text: "Revert",
      onclick: () => act(API + "/board/network/revert", { id: pending.id }, "Revert the network change now?", "network change reverted") }));
  b.hidden = false;
  tick();
  pendingTimer = setInterval(tick, 1000);
}

//--- the pages ---

const nodeIds = () => Array.from({ length: (info && info.nodes) || 4 }, (_, i) => i + 1);
const powerCls = (p) => (p === "on" ? "on" : p === "partial" ? "partial" : p === "off" ? "" : "warn");

function nodeChecks(name) {
  return h("span", { class: "row" }, nodeIds().map((n) =>
    h("label", { class: "inline" }, h("input", { type: "checkbox", name, value: n }), "node" + n)));
}
const checked = (form, name) => Array.from(form.querySelectorAll(`input[name="${name}"]:checked`)).map((i) => i.value);

// a page with a data part (refreshed) and optional fixed parts
function page(el, load, draw, ...fixed) {
  const data = h("div", { class: "stack" }, h("p", { class: "muted", text: "loading …" }));
  el.append(data, ...fixed);
  return async () => {
    const r = await load();
    // a card left out comes as false/null
    if (r) data.replaceChildren(...[draw(r)].flat().filter((x) => x !== false && x !== null && x !== undefined));
  };
}
async function loadAll(...paths) {
  const as = await Promise.all(paths.map((p) => get(p)));
  const bad = as.find((a) => !a.ok);
  if (bad) {
    if (bad.status !== 401) return [h("p", { class: "muted", text: "could not read: " + errText(bad) })];
    return null;
  }
  return as.map((a) => a.result);
}

// a page whose loader may answer with an error paragraph instead of data
function loaded(r, f) { return r.length === 1 && r[0] instanceof Node ? r : f(...r); }

function powerButtons(n, power) {
  return h("div", { class: "row" },
    h("button", { type: "button", class: power === "on" ? "" : "primary", text: "On", disabled: power === "on",
      onclick: () => act(API + "/node/power/on", { nodes: [n] }, null, `node${n} on`) }),
    h("button", { type: "button", text: "Off", disabled: power === "off",
      onclick: () => act(API + "/node/power/off", { nodes: [n] }, `Switch node${n} off? The rail is cut, no clean shutdown.`, `node${n} off`) }),
    h("button", { type: "button", text: "Reset", disabled: power !== "on",
      onclick: () => act(API + "/node/power/reset", { nodes: [n] }, `Reset node${n}? Off and on again.`, `node${n} reset`) }),
    h("button", { type: "button", text: "Shutdown", disabled: power !== "on",
      onclick: () => act(API + "/node/power/shutdown", { nodes: [n] },
        `Shut node${n} down? Presses its power button (en) and waits for the link; an RK1 shuts down cleanly, a CM4 not known.`, `node${n} shut down`) }));
}

const SUBS = [];
const sub = (section, id, title, render) => SUBS.push({ section, sub: id, title, render });

// Dash(board)
sub("dash", "overview", "Overview", (el) => page(el,
  () => loadAll(API + "/board", API + "/board/metrics"),
  (r) => loaded(r, (b, mr) => {
    const m = metrics(mr.families);
    const temp = m.all("bmcd_temperature_celsius")[0];
    const memT = m.get("bmcd_memory_total_bytes"), memA = m.get("bmcd_memory_available_bytes");
    const nandA = m.get("bmcd_nand_eraseblocks", { state: "available" }), nandT = m.get("bmcd_nand_eraseblocks", { state: "total" });
    const sync = m.get("bmcd_clock_synchronised");
    const version = (m.all("bmcli_build_info")[0] || {}).version;
    const net = b.network || {};
    return [
      card("Board", kv([["model", b.model], ["revision", b.board], ["boot", b.boot && b.boot.kind],
        ["uptime", dur(b.boot && b.boot.uptime_s)], ["firmware", version],
        ["network", net.mode === "bond" ? `bond0 ${net.bond.mode} ${net.bond.hash}` : net.mode]])),
      h("div", { class: "tiles" },
        tile("load", m.get("bmcd_load1")?.toFixed(2), `5 min ${m.get("bmcd_load5")?.toFixed(2) ?? "–"}`),
        tile("memory free", bytes(memA), memT ? "of " + bytes(memT) : null, memT ? 1 - memA / memT : null),
        tile("temperature", temp ? temp.value.toFixed(1) + " °C" : "–", temp && temp.sensor),
        nandT ? tile("NAND free", bytes(m.get("bmcd_nand_available_bytes")), `${nandA} of ${nandT} blocks`, 1 - nandA / nandT) : null,
        tile("clock", sync === undefined ? "–" : sync ? "synced" : "not synced",
          m.has("bmcd_clock_offset_seconds") ? `offset ${(m.get("bmcd_clock_offset_seconds") * 1000).toFixed(1)} ms` : null)),
      h("div", { class: "cards" }, nodeIds().map((n) => {
        const st = (b.status.nodes || []).find((x) => x.node === n) || {};
        const inv = byNode(b.inventory, n) || {};
        const link = m.get("bmcd_switch_port_link", { port: "node" + n });
        const speed = m.get("bmcd_switch_port_speed_bits_per_second", { port: "node" + n });
        const on = m.get("bmcd_node_power_on_seconds", { node: "node" + n });
        return card([dot(powerCls(st.power)), "node" + n, h("span", { class: "right muted", text: inv.type || "" })],
          kv([["power", st.power], ["on for", on !== undefined ? dur(on) : null],
            ["link", link === undefined ? null : link ? (speed ? speed / 1e6 + "\u00a0Mb/s" : "up") : "down"],
            ["msd", byNode(b.status.msd, n) ? "yes" : null]]),
          h("div", { class: "row" },
            st.power === "on"
              ? h("button", { type: "button", text: "Off", onclick: () => act(API + "/node/power/off", { nodes: [n] }, `Switch node${n} off? The rail is cut, no clean shutdown.`, `node${n} off`) })
              : h("button", { type: "button", class: "primary", text: "On", onclick: () => act(API + "/node/power/on", { nodes: [n] }, null, `node${n} on`) }),
            h("a", { href: "#/nodes/power", text: "more" })));
      })),
    ];
  })));

// Nodes
sub("nodes", "power", "Power", (el) => page(el,
  () => loadAll(API + "/node"),
  (r) => loaded(r, (s) => h("div", { class: "cards" }, nodeIds().map((n) => {
    const st = (s.status.nodes || []).find((x) => x.node === n) || {};
    const inv = byNode(s.inventory, n) || {};
    const details = h("div", { hidden: true }, kv([["rail", st.rail], ["en", `${st.en}${st.en_driven ? " (driven)" : " (not driven)"}`],
      ["latch", st.latch]]));
    return card([dot(powerCls(st.power)), "node" + n, h("span", { class: "right muted", text: inv.type || "" })],
      h("p", {}, pill(st.power || "?", st.power === "on" ? "on" : st.power === "partial" ? "warn" : "")),
      powerButtons(n, st.power),
      h("p", { class: "hint" }, h("a", { href: "#", onclick: (e) => { e.preventDefault(); details.hidden = !details.hidden; }, text: "details" })),
      details);
  })))));

sub("nodes", "usb", "USB & MSD", (el) => page(el,
  () => loadAll(API + "/node/msd"),
  (r) => loaded(r, (s) => {
    const u = s.status.usb || {};
    const routing = Object.entries(u).filter(([k]) => k !== "nodes").map(([k, v]) => [k, typeof v === "object" ? JSON.stringify(v) : String(v)]);
    const mux = info && info.limits && info.limits.mux;
    const rows = nodeIds().map((n) => {
      const st = (s.status.nodes || []).find((x) => x.node === n) || {};
      const un = (u.nodes || [])[n - 1] || {};
      const msd = byNode(s.status.msd, n);
      const disks = msd ? (msd.disks || []).map((d) => h("div", {}, h("code", { text: d.dev }), ` ${d.node_name || ""} ${diskSize(d.size)}`)) : "–";
      return h("tr", {}, td("node" + n), td(st.power), td(un.device ? "yes" : "no"), td(un.boot ? "set" : "–"),
        td(msd ? msd.driver + (msd.type || (msd.drv && msd.drv.type) ? " " + (msd.type || msd.drv.type) : "") : "–"), td(disks),
        td(h("div", { class: "row" },
          msd ? h("button", { type: "button", text: "MSD stop", onclick: () => act(API + "/node/msd/stop", { nodes: [n] }, `Stop msd of node${n}? The node is switched off.`, `node${n} msd stopped`) })
            : h("button", { type: "button", text: "MSD start", onclick: () => act(API + "/node/msd/start", { nodes: [n] },
              `Start msd for node${n}? The node is switched off, booted from USB into the storage gadget, its disks show up on the BMC.`, `node${n} in msd`) }),
          mux && h("button", { type: "button", text: "Route to BMC", onclick: () => act(API + "/node/usb/route", { nodes: [n], target: "bmc" }, `Route node${n}'s USB to the BMC?`, `node${n} USB to the BMC`) }),
          mux && h("button", { type: "button", text: "Release", onclick: () => act(API + "/node/usb/release", { nodes: [n] }, `Release node${n}'s USB route?`, `node${n} USB released`) }))));
    });
    return [card("USB routing", kv(routing)),
      card("Nodes", table(["node", "power", "usb device", "boot pin", "msd", "disks", ""], rows),
        h("p", { class: "hint", text: info && info.limits ? `msd: ${info.limits.msd_max} node(s) at a time on this board.` : "" }))];
  })));

sub("nodes", "inventory", "Inventory", (el) => page(el,
  async () => {
    const a = await get(API + "/node/inventory/show", { nodes: "all" });
    if (a.ok || a.status === 404) return [a.ok ? a.result : { inventory: {} }];
    return a.status === 401 ? null : [h("p", { class: "muted", text: "could not read: " + errText(a) })];
  },
  (r) => loaded(r, (s) => {
    const rows = nodeIds().map((n) => {
      const inv = byNode(s.inventory, n);
      const extra = inv ? Object.entries(inv).filter(([k]) => !["type", "disks", "inventory", "node"].includes(k))
        .map(([k, v]) => h("div", {}, h("span", { class: "muted", text: k + ": " }), typeof v === "object" ? JSON.stringify(v) : String(v))) : null;
      const disks = inv && inv.disks && inv.disks !== "-" ? String(inv.disks).split(",").filter(Boolean).map((d) => {
        const [dev, size, kind] = d.split(":");
        return h("div", {}, h("span", { class: "muted", text: dev + ": " }), size || "",
          kind ? [" ", h("span", { class: "muted", text: "(" + kind + ")" })] : "");
      }) : "–";
      return h("tr", {}, td("node" + n), td(inv ? inv.type || "?" : "–"), td(disks),
        td(inv ? inv.inventory : "–"), td(extra),
        td(h("button", { type: "button", text: "Refresh", onclick: () => act(API + "/node/inventory/refresh", { nodes: [n] },
          `Refresh the inventory of node${n}? A node that is on is used as it is, one that is off is booted into msd and off again (takes ~20 s).`, `node${n} inventory read`) })));
    });
    return card("Modules", table(["node", "type", "disks", "read", "details", ""], rows));
  })));

sub("nodes", "console", "Console", (el) => page(el,
  () => loadAll(API + "/node/serial/speed"),
  (r) => loaded(r, (s) => card("Node consoles",
    table(["node", "tty", "speed", "set", "tty now", "change"], (s.nodes || []).map((x) => {
      const sel = select("speed", [["default", "default (115200)"], ...BAUD_RATES.map(String)], x.set ? String(x.baud) : "default");
      return h("tr", {}, td("node" + x.node), td(h("code", { text: x.tty })), td(String(x.baud), "num"), td(x.set ? "yes" : "default"),
        td(x.actual ? `${x.actual}${x.raw ? " raw" : ""}` : "–"),
        td(h("div", { class: "row" }, sel, h("button", { type: "button", text: "Set",
          onclick: () => act(API + "/node/serial/speed/set", { nodes: [x.node], speed: sel.value }, null, `node${x.node} console ${sel.value}`) }))));
    })),
    h("p", { class: "hint", text: "Stored in the state; board sync sets the tty. Open a console with SSH and picocom for now." })))));

function vlanForm(kind) {
  // kind "node": nodes + vids + pvid; "uplink": ports + try as well
  const f = h("form", { class: "grid" });
  const action = select("action", [["add", "add"], ["del", "remove"], ["set", "set (replace)"]], "add");
  const pvid = h("input", { type: "text", name: "pvid", placeholder: "VID, none or empty", size: 14 });
  const delPvid = h("label", { class: "inline", hidden: true }, h("input", { type: "checkbox", name: "delpvid" }), "remove the PVID");
  const vidsIn = h("input", { type: "text", name: "vids", placeholder: "10,20-23", size: 18 });
  const targets = kind === "node" ? nodeChecks("nodes") : h("span", { class: "row ports" });
  const tryIn = h("input", { type: "number", name: "try", min: TRY_S.min, max: TRY_S.max, value: TRY_S.def });
  const sync = () => { const del = action.value === "del"; pvid.hidden = del; delPvid.hidden = !del; };
  action.addEventListener("change", sync);
  add(f, [h("label", { text: "action" }), action,
    h("label", { text: "PVID (untagged)" }), h("span", { class: "row" }, pvid, delPvid),
    h("label", { text: "tagged VIDs" }), vidsIn,
    h("label", { text: kind === "node" ? "nodes" : "ports" }), targets,
    kind !== "node" && [h("label", { text: "revert after (s)" }), tryIn],
    h("div", { class: "full row" }, h("button", { class: "primary", type: "submit", text: "Apply" })),
    h("p", { class: "hint full", text: "Plain VIDs are tagged. 'add' with a PVID only when the port has none yet: else 'set' it or remove it first. A VID cannot be the PVID and tagged at once." })]);
  f.addEventListener("submit", async (e) => {
    e.preventDefault();
    const body = {};
    const act_ = action.value;
    if (vidsIn.value.trim()) body.vids = vidsIn.value.trim();
    if (act_ === "del") { if (f.delpvid.checked) body.pvid = true; } else if (pvid.value.trim()) body.pvid = pvid.value.trim();
    if (act_ === "set" && body.vids === undefined) body.vids = "none";
    const list = checked(f, kind === "node" ? "nodes" : "ports");
    if (!list.length) { toast(`give the ${kind === "node" ? "nodes" : "ports"}`, "err"); return; }
    const what = `${act_ === "del" ? "remove" : act_}${body.pvid !== undefined ? " pvid " + (body.pvid === true ? "" : body.pvid) : ""} ${body.vids || ""}`.replace(/\s+/g, " ").trim();
    if (kind === "node") {
      body.nodes = list.map(Number);
      await act(API + "/node/vlan/" + act_, body, `VLAN ${what} on node${list.join(", node")}?`, "VLANs changed");
    } else {
      body.ports = list;
      body.try = Number(tryIn.value) || TRY_S.def;
      await act(API + "/board/network/vlan/" + act_, body,
        `VLAN ${what} on ${list.join(", ")}? The BMC may lose its network: confirm within ${body.try} s, else it is reverted.`, "uplink VLANs changed, confirm them");
    }
  });
  return f;
}

sub("nodes", "vlans", "VLANs", (el) => page(el,
  () => loadAll(API + "/node/vlan"),
  (r) => loaded(r, (s) => card("Node ports", table(["node", "PVID", "tagged", "stored", "live"], (s.nodes || []).map((x) =>
    h("tr", {}, td("node" + x.node), td(pvidText(x.pvid)), td(vids(x.tagged)), td(x.set ? "yes" : "no (live adopted)"),
      td(x.differs ? pill(`differs: ${pvidText(x.live && x.live.pvid)} / ${vids(x.live && x.live.tagged)}`, "warn") : pill("as set", "on"))))),
    h("p", { class: "hint", text: "Changes apply at once and go into the state; board save writes /etc/network/interfaces.d." }))),
  card("Change", vlanForm("node"))));

// Network
sub("network", "mode", "Mode", (el) => {
  const f = h("form", { class: "grid" });
  const mode = select("mode", ["bridge", "bond"], "bridge");
  const bond = select("bond", BOND_MODES, BOND_MODES[0]);
  const hash = select("hash", HASHES, HASHES[0]);
  const lacp = select("lacp", LACP_RATES, LACP_RATES[0]);
  const tryIn = h("input", { type: "number", name: "try", min: TRY_S.min, max: TRY_S.max, value: TRY_S.def });
  let filled = false;
  // hash and LACP rate only where the bond mode has them
  const sync = () => {
    hash.disabled = bond.value === AB_MODE;
    lacp.disabled = bond.value !== "802.3ad";
  };
  bond.addEventListener("change", sync);
  sync();
  const bondText = (b) => b.mode === AB_MODE ? b.mode + (b.active ? `, active ${b.active}` : "")
    : `${b.mode}, ${b.hash}${b.mode === "802.3ad" ? `, lacp ${b.lacp}` : ""}`;
  add(f, [h("label", { text: "mode" }), mode, h("label", { text: "bond mode" }), bond, h("label", { text: "hash" }), hash,
    h("label", { text: "LACP rate" }), lacp, h("label", { text: "revert after (s)" }), tryIn,
    h("div", { class: "full row" }, h("button", { class: "primary", type: "submit", text: "Apply" })),
    h("p", { class: "hint full", text: "bridge: ge0 and ge1 each in sw0 with their own VLANs. bond: ge0+ge1 in bond0 (offloaded by the switch: 802.3ad or balance-xor, hash layer2 or layer2+3; active-backup with a kernel that offloads it), bond0 in sw0. The change applies at once and is reverted unless confirmed in time." })]);
  f.addEventListener("submit", (e) => {
    e.preventDefault();
    const body = { mode: mode.value, try: Number(tryIn.value) || TRY_S.def };
    if (mode.value === "bond") {
      body.bond = bond.value;
      if (!hash.disabled) body.hash = hash.value;
      if (!lacp.disabled) body.lacp = lacp.value;
    }
    act(API + "/board/network/set", body,
      `Switch the uplinks to ${mode.value === "bond" ? `bond (${bondText({ mode: bond.value, hash: hash.value, lacp: lacp.value })})` : "bridge"}? The BMC may lose its network: confirm within ${body.try} s, else it is reverted.`,
      "network changed, confirm it");
  });
  return page(el, () => loadAll(API + "/board/network"), (r) => loaded(r, (n) => {
    if (!filled) {
      const modes = n.bond_modes || BOND_MODES;
      bond.replaceChildren(...modes.map((m) => h("option", { value: m, text: m })));
      mode.value = n.mode; bond.value = n.bond.mode; hash.value = n.bond.hash; lacp.value = n.bond.lacp; filled = true;
      sync();
    }
    return card("Now", kv([["mode", n.mode + (n.mode_set ? "" : " (not stored: live adopted)")], ["live", n.live_mode],
      ["bond", bondText(n.bond)],
      ["live bond", n.live_bond && bondText(n.live_bond)],
      ["pending", n.pending && `${n.pending.what}, ${n.pending.remaining} s left`]]));
  }), card("Change", f));
});

sub("network", "uplinks", "Uplinks", (el) => {
  const form = vlanForm("uplink");
  const ports = form.querySelector(".ports");
  return page(el, () => loadAll(API + "/board/network"), (r) => loaded(r, (n) => {
    const keep = new Set(checked(form, "ports"));
    ports.replaceChildren(...n.uplinks.filter((u) => u.active).map((u) =>
      h("label", { class: "inline" }, h("input", { type: "checkbox", name: "ports", value: u.port, checked: keep.has(u.port) }), u.port)));
    return card("Uplink ports", table(["port", "in use", "master", "link", "PVID", "tagged", "live"], n.uplinks.map((u) =>
      h("tr", {}, td(u.port), td(u.active ? pill("yes", "on") : "no"), td(u.master || "–"),
        td(u.carrier === undefined ? "–" : u.carrier ? `up${u.speed ? " " + u.speed + "\u00a0Mb/s" : ""}` : "down"),
        td(pvidText(u.pvid)), td(vids(u.tagged)),
        td(u.differs ? pill(`differs: ${pvidText(u.live && u.live.pvid)} / ${vids(u.live && u.live.tagged)}`, "warn") : u.active ? pill("as set", "on") : "–")))));
  }), card("Change", form));
});

sub("network", "switch", "Switch", (el) => page(el,
  () => loadAll(API + "/board", API + "/board/metrics"),
  (r) => loaded(r, (b, mr) => {
    const m = metrics(mr.families);
    const ports = [...nodeIds().map((n) => ({ port: "node" + n, v: (b.vlan || []).find((x) => x.node === n) || {} })),
      ...(b.network.uplinks || []).filter((u) => u.port !== "bond0" || u.active).map((u) => ({ port: u.port, v: u, up: true }))];
    return h("div", { class: "cards" }, ports.map(({ port, v, up }) => {
      const link = m.get("bmcd_switch_port_link", { port });
      const speed = m.get("bmcd_switch_port_speed_bits_per_second", { port });
      const rx = m.get("bmcd_switch_port_rx_bytes_total", { port }), tx = m.get("bmcd_switch_port_tx_bytes_total", { port });
      // the switch's own MIB octets (kernel patch 0020), read at the scrape
      const orx = m.get("bmcd_switch_port_rx_octets_total", { port }), otx = m.get("bmcd_switch_port_tx_octets_total", { port });
      const l = link !== undefined ? link : v.carrier;
      return card([dot(l ? "on" : ""), port, h("span", { class: "right muted", text: up ? "uplink" : "node" })],
        kv([["link", l === undefined ? "–" : l ? (speed ? speed / 1e6 + "\u00a0Mb/s" : v.speed ? v.speed + "\u00a0Mb/s" : "up") : "down"],
          ["rx / tx", rx !== undefined || tx !== undefined ? `${bytes(rx)} / ${bytes(tx)}` : null],
          ["switch rx / tx", orx !== undefined || otx !== undefined ? `${bytes(orx)} / ${bytes(otx)}` : null],
          ["master", v.master], ["PVID", v.active === false ? null : pvidText(v.pvid)],
          ["tagged", v.active === false ? null : vids(v.tagged)]]));
    }));
  })));

sub("network", "vlanmap", "VLAN map", (el) => page(el,
  () => loadAll(API + "/board"),
  (r) => loaded(r, (b) => {
    const ports = [...(b.vlan || []).map((x) => ({ name: x.port || "node" + x.node, v: x })),
      ...(b.network.uplinks || []).filter((u) => u.active).map((u) => ({ name: u.port, v: u }))];
    const all = new Set();
    for (const p of ports) { if (p.v.pvid) all.add(p.v.pvid); for (const t of p.v.tagged || []) all.add(t); }
    const list = [...all].sort((a, c) => a - c);
    return card("VIDs × ports", table(["VID", ...ports.map((p) => p.name)], list.map((vid) => h("tr", {}, td(String(vid)),
      ports.map((p) => td(p.v.pvid === vid ? pill("U", "u") : (p.v.tagged || []).includes(vid) ? pill("T") : "")))), "matrix"),
    h("p", { class: "hint", text: "U: untagged (PVID), T: tagged; the stored config (live when nothing is stored). Read only: change it under Nodes › VLANs and Network › Uplinks." }));
  })));

// Images
sub("images", "list", "List", (el) => {
  const sbc = select("sbc", [["", "all types"]], "");
  const kind = select("kind", [["", "all kinds"], "img", "tar", "usbboot"], "");
  let last = null;
  const out = h("div");
  const draw = () => {
    if (!last) return;
    const imgs = last.images.filter((i) => (!sbc.value || i.sbc === sbc.value) && (!kind.value || i.kind === kind.value));
    out.replaceChildren(table(["type", "name", "kind", "size", "path"], imgs.map((i) =>
      h("tr", {}, td(i.sbc), td(i.name), td(i.kind + (i.comp ? " " + i.comp : "") + (i.shadowed ? " (shadowed)" : "")),
        td(bytes(i.size), "num"), td(h("code", { text: i.path }))))));
  };
  sbc.addEventListener("change", draw);
  kind.addEventListener("change", draw);
  el.append(card("Images", h("div", { class: "row" }, sbc, kind), out,
    h("p", { class: "hint", id: "imghint" })));
  return async () => {
    const a = await get(API + "/image/list");
    if (!a.ok) { if (a.status !== 401) out.replaceChildren(h("p", { class: "muted", text: errText(a) })); return; }
    last = a.result;
    const types = [...new Set(last.images.map((i) => i.sbc))].sort();
    const cur = sbc.value;
    sbc.replaceChildren(h("option", { value: "", text: "all types" }), ...types.map((t) => h("option", { value: t, text: t, selected: t === cur })));
    el.querySelector("#imghint").textContent = `New images go to ${last.dir}/<type>/ (scp for now; upload later).`;
    draw();
  };
});

// Board
sub("board", "status", "Status", (el) => page(el,
  () => loadAll(API + "/board"),
  (r) => loaded(r, (b) => {
    const u = b.status.usb || {};
    return [card("Board", kv([["model", b.model], ["revision", b.board], ["boot", b.boot && b.boot.kind],
      ["uptime", dur(b.boot && b.boot.uptime_s)], ["power LED", b.status.power_led === "1" ? "on" : b.status.power_led],
      ["latch shadow", b.status.latch && JSON.stringify(b.status.latch)]])),
    card("USB routing", kv(Object.entries(u).filter(([k]) => k !== "nodes").map(([k, v]) => [k, typeof v === "object" ? JSON.stringify(v) : String(v)]))),
    card("Network", kv([["mode", b.network.mode], ["uplinks", b.network.uplinks.filter((x) => x.active).map((x) => x.port).join(" ")],
      ["pending", b.network.pending && b.network.pending.what]]))];
  })));

sub("board", "health", "Health", (el) => page(el,
  () => loadAll(API + "/board/metrics"),
  (r) => loaded(r, (mr) => {
    const m = metrics(mr.families);
    const memT = m.get("bmcd_memory_total_bytes");
    const nand = ["total", "available", "bad", "reserved"].map((s) => [s, m.get("bmcd_nand_eraseblocks", { state: s })]);
    return [
      h("div", { class: "tiles" },
        tile("uptime", dur(m.get("bmcd_uptime_seconds"))),
        tile("load 1/5/15", ["bmcd_load1", "bmcd_load5", "bmcd_load15"].map((n) => m.get(n)?.toFixed(2) ?? "–").join(" ")),
        tile("memory available", bytes(m.get("bmcd_memory_available_bytes")), memT && "of " + bytes(memT),
          memT ? 1 - m.get("bmcd_memory_available_bytes") / memT : null),
        tile("API process", bytes(m.get("bmcd_process_resident_bytes")), `${m.get("bmcd_process_threads") ?? "–"} threads`)),
      card("Temperatures and cooling", table(["sensor / device", "value"], [
        ...m.all("bmcd_temperature_celsius").map((t) => h("tr", {}, td(t.sensor), td(t.value.toFixed(1) + " °C", "num"))),
        ...m.all("bmcd_cooling_state").map((c) => h("tr", {}, td(c.device), td(`${c.value} of ${m.get("bmcd_cooling_state_max", { device: c.device }) ?? "?"}`
          + (m.get("bmcd_cooling_overridden", { device: c.device }) ? " (held)" : ""), "num")))])),
      m.has("bmcd_nand_eraseblocks") && card("NAND", kv([...nand.map(([s, v]) => [s + " eraseblocks", v]),
        ["eraseblock", bytes(m.get("bmcd_nand_eraseblock_size_bytes"))], ["available", bytes(m.get("bmcd_nand_available_bytes"))]])),
      card("Firmware slots", table(["slot", "volume", "version", "size"], m.all("bmcd_firmware_slot_info").map((s) =>
        h("tr", {}, td(s.slot), td(s.volume), td(s.version), td(bytes(m.get("bmcd_firmware_slot_size_bytes", { slot: s.slot, volume: s.volume })), "num")))),
        m.get("bmcd_firmware_update_staged") ? h("p", { class: "hint", text: "An update is staged: it boots next." }) : null),
      card("Clock", kv([["synchronised", m.has("bmcd_clock_synchronised") ? (m.get("bmcd_clock_synchronised") ? "yes" : "no") : null],
        ["offset", m.has("bmcd_clock_offset_seconds") ? (m.get("bmcd_clock_offset_seconds") * 1000).toFixed(3) + " ms" : null],
        ["stratum", m.get("bmcd_clock_stratum")],
        ["max error", m.has("bmcd_clock_max_error_seconds") ? (m.get("bmcd_clock_max_error_seconds") * 1000).toFixed(1) + " ms" : null],
        ["estimated error", m.has("bmcd_clock_estimated_error_seconds") ? (m.get("bmcd_clock_estimated_error_seconds") * 1000).toFixed(1) + " ms" : null],
        ["RTCs", m.all("bmcd_rtc_info").map((x) => `${x.device} ${x.name}`).join(", ")]])),
    ];
  })));

const SECTIONS = [
  { id: "dash", title: "Dash(board)" },
  { id: "nodes", title: "Nodes" },
  { id: "network", title: "Network" },
  { id: "images", title: "Images" },
  { id: "board", title: "Board" },
];

//--- login, navigation, routing ---

let refresh = null, loginShown = false;

function showLogin(msg) {
  if (loginShown) { $("#login-err") && ($("#login-err").textContent = msg || ""); return; }
  loginShown = true;
  refresh = null;
  $("#title").textContent = "Log in";
  // no session (any more): the bubble says so, the sidebar is empty
  user = "";
  sessionStorage.removeItem("bmcli_user");
  showUser();
  $("#nav").replaceChildren();
  $("#actions").replaceChildren();
  $("#lastlog").hidden = true;
  $("#board").textContent = "";
  $("#pending").hidden = true;
  const err = h("p", { class: "err", id: "login-err", text: msg && msg !== "authentication required" ? msg : "" });
  const f = h("form", {},
    h("input", { type: "text", name: "user", placeholder: "user", autocomplete: "username", required: true }),
    h("input", { type: "password", name: "password", placeholder: "password", autocomplete: "current-password", required: true }),
    h("button", { class: "primary", type: "submit", text: "Log in" }), err);
  f.addEventListener("submit", async (e) => {
    e.preventDefault();
    err.textContent = "";
    const a = await call("POST", API + "/login", { user: f.user.value, password: f.password.value });
    if (!a.ok) { err.textContent = errText(a); return; }
    user = a.result.user;
    sessionStorage.setItem("bmcli_user", user);
    loginShown = false;
    start();
  });
  $("#content").replaceChildren(h("div", { class: "login" }, card("bmcli", f)));
  f.user.focus();
}

// the header's bubble: the user and "log out", or "Logged out"
function showUser() {
  const who = $("#who");
  who.classList.toggle("out", !user);
  who.querySelector(".bubble").textContent = user ? user.slice(0, 1) : "";
  who.title = user ? "logged in as " + user : "";
  $("#who-name").textContent = user || "Logged out";
  $("#logout").hidden = !user;
}

// the theme switch: light -> dark -> 40C3 -> 40C3 light -> light; the
// choice in localStorage, else the browser's; the button shows the next one
const darkQuery = matchMedia("(prefers-color-scheme: dark)");
const THEMES = { light: ["\u2600", "light mode"], dark: ["\u263e", "dark mode"],
  "40c3": ["\u25a3", "40C3 dark"], "40c3-light": ["\u25a2", "40C3 light"] };
const browserTheme = () => (darkQuery.matches ? "dark" : "light");
function theme() { return document.documentElement.dataset.theme || browserTheme(); }
function nextTheme() {
  const names = Object.keys(THEMES);
  return names[(names.indexOf(theme()) + 1) % names.length];
}
function showTheme() {
  const [icon, title] = THEMES[nextTheme()], b = $("#theme");
  b.textContent = icon;
  b.title = title;
  b.setAttribute("aria-label", title);
}
function setTheme(t) {
  if (t && THEMES[t]) document.documentElement.dataset.theme = t;
  else delete document.documentElement.dataset.theme;
}
setTheme(localStorage.getItem("bmcli_theme"));

async function logout() {
  const a = await call("POST", API + "/logout", {});
  // a failed logout leaves the session valid: say so, stay (a 401: the
  // session is gone already, call shows the login)
  if (!a.ok && a.status !== 401) {
    toast("Logout failed, the session is still valid: " + errText(a), "err");
    return;
  }
  showLogin("logged out");
}

function buildNav() {
  const nav = $("#nav");
  nav.replaceChildren();
  for (const s of SECTIONS) {
    nav.append(h("div", { class: "group", text: s.title }));
    for (const x of SUBS.filter((y) => y.section === s.id)) {
      nav.append(h("a", { href: `#/${x.section}/${x.sub}`, "data-route": `${x.section}/${x.sub}`, text: x.title }));
    }
  }
}

function route() {
  if (loginShown) return;
  const [, sec, sb] = (location.hash.match(/^#\/([\w-]+)(?:\/([\w-]+))?/) || []);
  const x = SUBS.find((y) => y.section === sec && (y.sub === sb || !sb));
  // the hashchange of a new hash routes again
  if (!x || !sb) { location.replace(`#/${x ? x.section + "/" + x.sub : "dash/overview"}`); return; }
  for (const a of document.querySelectorAll("#nav a[data-route]")) a.classList.toggle("active", a.dataset.route === `${x.section}/${x.sub}`);
  const s = SECTIONS.find((y) => y.id === x.section);
  $("#title").replaceChildren(s.title, h("span", { class: "sep", text: "›" }), x.title);
  document.title = `${x.title} · bmcli`;
  const el = $("#content");
  el.replaceChildren();
  refresh = x.render(el) || null;
  refreshNow();
  $("#side").classList.add("closed");
  $("#menu").setAttribute("aria-expanded", "false");
}

// one refresh at a time; one asked for meanwhile (a new page) runs after it
let refreshing = false, again = false;
async function refreshNow() {
  if (!refresh || busy) return;
  if (refreshing) { again = true; return; }
  refreshing = true;
  try {
    do { again = false; const f = refresh; await f(); } while (again && refresh);
  } finally { refreshing = false; }
}

async function start() {
  const a = await get(API);
  if (!a.ok) {
    if (a.status !== 401) $("#content").replaceChildren(card("bmcli", h("p", { text: "The API does not answer: " + errText(a) })));
    return;
  }
  info = a.result;
  $("#board").textContent = info.model || info.board || "";
  showUser();
  $("#lastlog").hidden = false;
  buildNav();
  route();
  refreshPending();
}

window.addEventListener("hashchange", route);
setInterval(() => {
  if (document.visibilityState !== "visible" || loginShown) return;
  refreshNow();
  if (pending || Date.now() > pendingNext) refreshPending();
}, POLL_MS);
document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible") refreshNow(); });

document.addEventListener("DOMContentLoaded", () => {
  $("#menu").addEventListener("click", () => {
    const side = $("#side");
    side.classList.toggle("closed");
    $("#menu").setAttribute("aria-expanded", String(!side.classList.contains("closed")));
  });
  $("#side").classList.add("closed");
  $("#logout").addEventListener("click", logout);
  $("#theme").addEventListener("click", () => {
    const t = nextTheme();
    // back to the browser's choice when it matches
    if (t === browserTheme()) localStorage.removeItem("bmcli_theme");
    else localStorage.setItem("bmcli_theme", t);
    setTheme(localStorage.getItem("bmcli_theme"));
    showTheme();
  });
  darkQuery.addEventListener("change", showTheme);
  showTheme();
  showUser();
  start();
});
