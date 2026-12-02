// PiPlayer orb button: a small floating "Orb" button, bottom-right of the page.
// Placement (YouTube Music): the player bar runs along the bottom (72 px) and the cast / avatar
// icons sit top-right, the left has the sidebar. Bottom-right, just above the player bar and clear of
// the scrollbar, is the one corner with no control of its own. It is dimmed until hovered, hidden
// while any element is fullscreen (video), and a page scroll never moves it (position: fixed).
(() => {
  if (window.top !== window || document.getElementById('piplayer-orb-button')) return;

  const onMusic = location.hostname === 'music.youtube.com';
  const bottom = onMusic ? 88 : 16;   // px: above YouTube Music's player bar

  const host = document.createElement('div');
  host.id = 'piplayer-orb-button';
  host.style.cssText = 'all: initial; position: fixed; z-index: 2147483647; right: 22px; bottom: ' + bottom + 'px;';
  const root = host.attachShadow({ mode: 'open' });
  root.innerHTML = `
    <style>
      button { all: initial; box-sizing: border-box; display: flex; align-items: center; gap: 6px; height: 28px;
        padding: 0 11px 0 8px; border-radius: 14px; cursor: pointer; font: 600 12px/1 system-ui, sans-serif;
        color: #e8ecff; background: rgba(24, 26, 46, .72); border: 1px solid rgba(150, 165, 255, .35);
        opacity: .5; transition: opacity .15s, background .15s; user-select: none; }
      button:hover, button:focus-visible { opacity: 1; background: rgba(40, 44, 84, .92); }
      button.err { border-color: #ff7a7a; opacity: 1; }
      svg { width: 16px; height: 16px; flex: none; }
    </style>
    <button type="button" title="Show the orb (music keeps playing)" aria-label="Show the orb">
      <svg viewBox="0 0 16 16" aria-hidden="true"><defs><radialGradient id="g" cx="35%" cy="30%" r="75%">
        <stop offset="0" stop-color="#fff"/><stop offset=".35" stop-color="#8fa3ff"/><stop offset="1" stop-color="#5a2fa8"/>
      </radialGradient></defs><circle cx="8" cy="8" r="7" fill="url(#g)"/></svg>
      <span>Orb</span>
    </button>`;
  const btn = root.querySelector('button');

  btn.addEventListener('click', (e) => {
    e.preventDefault(); e.stopPropagation();
    btn.classList.remove('err');
    try {
      chrome.runtime.sendMessage({ cmd: 'show-orb' }, (r) => {
        if (chrome.runtime.lastError || !r || !r.ok) {
          btn.classList.add('err');
          btn.title = 'Orb unavailable: ' + ((r && r.error) || (chrome.runtime.lastError && chrome.runtime.lastError.message) || 'unknown');
        }
      });
    } catch (err) { btn.classList.add('err'); btn.title = 'Orb unavailable (reload the page)'; }
  });

  const sync = () => { host.style.display = document.fullscreenElement ? 'none' : ''; };
  document.addEventListener('fullscreenchange', sync);
  sync();
  (document.documentElement || document.body).appendChild(host);
})();
