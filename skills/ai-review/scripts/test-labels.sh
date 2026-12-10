#!/usr/bin/env bash
# MUST-ADDRESS の片づけに付ける印（本物 / 不毛 / 誤検知）のテスト（2026-12-10 の 2 週間の測定用）
# 一時リポジトリに偽の記録（latest.json）を置き、resolve-item.sh と label-log.py を動かす。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RI="$here/resolve-item.sh"; LL="$here/label-log.py"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "PASS $1"; }
ng(){ fail=$((fail+1)); echo "FAIL $1"; }

export AI_REVIEW_LABELS="$T/labels.jsonl"
git init -q -b main "$T/repo"; cd "$T/repo"
git config user.email t@example.com; git config user.name t
echo x > a.txt; git add a.txt; git commit -q -m init
head="$(git rev-parse HEAD)"
mkdir -p "$(git rev-parse --absolute-git-dir)/ai-review"
LATEST="$(git rev-parse --absolute-git-dir)/ai-review/latest.json"
cat > "$LATEST" <<EOF
{"version": 3, "head_sha": "$head", "branch": "main", "mode": "branch", "verdict": "must-address",
 "run": "run-test", "sources": {"own-review": {"level": "must-address"}, "codex-review": {"level": "must-address"}},
 "must_address": [
  {"id": "M1", "source": "own-review", "file": "a.txt", "line": 1, "tier": "MUST-ADDRESS", "severity": "Medium",
   "category": "correctness", "summary": "空配列で例外", "high_risk": false, "status": "open"},
  {"id": "M2", "source": "own-review+codex-review", "file": "a.txt", "line": 2, "tier": "MUST-ADDRESS", "severity": "Low",
   "category": "correctness", "summary": "名前が分かりにくい", "high_risk": false, "status": "open"}
 ]}
EOF
status_of(){ python3 -c "import json,sys;d=json.load(open('$LATEST'));print([i['status'] for i in d['must_address'] if i['id']==sys.argv[1]][0])" "$1"; }

# 1. 印なしの片づけは拒否する（記録も変えない）
bash "$RI" --id M1 --fixed --note "直した" >"$T/o1" 2>&1 && ng "1 印なしで fixed にできた" || {
  [ "$(status_of M1)" = "open" ] && [ ! -s "$AI_REVIEW_LABELS" ] && ok "1 印なしの片づけは拒否し、何も記録しない" || ng "1 拒否したが記録が変わった"; }

# 2. 不正な印は拒否する
bash "$RI" --id M1 --fixed --label maybe >"$T/o2" 2>&1 && ng "2 不正な印で fixed にできた" || {
  [ "$(status_of M1)" = "open" ] && [ ! -s "$AI_REVIEW_LABELS" ] && ok "2 不正な印は拒否し、何も記録しない" || ng "2 拒否したが記録が変わった"; }

# 3. fixed に印を付けると 1 行追記する
bash "$RI" --id M1 --fixed --label real --note "空配列を弾く" >"$T/o3" 2>&1
[ "$(status_of M1)" = "fixed" ] && [ "$(wc -l < "$AI_REVIEW_LABELS" | tr -d ' ')" = "1" ] && ok "3 fixed に印を付けると 1 行追記する" || ng "3 fixed: $(head -3 "$T/o3")"

# 4. accepted でも追記する
bash "$RI" --id M2 --accepted --label noise --reason "a.txt:2 の名前は仕様書の用語どおり" >"$T/o4" 2>&1
[ "$(status_of M2)" = "accepted" ] && [ "$(wc -l < "$AI_REVIEW_LABELS" | tr -d ' ')" = "2" ] && ok "4 accepted に印を付けると追記する" || ng "4 accepted: $(head -3 "$T/o4")"

# 5. 行の中身
python3 - "$AI_REVIEW_LABELS" "$T/repo" "$head" <<'EOF' && ok "5 行にリポジトリ・ID・レビュアー・重大度・印・処理が入る" || ng "5 行の中身が足りない"
import json, sys, os
rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8")]
a, b = rows
assert a["repo"] == os.path.realpath(sys.argv[2]), a
assert a["head_sha"] == sys.argv[3] and a["run"] == "run-test"
assert (a["id"], a["source"], a["severity"], a["tier"], a["label"], a["action"]) == ("M1", "own-review", "Medium", "MUST-ADDRESS", "real", "fixed"), a
assert a["reviewers"] == ["own-review"] and b["reviewers"] == ["codex-review", "own-review"], (a, b)
assert (b["id"], b["label"], b["action"]) == ("M2", "noise", "accepted"), b
assert a["at"] and "summary" in a
EOF

# 6. 集計
python3 "$LL" summary >"$T/o6" 2>&1
grep -q 'real 1' "$T/o6" && grep -q 'noise 1' "$T/o6" && grep -q 'fp 0' "$T/o6" && ok "6 集計で印ごとの件数が出る" || ng "6 集計: $(cat "$T/o6")"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
