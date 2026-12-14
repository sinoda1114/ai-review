#!/usr/bin/env bash
# MUST-ADDRESS の片づけに付ける印（本物 / 不毛 / 誤検知）のテスト（2026-12-10 の 2 週間の測定用）
# 一時リポジトリに偽の記録（latest.json）を置き、resolve-item.sh と label-log.py を動かす。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RI="$here/resolve-item.sh"; LL="$here/label-log.py"; export LL
T="$(mktemp -d "${TMPDIR:-/tmp}/ai-review-labels.XXXXXX")" || exit 2
[ -n "$T" ] && [ -d "$T" ] || { echo "一時フォルダを作れません" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT
# 利用者の git 設定（署名・テンプレート）を読まない。本物のリポジトリの設定も書き換えない
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1; : > "$GIT_CONFIG_GLOBAL"
export T
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "PASS $1"; }
ng(){ fail=$((fail+1)); echo "FAIL $1"; }

export AI_REVIEW_LABELS="$T/labels.jsonl"
# 呼び出し元の git の環境変数（GIT_DIR・GIT_WORK_TREE など）を外す。残すと git init が本物のリポジトリを使う
for v in $(git rev-parse --local-env-vars); do unset "$v"; done
# 準備に 1 つでも失敗したら、呼び出し元のリポジトリに書く前に止める（古い git は init -b を知らない）
git init -q "$T/repo" && git -C "$T/repo" symbolic-ref HEAD refs/heads/main && cd "$T/repo" || { echo "一時リポジトリを用意できません" >&2; exit 2; }
[ "$(pwd -P)" = "$(cd "$T/repo" && pwd -P)" ] || { echo "一時リポジトリの外にいます" >&2; exit 2; }
case "$(git rev-parse --absolute-git-dir)" in "$(cd "$T" && pwd -P)"/*|"$T"/*) ;; *) echo "一時リポジトリの git ディレクトリが一時フォルダの外です" >&2; exit 2 ;; esac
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
status_of(){ python3 -c "import json,sys;d=json.load(open(sys.argv[2]));print([i['status'] for i in d['must_address'] if i['id']==sys.argv[1]][0])" "$1" "$LATEST"; }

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
assert a["at"] and "summary_hash" in a
EOF

# 6. 集計
python3 "$LL" summary >"$T/o6" 2>&1
grep -q 'real 1' "$T/o6" && grep -q 'noise 1' "$T/o6" && grep -q 'fp 0' "$T/o6" && ok "6 集計で印ごとの件数が出る" || ng "6 集計: $(cat "$T/o6")"

# 7〜9 は集計だけを見るので、行を直接書いた記録で確かめる
row(){ printf '{"at":"2026-12-11T10:00:00+09:00","repo":"/r","repo_id":"/r/.git","item_head":"h1","file":"%s","id":"%s","source":"%s","reviewers":%s,"tier":"MUST-ADDRESS","severity":"Low","summary_hash":"%s","label":"%s","action":"fixed"%s}\n' "$@"; }

# 7. 同じ指摘を処理し直したら（accepted fp → rejected → fixed real）、集計では最後の印だけを数える
L7="$T/l7.jsonl"
{ row a.txt R1 own-review '["own-review"]' "空配列で例外" fp ""
  row a.txt carry-R1 own-review '["own-review"]' "空配列で例外" real ""; } > "$L7"
AI_REVIEW_LABELS="$L7" python3 "$LL" summary >"$T/o7" 2>&1
grep -q '印: real 1  noise 0  fp 0' "$T/o7" && ok "7 処理し直した指摘は最後の印で 1 回だけ数える" || ng "7 二重に数えた: $(cat "$T/o7")"

# 8. 「両方」は Claude 系（own-*）と Codex 系（codex-*）の両方が挙げたときだけ
L8="$T/l8.jsonl"
{ row a.txt R1 own-review+own-security '["own-review","own-security"]' "x1" real ""
  row a.txt R2 own-review+codex-review '["codex-review","own-review"]' "x2" real ""; } > "$L8"
AI_REVIEW_LABELS="$L8" python3 "$LL" summary >"$T/o8" 2>&1
grep -q '片方だけ  *real 1' "$T/o8" && grep -q '両方  *real 1' "$T/o8" && ok "8 両方は 2 系統で判定する" || ng "8 系統の判定: $(cat "$T/o8")"

# 9. gate.py が自動で作った項目（unavailable: など）は指摘の集計から外し、別に数える
L9="$T/l9.jsonl"
{ row a.txt auto-1 unavailable:codex-review '["codex-review"]' "codex 未取得" noise ',"synthetic":true'
  row a.txt R1 codex-review '["codex-review"]' "x" real ""; } > "$L9"
AI_REVIEW_LABELS="$L9" python3 "$LL" summary >"$T/o9" 2>&1
grep -q '印: real 1  noise 0  fp 0' "$T/o9" && grep -q '自動の項目.* 1' "$T/o9" && ok "9 自動の項目を指摘の集計から外す" || ng "9 自動の項目: $(cat "$T/o9")"
python3 - "$LATEST" <<'EOF' && ok "9b 自動の項目の行に synthetic が付く" || ng "9b synthetic が付かない"
import json, subprocess, sys, os, tempfile
d = json.load(open(sys.argv[1]))
d["must_address"].append({"id": "auto-1", "source": "unavailable:codex-review", "tier": "MUST-ADDRESS", "severity": "Medium", "summary": "codex 未取得", "status": "open"})
lt = sys.argv[1] + ".9b"; json.dump(d, open(lt, "w"))
out = os.path.join(os.environ["T"], "l9b.jsonl")
subprocess.run([sys.executable, os.environ["LL"], "append", "--latest", lt, "--id=auto-1", "--label=noise", "--action=accepted", "--repo=/r"], check=True, env=dict(os.environ, AI_REVIEW_LABELS=out))
r = json.loads(open(out).read())
assert r["synthetic"] is True and r["reviewers"] == [], r
EOF

# 10. 記録先の上書きは絶対パスだけ。相対パスやファイル名だけなら書かずに知らせる
before="$(git status --porcelain)"
AI_REVIEW_LABELS="labels.jsonl" python3 "$LL" append --latest "$LATEST" --id=M1 --label=real --action=fixed --repo="$T/repo" >"$T/o10" 2>&1
rc=$?
[ "$rc" = 2 ] && [ ! -e labels.jsonl ] && [ "$(git status --porcelain)" = "$before" ] && grep -q '絶対パス' "$T/o10" && ok "10 相対の記録先は拒否し、リポジトリに書かない" || ng "10 rc=$rc $(cat "$T/o10")"

# 11. - で始まる ID でも印の行が抜けない
python3 - "$LATEST" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d["must_address"].append({"id": "-M3", "source": "own-review", "file": "a.txt", "line": 3, "tier": "MUST-ADDRESS", "severity": "Low", "category": "correctness", "summary": "z", "high_risk": False, "status": "open"})
json.dump(d, open(sys.argv[1], "w"))
EOF
n0="$(wc -l < "$AI_REVIEW_LABELS" | tr -d ' ')"
bash "$RI" --id -M3 --fixed --label real --note "直した" >"$T/o11" 2>&1
[ "$(wc -l < "$AI_REVIEW_LABELS" | tr -d ' ')" = "$((n0+1))" ] && ! grep -q '警告' "$T/o11" && ok "11 - で始まる ID でも印を記録する" || ng "11 $(cat "$T/o11")"

# 12. --verifier / --approve-human に --label は付けられない（何も書かずに断る）
cp "$LATEST" "$T/l12.bak"; n0="$(wc -l < "$AI_REVIEW_LABELS" | tr -d ' ')"
bash "$RI" --id M2 --verifier upheld --label real --note "x" >"$T/o12" 2>&1
rc=$?
[ "$rc" != 0 ] && cmp -s "$LATEST" "$T/l12.bak" && [ "$(wc -l < "$AI_REVIEW_LABELS" | tr -d ' ')" = "$n0" ] && ok "12 検証・承認に付けた --label は断る" || ng "12 rc=$rc $(cat "$T/o12")"

# 13. --since は YYYY-MM-DD でなければ止める
python3 "$LL" summary --since 2026-12-1 >"$T/o13" 2>&1; r1=$?
python3 "$LL" summary --since 20261201 >>"$T/o13" 2>&1; r2=$?
[ $r1 = 2 ] && [ $r2 = 2 ] && ok "13 --since の形式が YYYY-MM-DD でなければ止める" || ng "13 $r1 $r2 $(cat "$T/o13")"

# 14. 記録のファイルは本人だけが読める（0600）
[ "$(python3 -c 'import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$AI_REVIEW_LABELS")" = "600" ] && ok "14 記録のファイルは 0600" || ng "14 権限: $(ls -l "$AI_REVIEW_LABELS")"

# 15. 同じファイル・同じ要約でも、別の指摘（別の ID）は別々に数える
L15="$T/l15.jsonl"
{ row a.txt R1 own-review '["own-review"]' "hX" real ""
  row a.txt R2 own-review '["own-review"]' "hX" fp ""; } > "$L15"
AI_REVIEW_LABELS="$L15" python3 "$LL" summary >"$T/o15" 2>&1
grep -q '印: real 1  noise 0  fp 1' "$T/o15" && ok "15 別の指摘は要約が同じでも束ねない" || ng "15 $(cat "$T/o15")"

# 16. 行には要約の全文を残さず、ハッシュと、worktree をまたいで同じになるリポジトリの識別子を残す
python3 - "$AI_REVIEW_LABELS" "$T/repo" <<'EOF' && ok "16 要約は残さずハッシュ、repo_id は共通の git ディレクトリ" || ng "16 行の形が違う"
import json, sys, os
r = json.loads(open(sys.argv[1]).readlines()[0])
assert "summary" not in r and len(r.get("summary_hash") or "") >= 12, r
assert r["repo_id"] == os.path.realpath(os.path.join(sys.argv[2], ".git")), r
assert r.get("item_head"), r
EOF

# 17. 別の worktree で処理し直した同じ指摘は 1 件に束ねる
git worktree add -q "$T/wt2" -b wt2 >/dev/null 2>&1
L17="$T/l17.jsonl"; cp "$LATEST" "$T/l17-latest.json"
(cd "$T/repo" && AI_REVIEW_LABELS="$L17" python3 "$LL" append --latest="$T/l17-latest.json" --id=M1 --label=fp --action=accepted --repo="$T/repo")
(cd "$T/wt2" && AI_REVIEW_LABELS="$L17" python3 "$LL" append --latest="$T/l17-latest.json" --id=M1 --label=real --action=fixed --repo="$T/wt2")
AI_REVIEW_LABELS="$L17" python3 "$LL" summary >"$T/o17" 2>&1
grep -q '印: real 1  noise 0  fp 0' "$T/o17" && ok "17 worktree をまたいでも同じ指摘は 1 件" || ng "17 $(cat "$T/o17")"

# 18. 記録先が作業ツリーの中（絶対パス）なら書かない
AI_REVIEW_LABELS="$T/repo/sub/labels.jsonl" python3 "$LL" append --latest="$LATEST" --id=M1 --label=real --action=fixed --repo="$T/repo" >"$T/o18" 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$T/repo/sub/labels.jsonl" ] && ok "18 作業ツリーの中の記録先は拒否する" || ng "18 rc=$rc $(cat "$T/o18")"

# 19. 検証で退けられた accepted の印は集計から外す（その後に付け直した印は数える）
python3 - "$LATEST" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d["must_address"].append({"id": "M4", "source": "codex-review", "file": "b.txt", "line": 1, "tier": "MUST-ADDRESS", "severity": "Low", "category": "correctness", "summary": "w", "high_risk": False, "status": "open"})
json.dump(d, open(sys.argv[1], "w"))
EOF
L19="$T/l19.jsonl"
AI_REVIEW_LABELS="$L19" bash "$RI" --id M4 --accepted --label fp --reason "b.txt:1 は呼ばれない" >/dev/null 2>&1
AI_REVIEW_LABELS="$L19" bash "$RI" --id M4 --verifier rejected --note "呼ばれる" >/dev/null 2>&1
AI_REVIEW_LABELS="$L19" python3 "$LL" summary >"$T/o19" 2>&1
grep -q '印: real 0  noise 0  fp 0' "$T/o19" && grep -q '退けられた印.* 1' "$T/o19" && ok "19 退けられた印は数えない" || ng "19 $(cat "$T/o19")"

# 20. 壊れた行（辞書でない・鍵にできない値）があっても集計は止まらない
L20="$T/l20.jsonl"
{ echo '[]'; echo '1'; echo '{"file":["x"],"id":{"a":1},"label":"real"}'; row a.txt R1 own-review '["own-review"]' "h" real ""; } > "$L20"
AI_REVIEW_LABELS="$L20" python3 "$LL" summary >"$T/o20" 2>&1
[ $? = 0 ] && grep -q '印: real' "$T/o20" && ok "20 壊れた行があっても集計できる" || ng "20 $(cat "$T/o20")"

# 21. 同じ HEAD で回し直したレビューの別の指摘（同じ R1、要約が違う）は別々に数える
L21="$T/l21.jsonl"
{ row a.txt R1 own-review '["own-review"]' "hA" real ""
  row a.txt R1 own-review '["own-review"]' "hB" fp ""; } > "$L21"
AI_REVIEW_LABELS="$L21" python3 "$LL" summary >"$T/o21" 2>&1
grep -q '印: real 1  noise 0  fp 1' "$T/o21" && ok "21 同じ ID でも要約が違えば別の指摘" || ng "21 $(cat "$T/o21")"

# 22. 引き継ぎで番号が足された ID（carry-R2-2）も、元の指摘（R2）と同じものとして束ねる
L22="$T/l22.jsonl"
{ row a.txt R2 own-review '["own-review"]' "hC" fp ""
  row a.txt carry-R2-2 own-review '["own-review"]' "hC" real ""; } > "$L22"
AI_REVIEW_LABELS="$L22" python3 "$LL" summary >"$T/o22" 2>&1
grep -q '印: real 1  noise 0  fp 0' "$T/o22" && ok "22 carry-R2-2 は R2 と同じ指摘" || ng "22 $(cat "$T/o22")"

# 数字で終わる元 ID と衝突回避の番号を区別する
python3 - "$LL" <<'EOF' && ok "23 元 ID を保持した引き継ぎは元の指摘と一致する" || ng "23 元 ID が一致しない"
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader('labels', sys.argv[1])
spec = importlib.util.spec_from_loader(loader.name, loader)
m = importlib.util.module_from_spec(spec); loader.exec_module(m)
base = {'id': 'review-1', 'repo_id': '/r', 'item_head': 'h', 'summary_hash': 's'}
for carried_id in ('carry-review-1', 'carry-review-1-2'):
    carried = dict(base, id=carried_id, original_id='review-1')
    assert m.finding_key(base) == m.finding_key(carried)
EOF

# 24. original_id を持たない古い行と、同じ項目の新しい行（同じ ID・HEAD・要約）は、同じ指摘として束ねる
L24="$T/l24.jsonl"
{ row a.txt carry-review-1 own-review '["own-review"]' "hD" real ""
  row a.txt carry-review-1 own-review '["own-review"]' "hD" "" ',"action":"rejected","original_id":"review-1"'; } > "$L24"
AI_REVIEW_LABELS="$L24" python3 "$LL" summary >"$T/o24" 2>&1
grep -q '印: real 0  noise 0  fp 0' "$T/o24" && grep -q '退けられた印.*: 1' "$T/o24" && ok "24 古い行の印は新しい行の rejected で打ち消される" || ng "24 $(cat "$T/o24")"

# 25. 古い行を新しい行の元の ID で束ねるのは、同じファイルの行だけ（別のファイルの指摘を打ち消さない）
L25="$T/l25.jsonl"
{ row a.txt carry-review-2 own-review '["own-review"]' "hE" real ""
  row b.txt carry-review-2 own-review '["own-review"]' "hE" "" ',"action":"rejected","original_id":"review-2"'; } > "$L25"
AI_REVIEW_LABELS="$L25" python3 "$LL" summary >"$T/o25" 2>&1
grep -q '印: real 1  noise 0  fp 0' "$T/o25" && ok "25 別のファイルの古い行は束ねない" || ng "25 $(cat "$T/o25")"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
