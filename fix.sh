#!/usr/bin/env bash
# Restaurant ChatBot - update/deploy in one step (re-runnable).
# Keeps your existing .env (Paystack key, URL) and data/store.json; backs up old code first.
# Usage: sudo bash deploy_restaurant_chatbot.sh
# Optional non-interactive: PAYSTACK_SECRET_KEY=sk_test_... PUBLIC_URL=http://IP:3005 sudo -E bash deploy_restaurant_chatbot.sh
set -Eeuo pipefail

APP_DIR="/opt/restaurant-chatbot"; SERVICE="restaurant-chatbot"; ENV_FILE="$APP_DIR/.env"
[[ $EUID -eq 0 ]] || { echo "Run as root: sudo bash $0"; exit 1; }
command -v node >/dev/null && node -e 'process.exit(Number(process.versions.node.split(".")[0]) < 18 ? 1 : 0)' \
  || { echo "Node.js 18+ is required (fetch is used for Paystack)."; exit 1; }

getenv() { [[ -f "$ENV_FILE" ]] || return 0; grep -E "^$1=" "$ENV_FILE" | head -1 | cut -d= -f2- || true; }
KEY="${PAYSTACK_SECRET_KEY:-$(getenv PAYSTACK_SECRET_KEY)}"
URL="${PUBLIC_URL:-$(getenv PUBLIC_URL)}"
PORT="${PORT:-$(getenv PORT)}"; PORT="${PORT:-3005}"
if [[ -z "$KEY" && -t 0 ]]; then read -r -p "Paystack TEST secret key (sk_test_..., blank to skip): " KEY; fi
[[ -z "$KEY" || "$KEY" == sk_test_* ]] || { echo "Refusing: use a Paystack TEST key (sk_test_...)."; exit 1; }
if [[ -z "$URL" && -t 0 ]]; then read -r -p "Public URL for payment callback [http://$(hostname -I | awk '{print $1}'):$PORT]: " URL; fi
URL="${URL:-http://$(hostname -I | awk '{print $1}'):$PORT}"
[[ "$URL" =~ ^https?:// ]] || URL="http://$URL"; URL="${URL%/}"

id chatbot >/dev/null 2>&1 || useradd --system --home "$APP_DIR" --shell /usr/sbin/nologin chatbot
if [[ -d "$APP_DIR/public" ]]; then
  B="$APP_DIR/backup/$(date +%Y%m%d-%H%M%S)"; mkdir -p "$B"
  cp -a "$APP_DIR/server.js" "$APP_DIR/public" "$APP_DIR/data" "$B/" 2>/dev/null || true
  echo "Backup saved to $B"
fi
mkdir -p "$APP_DIR/public" "$APP_DIR/data"

cat > "$APP_DIR/server.js" <<'SERVER'
'use strict';
/**
 * Restaurant ChatBot server (no dependencies, Node 18+).
 * - Session per device via HttpOnly cookie; data kept in data/store.json
 * - Chat is a small state machine: main -> menu -> option (-> slot for scheduling)
 * - Paystack: initialize -> redirect -> /payment/callback verifies server-side -> back to chat
 */
const http = require('http'), fs = require('fs'), path = require('path'), crypto = require('crypto');
const PORT = +process.env.PORT || 3005;
const DB = path.join(__dirname, 'data', 'store.json');
const KEY = process.env.PAYSTACK_SECRET_KEY || '';
const PUBLIC = (process.env.PUBLIC_URL || '').replace(/\/$/, '');
const OPEN = 10, CLOSE = 22, WAT = 1; // opening hours (24h) in WAT = UTC+1

// ---- Menu (prices in naira). `options` = one required choice per item ----
const protein = {label: 'Choose a protein', choices: [{name: 'No protein', price: 0}, {name: 'Chicken', price: 1500}, {name: 'Beef', price: 1200}, {name: 'Turkey', price: 2000}, {name: 'Fish', price: 1300}]};
const swallow = {label: 'Choose a swallow', choices: [{name: 'Eba', price: 0}, {name: 'Amala', price: 0}, {name: 'Semo', price: 0}, {name: 'Pounded yam', price: 500}]};
const menu = [
  {id: 'jollof-rice', name: 'Jollof Rice', description: 'Smoky party-style jollof rice', price: 3500, options: protein},
  {id: 'fried-rice', name: 'Fried Rice', description: 'Vegetable fried rice', price: 4000, options: protein},
  {id: 'native-rice', name: 'Native Rice', description: 'Local palm-oil rice', price: 4500, options: protein},
  {id: 'eba-egusi', name: 'Eba & Egusi Soup', description: 'Eba with rich egusi soup', price: 5000, options: protein},
  {id: 'pounded-yam-egusi', name: 'Pounded Yam & Egusi', description: 'Pounded yam with egusi soup', price: 6500},
  {id: 'efo-riro', name: 'Efo Riro & Swallow', description: 'Spinach stew with your choice of swallow', price: 6000, options: swallow},
  {id: 'pepper-soup', name: 'Goat Meat Pepper Soup', description: 'Spicy goat meat pepper soup', price: 5500, options: {label: 'Choose a size', choices: [{name: 'Regular', price: 0}, {name: 'Large', price: 2000}]}},
  {id: 'grilled-chicken', name: 'Grilled Chicken', description: 'One quarter grilled chicken', price: 5000, options: {label: 'Choose spice level', choices: [{name: 'Mild', price: 0}, {name: 'Hot', price: 0}]}},
  {id: 'peppered-turkey', name: 'Peppered Turkey', description: 'Peppered turkey portion', price: 4500},
  {id: 'fresh-juice', name: 'Fresh Juice', description: 'Seasonal fruit juice', price: 2000, options: {label: 'Choose a flavour', choices: [{name: 'Orange', price: 0}, {name: 'Pineapple', price: 0}, {name: 'Watermelon', price: 0}]}}
];

// ---- Storage (JSON file, atomic writes; old data is migrated on load) ----
const now = () => new Date().toISOString();
function load() {
  let s; try { s = JSON.parse(fs.readFileSync(DB, 'utf8')); } catch { s = {}; }
  s.sessions = s.sessions || {}; s.orders = s.orders || [];
  for (const [id, x] of Object.entries(s.sessions)) {
    x.id = id; x.state = x.state || 'main'; x.cart = (x.cart || []).map(r => ({id: r.id, opt: r.opt || null, qty: r.qty}));
    x.messages = (x.messages || []).map(m => ({...m, text: String(m.text).replace(/\\n/g, '\n')})); // fix literal "\n" from the old build
  }
  return s;
}
let store = load();
function save() { fs.writeFileSync(DB + '.tmp', JSON.stringify(store, null, 2), {mode: 0o600}); fs.renameSync(DB + '.tmp', DB); }

// ---- Helpers ----
const money = n => '₦' + Number(n).toLocaleString('en-NG');
const when = iso => new Date(iso).toLocaleString('en-NG', {timeZone: 'Africa/Lagos', weekday: 'short', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit'});
const code = o => o.code || o.id.slice(0, 8);
const LABEL = {pending_payment: 'Awaiting payment', paid: 'Paid', cancelled: 'Cancelled'};
const mine = s => store.orders.filter(o => o.sessionId === s.id);
const pending = s => mine(s).filter(o => o.status === 'pending_payment').pop();
const payable = s => { const p = pending(s); return p ? {code: code(p), amount: p.amount} : null; };
function lines(s) { // cart rows -> priced lines
  return s.cart.map(r => {
    const it = menu.find(m => m.id === r.id); if (!it) return null;
    const c = it.options && it.options.choices.find(c => c.name === r.opt);
    return {name: it.name + (c ? ` (${c.name})` : ''), price: it.price + (c ? c.price : 0), qty: r.qty};
  }).filter(Boolean);
}
const total = ls => ls.reduce((a, l) => a + l.price * l.qty, 0);
const itemsText = ls => ls.map(x => `• ${x.name} × ${x.qty} — ${money(x.price * x.qty)}`).join('\n');
function orderText(s) {
  const l = lines(s); if (!l.length) return 'Your current order is empty.';
  return 'Your current order:\n' + itemsText(l) + `\nTotal: ${money(total(l))}` + (s.scheduleFor ? `\nScheduled for: ${when(s.scheduleFor)}` : '');
}
function slots() { // next 8 hourly slots inside opening hours, at least 1h ahead
  const out = []; let t = Math.ceil((Date.now() + 36e5) / 36e5) * 36e5;
  while (out.length < 8) { const h = new Date(t + WAT * 36e5).getUTCHours(); if (h >= OPEN && h < CLOSE) out.push(new Date(t).toISOString()); t += 36e5; }
  return out;
}
const MAIN = 'Welcome! What would you like to do?\n\n1 — Place an order\n99 — Checkout order\n98 — Order history\n97 — Current order\n96 — Schedule order (optional)\n0 — Cancel order';
const MAINQ = [['Place order', '1'], ['Current order', '97'], ['Checkout', '99'], ['History', '98'], ['Schedule', '96'], ['Cancel', '0']];
const r = (text, quick = MAINQ) => ({text, quick});

// ---- Chat logic ----
function add(s, it, opt) {
  const row = s.cart.find(x => x.id === it.id && x.opt === opt);
  if (row) row.qty = Math.min(row.qty + 1, 20); else s.cart.push({id: it.id, opt, qty: 1});
  s.state = 'menu';
  return r(`Added ${it.name}${opt ? ` (${opt})` : ''}.\n\n${orderText(s)}\n\nSend another item number, or 99 to checkout.`, [['Checkout', '99'], ['View menu', 'menu'], ['Current order', '97']]);
}
function step(s, input) {
  const low = input.toLowerCase();
  if (['hi', 'hello', 'help', 'main'].includes(low)) { s.state = 'main'; return r(MAIN); }
  if (low === 'menu') { s.state = 'menu'; return r('Our menu — send an item number to add it:\n\n' + menu.map((m, i) => `${i + 1}. ${m.name} — ${money(m.price)}\n   ${m.description}`).join('\n') + '\n\nSend 97 to view your order or 99 to checkout.', [['Current order', '97'], ['Checkout', '99']]); }
  if (input === '97') return r(orderText(s), lines(s).length ? [['Checkout', '99'], ['View menu', 'menu'], ['Cancel', '0']] : MAINQ);
  if (input === '98') {
    const os = mine(s).reverse();
    return r(os.length ? 'Your orders:\n\n' + os.map(o => `#${code(o)} — ${LABEL[o.status]} — ${money(o.amount)}\n${o.items.map(x => `${x.name} × ${x.qty}`).join(', ')}\n${o.scheduledFor ? 'For ' + when(o.scheduledFor) : when(o.createdAt)}`).join('\n\n') : 'You have no placed orders yet.\n\nSelect 1 to place an order.');
  }
  if (input === '0') {
    s.state = 'main';
    if (s.cart.length) { s.cart = []; s.scheduleFor = null; return r('Your current order has been cancelled.\n\nSelect 1 to start a new one.'); }
    const p = pending(s);
    if (p) { p.status = 'cancelled'; return r(`Order #${code(p)} (unpaid) has been cancelled.\n\nSelect 1 to start a new one.`); }
    return r('There is no order to cancel.');
  }
  if (input === '99') {
    const l = lines(s);
    if (!l.length) return r('No order to place.\n\nSelect 1 to place a new order.', [['Place a new order', '1']]);
    const o = {id: crypto.randomUUID(), code: crypto.randomBytes(3).toString('hex').toUpperCase(), sessionId: s.id, items: l, amount: total(l), status: 'pending_payment', scheduledFor: s.scheduleFor || null, createdAt: now(), reference: null};
    store.orders.push(o); s.cart = []; s.scheduleFor = null; s.state = 'main';
    return r(`Order placed! ✅\nOrder #${o.code}\n${itemsText(l)}\nTotal: ${money(o.amount)}` + (o.scheduledFor ? `\nScheduled for: ${when(o.scheduledFor)}` : '') + '\n\nUse the Pay button below to confirm your order, or select 1 to place a new order.', [['Place a new order', '1'], ['Schedule', '96'], ['History', '98']]);
  }
  if (input === '96') {
    if (!s.cart.length && !pending(s)) return r('There is no order to schedule. Select 1 to place one first.');
    s.slots = slots(); s.state = 'slot';
    return r('When should we prepare it? (open 10am–10pm)\n\n' + s.slots.map((t, k) => `${k + 1}. ${when(t)}`).join('\n') + '\n\nOr send "now" for as soon as possible.', [...s.slots.map((t, k) => [when(t), String(k + 1)]), ['As soon as possible', 'now']]);
  }
  const n = /^\d{1,2}$/.test(input) ? +input : 0;
  if (s.state === 'main' && n === 1) return step(Object.assign(s, {state: 'menu'}), 'menu');
  if (s.state === 'menu' && n >= 1 && n <= menu.length) {
    const it = menu[n - 1];
    if (!it.options) return add(s, it, null);
    s.state = 'option'; s.pending = it.id;
    return r(`${it.name} — ${it.options.label}:\n\n` + it.options.choices.map((c, k) => `${k + 1}. ${c.name}${c.price ? ` (+${money(c.price)})` : ''}`).join('\n'), it.options.choices.map((c, k) => [c.name, String(k + 1)]));
  }
  if (s.state === 'option') {
    const it = menu.find(m => m.id === s.pending), c = it && it.options.choices[n - 1];
    if (c) return add(s, it, c.name);
    return r(`Please pick a number from the list above (1–${it.options.choices.length}).`, it.options.choices.map((c, k) => [c.name, String(k + 1)]));
  }
  if (s.state === 'slot') {
    const t = low === 'now' ? null : (s.slots || [])[n - 1];
    if (low === 'now' || t) {
      if (s.cart.length) s.scheduleFor = t; else { const p = pending(s); if (p) p.scheduledFor = t; }
      s.state = 'main';
      return r(t ? `Scheduled for ${when(t)}. ✅` : 'Okay — we will prepare it as soon as possible.');
    }
    return r(`Please pick a number from 1–${(s.slots || []).length}, or send "now".`);
  }
  return r('Sorry, I did not recognise that.\n\n' + MAIN);
}

// ---- HTTP plumbing ----
const send = (res, code_, data) => { res.writeHead(code_, {'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store'}); res.end(JSON.stringify(data)); };
function body(req) {
  return new Promise((ok, no) => { let raw = ''; req.on('data', c => { raw += c; if (raw.length > 1e5) req.destroy(); }); req.on('end', () => { try { ok(raw ? JSON.parse(raw) : {}); } catch { no(new Error('bad json')); } }); req.on('error', no); });
}
function session(req, res) {
  const m = /(?:^|;\s*)rchat_session=([a-f0-9-]{36})/.exec(req.headers.cookie || ''); let id = m && m[1];
  if (!id || !store.sessions[id]) {
    id = crypto.randomUUID(); store.sessions[id] = {id, createdAt: now(), cart: [], state: 'main', messages: []};
    res.setHeader('Set-Cookie', `rchat_session=${id}; Path=/; HttpOnly; SameSite=Lax; Max-Age=31536000` + (PUBLIC.startsWith('https') ? '; Secure' : ''));
  }
  return store.sessions[id];
}
function say(s, text, quick, type = 'bot') {
  s.messages.push({type, text, quick: quick || undefined, at: now()}); if (s.messages.length > 100) s.messages = s.messages.slice(-100);
}
async function paystack(p, payload) {
  const resp = await fetch('https://api.paystack.co' + p, {method: payload ? 'POST' : 'GET', headers: {Authorization: `Bearer ${KEY}`, 'Content-Type': 'application/json'}, body: payload ? JSON.stringify(payload) : undefined});
  const d = await resp.json(); if (!resp.ok || !d.status) throw new Error(d.message || 'Paystack request failed'); return d.data;
}
async function confirm(ref) { // verify with Paystack, then tell the owning session (idempotent)
  const o = store.orders.find(x => x.reference === ref); if (!o || o.status === 'paid') return;
  const s = store.sessions[o.sessionId]; const d = await paystack('/transaction/verify/' + encodeURIComponent(ref));
  if (d.status === 'success' && d.amount === o.amount * 100) {
    o.status = 'paid'; o.paidAt = now();
    say(s, `Payment successful! ✅ We received ${money(o.amount)} for order #${code(o)}. Thank you!` + (o.scheduledFor ? ` It will be ready for ${when(o.scheduledFor)}.` : ' We are preparing it now.'), [['Place a new order', '1'], ['History', '98']]);
  } else say(s, `Payment for order #${code(o)} was not completed (${d.status}). Tap Pay to try again.`);
  save();
}

async function api(req, res, p) {
  const s = session(req, res);
  if (req.method === 'GET' && p === '/api/state') {
    if (!s.messages.length) say(s, MAIN, MAINQ); save();
    return send(res, 200, {messages: s.messages, payable: payable(s)});
  }
  let b; try { b = await body(req); } catch { return send(res, 400, {error: 'Invalid request.'}); }
  if (req.method === 'POST' && p === '/api/message') {
    const input = String(b.message == null ? '' : b.message).replace(/\s+/g, ' ').trim();
    if (!input || input.length > 40) return send(res, 400, {error: 'Enter an option or item number (max 40 characters).'});
    say(s, input, null, 'user'); const out = step(s, input); say(s, out.text, out.quick); save();
    return send(res, 200, {reply: out, payable: payable(s)});
  }
  if (req.method === 'POST' && p === '/api/pay') {
    if (!KEY) return send(res, 503, {error: 'Payments are not configured. Add PAYSTACK_SECRET_KEY to the service .env.'});
    const o = pending(s); if (!o) return send(res, 400, {error: 'No unpaid order found. Place an order first.'});
    const email = String(b.email || '').trim().toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || email.length > 254) return send(res, 400, {error: 'Enter a valid email address.'});
    try {
      const reference = 'RCH_' + crypto.randomBytes(12).toString('hex');
      const d = await paystack('/transaction/initialize', {email, amount: o.amount * 100, reference, callback_url: (PUBLIC || `http://${req.headers.host}`) + '/payment/callback', metadata: {order_code: code(o)}});
      o.reference = reference; o.email = email; save();
      return send(res, 200, {authorization_url: d.authorization_url});
    } catch (e) { return send(res, 502, {error: 'Could not start payment: ' + e.message}); }
  }
  send(res, 404, {error: 'Not found'});
}

const TYPES = {'.html': 'text/html; charset=utf-8', '.css': 'text/css', '.js': 'application/javascript'};
http.createServer(async (req, res) => {
  const u = new URL(req.url, 'http://x'), p = u.pathname;
  try {
    if (p === '/healthz') return send(res, 200, {ok: true});
    if (p.startsWith('/api/')) return await api(req, res, p);
    if (p === '/payment/callback') { // Paystack sends the customer here; verify, then return to chat
      try { await confirm(u.searchParams.get('reference') || ''); } catch (e) { console.error('verify failed', e.message); }
      res.writeHead(302, {Location: '/'}); return res.end();
    }
    const root = path.join(__dirname, 'public'), file = path.normalize(path.join(root, p === '/' ? 'index.html' : p));
    if (!file.startsWith(root + path.sep)) { res.writeHead(403); return res.end(); }
    fs.readFile(file, (err, buf) => {
      if (err) { res.writeHead(404); return res.end('Not found'); }
      res.writeHead(200, {'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream'}); res.end(buf);
    });
  } catch (e) { console.error(e); if (!res.headersSent) send(res, 500, {error: 'Server error. Please try again.'}); }
}).listen(PORT, '0.0.0.0', () => console.log('Restaurant ChatBot on :' + PORT));
SERVER

cat > "$APP_DIR/public/index.html" <<'HTML'
<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Restaurant ChatBot</title><link rel="stylesheet" href="/style.css">
</head><body>
<main class="app">
  <header><span class="pot" aria-hidden="true">🍲</span><div><h1>Restaurant ChatBot</h1><p>Order by sending a number</p></div><span class="live">Open now</span></header>
  <section id="chat" class="chat" aria-live="polite"></section>
  <div id="pay" class="pay hidden">
    <div class="paytop"><span id="paySummary"></span></div>
    <div class="payrow"><input id="email" type="email" placeholder="Email for your receipt" autocomplete="email" aria-label="Email for your receipt"><button id="payBtn" type="button"></button></div>
    <small>Test mode — use a Paystack test card.</small>
  </div>
  <form id="composer"><input id="message" maxlength="40" placeholder="Type a number, e.g. 1" autocomplete="off" inputmode="text" aria-label="Message" required><button>Send</button></form>
</main>
<script src="/app.js"></script>
</body></html>
HTML

cat > "$APP_DIR/public/style.css" <<'CSS'
:root{--ink:#17211b;--green:#14532d;--page:#e4ebe2;--line:#d3dccf;--sun:#f2b01e;--mute:#5f6d63}
*{box-sizing:border-box}
body{margin:0;background:var(--page);color:var(--ink);font:15px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
.app{max-width:640px;height:100dvh;margin:0 auto;background:#f8faf6;display:flex;flex-direction:column}
header{display:flex;align-items:center;gap:12px;padding:14px 18px;background:var(--green);color:#fff}
header h1{margin:0;font:700 19px Georgia,"Times New Roman",serif;letter-spacing:.2px}
header p{margin:0;font-size:12px;opacity:.75}
.pot{width:40px;height:40px;border-radius:50%;background:var(--sun);display:grid;place-items:center;font-size:21px}
.live{margin-left:auto;font-size:12px;padding:3px 10px;border-radius:99px;background:#ffffff1f}
.chat{flex:1;overflow:auto;padding:18px 16px 8px}
.bubble{max-width:86%;margin:0 0 10px;padding:10px 13px;border-radius:14px;white-space:pre-wrap;overflow-wrap:anywhere}
.bot{background:#fff;border:1px solid var(--line);border-top-left-radius:3px}
.user{background:var(--green);color:#fff;margin-left:auto;border-top-right-radius:3px}
.time{font-size:10px;opacity:.55;margin-top:4px}
.quick{display:flex;flex-wrap:wrap;gap:6px;margin:-2px 0 12px}
.quick button{font:inherit;font-size:13px;padding:6px 12px;border-radius:99px;border:1.5px solid var(--green);background:#fff;color:var(--green);cursor:pointer}
.quick button:hover{background:var(--green);color:#fff}
.pay{padding:10px 16px;background:#fff7e0;border-top:1px solid #ecd68d}
.paytop{font-weight:650;margin-bottom:6px}
.payrow{display:flex;gap:8px}
.payrow input{flex:1;min-width:0}
.pay small{color:var(--mute)}
#payBtn{background:var(--sun);color:#2b2100}
input{font:inherit;padding:11px 12px;border:1px solid #b9c4b5;border-radius:10px;background:#fff}
button{font:inherit;font-weight:650;border:0;border-radius:10px;padding:11px 16px;background:var(--green);color:#fff;cursor:pointer}
button:disabled{opacity:.6;cursor:wait}
#composer{display:flex;gap:8px;padding:12px 16px;border-top:1px solid var(--line);background:#fff}
#message{flex:1;min-width:0}
:focus-visible{outline:3px solid var(--sun);outline-offset:2px}
.hidden{display:none!important}
@media(min-width:700px){body{padding:18px 0}.app{height:calc(100dvh - 36px);border-radius:16px;overflow:hidden;box-shadow:0 8px 30px #14532d22}}
CSS

cat > "$APP_DIR/public/app.js" <<'JS'
// Chat client: renders messages, quick-reply buttons and the Pay panel. All logic lives on the server.
const $ = s => document.querySelector(s);
const chat = $('#chat'), form = $('#composer'), input = $('#message'), pay = $('#pay'), payBtn = $('#payBtn'), email = $('#email');
email.value = localStorage.getItem('rc_email') || '';
const money = n => '₦' + Number(n).toLocaleString('en-NG');

async function api(url, body) {
  const r = await fetch(url, {method: body ? 'POST' : 'GET', headers: body ? {'Content-Type': 'application/json'} : {}, body: body ? JSON.stringify(body) : undefined});
  const d = await r.json().catch(() => ({})); if (!r.ok) throw new Error(d.error || 'Something went wrong. Try again.'); return d;
}
function bubble(text, type, quick, at) {
  document.querySelectorAll('.quick').forEach(q => q.remove()); // only the latest buttons stay active
  const b = document.createElement('div'); b.className = 'bubble ' + type;
  const t = document.createElement('div'); t.textContent = text;
  const m = document.createElement('div'); m.className = 'time'; m.textContent = new Date(at || Date.now()).toLocaleTimeString([], {hour: '2-digit', minute: '2-digit'});
  b.append(t, m); chat.append(b);
  if (quick && quick.length) {
    const q = document.createElement('div'); q.className = 'quick';
    quick.forEach(([label, value]) => { const x = document.createElement('button'); x.type = 'button'; x.textContent = label; x.onclick = () => send(value); q.append(x); });
    chat.append(q);
  }
  chat.scrollTop = chat.scrollHeight;
}
function setPayable(p) {
  pay.classList.toggle('hidden', !p); if (!p) return;
  $('#paySummary').textContent = `Order #${p.code} · ${money(p.amount)}`; payBtn.textContent = `Pay ${money(p.amount)}`;
}
let busy = false;
async function send(value) {
  if (busy) return; busy = true; bubble(value, 'user');
  try { const d = await api('/api/message', {message: value}); bubble(d.reply.text, 'bot', d.reply.quick); setPayable(d.payable); }
  catch (e) { bubble(e.message, 'bot'); }
  busy = false;
}
form.addEventListener('submit', e => { e.preventDefault(); const v = input.value.trim(); if (v) { input.value = ''; send(v); } });
payBtn.addEventListener('click', async () => {
  if (!email.checkValidity() || !email.value) { email.focus(); return bubble('Enter a valid email address to pay.', 'bot'); }
  localStorage.setItem('rc_email', email.value); payBtn.disabled = true; payBtn.textContent = 'Opening Paystack…';
  try { location.href = (await api('/api/pay', {email: email.value})).authorization_url; }
  catch (e) { bubble(e.message, 'bot'); payBtn.disabled = false; payBtn.textContent = 'Try again'; }
});
(async () => {
  try {
    const d = await api('/api/state'); const last = d.messages.length - 1;
    d.messages.forEach((m, i) => bubble(m.text, m.type, i === last ? m.quick : null, m.at)); setPayable(d.payable);
  } catch (e) { bubble(e.message, 'bot'); }
})();
JS

cat > "$ENV_FILE" <<ENV
PORT=$PORT
PUBLIC_URL=$URL
PAYSTACK_SECRET_KEY=$KEY
ENV
chmod 600 "$ENV_FILE"
node --check "$APP_DIR/server.js"; node --check "$APP_DIR/public/app.js"
chown -R chatbot:chatbot "$APP_DIR"

cat > "/etc/systemd/system/$SERVICE.service" <<UNIT
[Unit]
Description=Restaurant ChatBot
After=network.target

[Service]
Type=simple
User=chatbot
Group=chatbot
WorkingDirectory=$APP_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$(command -v node) $APP_DIR/server.js
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$APP_DIR/data

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload; systemctl enable "$SERVICE" >/dev/null 2>&1; systemctl restart "$SERVICE"
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then ufw allow "$PORT"/tcp >/dev/null; fi

for i in {1..15}; do curl -fsS "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && OK=1 && break; sleep 1; done
[[ "${OK:-0}" == 1 ]] || { echo "Service failed to start. Check: journalctl -u $SERVICE -n 50"; exit 1; }

echo "✅ Restaurant ChatBot is running: $URL"
[[ -n "$KEY" ]] || echo "⚠️  No Paystack key set. Re-run with PAYSTACK_SECRET_KEY=sk_test_... or edit $ENV_FILE and restart."
echo "Logs: journalctl -u $SERVICE -f   |   Rollback copy: $APP_DIR/backup/"
