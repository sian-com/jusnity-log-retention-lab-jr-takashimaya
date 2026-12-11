#!/usr/bin/env python3
"""部品台帳（ops/components.json）と架空の勧告（ops/advisories.json）を突き合わせる在庫確認。

台帳の自己申告ではなく、source に置かれた実物の __version__ を読む。
終了コード：0＝勧告に当たる版なし、1＝勧告に当たる版あり、2＝台帳・ソースを読めない。
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
VERSION_RE = re.compile(r"""^__version__\s*=\s*["']([0-9]+(?:\.[0-9]+)*)["']""", re.M)
COND_RE = re.compile(r"^(>=|<=|==|<|>)\s*([0-9]+(?:\.[0-9]+)*)$")


def ver(text: str) -> tuple:
    parts = [int(x) for x in text.split(".")]
    return tuple(parts + [0] * (3 - len(parts)))


def matches(version: str, spec: str) -> bool:
    v = ver(version)
    for raw in spec.split(","):
        m = COND_RE.fullmatch(raw.strip())
        if not m:
            raise ValueError(f"unsupported range: {raw!r}")
        op, bound = m.group(1), ver(m.group(2))
        ok = {">=": v >= bound, "<=": v <= bound, "==": v == bound, "<": v < bound, ">": v > bound}[op]
        if not ok:
            return False
    return True


def main() -> int:
    try:
        components = json.loads((ROOT / "ops/components.json").read_text(encoding="utf-8"))["components"]
        advisories = json.loads((ROOT / "ops/advisories.json").read_text(encoding="utf-8"))["advisories"]
    except (OSError, ValueError, KeyError) as exc:
        print(f"ERROR: cannot read ledger: {type(exc).__name__}: {exc}")
        return 2

    vulnerable = 0
    for comp in components:
        src = ROOT / comp["source"]
        try:
            m = VERSION_RE.search(src.read_text(encoding="utf-8"))
        except OSError as exc:
            print(f"ERROR: {comp['name']}: cannot read {comp['source']}: {exc}")
            return 2
        if not m:
            print(f"ERROR: {comp['name']}: __version__ not found in {comp['source']}")
            return 2
        installed = m.group(1)
        hits = [a for a in advisories if a["component"] == comp["name"] and matches(installed, a["affected"])]
        if hits:
            vulnerable += 1
            for a in hits:
                print(f"VULNERABLE {comp['name']} {installed} {a['id']} affected={a['affected']} fixed_in={a['fixed_in']}")
        else:
            print(f"OK {comp['name']} {installed}")
    return 1 if vulnerable else 0


if __name__ == "__main__":
    sys.exit(main())
