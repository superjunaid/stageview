/// The phone remote UI, served at `/`. Polls state once a second.
enum RemotePage {
    static let html = #"""
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<title>StageView Remote</title>
<style>
:root { color-scheme: dark }
* { box-sizing: border-box; -webkit-tap-highlight-color: transparent }
body { margin: 0; font: 16px -apple-system, system-ui, sans-serif; background: #111; color: #eee;
       padding: 12px 12px calc(12px + env(safe-area-inset-bottom)) }
header { display: flex; align-items: center; gap: 8px; margin-bottom: 12px }
#now { flex: 1; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis }
.badge { font-size: 11px; font-weight: 700; padding: 2px 7px; border-radius: 99px; background: #444 }
.badge.live { background: #d22 }
button { font: inherit; border: 0; border-radius: 12px; padding: 14px 8px; background: #2a2a2a;
         color: #eee; font-weight: 600 }
button:active { background: #3a3a3a }
button:disabled { opacity: .4 }
button.on { background: #d22; color: #fff }
.row { display: grid; gap: 8px; margin-bottom: 8px }
.c2 { grid-template-columns: 1fr 1fr }
.c3 { grid-template-columns: repeat(3, 1fr) }
.big button { padding: 24px 8px; font-size: 20px }
section { background: #1a1a1a; border-radius: 14px; padding: 10px; margin: 14px 0 }
h2 { font-size: 13px; text-transform: uppercase; letter-spacing: .06em; color: #888; margin: 2px 4px 10px }
input, select { width: 100%; font: inherit; padding: 11px; border-radius: 10px; border: 1px solid #333;
                background: #222; color: #eee; margin-bottom: 8px }
#grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(140px, 1fr)); gap: 8px }
.item { background: #222; border-radius: 10px; overflow: hidden; padding: 0; text-align: left;
        border: 2px solid transparent }
.item.live { border-color: #d22 }
.item img { display: block; width: 100%; aspect-ratio: 16/9; object-fit: contain; background: #000 }
.item span { display: block; padding: 6px 8px; font-size: 13px; font-weight: 500; white-space: nowrap;
             overflow: hidden; text-overflow: ellipsis }
#err { display: none; color: #f88; text-align: center; margin: 8px }
</style>
</head>
<body>
<header><span id="badge" class="badge">…</span><span id="now">Connecting…</span></header>
<div id="err">Can't reach StageView. Is it open, with this phone on the same Wi-Fi?</div>

<section id="deck" style="display:none">
  <h2 id="deckTitle">Slides</h2>
  <div class="row c2 big">
    <button data-a="slide-prev">◀ Slide</button>
    <button data-a="slide-next">Slide ▶</button>
  </div>
</section>

<section id="script" style="display:none">
  <h2 id="scriptTitle">Script</h2>
  <div class="row c3">
    <button data-a="script-prev">◀ Script</button>
    <button id="rehearse" data-a="prompter">Rehearse</button>
    <button data-a="script-next">Script ▶</button>
  </div>
</section>

<div class="row c2 big">
  <button data-a="prev">◀ Background</button>
  <button data-a="next">Background ▶</button>
</div>
<div class="row c3">
  <button id="play" data-a="play">Play</button>
  <button data-a="restart">Restart</button>
  <button id="black" data-a="blackout">Blackout</button>
</div>
<div class="row c2">
  <button data-a="clear">Clear</button>
  <button id="rec" data-a="record">● Record</button>
</div>
<div class="row" id="pauseRow" style="display:none"><button id="pause" data-a="record-pause">❚❚ Pause recording</button></div>
<div class="row"><button data-a="best">★ Best take (last recording)</button></div>

<section>
  <h2>Lower third</h2>
  <input id="title" placeholder="Title">
  <input id="subtitle" placeholder="Subtitle (optional)">
  <select id="target">
    <option value="camera">On the camera</option>
    <option value="backdrop">On the backdrop</option>
  </select>
  <select id="style">
    <option value="lowerThird">Lower third</option>
    <option value="centered">Centered</option>
  </select>
  <div class="row c2">
    <button id="textShow">Show</button>
    <button id="textHide">Hide</button>
  </div>
</section>
<div class="row" id="webRow" style="display:none"><button id="web" data-a="overlays">Web overlays</button></div>

<section>
  <h2>Backgrounds</h2>
  <div id="grid"></div>
</section>

<script>
const key = new URLSearchParams(location.search).get('k') || '';
const $ = id => document.getElementById(id);
let state = null, itemsSignature = '';

async function api(path, body) {
  const options = { headers: { 'X-Token': key } };
  if (body) {
    options.method = 'POST';
    options.headers['Content-Type'] = 'application/json';
    options.body = JSON.stringify(body);
  }
  const response = await fetch(path, options);
  if (!response.ok) throw new Error(response.status);
  return response.json();
}

function thumbnail(item) {
  const img = document.createElement('img');
  const src = `/thumb/${item.id}?k=${encodeURIComponent(key)}`;
  let retried = false;
  img.onerror = () => { if (!retried) { retried = true; setTimeout(() => img.src = src + '&r=1', 2000); } };
  img.src = src;
  return img;
}

function render(s) {
  state = s;
  $('err').style.display = 'none';
  const live = s.items.find(i => i.id === s.live);
  $('now').textContent = s.blackout ? 'Blacked out' : (live ? live.name : 'Nothing live');
  $('badge').textContent = s.blackout ? 'BLACK' : (live ? 'LIVE' : 'IDLE');
  $('badge').className = 'badge' + (live && !s.blackout ? ' live' : '');
  $('play').textContent = s.isPlaying ? 'Pause' : 'Play';
  $('play').disabled = !s.isVideo;
  $('black').classList.toggle('on', s.blackout);
  $('rec').classList.toggle('on', s.recording);
  $('rec').textContent = s.recording ? '■ Stop recording' : '● Record';
  $('pauseRow').style.display = s.recording ? '' : 'none';
  $('pause').classList.toggle('on', !!s.paused);
  $('pause').textContent = s.paused ? '● Resume recording' : '❚❚ Pause recording';
  $('textShow').classList.toggle('on', s.overlay.visible);
  const web = s.webOverlays || { on: false, items: [] };
  $('webRow').style.display = web.items.length ? '' : 'none';
  $('web').classList.toggle('on', web.on && web.items.some(i => i.enabled));
  $('web').textContent = web.on ? 'Web overlays: showing' : 'Web overlays: hidden';
  $('deck').style.display = s.deck ? 'block' : 'none';
  if (s.deck) $('deckTitle').textContent = `${s.deck.title} · slide ${s.deck.slide} of ${s.deck.count}`;
  // The script's controls while one is open; the backdrop's only when there are backgrounds.
  $('script').style.display = s.script ? 'block' : 'none';
  if (s.script) {
    $('scriptTitle').textContent = s.script.title;
    $('rehearse').textContent = s.script.running ? 'Pause' : 'Rehearse';
    $('rehearse').classList.toggle('on', s.script.running);
  }
  const hasBackgrounds = s.items.length > 0;
  for (const action of ['next', 'play', 'clear']) {
    const row = document.querySelector(`[data-a="${action}"]`).parentElement;
    if (action === 'clear') {
      document.querySelector('[data-a="clear"]').style.display = hasBackgrounds ? '' : 'none';
      row.style.gridTemplateColumns = hasBackgrounds ? '' : '1fr';
    } else {
      row.style.display = hasBackgrounds ? '' : 'none';
    }
  }
  $('grid').parentElement.style.display = hasBackgrounds ? '' : 'none';
  for (const field of ['title', 'subtitle', 'style', 'target']) {
    if (document.activeElement !== $(field)) $(field).value = s.overlay[field];
  }

  const signature = s.items.map(i => i.id + i.name).join();
  if (signature !== itemsSignature) {
    itemsSignature = signature;
    $('grid').replaceChildren(...s.items.map(item => {
      const button = document.createElement('button');
      button.className = 'item';
      button.dataset.id = item.id;
      const label = document.createElement('span');
      label.textContent = (item.kind === 'video' ? '🎬 ' : '') + item.name;
      button.append(thumbnail(item), label);
      button.onclick = () => send({ action: 'live', id: item.id });
      return button;
    }));
  }
  for (const button of $('grid').children) button.classList.toggle('live', button.dataset.id === s.live);
}

const failed = () => $('err').style.display = 'block';
const send = command => api('/api/command', command).then(render, failed);
const poll = () => api('/api/state').then(render, failed);
const sendOverlay = visible => send({
  action: 'overlay', title: $('title').value, subtitle: $('subtitle').value, style: $('style').value,
  target: $('target').value, visible
});

document.querySelectorAll('[data-a]').forEach(b => b.onclick = () => send({ action: b.dataset.a }));
$('textShow').onclick = () => sendOverlay(true);
$('textHide').onclick = () => sendOverlay(false);
$('style').onchange = () => sendOverlay(state ? state.overlay.visible : false);
$('target').onchange = () => sendOverlay(state ? state.overlay.visible : false);
poll();
setInterval(poll, 1000);
</script>
</body>
</html>
"""#
}
