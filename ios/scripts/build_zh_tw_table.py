"""Builds ios/MuseSwitcher/Resources/zh_tw_table.json from src/renderer/zh-tw-data.ts."""
import json
import os
import re

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
src = open(os.path.join(ROOT, "src/renderer/zh-tw-data.ts"), encoding="utf-8").read()


def grab(name):
    m = re.search(r"export const %s:[^=]*=\s*(.*?);\s*$" % name, src, re.M)
    return json.loads(m.group(1))


table = {
    "chars": grab("ZH_TW_CHARS"),
    "phrases": grab("ZH_TW_PHRASES"),
    "overrides": grab("ZH_TW_OVERRIDES"),
    "regex": grab("ZH_TW_REGEX"),
}
out = os.path.join(ROOT, "ios/MuseSwitcher/Resources/zh_tw_table.json")
with open(out, "w", encoding="utf-8") as f:
    json.dump(table, f, ensure_ascii=False, separators=(",", ":"))
print(out, len(table["chars"]), len(table["phrases"]), len(table["overrides"]))
