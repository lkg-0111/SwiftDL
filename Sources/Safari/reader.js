// Only reconstruct text, basic formatting and same-repository GitHub links.
const main = document.querySelector("main");
const tags = new Set("p pre code h1 h2 h3 h4 h5 h6 ul ol li table tbody tr td th strong br blockquote div article".split(" "));
function copy(node, dest, page) {
  if (node.nodeType === 3) { dest.append(node.textContent); return; }
  if (node.nodeType !== 1 || node.matches("script,style,svg,form,button,template,iframe,noscript,[hidden],dialog,nav")) return;
  let child = dest;
  if (tags.has(node.localName)) child = document.createElement(node.localName);
  if (node.localName === "a" && node.hasAttribute("href")) {
    try {
      const link = new URL(node.getAttribute("href"), page.url);
      if (["https://githubfast.com","https://github.com"].includes(link.origin) &&
          link.pathname.toLowerCase().startsWith("/" + page.repo.toLowerCase() + "/") &&
          /^\/(blob|tree|issues|pull|releases|tags)(\/|$)/.test(link.pathname.slice(page.repo.length + 1))) {
        child = document.createElement("a");
        child.href = "https://github.com" + link.pathname;
        child.rel = "noreferrer";
      }
    } catch {}
  }
  if (child !== dest) dest.append(child);
  for (const part of node.childNodes) copy(part, child, page);
}
async function show() {
  let page;
  if (location.hash.startsWith("#ask=")) {
    const url = decodeURIComponent(location.hash.slice(5));
    if (!url.startsWith("https://github.com/")) throw Error();
    const direct = url + "#swiftdl-direct";
    document.querySelector("#original").href = direct;
    document.querySelector("#path").textContent = new URL(url).pathname;
    const dialog = document.querySelector("#confirm");
    const answer = new Promise(resolve => dialog.onclose = () => resolve(dialog.returnValue));
    dialog.showModal();
    if (await answer !== "yes") {
      location.replace(direct);
      return;
    }
    main.setAttribute("aria-busy","true");
    page = await browser.runtime.sendMessage({kind:"confirmedMirror", url});
  } else {
    main.setAttribute("aria-busy","true");
    page = await browser.runtime.sendMessage({kind:"preview", key:location.hash.slice(1)});
  }
  if (!page) throw Error();
  const original = document.querySelector("#original");
  original.href = page.url + "#swiftdl-direct";
  original.rel = "noreferrer";
  const template = document.createElement("template");
  template.innerHTML = page.html;
  const root = template.content;
  document.title = browser.i18n.getMessage("ui175") + page.repo;
  main.replaceChildren();
  const heading = document.createElement("h2");
  heading.textContent = root.querySelector("title")?.textContent || page.repo;
  main.append(heading);
  const body = document.createElement("section");
  if (page.url.includes("/blob/")) {
    for (const script of root.querySelectorAll('script[type="application/json"]')) {
      try {
        const lines = JSON.parse(script.textContent).payload?.blob?.rawLines;
        if (Array.isArray(lines)) {
          const pre = document.createElement("pre");
          pre.textContent = lines.join("\n");
          body.append(pre);
          break;
        }
      } catch {}
    }
  }
  if (!body.hasChildNodes()) copy(root.querySelector("main") || root.querySelector("article"), body, page);
  if (!body.textContent.trim()) throw Error();
  main.append(body);
}
show().finally(() => main.removeAttribute("aria-busy")).catch(() => { main.textContent = browser.i18n.getMessage("ui176"); });
