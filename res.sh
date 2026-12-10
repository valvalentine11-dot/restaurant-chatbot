#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR="/opt/restaurant-chatbot"
SERVICE_NAME="restaurant-chatbot"
PORT="3005"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root: sudo bash $0"
  exit 1
fi

echo "=== Restaurant ChatBot VPS installer (Ubuntu) ==="
read -r -p "Paystack TEST secret key (sk_test_...; leave blank to configure later): " PAYSTACK_SECRET
read -r -p "Public VPS IP or hostname (used for payment callback URL): " PUBLIC_HOST
PUBLIC_HOST="${PUBLIC_HOST:-$(hostname -I | awk '{print $1}')}"
PUBLIC_HOST="${PUBLIC_HOST#http://}"
PUBLIC_HOST="${PUBLIC_HOST#https://}"
PUBLIC_HOST="${PUBLIC_HOST%/}"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl ca-certificates

if ! command -v node >/dev/null 2>&1 || ! node -e 'process.exit(Number(process.versions.node.split(".")[0] < 20))'; then
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y nodejs
fi

id chatbot >/dev/null 2>&1 || useradd --system --home "$APP_DIR" --shell /usr/sbin/nologin chatbot
mkdir -p "$APP_DIR/public" "$APP_DIR/data"
chown -R chatbot:chatbot "$APP_DIR"

cat > "$APP_DIR/server.js" <<'SERVER'
'use strict';
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const PORT = Number(process.env.PORT || 3005);
const HOST = '0.0.0.0';
const DATA_DIR = path.join(__dirname, 'data');
const DB_FILE = path.join(DATA_DIR, 'store.json');
const PAYSTACK_SECRET = process.env.PAYSTACK_SECRET_KEY || '';
const PUBLIC_URL = (process.env.PUBLIC_URL || '').replace(/\/$/, '');

const menu = [
  {id:'jollof-rice', name:'Jollof Rice', description:'Smoky party-style jollof rice', price:3500},
  {id:'fried-rice', name:'Fried Rice', description:'Vegetable fried rice', price:4000},
  {id:'native-rice', name:'Native Rice', description:'Local palm-oil rice', price:4500},
  {id:'eba-egusi', name:'Eba & Egusi Soup', description:'Eba with rich egusi soup', price:5000},
  {id:'pounded-yam-egusi', name:'Pounded Yam & Egusi', description:'Pounded yam with egusi soup', price:6500},
  {id:'efo-riro', name:'Efo Riro & Swallow', description:'Spinach stew with choice of swallow', price:6000},
  {id:'pepper-soup', name:'Goat Meat Pepper Soup', description:'Spicy goat meat pepper soup', price:5500},
  {id:'grilled-chicken', name:'Grilled Chicken', description:'One quarter grilled chicken', price:5000},
  {id:'peppered-turkey', name:'Peppered Turkey', description:'Peppered turkey portion', price:4500},
  {id:'fresh-juice', name:'Fresh Juice', description:'Seasonal fruit juice', price:2000}
];

function freshStore() {
  return {sessions:{}, orders:[]};
}
function loadStore() {
  try { return JSON.parse(fs.readFileSync(DB_FILE, 'utf8')); }
  catch { const s = freshStore(); saveStore(s); return s; }
}
function saveStore(s) {
  const tmp = DB_FILE + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(s, null, 2), {mode:0o600});
  fs.renameSync(tmp, DB_FILE);
}
let store = loadStore();

function send(res, status, data, headers={}) {
  res.writeHead(status, {'Content-Type':'application/json; charset=utf-8', 'Cache-Control':'no-store', ...headers});
  res.end(JSON.stringify(data));
}
function parseCookies(req) {
  const out = {};
  (req.headers.cookie || '').split(';').forEach(part => {
    const i = part.indexOf('=');
    if (i > -1) out[part.slice(0,i).trim()] = decodeURIComponent(part.slice(i+1).trim());
  });
  return out;
}
function getSession(req, res) {
  const cookies = parseCookies(req);
  let id = cookies.rchat_session;
  if (!id || !/^[a-f0-9-]{36}$/.test(id) || !store.sessions[id]) {
    id = crypto.randomUUID();
    store.sessions[id] = {createdAt:new Date().toISOString(), cart:[], messages:[]};
    saveStore(store);
    res.setHeader('Set-Cookie', `rchat_session=${id}; Path=/; HttpOnly; SameSite=Lax; Max-Age=31536000`);
  }
  return store.sessions[id];
}
function currentOrder(session) {
  return session.cart.map(row => ({...row, item:menu.find(m => m.id === row.id)})).filter(x => x.item);
}
function total(items) { return items.reduce((sum, row) => sum + row.item.price * row.qty, 0); }
function money(kobo) { return '₦' + Number(kobo).toLocaleString('en-NG'); }
function addMessage(session, text, type='bot') {
  session.messages.push({type, text, at:new Date().toISOString()});
  if (session.messages.length > 100) session.messages = session.messages.slice(-100);
}
function menuText() {
  return 'Here is our menu. Reply with an item number to add it to your order:\\n' +
    menu.map((m,i) => `${i+1}. ${m.name} — ${money(m.price)}\\n   ${m.description}`).join('\\n') +
    '\\n\\nYou can add multiple items by sending their numbers one at a time.';
}
function mainOptions() {
  return 'Welcome! What would you like to do?\\n\\n1 — Place an order\\n99 — Checkout order\\n98 — Order history\\n97 — Current order\\n0 — Cancel current order';
}
function orderText(session) {
  const items = currentOrder(session);
  if (!items.length) return 'Your current order is empty.';
  return 'Your current order:\\n' + items.map(x => `${x.item.name} × ${x.qty} — ${money(x.item.price*x.qty)}`).join('\\n') +
    `\\nTotal: ${money(total(items))}`;
}
function getBody(req) {
  return new Promise((resolve,reject) => {
    let raw='';
    req.on('data', c => { raw += c; if (raw.length > 1e6) req.destroy(); });
    req.on('end', () => { try { resolve(raw ? JSON.parse(raw) : {}); } catch { reject(new Error('Invalid JSON')); } });
    req.on('error', reject);
  });
}
async function paystack(pathname, payload, method='POST') {
  const response = await fetch('https://api.paystack.co' + pathname, {
    method,
    headers: {'Authorization':`Bearer ${PAYSTACK_SECRET}`, 'Content-Type':'application/json'},
    ...(method === 'POST' ? {body:JSON.stringify(payload)} : {})
  });
  const data = await response.json();
  if (!response.ok || !data.status) throw new Error(data.message || 'Paystack request failed');
  return data.data;
}
async function handleApi(req, res, pathname) {
  const session = getSession(req, res);
  if (req.method === 'GET' && pathname === '/api/bootstrap') {
    if (!session.messages.length) addMessage(session, mainOptions());
    saveStore(store);
    return send(res, 200, {messages:session.messages, menu, cart:currentOrder(session).map(x=>({id:x.id,name:x.item.name,qty:x.qty,price:x.item.price})), total:total(currentOrder(session)), mainOptions:mainOptions()});
  }
  if (req.method === 'POST' && pathname === '/api/message') {
    let body;
    try { body = await getBody(req); } catch { return send(res,400,{error:'Please send a valid request.'}); }
    const input = String(body.message ?? '').trim();
    if (!input || input.length > 80) return send(res,400,{error:'Enter a valid option or item number.'});
    addMessage(session, input, 'user');
    let reply = '';
    if (input === '1') reply = menuText();
    else if (input === '97') reply = orderText(session);
    else if (input === '98') {
      const orders = store.orders.filter(o=>o.sessionId===Object.keys(store.sessions).find(k=>store.sessions[k]===session));
      reply = orders.length ? 'Your placed orders:\\n' + orders.map(o=>`Order #${o.id.slice(0,8)} — ${o.status.toUpperCase()} — ${money(o.amount)} — ${new Date(o.createdAt).toLocaleString()}`).join('\\n') : 'You have no placed orders yet.';
    } else if (input === '0') {
      session.cart = [];
      reply = 'Your current order has been cancelled.';
    } else if (input === '99') {
      const items = currentOrder(session);
      if (!items.length) reply = 'No order to place.\\n\\n1 — Place a new order';
      else {
        const order = {id:crypto.randomUUID(), sessionId:Object.keys(store.sessions).find(k=>store.sessions[k]===session), items:items.map(x=>({id:x.id,name:x.item.name,price:x.item.price,qty:x.qty})), amount:total(items), status:'pending_payment', createdAt:new Date().toISOString(), reference:null};
        store.orders.push(order);
        session.cart = [];
        reply = `Order placed! Your order reference is ${order.id.slice(0,8)}.\\nAmount: ${money(order.amount)}\\n\\nChoose Pay Now below to pay securely, or select 1 to place a new order.`;
        session.lastOrderId = order.id;
      }
    } else if (/^[1-9][0-9]*$/.test(input) && Number(input)>=1 && Number(input)<=menu.length) {
      const item = menu[Number(input)-1];
      const existing = session.cart.find(x=>x.id===item.id);
      if (existing) existing.qty = Math.min(existing.qty+1, 20);
      else session.cart.push({id:item.id,qty:1});
      reply = `${item.name} added to your order.\\n\\n${orderText(session)}\\n\\nSend another menu number to add more, 97 to view order, or 99 to checkout.`;
    } else {
      reply = 'Sorry, I did not recognise that option.\\n\\n' + mainOptions() + '\\n\\nSelect 1 to view the menu.';
    }
    addMessage(session, reply);
    saveStore(store);
    return send(res,200,{reply, cart:currentOrder(session).map(x=>({id:x.id,name:x.item.name,qty:x.qty,price:x.item.price})), total:total(currentOrder(session)), canPay:!!session.lastOrderId && store.orders.some(o=>o.id===session.lastOrderId && o.status==='pending_payment')});
  }
  if (req.method === 'POST' && pathname === '/api/pay') {
    if (!PAYSTACK_SECRET) return send(res,503,{error:'Payments are not configured yet. Add your Paystack test secret key to the service environment.'});
    const order = store.orders.find(o=>o.id===session.lastOrderId && o.status==='pending_payment');
    if (!order) return send(res,400,{error:'No unpaid order found. Place an order first.'});
    let body;
    try { body = await getBody(req); } catch { return send(res,400,{error:'Invalid request.'}); }
    const email = String(body.email || '').trim().toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || email.length>254) return send(res,400,{error:'Enter a valid email address for the Paystack test payment.'});
    try {
      const reference = 'RCH_' + crypto.randomBytes(12).toString('hex');
      const callback_url = (PUBLIC_URL || `http://${req.headers.host}`) + '/payment/callback';
      const data = await paystack('/transaction/initialize', {email, amount:order.amount*100, reference, callback_url, metadata:{order_id:order.id, custom_fields:[{display_name:'Restaurant order',variable_name:'order_id',value:order.id}]}});
      order.reference = reference;
      order.email = email;
      saveStore(store);
      return send(res,200,{authorization_url:data.authorization_url,reference});
    } catch(e) { return send(res,502,{error:'Could not start payment: '+e.message}); }
  }
  if (req.method === 'GET' && pathname === '/api/payment-status') {
    const reference = new URL(req.url,'http://localhost').searchParams.get('reference');
    if (!reference || !PAYSTACK_SECRET) return send(res,400,{error:'Missing payment reference or payment is not configured.'});
    try {
      const data = await paystack('/transaction/verify/'+encodeURIComponent(reference),null,'GET');
      const order = store.orders.find(o=>o.reference===reference);
      if (!order) return send(res,404,{error:'Order not found.'});
      if (data.status === 'success' && data.amount === order.amount*100) {
        order.status='paid'; order.paidAt=new Date().toISOString(); saveStore(store);
        addMessage(session,`Payment successful! We have received ${money(order.amount)} for order ${order.id.slice(0,8)}. Thank you.`);
        saveStore(store);
        return send(res,200,{success:true,message:'Payment successful! Your order has been paid.'});
      }
      return send(res,200,{success:false,message:'Payment is not yet confirmed. If you were charged, please contact the restaurant with reference '+reference+'.'});
    } catch(e) { return send(res,502,{error:'Could not verify payment: '+e.message}); }
  }
  return send(res,404,{error:'Not found'});
}

const server = http.createServer(async (req,res) => {
  const pathname = new URL(req.url,'http://localhost').pathname;
  if (pathname.startsWith('/api/')) {
    try { await handleApi(req,res,pathname); }
    catch(e) { console.error(e); if (!res.headersSent) send(res,500,{error:'Server error. Please try again.'}); }
    return;
  }
  if (pathname === '/payment/callback') {
    const reference = new URL(req.url,'http://localhost').searchParams.get('reference') || '';
    res.writeHead(302,{Location:'/?payment_reference='+encodeURIComponent(reference)}); return res.end();
  }
  const requested = pathname === '/' ? '/index.html' : pathname;
  const file = path.normalize(path.join(__dirname,'public',requested));
  if (!file.startsWith(path.join(__dirname,'public'))) { res.writeHead(403); return res.end(); }
  fs.readFile(file,(err,buf)=>{
    if (err) {res.writeHead(404);return res.end('Not found');}
    const ext=path.extname(file);
    const types={'.html':'text/html; charset=utf-8','.css':'text/css','.js':'application/javascript'};
    res.writeHead(200,{'Content-Type':types[ext]||'application/octet-stream'});res.end(buf);
  });
});
server.listen(PORT,HOST,()=>console.log(`Restaurant ChatBot listening on ${HOST}:${PORT}`));
SERVER

cat > "$APP_DIR/public/index.html" <<'HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Restaurant ChatBot</title><link rel="stylesheet" href="/style.css">
</head>
<body>
<main class="app">
  <header><div class="logo">🍲</div><div><h1>Restaurant ChatBot</h1><p>Order your favourite meals</p></div><span class="online">● Online</span></header>
  <section id="chat" class="chat" aria-live="polite"></section>
  <div id="payment" class="payment hidden">
    <label for="email">Email for Paystack receipt</label>
    <input id="email" type="email" placeholder="you@example.com" autocomplete="email">
    <button id="payButton">Pay securely with Paystack</button>
    <small>Test mode: use your Paystack test card details.</small>
  </div>
  <form id="composer"><input id="message" maxlength="80" placeholder="Type an option or item number…" autocomplete="off" required><button>Send</button></form>
  <footer>Session is saved on this device. No account required.</footer>
</main>
<script src="/app.js"></script>
</body></html>
HTML

cat > "$APP_DIR/public/style.css" <<'CSS'
*{box-sizing:border-box}body{margin:0;background:#f2f4f7;font-family:Inter,system-ui,-apple-system,Segoe UI,sans-serif;color:#182230}.app{max-width:720px;height:100dvh;margin:auto;background:#fff;display:flex;flex-direction:column;box-shadow:0 0 30px #15223812}header{display:flex;align-items:center;gap:12px;padding:18px 20px;border-bottom:1px solid #e6eaf0}header h1{font-size:18px;margin:0}header p{font-size:12px;color:#667085;margin:4px 0 0}.logo{width:42px;height:42px;border-radius:14px;background:#fff3e8;display:grid;place-items:center;font-size:23px}.online{margin-left:auto;color:#16834a;font-size:12px}.chat{padding:20px;flex:1;overflow:auto;background:linear-gradient(#fafbfc,#fff)}.bubble{max-width:88%;padding:12px 14px;margin:0 0 12px;border-radius:15px;white-space:pre-wrap;line-height:1.5;font-size:14px}.bot{background:#f0f2f5;border-top-left-radius:4px}.user{background:#176b45;color:#fff;margin-left:auto;border-top-right-radius:4px}.time{font-size:10px;opacity:.6;margin-top:6px}.payment{padding:14px 20px;border-top:1px solid #e6eaf0;display:grid;gap:8px}.payment label{font-size:12px;font-weight:600}.payment input,#message{border:1px solid #d0d5dd;border-radius:10px;padding:12px;font:inherit;min-width:0}.payment button,#composer button{border:0;background:#176b45;color:#fff;border-radius:10px;padding:12px 16px;font-weight:650;cursor:pointer}.payment small{color:#667085}.hidden{display:none!important}#composer{display:flex;gap:10px;padding:14px 20px;border-top:1px solid #e6eaf0}#message{flex:1}footer{text-align:center;color:#98a2b3;font-size:11px;padding:0 10px 12px}@media(min-width:720px){body{padding:20px 0}.app{height:calc(100dvh - 40px);border-radius:18px;overflow:hidden}}
CSS

cat > "$APP_DIR/public/app.js" <<'JS'
const chat=document.querySelector('#chat'),form=document.querySelector('#composer'),input=document.querySelector('#message');
const payment=document.querySelector('#payment'),payButton=document.querySelector('#payButton');
function bubble(text,type='bot'){const el=document.createElement('div');el.className='bubble '+type;const content=document.createElement('div');content.textContent=text;el.append(content);const time=document.createElement('div');time.className='time';time.textContent=new Date().toLocaleTimeString([],{hour:'2-digit',minute:'2-digit'});el.append(time);chat.append(el);chat.scrollTop=chat.scrollHeight;}
async function request(url,body){const r=await fetch(url,{method:body?'POST':'GET',headers:body?{'Content-Type':'application/json'}:{},body:body?JSON.stringify(body):undefined});const data=await r.json();if(!r.ok)throw new Error(data.error||'Request failed');return data;}
async function bootstrap(){try{const d=await request('/api/bootstrap');d.messages.forEach(m=>bubble(m.text,m.type));}catch(e){bubble(e.message);}}
form.addEventListener('submit',async e=>{e.preventDefault();const value=input.value.trim();if(!value)return;input.value='';bubble(value,'user');payment.classList.add('hidden');try{const d=await request('/api/message',{message:value});bubble(d.reply);if(d.canPay)payment.classList.remove('hidden');}catch(err){bubble(err.message);}});
payButton.addEventListener('click',async()=>{const email=document.querySelector('#email').value.trim();if(!email){bubble('Please enter your email address before paying.');return;}payButton.disabled=true;payButton.textContent='Connecting to Paystack…';try{const d=await request('/api/pay',{email});location.href=d.authorization_url;}catch(e){bubble(e.message);payButton.disabled=false;payButton.textContent='Pay securely with Paystack';}});
(async()=>{await bootstrap();const ref=new URLSearchParams(location.search).get('payment_reference');if(ref){try{const d=await request('/api/payment-status?reference='+encodeURIComponent(ref));bubble(d.message);history.replaceState({},'', '/');}catch(e){bubble(e.message);}}})();
JS

cat > "$APP_DIR/.env" <<ENV
PORT=3005
PUBLIC_URL=http://${PUBLIC_HOST}:3005
PAYSTACK_SECRET_KEY=${PAYSTACK_SECRET}
ENV
chmod 600 "$APP_DIR/.env"
chown -R chatbot:chatbot "$APP_DIR"

cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<UNIT
[Unit]
Description=Restaurant ChatBot
After=network.target

[Service]
Type=simple
User=chatbot
Group=chatbot
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=/usr/bin/node ${APP_DIR}/server.js
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=${APP_DIR}/data

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now "$SERVICE_NAME"

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow ${PORT}/tcp
fi

echo
echo "===================================================="
echo "Restaurant ChatBot installed and running."
echo "Open: http://${PUBLIC_HOST}:${PORT}"
echo "App directory: ${APP_DIR}"
echo "Service: ${SERVICE_NAME}"
echo
echo "Useful commands:"
echo "  sudo systemctl status ${SERVICE_NAME}"
echo "  sudo journalctl -u ${SERVICE_NAME} -f"
echo "  sudo nano ${APP_DIR}/.env"
echo "  sudo systemctl restart ${SERVICE_NAME}"
echo
echo "IMPORTANT: Configure Paystack with your TEST secret key in ${APP_DIR}/.env."
echo "Set PUBLIC_URL to http://${PUBLIC_HOST}:${PORT}, then restart the service."
echo "Never use a live secret key in a test/demo submission."
echo "===================================================="
