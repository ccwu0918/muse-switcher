"""Simplified -> Taiwan Traditional converter shared by the iOS build scripts.

Uses ios/MuseSwitcher/Resources/zh_tw_table.json (same tables as the desktop
zh-TW display layer, generated from src/renderer/zh-tw-data.ts)."""
import json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
TABLE = os.path.join(HERE, "..", "MuseSwitcher", "Resources", "zh_tw_table.json")
RUN = re.compile(r"[\u3400-\u9fff]+")

with open(TABLE, encoding="utf-8") as f:
    _t = json.load(f)
CHARS = _t["chars"]
PHRASES = _t["phrases"]
OVERRIDES = _t["overrides"]
REGEX = [(re.compile(p), r) for p, r in _t["regex"]]
MAXLEN = max((len(k) for k in PHRASES), default=1)


def _run(run: str) -> str:
    if run in PHRASES:
        return PHRASES[run]
    out, i = [], 0
    while i < len(run):
        for ln in range(min(MAXLEN, len(run) - i), 1, -1):
            hit = PHRASES.get(run[i:i + ln])
            if hit is not None:
                out.append(hit)
                i += ln
                break
        else:
            out.append(CHARS.get(run[i], run[i]))
            i += 1
    return "".join(out)


def convert(s: str) -> str:
    if not RUN.search(s):
        return s
    out = RUN.sub(lambda m: _run(m.group(0)), s)
    for a, b in OVERRIDES:
        out = out.replace(a, b)
    for rx, rep in REGEX:
        out = rx.sub(rep, out)
    return out
