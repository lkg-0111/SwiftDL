(() => {
  function choose(event) {
    if (!event.isTrusted || event.defaultPrevented || event.button !== 0 ||
        event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
    const a = event.target.closest?.("a[href]");
    if (!a || !(a instanceof HTMLAnchorElement)) return;
    const url = new URL(a.href, location.href);
    if (!["https:", "http:"].includes(url.protocol) || url.username || url.password) return;
    const release = url.hostname === "github.com" && /^\/[^/]+\/[^/]+\/releases\/(latest\/)?download\//.test(url.pathname);
    if (!release && !a.hasAttribute("download") &&
        !/\.(ipa|zip|rar|7z|tar|gz|xz|bz2|dmg|pkg|iso|apk|exe|msi|deb|bin|zst|tgz)$/i.test(url.pathname)) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    const dialog = document.createElement("dialog");
    dialog.style.cssText = "width:min(78vw,320px);border:0;border-radius:22px;padding:20px;background:Canvas;color:CanvasText;font:16px -apple-system;text-align:center;margin:auto";
    const title = document.createElement("strong");
    title.textContent = browser.i18n.getMessage("ui162");
    const file = document.createElement("p");
    file.style.cssText = "overflow-wrap:anywhere;max-height:5em;overflow:auto";
    file.textContent = url.host + " / " + url.pathname.split("/").pop();
    dialog.append(title, file);
    const button = (text, action) => {
      const b = document.createElement("button");
      b.type = "button";
      b.textContent = text;
      b.style.cssText = "width:100%;margin:4px 0;border:0;border-radius:14px;padding:13px;font:600 16px -apple-system;background:#6349e9;color:white";
      b.onclick = e => {
        if (!e.isTrusted) return;
        dialog.close();
        action();
      };
      dialog.append(b);
      return b;
    };
    button(browser.i18n.getMessage("ui163"), () => {
      location.href = "swiftdl://download?url=" + encodeURIComponent(url.href);
    });
    button(browser.i18n.getMessage("ui164"), () => a.click()).style.cssText += ";background:#8882;color:CanvasText";
    button(browser.i18n.getMessage("ui11"), () => {}).style.cssText += ";background:transparent;color:CanvasText";
    dialog.onclose = () => dialog.remove();
    document.documentElement.append(dialog);
    dialog.showModal();
  }

  browser.storage.local.get({ ask: true }).then(settings => {
    if (settings.ask) window.addEventListener("click", choose, true);
  });
})();

// Network activity only. Never estimate the percentage of a page load.
const showAcceleration = (() => {
  const active = new Set();
  let host;
  function clear() { host?.remove(); host = undefined; active.clear(); }
  window.addEventListener("pagehide", clear);
  return (key, running) => {
    if (!running) {
      active.delete(key);
      if (!active.size) clear();
      return;
    }
    active.add(key);
    if (host || !document.documentElement) return;
    host = document.createElement("div");
    host.style.cssText = "position:fixed;inset:0 0 auto;z-index:2147483647;pointer-events:none;height:4px;overflow:hidden";
    const bar = document.createElement("div");
    bar.style.cssText = "background:linear-gradient(90deg,transparent,#654ff0,#27d1d9,transparent);height:4px";
    host.attachShadow({mode:"closed"}).append(bar);
    document.documentElement.append(host);
    if (!matchMedia("(prefers-reduced-motion: reduce)").matches) {
      bar.animate([{transform:"translateX(-90%)"},{transform:"translateX(90%)"}],
                  {duration:1050, iterations:Infinity, easing:"ease-in-out"});
    }
  };
})();
browser.runtime.onMessage.addListener(message => {
  if (message.kind === "mirrorProgress") showAcceleration(message.key, message.active);
});

if (location.origin === "https://github.com") {
  const pending = new WeakMap();
  function accelerate(img) {
    if (!img.matches(".markdown-body img") || img.srcset || !img.src ||
        (img.complete && img.naturalWidth) || pending.get(img) === img.src) return;
    const original = img.src;
    const match = /^https:\/\/raw\.githubusercontent\.com\/([\w-]+\/[\w.-]+)\/(?:refs\/heads\/)?([\w.-]+\/[\w.\/-]+\.(?:png|jpg|jpeg|webp|gif))$/i.exec(original);
    if (!match || !location.pathname.toLowerCase().startsWith("/" + match[1].toLowerCase() + "/") &&
        location.pathname.toLowerCase() !== "/" + match[1].toLowerCase()) return;
    pending.set(img, original);
    setTimeout(async () => {
      if (!img.isConnected || img.src !== original || (img.complete && img.naturalWidth)) return;
      const key = Symbol();
      showAcceleration(key, true);
      const data = await browser.runtime.sendMessage({kind:"image", repo:match[1], path:match[2]})
        .catch(() => null).finally(() => showAcceleration(key, false));
      if (!data || img.src !== original || !img.isConnected || (img.complete && img.naturalWidth)) return;
      const preview = new Image();
      preview.src = data;
      try { await preview.decode(); } catch { return; }
      if (img.src !== original || (img.complete && img.naturalWidth)) return;
      img.addEventListener("error", () => { if (img.src === data) img.src = original; }, {once:true});
      img.src = data;
    }, 300);
  }
  browser.storage.local.get({cdn:true}).then(({cdn}) => {
    if (!cdn) return;
    new MutationObserver(records => {
      for (const record of records) {
        if (record.type === "attributes") accelerate(record.target);
        for (const node of record.addedNodes) {
          if (node.nodeType !== 1) continue;
          if (node.tagName === "IMG") accelerate(node);
          else node.querySelectorAll("img").forEach(accelerate);
        }
      }
    }).observe(document, {childList:true, subtree:true, attributeFilter:["src"]});
    document.querySelectorAll(".markdown-body img").forEach(accelerate);
  });
}
