(() => {
  const root = document.documentElement;
  root.lang = browser.i18n.getUILanguage();
  root.dir = /^(ar|he|fa|ur)(-|$)/i.test(root.lang) ? "rtl" : "ltr";
  const translate = text => text.replace(/__MSG_(ui\d+)__/g, (_, key) => browser.i18n.getMessage(key));
  const nodes = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  while (nodes.nextNode()) {
    const node = nodes.currentNode;
    if (node.data.includes("__MSG_")) node.data = translate(node.data);
  }
  for (const element of document.querySelectorAll("[aria-label], [placeholder]")) {
    for (const name of ["aria-label", "placeholder"]) {
      if (element.hasAttribute(name)) element.setAttribute(name, translate(element.getAttribute(name)));
    }
  }
})();
