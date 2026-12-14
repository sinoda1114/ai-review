#!/usr/bin/env python3
"""MUST-ADDRESS の片づけに付けた印（本物 / 不毛 / 誤検知）を記録し、集計する。

2026-12-10 に決めた 2 週間の測定のための道具。指摘がどれだけ本物だったかを数え、
「2 系統を残すか・片方だけの指摘を MUST-ADDRESS から外すか・1 系統にするか」を選ぶ材料にする。

  label-log.py append --latest <latest.json> --id <ID> --label real|noise|fp --action fixed|accepted --repo <dir>
  label-log.py append --latest <latest.json> --id <ID> --action rejected --repo <dir>   # accepted の理由が退けられた
  label-log.py summary [--since YYYY-MM-DD]

記録先は環境変数 AI_REVIEW_LABELS（絶対パスだけ）、無ければ ~/.local/state/ai-review/labels.jsonl。
作業ツリーの外に置くので、push やレビューの対象に混ざらない（中を指していれば書かない）。ファイルは本人だけが読める（0600）。
指摘の要約の全文は残さず、ハッシュだけを残す（要約に引用された秘密の値を写さない）。測定が終わったら消してよい。

集計では、同じ指摘（共通の git ディレクトリ・最初に記録した HEAD・元の ID が同じ）を処理し直した行は、最後の行だけを数える。
最後の行が rejected（accepted の理由が検証で退けられた）なら、その印は数えない。
gate.py が自動で作った項目（unavailable: / parse: / table-check:、ID が auto-）は指摘ではないので別に数える。
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
from collections import Counter

LABELS = ("real", "noise", "fp")   # 本物 / 不毛（正しいが直す価値が無い） / 誤検知
SYNTHETIC_PREFIXES = ("unavailable:", "parse:", "table-check:")   # gate.py が自動で作る項目の source


class BadPath(Exception):
    pass


def safe(s):
    """端末へ出す前に制御文字を ? にする（gate.py の safe と同じ）。"""
    return "".join("?" if (ord(c) < 32 and c not in "\t\n") or 127 <= ord(c) < 160 else c for c in str(s))


def log_path():
    p = os.environ.get("AI_REVIEW_LABELS")
    if p:
        # 相対パスは resolve-item.sh が移ったリポジトリの中に解決され、push に混ざりうる
        if not os.path.isabs(p):
            raise BadPath("AI_REVIEW_LABELS は絶対パスで指定してください: %r" % p)
        return p
    return os.path.join(os.path.expanduser("~"), ".local", "state", "ai-review", "labels.jsonl")


def is_synthetic(item_id, source):
    """gate.py が自動で作った項目（レビュアーの指摘ではない）か。"""
    return str(item_id or "").startswith("auto-") or any(
        p.strip().startswith(SYNTHETIC_PREFIXES) for p in re.split(r"[+,\s]+", str(source or "")))


def reviewers_of(source):
    """source（例: own-review+codex-review）から、レビュアーの名前を並べる。自動の項目の部分は含めない。"""
    names = set()
    for part in re.split(r"[+,\s]+", str(source or "")):
        part = part.strip()
        if part and not part.startswith(SYNTHETIC_PREFIXES):
            names.add(part)
    return sorted(names)


def family_of(reviewers):
    """「両方」の判定は名前の数ではなく系統で: Claude 系（own-*）と Codex 系（codex-*）。"""
    fams = {"claude" if r.startswith("own-") else "codex" if r.startswith("codex-") else r for r in reviewers}
    return "両方" if {"claude", "codex"} <= fams else "片方だけ"


def base_id(item_id):
    """差分レビューで引き継いだ項目（carry-R2、重なって番号が足された carry-R2-2）は、元の項目（R2）と同じ指摘として扱う。"""
    s = str(item_id or "")
    if not s.startswith("carry-"):
        return s
    rest = s[len("carry-"):]
    m = re.fullmatch(r"(auto-\d+)(?:-\d+)?", rest)   # 自動の項目の ID は auto-N。足された番号だけを外す
    return m.group(1) if m else re.sub(r"-\d+$", "", rest)


def _scope(r):
    return (r.get("repo_id") or r.get("repo"), r.get("item_head") or r.get("head_sha"))


def _learn_key(r):
    """古い行と新しい行を結び付けるキー。ファイルも入れて、別のファイルの指摘を結び付けない。"""
    return tuple(str(x) for x in _scope(r) + (r.get("file"), r.get("id"), r.get("summary_hash")))


def learn_original_ids(rows):
    """original_id を持つ行から、(リポジトリ・HEAD・ファイル・ID・要約のハッシュ) → 元の ID の対応を集める。
    original_id を残す前の古い行も、同じ ID・HEAD・要約の新しい行があれば、その元の ID で束ねるため。"""
    learned = {}
    for r in rows:
        if r.get("original_id"):
            learned[_learn_key(r)] = r.get("original_id")
    return learned


def finding_key(r, learned=None):
    """同じ指摘か。worktree をまたいで同じになる共通の git ディレクトリ・項目を最初に記録した HEAD・元の ID・要約のハッシュで決める。
    要約のハッシュも入れるのは、同じ HEAD で回し直したレビューが別の指摘に同じ ID（R1）を付けることがあるため。
    元の ID は、行の original_id、無ければ learned（learn_original_ids）、それも無ければ ID から復元したもの。"""
    orig = r.get("original_id")
    if not orig and learned:
        orig = learned.get(_learn_key(r))
    return tuple(str(x) for x in _scope(r) + (orig or base_id(r.get("id")), r.get("summary_hash")))


def repo_id_of(repo):
    """worktree をまたいで同じになる、共通の git ディレクトリの実パス。取れなければ作業ツリーの実パス。"""
    try:
        out = subprocess.run(["git", "-C", repo, "rev-parse", "--git-common-dir"], capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return os.path.realpath(repo)
    return os.path.realpath(out if os.path.isabs(out) else os.path.join(repo, out))


def inside(path, top):
    path, top = os.path.realpath(path), os.path.realpath(top)
    return path == top or path.startswith(top.rstrip(os.sep) + os.sep)


def cmd_append(a):
    if a.action == "rejected":
        if a.label:
            print("rejected には印を付けません", file=sys.stderr)
            return 2
    elif a.label not in LABELS:
        print("印は real / noise / fp のどれかです: %r" % a.label, file=sys.stderr)
        return 2
    path = log_path()
    if inside(os.path.dirname(os.path.abspath(path)), a.repo):
        print("記録先が作業ツリーの中にあります（push に混ざるので書きません）: %s" % safe(path), file=sys.stderr)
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
        "repo_id": repo_id_of(a.repo),
        "head_sha": d.get("head_sha"),
        "item_head": item.get("item_head") or d.get("head_sha"),
        "run": d.get("run"),
        "id": a.id,
        "original_id": item.get("original_id"),
        "file": item.get("file"),
        "source": item.get("source"),
        "reviewers": reviewers_of(item.get("source")),
        "synthetic": is_synthetic(a.id, item.get("source")),
        "tier": item.get("tier"),
        "severity": item.get("severity"),
        "category": item.get("category"),
        "high_risk": bool(item.get("high_risk", False)),
        "summary_hash": hashlib.sha256(str(item.get("summary") or "").encode("utf-8")).hexdigest()[:16],
        "label": a.label or None,
        "action": a.action,
    }
    d = os.path.dirname(path)
    if d:
        os.makedirs(d, mode=0o700, exist_ok=True)
    # 本人だけが読める権限で、シンボリックリンクはたどらずに追記する
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0), 0o600)
    if hasattr(os, "fchmod"):   # Windows の Python 3.12 以前には無い（作るときの 0o600 は効く）
        os.fchmod(fd, 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as f:
        f.write(json.dumps(row, ensure_ascii=False) + "\n")
    return 0


def cmd_summary(a):
    if a.since:
        try:
            # fromisoformat は 20261201 なども受け付けるが、記録の日付とは文字列で比べるので形を揃える
            if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", a.since):
                raise ValueError(a.since)
            datetime.date.fromisoformat(a.since)
        except ValueError:
            print("--since は YYYY-MM-DD の形で指定してください: %r" % a.since, file=sys.stderr)
            return 2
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
                if not isinstance(r, dict):
                    continue
                if a.since and str(r.get("at", ""))[:10] < a.since:
                    continue
                rows.append(r)
    latest = {}
    learned = learn_original_ids(rows)
    for r in rows:   # 後の行ほど新しい。処理し直した指摘は最後の印だけを残す
        latest[finding_key(r, learned)] = r
    voided = [r for r in latest.values() if r.get("action") == "rejected"]
    rows = [r for r in latest.values() if r.get("action") != "rejected"]
    synthetic = [r for r in rows if r.get("synthetic") or is_synthetic(r.get("id"), r.get("source"))]
    synthetic_ids = {id(r) for r in synthetic}
    rows = [r for r in rows if id(r) not in synthetic_ids]
    print("件数 %d（%s）" % (len(rows), safe(path)))
    print("自動の項目（集計から除く）: %d" % len(synthetic))
    print("退けられた印（検証で理由が退けられ、付け直していない）: %d" % len(voided))
    by_label = Counter(r.get("label") for r in rows)
    print("印: " + "  ".join("%s %d" % (k, by_label.get(k, 0)) for k in LABELS))

    def breakdown(title, key):
        groups = {}
        for r in rows:
            groups.setdefault(str(key(r)), Counter())[r.get("label")] += 1
        print(title)
        for g in sorted(groups, key=str):
            c = groups[g]
            print("  %-28s " % safe(g) + "  ".join("%s %d" % (k, c.get(k, 0)) for k in LABELS))

    breakdown("系統で分ける（片方だけ / 両方）:", lambda r: family_of(r.get("reviewers") or []))
    breakdown("レビュアーごと:", lambda r: "+".join(r.get("reviewers") or []) or "不明")
    breakdown("段階と重大度ごと:", lambda r: "%s/%s" % (r.get("tier"), r.get("severity")))
    return 0


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    ap = sub.add_parser("append")
    ap.add_argument("--latest", required=True)
    ap.add_argument("--id", required=True)
    ap.add_argument("--label", default="")
    ap.add_argument("--action", required=True, choices=("fixed", "accepted", "rejected"))
    ap.add_argument("--repo", required=True)
    sp = sub.add_parser("summary")
    sp.add_argument("--since", default="")
    a = p.parse_args()
    try:
        return cmd_append(a) if a.cmd == "append" else cmd_summary(a)
    except BadPath as e:
        print(e, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
