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
