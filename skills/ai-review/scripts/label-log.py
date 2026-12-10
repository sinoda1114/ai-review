#!/usr/bin/env python3
"""MUST-ADDRESS の片づけに付けた印（本物 / 不毛 / 誤検知）を記録し、集計する。

2026-12-10 に決めた 2 週間の測定のための道具。指摘がどれだけ本物だったかを数え、
「2 系統を残すか・片方だけの指摘を MUST-ADDRESS から外すか・1 系統にするか」を選ぶ材料にする。

  label-log.py append --latest <latest.json> --id <ID> --label real|noise|fp --action fixed|accepted --repo <dir>
  label-log.py summary [--since YYYY-MM-DD]

記録先は環境変数 AI_REVIEW_LABELS、無ければ ~/.local/state/ai-review/labels.jsonl。
リポジトリの外に置くので、push やレビューの対象に混ざらない。
"""
import argparse
import datetime
import json
import os
import re
import sys
from collections import Counter

LABELS = ("real", "noise", "fp")   # 本物 / 不毛（正しいが直す価値が無い） / 誤検知


def log_path():
    p = os.environ.get("AI_REVIEW_LABELS")
    if p:
        return p
    return os.path.join(os.path.expanduser("~"), ".local", "state", "ai-review", "labels.jsonl")


def reviewers_of(source):
    """source（例: own-review+codex-review、parse:codex-review）から、レビュアーの名前を並べる。"""
    names = set()
    for part in re.split(r"[+,\s]+", str(source or "")):
        part = part.strip()
        if part:
            names.add(part.split(":", 1)[-1])
    return sorted(names)


def cmd_append(a):
    if a.label not in LABELS:
        print("印は real / noise / fp のどれかです: %r" % a.label, file=sys.stderr)
        return 2
    with open(a.latest, encoding="utf-8") as f:
        d = json.load(f)
    item = next((it for it in d.get("must_address") or [] if isinstance(it, dict) and it.get("id") == a.id), None)
    if item is None:
        print("記録に %s がありません" % a.id, file=sys.stderr)
        return 1
    row = {
        "at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "repo": os.path.realpath(a.repo),
        "head_sha": d.get("head_sha"),
        "run": d.get("run"),
        "id": a.id,
        "source": item.get("source"),
        "reviewers": reviewers_of(item.get("source")),
        "tier": item.get("tier"),
        "severity": item.get("severity"),
        "category": item.get("category"),
        "high_risk": bool(item.get("high_risk", False)),
        "summary": item.get("summary"),
        "label": a.label,
        "action": a.action,
    }
    path = log_path()
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with open(path, "a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
    return 0


def cmd_summary(a):
    path = log_path()
    rows = []
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    r = json.loads(line)
                except ValueError:
                    continue
                if a.since and str(r.get("at", ""))[:10] < a.since:
                    continue
                rows.append(r)
    total = len(rows)
    print("件数 %d（%s）" % (total, path))
    by_label = Counter(r.get("label") for r in rows)
    print("印: " + "  ".join("%s %d" % (k, by_label.get(k, 0)) for k in LABELS))

    def breakdown(title, key):
        groups = {}
        for r in rows:
            groups.setdefault(key(r), Counter())[r.get("label")] += 1
        print(title)
        for g in sorted(groups, key=str):
            c = groups[g]
            print("  %-28s " % g + "  ".join("%s %d" % (k, c.get(k, 0)) for k in LABELS))

    breakdown("出した数で分ける（片方だけ / 両方）:", lambda r: "両方" if len(r.get("reviewers") or []) >= 2 else "片方だけ")
    breakdown("レビュアーごと:", lambda r: "+".join(r.get("reviewers") or []) or "不明")
    breakdown("段階と重大度ごと:", lambda r: "%s/%s" % (r.get("tier"), r.get("severity")))
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    ap = sub.add_parser("append")
    ap.add_argument("--latest", required=True)
    ap.add_argument("--id", required=True)
    ap.add_argument("--label", required=True)
    ap.add_argument("--action", required=True, choices=("fixed", "accepted"))
    ap.add_argument("--repo", required=True)
    sp = sub.add_parser("summary")
    sp.add_argument("--since", default="")
    a = p.parse_args()
    return cmd_append(a) if a.cmd == "append" else cmd_summary(a)


if __name__ == "__main__":
    sys.exit(main())
