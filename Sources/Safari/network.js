// Keep external requests anonymous and restricted to public repository data.
async function get(url, accept, timeout = 5000, signal) {
  const controller = new AbortController();
  const cancel = () => controller.abort();
  if (signal?.aborted) throw Error();
  signal?.addEventListener("abort", cancel, {once:true});
  const timer = setTimeout(() => controller.abort(), timeout);
  try {
    const response = await fetch(url, { credentials: "omit", referrerPolicy: "no-referrer",
      redirect: "error", headers: { Accept: accept }, signal: controller.signal });
    if (!response.ok || Number(response.headers.get("Content-Length")) > 2500000) throw Error();
    const blob = await response.blob();
    if (!blob.size || blob.size > 2500000) throw Error();
    return blob;
  } finally { clearTimeout(timer); signal?.removeEventListener("abort", cancel); }
}

const verified = new Map();
async function publicRepo(repo) {
  const cached = verified.get(repo);
  if (cached && cached.until > Date.now()) return cached.check;
  const check = get("https://api.github.com/repos/" + repo, "application/json")
    .then(blob => blob.text()).then(JSON.parse)
    .then(info => {
      if (info.private !== false || info.full_name.toLowerCase() !== repo.toLowerCase()) throw Error();
      return info.default_branch;
    });
  if (verified.size > 64) verified.clear();
  verified.set(repo, { check, until: Date.now() + 60000 });
  try { return await check; }
  catch (error) {
    if (verified.get(repo)?.check === check) verified.delete(repo);
    throw error;
  }
}

async function load(request, sender) {
  if (request.kind === "confirmedMirror") {
    const target = publicPath(request.url);
    const expected = browser.runtime.getURL("reader.html") + "#ask=" + encodeURIComponent(request.url);
    if (!target || sender.url?.split("#")[0] !== browser.runtime.getURL("reader.html") ||
        sender.tab?.id == null || (await browser.tabs.get(sender.tab.id)).url !== expected) return null;
    await publicRepo(target.repo);
    if (await mirrorMode() === "off") return null;
    return {html:await mirrorHTML(target), url:request.url, repo:target.repo};
  }
  if (request.kind === "preview") {
    const page = previews.get(request.key);
    if (!page || page.tabId !== sender.tab?.id || !sender.url?.startsWith(browser.runtime.getURL("reader.html"))) return null;
    previews.delete(request.key);
    return page;
  }
  const repo = request.repo;
  if (typeof repo !== "string" || !/^[\w-]+\/[\w.-]+$/.test(repo) || /\/\.{1,2}$/.test(repo)) return null;
  const api = "https://api.github.com/repos/" + repo;
  const cdn = "https://cdn.jsdelivr.net/gh/" + repo + "@";
  if (request.kind === "readme") {
    const direct = get(api + "/readme", "application/vnd.github.raw+json").then(blob => blob.text());
    const alternate = publicRepo(repo).then(async branch => {
      if (!/^[\w.-]+$/.test(branch)) throw Error();
      const file = await get(cdn + branch + "/README.md", "text/plain");
      return file.text();
    });
    return Promise.any([direct, alternate]);
  }
  if (request.kind !== "image" || !sender.url?.startsWith("https://github.com/")) return null;
  const path = request.path;
  if (typeof path !== "string" || !/^[\w.-]+\/[\w.\/-]+\.(png|jpg|jpeg|webp|gif)$/i.test(path) ||
      path.split("/").some(part => !part || part === "." || part === "..")) return null;
  await publicRepo(repo);
  const image = await get(cdn + path, "image/*", 3500);
  if (!/^image\/(png|jpeg|gif|webp)$/.test(image.type)) return null;
  return new Promise(resolve => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.onerror = () => resolve(null);
    reader.readAsDataURL(image);
  });
}
browser.runtime.onMessage.addListener((request, sender) => load(request, sender).catch(() => null));

// Race only pending top-level navigations. Never replace a committed page.
const pendingPages = new Map();
const previews = new Map();
function publicPath(raw) {
  if (!/^https:\/\/github\.com\/[A-Za-z0-9_.\/-]+$/.test(raw)) return null;
  const path = new URL(raw).pathname;
  if (/^\/(settings|login|logout|sessions|account|notifications|orgs|users|marketplace|search|features|security|apps|organizations|topics|collections|explore|sponsors|codespaces|dashboard|auth|join|signup|new|password_reset|enterprise|site|about|contact|support|pricing|events|trending|pulls|issues|actions|copilot|gist|business|customer-stories|resources|solutions|readme|partners|education|team|stars|watching|repositories|discussions|billing|oauth|invitations|emails|devices|mobile|verified-device|two-factor|recover|codes|codesearch|access|admin|policies|notifications|internal|api|assets)\//i.test(path)) return null;
  const match = /^\/([\w-]+\/[\w.-]+)(?:\/(?:issues(?:\/\d+)?|pulls|pull\/\d+|releases(?:\/tag\/[\w.-]+)?|tags|(?:blob|tree)\/[\w.\/-]+))?\/?$/.exec(path);
  if (!match || path.includes("//") || /\/(?:\.|\.\.)(?:\/|$)/.test(raw)) return null;
  return {path, repo:match[1]};
}

async function mirrorMode() {
  const settings = await browser.storage.local.get({mirror:true, mirrorMode:""});
  return settings.mirrorMode || (settings.mirror ? "auto" : "off");
}

async function mirrorHTML(target, signal) {
  const page = await get("https://githubfast.com" + target.path, "text/html", 6500, signal);
  if (!page.type.startsWith("text/html")) throw Error();
  const html = await page.text();
  const repo = html.match(/<meta name="octolytics-dimension-repository_nwo" content="([^"]+)"/i)?.[1];
  if (repo?.toLowerCase() !== target.repo.toLowerCase()) throw Error();
  return html;
}

async function racePage(event, token) {
  const {tabId, url} = event;
  const target = publicPath(url);
  const current = () => pendingPages.get(tabId) === token;
  if (!target) return;
  const mode = await mirrorMode();
  if (mode !== "auto" && mode !== "ask") return;
  // Leave fast navigations alone. Overlap the public check with the remaining grace period.
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  await wait(160);
  if (!current()) return;
  await Promise.all([publicRepo(target.repo), wait(mode === "ask" ? 790 : 200)]);
  if (!current()) return;
  if (await mirrorMode() !== mode || !current()) return;
  if (mode === "ask") {
    const tab = await browser.tabs.get(tabId);
    if (!current() || tab.status !== "loading" || (tab.pendingUrl && tab.pendingUrl !== url)) return;
    await browser.tabs.update(tabId, {url:browser.runtime.getURL("reader.html") + "#ask=" + encodeURIComponent(url)});
    return;
  }
  const signalPage = active => {
    browser.tabs.sendMessage?.(tabId, {kind:"mirrorProgress", active, key:token.key}).catch(() => {});
  };
  signalPage(true);
  let html;
  try { html = await mirrorHTML(target, token.signal); }
  finally { signalPage(false); }
  if (!current() || await mirrorMode() !== "auto") return;
  const repo = target.repo;
  const key = crypto.randomUUID();
  const tab = await browser.tabs.get(tabId);
  if (!current() || tab.status !== "loading" || (tab.pendingUrl && tab.pendingUrl !== url)) return;
  previews.set(key, {html, url, repo, tabId});
  setTimeout(() => previews.delete(key), 30000);
  await browser.tabs.update(tabId, {url:browser.runtime.getURL("reader.html") + "#" + key});
}

if (browser.webNavigation) {
  browser.webNavigation.onBeforeNavigate.addListener(event => {
    if (event.frameId !== 0) return;
    pendingPages.get(event.tabId)?.abort();
    const token = new AbortController();
    token.key = crypto.randomUUID();
    pendingPages.set(event.tabId, token);
    racePage(event, token).catch(() => {}).finally(() => {
      if (pendingPages.get(event.tabId) === token) pendingPages.delete(event.tabId);
    });
  });
  const cancel = tabId => {
    pendingPages.get(tabId)?.abort();
    pendingPages.delete(tabId);
  };
  const stop = event => { if (event.frameId === 0) cancel(event.tabId); };
  browser.webNavigation.onCommitted.addListener(stop);
  browser.webNavigation.onErrorOccurred.addListener(stop);
  browser.tabs.onRemoved.addListener(cancel);
}
