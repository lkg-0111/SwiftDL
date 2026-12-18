const element = id => document.getElementById(id);
const ask = element("ask");
browser.storage.local.get({ ask: true }).then(settings => {
  ask.checked = settings.ask;
  ask.onchange = () => browser.storage.local.set({ ask: ask.checked });
});

const cdn = element("cdn"), repo = element("repo"), read = element("read"), result = element("result");
browser.storage.local.get({cdn:true}).then(settings => {
  cdn.checked = settings.cdn;
  cdn.onchange = () => browser.storage.local.set({cdn:cdn.checked});
});
browser.tabs.query({active:true,currentWindow:true}).then(([tab]) => {
  const match = /^https:\/\/github\.com\/([\w-]+\/[\w.-]+)(?:\/|$)/.exec(tab?.url || "");
  if (match && !repo.value) repo.value = match[1];
});
read.onclick = async () => {
  const match = /^(?:https:\/\/github\.com\/)?([\w-]+\/[\w.-]+)\/?$/.exec(repo.value.trim());
  if (!match) { result.textContent = browser.i18n.getMessage("ui172"); return; }
  read.disabled = true;
  result.textContent = browser.i18n.getMessage("ui173");
  try {
    const text = await browser.runtime.sendMessage({kind:"readme", repo:match[1]});
    if (!text) throw Error();
    result.textContent = text;
  } catch { result.textContent = browser.i18n.getMessage("ui174"); }
  finally { read.disabled = false; }
};

const mirror = element("mirror");
browser.storage.local.get({mirror:true, mirrorMode:""}).then(settings => {
  mirror.value = settings.mirrorMode || (settings.mirror ? "auto" : "off");
  mirror.disabled = false;
  mirror.onchange = async () => {
    mirror.disabled = true;
    try {
      await browser.storage.local.set({mirrorMode:mirror.value, mirror:mirror.value === "auto"});
    } catch {
      location.reload();
    } finally {
      mirror.disabled = false;
    }
  };
});
