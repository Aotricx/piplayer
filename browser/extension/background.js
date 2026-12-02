// PiPlayer orb button: relays "show the orb" to the native messaging host, which runs
// `piplayer-orb-overlay show` on the Pi. Used by the toolbar icon and by the page button.
const HOST = 'com.piplayer.orb';

function showOrb() {
  return new Promise((resolve) => {
    chrome.runtime.sendNativeMessage(HOST, { cmd: 'show' }, (reply) => {
      const err = chrome.runtime.lastError;
      if (err) resolve({ ok: false, error: err.message });
      else resolve(reply && reply.ok ? { ok: true } : { ok: false, error: (reply && reply.error) || 'no reply' });
    });
  });
}

chrome.action.onClicked.addListener(() => { showOrb(); });

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || msg.cmd !== 'show-orb' || sender.id !== chrome.runtime.id) return false;
  showOrb().then(sendResponse);
  return true; // async response
});

// The start page can finish loading before the browser has registered this extension (a fast or cached
// page right at launch); declared content scripts only reach pages loaded afterwards. So on every
// service-worker start also put the button into the tabs that are already open. content.js ignores a
// second injection.
async function injectIntoOpenTabs() {
  try {
    const tabs = await chrome.tabs.query({ url: ['http://*/*', 'https://*/*'] });
    for (const t of tabs) {
      chrome.scripting.executeScript({ target: { tabId: t.id }, files: ['content.js'] }).catch(() => {});
    }
  } catch (e) { /* no tabs permission needed for url filter with host permissions; ignore */ }
}
injectIntoOpenTabs();
