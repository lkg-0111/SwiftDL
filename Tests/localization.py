from pathlib import Path
import json, re
root = Path(__file__).resolve().parents[1] / "Sources"
def table(path):
    entries = {}
    for line in path.read_text().splitlines():
        left,right = line.removesuffix(";").split(" = ",1)
        key, value = json.loads(left), json.loads(right)
        assert value.strip() and key not in entries, (path,key)
        for marker in ("%1$@", "%2$@"):
            assert value.count(marker) == key.count(marker), (path,key)
        entries[key] = value
    return entries
base = table(root / "Shared/en.lproj/Localizable.strings")
for path in (root / "Shared").glob("*.lproj/Localizable.strings"):
    assert table(path).keys() == base.keys(), path
for path in root.glob("*/*.swift"):
    for key in re.findall(r'NSLocalizedString\("([^"]+)"',path.read_text()):
        assert key in base, (path,key)
safari = root / "Safari"
keys = {k for path in safari.glob("*.*") if path.suffix in [".js",".html",".json"]
        for k in re.findall(r'ui[0-9]+',path.read_text())}
for path in (safari / "_locales").glob("*/messages.json"):
    labels = json.loads(path.read_text())
    assert keys == set(labels) and all(item["message"] for item in labels.values()), path
print(len(base), "native keys,",len(keys),"Safari keys")
for html in safari.glob("*.html"):
    assert html.read_text().count('src="localize.js"') == 1
for path in (root/"Shared").glob("*.lproj"):
    lang = path.stem
    code = {"zh-Hans":"zh_CN","zh-Hant":"zh_TW"}.get(lang,lang.replace("-","_"))
    assert (safari/"_locales"/code/"messages.json").exists()
