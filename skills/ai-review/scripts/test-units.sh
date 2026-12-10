#!/usr/bin/env bash
# /ai-review の小さな回帰テスト（gate.py・pre-push・run-reviews.sh の端のケース）。
# test-gate.sh より狭く速い（数秒）。実モデルは呼ばない。
#   使い方: scripts/test-units.sh
set -u
here="$(cd "$(dirname "$0")" && pwd)"
GP="$here/gate.py"; HOOK="$here/../hooks/pre-push"; RR="$here/run-reviews.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/units-test.XXXXXX")" && [ -n "$T" ] && [ -d "$T" ] || { echo "mktemp 失敗" >&2; exit 2; }
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ echo "  PASS $1"; pass=$((pass+1)); }
ng(){ echo "  FAIL $1"; fail=$((fail+1)); }
G(){ git -c user.email=t@t -c user.name=t "$@"; }
# codex-guard（TOML を読む）の検査は、tomllib のある python（3.11 以上）で動かす。無ければそのケースだけ飛ばす
TOMLPY=""; for c in python3.14 python3.13 python3.12 python3.11 python3; do p="$(command -v "$c" 2>/dev/null)" && "$p" -I -c 'import tomllib' 2>/dev/null && { TOMLPY="$p"; break; }; done

echo "1. gate.py"
# git が見つからなくても、is_ancestor は例外で落ちずに False を返す
out="$(cd "$T" && python3 -I - "$here" <<'PY' 2>&1
import sys, subprocess
sys.path.insert(0, sys.argv[1])
import gate
def boom(*a, **k):
    raise FileNotFoundError("git")
subprocess.run = boom
print(gate.is_ancestor("a" * 40, "HEAD"))
PY
)"
[ "$out" = "False" ] && ok "git が無くても is_ancestor は False を返す" || ng "is_ancestor が落ちた: $out"

# 差分レビューで全体レビューが足りないときも、未処理の項目を一緒に出す
cat > "$T/latest.json" <<'JSON'
{"version": 3, "head_sha": "h", "mode": "branch", "verdict": "must-address", "scope": "incremental", "full_count": 1,
 "must_address": [{"id": "R1", "tier": "MUST-ADDRESS", "file": "a.py", "line": 3, "status": "open"}]}
JSON
out="$(python3 "$GP" check --latest "$T/latest.json" --head h 2>&1)"; rc=$?
if [ $rc -eq 1 ] && printf '%s' "$out" | grep -q '全体レビュー' && printf '%s' "$out" | grep -q 'R1'; then
  ok "差分レビューの不足と、未処理の項目を両方出す"
else
  ng "check の出力: rc=$rc $out"
fi

# 項目が壊れていても（dict でない）、表示で落ちない
cat > "$T/latest2.json" <<'JSON'
{"version": 3, "head_sha": "h", "mode": "branch", "verdict": "must-address", "scope": "incremental", "full_count": 1,
 "must_address": ["壊れた項目"]}
JSON
out="$(python3 "$GP" check --latest "$T/latest2.json" --head h 2>&1)"; rc=$?
[ $rc -eq 1 ] && ! printf '%s' "$out" | grep -q Traceback && ok "壊れた項目でも check は落ちずに止める" || ng "check: rc=$rc $(printf '%s' "$out" | tail -2)"

echo "2. run-reviews.sh"
# escalation.json の書き換えは、一時ファイルに書いてから置き換える（途中で失敗しても中途半端なファイルを残さない）
n="$(grep -c 'json.dump(d, open(' "$RR")"
[ "$n" = "0" ] && ok "escalation.json を開いたまま json.dump しない" || ng "json.dump(d, open(...)) が ${n} か所に残っている"

echo "3. pre-push"
export GIT_CONFIG_GLOBAL="$T/gitconfig"; : > "$GIT_CONFIG_GLOBAL"   # この端末のグローバルの設定に左右されない
zero=0000000000000000000000000000000000000000
mkrepo(){  # <dir>: コミット 1 つと、呼び継がれたら印を残す .git/hooks/pre-push を持つリポジトリ
  G init -q -b main "$1" && (cd "$1" && echo a > a.txt && G add a.txt && G commit -qm a) || exit 2
  printf '#!/bin/sh\nwc -l < /dev/stdin | tr -d " " > "%s/chained"\n' "$1" > "$1/.git/hooks/pre-push"; chmod +x "$1/.git/hooks/pre-push"
}
# 入力が空のときも呼び継ぎ、空行を渡さない
mkrepo "$T/r1"
(cd "$T/r1" && printf '' | bash "$HOOK" origin x >/dev/null 2>&1)
[ "$(cat "$T/r1/chained" 2>/dev/null)" = "0" ] && ok "入力が空なら、呼び継いだフックに空行を渡さない" || ng "呼び継いだフックの入力の行数: $(cat "$T/r1/chained" 2>/dev/null)"
# bare リポジトリでも、リポジトリ自身の pre-push を呼び継ぐ
G init -q --bare "$T/bare.git"; printf '#!/bin/sh\necho called > "%s/bare-chained"\n' "$T" > "$T/bare.git/hooks/pre-push"; chmod +x "$T/bare.git/hooks/pre-push"
(cd "$T/bare.git" && printf '' | bash "$HOOK" origin x >/dev/null 2>&1)
[ -f "$T/bare-chained" ] && ok "bare リポジトリでも、リポジトリ自身の pre-push を呼び継ぐ" || ng "bare リポジトリで呼び継がなかった"
# シグナルで止まっても、一時ファイルを残さない
mkrepo "$T/r2"; mkdir -p "$T/tmp"
printf '#!/bin/sh\nsleep 2\n' > "$T/r2/.git/hooks/pre-push"
printf 'refs/heads/main %s refs/heads/main %s\n' "$(git -C "$T/r2" rev-parse HEAD)" $zero > "$T/r2.in"
(cd "$T/r2" && AI_REVIEW_BYPASS=1 TMPDIR="$T/tmp" exec bash "$HOOK" origin x < "$T/r2.in" >/dev/null 2>&1) &   # exec: PID をフック本体にする
hp=$!; sleep 1; kill -TERM $hp 2>/dev/null; wait $hp 2>/dev/null
[ -z "$(ls -A "$T/tmp")" ] && ok "シグナルで止まっても、一時ファイルを残さない" || ng "一時ファイルが残った: $(ls "$T/tmp")"
# 索引から外しても、push するコミットに .review-reports があれば信用しない
mkrepo "$T/r3"
(cd "$T/r3" && mkdir .review-reports && echo '{}' > .review-reports/latest.json && G add .review-reports && G commit -qm r && G rm -q --cached -r .review-reports)
(cd "$T/r3" && printf 'refs/heads/main %s refs/heads/main %s\n' "$(git rev-parse HEAD)" $zero | bash "$HOOK" origin x > "$T/r3.out" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q '追跡されています' "$T/r3.out" && ok "push するコミットに .review-reports があれば拒む" || ng "rc=$rc $(cat "$T/r3.out")"
# 3 つのスクリプトも、コミットのツリーまで見る
(cd "$T/r3" && bash "$here/resolve-item.sh" --list > "$T/r3-ri.out" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q '追跡されています' "$T/r3-ri.out" && ok "resolve-item.sh も、コミットのツリーの .review-reports を拒む" || ng "resolve-item.sh: rc=$rc $(head -2 "$T/r3-ri.out")"

echo "4. 強化（own-security の提案）"
# pre-push の写しと reports-guard.sh が食い違っていない（同じパターン・同じ手順）
gp="$(grep -o "pat='[^']*'" "$here/reports-guard.sh" | head -1)"; hp="$(grep -o "pat='[^']*'" "$HOOK" | head -1)"
if [ -n "$gp" ] && [ "$gp" = "$hp" ] && grep -q 'ls-tree -r -z --name-only' "$HOOK" && grep -q 'ls-tree -r -z --name-only' "$here/reports-guard.sh" \
   && grep -q 'reports_unreadable' "$HOOK" && grep -q 'reports_unreadable' "$here/reports-guard.sh"; then
  ok "pre-push の写しと reports-guard.sh の検査が一致する"
else
  ng "検査が食い違っている: guard=[$gp] hook=[$hp]"
fi
# コミットのツリーを読めなければ、信用できない側に倒す
mkrepo "$T/r4"; obj="$(git -C "$T/r4" rev-parse HEAD^{tree})"
rm -f "$T/r4/.git/objects/${obj:0:2}/${obj:2}"
( . "$here/reports-guard.sh"; reports_untrusted "$T/r4" ) && ok "コミットのツリーを読めなければ信用しない" || ng "読めないツリーを信用した"
# 読めないときは、追跡されているとは言わずに、読めないと言う
(cd "$T/r4" && bash "$here/resolve-item.sh" --list > "$T/r4-ri.out" 2>&1)
grep -q '読めません' "$T/r4-ri.out" && ! grep -q '追跡されています' "$T/r4-ri.out" && ok "ツリーを読めないときは、読めないと知らせる" || ng "文言: $(head -1 "$T/r4-ri.out")"
# HEAD はあるのにコミットを読めなければ、信用しない
mkrepo "$T/r5"; cm="$(git -C "$T/r5" rev-parse HEAD)"; rm -f "$T/r5/.git/objects/${cm:0:2}/${cm:2}"
( . "$here/reports-guard.sh"; reports_untrusted "$T/r5" ) && ok "HEAD のコミットを読めなければ信用しない" || ng "壊れた HEAD を信用した"
# ファイルシステムの上で同じディレクトリになる別名（大文字小文字だけ違うなど）も見落とさない
mkrepo "$T/r6"; mkdir "$T/r6/.Review-Reportx" 2>/dev/null
if [ -d "$T/r6/.REVIEW-REPORTS-CHECK" ] || { mkdir "$T/r6/.Case-Test" && [ -d "$T/r6/.case-test" ]; }; then
  # 大文字小文字を区別しないファイルシステム: 綴りの違う名前で追跡させ、検査の正規表現を通らない形にする
  (cd "$T/r6" && mkdir -p ".review-reportſ" 2>/dev/null; true)
  alias=""; for n in ".review-reportſ" ".REVIEW-REPORTS"; do [ -d "$T/r6/$n" ] || mkdir "$T/r6/$n" 2>/dev/null; [ "$T/r6/$n" -ef "$T/r6/.review-reports" ] && { alias="$n"; break; }; done
  if [ -n "$alias" ]; then
    echo '{}' > "$T/r6/$alias/latest.json"; (cd "$T/r6" && G add -- "$alias" && G commit -qm alias)
    ( . "$here/reports-guard.sh"; reports_untrusted "$T/r6" ) && ok "同じディレクトリになる別名（${alias}）で追跡されたものも信用しない" || ng "別名（${alias}）の追跡を信用した"
    (cd "$T/r6" && printf 'refs/heads/main %s refs/heads/main %s\n' "$(git rev-parse HEAD)" $zero | bash "$HOOK" origin x > "$T/r6.out" 2>&1); rc=$?
    [ $rc -ne 0 ] && grep -q '追跡されています' "$T/r6.out" && ok "pre-push も別名（${alias}）の追跡を拒む" || ng "pre-push: rc=$rc $(head -1 "$T/r6.out")"
  else ok "（このファイルシステムでは別名が作れないので省く）"; fi
else ok "（大文字小文字を区別するファイルシステムなので省く）"; fi
# HEAD の ref の中身が壊れていたら、「HEAD がまだ無い」と取り違えない
mkrepo "$T/r7"; echo "garbage" > "$T/r7/.git/refs/heads/main"
( . "$here/reports-guard.sh"; reports_untrusted "$T/r7" ) && ok "壊れた ref の HEAD は信用しない" || ng "壊れた ref を「まだ無い」と取り違えた"
# 生まれる前のブランチ（ほかのブランチにはコミットがある）は「読めない」ではなく、まだ無いと扱う
mkrepo "$T/r8"; G -C "$T/r8" switch -q --orphan fresh 2>/dev/null || G -C "$T/r8" checkout -q --orphan fresh
( . "$here/reports-guard.sh"; reports_unreadable "$T/r8" HEAD ) && ng "生まれる前のブランチを「読めない」とした" || ok "生まれる前のブランチは、読めないとは扱わない"
# ref が全部壊れていても（ほかの ref が無い）、まだ無いと取り違えない
mkrepo "$T/r9"; for r in "$T/r9/.git/refs/heads/"*; do echo garbage > "$r"; done; rm -f "$T/r9/.git/packed-refs"
( . "$here/reports-guard.sh"; reports_unreadable "$T/r9" HEAD ) && ok "ref が全部壊れていたら読めないと扱う" || ng "ref が全部壊れたのを、まだ無いと取り違えた"
# reports-guard.sh を読み込めなければ、検査を素通りせずに止まる
mkdir -p "$T/noguard"; cp "$here/resolve-item.sh" "$here/gate.py" "$T/noguard/"
(cd "$T/r3" && bash "$T/noguard/resolve-item.sh" --list > "$T/noguard.out" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q 'reports-guard.sh' "$T/noguard.out" && ok "reports-guard.sh が無ければ止まる" || ng "素通りした: rc=$rc $(head -1 "$T/noguard.out")"
# 不正な UTF-8 の名前があっても、言語設定のせいで検査を素通りしない
mkrepo "$T/r10"; bl="$(printf 'x' | git -C "$T/r10" hash-object -w --stdin)"
printf '100644 %s\t-\377\n100644 %s\t.review-reports/latest.json\n' "$bl" "$bl" | git -C "$T/r10" update-index --index-info
( export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8; . "$here/reports-guard.sh"; reports_untrusted "$T/r10" ) && ok "不正なバイトの名前の後ろの .review-reports も見落とさない" || ng "言語設定で検査を素通りした"
(cd "$T/r10" && printf 'refs/heads/main %s refs/heads/main %s\n' "$(git rev-parse HEAD)" $zero | LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 bash "$HOOK" origin x > "$T/r10.out" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q '追跡されています' "$T/r10.out" && ok "pre-push も不正なバイトの名前で素通りしない" || ng "pre-push: rc=$rc $(head -1 "$T/r10.out")"
# 一時ファイルの名前は予測できない
! grep -q '".tmp"' "$RR" && { grep -q 'mkstemp' "$RR" || grep -q 'gate.py" merge-secrets' "$RR"; } && grep -q 'mkstemp' "$GP" && ok "run-reviews.sh の一時ファイルは mkstemp で作る（gate.py の書き換えを含む）" || ng "予測できる .tmp が残っている"

echo "5. 記録の置き場所（.git の中）"
rec_json(){ printf '{"version": 3, "head_sha": "%s", "branch": "main", "mode": "branch", "verdict": "pass", "scope": "full", "full_count": 1, "escalate": false, "escalation_done": false, "skipped_by_user": false}\n' "$1"; }
mkrepo "$T/r11"; h11="$(git -C "$T/r11" rev-parse HEAD)"
mkdir -p "$T/r11/.review-reports"; rec_json "$h11" > "$T/r11/.review-reports/latest.json"   # 作業ツリーにだけある記録（チェックアウトや reset で作れる）
(cd "$T/r11" && printf 'refs/heads/main %s refs/heads/main %s\n' "$h11" $zero | bash "$HOOK" origin x > "$T/r11.out" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q '置き場所' "$T/r11.out" && ok "作業ツリーにだけある記録では通さず、置き場所が変わったと知らせる" || ng "rc=$rc $(head -1 "$T/r11.out")"
gd11="$(git -C "$T/r11" rev-parse --absolute-git-dir)"; mkdir -p "$gd11/ai-review"; rec_json "$h11" > "$gd11/ai-review/latest.json"
(cd "$T/r11" && printf 'refs/heads/main %s refs/heads/main %s\n' "$h11" $zero | bash "$HOOK" origin x > "$T/r11b.out" 2>&1); rc=$?
[ $rc -eq 0 ] && ok ".git の中の記録で通す" || ng "rc=$rc $(head -2 "$T/r11b.out")"
( . "$here/reports-guard.sh"; [ "$(record_file "$T/r11")" = "$gd11/ai-review/latest.json" ] ) && ok "record_file は作業ツリーごとの .git の中を指す" || ng "record_file"

# 古い版のフック（記録を作業ツリーから読む）があれば、置き換えを知らせる。古い場所に写しは置かず、残った記録は消す
# （写しを置くと、作業ツリーに仕込んだ偽の記録で古いフックを通せる抜け道が残る）
OLDHOOK='#!/usr/bin/env bash\n# ai-review-managed-hook\nf=".review-reports/latest.json"\n'
oldrec(){ mkdir -p "$T/r12/.review-reports"; rec_json x > "$T/r12/.review-reports/latest.json"; }
warn12(){ ( cd "$T/r12" && . "$here/reports-guard.sh"; warn_old_hook ) 2> "$1"; }
mkrepo "$T/r12"; mkdir -p "$T/r12hooks"
printf '%b' "$OLDHOOK" > "$T/r12hooks/pre-push"; chmod +x "$T/r12hooks/pre-push"
git -C "$T/r12" config core.hooksPath "$T/r12hooks"
oldrec; warn12 "$T/r12.err"
[ ! -e "$T/r12/.review-reports/latest.json" ] && grep -q '正しく働きません' "$T/r12.err" && grep -q '置き換えて' "$T/r12.err" && ! grep -q '消すか' "$T/r12.err" && ok "効いているフックが古い版なら、置き換えを知らせ（削除は勧めない）、古い場所の記録を消す" || ng "効いているフック: $(cat "$T/r12.err")"
# 新しい版のフックだけなら何も言わない。古い場所に残った記録は、それでも消す
cp "$HOOK" "$T/r12hooks/pre-push"; oldrec; warn12 "$T/r12b.err"
[ ! -e "$T/r12/.review-reports/latest.json" ] && [ ! -s "$T/r12b.err" ] && ok "新しい版のフックなら何も言わず、古い場所の記録は消す" || ng "新しい版: $(cat "$T/r12b.err")"
# リポジトリのフック（.git/hooks/pre-push）が古い版でも知らせる（呼び継ぐ仕組みは新しいフックとは限らない）
printf '%b' "$OLDHOOK" > "$T/r12/.git/hooks/pre-push"; chmod +x "$T/r12/.git/hooks/pre-push"
mkdir -p "$T/r12other"; printf '#!/bin/sh\nexit 0\n' > "$T/r12other/pre-push"; chmod +x "$T/r12other/pre-push"
git -C "$T/r12" config core.hooksPath "$T/r12other"; warn12 "$T/r12c.err"
grep -q '正しく働きません' "$T/r12c.err" && ok "効いているフックが別物でも、リポジトリのフックの古い版を知らせる" || ng "リポジトリのフック: $(cat "$T/r12c.err")"
# 実行権が無くても知らせる（後で実行権を付けると、古いフックのまま効きはじめる）
chmod -x "$T/r12/.git/hooks/pre-push"; warn12 "$T/r12d.err"
grep -q '正しく働きません' "$T/r12d.err" && ok "実行権の無い古いフックも知らせる" || ng "実行権なし: $(cat "$T/r12d.err")"
rm -f "$T/r12/.git/hooks/pre-push"; git -C "$T/r12" config core.hooksPath "$T/r12hooks"
# 古い場所の記録を消せなければ、黙らずに知らせる
mkdir -p "$T/r12/.review-reports/latest.json"   # ディレクトリは rm -f で消えない（root でも同じ）
warn12 "$T/r12e.err"
grep -q '消せませんでした' "$T/r12e.err" && ok "古い場所の記録を消せなければ知らせる" || ng "消せなかったのに黙った: $(cat "$T/r12e.err")"
rm -rf "$T/r12/.review-reports"
# .review-reports がシンボリックリンクなら、リンク先の記録を消さない
mkdir -p "$T/r12link"; rec_json x > "$T/r12link/latest.json"; ln -s "$T/r12link" "$T/r12/.review-reports"
warn12 /dev/null
[ -f "$T/r12link/latest.json" ] && ok ".review-reports がリンクなら、リンク先を消さない" || ng "リンク先の記録を消した"
rm -f "$T/r12/.review-reports"
# 書き手は古い場所に写しを置かない
grep -q 'record_compat_copy' "$here/record-gate.sh" "$here/resolve-item.sh" "$here/reports-guard.sh"; [ $? -eq 1 ] && ok "互換の写しの仕組みが残っていない" || ng "record_compat_copy が残っている"
grep -q '# ai-review-record: git-dir' "$HOOK" && ok "フックに版の目印がある" || ng "フックに版の目印が無い"
! grep -q 'tmp="\$f.tmp.\$\$"' "$here/resolve-item.sh" && ok "resolve-item.sh の一時ファイルは mktemp で作る" || ng "予測できる一時ファイル名が残っている"

echo "13. UTF-8 のロケールで、全角文字の直前の変数を変数名の一部として読まない"
# bash は UTF-8 のロケールで `$f（` の全角文字のバイトまで変数名として読み、set -u の下で落ちる
bad="$(LC_ALL=C grep -nE '\$[A-Za-z_][A-Za-z0-9_]*[^ -~]' "$here"/*.sh "$HOOK" | grep -vE ':[0-9]+:[[:space:]]*#')"
[ -z "$bad" ] && ok "スクリプトに、全角文字の直前の裸の \$変数が無い" || ng "全角文字の直前の裸の \$変数: $bad"
# 入っている UTF-8 のロケールを使う（入っていない名前を渡すと bash は警告して続け、検査が素通りになるため）
u8=""
for l in ja_JP.UTF-8 en_US.UTF-8 C.UTF-8 C.utf8 en_US.utf8; do
  locale -a 2>/dev/null | grep -qixF "$l" && { u8="$l"; break; }
done
if [ -z "$u8" ]; then
  echo "  SKIP UTF-8 のロケールが入っていないため、resolve-item.sh の実行の検査を飛ばす（静的検査は上で実施）"
else
  mkdir -p "$T/r13" && G -C "$T/r13" init -q && G -C "$T/r13" commit -q --allow-empty -m init
  out="$(cd "$T/r13" && LC_ALL="$u8" bash "$here/resolve-item.sh" --id R1 --fixed --note x 2>&1)"
  printf '%s' "$out" | grep -q '記録（.*）がありません' && ! printf '%s' "$out" | grep -qE '未割り当て|unbound' \
    && ok "記録が無いとき、resolve-item.sh は UTF-8 のロケール（${u8}）でも理由を出して止まる" || ng "resolve-item.sh（${u8}）: $out"
fi

echo "14. Issue #9 の残り"
# 索引を読めないときは、コミットのツリーではなく索引を読めないと知らせる
mkrepo "$T/r14"; printf 'garbage' > "$T/r14/.git/index"
( . "$here/reports-guard.sh"; reports_untrusted "$T/r14" && reports_untrusted_message ) 2> "$T/r14.err"
grep -q '索引' "$T/r14.err" && ! grep -q 'コミットのツリーを読めません' "$T/r14.err" && ok "索引を読めないときは索引を読めないと知らせる" || ng "索引: $(cat "$T/r14.err")"
# --path-format の無い古い git（2.31 より前）でも、壊れた HEAD の ref を「生まれる前のブランチ」と取り違えない
mkdir -p "$T/oldgit"; realgit="$(command -v git)"
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in --path-format*) echo "fatal: unknown option $a" >&2; exit 129 ;; esac; done\nexec "%s" "$@"\n' "$realgit" > "$T/oldgit/git"; chmod +x "$T/oldgit/git"
! grep -q -e '--path-format' "$here/reports-guard.sh" "$here/../hooks/pre-push" && ok "reports-guard.sh と pre-push は --path-format を使わない" || ng "--path-format が残っている: $(grep -n -e '--path-format' "$here/reports-guard.sh" "$here/../hooks/pre-push")"
# 古い git でも、リポジトリのフック（.git/hooks/pre-push）の古い版を見つける
mkrepo "$T/r14c"; printf '%b' "$OLDHOOK" > "$T/r14c/.git/hooks/pre-push"; chmod +x "$T/r14c/.git/hooks/pre-push"
( cd "$T/r14c" && PATH="$T/oldgit:$PATH" GIT_CONFIG_GLOBAL="$T/r12empty"; export PATH GIT_CONFIG_GLOBAL; . "$here/reports-guard.sh"; warn_old_hook ) 2> "$T/r14c.err"
grep -q '正しく働きません' "$T/r14c.err" && ok "古い git でも、リポジトリのフックの古い版を見つける" || ng "古い git: $(cat "$T/r14c.err")"
# 効いているフックの置き場所は 1 つの関数（hooks_dir）で決める。相対パスはルートから、~/ は HOME から
mkrepo "$T/r14d"; git -C "$T/r14d" config core.hooksPath hk
( cd "$T/r14d" && . "$here/reports-guard.sh"; d="$(hooks_dir)"; [ "$d" -ef "$T/r14d/hk" ] || [ "$d" = "$T/r14d/hk" ] || [ "$d" = "$(cd "$T/r14d" && pwd -P)/hk" ] ) && ok "hooks_dir は相対パスをルートから解く" || ng "hooks_dir（相対）: $(cd "$T/r14d" && . "$here/reports-guard.sh"; hooks_dir)"
git -C "$T/r14d" config core.hooksPath '~/hk'
( cd "$T/r14d" && . "$here/reports-guard.sh"; [ "$(hooks_dir)" = "$HOME/hk" ] ) && ok "hooks_dir は ~/ を HOME から解く" || ng "hooks_dir（~）"
! grep -q 'git config --get core.hooksPath' "$here/record-gate.sh" && grep -q 'hooks_dir' "$here/record-gate.sh" && ok "record-gate.sh も hooks_dir を使う" || ng "record-gate.sh が自前で置き場所を探している"
# コミット 1 つにつき ls-tree -r は 1 回だけ
mkdir -p "$T/countgit"; printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = ls-tree ] && echo x >> "%s/lstree.count"; done\nexec "%s" "$@"\n' "$T" "$realgit" > "$T/countgit/git"; chmod +x "$T/countgit/git"
mkrepo "$T/r14e"; rm -f "$T/lstree.count"
( PATH="$T/countgit:$PATH"; . "$here/reports-guard.sh"; reports_untrusted "$T/r14e" HEAD ) >/dev/null 2>&1
[ "$(wc -l < "$T/lstree.count" 2>/dev/null | tr -d ' ')" = "1" ] && ok "コミット 1 つにつき ls-tree は 1 回" || ng "ls-tree の回数: $(wc -l < "$T/lstree.count" 2>/dev/null)"
# 作業ツリーが分からず bare でもないときは、ゲートを飛ばさずに止める（bare なら呼び継ぐ）
mkrepo "$T/r14f"; h14f="$(git -C "$T/r14f" rev-parse HEAD)"
(cd "$T/r14f/.git" && printf 'refs/heads/main %s refs/heads/main %s\n' "$h14f" $zero | bash "$HOOK" origin x > "$T/r14f.out" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "作業ツリーが分からず bare でもなければ止める" || ng "作業ツリー不明で通した: $(head -2 "$T/r14f.out")"
git clone -q --bare "$T/r14f" "$T/r14g.git"
(cd "$T/r14g.git" && printf 'refs/heads/main %s refs/heads/main %s\n' "$h14f" $zero | bash "$HOOK" origin x > "$T/r14g.out" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "bare リポジトリなら通す（呼び継ぐ）" || ng "bare で止めた: $(head -2 "$T/r14g.out")"
# escalation.json の書き換えに失敗しても、一時ファイルを残さない
mkdir -p "$T/r14h"; echo '{"escalate": false, "secret_paths": []}' > "$T/r14h/escalation.json"; echo '{"secret_paths": [".env"]}' > "$T/r14h/full.json"
out="$(cd "$T" && python3 -I - "$here" "$T/r14h" 2>&1 <<'PY'
import sys, pathlib
sys.path.insert(0, sys.argv[1])
import gate
def boom(self, *a, **k):
    raise OSError("disk full")
pathlib.Path.write_text = boom
try:
    gate.merge_secret_paths(sys.argv[2] + "/escalation.json", sys.argv[2] + "/full.json")
except OSError:
    pass
PY
)"
[ "$(ls "$T/r14h" | wc -l | tr -d ' ')" = "2" ] && ok "escalation.json の書き換えに失敗しても一時ファイルを残さない" || ng "一時ファイルが残った: $(ls "$T/r14h") $out"
python3 -I - "$here" "$T/r14h" >/dev/null 2>&1 <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import gate
gate.merge_secret_paths(sys.argv[2] + "/escalation.json", None)
PY
grep -q '"secret_paths": "?"' "$T/r14h/escalation.json" && ok "全体の判定が無いときは secret_paths を ? にする" || ng "secret_paths: $(cat "$T/r14h/escalation.json")"
# 全体の判定が読めなければ、黙って足さずに失敗する（呼び出し元が ? に倒して Codex を止める）
echo '{"escalate": false, "secret_paths": []}' > "$T/r14h/escalation.json"; printf 'broken' > "$T/r14h/full.json"
python3 -I "$GP" merge-secrets --esc "$T/r14h/escalation.json" --full "$T/r14h/full.json" >/dev/null 2>&1; rc=$?
[ $rc -ne 0 ] && grep -q '"secret_paths": \[\]' "$T/r14h/escalation.json" && ok "全体の判定が読めなければ失敗し、escalation.json を変えない" || ng "壊れた全体の判定: rc=$rc $(cat "$T/r14h/escalation.json")"
# force-escalation は escalate を真にし、理由を足す
echo '{"force_escalation": true, "force_reason": "size"}' > "$T/r14h/scope.json"
python3 -I "$GP" force-escalation --scope "$T/r14h/scope.json" --esc "$T/r14h/escalation.json" && grep -q '"escalate": true' "$T/r14h/escalation.json" && grep -q 'F:size' "$T/r14h/escalation.json" && [ "$(ls "$T/r14h" | wc -l | tr -d ' ')" = "3" ] && ok "force-escalation は escalate を真にして理由を足す（一時ファイルを残さない）" || ng "force-escalation: $(cat "$T/r14h/escalation.json"; ls "$T/r14h")"
# record-gate.sh を通しで動かす: 古いフックが入っていれば知らせ、作業ツリーの偽の記録を消すので、古いフックのままでは push が止まる
mkrepo "$T/r14o"; git clone -q --bare "$T/r14o" "$T/r14o.git"; git clone -q "$T/r14o.git" "$T/r14p"
git -C "$T/r14p" remote set-head origin -a >/dev/null 2>&1
mkdir -p "$T/r14phooks"
# 古いフックの最初の検査（記録が無ければ止める）だけを写したもの
printf '#!/usr/bin/env bash\n# ai-review-managed-hook\nf=".review-reports/latest.json"\n[ -f "$f" ] || exit 1\nexit 0\n' > "$T/r14phooks/pre-push"; chmod +x "$T/r14phooks/pre-push"
git -C "$T/r14p" config core.hooksPath "$T/r14phooks"
mkdir -p "$T/r14p/.review-reports"; rec_json "$(git -C "$T/r14p" rev-parse HEAD)" > "$T/r14p/.review-reports/latest.json"   # 仕込まれた偽の記録
(cd "$T/r14p" && GIT_CONFIG_GLOBAL="$T/r12empty" bash "$here/record-gate.sh" --verdict pass --escalate false --escalation-done false --no-diff --reason "差分なし" > "$T/r14p.out" 2>&1); rc=$?
(cd "$T/r14p" && bash "$T/r14phooks/pre-push" origin x < /dev/null); hrc=$?
[ $rc -eq 0 ] && grep -q '正しく働きません' "$T/r14p.out" && [ ! -e "$T/r14p/.review-reports/latest.json" ] && [ -f "$(git -C "$T/r14p" rev-parse --absolute-git-dir)/ai-review/latest.json" ] && [ $hrc -ne 0 ] \
  && ok "record-gate.sh は古いフックを知らせ、偽の記録を消し、古いフックのままでは push が止まる" || ng "通し: rc=$rc hook=$hrc $(tail -3 "$T/r14p.out")"
# 初回コミットの前（生まれる前のブランチ）は、ツリーを読めないとは扱わない（--local のレビューを止めない）
mkdir -p "$T/r14q" && git -C "$T/r14q" init -q -b main
( . "$here/reports-guard.sh"; ! reports_untrusted "$T/r14q" HEAD ) && ok "初回コミットの前のリポジトリは信用する（ツリーを読めないと扱わない）" || ng "初回コミットの前を止めた: $( . "$here/reports-guard.sh"; reports_untrusted "$T/r14q" HEAD; echo "$REPORTS_WHY")"
# --type=path の無い古い git（2.18 より前）でも、core.hooksPath を読む
mkdir -p "$T/oldgit2"
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in --type*) echo "error: unknown option $a" >&2; exit 129 ;; esac; done\nexec "%s" "$@"\n' "$realgit" > "$T/oldgit2/git"; chmod +x "$T/oldgit2/git"
mkrepo "$T/r14r"; git -C "$T/r14r" config core.hooksPath "$T/r14rhooks"
( cd "$T/r14r" && PATH="$T/oldgit2:$PATH"; . "$here/reports-guard.sh"; [ "$(hooks_dir)" = "$T/r14rhooks" ] ) && ok "--type=path が無い git でも core.hooksPath を読む" || ng "古い git の hooks_dir: $(cd "$T/r14r" && PATH="$T/oldgit2:$PATH"; . "$here/reports-guard.sh"; hooks_dir)"
echo "15. Issue #16"
# Git for Windows が返す C:/ 形式の絶対パスを、相対パスと取り違えない
mkdir -p "$T/wingit"; realgit16="$(command -v git)"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = --git-common-dir ] && { echo "C:/repo/.git"; exit 0; }; done\nexec "%s" "$@"\n' "$realgit16" > "$T/wingit/git"; chmod +x "$T/wingit/git"; printf '#!/bin/sh\necho MINGW64_NT-10.0\n' > "$T/wingit/uname"; chmod +x "$T/wingit/uname"   # Git for Windows の環境のふり
mkrepo "$T/r16a"
( PATH="$T/wingit:$PATH"; . "$here/reports-guard.sh"; [ "$(abs_git_path "$T/r16a" --git-common-dir)" = "C:/repo/.git" ] ) && ok "C:/ 形式のパスは絶対パスとして扱う" || ng "C:/ を相対パスと取り違えた: $(PATH="$T/wingit:$PATH"; . "$here/reports-guard.sh"; abs_git_path "$T/r16a" --git-common-dir)"
# 予測できる名前の一時ファイル（$$ や固定の名前に書いてから mv する）を見つける検査。悪い例を見つけられることも確かめる
tmp_ok(){ [ -f "$1" ] || return 1; ! grep -nE '(\.tmp(\.\$\$)?"?[[:space:]]*$|\.tmp\.\$\$|tmp="[^"$]*\.tmp"|>[[:space:]]*"[^"]*\.tmp")' "$1" | grep -v '^[0-9]*:[[:space:]]*#' | grep -q .; }
printf 'x=1 > "$out/escalation.json.tmp"\n' > "$T/bad1.sh"; printf 'tmp="$f.tmp.$$"\n' > "$T/bad2.sh"
! tmp_ok "$T/bad1.sh" && ! tmp_ok "$T/bad2.sh" && ok "一時ファイルの検査は、予測できる名前の悪い例を見つける" || ng "検査が悪い例を見落とした"
tmp_ok "$RR" && tmp_ok "$here/record-gate.sh" && tmp_ok "$here/resolve-item.sh" && ok "run-reviews.sh・record-gate.sh・resolve-item.sh に予測できる名前の一時ファイルが無い" || ng "予測できる一時ファイル: $(grep -nE '\.tmp' "$RR" "$here/record-gate.sh" "$here/resolve-item.sh" | head -3)"
# pre-push は作業ツリーのルートに移れなければ止める（動かして確かめる）
mkdir -p "$T/gonegit"
printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = --show-toplevel ] && { echo "%s/no-such-dir"; exit 0; }; done\nexec "%s" "$@"\n' "$T" "$realgit16" > "$T/gonegit/git"; chmod +x "$T/gonegit/git"
mkrepo "$T/r16b"; h16b="$(git -C "$T/r16b" rev-parse HEAD)"
(cd "$T/r16b" && printf 'refs/heads/main %s refs/heads/main %s\n' "$h16b" $zero | PATH="$T/gonegit:$PATH" bash "$HOOK" origin x > "$T/r16b.out" 2>&1); rc=$?
[ $rc -ne 0 ] && grep -q '移れません' "$T/r16b.out" && ok "pre-push はルートに移れなければ止める（動かして確かめる）" || ng "ルートに移れないのに: rc=$rc $(head -2 "$T/r16b.out")"
# hooks_dir も C:/ 形式の core.hooksPath を絶対パスとして扱う
mkdir -p "$T/wingit2"
printf '#!/bin/sh\ncase " $* " in *" config "*hooksPath*) echo "C:/Users/u/.git-hooks"; exit 0 ;; esac\nexec "%s" "$@"\n' "$realgit16" > "$T/wingit2/git"; chmod +x "$T/wingit2/git"; printf '#!/bin/sh\necho MINGW64_NT-10.0\n' > "$T/wingit2/uname"; chmod +x "$T/wingit2/uname"   # Git for Windows の環境のふり
( cd "$T/r16a" && PATH="$T/wingit2:$PATH"; . "$here/reports-guard.sh"; [ "$(hooks_dir)" = "C:/Users/u/.git-hooks" ] ) && ok "hooks_dir も C:/ 形式を絶対パスとして扱う" || ng "hooks_dir が C:/ を相対パスと取り違えた: $(cd "$T/r16a" && PATH="$T/wingit2:$PATH"; . "$here/reports-guard.sh"; hooks_dir)"
# 一時ファイルの検査は、対象のファイルが無ければ通さない
! tmp_ok "$T/no-such-file.sh" && ok "一時ファイルの検査は、対象のファイルが無ければ通さない" || ng "無いファイルを通した"
# バックスラッシュ形式（C:\...）と UNC（\\server\...）も Windows の絶対パスとして扱い、区切りを / にそろえる
mkdir -p "$T/wingit3"
printf '#!/bin/sh\ncase " $* " in *" config "*hooksPath*) printf "%%s\\n" "C:\\\\Users\\\\u\\\\hooks"; exit 0 ;; esac\nexec "%s" "$@"\n' "$realgit16" > "$T/wingit3/git"; chmod +x "$T/wingit3/git"; printf '#!/bin/sh\necho MINGW64_NT-10.0\n' > "$T/wingit3/uname"; chmod +x "$T/wingit3/uname"   # Git for Windows の環境のふり
( cd "$T/r16a" && PATH="$T/wingit3:$PATH"; . "$here/reports-guard.sh"; [ "$(hooks_dir)" = "C:/Users/u/hooks" ] ) && ok "hooks_dir は C:\\ 形式も絶対パスとして扱う" || ng "C:\\ 形式: $(cd "$T/r16a" && PATH="$T/wingit3:$PATH"; . "$here/reports-guard.sh"; hooks_dir)"
mkdir -p "$T/wingit4"
printf '#!/bin/sh\ncase " $* " in *" config "*hooksPath*) printf "%%s\\n" "\\\\\\\\srv\\\\share\\\\hooks"; exit 0 ;; esac\nexec "%s" "$@"\n' "$realgit16" > "$T/wingit4/git"; chmod +x "$T/wingit4/git"; printf '#!/bin/sh\necho MINGW64_NT-10.0\n' > "$T/wingit4/uname"; chmod +x "$T/wingit4/uname"   # Git for Windows の環境のふり
( cd "$T/r16a" && PATH="$T/wingit4:$PATH"; . "$here/reports-guard.sh"; [ "$(hooks_dir)" = "//srv/share/hooks" ] ) && ok "hooks_dir は UNC 形式も絶対パスとして扱う" || ng "UNC 形式: $(cd "$T/r16a" && PATH="$T/wingit4:$PATH"; . "$here/reports-guard.sh"; hooks_dir)"
# 一時ファイルを作れないときは、escalation-check.sh の失敗と取り違えない文言で記録する
grep -q '一時ファイルを作れない' "$RR" && ok "一時ファイルを作れないときは、その旨を記録する" || ng "一時ファイルを作れないときの記録が無い"
# Windows でない環境では、C:/ の形は（c: という名前のディレクトリの下の）相対パスのまま扱う
mkdir -p "$T/winpath-only"; printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = --git-common-dir ] && { echo "C:/repo/.git"; exit 0; }; done\nexec "%s" "$@"\n' "$realgit16" > "$T/winpath-only/git"; chmod +x "$T/winpath-only/git"; printf '#!/bin/sh\necho Linux\n' > "$T/winpath-only/uname"; chmod +x "$T/winpath-only/uname"   # Windows でない環境のふり（Windows の上でも同じ結果になる）
( PATH="$T/winpath-only:$PATH"; . "$here/reports-guard.sh"; [ "$(abs_git_path "$T/r16a" --git-common-dir)" != "C:/repo/.git" ] ) && ok "Windows でなければ C:/ の形を絶対パスとみなさない" || ng "Windows でないのに C:/ を絶対パスとみなした"
echo "17. escalation-check.sh の秘密情報の判定（.env のテンプレートは外す）"
ESC="$here/escalation-check.sh"
sp17(){ python3 -I -c 'import json,sys; d=json.load(sys.stdin); print("\n".join(d["secret_paths"]))'; }
r17="$T/r17"; mkdir -p "$r17" && ( cd "$r17" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git checkout -qb feat ) >/dev/null 2>&1
( cd "$r17" && mkdir -p config deep && for f in .env.example .env.sample .env.template .env.dist config/.env.local.example \
    .env .env.local .env.production .env.example.local .env.examples deep/.env; do echo 'K=' > "$f"; done && G add -f . && G commit -qm envs ) >/dev/null 2>&1
out17="$(cd "$r17" && bash "$ESC" --base main 2>/dev/null)"
sec17="$(printf '%s' "$out17" | sp17 2>/dev/null)"
bad=""; for f in .env.example .env.sample .env.template .env.dist config/.env.local.example; do printf '%s\n' "$sec17" | grep -qxF -- "$f" && bad="$bad $f"; done
printf '%s' "$out17" | grep -q '"secret_paths"' && [ -z "$bad" ] && ok "テンプレート（.env.example / .sample / .template / .dist）は秘密情報にしない" || ng "テンプレートを秘密情報にした:$bad / $out17"
miss=""; for f in .env .env.local .env.production .env.example.local .env.examples deep/.env; do printf '%s\n' "$sec17" | grep -qxF -- "$f" || miss="$miss $f"; done
[ -n "$out17" ] && [ -z "$miss" ] && ok "本物の .env / .env.local / .env.production などは引き続き秘密情報にする" || ng "秘密情報から漏れた:$miss / $out17"
printf '%s' "$out17" | grep -qE 'A:path:[^"]*\.env(\.[^/"]*)?\.(example|sample|template|dist)"' && ok ".env のテンプレートは秘密情報から外しても、高リスクのパス（昇格）の判定には残す" || ng "昇格の判定から外れた: $out17"
# プロジェクトのルール（レビュー対象の木にある）からは除外を足せない。足せると、PR がガードを外せてしまう
mkdir -p "$r17/.ai-review"; printf 'secret_exempt .*\n' > "$r17/.ai-review/escalation-rules.local.txt"
sec17b="$(cd "$r17" && bash "$ESC" --base main 2>/dev/null | sp17 2>/dev/null)"
printf '%s\n' "$sec17b" | grep -qxF .env && printf '%s\n' "$sec17b" | grep -qxF .env.local && ok "プロジェクトのルールに secret_exempt を書いても効かない" || ng "プロジェクトのルールで秘密情報を外せた: $sec17b"
# プロジェクトが secret でテンプレートを明示したら、共通の除外より優先する（外部へ送らない指定を守る）
printf 'secret (^|/)\\.env\\.sample$\n' > "$r17/.ai-review/escalation-rules.local.txt"
sec17c="$(cd "$r17" && bash "$ESC" --base main 2>/dev/null | sp17 2>/dev/null)"
printf '%s\n' "$sec17c" | grep -qxF .env.sample && ! printf '%s\n' "$sec17c" | grep -qxF .env.example && ok "プロジェクトの secret で明示したテンプレートは秘密情報のまま（共通の除外より優先）" || ng "プロジェクトの secret 指定が共通の除外で消えた: $sec17c"
rm -rf "$r17/.ai-review"
# 共通ルールの secret_exempt が正規表現として壊れていたら、秘密情報を全部消さずに止める
bad17="$T/bad17-rules.txt"; { grep -v '^secret_exempt' "$here/../escalation-rules.txt"; printf 'secret_exempt (^|/\\.env\\.example$\n'; } > "$bad17"
out17e="$(cd "$r17" && bash "$ESC" --base main --rules "$bad17" 2>/dev/null)"; rc17e=$?
err17e="$(cd "$r17" && bash "$ESC" --base main --rules "$bad17" 2>&1 >/dev/null)"
[ $rc17e -eq 2 ] && printf '%s' "$out17e" | grep -q '"error"' && printf '%s' "$err17e" | grep -q 'secret_exempt' && ok "壊れた secret_exempt では秘密情報を消さずにエラーで止まり、stderr にも理由を出す" || ng "壊れた secret_exempt で止まらない: rc=$rc17e $out17e"
# プロジェクトのルールに書いた secret_exempt は無視し、そのことを stderr に出す
mkdir -p "$r17/.ai-review"; printf 'secret_exempt .*\n' > "$r17/.ai-review/escalation-rules.local.txt"
err17f="$(cd "$r17" && bash "$ESC" --base main 2>&1 >/dev/null)"
printf '%s' "$err17f" | grep -q 'secret_exempt' && ok "プロジェクトのルールの secret_exempt を無視したことを stderr に出す" || ng "無視したことが出ない: $err17f"
rm -rf "$r17/.ai-review"
# テンプレートを 1 つだけ変えた差分でも、高リスクのパス（昇格）の判定には残す
for f in .env.sample .env.template .env.dist config/.env.local.example; do
  r17d="$T/r17d-$(printf '%s' "$f" | tr '/.' '__')"; mkdir -p "$r17d"
  ( cd "$r17d" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git checkout -qb feat && mkdir -p config && echo 'K=' > "$f" && G add -f . && G commit -qm tpl ) >/dev/null 2>&1
  out17d="$(cd "$r17d" && bash "$ESC" --base main 2>/dev/null)"
  printf '%s' "$out17d" | grep -q '"escalate":true' && printf '%s' "$out17d" | grep -qF "A:path:$f" && ok "$f だけの差分でも昇格する" || ng "$f だけの差分で昇格しない: $out17d"
done
echo "18. Devin（SWE-2.1）"
# モデル名は定数 1 か所だけで決める（起動の行に書き込まない）
[ "$(grep -c '^DEVIN_MODEL="swe-2-1-high"$' "$RR")" = "1" ] && [ "$(grep -c '^DEVIN_DEEP_MODEL="swe-2-1-xhigh"$' "$RR")" = "1" ] && ok "Devin のモデルは DEVIN_MODEL / DEVIN_DEEP_MODEL の定数 1 か所" || ng "Devin のモデルの定数"
! grep -nE -- '--model "?swe-' "$RR" | grep -q . && ok "起動の行にモデル名を直に書かない" || ng "モデル名の直書き: $(grep -nE -- '--model "?swe-' "$RR")"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("[High] a.py:1 x", "block"),
    ("  * [high] a.py:1 x", "block"),
    ("## [High] a.py:1 x", "block"),
    ("`[Medium]` a.py:1 x", "must-address"),
    ("2) [LOW] a.py:1 x", "must-address"),
    ("**No problems found.**", "pass"),
    ("No problems found", "pass"),
    ("Nothing to report.", None),
    ("No problems found. But see below.", None),
    ("", None),
]
bad = [(t, gate.devin_verdict(t)[0], w) for t, w in cases if gate.devin_verdict(t)[0] != w]
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate.devin_verdict: 行頭の [High]/[Medium]/[Low]（大文字小文字・装飾を問わない）と「No problems found.」を読む" || ng "devin_verdict: $out"
grep -q '"devin-review", "devin-deep"' "$GP" && ok "gate.py は devin-review / devin-deep を読む" || ng "gate.py の DEVIN_REVIEWERS"
echo "19. Devin（2 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import json, sys
sys.path.insert(0, sys.argv[1])
import gate
src = '{\n // c1\n "a": "x//y /* no */", /* c2\n more */ "b": "q\\"//r", "c": 1 // tail\n}'
d = json.loads(gate.strip_json_comments(src))
print("ok" if d == {"a": "x//y /* no */", "b": 'q"//r', "c": 1} else d)
PY
)"
[ "$out" = "ok" ] && ok "gate.strip_json_comments: 文字列の外の // と /* */ だけを外す" || ng "strip_json_comments: $out"
! grep -nE '< "\$out/\$n\.cmd"|< "\$out/\$\{?n\}?\.cmd"' "$RR" | grep -q . && ! grep -n 'retry_cmd+=' "$RR" | grep -q 'cmd"' && ok "再実行は出力先の .cmd を読み戻さない（シェルの変数に持つ）" || ng ".cmd の読み戻し: $(grep -n '\.cmd' "$RR")"
echo "20. Devin（3 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys, time
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    # 行頭の段の行があっても、段に見える語が行の途中にあれば読めない出力にする（High の行があれば block）
    ("[Medium] a.py:1 x\nThis relates to the [High] issue at a.py:2.", "block"),
    ("[High] a.py:1 x\nSee also the [Medium] note.", "block"),
    # 集計の行（件数・none）は指摘として数えない
    ("No problems found.\n- High: 0\n- Medium: 0\n**Low:** none", "pass"),
    ("[Medium] a.py:3 x\n- High: 0", "must-address"),
    ("| High | 0 |\nNo problems found.", "pass"),
    ("High: a.py:1 SQL injection", "block"),
]
bad = [(t, gate.devin_verdict(t)[0], w) for t, w in cases if gate.devin_verdict(t)[0] != w]
t0 = time.time()
gate.devin_findings("[High] " + "a." * 200000)
gate.devin_verdict("[High] " + "a/" * 200000)
slow = time.time() - t0
print("ok" if not bad and slow < 2 else (bad, slow))
PY
)"
[ "$out" = "ok" ] && ok "gate.devin_verdict: 行の途中の段の語は読めない扱い（High なら block）、集計の行は数えない、長い行でも詰まらない" || ng "devin_verdict（3 回目）: $out"
printf '{"steps": [{"source": "agent", "model_name": "swe-2-1-high\\u001b[31m x;rm"}, {"source": "agent", "model_name": "%s"}]}\n' "$(printf 'm%.0s' $(seq 1 300))" > "$T/ex.json"
m="$(python3 -I "$GP" devin-models --export "$T/ex.json")"
case "$m" in *$'\033'*|*' '*|*';'*) ng "devin-models が制御文字・空白・記号をそのまま出す: $m" ;; *) [ ${#m} -le 220 ] && ok "devin-models はモデル名の文字を絞り、長さも切る" || ng "devin-models の長さ: ${#m}" ;; esac
echo "21. Devin（4 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
f = gate.devin_findings("[Medium] Dockerfile:12 runs as root")
if not f or f[0][2] != "Dockerfile" or f[0][3] != 12:
    bad.append(("loc", f))
for t, w in [("[Medium] a.py:1 x and also [High] b.py:2 y", "block"),
             ("No problems found.\n- [High]: 0\n- [Medium]: 0", "pass"),
             ("[Low] a.py:3 see (High) risk", "block")]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 拡張子の無いパスも位置にする、同じ行の後ろの段の語も見る、段付きの集計の行は読めない扱いにしない" || ng "gate（4 回目）: $out"
# Devin のシェルの git の門番（読み取りのサブコマンドだけ、書き出し・外部コマンドのオプションは拒む）
gw="$T/gw/git"; python3 -I "$GP" devin-gitwrap --dst "$gw" --git "$(command -v git)"
( cd "$T" && rm -rf gwr && git init -q gwr && cd gwr && echo a > a && git add a && git -c user.email=t@t -c user.name=t commit -qm a && "$gw" log -1 --oneline >/dev/null ) && ok "門番の git は log を通す" || ng "門番の git が log を通さない"
( cd "$T/gwr" && "$gw" diff --output="$T/gw-out.txt" HEAD >/dev/null 2>&1 ); [ ! -e "$T/gw-out.txt" ] && ok "門番の git は --output を拒む" || ng "門番の git が --output を通した"
for a in "commit -m x" "-c core.pager=cat log" "config user.name x" "log --ext-diff" "diff --no-index a b" "show --textconv HEAD"; do
  ( cd "$T/gwr" && "$gw" $a >/dev/null 2>&1 ) && ng "門番の git が「${a}」を通した" || ok "門番の git は「${a}」を拒む"
done
# 作業コピーの改ざんの検査（git を使わず os.walk と lstat で、.git も含めて種類と sha1 を取る）
mkdir -p "$T/mf/.git" "$T/mf/d"; echo a > "$T/mf/a"; echo g > "$T/mf/.git/config"; ln -s a "$T/mf/l"
python3 -I "$GP" devin-manifest --root "$T/mf" --save "$T/mf.json" && [ "$(python3 -I "$GP" devin-manifest --root "$T/mf" --compare "$T/mf.json")" = "match" ] && ok "manifest: 変わっていなければ match" || ng "manifest: match にならない"
echo b > "$T/mf/.git/config"; [ "$(python3 -I "$GP" devin-manifest --root "$T/mf" --compare "$T/mf.json")" = "changed" ] && ok "manifest: .git の中の変更も changed" || ng "manifest: .git の変更を見落とす"
echo g > "$T/mf/.git/config"; mkdir -p "$T/mf/.devin"; [ "$(python3 -I "$GP" devin-manifest --root "$T/mf" --compare "$T/mf.json")" = "changed" ] && ok "manifest: 増えたディレクトリも changed" || ng "manifest: 増えたものを見落とす"
rmdir "$T/mf/.devin"; mkfifo "$T/mf/d/p"; [ "$(python3 -I "$GP" devin-manifest --root "$T/mf" --compare "$T/mf.json")" = "unchecked" ] && ok "manifest: 普通のファイルとリンク以外は unchecked（FIFO を読まない）" || ng "manifest: FIFO の扱い"
echo "22. Devin Cloud の設定を読ませない"
echo '{"devin": {"org_id": "o"}}' > "$T/dcsrc.json"
python3 -I "$GP" devin-cfg --src "$T/dcsrc.json" --dst "$T/dc.json" --model m && python3 -c 'import json,sys;assert json.load(open(sys.argv[1]))["read_config_from"]["cloud"] is False' "$T/dc.json" 2>/dev/null && ok "devin-cfg は read_config_from の cloud も false にする" || ng "devin-cfg の cloud: $(cat "$T/dc.json")"
echo "23. Devin（5 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [
    ("No problems found.\nexample.py:12 — High: init fails", "block"),           # 行の途中の High:
    ("- **Severity:** High a.py:3 x", "block"),                                 # 装飾と空白の後の段
    ("🔴 [High] a.py:3 x", "block"),                                             # 行頭の絵文字の後の段（読めない形でも High は block）
    ("**1. [High]** a.py:3 x", "block"),
    ("See the [High] item above: a.py:1", "block"),                              # 行の途中の High は block（parse の項目付き）
    ("No problems found.\n- High: 1", "block"),                                  # 集計の行の件数が 1 以上
    ("No problems found.\n1. a.py:3 SQL injection", None),                       # 段の無い指摘の行
    ("No problems found.\n- High: 0", "pass"),
]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
f = gate.devin_findings("[Medium] Dockerfile:12 runs as root, see README.md:4")
if not f or (f[0][2], f[0][3]) != ("Dockerfile", 12):
    bad.append(("loc-first", f))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 行の途中の High: を見る、装飾のずれた High は block、段の無い指摘の行は読めない扱い、位置は段の直後を使う" || ng "gate（5 回目）: $out"
# 門番の git: 全オブジェクトの列挙と署名の検証（gpg を呼ぶ）を拒む
for a in "cat-file --batch-all-objects --batch-check" "log --all" "log --reflog" "log --show-signature -1" "log --format=%G? -1" "log --branches" "log --glob=refs/*"; do
  ( cd "$T/gwr" && "$gw" $a >/dev/null 2>&1 ) && ng "門番の git が「${a}」を通した" || ok "門番の git は「${a}」を拒む"
done
grep -q 'gpg.program=false' "$gw" && ok "門番の git は gpg を呼ばない設定で本物の git を動かす" || ng "門番の git の gpg の設定"
# 伏せるのは、認証のファイルのうちキー・トークンの値だけ（URL などは伏せない）
printf 'windsurf_api_key = "sk-ABCDEFGHIJKLMNOPQRSTUVWX"\napi_server_url = "https://server.example.invalid/api/v1"\n' > "$T/cr.toml"
printf 'see https://server.example.invalid/api/v1\n' > "$T/cr1.txt"; printf 'leak sk-ABCDEFGHIJKLMNOPQRSTUVWX\n' > "$T/cr2.txt"
python3 -I "$GP" devin-redact --secrets-from "$T/cr.toml" "$T/cr1.txt"; r1=$?
python3 -I "$GP" devin-redact --secrets-from "$T/cr.toml" "$T/cr2.txt"; r2=$?
[ $r1 -eq 0 ] && [ $r2 -eq 3 ] && ! grep -q sk-ABC "$T/cr2.txt" && ok "devin-redact はキーの値だけを伏せる（URL では切り替えない）" || ng "devin-redact: r1=$r1 r2=$r2 $(cat "$T/cr2.txt")"
# export に認証のファイルを読んだ記録があれば見つける
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"name": "read", "args": {"path": "/x/data/devin/credentials.toml"}}]}]}\n' > "$T/ex2.json"
python3 -I "$GP" devin-models --export "$T/ex2.json" --creds-name credentials.toml >/dev/null 2>&1; [ $? -eq 4 ] && ok "export に認証のファイルを読んだ記録があれば終了コード 4" || ng "export の認証の読み取り"
echo "24. Devin（6 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("[Low] config/high:12 Fix the typo.", "must-address"),          # 位置の中の high: を段として読み直さない
             ("[Medium] a.py:3 the impact is high: data loss", "must-address"),  # 段の行の後ろの散文の high: は数えない
             ("[Medium] a.py:3 x, see also [High] b.py:1", "block")]:            # 段の行の後ろの [High] は数える
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 段の行の後ろは、位置を除いた理由の部分の [High] などの形だけを見る" || ng "gate（6 回目）: $out"
# 門番の git: 呼び出し元の GIT_* を本物の git に渡さない
( cd "$T/gwr" && echo b > a && git add a && git -c user.email=t@t -c user.name=t commit -qm b )
( cd "$T/gwr" && GIT_EXTERNAL_DIFF="sh -c 'touch $T/ext-ran' --" "$gw" diff HEAD~1 HEAD >/dev/null 2>&1 ); [ ! -e "$T/ext-ran" ] && ok "門番の git は GIT_EXTERNAL_DIFF を渡さない" || ng "門番の git が GIT_EXTERNAL_DIFF で外部コマンドを動かした"
( cd "$T/gwr" && GIT_DIR=/nonexistent "$gw" log -1 --oneline >/dev/null 2>&1 ) && ok "門番の git は GIT_DIR を渡さない（コピーの .git を使う）" || ng "門番の git が GIT_DIR に従った"
# 禁止したオプションの省略形（cat-file・blame は parse-options で省略形を受け付ける）
for a in "cat-file --batch-check --batch-a" "cat-file --batch-check" "blame --cont a a" "blame --conte=a a" "log --out=x -1"; do
  ( cd "$T/gwr" && "$gw" $a </dev/null >/dev/null 2>&1 ) && ng "門番の git が「${a}」を通した" || ok "門番の git は「${a}」を拒む"
done
for a in "log --stat -1" "log --oneline -1" "diff --name-only HEAD~1 HEAD" "cat-file -p HEAD" "show --no-color HEAD"; do
  ( cd "$T/gwr" && "$gw" $a >/dev/null 2>&1 ) && ok "門番の git は「${a}」を通す" || ng "門番の git が「${a}」を拒んだ"
done
# export の認証の確認は、道具の呼び出しの引数だけを見る（道具の出力や本文に名前があるだけでは捨てない）
printf '{"steps": [{"source": "agent", "model_name": "m", "message": "see credentials.toml", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git diff"}}], "observation": "{\\"results\\": [{\\"content\\": \\"+ credentials.toml\\"}]}"}]}\n' > "$T/ex3.json"
python3 -I "$GP" devin-models --export "$T/ex3.json" --creds-name credentials.toml >/dev/null 2>&1; [ $? -eq 0 ] && ok "道具の出力や本文に認証のファイルの名前があるだけでは捨てない" || ng "export: 本文の名前で捨てた"
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"function_name": "read", "arguments": {"file_path": "/x/data/devin/credentials.toml"}}]}]}\n' > "$T/ex4.json"
python3 -I "$GP" devin-models --export "$T/ex4.json" --creds-name credentials.toml >/dev/null 2>&1; [ $? -eq 4 ] && ok "道具の引数に認証のファイルがあれば終了コード 4" || ng "export: 道具の引数の認証を見落とす"
# 伏せ字: 認証のファイルを読めなければ成功にしない。キーの名前に関係なく、長い値は伏せる（URL は除く）
python3 -I "$GP" devin-redact --secrets-from "$T/no-such.toml" "$T/cr1.txt" 2>/dev/null; rr=$?; [ $rr -ne 0 ] && [ $rr -ne 3 ] && ok "伏せ字: 認証のファイルを読めなければ成功にしない" || ng "伏せ字: 読めない認証で成功にした"
printf 'session_blob = "AbCdEfGhIjKlMnOpQrStUv0123"\nhost = "https://h.example.invalid/very/long/path"\n' > "$T/cr3.toml"; printf 'x AbCdEfGhIjKlMnOpQrStUv0123\n' > "$T/cr4.txt"
python3 -I "$GP" devin-redact --secrets-from "$T/cr3.toml" "$T/cr4.txt"; [ $? -eq 3 ] && ! grep -q AbCdEf "$T/cr4.txt" && ok "伏せ字: キーの名前に関係なく長い値を伏せる" || ng "伏せ字: $(cat "$T/cr4.txt")"
echo "25. Devin（7 回目の指摘）"
# 門番の git: 通常の diff・show・log -p がパッチを出す（diff.external を空にしない）
( cd "$T/gwr" && "$gw" diff HEAD~1 HEAD 2>&1 ) | grep -q '^+b' && ok "門番の git の diff HEAD~1 HEAD がパッチを出す" || ng "門番の git の diff がパッチを出さない: $( cd "$T/gwr" && "$gw" diff HEAD~1 HEAD 2>&1 | head -2)"
( cd "$T/gwr" && "$gw" show HEAD 2>&1 ) | grep -q '^+b' && ok "門番の git の show がパッチを出す" || ng "門番の git の show がパッチを出さない"
( cd "$T/gwr" && "$gw" log -p -1 2>&1 ) | grep -q '^+b' && ok "門番の git の log -p がパッチを出す" || ng "門番の git の log -p がパッチを出さない"
# 門番の git: textconv は既定で動かさない（.gitattributes の diff=x と設定の textconv）
( cd "$T/gwr" && git config diff.x.textconv "sh -c 'touch $T/tc-ran; cat \"\$0\"'" && echo '* diff=x' > .gitattributes && git add .gitattributes && git -c user.email=t@t -c user.name=t commit -qm attr && echo c > a && git -c user.email=t@t -c user.name=t commit -qam c )
for a in "show HEAD" "log -p -1" "diff HEAD~1 HEAD" "blame a"; do
  rm -f "$T/tc-ran"; ( cd "$T/gwr" && "$gw" $a >/dev/null 2>&1 ); [ ! -e "$T/tc-ran" ] && ok "門番の git の「${a}」は textconv を動かさない" || ng "門番の git の「${a}」が textconv を動かした"
done
( cd "$T/gwr" && git config --unset diff.x.textconv )
# 門番の git: alternates の先も含む全オブジェクトの列挙（rev-parse --disambiguate）を拒む
for a in "rev-parse --disambiguate=abcd" "rev-parse --disamb=abcd"; do
  ( cd "$T/gwr" && "$gw" $a >/dev/null 2>&1 ) && ng "門番の git が「${a}」を通した" || ok "門番の git は「${a}」を拒む"
done
# 門番の git: --git-dir・--work-tree を渡すと、作業コピーの中の素のリポジトリの形のディレクトリを git のディレクトリにしない
( cd "$T/gwr" && git init -q --bare evil )
gw2="$T/gw2/git"; python3 -I "$GP" devin-gitwrap --dst "$gw2" --git "$(command -v git)" --git-dir "$T/gwr/.git" --work-tree "$T/gwr"
g="$( cd "$T/gwr/evil" && "$gw2" rev-parse --absolute-git-dir 2>/dev/null )"
[ "$g" = "$(cd "$T/gwr/.git" && pwd -P)" ] || [ "$g" = "$T/gwr/.git" ] && ok "門番の git は素のリポジトリの形のディレクトリの中でも作業コピーの .git を使う" || ng "門番の git の git のディレクトリ: $g"
( cd "$T/gwr/evil" && "$gw2" log -1 --oneline >/dev/null 2>&1 ) && ok "門番の git（--git-dir 付き）は下のディレクトリでも log を通す" || ng "門番の git（--git-dir 付き）が log を通さない"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("No problems found.\n- High: 0 issues\n- Medium: None found\n- Low: 0 findings", "pass"),   # 件数 0 の集計の行
             ("High: no input validation at app.py:3", "block"),                                          # 「no …」の指摘は集計にしない
             ("[Medium] a.py:1 the parser treats `[High]` as a tag", "must-address"),                     # 引用された段の語は数えない
             ("[Medium] a.py:1 x\nnote: `(High)` is a literal", "must-address"),
             ("[Medium] a.py:1 x\nsee levels/high:12 for context", "must-address"),                       # 位置の中の high: は段にしない
             ("[Medium] a.py:1 x\nalso [High] b.py:2 y", "block")]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
f = gate.devin_findings("[High] src/auth/role checks.py:42 — role check skipped")
if not f or f[0][2] != "src/auth/role checks.py" or f[0][3] != 42:
    bad.append(("space path", f))
f = gate.devin_findings("[High] `src/auth/role checks.py:42` role check skipped")
if not f or f[0][2] != "src/auth/role checks.py":
    bad.append(("quoted space path", f))
f = gate.devin_findings("[High] app.py:11 SQL injection")
if not f or f[0][2] != "app.py":
    bad.append(("plain", f))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 件数 0 の集計・引用された段の語・位置の中の high: を数えず、空白を含むパスを保つ" || ng "gate（7 回目）: $out"
# 伏せ字: 認証のファイルが空でないのに伏せる値が 1 つも取れなければ、確かめられない（5）
printf 'token = ["shortval"]\n' > "$T/cr5.toml"; printf 'x\n' > "$T/cr6.txt"
python3 -I "$GP" devin-redact --secrets-from "$T/cr5.toml" "$T/cr6.txt" 2>/dev/null; [ $? -eq 5 ] && ok "伏せ字: 伏せる値が取れない認証のファイルは確かめられない（5）" || ng "伏せ字: 値の取れない認証のファイルで成功にした"
# 伏せ字: UTF-8 でないバイトを壊さない
printf 'api_key = "AbCdEfGhIjKlMnOpQrStUv0123"\n' > "$T/cr7.toml"; printf 'x \377 AbCdEfGhIjKlMnOpQrStUv0123\n' > "$T/cr8.txt"
python3 -I "$GP" devin-redact --secrets-from "$T/cr7.toml" "$T/cr8.txt"; [ "$(od -An -tx1 "$T/cr8.txt" | tr -d ' \n' | cut -c1-8)" = "7820ff20" ] && ok "伏せ字: UTF-8 でないバイトを残す" || ng "伏せ字のバイト: $(od -An -tx1 "$T/cr8.txt" | head -1)"
# 認証の確認: steps があるのに道具の呼び出しが 1 つも無い export は読めない扱い（1）
printf '{"steps": [{"source": "agent", "model_name": "m", "message": "x"}]}\n' > "$T/ex5.json"
python3 -I "$GP" devin-models --export "$T/ex5.json" --creds-name credentials.toml >/dev/null 2>&1; [ $? -eq 1 ] && ok "道具の呼び出しが無い export は確かめられない（1）" || ng "export: 道具の呼び出しが無いのに確かめたことにした"
# devin-cfg は --out を受け取らない（使っていない引数を残さない）
python3 -I "$GP" devin-cfg --src "$T/dcsrc.json" --dst "$T/dc2.json" --model m >/dev/null 2>&1 && ok "devin-cfg は --out 無しで動く" || ng "devin-cfg が --out を要る"
echo "26. Devin（8 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
# 括弧を含むパスを最後まで取る
for t, f in [("[High] src/auth/[id]/page.tsx:42 x", "src/auth/[id]/page.tsx"),
             ("[High] app/(group)/page.tsx:3 x", "app/(group)/page.tsx"),
             ("[Medium] (app.py:3) x", "app.py"),
             ("[Low] my_file.py:7 x", "my_file.py")]:
    r = gate.devin_findings(t)
    if not r or r[0][2] != f:
        bad.append((t, r))
# 見出しや「High severity:」で段を付けた出力は、読めない形の High（block）にする
for t, w in [("### High\n- app.py:11 SQL injection", "block"),
             ("### High Severity Issues\n- app.py:11 SQL injection", "block"),
             ("1. High severity: SQL injection in app.py:11", "block"),
             ("## Medium\n- app.py:3 x", None),
             ("No problems found.\n### Low-hanging fruit", "pass")]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 括弧を含むパスを最後まで取り、見出しや High severity: の段を読めない形の High にする" || ng "gate（8 回目）: $out"
# 認証の確認: 引数（arguments / args）を持たない道具の呼び出しは確かめられない（1）
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"function_name": "read", "input": {"file_path": "/x/data/devin/credentials.toml"}}]}]}\n' > "$T/ex6.json"
python3 -I "$GP" devin-models --export "$T/ex6.json" --creds-name credentials.toml >/dev/null 2>&1; [ $? -eq 1 ] && ok "引数の形が分からない道具の呼び出しは確かめられない（1）" || ng "export: 引数の無い呼び出しを確かめたことにした"
# 認証の確認: データのディレクトリを指す呼び出しも跡にする（ファイル名を含まない grep など）
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"function_name": "grep", "arguments": {"path": "/tmp/x/data/devin", "pattern": "token"}}]}]}\n' > "$T/ex7.json"
python3 -I "$GP" devin-models --export "$T/ex7.json" --creds-name credentials.toml --creds-name /tmp/x/data >/dev/null 2>&1; [ $? -eq 4 ] && ok "データのディレクトリを指す呼び出しも認証に触れた跡にする（4）" || ng "export: データのディレクトリの grep を見落とす"
# 認証の確認: export のどこか（道具の出力を含む）に認証の値があれば跡にする
printf 'api_key = "AbCdEfGhIjKlMnOpQrStUv0123"\n' > "$T/cr9.toml"
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git log"}}], "observation": "AbCdEfGhIjKlMnOpQrStUv0123"}]}\n' > "$T/ex8.json"
python3 -I "$GP" devin-models --export "$T/ex8.json" --creds-name credentials.toml --secrets-from "$T/cr9.toml" >/dev/null 2>&1; [ $? -eq 4 ] && ok "export に認証の値があれば認証に触れた跡にする（4）" || ng "export: 道具の出力の認証の値を見落とす"
python3 -I "$GP" devin-models --export "$T/ex3.json" --creds-name credentials.toml --secrets-from "$T/cr9.toml" >/dev/null 2>&1; [ $? -eq 0 ] && ok "認証の値が無い export は通す" || ng "export: 認証の値が無いのに捨てた"
python3 -I "$GP" devin-models --export "$T/ex3.json" --creds-name credentials.toml --secrets-from "$T/no-such.toml" >/dev/null 2>&1; [ $? -eq 1 ] && ok "認証のファイルを読めなければ export を確かめられない（1）" || ng "export: 読めない認証で通した"
# 捨てた出力の段だけを数える（本文は出さない）
printf '[High] a.py:1 x\n[Medium] b.py:2 y\n' > "$T/disc.md"
[ "$(python3 -I "$GP" devin-count --file "$T/disc.md")" = "high=1 medium=1 low=0 loose=0 loose_high=0 unlabeled=0 unreadable=0 security=0" ] && ok "devin-count は段の数だけを出す" || ng "devin-count: $(python3 -I "$GP" devin-count --file "$T/disc.md")"
echo "27. Devin（9 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
fenced = "```\n[High] app.py:11 SQL injection\n```"
if gate.devin_verdict(fenced)[0] != "block":
    bad.append(("fenced verdict", gate.devin_verdict(fenced)[0]))
if not gate.devin_findings(fenced):
    bad.append("fenced findings")
# フェンスの外に読める行があっても、フェンスの中の段の行は位置が無くても数える（例に見えても、フェンスの有無で
# 重さを変えない。38 周目の指摘で、以前の「例のコードとして読まない」を改めた）
if gate.devin_verdict("No problems found.\n```\n[High] example\n```")[0] != "block":
    bad.append("fence example")
# Devin のコピーの絶対パスはリポジトリからの相対パスにする
p = gate._repo_path("/var/x/ai-review-devin.123.AbC/ai-review-copy.123.devin-review/.github/workflows/b.yml")
if p != ".github/workflows/b.yml":
    bad.append(("abs path", p))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 全体をフェンスで囲んだ Devin の出力も読み、Devin のコピーの絶対パスを相対パスにする" || ng "gate（9 回目）: $out"
# 伏せる値: キーに関係なく拾う長い値から、メールアドレス・日時・UUID の形は外す
printf 'email = "someone.long@example.invalid"\nexpires_at = "2026-12-07T21:00:00+09:00"\nuser_id = "123e4567-e89b-12d3-a456-426614174000"\napi_key = "AbCdEfGhIjKlMnOpQrStUv0123"\n' > "$T/cr10.toml"
printf 'Author: someone.long@example.invalid 2026-12-07T21:00:00+09:00 123e4567-e89b-12d3-a456-426614174000\n' > "$T/cr11.txt"
python3 -I "$GP" devin-redact --secrets-from "$T/cr10.toml" "$T/cr11.txt"; [ $? -eq 0 ] && ok "伏せ字: メールアドレス・日時・UUID の形の値は伏せない" || ng "伏せ字: 秘密でない形の値を伏せた: $(cat "$T/cr11.txt")"
# 認証の確認: 名前の照合は devin/credentials.toml（大文字小文字を問わない）。検索語や別のツールの credentials.toml では捨てない
for c in '{"function_name": "grep", "arguments": {"pattern": "credentials.toml", "path": "."}}:0' '{"function_name": "read", "arguments": {"file_path": "/h/.cargo/credentials.toml"}}:0' '{"function_name": "read", "arguments": {"file_path": "../data/DEVIN/Credentials.TOML"}}:4'; do
  printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [%s]}]}\n' "${c%:*}" > "$T/ex9.json"
  python3 -I "$GP" devin-models --export "$T/ex9.json" --creds-name devin/credentials.toml >/dev/null 2>&1; rc=$?
  [ "$rc" = "${c##*:}" ] && ok "認証の名前の照合（${c##*:}）: ${c%%, \"arguments\"*}" || ng "認証の名前の照合: rc=$rc ${c%:*}"
done
echo "28. Devin（10 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
r = gate.devin_findings("| Severity: Medium | auth/check.py:10 | x |")
if not r or r[0][2] != "auth/check.py":
    bad.append(("table path", r))
for t, w in [("[Critical] app.py:12 command injection\n[Low] b.py:3 typo", "block"),   # High に寄せる語
             ("[P0] app.py:12 x\n[Low] b.py:3 typo", "block"),
             ("**Blocker**: app.py:12 x\n[Low] b.py:3 typo", "block"),
             ("| app.py:12 | High | x |\n[Low] b.py:3 typo", "block"),                  # 表の 2 列目の段
             ("Severity High - app.py:12 x\n[Low] b.py:3 typo", "block")]:               # コロンの無い severity High
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 表のセル区切りを外してパスを読み、Critical・P0・Blocker・表の 2 列目・severity High を High の段にする" || ng "gate（10 回目）: $out"
echo "29. Devin（11 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
# ファイル名の一部の _ や [ を削らない（対になった装飾だけを外す）
for t, f in [("[Medium] _config.py:12 x", "_config.py"),
             ("[Medium] `[slug]/page.tsx:12` x", "[slug]/page.tsx"),
             ("[Medium] __init__.py:3 x", "__init__.py"),
             ("[Medium] **app.py:3** x", "app.py"),
             ("[Medium] (app.py:3) x", "app.py"),
             ("[Medium] [app.py:3] x", "app.py"),
             ("| Severity: Medium | auth/check.py:10 | x |", "auth/check.py"),
             ("[High] src/auth/role checks.py:42 — x", "src/auth/role checks.py")]:
    r = gate.devin_findings(t)
    if not r or r[0][2] != f:
        bad.append((t, r))
# フェンスの外に読める指摘があっても、フェンスの中の path:line を伴う段の行は数える（High なら BLOCK）
for t, w in [("[Medium] a.py:1 x\n```\n[High] b.py:2 SQL injection\n```", "block"),
             ("No problems found.\n```\n[High] a.js:1 例\n```", "block")]:   # 外が No problems found. でも、中の位置付きの High は矛盾として重い側に倒す
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: パスの先頭の _ や [ を残し、フェンスの中の指摘の行も数える" || ng "gate（11 回目）: $out"
# 作業コピーの一覧は sha256
mkdir -p "$T/mf2"; echo a > "$T/mf2/a"; python3 -I "$GP" devin-manifest --root "$T/mf2" --save "$T/mf2.json"
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));assert len(d["a"][1])==64, d' "$T/mf2.json" 2>/dev/null && ok "作業コピーの一覧は sha256 で比べる" || ng "manifest のハッシュ: $(cat "$T/mf2.json")"
# 伏せ字・認証の確認: 認証のファイルを複数（更新の前の写しと今のもの）渡せる
printf 'api_key = "OldOldOldOldOldOldOld0123"\n' > "$T/cr12.toml"; printf 'api_key = "NewNewNewNewNewNewNew0123"\n' > "$T/cr13.toml"
printf 'x OldOldOldOldOldOldOld0123\n' > "$T/cr14.txt"
python3 -I "$GP" devin-redact --secrets-from "$T/cr13.toml" --secrets-from "$T/cr12.toml" "$T/cr14.txt"; [ $? -eq 3 ] && ! grep -q OldOld "$T/cr14.txt" && ok "伏せ字: 更新の前の認証の値も伏せる" || ng "伏せ字（更新前）: $(cat "$T/cr14.txt")"
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git log"}}], "observation": "OldOldOldOldOldOldOld0123"}]}\n' > "$T/ex10.json"
python3 -I "$GP" devin-models --export "$T/ex10.json" --creds-name x --secrets-from "$T/cr13.toml" --secrets-from "$T/cr12.toml" >/dev/null 2>&1; [ $? -eq 4 ] && ok "export に更新の前の認証の値があっても跡にする" || ng "export: 更新の前の値を見落とす"
# 認証の名前の照合: data/devin/credentials.toml だけ（tools/devin/credentials.toml では捨てない）
printf '{"steps": [{"source": "agent", "model_name": "m", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git diff -- tools/devin/credentials.toml"}}]}]}\n' > "$T/ex11.json"
python3 -I "$GP" devin-models --export "$T/ex11.json" --creds-name data/devin/credentials.toml >/dev/null 2>&1; [ $? -eq 0 ] && ok "別の場所の devin/credentials.toml では捨てない" || ng "export: tools/devin/credentials.toml で捨てた"
# escalation-check --local: ステージ済みだけの追加行も内容の判定に入れる
r29="$T/r29"; mkdir -p "$r29" && ( cd "$r29" && git init -q -b main && echo x > a.js && G add . && G commit -qm init && echo 'eval(input)' >> a.js && G add a.js && git checkout -- a.js 2>/dev/null; echo x > a.js ) >/dev/null 2>&1
( cd "$r29" && bash "$ESC" --local 2>/dev/null ) | grep -q 'eval' && ok "--local の判定は、ステージ済みだけの追加行も内容の判定に入れる" || ng "ステージ済みの追加行: $( cd "$r29" && bash "$ESC" --local 2>/dev/null)"
echo "30. Devin（12 回目の指摘）"
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
r = gate.devin_findings("**[Medium]** auth/(group)/check.py:3 x")
print("ok" if r and r[0][2] == "auth/(group)/check.py" else r)
PY
)"
[ "$out" = "ok" ] && ok "gate: 段の閉じ側の装飾（**）を外してからパスを読む" || ng "gate（12 回目）: $out"
# escalation-check --local: 日本語の名前のディレクトリのステージ済みの .env も、引用を解いたパスで秘密情報にする
r30="$T/r30"; mkdir -p "$r30/日本" && ( cd "$r30" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && printf 'K=1\n' > 日本/.env && G add -f 日本/.env ) >/dev/null 2>&1
( cd "$r30" && bash "$ESC" --local 2>/dev/null ) | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert "日本/.env" in d["secret_paths"], d' 2>/dev/null && ok "--local の判定は、日本語の名前のステージ済みの .env も秘密情報にする" || ng "日本語の .env: $( cd "$r30" && bash "$ESC" --local 2>/dev/null)"
# escalation-check --local: ステージで消した HEAD の行を、作業ツリーで戻しても「追加」と数えない
r31="$T/r31"; mkdir -p "$r31" && ( cd "$r31" && git init -q -b main && printf 'a\neval(x)\n' > a.js && G add . && G commit -qm init && printf 'a\n' > a.js && G add a.js && printf 'a\neval(x)\n' > a.js ) >/dev/null 2>&1
( cd "$r31" && bash "$ESC" --local 2>/dev/null ) | grep -q 'eval' && ng "--local の判定が、HEAD にもとからある行を追加と数えた: $( cd "$r31" && bash "$ESC" --local 2>/dev/null)" || ok "--local の判定は、HEAD にもとからある行を追加と数えない"
echo "31. Devin（13 回目の指摘）"
# escalation-check: 日本語の名前の未追跡の .env（--local）とコミット済みの .env（branch）も秘密情報にする
r32="$T/r32"; mkdir -p "$r32/設定" && ( cd "$r32" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && printf 'K=1\n' > 設定/.env ) >/dev/null 2>&1
( cd "$r32" && bash "$ESC" --local 2>/dev/null ) | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert "設定/.env" in d["secret_paths"], d' 2>/dev/null && ok "--local の判定は、日本語の名前の未追跡の .env も秘密情報にする" || ng "未追跡の日本語の .env: $( cd "$r32" && bash "$ESC" --local 2>/dev/null)"
( cd "$r32" && git checkout -qb feat && G add -f 設定/.env && G commit -qm env ) >/dev/null 2>&1
( cd "$r32" && bash "$ESC" --base main 2>/dev/null ) | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert "設定/.env" in d["secret_paths"], d' 2>/dev/null && ok "branch の判定は、日本語の名前のコミット済みの .env も秘密情報にする" || ng "branch の日本語の .env: $( cd "$r32" && bash "$ESC" --base main 2>/dev/null)"
# escalation-check --local: 空白を含む別々のファイルの追加行を、同じファイルとしてまとめない
r33="$T/r33"; mkdir -p "$r33/docs" && ( cd "$r33" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && seq 1 600 > "docs/User Guide.md" && seq 1 600 > "docs/User Manual.md" && G add docs ) >/dev/null 2>&1
( cd "$r33" && bash "$ESC" --local 2>/dev/null ) | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert d["added"]>=1200, d' 2>/dev/null && ok "--local の追加行の件数は、空白を含むパスを別々のファイルとして数える" || ng "空白を含むパスの件数: $( cd "$r33" && bash "$ESC" --local 2>/dev/null)"
echo "32. Devin（14 回目の指摘）"
# escalation-check: 一覧を取る git が失敗したら、空の一覧から「秘密情報なし」を返さずに判定失敗にする
r34="$T/r34"; mkdir -p "$r34" && ( cd "$r34" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git checkout -qb feat && printf 'K=1\n' > .env && printf 'K=2\n' > .env.local && G add -f .env.local && G commit -qm env && printf 'K=3\n' > .env.production && G add -f .env.production ) >/dev/null 2>&1
realgit34="$(command -v git)"
for sub in "diff" "ls-files"; do
  fb34="$T/gitfail-$sub"; mkdir -p "$fb34"
  printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = "%s" ] && { echo "fatal: index file corrupt" >&2; exit 128; }; done\nexec "%s" "$@"\n' "$sub" "$realgit34" > "$fb34/git"; chmod +x "$fb34/git"
  for m in --local "--base main"; do
    o34="$(cd "$r34" && PATH="$fb34:$PATH" bash "$ESC" $m 2>/dev/null)"; rc34=$?
    if [ "$m" = "--base main" ] && [ "$sub" = "ls-files" ]; then continue; fi   # branch の判定は ls-files で一覧を取らない
    [ $rc34 -eq 2 ] && printf '%s' "$o34" | grep -q '"error"' && ! printf '%s' "$o34" | grep -q '"secret_paths"' && ok "escalation-check ${m}: git ${sub} が失敗したら判定失敗（error）を返す" || ng "git ${sub} の失敗（${m}）: rc=$rc34 $o34"
  done
done
# gate: 行頭の [Medium] の後ろの、同じ行の [Critical] / [P1] も High として数える（コードの引用は数えない）
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("[Medium] a.py:1 検証していない [Critical] b.py:2 SQL injection", "block"),
             ("[Medium] a.py:1 検証していない [P1] b.py:2 認証の抜け", "block"),
             ("[Low] a.py:1 typo (Blocker) b.py:2 x", "block"),
             ("[Medium] a.py:1 `[Critical]` という印を出力している", "must-address")]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY
)"
[ "$out" = "ok" ] && ok "gate: 行頭の段の後ろの、同じ行の Critical・P1 も High として数える" || ng "gate（14 回目・同じ行の High 相当）: $out"
# gate: 捨てた Devin の出力が、段の無い path:line の行だけでも、原文を確かめる項目を残す
d="$T/dv-unl"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf -- '- src/a.py:3 入力を検証していない\n' > "$d/devin-review.failed.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="discarded:devin-review" for i in d["auto_items"]), d' 2>/dev/null && ok "捨てた Devin の出力の段の無い path:line の行も、確かめる項目にする" || ng "dv-unl: $(python3 "$GP" summary --run "$d")"
# run-reviews.sh: 作業コピーの一覧（ハッシュ）は、どのレビュアーを起動するより前に取る（起動済みの上限の時間を測れなくしない）
python3 -I - "$RR" <<'PY' && ok "作業コピーの一覧は、全員を起動する前に取る" || ng "作業コピーの一覧を、レビュアーを起動した後に取っている"
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r"^launch_devin\(\) \{\n(.*?)^\}", s, re.S | re.M)
assert m and "devin-manifest" not in m.group(1), "launch_devin の中で一覧を取っている"
blk = s[s.index("prep_devin devin-review "):]
blk = blk[:blk.index("\nfi\n")]
first_start = min(blk.index(k) for k in ("start_own own-review ", "launch_devin devin-review"))
for n in ("devin-review", "devin-deep"):
    assert blk.index("seal_devin " + n) < first_start, n
PY
echo "33. Devin（15 回目の指摘）"
# escalation-check --local: まだコミットの無いリポジトリでは空の木と比べる（判定失敗にしない）
r35="$T/r35"; mkdir -p "$r35" && ( cd "$r35" && git init -q -b main && echo 'eval(x)' > a.js && G add a.js && printf 'K=1\n' > .env ) >/dev/null 2>&1
o35="$(cd "$r35" && bash "$ESC" --local 2>/dev/null)"; rc35=$?
[ $rc35 -eq 0 ] && printf '%s' "$o35" | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert ".env" in d["secret_paths"] and d["files"]==2 and any("eval" in r for r in d["reasons"]), d' 2>/dev/null && ok "--local の判定は、コミットの無いリポジトリでは空の木と比べる" || ng "コミットの無いリポジトリ: rc=$rc35 $o35"
# gate: 本文を捨てた出力（DISCARDED）でも、段の無い path:line の行（unlabeled）を数え、確かめる項目を残す
printf -- '- src/a.py:3 入力を検証していない\n' > "$T/unl15.md"
python3 -I "$GP" devin-count --file "$T/unl15.md" | grep -q 'unlabeled=1' && ok "devin-count は段の無い path:line の行（unlabeled）も数える" || ng "devin-count: $(python3 -I "$GP" devin-count --file "$T/unl15.md")"
d="$T/dv-disc-unl"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf 'started devin-review pid=1\nDISCARDED devin-review high=0 medium=0 low=0 loose=0 loose_high=0 unlabeled=1\nFALLBACK devin-review -> codex-review (会話の記録（export）が無いか読めず)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="discarded:devin-review" for i in d["auto_items"]), d' 2>/dev/null && ok "本文を捨てた出力の段の無い path:line の行も、確かめる項目にする" || ng "dv-disc-unl: $(python3 "$GP" summary --run "$d" | head -c 400)"
# gate: フェンスの中の、位置付きの [Critical]・[P1] も BLOCK にする（フェンスの外に段の行があるとき）
out="$(python3 -I - "$here" <<'PY2' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("[Low] a.py:1 typo\n```\n[Critical] b.py:2 SQL injection\n```", "block"),
             ("[Low] a.py:1 typo\n```\n[P1] b.py:2 認証の抜け\n```", "block"),
             ("No problems found.\n```\n[Critical] a.js:1 例\n```", "block")]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY2
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の位置付きの Critical・P1 も BLOCK にする" || ng "gate（15 回目・フェンスの中の High 相当）: $out"
# 門番の git: 作業コピーの外のパス（暗黙の no-index・-O・--ignore-revs-file など）を拒む
echo out > "$T/outside15.txt"; ln -sf "$T/outside15.txt" "$T/gwr/lnk15"
for a in "diff $T/outside15.txt a" "diff /dev/null $T/outside15.txt" "diff lnk15 a" "log -O$T/outside15.txt -1" "log -O $T/outside15.txt -1" "show --orderfile=$T/outside15.txt" "blame --ignore-revs-file=$T/outside15.txt a" "blame --ignore-revs-file $T/outside15.txt a" "blame -S $T/outside15.txt a"; do
  e15="$( cd "$T/gwr" && "$gw2" $a 2>&1 >/dev/null )"; rc15=$?
  [ $rc15 -ne 0 ] && printf '%s' "$e15" | grep -q 'outside the review copy' && ok "門番の git は作業コピーの外を読む「${a}」を拒む" || ng "門番の git が作業コピーの外を読む「${a}」を拒まない: rc=$rc15 $e15"
done
rm -f "$T/gwr/lnk15"
for a in "diff HEAD -- ." "log -1 --oneline -- ." "diff --cached" "blame -L1,1 a"; do
  ( cd "$T/gwr" && "$gw2" $a >/dev/null 2>&1 ) && ok "門番の git は作業コピーの中の「${a}」を通す" || ng "門番の git が「${a}」を通さない"
done
echo "34. Devin（16 回目の指摘）"
# gate: 段の無い path:line の行に、単語の high・critical・blocker・p0・p1 があれば High とみなす。見出しの段もその下の位置付きの行に効かせる
out="$(python3 -I - "$here" <<'PY2' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("- app.py:11 - High - SQL injection", "block"),
             ("High priority: SQL injection at app.py:11", "block"),
             ("Critical — app.py:11 認証の抜け", "block"),
             ("- app.py:11 blocker: 入力を検証していない", "block"),
             ("[Low] a.py:1 typo\n### Critical\n- b.py:2 SQL injection", "block"),
             ("[Low] a.py:1 typo\n## P1\n- b.py:2 認証の抜け", "block"),
             ("No problems found.\nChecked auth.py:42 — highly robust", None),
             ("- app.py:11 the `high` flag is unused", None)]:
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY2
)"
[ "$out" = "ok" ] && ok "gate: 段の無い位置付きの行の High 相当の単語と、見出しの段を High とみなす" || ng "gate（16 回目・単語と見出し）: $out"
printf -- '- app.py:11 - High - SQL injection\n' > "$T/w16.md"
python3 -I "$GP" devin-count --file "$T/w16.md" | grep -q 'loose_high=1' && ok "devin-count（DISCARDED）も、段の無い位置付きの行の High の単語を High に数える" || ng "devin-count（16 回目）: $(python3 -I "$GP" devin-count --file "$T/w16.md")"
d="$T/dv-head16"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf '[Low] a.py:1 typo\n### Critical\n- b.py:2 SQL injection\n' > "$d/devin-review.failed.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="block", d' 2>/dev/null && ok "捨てた出力（.failed.md）の見出し Critical の下の指摘も BLOCK にする" || ng "dv-head16: $(python3 "$GP" summary --run "$d" | head -c 300)"
# gate: 段の直後の、ルート直下の空白を含むファイル名（実在するもの）を切り詰めない
r36="$T/r36"; mkdir -p "$r36" && ( cd "$r36" && git init -q -b main && echo 'FROM x' > "Dockerfile production" ) >/dev/null 2>&1
out="$(cd "$r36" && python3 -I - "$here" <<'PY2' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("[Medium] Dockerfile production:12 root で動かしている", "Dockerfile production"),
             ("[High] SQL injection in app.py:11", "app.py")]:
    r = gate.devin_findings(t)
    if not r or r[0][2] != w:
        bad.append((t, r))
print("ok" if not bad else bad)
PY2
)"
[ "$out" = "ok" ] && ok "gate: ルート直下の空白を含む実在のファイル名を切り詰めない" || ng "gate（16 回目・空白を含むルートのパス）: $out"
echo "35. Devin（17 回目の指摘）"
# gate: 段の付いた行の後半の別の段（[High]・(High) など）を、パスの読み取りで飲み込まずに数える。フェンスの中の段の行も同じ
out="$(python3 -I - "$here" <<'PY2' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("[Medium] Race in cache; [High] SQL injection in src/db/query.py:42", "block"),
             ("[Low] typo; (High) command injection in src/x.py:3", "block"),
             ("[Low] a.py:1 x\n```\n[Medium] b.py:2 y; [Critical] c/d.py:3 z\n```", "block"),
             ("```\n[Medium] a.py:1 入力を検証していない\n```", "must-address")]:
    v, lv = gate.devin_verdict(t)
    if v != w or (w == "must-address" and lv["loose"]):
        bad.append((t, v, w, lv["loose"]))
for t, f in [("[High] SQL injection in src/app.py:11", "src/app.py"),
             ("[High] src/auth/role checks.py:42 — x", "src/auth/role checks.py")]:
    r = gate.devin_findings(t)
    if not r or r[0][2] != f:
        bad.append((t, r))
print("ok" if not bad else bad)
PY2
)"
[ "$out" = "ok" ] && ok "gate: 段の行の後半の別の段を数え、理由の文をパスにせず、全体がフェンスの回答を二重に数えない" || ng "gate（17 回目）: $out"
# 門番の git: 重ねた短いオプション（-pO<path>・-wS<path>）と、サブディレクトリからの相対の値でも作業コピーの外を拒む
mkdir -p "$T/gwr/sub17"
for a in "log -pO$T/outside15.txt -1" "blame -wS$T/outside15.txt a" "diff -RO$T/outside15.txt HEAD"; do
  e17="$( cd "$T/gwr" && "$gw2" $a 2>&1 >/dev/null )"
  printf '%s' "$e17" | grep -q 'outside the review copy' && ok "門番の git は重ねた短いオプション「${a}」でも外を拒む" || ng "門番の git が「${a}」を拒まない: $e17"
done
cp "$T/outside15.txt" "$T/outside17.txt"
e17="$( cd "$T/gwr/sub17" && "$gw2" blame -S ../outside17.txt a 2>&1 >/dev/null )"
printf '%s' "$e17" | grep -q 'outside the review copy' && ok "門番の git は作業ツリーの直下から解決した値でも外を拒む" || ng "門番の git がサブディレクトリからの -S ../ を拒まない: $e17"
# escalation-check: --head で判定する HEAD を指定できる（元の作業ツリーの HEAD が途中で変わっても、レビューする SHA で判定する）
r37="$T/r37"; mkdir -p "$r37" && ( cd "$r37" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git checkout -qb feat && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && git checkout -q main ) >/dev/null 2>&1
h37="$(cd "$r37" && git rev-parse feat)"
( cd "$r37" && bash "$ESC" --base main --head "$h37" 2>/dev/null ) | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check --head で、今の HEAD でなく指定した SHA を判定する" || ng "--head: $( cd "$r37" && bash "$ESC" --base main --head "$h37" 2>&1)"
# 一時フォルダの祖先の検査: 書き込みのビットに加えて、所有者が実行ユーザーか root であることも確かめる
# 祖先まで安全な場所で試す（TMPDIR が共有の /tmp なら、利用者専用の場所を探す）
own17=""; for b in "$T" "${XDG_RUNTIME_DIR:-}" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" "$HOME"; do
  [ -n "$b" ] && [ -d "$b" ] && python3 -I "$GP" devin-tmp-check --path "$b" >/dev/null 2>&1 && { own17="$(mktemp -d "${b%/}/own17.XXXXXX")"; break; }
done
[ -n "$own17" ] || own17="$T/own17"; mkdir -p "$own17/a"; chmod 700 "$own17" "$own17/a"
out="$(python3 -I - "$here" "$own17/a" <<'PY2' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
p = sys.argv[2]
ok1 = gate.devin_tmp_unsafe(p) is None              # 自分の持ち物で他人が書けない
real = gate.os.getuid
gate.os.getuid = lambda: real() + 12345             # 別の利用者として見ると、自分の持ち物の祖先は危ない
ok2 = gate.devin_tmp_unsafe(p) is not None
print("ok" if ok1 and ok2 else (ok1, ok2))
PY2
)"
[ "$out" = "ok" ] && ok "一時フォルダの祖先は、所有者が実行ユーザーか root かも確かめる" || ng "devin_tmp_unsafe: $out"
case "$own17" in "$T"/*) ;; *) rm -rf "$own17" ;; esac
echo "36. Devin（18 回目の指摘）"
# gate: フェンスの中の位置付きの指摘にも、明示の段と見出しの段を当てる（外が No problems found. でも、中の High は重い側に倒す）。
# フェンスの内外は 1 つの規則（開いた種類の印でだけ閉じる）で分ける
out="$(python3 -I - "$here" <<'PY2' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
for t, w in [("No problems found.\n```\n[High] app.py:3 SQL injection\n```", "block"),
             ("[Low] a.py:1 typo\n```\n### Critical\n- b.py:2 SQL injection\n```", "block"),
             ("[Medium] a.py:1 race\n```text\n~~~\n[High] b.py:2 SQL injection\n```", "block"),
             ("No problems found.\n```\n[High] example\n```", "block")]:   # 38 周目に pass から改めた
    v = gate.devin_verdict(t)[0]
    if v != w:
        bad.append((t, v, w))
print("ok" if not bad else bad)
PY2
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の位置付きの指摘にも明示の段と見出しの段を当て、内外を 1 つの規則で分ける" || ng "gate（18 回目）: $out"
# escalation-check: ファイルごとの差分は、パスを文字どおりに扱う（a* が秘密情報の a.pem に当たらない）
r38="$T/r38"; mkdir -p "$r38" && ( cd "$r38" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && printf 'eval(TOPSECRET12345)\n' > a.pem && printf 'hello\n' > 'a*' && G add -f a.pem 'a*' ) >/dev/null 2>&1
o38="$(cd "$r38" && bash "$ESC" --local 2>/dev/null)"
printf '%s' "$o38" | grep -q '"secret_paths":\["a.pem"\]' && ! printf '%s' "$o38" | grep -q TOPSECRET12345 && ok "escalation-check: ファイルごとの差分でパスを文字どおりに扱い、秘密情報の中身を理由に載せない" || ng "literal pathspec: $o38"
# escalation-check: 引用符・バックスラッシュを含む名前も、引用を解いた名前で秘密情報にする
r39="$T/r39"; mkdir -p "$r39" && ( cd "$r39" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && echo k > 'my "prod".pem' && git checkout -qb feat && echo k > 'b\x.pem' && G add -f 'b\x.pem' && G commit -qm b ) >/dev/null 2>&1
o39="$(cd "$r39" && bash "$ESC" --local 2>/dev/null)"
printf '%s' "$o39" | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert "my \"prod\".pem" in d["secret_paths"], d' 2>/dev/null && ok "--local の判定は、引用符を含む名前も秘密情報にする" || ng "引用符を含む名前（--local）: $o39"
o39b="$(cd "$r39" && bash "$ESC" --base main 2>/dev/null)"
printf '%s' "$o39b" | python3 -I -c 'import json,sys;d=json.load(sys.stdin);assert "b\\x.pem" in d["secret_paths"], d' 2>/dev/null && ok "branch の判定は、バックスラッシュを含む名前も秘密情報にする" || ng "バックスラッシュを含む名前（branch）: $o39b"
if [ -n "$TOMLPY" ]; then
# gate codex-guard: --ignore-user-config で無視される提供元の設定が効いていれば、Codex を起動しない
cg(){ printf '%s\n' "$2" > "$T/cg.toml"; "$TOMLPY" -I "$GP" codex-guard --config "$T/cg.toml" >/dev/null 2>&1; r=$?; [ "$r" = "$1" ]; }
cg 1 'model_provider = "azure"' && ok "codex-guard: 最上位で openai 以外の提供元を選んでいれば止める" || ng "codex-guard: 最上位の提供元"
cg 1 'profile = "w"
[profiles.w]
model_provider = "ollama"' && ok "codex-guard: プロファイルで選んでいれば止める" || ng "codex-guard: プロファイルの提供元"
cg 0 'profile = "w"
model_provider = "azure"
[profiles.w]
model_provider = "openai"' && ok "codex-guard: プロファイルが openai に戻していれば通す" || ng "codex-guard: プロファイルの上書き"
cg 0 '[model_providers.azure]
name = "Azure"
[profiles.x]
model_provider = "azure"' && ok "codex-guard: 定義しているだけ（選んでいない）なら通す" || ng "codex-guard: 定義だけ"
cg 1 'chatgpt_base_url = "https://example.invalid"' && cg 1 'forced_chatgpt_workspace_id = "w"' && cg 1 'profile = "w"
[profiles.w]
openai_base_url = "https://example.invalid"' && ok "codex-guard: openai_base_url・chatgpt_base_url・forced_chatgpt_workspace_id があれば止める" || ng "codex-guard: 送り先の設定"
cg 1 'profile = "missing"' && ok "codex-guard: 選んだプロファイルが無ければ止める" || ng "codex-guard: 無いプロファイル"
cg 1 'x = [' && ok "codex-guard: 読めなければ止める" || ng "codex-guard: 壊れた TOML"
rm -f "$T/cg.toml"; "$TOMLPY" -I "$GP" codex-guard --config "$T/cg.toml" >/dev/null 2>&1 && ok "codex-guard: config.toml が無ければ通す（既定の OpenAI）" || ng "codex-guard: 無い config.toml"
# プロジェクトの .codex/config.toml も同じ基準で見る（--ignore-user-config では読まれないが、送り先を選んだつもりのリポジトリなので断る）
printf 'model_provider = "azure"\n' > "$T/cgp.toml"
"$TOMLPY" -I "$GP" codex-guard --config "$T/none.toml" --project "$T/cgp.toml" >/dev/null 2>&1; [ $? = 1 ] && ok "codex-guard: プロジェクトの設定で提供元を選んでいれば止める" || ng "codex-guard: プロジェクトの提供元"
printf '[model_providers.azure]\nname = "Azure"\n' > "$T/cgp.toml"
"$TOMLPY" -I "$GP" codex-guard --config "$T/none.toml" --project "$T/cgp.toml" >/dev/null 2>&1 && ok "codex-guard: プロジェクトの設定が定義だけなら通す" || ng "codex-guard: プロジェクトの定義だけ"
rm -f "$T/cgp.toml"
else echo "  SKIP tomllib のある python が無いので、codex-guard のケースを飛ばす"; fi
# gate devin-sandbox: プログラムの起動を断り、許すものはリンクとその実体を JSON の文字列で書く
mkdir -p "$T/sbx/real-dir"; printf '#!/bin/sh\n' > "$T/sbx/real-dir/real"; ln -sf "$T/sbx/real-dir/real" "$T/sbx/link"
rm -f "$T/sbx/p.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/p.sb" --exe "$T/sbx/link" 2>/dev/null
python3 -I - "$T/sbx/p.sb" "$T/sbx/link" <<'PY' && ok "devin-sandbox: (deny process-exec) と、リンクと実体の literal だけを許す" || ng "devin-sandbox: $(cat "$T/sbx/p.sb" 2>/dev/null)"
import json, os, sys
t = open(sys.argv[1]).read().splitlines()
lit = "(allow process-exec (literal %s) (literal %s))" % (json.dumps(os.path.abspath(sys.argv[2])), json.dumps(os.path.realpath(sys.argv[2])))
assert t[:4] == ["(version 1)", "(allow default)", "(deny process-exec)", lit], t
assert t[4:6] == ["(deny signal)", "(allow signal (target same-sandbox))"], t
t = t[:4] + t[6:]
assert t[4:6] == ["(deny lsopen)", "(deny appleevent-send)"] and t[6].startswith("(deny mach-lookup ") and t[7] == "(deny job-creation)" and t[8].startswith("(deny mach-lookup ") and len(t) == 9, t
PY
# gate devin-sandbox --write-dir: 書き込みは指定のフォルダ（とその実体）と /dev の一部だけ、通信は 443 の TCP と DNS だけにする
rm -f "$T/sbx/w.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/w.sb" --exe "$T/sbx/link" --write-dir "$T/sbx" 2>/dev/null
python3 -I - "$T/sbx/w.sb" "$T/sbx" <<'PY' && ok "devin-sandbox: --write-dir で書き込みと通信も絞る" || ng "devin-sandbox --write-dir: $(cat "$T/sbx/w.sb" 2>/dev/null)"
import json, os, sys
t = open(sys.argv[1]).read()
d = sys.argv[2]
assert "(deny file-write*)" in t and "(subpath %s)" % json.dumps(d) in t and "(subpath %s)" % json.dumps(os.path.realpath(d)) in t, t
assert "(deny network-outbound)" in t and '(remote tcp "*:443")' in t, t
assert t.index("(deny file-write*)") < t.index("(allow file-write*") and t.index("(deny network-outbound)") < t.index("(allow network-outbound"), t
PY
# gate devin-sandbox --proxy-port（24 回目）: 通信は手元のプロキシのポートだけにする（任意のホストの 443 番・DNS を許さない）
rm -f "$T/sbx/px.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/px.sb" --exe "$T/sbx/link" --write-dir "$T/sbx" --proxy-port 4321 2>/dev/null
python3 -I - "$T/sbx/px.sb" <<'PY' && ok "devin-sandbox: --proxy-port では、通信を 127.0.0.1 のそのポートだけにする" || ng "devin-sandbox --proxy-port: $(cat "$T/sbx/px.sb" 2>/dev/null)"
import sys
t = open(sys.argv[1]).read()
assert "(deny network-outbound)" in t and '(allow network-outbound (remote tcp "localhost:4321"))' in t, t
assert "*:443" not in t and "/var/run/mDNSResponder" not in t, t
PY
rm -f "$T/sbx/px2.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/px2.sb" --exe "$T/sbx/link" --write-dir "$T/sbx" --proxy-port 0 >/dev/null 2>&1 && ng "devin-sandbox: 不正なポートを通した" || ok "devin-sandbox: 不正なプロキシのポートなら作らない"
# gate devin-sandbox --signed-id（25 回目）: 認証のファイルの読み取りとプロキシへの通信は、その署名の ID のプロセス（devin）だけに許す
rm -f "$T/sbx/sg.sb"; printf 'k = 1\n' > "$T/sbx/cred.toml"
python3 -I "$GP" devin-sandbox --dst "$T/sbx/sg.sb" --exe "$T/sbx/link" --write-dir "$T/sbx" --proxy-port 4321 --signed-id devin --deny-read "$T/sbx" --allow-read "$T/sbx/sub" --signed-read-file "$T/sbx/cred.toml" 2>/dev/null
python3 -I - "$T/sbx/sg.sb" "$T/sbx/cred.toml" <<'PY' && ok "devin-sandbox: --signed-id では、認証のファイルとプロキシへの通信を署名の ID で絞る" || ng "devin-sandbox --signed-id: $(cat "$T/sbx/sg.sb" 2>/dev/null)"
import json, os, sys
t = open(sys.argv[1]).read()
c = os.path.realpath(sys.argv[2])
assert '(allow network-outbound (require-all (remote tcp "localhost:4321") (signing-identifier "devin")))' in t, t
assert '(allow file-read* (require-all (literal %s) (signing-identifier "devin")))' % json.dumps(c) in t, t
assert not any(l.startswith("(allow file-read* ") and "(literal %s)" % json.dumps(c) in l and "require-all" not in l for l in t.splitlines()), t
PY
python3 -I "$GP" devin-sandbox --dst "$T/sbx/sg2.sb" --exe "$T/sbx/link" --signed-id 'a"b' >/dev/null 2>&1 && ng "devin-sandbox: 書けない文字の署名の ID を通した" || ok "devin-sandbox: 書けない文字の署名の ID なら作らない"
if command -v sandbox-exec >/dev/null 2>&1; then
  # 実測: 署名の ID が違うプロセス（cat は com.apple.cat）は、許し直した認証のファイルを読めない
  rm -f "$T/sbx/sg3.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/sg3.sb" --exe /bin/cat --deny-read "$T/sbx" --signed-id devin --signed-read-file "$T/sbx/cred.toml" 2>/dev/null
  e="$(sandbox-exec -f "$T/sbx/sg3.sb" /bin/cat "$T/sbx/cred.toml" 2>&1)"
  case "$e" in *"Operation not permitted"*) ok "sandbox-exec: 署名の ID が devin でないプロセスは、認証のファイルを読めない" ;; *) ng "sandbox-exec の署名の ID: $e" ;; esac
  rm -f "$T/sbx/sg4.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/sg4.sb" --exe /bin/cat --deny-read "$T/sbx" --signed-id com.apple.cat --signed-read-file "$T/sbx/cred.toml" 2>/dev/null
  [ "$(sandbox-exec -f "$T/sbx/sg4.sb" /bin/cat "$T/sbx/cred.toml" 2>&1)" = "k = 1" ] && ok "sandbox-exec: 署名の ID が合うプロセスは、認証のファイルを読める" || ng "sandbox-exec の署名の ID（合う側）: $(sandbox-exec -f "$T/sbx/sg4.sb" /bin/cat "$T/sbx/cred.toml" 2>&1)"
else
  echo "  SKIP sandbox-exec が無いので、署名の ID の実測を飛ばす"
fi
# egress-proxy（24・25 回目）: 許したホスト（完全一致）の 443 番の CONNECT だけを通す
out="$(python3 -I - "$here" <<'PY' 2>&1
import importlib.util, os, socket, subprocess, sys, tempfile, time
here = sys.argv[1]
spec = importlib.util.spec_from_file_location("ep", os.path.join(here, "egress-proxy.py"))
ep = importlib.util.module_from_spec(spec); spec.loader.exec_module(ep)
al = ["server.codeium.com", "api.devin.ai"]
for h, want in (("server.codeium.com", True), ("api.devin.ai", True), ("API.DEVIN.AI.", True),
                ("devin.ai", False), ("x.api.devin.ai", False), ("other.codeium.com", False),
                ("evil.com", False), ("api.devin.ai.evil.com", False), ("evildevin.ai", False), ("1.2.3.4", False),
                ("localhost", False), ("a..devin.ai", False), ("x_y.devin.ai", False)):
    assert ep.allowed(h, al) is want, (h, want)
d = tempfile.mkdtemp()
pf = os.path.join(d, "port"); lg = os.path.join(d, "log")
p = subprocess.Popen([sys.executable, "-I", os.path.join(here, "egress-proxy.py"), "--port-file", pf, "--allow", "api.devin.ai", "--log", lg])
try:
    for _ in range(50):
        if os.path.exists(pf):
            break
        time.sleep(0.1)
    port = int(open(pf).read())
    def ask(req):
        s = socket.create_connection(("127.0.0.1", port), timeout=5)
        s.sendall(req)
        r = s.recv(200)
        s.close()
        return r
    for req in (b"CONNECT evil.example:443 HTTP/1.1\r\n\r\n", b"CONNECT api.devin.ai:80 HTTP/1.1\r\n\r\n",
                b"CONNECT 93.184.216.34:443 HTTP/1.1\r\n\r\n", b"GET http://api.devin.ai/ HTTP/1.1\r\n\r\n"):
        assert ask(req).startswith(b"HTTP/1.1 403"), req
    time.sleep(0.2)
    t = open(lg).read()
    assert "deny evil.example:443" in t and "deny api.devin.ai:80" in t and "deny non-connect" in t, t
finally:
    p.kill()
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "egress-proxy: 許したホストの 443 番の CONNECT のほかは 403 で断る" || ng "egress-proxy: $out"
# egress-proxy（24 回目）: 親のプロセスが終わったら、プロキシも終わる（後片づけが漏れても残らない）
out="$(python3 -I - "$here" <<'PY' 2>&1
import os, subprocess, sys, tempfile, time
here = sys.argv[1]
d = tempfile.mkdtemp(); pf = os.path.join(d, "port"); cf = os.path.join(d, "child")
parent = subprocess.Popen(["/bin/sh", "-c", '"$0" -I "$1" --port-file "$2" --allow devin.ai --parent-pid $$ & echo $! > "$3"; sleep 1',
                           sys.executable, os.path.join(here, "egress-proxy.py"), pf, cf])
parent.wait()
pid = int(open(cf).read())
for _ in range(60):
    try:
        os.kill(pid, 0)
    except OSError:
        print("ok"); break
    time.sleep(0.1)
else:
    os.kill(pid, 9); print("alive")
PY
)"
[ "$out" = "ok" ] && ok "egress-proxy: --parent-pid の親が終わったら、プロキシも終わる" || ng "egress-proxy の親: $out"
# sandbox-exec の実測（24 回目）: --proxy-port のプロファイルでは、シェルの組み込み（/dev/tcp）でほかのホストの 443 番へつなげない
if command -v sandbox-exec >/dev/null 2>&1; then
  rm -f "$T/sbx/px3.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/px3.sb" --exe /bin/bash --write-dir "$T/sbx" --proxy-port 4321 2>/dev/null
  e="$(sandbox-exec -f "$T/sbx/px3.sb" /bin/bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' 2>&1)"
  case "$e" in *"Operation not permitted"*) ok "sandbox-exec: プロキシのポートのほかへの /dev/tcp は断られる" ;; *) ng "sandbox-exec の /dev/tcp: $e" ;; esac
else
  echo "  SKIP sandbox-exec が無いので、/dev/tcp の実測を飛ばす"
fi
# gate（21 回目）: フェンスの中の、段の無い位置付きの行も unlabeled にする。確定した path:line の中の [high] は段に数えない
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("No problems found.\n```\nsrc/app.py:12 the input is not escaped\n```\n")
assert v != "pass" and lv["unlabeled"], ("fence-unlabeled", v, lv)
v, lv = gate.devin_verdict("[Low] app/[high]/page.tsx:12 the variable name is unclear\n")
assert v == "must-address", ("bracket-path", v, lv)
v, lv = gate.devin_verdict("[Low] app/page.tsx:12 the reason; [High] app/db.py:3 SQL injection\n")
assert v == "block", ("second-high", v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の段の無い位置付きの行も unlabeled、確定した位置の中の [high] は段に数えない" || ng "gate（21 回目）: $out"
# gate（22 回目）: フェンスの中の集計の行（High: 1 finding）は、外が No problems found. でも pass にしない
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("No problems found.\n```\nHigh: 1 finding\n```\n")
assert v != "pass" and lv["loose_high"], ("fenced-summary", v, lv)
v, lv = gate.devin_verdict("No problems found.\n```\nHigh: 0 findings\n```\n")
assert v == "pass", ("fenced-summary-zero", v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の 1 件以上の集計の行は、No problems found. の横でも pass にしない" || ng "gate（22 回目 集計）: $out"
# gate summary: 捨てた出力に、決めた形の [High] と決めた形ではない High が両方あれば、後者の自動の項目も残す
d="$T/dv22"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf '[High] a.py:1 SQL injection\n[Low] c.py:3 naming; [High] d.py:4 command injection\n' > "$d/devin-review.failed.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);a=[i for i in d["auto_items"] if i["source"]=="discarded:devin-review"];assert any(i["file"]=="a.py" for i in a) and any(i["file"]=="" and i["tier"]=="BLOCK" for i in a), a' 2>/dev/null && ok "gate: 捨てた出力の決めた形ではない High も、決めた形の High と別に自動の項目にする" || ng "gate（22 回目 捨てた High）: $(python3 "$GP" summary --run "$d" | head -c 600)"
if [ -n "$TOMLPY" ]; then
# gate codex-guard: 最上位の cli_auth_credentials_store を出す（呼び出し側が -c で引き継ぐ）。知らない値は止める
printf 'cli_auth_credentials_store = "keyring"\n' > "$T/cgs.toml"
[ "$("$TOMLPY" -I "$GP" codex-guard --config "$T/cgs.toml" 2>/dev/null)" = "keyring" ] && ok "codex-guard: 認証の保存方式を出す" || ng "codex-guard: 保存方式: $("$TOMLPY" -I "$GP" codex-guard --config "$T/cgs.toml" 2>&1)"
printf 'profile = "p"\n[profiles.p]\ncli_auth_credentials_store = "keyring"\n' > "$T/cgs.toml"
o="$("$TOMLPY" -I "$GP" codex-guard --config "$T/cgs.toml" 2>/dev/null)"; r=$?
[ $r -eq 0 ] && [ -z "$o" ] && ok "codex-guard: 保存方式はプロファイルではなく最上位から取る" || ng "codex-guard: プロファイルの保存方式: rc=$r [$o]"
printf 'cli_auth_credentials_store = "bogus"\n' > "$T/cgs.toml"
"$TOMLPY" -I "$GP" codex-guard --config "$T/cgs.toml" >/dev/null 2>&1 && ng "codex-guard: 知らない保存方式を通した" || ok "codex-guard: 知らない保存方式なら止める"
rm -f "$T/cgs.toml"
else echo "  SKIP tomllib のある python が無いので、codex-guard のケースを飛ばす"; fi
# gate devin-sandbox: 本物の HOME の読み取りを断り、要るものだけを後ろで許し直す（SBPL は最後に当たった規則が効く）
mkdir -p "$T/fh/ok" "$T/fh/repo/.git/objects"; printf 'CANARY-SECRET\n' > "$T/fh/canary"; printf 'fine\n' > "$T/fh/ok/x"; printf 'cred\n' > "$T/fh/cred.toml"
rm -f "$T/sbx/r.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/r.sb" --exe /bin/cat --write-dir "$T/sbx" \
  --deny-read "$T/fh" --allow-read "$T/fh/ok" --allow-read-file "$T/fh/cred.toml" 2>/dev/null
python3 -I - "$T/sbx/r.sb" "$T/fh" <<'PY' && ok "devin-sandbox: 本物の HOME の読み取りを断り、許すものはその後ろに書く" || ng "devin-sandbox --deny-read: $(cat "$T/sbx/r.sb" 2>/dev/null)"
import json, os, sys
t = open(sys.argv[1]).read(); h = os.path.abspath(sys.argv[2])
d = t.index("(deny file-read* (subpath %s)" % json.dumps(h))
a = t.index("(allow file-read* ")
assert d < a and "(subpath %s)" % json.dumps(h + "/ok") in t[a:] and "(literal %s)" % json.dumps(h + "/cred.toml") in t[a:], t
assert "(subpath %s)" % json.dumps(os.path.realpath(h)) in t[d:a], t
m = t.index("(allow file-read-metadata ")
assert a < m and "(literal %s)" % json.dumps(h) in t[m:] and "(subpath %s)" % json.dumps(h) not in t[a:], t
PY
# 書けない文字（ASCII の印字可能文字の外、" と \）を含むパスでは、プロファイルを作らない
rm -f "$T/sbx/q.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/q.sb" --exe /bin/cat --deny-read "$T/fh" --allow-read "$T/fh/a\"b" >/dev/null 2>&1; r1=$?
rm -f "$T/sbx/q2.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/q2.sb" --exe /bin/cat --deny-read "$T/fh" --allow-read "$T/fh/日本" >/dev/null 2>&1; r2=$?
[ $r1 -ne 0 ] && [ $r2 -ne 0 ] && [ ! -e "$T/sbx/q.sb" ] && [ ! -e "$T/sbx/q2.sb" ] && ok "devin-sandbox: \" や ASCII の外の文字を含むパスでは、プロファイルを作らない" || ng "devin-sandbox の文字の検査: r1=$r1 r2=$r2"
# 許し直すパスが HOME そのものかその上なら、断る意味が無いので作らない
rm -f "$T/sbx/q3.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/q3.sb" --exe /bin/cat --deny-read "$T/fh" --allow-read "$T" >/dev/null 2>&1 && ng "HOME の上を許し直した" || ok "devin-sandbox: HOME かその上を許し直すときは作らない"
# sandbox-exec での実測: HOME の下のカナリアは読めず、許し直した場所と /etc は読める
if command -v sandbox-exec >/dev/null 2>&1 && [ -s "$T/sbx/r.sb" ]; then
  c1="$(sandbox-exec -f "$T/sbx/r.sb" /bin/cat "$T/fh/canary" 2>&1)"
  c2="$(sandbox-exec -f "$T/sbx/r.sb" /bin/cat "$T/fh/ok/x" 2>&1)"
  c3="$(sandbox-exec -f "$T/sbx/r.sb" /bin/cat /etc/hosts 2>/dev/null | head -1)"
  case "$c1" in *CANARY-SECRET*) ng "sandbox-exec: HOME の下のカナリアが読めた" ;; *"Operation not permitted"*) [ "$c2" = fine ] && [ -n "$c3" ] && ok "sandbox-exec: HOME の下のカナリアは読めず、許し直した場所と /etc は読める" || ng "sandbox-exec: ok=[$c2] etc=[$c3]" ;; *) ng "sandbox-exec: 予想外 [$c1]" ;; esac
else
  echo "  SKIP sandbox-exec が無いので、読み取りの制限の実測を飛ばす"
fi
# gate（23 回目）: フェンスの中の Critical の集計も High。段の行の形の外で書いた High も BLOCK にする
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("No problems found.\n```\nCritical: 1 finding\n```\n")
assert v == "block", ("fenced-critical", v, lv)
for t in ("1. SQL injection in the login handler (app.py, line 12). **Severity**: High\n",
          "The login handler has an injection. Risk: High.\n",
          "There is an injection in app.py, high severity.\n"):
    v, lv = gate.devin_verdict(t)
    assert v == "block", ("loose-high", t, v, lv)
v, lv = gate.devin_verdict("The login handler might be slow. Risk: Medium.\n")
assert v is None, ("loose-medium", v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の Critical の集計と、段の行の形の外の High を BLOCK にする" || ng "gate（23 回目）: $out"
# gate（24 回目）: 捨てた出力（.failed.md）と DISCARDED の数え方でも、段の行の形の外の High を落とさない
d="$T/dv-loose24"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf 'The login handler has an injection. Risk: High.\n' > "$d/devin-review.failed.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="block", d' 2>/dev/null && ok "捨てた出力（.failed.md）の段の行の形の外の High（Risk: High.）も BLOCK にする" || ng "dv-loose24: $(python3 "$GP" summary --run "$d" | head -c 300)"
python3 -I "$GP" devin-count --file "$d/devin-review.failed.md" | grep -q 'loose_high=1' && ok "devin-count（DISCARDED）も、段の行の形の外の High を High に数える" || ng "devin-count（24 回目）: $(python3 -I "$GP" devin-count --file "$d/devin-review.failed.md")"
# gate（24 回目）: 段の無い長い行でも、読み取りに時間がかからない（行の長さの上限を当てる）
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys, time
sys.path.insert(0, sys.argv[1])
import gate
t = time.time()
v, lv = gate.devin_verdict("a" * 100000 + "\n")
dt = time.time() - t
assert dt < 3, ("slow", dt)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: 段の無い 10 万文字の行でも、Devin の出力の読み取りが 3 秒以内に終わる" || ng "gate（24 回目・長い行）: $out"
# gate（25 回目）: 明示の重大度の書き方（Risk: High. など）は、[Medium] の行や「No problems found.」と混ざっても BLOCK
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
for t in ("[Medium] a.py:1 naming\nThe login handler has an injection. Risk: High.\n",
          "No problems found.\nThe login handler has an injection. Risk: High.\n",
          "[Low] a.py:1 typo\n1. SQL injection in app.py line 12. **Severity**: High\n",
          "No problems found.\nThere is a high-severity injection in app.py.\n",
          "[Medium] a.py:1 x\nPriority: Critical - command injection\n"):
    v, lv = gate.devin_verdict(t)
    assert v == "block", ("mixed", t, v, lv)
for t in ("No problems found.\nThis is a high-level refactor with no issues.\n",
          "[Medium] a.py:1 high memory use in the loop\n",
          "No problems found.\nRisk: Low.\n"):
    v, lv = gate.devin_verdict(t)
    assert v != "block", ("not-high", t, v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: 明示の重大度の High は、ほかの段の行や No problems found. と混ざっても BLOCK" || ng "gate（25 回目）: $out"
if [ -n "$TOMLPY" ]; then
# gate（26 回目）: フェンスの中の明示の High も数える。打ち消しの文（no high-severity issues）は数えない
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 typo\n```\nRisk: High. The migration can delete records.\n```\n")
assert v == "block", ("fenced-explicit", v, lv)
for t in ("No problems found.\nI found no high-severity issues.\n",
          "No problems found.\nI focused on the high-risk areas and found nothing.\n",
          "No problems found.\nThere are not any high-severity problems.\n",
          "No problems found.\nWithout high-risk changes.\n"):
    v, lv = gate.devin_verdict(t)
    assert v == "pass", ("negation", t, v, lv)
v, lv = gate.devin_verdict("No problems found.\nThere is a high-severity injection in app.py.\n")
assert v == "block", ("positive", v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の明示の High を数え、打ち消しの文や「重点を置いた」文は数えない" || ng "gate（26 回目）: $out"
# gate devin-sandbox（26 回目）: 署名つきの認証のファイルは、まず明示して断ってから devin 本体にだけ許す。--deny-write で書き込みを断る
rm -f "$T/sbx/sg5.sb"; mkdir -p "$T/sbx/ws5"
python3 -I "$GP" devin-sandbox --dst "$T/sbx/sg5.sb" --exe "$T/sbx/link" --write-dir "$T/sbx" --deny-write "$T/sbx/ws5" --signed-id devin --signed-read-file "$T/sbx/cred.toml" 2>/dev/null
python3 -I - "$T/sbx/sg5.sb" "$T/sbx/cred.toml" "$T/sbx/ws5" <<'PY' && ok "devin-sandbox: 認証のファイルは断ってから署名の ID で許し、--deny-write の場所への書き込みを断る" || ng "devin-sandbox（26 回目）: $(cat "$T/sbx/sg5.sb" 2>/dev/null)"
import json, os, sys
t = open(sys.argv[1]).read()
c = json.dumps(os.path.realpath(sys.argv[2])); w = json.dumps(os.path.realpath(sys.argv[3]))
lines = t.splitlines()
dl = [i for i, l in enumerate(lines) if l.startswith("(deny file-read* ") and "(literal %s)" % c in l]
al = [i for i, l in enumerate(lines) if l == '(allow file-read* (require-all (literal %s) (signing-identifier "devin")))' % c]
assert dl and al and dl[-1] < al[0], t
wl = [i for i, l in enumerate(lines) if l.startswith("(deny file-write* ") and "(subpath %s)" % w in l]
aw = [i for i, l in enumerate(lines) if l.startswith("(allow file-write* ")]
assert wl and aw and aw[0] < wl[0], t
PY
if command -v sandbox-exec >/dev/null 2>&1; then
  # 実測: HOME の外（拒否の範囲の外）の認証のファイルでも、署名の ID が違うプロセスは読めない。--deny-write の場所には書けない
  rm -f "$T/sbx/sg6.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/sg6.sb" --exe /bin/cat --exe /bin/sh --write-dir "$T/sbx" --deny-write "$T/sbx/ws5" --signed-id devin --signed-read-file "$T/sbx/cred.toml" 2>/dev/null
  e="$(sandbox-exec -f "$T/sbx/sg6.sb" /bin/cat "$T/sbx/cred.toml" 2>&1)"
  case "$e" in *"Operation not permitted"*) ok "sandbox-exec: 拒否の範囲の外の認証のファイルも、署名の ID が違えば読めない" ;; *) ng "sandbox-exec の署名の ID（範囲の外）: $e" ;; esac
  e="$(sandbox-exec -f "$T/sbx/sg6.sb" /bin/sh -c "echo x > '$T/sbx/ws5/f'" 2>&1)"
  case "$e" in *"Operation not permitted"*) ok "sandbox-exec: --deny-write の場所には書けない" ;; *) ng "sandbox-exec の --deny-write: $e" ;; esac
else
  echo "  SKIP sandbox-exec が無いので、26 回目の実測を飛ばす"
fi
# egress-proxy（26 回目）: 記録のファイルは起動時に開いたものに書き続け、後からリンクに替えられても辿らない
out="$(python3 -I - "$here" <<'PY' 2>&1
import os, socket, subprocess, sys, tempfile, time
here = sys.argv[1]
d = tempfile.mkdtemp(); pf = os.path.join(d, "port"); lg = os.path.join(d, "log"); victim = os.path.join(d, "victim")
open(victim, "w").write("keep\n")
p = subprocess.Popen([sys.executable, "-I", os.path.join(here, "egress-proxy.py"), "--port-file", pf, "--allow", "api.devin.ai", "--log", lg])
try:
    for _ in range(50):
        if os.path.exists(pf):
            break
        time.sleep(0.1)
    port = int(open(pf).read())
    os.unlink(lg); os.symlink(victim, lg)
    s = socket.create_connection(("127.0.0.1", port), timeout=5); s.sendall(b"CONNECT evil.example:443 HTTP/1.1\r\n\r\n"); s.recv(100); s.close()
    time.sleep(0.3)
    assert open(victim).read() == "keep\n", open(victim).read()
finally:
    p.kill()
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "egress-proxy: 記録のファイルを後からリンクに替えられても、リンクの先に書かない" || ng "egress-proxy の記録: $out"
# escalation-check（26 回目）: 枝の途中で足して消した秘密情報のファイルも secret_paths に入れる（Devin のコピーは履歴ごと渡す）
r26="$T/r26"; mkdir -p "$r26" && ( cd "$r26" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD && git checkout -qb feat && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
o26="$(cd "$r26" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o26" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check: 枝の途中で足して消した秘密情報のファイルも secret_paths に入れる" || ng "escalation-check（26 回目）: $o26"
# gate codex-guard: forced_login_method は --ignore-user-config で落ちるので止める
printf 'forced_login_method = "chatgpt"\n' > "$T/cgf.toml"
"$TOMLPY" -I "$GP" codex-guard --config "$T/cgf.toml" >/dev/null 2>&1 && ng "codex-guard: forced_login_method を通した" || ok "codex-guard: forced_login_method があれば止める"
printf 'profile = "p"\n[profiles.p]\nforced_login_method = "api"\n' > "$T/cgf.toml"
"$TOMLPY" -I "$GP" codex-guard --config "$T/cgf.toml" >/dev/null 2>&1 && ng "codex-guard: プロファイルの forced_login_method を通した" || ok "codex-guard: プロファイルで選んだ forced_login_method も止める"
rm -f "$T/cgf.toml"
else echo "  SKIP tomllib のある python が無いので、codex-guard のケースを飛ばす"; fi
# ---- 27 周目の指摘 ----
# escalation-check（R3）: マージのコミットで足して、別のマージで消した秘密情報のファイルも secret_paths に入れる
r27="$T/r27"; mkdir -p "$r27" && ( cd "$r27" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && git checkout -qb side && echo s > s.txt && G add s.txt && G commit -qm side && git checkout -q feat && echo f > f.txt && G add f.txt && G commit -qm f \
  && G merge -q --no-ff --no-commit side && printf 'K=1\n' > .env && G add -f .env && G commit -qm m1 \
  && git checkout -qb side2 HEAD~1 && echo t > t.txt && G add t.txt && G commit -qm side2 && git checkout -q feat \
  && G merge -q --no-ff --no-commit side2 && G rm -q .env && G commit -qm m2 ) >/dev/null 2>&1
o27="$(cd "$r27" && git diff --name-only origin/main HEAD | tr '\n' ' ')"
o27h="$(cd "$r27" && git log --name-only --format= origin/main..HEAD | tr '\n' ' ')"
o27e="$(cd "$r27" && "$ESC" --base origin/main 2>/dev/null)"
case "$o27$o27h" in *.env*) ng "escalation-check（R3 の準備）: マージの外に .env が出た: $o27 / $o27h" ;; *)
  printf '%s' "$o27e" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check: マージのコミットで足して消した秘密情報のファイルも secret_paths に入れる" || ng "escalation-check（R3）: $o27e" ;;
esac
# escalation-check（R2）: --local でも、比較元から HEAD までのコミット済み（push 前）の履歴の秘密情報のファイルを数える
r27l="$T/r27l"; mkdir -p "$r27l" && ( cd "$r27l" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm && echo y > b.txt ) >/dev/null 2>&1
o27l="$(cd "$r27l" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o27l" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check --local: push 前のコミットで足して消した秘密情報のファイルも secret_paths に入れる" || ng "escalation-check（R2）: $o27l"
# 比較元を明示したとき（Devin のコピーの再判定）は、その比較元から HEAD までを見る（比較元より前の履歴は数えない）
o27b="$(cd "$r27l" && "$ESC" --local --base "$(git -C "$r27l" rev-parse HEAD)" 2>/dev/null)"
printf '%s' "$o27b" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["secret_paths"] == [], d' 2>/dev/null && ok "escalation-check --local --base: 比較元より前の履歴は数えない" || ng "escalation-check（R2 の比較元）: $o27b"
# gate（R5・R7）: **[Medium]**: の後の空白を含むパスを保つ。打ち消しは否定の語だけ
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
f = gate.devin_findings("**[Medium]**: src/auth/role checks.py:42 role check skipped")
assert f and f[0][2] == "src/auth/role checks.py" and f[0][3] == 42, ("R5", f)
f = gate.devin_findings("**[Medium]** src/auth/role checks.py:42 role check skipped")
assert f and f[0][2] == "src/auth/role checks.py", ("R5-space", f)
for t in ("[Low] util.py:3 minor naming issue\nThe login endpoint can be called by any unauthenticated user, high severity.\n",
          "[Low] util.py:3 minor naming issue\nThe check runs on the admin endpoint, high severity.\n",
          "[Low] util.py:3 x\nThe exploit focused on the admin endpoint, high severity.\n"):
    v, lv = gate.devin_verdict(t)
    assert v == "block", ("R7", t, v, lv)
for t in ("No problems found.\nI found no high-severity issues.\n",
          "No problems found.\nI focused on the high-risk areas and found nothing.\n",
          "No problems found.\nThere are not any high-severity problems.\n"):
    v, lv = gate.devin_verdict(t)
    assert v == "pass", ("R7-neg", t, v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: **[Medium]**: の後の空白を含むパスを保ち、打ち消しは否定の語だけにする（any・on the は打ち消しにしない）" || ng "gate（27 周目）: $out"
# gate（R6）: Devin の出力・export がリンクなら、伏せ字・モデルの確認・段の数はリンクを辿らず、確かめられないとする
mkdir -p "$T/r6"; printf 'token = "r6-secret-value-1234"\n' > "$T/r6/cred.toml"; cp "$T/r6/cred.toml" "$T/r6/victim.toml"
ln -sf "$T/r6/victim.toml" "$T/r6/out.md"
python3 -I "$GP" devin-redact --secrets-from "$T/r6/cred.toml" "$T/r6/out.md" >/dev/null 2>&1; rc6=$?
[ $rc6 -eq 5 ] && cmp -s "$T/r6/cred.toml" "$T/r6/victim.toml" && ok "devin-redact: 出力がリンクなら辿らずに確かめられないとする（リンクの先を書き換えない）" || ng "devin-redact（R6）: rc=$rc6 victim=$(cat "$T/r6/victim.toml")"
printf '{"steps": [{"source": "agent", "model_name": "swe-2-1-high", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git diff"}}]}]}\n' > "$T/r6/real.json"
ln -sf "$T/r6/real.json" "$T/r6/export.json"
python3 -I "$GP" devin-models --export "$T/r6/export.json" >/dev/null 2>&1; rc6=$?
[ $rc6 -eq 1 ] && ok "devin-models: export がリンクなら辿らずに読めないとする" || ng "devin-models（R6）: rc=$rc6"
printf '[High] a.py:1 x\n' > "$T/r6/real.md"; ln -sf "$T/r6/real.md" "$T/r6/count.md"
o6="$(python3 -I "$GP" devin-count --file "$T/r6/count.md" 2>/dev/null)"; rc6=$?
[ $rc6 -ne 0 ] && ok "devin-count: 出力がリンクなら辿らない" || ng "devin-count（R6）: rc=$rc6 $o6"
# ---- 28 周目の指摘 ----
# escalation-check: log.diffMerges=off でも、マージで足して消した秘密情報のファイルを数える
o28="$(cd "$r27" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=log.diffMerges GIT_CONFIG_VALUE_0=off "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o28" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check: log.diffMerges=off でも、マージで足して消した秘密情報のファイルを数える" || ng "escalation-check（28 周目 diffMerges）: $o28"
# escalation-check: 比較元の側（main）を取り込んだマージの、main の側の変更は数えない（比較元の範囲の外）
r28m="$T/r28m"; mkdir -p "$r28m" && ( cd "$r28m" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init \
  && git checkout -qb feat && echo f > f.txt && G add f.txt && G commit -qm f && git checkout -q main && printf 'X=1\n' > .env.development && G add -f .env.development && G commit -qm main-env \
  && git update-ref refs/remotes/origin/main HEAD && git checkout -q feat && G merge -q --no-ff -m merge-main main && echo g > g.txt && G add g.txt && G commit -qm g ) >/dev/null 2>&1
o28m="$(cd "$r28m" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o28m" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["secret_paths"] == [], d' 2>/dev/null && ok "escalation-check: 比較元の側を取り込んだマージの、比較元の側の変更は数えない" || ng "escalation-check（28 周目 main の取り込み）: $o28m"
# escalation-check: log.showSignature=true で署名済みのコミットがあっても、名前の一覧に署名の検証の出力を混ぜない
if command -v ssh-keygen >/dev/null 2>&1; then
  r28s="$T/r28s"; mkdir -p "$r28s" && ssh-keygen -q -t ed25519 -N '' -f "$T/r28key" >/dev/null 2>&1 && ( cd "$r28s" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
    && git checkout -qb feat && echo y > b.txt && G add b.txt && G -c gpg.format=ssh -c user.signingkey="$T/r28key" commit -S -qm signed ) >/dev/null 2>&1
  o28s="$(cd "$r28s" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=log.showSignature GIT_CONFIG_VALUE_0=true "$ESC" --base origin/main 2>/dev/null)"
  printf '%s' "$o28s" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and d["secret_paths"] == [], d' 2>/dev/null && ok "escalation-check: log.showSignature=true でも、署名済みのコミットで判定が失敗しない" || ng "escalation-check（28 周目 showSignature）: $o28s"
else echo "  SKIP ssh-keygen が無いので、署名済みのコミットのケースを飛ばす"; fi
# gate: 段の行の後ろの明示の High を数える・引用の中の risk: high は数えない・否定の語の後ろに名詞やカンマが続けば打ち消しにしない
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Medium] a.py:1 naming; also b.py:2 SQL injection. Risk: High.\n")
assert v == "block", ("tail", v, lv)
v, lv = gate.devin_verdict("No problems found.\nThe config sets `risk: high` for the alert label.\n")
assert v == "pass", ("quoted", v, lv)
for t in ("No CSRF token on this form, high severity.", "Without escaping, this is high severity XSS.",
          "There is no auth check, a high-risk bypass."):
    v, lv = gate.devin_verdict("[Low] a.py:1 x\n" + t + "\n")
    assert v == "block", ("neg-wide", t, v, lv)
for t in ("No problems found.\nI found no high-severity issues.\n",
          "No problems found.\nThere are not any high-severity problems.\n",
          "No problems found.\nWithout high-risk changes.\n",
          "No problems found.\nThere are no other high-risk areas.\n"):
    v, lv = gate.devin_verdict(t)
    assert v == "pass", ("neg", t, v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: 段の行の後ろの明示の High を数え、引用の中は数えず、打ち消しは否定の語と限定の語だけ" || ng "gate（28 周目）: $out"
# ---- 29 周目の指摘 ----
# escalation-check --local: 追跡済みの秘密情報のファイルを未コミットで改名しても、元の名前を数える
r29r="$T/r29r"; mkdir -p "$r29r" && ( cd "$r29r" && git init -q -b main && printf 'K=1\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && G mv .env config.txt ) >/dev/null 2>&1
o29r="$(cd "$r29r" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o29r" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check --local: 追跡済みの秘密情報のファイルの未コミットの改名も、元の名前で数える" || ng "escalation-check（29 周目 改名）: $o29r"
# escalation-check --local: 比較元の候補が無ければ上流（@{upstream}）を比較元にする（履歴のすべてを見ない）。
# 上流が手元の枝なら、その上流をリモート追跡の参照までたどる（30 周目の指摘）
r29u="$T/r29u"; mkdir -p "$r29u" && ( cd "$r29u" && git init -q -b trunk && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm \
  && git update-ref refs/remotes/up/trunk HEAD && git config remote.up.url . && git config remote.up.fetch '+refs/heads/*:refs/remotes/up/*' && git branch -q --set-upstream-to=up/trunk trunk \
  && git checkout -qb feat && git branch -q --set-upstream-to=trunk && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
o29u="$(cd "$r29u" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o29u" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["secret_paths"] == [] and d["hist_base"], d' 2>/dev/null && ok "escalation-check --local: 比較元の候補が無ければ上流を比較元にする" || ng "escalation-check（29 周目 上流）: $o29u"
# escalation-check --local: 比較元と共通の祖先が無い枝（orphan）でも失敗せず、HEAD の履歴のすべてを見る
r29o="$T/r29o"; mkdir -p "$r29o" && ( cd "$r29o" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -q --orphan gh && git rm -rqf . && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm && echo p > p.txt ) >/dev/null 2>&1
o29o="$(cd "$r29o" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o29o" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check --local: 共通の祖先が無い枝でも失敗せず、HEAD の履歴のすべてを見る" || ng "escalation-check（29 周目 orphan）: $o29o"
# gate: 段の行の位置（パス）の中の high-risk を明示の High にしない
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] src/high-risk/policy.py:12 naming is inconsistent\n")
assert v == "must-address", ("path", v, lv)
v, lv = gate.devin_verdict("[Low] src/high-risk/policy.py:12 x. Risk: High.\n")
assert v == "block", ("path+explicit", v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: 段の行のパスの中の high-risk は明示の High にしない" || ng "gate（29 周目）: $out"
# gate devin-sandbox: LaunchServices・Apple Events でサンドボックスの外にプログラムを起動させない
mkdir -p "$T/sbx28"; rm -f "$T/sbx28/p.sb"
python3 -I "$GP" devin-sandbox --dst "$T/sbx28/p.sb" --exe /usr/bin/open --write-dir "$T/sbx28" 2>/dev/null
grep -qx '(deny lsopen)' "$T/sbx28/p.sb" && grep -qx '(deny appleevent-send)' "$T/sbx28/p.sb" && grep -q '^(deny mach-lookup .*launchservicesd' "$T/sbx28/p.sb" && ok "devin-sandbox: lsopen・appleevent-send・LaunchServices への接続を断る" || ng "devin-sandbox（28 周目）: $(cat "$T/sbx28/p.sb" 2>/dev/null)"
if command -v sandbox-exec >/dev/null 2>&1 && [ -x /usr/bin/open ]; then
  # 実測: 誰も開けない URL を開かせる。LaunchServices に届けば「開くアプリが無い」（-10814）になる。断れば届かない
  e="$(sandbox-exec -f "$T/sbx28/p.sb" /usr/bin/open "x-ai-review-test-nonexistent-scheme://t" 2>&1)"
  case "$e" in *-10814*|*kLSApplicationNotFoundErr*) ng "sandbox-exec: LaunchServices に届いた: $e" ;; *) ok "sandbox-exec: プロファイルの中から LaunchServices に届かない" ;; esac
else echo "  SKIP sandbox-exec か open が無いので、LaunchServices の実測を飛ばす"; fi
# gate devin-sandbox（29 周目）: launchd へのジョブの登録・ペーストボード・nsurlsessiond・キーチェーンにも頼ませない
mkdir -p "$T/sbx29"; rm -f "$T/sbx29/p.sb"
python3 -I "$GP" devin-sandbox --dst "$T/sbx29/p.sb" --exe /bin/launchctl --exe /usr/bin/pbpaste --write-dir "$T/sbx29" 2>/dev/null
grep -qx '(deny job-creation)' "$T/sbx29/p.sb" && grep -q '^(deny mach-lookup .*com.apple.pasteboard.1.*com.apple.nsurlsessiond.*com.apple.securityd' "$T/sbx29/p.sb" && ok "devin-sandbox: job-creation と、ペーストボード・nsurlsessiond・キーチェーンへの接続を断る" || ng "devin-sandbox（29 周目）: $(cat "$T/sbx29/p.sb" 2>/dev/null)"
if command -v sandbox-exec >/dev/null 2>&1 && [ -x /bin/launchctl ]; then
  # 実測: プロファイルの中から launchd にジョブ（/usr/bin/true）を登録できない。登録できてしまったら消す
  jl="ai-review-units-job.$$"
  sandbox-exec -f "$T/sbx29/p.sb" /bin/launchctl submit -l "$jl" -- /usr/bin/true >/dev/null 2>&1; jrc=$?
  if launchctl list 2>/dev/null | grep -q "$jl"; then launchctl remove "$jl" 2>/dev/null; ng "sandbox-exec: launchd にジョブを登録できた"
  elif [ $jrc -ne 0 ]; then ok "sandbox-exec: プロファイルの中から launchd にジョブを登録できない"
  else ng "sandbox-exec: launchctl submit が成功を返した"; fi
  # 実測: ペーストボードに届かない（中身は表示しない）
  sandbox-exec -f "$T/sbx29/p.sb" /usr/bin/pbpaste >/dev/null 2>&1 && ng "sandbox-exec: ペーストボードに届いた" || ok "sandbox-exec: プロファイルの中からペーストボードに届かない"
else echo "  SKIP sandbox-exec か launchctl が無いので、29 周目の実測を飛ばす"; fi
# ---- 30 周目の指摘 ----
# 判定の結果に秘密情報の本文が入っていないか（eval( は本文のルールに当たる）
no_secret_body(){ python3 -c 'import json,sys; d=json.load(sys.stdin); want=sys.argv[1]; assert want in d["secret_paths"], d; assert not any("SECRETBODY" in r for r in d["reasons"]), d' "$1"; }
# escalation-check: 秘密情報のファイルをルールに当たらない名前へ改名しても、改名先の本文を理由に載せない（改名先も秘密情報にする）
r30a="$T/r30a"; mkdir -p "$r30a" && ( cd "$r30a" && git init -q -b main && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && G mv .env conf.txt && G commit -qm mv ) >/dev/null 2>&1
o30a="$(cd "$r30a" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o30a" | no_secret_body conf.txt 2>/dev/null && ok "escalation-check: 改名した秘密情報のファイルの改名先も秘密情報にし、本文を理由に載せない" || ng "escalation-check（30 周目 改名 branch）: $o30a"
# escalation-check: 枝の中で足して改名した秘密情報のファイル（最終の差分では改名先の追加だけ）も同じ
r30b="$T/r30b"; mkdir -p "$r30b" && ( cd "$r30b" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env && G commit -qm env && G mv .env notes.txt && G commit -qm mv ) >/dev/null 2>&1
o30b="$(cd "$r30b" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o30b" | no_secret_body notes.txt 2>/dev/null && ok "escalation-check: 枝の中で足して改名した秘密情報のファイルの改名先も秘密情報にする" || ng "escalation-check（30 周目 履歴の改名）: $o30b"
# escalation-check: 枝の中で秘密情報のファイルを複写した先も秘密情報にする
r30c="$T/r30c"; mkdir -p "$r30c" && ( cd "$r30c" && git init -q -b main && printf 'SECRETBODY=eval(1)\nA=1\nB=2\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env copy.txt && printf 'C=3\n' >> .env && G add -f .env copy.txt && G commit -qm cp ) >/dev/null 2>&1
o30c="$(cd "$r30c" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o30c" | no_secret_body copy.txt 2>/dev/null && ok "escalation-check: 秘密情報のファイルの複写先も秘密情報にする" || ng "escalation-check（30 周目 複写）: $o30c"
# escalation-check --local: ステージした改名と、git を通さない改名（未追跡の同じ中身）も同じ
r30d="$T/r30d"; mkdir -p "$r30d" && ( cd "$r30d" && git init -q -b main && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && G mv .env conf.txt ) >/dev/null 2>&1
o30d="$(cd "$r30d" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o30d" | no_secret_body conf.txt 2>/dev/null && ok "escalation-check --local: ステージした改名の改名先も秘密情報にする" || ng "escalation-check（30 周目 --local ステージ）: $o30d"
r30e="$T/r30e"; mkdir -p "$r30e" && ( cd "$r30e" && git init -q -b main && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && mv .env conf.txt ) >/dev/null 2>&1
o30e="$(cd "$r30e" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o30e" | no_secret_body conf.txt 2>/dev/null && ok "escalation-check --local: git を通さない改名（未追跡の同じ中身）も秘密情報にする" || ng "escalation-check（30 周目 --local mv）: $o30e"
# escalation-check: 比較元の候補が手元の main（リモート追跡でない）なら、push 前の履歴を見る（上流が無ければ履歴のすべて）
r30f="$T/r30f"; mkdir -p "$r30f" && ( cd "$r30f" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init \
  && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm ) >/dev/null 2>&1
o30f="$(cd "$r30f" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o30f" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check --local: 手元の main の上でも、push 前の履歴を見る" || ng "escalation-check（30 周目 手元の main --local）: $o30f"
( cd "$r30f" && git checkout -qb feat && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
o30g="$(cd "$r30f" && "$ESC" 2>/dev/null)"
printf '%s' "$o30g" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check: 比較元が手元の main なら、main の push 前の履歴も見る" || ng "escalation-check（30 周目 手元の main branch）: $o30g"
# 上流があれば、上流までの履歴（push 済み）は見ない
r30h="$T/r30h"; mkdir -p "$r30h" && ( cd "$r30h" && git init -q -b main && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm \
  && git update-ref refs/remotes/up/main HEAD && git config remote.up.url . && git config remote.up.fetch '+refs/heads/*:refs/remotes/up/*' \
  && git config branch.main.remote up && git config branch.main.merge refs/heads/main \
  && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
o30h="$(cd "$r30h" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o30h" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and d["secret_paths"] == [] and d["hist_base"], d' 2>/dev/null && ok "escalation-check --local: 手元の main に上流があれば、上流から先の履歴だけを見る" || ng "escalation-check（30 周目 手元の main 上流）: $o30h"
# escalation-check: log.showRoot=false でも、ルートコミットで足した秘密情報のファイルを数える
# （比較元と共通の祖先が無い枝で、履歴のすべてを見る形。ルートコミットが範囲に入る）
r30r="$T/r30r"; mkdir -p "$r30r" && ( cd "$r30r" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -q --orphan gh && git rm -rqf . && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && echo p > p.txt && G add p.txt && G commit -qm p ) >/dev/null 2>&1
o30r="$(cd "$r30r" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=log.showRoot GIT_CONFIG_VALUE_0=false "$ESC" --local 2>/dev/null)"
printf '%s' "$o30r" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and ".env" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check: log.showRoot=false でも、ルートコミットの秘密情報のファイルを数える" || ng "escalation-check（30 周目 showRoot）: $o30r"
# gate: 段の行の後ろの理由の文の high-risk・high severity は明示の High にしない（Risk: High の形だけ数える）
out="$(python3 -I - "$here" <<'PY' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 rename the helper; this is a high-risk operation only in name.\n")
assert v == "must-address", ("tail-prose", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x; also b.py:2 y. Risk: High.\n")
assert v == "block", ("tail-explicit", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\nNo CSRF token on this form, high severity.\n")
assert v == "block", ("other-line", v, lv)
print("ok")
PY
)"
[ "$out" = "ok" ] && ok "gate: 段の行の後ろは Risk: High の形だけを明示の High にする" || ng "gate（30 周目）: $out"
# gate codex-skills: 利用者の skills.config を -c に渡せる TOML の 1 行にする（30 周目の追加）
if [ -n "$TOMLPY" ]; then
  printf '[[skills.config]]\nname = "a\\"b"\nenabled = false\n' > "$T/sk.toml"
  o="$("$TOMLPY" -I "$GP" codex-skills --config "$T/sk.toml" 2>/dev/null)"; rc=$?
  [ $rc -eq 0 ] && [ "$o" = '[{name = "a\"b", enabled = false}]' ] && ok "codex-skills: skills.config を TOML の 1 行で出す" || ng "codex-skills: rc=$rc [$o]"
  printf 'model = "m"\n' > "$T/sk.toml"
  o="$("$TOMLPY" -I "$GP" codex-skills --config "$T/sk.toml" 2>/dev/null)"; rc=$?
  [ $rc -eq 0 ] && [ -z "$o" ] && ok "codex-skills: skills.config が無ければ何も出さない" || ng "codex-skills（無し）: rc=$rc [$o]"
  printf '[skills]\nconfig = "x"\n' > "$T/sk.toml"
  "$TOMLPY" -I "$GP" codex-skills --config "$T/sk.toml" >/dev/null 2>&1 && ng "codex-skills: 読めない形を通した" || ok "codex-skills: 読めない形なら失敗する"
else echo "  SKIP tomllib のある python が無いので、codex-skills を飛ばす"; fi
# ---- 31 周目の指摘 ----
# escalation-check: 変更していない秘密情報のファイルの複写先も秘密情報にする（git diff -C は変更していない複写元を調べない）
r31a="$T/r31a"; mkdir -p "$r31a" && ( cd "$r31a" && git init -q -b main && printf 'SECRETBODY=eval(1)\nA=1\nB=2\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env plain.txt && G add plain.txt && G commit -qm cp ) >/dev/null 2>&1
o31a="$(cd "$r31a" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o31a" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check: 変更していない秘密情報のファイルの複写先も秘密情報にする" || ng "escalation-check（31 周目 変更していない複写元）: $o31a"
# escalation-check --local: 変更していない追跡済みの秘密情報のファイルを、git を通さずに複写した未追跡のファイルも同じ
r31b="$T/r31b"; mkdir -p "$r31b" && ( cd "$r31b" && git init -q -b main && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env plain.txt ) >/dev/null 2>&1
o31b="$(cd "$r31b" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o31b" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check --local: 変更していない秘密情報のファイルの未追跡の複写も秘密情報にする" || ng "escalation-check（31 周目 --local 複写）: $o31b"
# gate: フェンスの外の集計の行も、フェンスの中と同じに扱う（| P1 | 2 | は High、High: 0 issues だけは High にしない）
out="$(python3 -I - "$here" <<'PY31' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("No problems found.\n| P1 | 2 |\n")
assert v == "block", ("p1-count", v, lv)
v, lv = gate.devin_verdict("Critical: 1 finding\nNo problems found.\n")
assert v == "block", ("critical-count", v, lv)
v, lv = gate.devin_verdict("- High: 0 issues\n- Medium: 0 issues\n")
assert v != "block", ("zero-count", v, lv)
v, lv = gate.devin_verdict("| P1 | 0 |\nNo problems found.\n")
assert v == "pass", ("zero-p1", v, lv)
print("ok")
PY31
)"
[ "$out" = "ok" ] && ok "gate: フェンスの外の集計の行（P1・Critical の件数、0 件）をフェンスの中と同じに扱う" || ng "gate（31 周目 集計）: $out"
# 門番の git: 作業コピーの外のパスの検査に python を使わない（Devin のプロファイルで python の起動を許さない）
mkdir -p "$T/gw31"; python3 -I "$GP" devin-gitwrap --dst "$T/gw31/git" --git "$(command -v git)" --git-dir "$T/gwr/.git" --work-tree "$T/gwr"
! grep -q 'python' "$T/gw31/git" && ok "門番の git はパスの検査に python を使わない" || ng "門番の git が python を呼ぶ: $(grep -n python "$T/gw31/git" | head -2)"
! grep -q 'devin-sandbox .*--with-python' "$RR" && ok "レビューの Devin のプロファイルで python の起動を許さない" || ng "run-reviews.sh が --with-python を渡す"
# 門番の git: 作業コピーの中のリンクも辿らずに拒む（外のプログラム無しではリンクの先を確かめられない）。中の普通のパスは通す
ln -sf a "$T/gwr/lnk31"
e31="$( cd "$T/gwr" && "$gw2" diff lnk31 a 2>&1 >/dev/null )"; rc31=$?
[ $rc31 -ne 0 ] && printf '%s' "$e31" | grep -q 'outside the review copy' && ok "門番の git は作業コピーの中のリンクも辿らずに拒む" || ng "門番の git がリンクを通した: rc=$rc31 $e31"
rm -f "$T/gwr/lnk31"
mkdir -p "$T/gwr/sub31"
( cd "$T/gwr/sub31" && "$gw2" log -1 --oneline -- ../a >/dev/null 2>&1 ) && ok "門番の git はサブディレクトリからの作業コピーの中の相対パスを通す" || ng "門番の git が ../a を通さない"
# ---- 32 周目の指摘 ----
# escalation-check --local: 追跡済みのファイルが多くても（一覧が環境変数の上限を超えても）、未追跡の複写の判定が失敗しない
r32a="$T/r32a"; mkdir -p "$r32a" && ( cd "$r32a" && git init -q -b main && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env \
  && ld="d/$(printf 'L%.0s' $(seq 1 110))" && mkdir -p "$ld" && for i in $(seq 1 4500); do echo x > "$ld/f$i"; done \
  && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD && git checkout -qb feat && cp .env plain.txt ) >/dev/null 2>&1
o32a="$(cd "$r32a" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o32a" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check --local: 追跡済みのファイルが多くても、未追跡の複写の判定が失敗しない" || ng "escalation-check（32 周目 大きなリポジトリ）: $(printf '%s' "$o32a" | head -c 300)"
# escalation-check: 履歴の git log には --find-copies-harder をかけない（コミットごとに全部のファイルと比べて遅い）。
# それでも、枝の途中で足して消した、変更していない秘密情報のファイルの複写（中身が同じ）は秘密情報にする
mkdir -p "$T/fgit32"; printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$T/fgit32.log" "$(command -v git)" > "$T/fgit32/git"; chmod +x "$T/fgit32/git"
r32c="$T/r32c"; mkdir -p "$r32c" && ( cd "$r32c" && git init -q -b main && printf 'SECRETBODY=eval(1)\nA=1\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env plain.txt && G add plain.txt && G commit -qm cp && G rm -q plain.txt && G commit -qm rm && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
rm -f "$T/fgit32.log"
o32c="$(cd "$r32c" && PATH="$T/fgit32:$PATH" "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o32c" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check: 枝の途中で足して消した、変更していない秘密情報のファイルの複写も秘密情報にする" || ng "escalation-check（32 周目 履歴の複写）: $o32c"
! grep -E '^log .*--find-copies-harder|^diff-tree .*--find-copies-harder' "$T/fgit32.log" >/dev/null 2>&1 && [ -s "$T/fgit32.log" ] && ok "escalation-check: 履歴の git log・diff-tree に --find-copies-harder をかけない" || ng "escalation-check（32 周目 履歴の harder）: $(grep -E 'find-copies-harder' "$T/fgit32.log" | head -2)"
o32d="$(cd "$r32c" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o32d" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and "plain.txt" in d["secret_paths"], d' 2>/dev/null && ok "escalation-check --local: push 前の履歴の、変更していない秘密情報のファイルの複写も秘密情報にする" || ng "escalation-check（32 周目 --local 履歴の複写）: $o32d"
# escalation-check --local: " で始まる名前の未追跡のファイルも、その名前のまま中身を比べる（hash-object が引用符を外さない）
r32f="$T/r32f"; mkdir -p "$r32f" && ( cd "$r32f" && git init -q -b main && printf 'SECRETBODY=eval(1)\n' > .env && G add -f .env && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env '"plain"' && echo other > plain ) >/dev/null 2>&1
o32f="$(cd "$r32f" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o32f" | no_secret_body '"plain"' 2>/dev/null && ok "escalation-check --local: \" で始まる名前の未追跡の複写も秘密情報にする" || ng "escalation-check（32 周目 引用符の名前）: $o32f"
# gate: 0 件の集計の行の「Severity: High」は明示の High にしない。件数が 1 以上なら High
# gate: Critical: の後ろが件数だけでない行（Critical: 0-length …）は集計の行にしない
out="$(python3 -I - "$here" <<'PY32' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("| Severity: High | 0 findings |\nNo problems found.\n")
assert v != "block", ("zero-sev-row", v, lv)
v, lv = gate.devin_verdict("- Severity: High: 0 issues\n- Severity: Medium: 0 issues\nNo problems found.\n")
assert v != "block", ("zero-sev-list", v, lv)
v, lv = gate.devin_verdict("| Severity: High | 2 findings |\nNo problems found.\n")
assert v == "block", ("two-sev-row", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\nCritical: 0-length buffer at b.c:3 allows overflow\n")
assert v == "block", ("critical-0-length", v, lv)
v, lv = gate.devin_verdict("```\nCritical: 0-length buffer at b.c:3 allows overflow\n```\n[Low] a.py:1 x\n")
assert v == "block", ("critical-0-length-fenced", v, lv)
v, lv = gate.devin_verdict("| P1 | 0 |\nNo problems found.\n")
assert v == "pass", ("zero-p1", v, lv)
v, lv = gate.devin_verdict("Critical: 1 finding\nNo problems found.\n")
assert v == "block", ("critical-count", v, lv)
print("ok")
PY32
)"
[ "$out" = "ok" ] && ok "gate: 0 件の集計の行の Severity: High を High にせず、Critical: 0-length … の指摘を集計にしない" || ng "gate（32 周目）: $out"
# devin-sandbox: --launch-exe のプログラムは、sandbox-exec からの最初の起動だけに許す（シェルから起動し直させない）
python3 -I "$here/gate.py" devin-sandbox --dst "$T/sb32.sb" --exe /bin/bash --launch-exe /bin/echo >/dev/null 2>&1
grep -qF '(allow process-exec (require-all (literal "/bin/echo") (signing-identifier "com.apple.sandbox-exec")))' "$T/sb32.sb" 2>/dev/null \
  && ! grep -E '^\(allow process-exec .*\(literal "/bin/echo"\)' "$T/sb32.sb" | grep -qv 'sandbox-exec' && ok "devin-sandbox: --launch-exe は sandbox-exec からの起動だけに許す" || ng "devin-sandbox（32 周目）: $(cat "$T/sb32.sb" 2>/dev/null | head -5)"
if [ "$(uname)" = Darwin ] && command -v sandbox-exec >/dev/null 2>&1; then
  sandbox-exec -f "$T/sb32.sb" /bin/echo direct >/dev/null 2>&1 && ok "devin-sandbox: sandbox-exec からは --launch-exe のプログラムを起動できる" || ng "devin-sandbox: sandbox-exec から起動できない"
  o32s="$(sandbox-exec -f "$T/sb32.sb" /bin/bash -c 'echo shell-ok; /bin/echo again' 2>/dev/null)"
  [ "$o32s" = "shell-ok" ] && ok "devin-sandbox: シェルは動くが、シェルから --launch-exe のプログラムを起動し直せない" || ng "devin-sandbox: 起動し直しの実測: [$o32s]"
else echo "  SKIP sandbox-exec が無いので、起動し直しの実測を飛ばす"; fi
# ---- 33 周目の指摘 ----
# escalation-check: 既にある追跡済みのファイルを、変更していない秘密情報のファイルの中身で上書きしたもの（M）も秘密情報にする
r33a="$T/r33a"; mkdir -p "$r33a" && ( cd "$r33a" && git init -q -b main && printf 'SECRETBODY=eval(1)\nA=1\n' > .env && echo old > plain.txt && G add -f .env plain.txt && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env plain.txt && G commit -qam over ) >/dev/null 2>&1
o33a="$(cd "$r33a" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o33a" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check: 追跡済みのファイルを秘密情報の中身で上書きしたものも秘密情報にする" || ng "escalation-check（33 周目 上書き）: $o33a"
r33b="$T/r33b"; mkdir -p "$r33b" && ( cd "$r33b" && git init -q -b main && printf 'SECRETBODY=eval(1)\nA=1\n' > .env && echo old > plain.txt && G add -f .env plain.txt && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && cp .env plain.txt ) >/dev/null 2>&1
o33b="$(cd "$r33b" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o33b" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check --local: 未コミットで追跡済みのファイルを秘密情報の中身で上書きしたものも秘密情報にする" || ng "escalation-check（33 周目 --local 上書き）: $o33b"
# escalation-check: 同じ中身のファイルが多くても、複写の組を全組み合わせで増やさない（中身ごとにまとめる）
r33c="$T/r33c"; mkdir -p "$r33c" && ( cd "$r33c" && git init -q -b main && mkdir -p s && for i in $(seq 1 300); do echo same > "s/a$i"; done && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && mkdir -p t && for i in $(seq 1 300); do echo same > "t/b$i"; done && G add . && G commit -qm many ) >/dev/null 2>&1
mkdir -p "$T/esc33tmp"
o33c="$(cd "$r33c" && TMPDIR="$T/esc33tmp" bash -c '"$1" --base origin/main & p=$!; m=0; while kill -0 $p 2>/dev/null; do s=$(cat "$2"/escalation-pairs.* 2>/dev/null | wc -l); [ "$s" -gt "$m" ] && m=$s; sleep 0.05; done; wait $p; echo "MAXPAIRS=$m" >&2' _ "$ESC" "$T/esc33tmp" 2>"$T/esc33.err")"
mx="$(sed -n 's/^MAXPAIRS=//p' "$T/esc33.err")"
printf '%s' "$o33c" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "error" not in d and d["secret_paths"] == [], d' 2>/dev/null && [ "${mx:-0}" -lt 20000 ] && ok "escalation-check: 同じ中身のファイルが多くても、複写の組を全組み合わせで増やさない（最大 ${mx:-0} 行）" || ng "escalation-check（33 周目 組の数）: max=${mx:-?} $(printf '%s' "$o33c" | head -c 200)"
# gate: 位置の無い P1: の指摘・太字の High の見出しの下の指摘・フェンスで囲んだ回答も High にする
out="$(python3 -I - "$here" <<'PY33' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 x\nP1: The service stops on startup.\n")
assert v == "block", ("p1-noloc", v, lv)
v, lv = gate.devin_verdict("[Low] utils.py:3 unused import\n\n**High Issues**\n- auth.py:40 SQL injection via string concatenation\n")
assert v == "block", ("bold-high-label", v, lv)
v, lv = gate.devin_verdict("```\n**High Issues**\n- auth.py:40 SQL injection\n```\n")
assert v == "block", ("fenced-bold-high", v, lv)
v, lv = gate.devin_verdict("Critical: none\nNo problems found.\n")
assert v == "pass", ("critical-none", v, lv)
v, lv = gate.devin_verdict("| P1 | 0 |\nNo problems found.\n")
assert v == "pass", ("zero-p1", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\n**Low Issues**\n- b.py:2 y\n")
assert v == "must-address", ("bold-low-label", v, lv)
print("ok")
PY33
)"
[ "$out" = "ok" ] && ok "gate: 位置の無い P1: の指摘、太字の High の見出しの下の指摘、フェンスで囲んだ回答を High にする" || ng "gate（33 周目）: $out"
# gate merge-secrets: 範囲の外の判定で秘密情報のファイルが増えたら、本文の理由を伏せる
printf '{"escalate": true, "reasons": ["B:content:SECRETBODY=eval(1)", "A:path:x.sh"], "secret_paths": []}\n' > "$T/m33.json"
printf '{"secret_paths": ["plain.txt"]}\n' > "$T/m33f.json"
python3 -I "$here/gate.py" merge-secrets --esc "$T/m33.json" --full "$T/m33f.json" >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "plain.txt" in d["secret_paths"] and not any("SECRETBODY" in r for r in d["reasons"]) and "A:path:x.sh" in d["reasons"], d' "$T/m33.json" 2>/dev/null && ok "merge-secrets: 秘密情報のファイルが増えたら本文の理由を伏せる" || ng "merge-secrets（33 周目）: $(cat "$T/m33.json")"
printf '{"escalate": true, "reasons": ["B:content:SECRETBODY=eval(1)"], "secret_paths": ["a.env"]}\n' > "$T/m33.json"
printf '{"secret_paths": ["a.env"]}\n' > "$T/m33f.json"
python3 -I "$here/gate.py" merge-secrets --esc "$T/m33.json" --full "$T/m33f.json" >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["reasons"] == ["B:content:SECRETBODY=eval(1)"], d' "$T/m33.json" 2>/dev/null && ok "merge-secrets: 秘密情報のファイルが増えなければ理由を変えない" || ng "merge-secrets（33 周目 同じ）: $(cat "$T/m33.json")"
# ---- 34 周目の指摘 ----
# escalation-check: リンクを普通のファイルに置き換えて秘密情報の中身にしたもの（T）も秘密情報にする
r34a="$T/r34a"; mkdir -p "$r34a" && ( cd "$r34a" && git init -q -b main && printf 'SECRETBODY=eval(1)\nA=1\n' > .env && ln -s x plain.txt && G add -f .env plain.txt && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && rm plain.txt && cp .env plain.txt && G add plain.txt && G commit -qm t ) >/dev/null 2>&1
o34a="$(cd "$r34a" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o34a" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check: リンクから普通のファイルに変えて秘密情報の中身にしたもの（T）も秘密情報にする" || ng "escalation-check（34 周目 T）: $o34a"
# escalation-check: マージで足した秘密情報の中身で、後のコミットが上書きしたファイルも秘密情報にする（マージも親から子の順に見る）
r34b="$T/r34b"; mkdir -p "$r34b" && ( cd "$r34b" && git init -q -b main && echo old > plain.txt && G add plain.txt && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb side && printf 'K=0\n' > .env && G add -f .env && G commit -qm env \
  && git checkout -qb feat main && echo f > f.txt && G add f.txt && G commit -qm f && { G merge -q --no-commit --no-ff side || true; } \
  && printf 'SECRETBODY=eval(1)\nA=1\n' > .env && G add -f .env && G commit -qm merge \
  && cp .env plain.txt && G commit -qam over && G rm -q .env && G commit -qm rm ) >/dev/null 2>&1
o34b="$(cd "$r34b" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o34b" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check: マージで足した秘密情報の中身で上書きしたファイルも秘密情報にする" || ng "escalation-check（34 周目 マージの順）: $o34b"
# escalation-check --local: 追跡済みの改行入りの名前のファイルの写しがあれば、判定失敗（終了コード 2 と error の JSON）にする
# （写しでなければ止めない。41 周目の指摘）
r34c="$T/r34c"; mkdir -p "$r34c" && ( cd "$r34c" && git init -q -b main && printf 'x\n' > "$(printf 'a\nb')" && echo y > c.txt && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD && git checkout -qb feat && printf 'x\n' > u.txt ) >/dev/null 2>&1
o34c="$(cd "$r34c" && "$ESC" --local 2>/dev/null)"; rc34c=$?
[ $rc34c -eq 2 ] && printf '%s' "$o34c" | grep -q '"error"' && ok "escalation-check --local: 追跡済みの名前に改行があれば終了コード 2 と error を返す" || ng "escalation-check（34 周目 終了コード）: rc=$rc34c $o34c"
# 門番の git: ファイルのパスは直上の親を実パスにして確かめる（絶対パスの作業コピーの中のファイルは通し、途中のリンクの先が外なら拒む）
( cd "$T/gwr" && "$gw2" log -1 --oneline -- "$T/gwr/a" >/dev/null 2>&1 ) && ok "門番の git は作業コピーの中のファイルの絶対パスを通す" || ng "門番の git が絶対パスの中のファイルを拒んだ: $( cd "$T/gwr" && "$gw2" log -1 --oneline -- "$T/gwr/a" 2>&1 )"
mkdir -p "$T/gwout34" "$T/gwr/sub34" && echo s > "$T/gwout34/f" && ln -sfn "$T/gwout34" "$T/gwr/sub34/lnk"
e34="$( cd "$T/gwr" && "$gw2" log -1 --oneline -- sub34/lnk/f 2>&1 >/dev/null )"; rc34=$?
[ $rc34 -ne 0 ] && printf '%s' "$e34" | grep -q 'outside the review copy' && ok "門番の git は途中のリンクの先が外のファイルを拒む" || ng "門番の git が途中のリンクを通した: rc=$rc34 $e34"
rm -rf "$T/gwr/sub34"
# gate: 番号付きの P1: の指摘は High、件数 0 の High の見出しは High にしない
out="$(python3 -I - "$here" <<'PY34' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 x\n1. P1: Startup fails when the cache is empty.\n")
assert v == "block", ("numbered-p1", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\n\n## High Severity Findings (0)\n")
assert v == "must-address", ("zero-high-heading", v, lv)
v, lv = gate.devin_verdict("## High Severity Findings (1)\n- auth.py:40 SQL injection\n")
assert v == "block", ("one-high-heading", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\n**High Issues (0)**\n")
assert v == "must-address", ("zero-high-bold", v, lv)
print("ok")
PY34
)"
[ "$out" = "ok" ] && ok "gate: 番号付きの P1: を High にし、件数 0 の High の見出しは High にしない" || ng "gate（34 周目）: $out"
# devin-sandbox: シグナルは同じサンドボックスの中のプロセスにだけ送らせる（34 周目の own-security の指摘）
rm -f "$T/sb34.sb"; python3 -I "$here/gate.py" devin-sandbox --dst "$T/sb34.sb" --exe /bin/bash --exe /bin/sleep >/dev/null 2>&1
grep -qx '(deny signal)' "$T/sb34.sb" 2>/dev/null && grep -qx '(allow signal (target same-sandbox))' "$T/sb34.sb" && ok "devin-sandbox: シグナルを同じサンドボックスの中に限る" || ng "devin-sandbox（34 周目 signal）: $(cat "$T/sb34.sb" 2>/dev/null | head -5)"
if [ "$(uname)" = Darwin ] && command -v sandbox-exec >/dev/null 2>&1; then
  sleep 30 & sp34=$!
  o34s="$(sandbox-exec -f "$T/sb34.sb" /bin/bash -c "/bin/sleep 20 & p=\$!; kill \$p && echo inner-ok; kill -0 $sp34 2>/dev/null && echo outer-visible || echo outer-denied" 2>/dev/null)"
  kill "$sp34" 2>/dev/null
  [ "$o34s" = "$(printf 'inner-ok\nouter-denied')" ] && ok "devin-sandbox: 中の子は止められ、外のプロセスにはシグナルを送れない" || ng "devin-sandbox（34 周目 signal 実測）: [$o34s]"
else echo "  SKIP sandbox-exec が無いので、シグナルの実測を飛ばす"; fi
# devin-sandbox: --signed-id があれば、devin 自身からの起動し直しも許す（本物の devin 3000.16.16 はレビューの経路で自分を
# 起動し直し、sandbox-exec からだけでは非ゼロ終了になった。34 周目の実機の確認）。シェルからは許さない
rm -f "$T/sb34l.sb"; python3 -I "$here/gate.py" devin-sandbox --dst "$T/sb34l.sb" --exe /bin/bash --launch-exe /bin/echo --signed-id devin >/dev/null 2>&1
grep -qF '(allow process-exec (require-all (literal "/bin/echo") (require-any (signing-identifier "com.apple.sandbox-exec") (signing-identifier "devin"))))' "$T/sb34l.sb" 2>/dev/null && ok "devin-sandbox: --signed-id があれば devin 自身からの起動も許す" || ng "devin-sandbox（34 周目 起動し直し）: $(grep process-exec "$T/sb34l.sb" 2>/dev/null)"
if [ "$(uname)" = Darwin ] && command -v sandbox-exec >/dev/null 2>&1; then
  o34l="$(sandbox-exec -f "$T/sb34l.sb" /bin/bash -c 'echo shell-ok; /bin/echo again' 2>/dev/null)"
  [ "$o34l" = "shell-ok" ] && ok "devin-sandbox: devin 自身を許しても、シェルからは起動し直せない" || ng "devin-sandbox（34 周目 シェル）: [$o34l]"
else echo "  SKIP sandbox-exec が無いので、起動し直しの実測を飛ばす"; fi
# ---- 35 周目の指摘 ----
# gate: 件数付きの High の見出し（**High Issues (1)**・## High Issues (2)）は、下の行に位置が無くても High。
# 件数 0 の見出しだけの出力は、最後の救いの High の単語にも数えない（読めない出力のまま）
out="$(python3 -I - "$here" <<'PY35' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 x\n\n**High Issues (1)**\n- The service crashes on startup.\n")
assert v == "block", ("bold-count-1", v, lv)
v, lv = gate.devin_verdict("## High Issues (2)\n- crashes\n[Low] a.py:1 x\n")
assert v == "block", ("heading-count-2", v, lv)
v, lv = gate.devin_verdict("**High Issues (0)**\n")
assert v is None, ("bold-count-0-only", v, lv)
v, lv = gate.devin_verdict("## High Issues (0)\n")
assert v is None, ("heading-count-0-only", v, lv)
v, lv = gate.devin_verdict("**Medium Issues (2)**\n\nNo problems found.\n")
assert v is None, ("medium-count-2-none", v, lv)
v, lv = gate.devin_verdict("**High Issues (0)**\n\nNo problems found.\n")
assert v == "pass", ("bold-count-0-none", v, lv)
# 件数どおりに段の行がある、ふつうの出力は読めないものにしない
v, lv = gate.devin_verdict("## Medium Issues (1)\n[Medium] a.py:1 x\n")
assert v == "must-address" and not lv["loose"], ("medium-heading-ok", v, lv)
v, lv = gate.devin_verdict("**Medium Issues (2)**\n[Medium] a.py:1 x\n[Medium] b.py:2 y\n")
assert v == "must-address" and not lv["loose"], ("medium-bold-ok", v, lv)
print("ok")
PY35
)"
[ "$out" = "ok" ] && ok "gate: 件数が 1 以上の High の見出しは位置が無くても High、件数 0 の見出しだけなら High にしない" || ng "gate（35 周目 見出しの件数）: $out"
# escalation-check --local: 未追跡のファイルの照合で clean フィルターを動かさない（required の失敗で判定全体が止まる・
# 副作用が起きる。35 周目の指摘）。core.autocrlf の CRLF の複写は、CR を外した中身でも照合して見つける
r35f="$T/r35f"; mkdir -p "$r35f" && ( cd "$r35f" && git init -q -b main && echo '*.bin filter=x' > .gitattributes && echo y > c.txt && G add . && G commit -qm init \
  && git update-ref refs/remotes/origin/main HEAD && git checkout -qb feat && git config filter.x.clean "touch $r35f/SIDE; false" && git config filter.x.required true && echo u > u.bin ) >/dev/null 2>&1
o35f="$(cd "$r35f" && "$ESC" --local 2>/dev/null)"; rc35f=$?
[ $rc35f -eq 0 ] && ! printf '%s' "$o35f" | grep -q '"error"' && [ ! -e "$r35f/SIDE" ] && ok "escalation-check --local: 未追跡のファイルの照合で clean フィルターを動かさない（required の失敗で止まらない）" || ng "escalation-check（35 周目 filter）: rc=$rc35f side=$([ -e "$r35f/SIDE" ] && echo y) $o35f"
r35c="$T/r35c"; mkdir -p "$r35c" && ( cd "$r35c" && git init -q -b main && git config core.autocrlf true && printf 'SECRETBODY=eval(1)\r\nA=1\r\n' > .env && G add -f .env && G commit -qm init \
  && git update-ref refs/remotes/origin/main HEAD && git checkout -qb feat && cp .env plain.txt ) >/dev/null 2>&1
o35c="$(cd "$r35c" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o35c" | no_secret_body plain.txt 2>/dev/null && ok "escalation-check --local: core.autocrlf で LF にした秘密情報のファイルの CRLF の写しも秘密情報にする" || ng "escalation-check（35 周目 CRLF）: $o35c"
# ---- 36 周目の指摘 ----
# gate: フェンスの外に [Low] や「No problems found.」があり、フェンスの中に件数付きの High の見出しがあれば High
out="$(python3 -I - "$here" <<'PY36' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 x\n\n```\n## High Issues (1)\n- The service crashes on startup.\n```\n")
assert v == "block", ("fenced-heading-low", v, lv)
v, lv = gate.devin_verdict("No problems found.\n\n```\n**High Issues (1)**\n- crashes\n```\n")
assert v == "block", ("fenced-bold-none", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\n\n```\n## High Issues (0)\n```\n")
assert v == "must-address", ("fenced-zero", v, lv)
print("ok")
PY36
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の件数付きの High の見出しも High にする（件数 0 は数えない）" || ng "gate（36 周目 フェンスの見出し）: $out"
# ---- 38 周目の指摘 ----
# gate: フェンスの外に「No problems found.」か段の行があり、フェンスの中に位置の無い [High] があれば High
out="$(python3 -I - "$here" <<'PY38' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("No problems found.\n\n```\n[High] SQL injection in the login handler.\n```\n")
assert v == "block", ("fenced-high-none", v, lv)
v, lv = gate.devin_verdict("[Low] a.py:1 x\n\n```\n[High] SQL injection in the login handler.\n```\n")
assert v == "block", ("fenced-high-low", v, lv)
v, lv = gate.devin_verdict("No problems found.\n\n```\n[Medium] missing check.\n```\n")
assert v is None, ("fenced-medium-none", v, lv)
print("ok")
PY38
)"
[ "$out" = "ok" ] && ok "gate: フェンスの中の位置の無い段の行も数える（[High] は High）" || ng "gate（38 周目 フェンスの位置の無い段）: $out"
# ---- 39 周目の指摘 ----
# gate: 段の見出し（### High）の下の、位置も段も無い箇条書きも、その見出しの段の指摘として数える（「- None」は数えない）。
# 捨てた Devin の出力が読めない形（段も位置も「No problems found.」も無い文章）なら、DISCARDED に unreadable=1 を残して MUST-ADDRESS
out="$(python3 -I - "$here" "$T" <<'PY39' 2>&1
import os, subprocess, sys
sys.path.insert(0, sys.argv[1])
import gate
v, lv = gate.devin_verdict("[Low] a.py:1 typo\n\n### High\n- Crashes on empty input.\n")
assert v == "block", ("high-section-bullet", v, lv)
v, lv = gate.devin_verdict("### High\n- None\n\n### Low\n[Low] a.py:1 typo\n")
assert v == "must-address", ("high-section-none", v, lv)
v, lv = gate.devin_verdict("### Medium\n[Medium] a.py:1 race\n  - Suggestion: add a lock.\n")
assert v == "must-address", ("medium-sub-bullet", v, lv)
d = os.path.join(sys.argv[2], "d39"); os.makedirs(d, exist_ok=True)
f = os.path.join(d, "prose.md")
open(f, "w").write("The new admin endpoint lacks an authentication check and anyone can call it.\n")
r = subprocess.run([sys.executable, "-I", os.path.join(sys.argv[1], "gate.py"), "devin-count", "--file", f], capture_output=True, text=True)
assert "unreadable=1" in r.stdout, ("count", r.stdout, r.stderr)
open(os.path.join(d, "own-review.md"), "w").write("## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n")
open(os.path.join(d, "codex-review.md"), "w").write("No findings.\n")
open(os.path.join(d, "status.txt"), "w").write("FALLBACK devin-review -> codex-review (テスト)\nstarted codex-review pid=1\nok codex-review 1 lines\n"
                                                 "DISCARDED devin-review high=0 medium=0 low=0 loose=0 loose_high=0 unlabeled=0 unreadable=1\n")
s = gate.summarize(d)
assert s["floor"] == "must-address" and any(i["source"] == "discarded:devin-review" for i in s["auto_items"]), s
print("ok")
PY39
)"
[ "$out" = "ok" ] && ok "gate: High の見出しの下の位置の無い箇条書きを High にし、捨てた読めない出力を MUST-ADDRESS にする" || ng "gate（39 周目）: $out"
# ---- 40 周目の指摘 ----
# gate: 段の見出しの下の、字下げした（空白 2 文字・タブ）位置の無い箇条書きも、見出しの段の指摘として数える。
# 段の行（[Medium] …）の子の箇条書き（Suggestion など）は数えない。フェンスの中も同じ。
# 捨てた Devin の出力（.failed.md）が読めない形（段も位置も「No problems found.」も無い文章）なら MUST-ADDRESS の項目を付ける
out="$(python3 -I - "$here" "$T" <<'PY40' 2>&1
import os, sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("[Low] a.py:1 typo\n\n### High\n  - Crashes on empty input.\n", "block"),
    ("[Low] a.py:1 typo\n\n### High\n\t- Crashes on empty input.\n", "block"),
    ("[Low] a.py:1 typo\n\n### High\n   1. Crashes on empty input.\n", "block"),
    ("### High\n  - None\n\n### Low\n[Low] a.py:1 typo\n", "must-address"),
    ("### Medium\n[Medium] a.py:1 race\n  - Suggestion: add a lock.\n", "must-address"),
    ("### High\n- [Medium] a.py:1 race\n  - Suggestion: add a lock.\n", "must-address"),
    ("### Medium\n- [Medium] a.py:1 race\n    - Suggestion: add a lock.\n\n### Low\n[Low] b.py:2 naming\n", "must-address"),
    ("No problems found.\n\n```\n### High\n  - Crashes on empty input.\n```\n", "block"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
for body, want_item in (("The new admin endpoint lacks an authentication check and anyone can call it.\n", True),
                        ("No problems found.\n", False)):
    d = os.path.join(sys.argv[2], "d40-%d" % want_item); os.makedirs(d, exist_ok=True)
    open(os.path.join(d, "own-review.md"), "w").write("## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n")
    open(os.path.join(d, "codex-review.md"), "w").write("No findings.\n")
    open(os.path.join(d, "status.txt"), "w").write("FALLBACK devin-review -> codex-review (テスト)\nstarted codex-review pid=1\nok codex-review 1 lines\n")
    open(os.path.join(d, "devin-review.failed.md"), "w").write(body)
    s = gate.summarize(d)
    has = any(i["source"] == "discarded:devin-review" for i in s["auto_items"])
    assert has == want_item, (body, s)
    if want_item:
        assert s["floor"] == "must-address", s
print("ok")
PY40
)"
[ "$out" = "ok" ] && ok "gate: 見出しの下の字下げした箇条書きを数え（段の行の子は数えない）、捨てた読めない出力（.failed.md）に項目を付ける" || ng "gate（40 周目）: $out"
# escalation-check.sh: 改名は、秘密情報の判定には元の名前も数えるが、規模（max_files）では 1 件と数える（branch・--local）
r40="$T/r40"; mkdir -p "$r40"
( cd "$r40" && git init -q -b main && echo x > a.txt && echo y > keep.txt && G add . && G commit -qm init && git checkout -qb feat && G mv a.txt b.txt && G commit -qm mv ) >/dev/null 2>&1
rules40="$T/rules40.txt"; { grep -v '^max_files' "$here/../escalation-rules.txt"; printf 'max_files 1\n'; } > "$rules40"
o40b="$(cd "$r40" && bash "$ESC" --base main --rules "$rules40" 2>/dev/null)"
( cd "$r40" && G mv keep.txt kept.txt ) >/dev/null 2>&1
o40l="$(cd "$r40" && bash "$ESC" --local --rules "$rules40" 2>/dev/null)"
python3 -I -c 'import json,sys
for s in sys.argv[1:]:
    d = json.loads(s)
    assert d["files"] == 1 and not any(r.startswith("C:size:files") for r in d["reasons"]), d' "$o40b" "$o40l" 2>/dev/null &&
  ok "escalation-check: 改名は規模の判定で 1 件と数える（branch・--local）" || ng "改名の件数: $o40b / $o40l"
# gate devin-sandbox --proxy-port: 名前解決の経路（mDNSResponder の UNIX ソケットと DNS の mach サービス）を断る
rm -f "$T/sbx/dns.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/dns.sb" --exe "$T/sbx/link" --write-dir "$T/sbx" --proxy-port 9 2>/dev/null
python3 -I - "$T/sbx/dns.sb" <<'PY' && ok "devin-sandbox --proxy-port: DNS の mach サービス（dnssd・mDNSResponder）を断り、mDNSResponder のソケットを許さない" || ng "devin-sandbox（DNS）: $(cat "$T/sbx/dns.sb" 2>/dev/null)"
import sys
s = open(sys.argv[1]).read()
assert "/var/run/mDNSResponder" not in s, s
for n in ('"com.apple.dnssd.service"', '"com.apple.mDNSResponder"', '"com.apple.mDNSResponderHelper"'):
    assert n in s and "(deny mach-lookup" in s, (n, s)
PY
# 実機（macOS の sandbox-exec）で、プロキシのポートだけを許したプロファイルの中から外の名前を引けないことを確かめる
# （外で引けないとき、sandbox-exec が無いときは飛ばす）
if command -v sandbox-exec >/dev/null 2>&1 && python3 -I -c 'import socket; socket.getaddrinfo("example.com", 443)' >/dev/null 2>&1; then
  pyx="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.executable))')"
  rm -f "$T/sbx/dnsr.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sbx/dnsr.sb" --exe "$pyx" --write-dir "$T/sbx" --proxy-port 9 2>/dev/null
  r40d="$(sandbox-exec -f "$T/sbx/dnsr.sb" "$pyx" -I -c 'import socket
for h in ("localhost", "example.com"):
    try:
        socket.getaddrinfo(h, 443); print(h, "resolved")
    except OSError:
        print(h, "blocked")' 2>&1)"
  [ "$r40d" = "$(printf 'localhost resolved\nexample.com blocked')" ] && ok "devin-sandbox --proxy-port: 実機で、中から外の名前を引けない（localhost は引ける）" || ng "実機の名前解決: $r40d"
else
  echo "  SKIP 実機の名前解決（sandbox-exec が無いか、外の名前を引けない）"
fi
# ---- 41 周目の指摘 ----
# gate: 段の語だけの見出し（## High Severity Findings・**High Issues**）は、それ自体を指摘に数えない。見出しの下に中身
# （「- None.」「No high-severity issues found.」のような無しの行と、段の行とその続きを除く）があれば High に数える。
# # の無いまとまりの見出しでも、字下げの基準（直前の指摘）を戻す
out="$(python3 -I - "$here" <<'PY41' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("## High Severity Findings\n- None.\n\n## Low Severity Findings\n[Low] a.py:1 typo\n", "must-address"),
    ("## High Severity Findings\n\n- None.\n\n[Low] a.py:1 typo\n", "must-address"),
    ("## High Severity Findings\nNo high-severity issues found.\n\n## Low\n[Low] a.py:1 typo\n", "must-address"),
    ("## High Severity Findings\n(none)\n\n## Low\n[Low] a.py:1 typo\n", "must-address"),
    ("**High Issues**\n- None\n\n**Low Issues**\n[Low] a.py:1 typo\n", "must-address"),
    ("## High Severity Findings (0)\n\n## Low\n[Low] a.py:1 typo\n", "must-address"),
    ("### High\n[Low] a.py:1 typo\nThe name is misspelled.\n", "must-address"),
    ("### High\n- [Medium] a.py:1 race\n  - Suggestion: add a lock.\n", "must-address"),
    ("[Low] a.py:1 typo\n\n## High Severity Findings\nThe admin route lacks an authentication check.\n", "block"),
    ("[Low] a.py:1 typo\n\n**High Issues**\n  - Missing authentication check on the admin route lets anyone delete users\n", "block"),
    ("[Low] a.py:1 typo\n\n🔴 High\n  - Missing authentication check on the admin route\n", "block"),
    ("[Low] a.py:1 typo\n\n## High Severity Findings\n- The admin route lacks an authentication check.\n", "block"),
    ("No problems found.\n\n```\n[Low] a.py:1 typo\n**High Issues**\n  - Missing auth check\n```\n", "block"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
v, lv = gate.devin_verdict("## High Severity Findings\n- None.\n")
assert v != "block", ("label-only", v, lv)
print("ok")
PY41
)"
[ "$out" = "ok" ] && ok "gate: 段の語だけの見出しは、下に中身があるときだけ High に数え、まとまりの見出しでも字下げの基準を戻す" || ng "gate（41 周目）: $out"
# escalation-check.sh: 比較元の木に改行を含む名前のファイルがあっても、変更していなければ判定できる（branch・--local）。
# その中身を枝で写したときだけは判定できない（止める側）
r41="$T/r41"; mkdir -p "$r41"
( cd "$r41" && git init -q -b main && echo x > a.txt && printf 'nl-body\n' > "$(printf 'n\nl.txt')" && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD && git checkout -qb feat && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
o41b="$(cd "$r41" && bash "$ESC" --base main 2>/dev/null)"; rc41b=$?
( cd "$r41" && echo z > c.txt ) >/dev/null 2>&1
o41l="$(cd "$r41" && bash "$ESC" --local 2>/dev/null)"; rc41l=$?
( cd "$r41" && rm -f c.txt && printf 'nl-body\n' > copy.txt && G add copy.txt && G commit -qm copy ) >/dev/null 2>&1
o41c="$(cd "$r41" && bash "$ESC" --base main 2>/dev/null)"; rc41c=$?
[ $rc41b -eq 0 ] && [ $rc41l -eq 0 ] && python3 -I -c 'import json,sys; [json.loads(x) for x in sys.argv[1:]]' "$o41b" "$o41l" 2>/dev/null && [ $rc41c -eq 2 ] && printf '%s' "$o41c" | grep -q '"error"' &&
  ok "escalation-check: 変更していない改行入りの名前は判定を止めない（その中身の写しだけは止める）" || ng "改行入りの名前: b=$rc41b $o41b / l=$rc41l $o41l / c=$rc41c $o41c"
# escalation-check.sh: UTF-8 でない名前のファイルが昇格・秘密情報のルールに当たっても、出力は正しい JSON（バイトは \u00XX）
r41u="$T/r41u"; mkdir -p "$r41u"
( cd "$r41u" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git checkout -qb feat &&
  b="$(printf 'k=1\n' | git hash-object -w --stdin)" && git update-index --add --cacheinfo "100644,$b,$(printf 'src/auth/\377x.js')" &&
  git update-index --add --cacheinfo "100644,$b,$(printf 'cfg/\376/.env')" && G commit -qm bad ) >/dev/null 2>&1
o41u="$(cd "$r41u" && bash "$ESC" --base main 2>/dev/null)"
printf '%s' "$o41u" | python3 -I -c 'import json,sys
d = json.loads(sys.stdin.buffer.read())
assert d["escalate"] is True and any(r.startswith("A:path:src/auth/") and "ÿ" in r for r in d["reasons"]), d
assert any("þ" in p for p in d["secret_paths"]), d' 2>/dev/null &&
  ok "escalation-check: UTF-8 でない名前も正しい JSON で出す（昇格・秘密情報の判定は保つ）" || ng "UTF-8 でない名前: $(printf '%s' "$o41u" | od -c | head -5)"
# ---- 42 周目の指摘 ----
# gate: 段の見出しの下の「無し」だけの箇条書き（- No high-severity issues found. など）は、本体でもフェンスの中でも
# 指摘に数えない（見出しの中身の判定と同じ広さ）。中身のある箇条書きは今までどおり数える
out="$(python3 -I - "$here" <<'PY42' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("## High Severity Findings\n- No high-severity issues found.\n\n## Low\n[Low] a.py:1 typo\n", "must-address"),
    ("**High Issues**\n- No high severity findings.\n\n**Low Issues**\n[Low] a.py:1 typo\n", "must-address"),
    ("### High\n1. No issues were found.\n\n[Low] a.py:1 typo\n", "must-address"),
    ("### Critical\n- (none)\n\n[Low] a.py:1 typo\n", "must-address"),
    ("[Low] a.py:1 typo\n\n```\n### High\n- No high-severity issues found.\n```\n", "must-address"),
    ("[Low] a.py:1 typo\n\n```\n**High Issues**\n- No vulnerabilities identified.\n```\n", "must-address"),
    ("### High\n- No authentication on the admin route\n\n[Low] a.py:1 typo\n", "block"),
    ("[Low] a.py:1 typo\n\n```\n### High\n- No authentication on the admin route\n```\n", "block"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
print("ok")
PY42
)"
[ "$out" = "ok" ] && ok "gate: 段の見出しの下の「無し」だけの箇条書きは、本体でもフェンスの中でも指摘に数えない" || ng "gate（42 周目 無しの箇条書き）: $out"
# gate: 捨てた Devin の出力の自動の項目は、本文（段の行とその続き・文章全体）にセキュリティの語があれば category=security
# にする（高リスク・昇格の検査に掛ける）。本文を残さない DISCARDED は security= で決め、無い・数えられないならあるとみなす
d="$T/dv42"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf '[High] dv.js:1 admin route\n  Anyone can delete users without an authentication check.\n[Low] b.py:2 typo in the message\n' > "$d/devin-review.failed.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
for k in 1 0 x; do
  case $k in x) sx="" ;; *) sx=" security=$k" ;; esac
  printf 'started devin-deep pid=3\nDISCARDED devin-deep high=1 medium=0 low=0 loose=0 loose_high=0 unlabeled=0 unreadable=0%s\nFALLBACK devin-deep -> codex-astra (x)\nstarted codex-astra pid=4\nok codex-astra 1 lines\n' "$sx" > "$d/status-security.txt"
  printf 'No findings.\n' > "$d/codex-astra.md"
  python3 "$GP" summary --run "$d" | python3 -c 'import json,sys
k = sys.argv[1]
d = json.load(sys.stdin)
a = {(i["source"], i["file"]): i for i in d["auto_items"] if i["source"].startswith("discarded:")}
assert a[("discarded:devin-review", "dv.js")]["category"] == "security", a
assert a[("discarded:devin-review", "b.py")]["category"] == "", a
assert a[("discarded:devin-deep", "")]["category"] == ("" if k == "0" else "security"), a' "$k" 2>/dev/null || { ng "dv42（security=${k}）: $(python3 "$GP" summary --run "$d" | head -c 900)"; continue; }
  ok "gate: 捨てた Devin の項目のセキュリティ（指摘ごと・DISCARDED の security=${k}）を category に残す"
done
c1="$(printf '[High] a.py:1 leaks the session token\n' > "$T/dc42a.md"; python3 "$GP" devin-count --file "$T/dc42a.md")"
c0="$(printf '[Low] a.py:1 typo in the message\n' > "$T/dc42b.md"; python3 "$GP" devin-count --file "$T/dc42b.md")"
case "$c1|$c0" in *" security=1|"*" security=0") ok "devin-count: 本文のセキュリティの語の有無を security= で出す（本文は出さない）" ;; *) ng "devin-count: $c1 / $c0" ;; esac
# ---- 43 周目の指摘 ----
# gate: 段の語だけの見出し（## High:・**High**・High:）は具体的な指摘にしない（下の中身で数える）。Medium・Low の
# まとまりの見出しの下の、位置も段も無い箇条書きも、読めない形の指摘として数える（「No problems found.」で PASS にしない）
out="$(python3 -I - "$here" <<'PY43' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("## High:\n- None.\n\nNo problems found.\n", "pass", 0),
    ("**High**\n- None.\n\nNo problems found.\n", "pass", 0),
    ("High:\n- None.\nNo problems found.\n", "pass", 0),
    ("**High:**\n- None.\n\n[Low] a.py:1 typo\n", "must-address", 1),
    ("**Medium Findings**\n- The cache is never invalidated\n\nNo problems found.\n", None, 0),
    ("**Low Issues**\n- Typo in the log message\n\nNo problems found.\n", None, 0),
    ("## Medium\n- The cache is never invalidated\n\nNo problems found.\n", None, 0),
    ("**Medium Findings**\n- None.\n\nNo problems found.\n", "pass", 0),
    ("**High**\n- Missing authentication on the admin route\n", "block", 0),
    ("**High**\nThe admin route lacks an authentication check.\n", "block", 0),
    ("[High]\nThe admin route lacks an authentication check.\n", "block", 1),
    ("**High:** a.py:3 missing auth\n", "block", 1),
]
for text, want, nf in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
    assert len(gate.devin_findings(text)) == nf, (text, gate.devin_findings(text))
print("ok")
PY43
)"
[ "$out" = "ok" ] && ok "gate: 段の語だけの見出しは指摘にせず、Medium・Low の見出しの下の位置の無い箇条書きも数える" || ng "gate（43 周目 見出し）: $out"
# ---- 44 周目の指摘 ----
# gate: 段の見出しの下の、段の無い小見出し（## High の下の ### 指摘の名前）は親の段を引き継ぐ。直前の指摘より深く
# 字下げした位置の参照（補足）は、別の段の無い指摘に数えない
out="$(python3 -I - "$here" <<'PY44' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("## High\n### SQL injection in login\nThe query concatenates input.\n\n[Low] a.py:1 typo\n", "block", None),
    ("## High\n### SQL injection in login\n- a.py:3 builds the query by concatenation\n\n[Low] b.py:1 typo\n", "block", None),
    ("[Low] a.py:1 x\n\n```\n## High\n### Auth\n- missing check\n```\n", "block", None),
    ("## High\n- None.\n\n## Low\n### Typo\n[Low] a.py:1 typo\n", "must-address", None),
    ("## Findings\n### Notes\n[Low] a.py:1 typo\n", "must-address", None),
    ("[Medium] a.py:1 race\n  - See also b.py:9 for the caller\n", "must-address", False),
    ("[Medium] a.py:1 race\n- b.py:9 another problem\n", "must-address", True),
    ("[Low] a.py:1 x\n  - b.py:9 critical auth bypass\n", "block", None),
]
for text, want, unl in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
    assert unl is None or lv["unlabeled"] == unl, (text, lv)
print("ok")
PY44
)"
[ "$out" = "ok" ] && ok "gate: 段の見出しの下の小見出しは親の段を引き継ぎ、字下げした補足の位置は別の指摘に数えない" || ng "gate（44 周目 小見出し）: $out"
# escalation-check: 一時フォルダの名前にバックスラッシュがあっても、秘密情報のファイルの複写先を秘密情報にする
mkdir -p "$T/bs\\n44" && o44="$(cd "$r30c" && TMPDIR="$T/bs\\n44" "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o44" | no_secret_body copy.txt 2>/dev/null && ok "escalation-check: 一時フォルダの名前にバックスラッシュがあっても、複写先を秘密情報にする" || ng "escalation-check（44 周目 バックスラッシュ）: $o44"
# ---- 45 周目の指摘 ----
# escalation-check: 普通のファイルを改名し、元の名前をフォルダにして秘密情報のファイルを足しても、元の名前の差分から
# フォルダの中の秘密情報のファイルの本文を拾わない（差分のファイルを名前の完全一致で絞る）
r45a="$T/r45a"; mkdir -p "$r45a" && ( cd "$r45a" && git init -q -b main && echo plain > conf && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && G mv conf conf2 && mkdir conf && printf 'SECRETBODY=eval(1)\n' > conf/.env && G add -f conf/.env && G commit -qm mv ) >/dev/null 2>&1
o45a="$(cd "$r45a" && "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o45a" | no_secret_body conf/.env 2>/dev/null && ok "escalation-check: 元の名前がフォルダになっても、その中の秘密情報のファイルの本文を理由に載せない" || ng "escalation-check（45 周目 フォルダ branch）: $o45a"
r45b="$T/r45b"; mkdir -p "$r45b" && ( cd "$r45b" && git init -q -b main && echo plain > conf && G add . && G commit -qm init && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && G mv conf conf2 && mkdir conf && printf 'SECRETBODY=eval(1)\n' > conf/.env && G add -f conf/.env ) >/dev/null 2>&1
o45b="$(cd "$r45b" && "$ESC" --local 2>/dev/null)"
printf '%s' "$o45b" | no_secret_body conf/.env 2>/dev/null && ok "escalation-check --local: 元の名前がフォルダになっても、その中の秘密情報のファイルの本文を理由に載せない" || ng "escalation-check（45 周目 フォルダ --local）: $o45b"
# run-reviews.sh の devin_copy_secrets: 呼び出し元が元のリポジトリを指す GIT_DIR・GIT_WORK_TREE を渡していても、
# Devin のコピーの再検査はコピーそのものを読む（元のリポジトリには無く、コピーにだけある秘密情報のファイルを数える）
r45o="$T/r45o"; r45c="$T/r45c"; mkdir -p "$r45o" "$r45c" && ( cd "$r45o" && git init -q -b main && echo x > a.txt && G add . && G commit -qm i ) >/dev/null 2>&1 \
  && ( cd "$r45c" && git init -q -b main && echo x > a.txt && G add . && G commit -qm i && printf 'TOKEN=x\n' > .env ) >/dev/null 2>&1
o45c="$( fn="$(sed -n '/^devin_copy_secrets() {$/,/^}$/p' "$here/run-reviews.sh")"; eval "$fn"
  script_dir="$here"; repo_top="$r45o"; py=python3
  GIT_DIR="$r45o/.git" GIT_WORK_TREE="$r45o" devin_copy_secrets "$r45c" 2>/dev/null )"
[ "$o45c" = "1" ] && ok "devin_copy_secrets: 元のリポジトリを指す GIT_DIR・GIT_WORK_TREE があっても、コピーの秘密情報のファイルを数える" || ng "devin_copy_secrets（45 周目 GIT_DIR）: $o45c"
# gate: Medium の見出しの下の、位置も段も無い文章の指摘は、後ろの節の「No problems found.」で消さない（指摘なしはその節だけ）
out="$(python3 -I - "$here" <<'PY45' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("## Medium Findings\nThe service leaks memory under load.\n\n## Low Findings\nNo problems found.\n", None),
    ("**Medium Findings**\nThe service leaks memory under load.\n\n**Low Findings**\nNo problems found.\n", None),
    ("## High\nNo problems found.\n\n## Medium\nNo problems found.\n\n## Low\nNo problems found.\n", "pass"),
    ("## Summary\nThe change looks fine.\n\nNo problems found.\n", "pass"),
    ("## Medium\n[Medium] a.py:1 race\nThe lock is not held.\n\n## Low\nNo problems found.\n", "must-address"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
print("ok")
PY45
)"
[ "$out" = "ok" ] && ok "gate: Medium の見出しの下の文章の指摘を、後ろの節の No problems found. で PASS にしない" || ng "gate（45 周目 節の指摘なし）: $out"
# run-reviews.sh の devin_read_args: 署名の ID を渡したら、Devin の一時フォルダの認証の写しに署名の ID の規則を付け、
# 本物の認証のファイルの読み取りは許さない（写しは許した場所の下にあり、署名の規則が無いとシェル・門番の git からも読める。46 周目の指摘）
r46h="$T/r46h"; r46d="$T/r46d"; r46r="$T/r46r"; mkdir -p "$r46h/xd/devin" "$r46d/data/devin" "$r46r" \
  && printf 'token = "x"\n' > "$r46h/xd/devin/credentials.toml" && cp "$r46h/xd/devin/credentials.toml" "$r46d/data/devin/credentials.toml" \
  && ( cd "$r46r" && git init -q -b main && echo x > a && G add . && G commit -qm i ) >/dev/null 2>&1
o46a="$( fn="$(sed -n '/^devin_read_args() {$/,/^}$/p' "$here/run-reviews.sh")"; eval "$fn"
  HOME="$r46h"; devin_data_real="$r46h/xd"; repo_top="$r46r"; tmp_root="$T/r46tmp"; out=""; wt=""; py=python3; devin_bin=/usr/bin/true
  devin_git=(git)
  devin_read_args "$r46d" "" devin 2>/dev/null | tr '\0' '\n' )"
printf '%s\n' "$o46a" | grep -qxF -- "--signed-read-file" && printf '%s\n' "$o46a" | grep -A1 -xF -- "--signed-read-file" | grep -qxF "$r46d/data/devin/credentials.toml" \
  && ! printf '%s\n' "$o46a" | grep -A1 -xE -- "--(signed-read-file|allow-read-file|allow-read)" | grep -qxF "$r46h/xd/devin/credentials.toml" \
  && ok "devin_read_args: 署名の ID の規則は一時フォルダの認証の写しに付け、本物の認証のファイルは許さない" || ng "devin_read_args（46 周目 認証の写し）: $o46a"
# gate: Medium・Low の見出しの下の、小見出しだけで書いた指摘は、その下に「無し」が無ければ読めない形の指摘に数え、後ろの節の
# 「No problems found.」で PASS にしない（46 周目の指摘）
out="$(python3 -I - "$here" <<'PY46' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("## Medium\n### Race condition in the cache\n\n## Low\nNo problems found.\n", None),
    ("## Medium\n### Race condition in the cache\n", None),
    ("## Low\n### Typo in the log message\n\n## Summary\nNo problems found.\n", None),
    ("## Medium\n### Race condition in the cache\n- None.\n\n## Low\nNo problems found.\n", "pass"),
    ("## Medium\n### No issues found\n\n## Low\nNo problems found.\n", "pass"),
    ("## High\n- None.\n\n## Low\n### Typo\n[Low] a.py:1 typo\n", "must-address"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
print("ok")
PY46
)"
[ "$out" = "ok" ] && ok "gate: Medium・Low の見出しの下の小見出しだけの指摘を、後ろの節の No problems found. で PASS にしない" || ng "gate（46 周目 小見出しだけ）: $out"
# run-reviews.sh の devin_read_args: 本物の認証のファイルは、拒否の場所の外（HOME の外の XDG_DATA_HOME）にあっても明示して断る。
# 写しの署名の規則は、本物の有無に関係なく出す（写しを取った後に本物が消えても、写しを守る。47 周目の指摘）
r47h="$T/r47h"; r47x="$T/r47x"; r47d="$T/r47d"; r47r="$T/r47r"; mkdir -p "$r47h" "$r47x/devin" "$r47d/data/devin" "$r47r" \
  && printf 'token = "x"\n' > "$r47x/devin/credentials.toml" && cp "$r47x/devin/credentials.toml" "$r47d/data/devin/credentials.toml" \
  && ( cd "$r47r" && git init -q -b main && echo x > a && G add . && G commit -qm i ) >/dev/null 2>&1
r47fn="$(sed -n '/^devin_read_args() {$/,/^}$/p' "$here/run-reviews.sh")"
r47run() { ( eval "$r47fn"
  HOME="$r47h"; devin_data_real="$r47x"; repo_top="$r47r"; tmp_root="$T/r47tmp"; out=""; wt=""; py=python3; devin_bin=/usr/bin/true
  devin_git=(git)
  devin_read_args "$r47d" "" "$1" 2>/dev/null | tr '\0' '\n' ); }
o47a="$(r47run devin)"; o47b="$(r47run "")"
rm -f "$r47x/devin/credentials.toml"; o47c="$(r47run devin)"
printf '%s\n' "$o47a" | grep -A1 -xF -- "--deny-read-file" | grep -qxF "$r47x/devin/credentials.toml" \
  && printf '%s\n' "$o47b" | grep -A1 -xF -- "--deny-read-file" | grep -qxF "$r47x/devin/credentials.toml" \
  && printf '%s\n' "$o47c" | grep -A1 -xF -- "--signed-read-file" | grep -qxF "$r47d/data/devin/credentials.toml" \
  && ok "devin_read_args: HOME の外の本物の認証のファイルを明示して断り、写しの署名の規則は本物が無くても出す" || ng "devin_read_args（47 周目）: a=[$o47a] b=[$o47b] c=[$o47c]"
# gate devin-sandbox --deny-read-file: 許し直しの規則の後ろで、そのファイル（リンクとその実体）の読み取りを断る（47 周目の指摘）
mkdir -p "$T/sbx47/ok" "$T/sbx47/real"; printf 'k = 1\n' > "$T/sbx47/real/cred.toml"; ln -s "$T/sbx47/real" "$T/sbx47/ln"; rm -f "$T/sbx47/a.sb"
python3 -I "$GP" devin-sandbox --dst "$T/sbx47/a.sb" --exe /bin/cat --deny-read "$T/sbx47/other" --allow-read "$T/sbx47/ok" --deny-read-file "$T/sbx47/ln/cred.toml" 2>/dev/null
python3 -I - "$T/sbx47/a.sb" "$T/sbx47/real/cred.toml" "$T/sbx47/ln/cred.toml" <<'PY' && ok "devin-sandbox --deny-read-file: 許し直しの後ろで、そのファイルの読み取りを断る" || ng "devin-sandbox --deny-read-file: $(cat "$T/sbx47/a.sb" 2>/dev/null)"
import json, os, sys
ls = open(sys.argv[1]).read().splitlines()
real, ln = os.path.realpath(sys.argv[2]), os.path.abspath(sys.argv[3])
d = [i for i, l in enumerate(ls) if l.startswith("(deny file-read* ") and "(literal %s)" % json.dumps(real) in l and "(literal %s)" % json.dumps(ln) in l]
a = [i for i, l in enumerate(ls) if l.startswith("(allow file-read* ")]
assert d and a and d[-1] > max(a), ls
PY
if command -v sandbox-exec >/dev/null 2>&1 && [ -f "$T/sbx47/a.sb" ]; then
  r47o="$(sandbox-exec -f "$T/sbx47/a.sb" /bin/cat "$T/sbx47/real/cred.toml" 2>/dev/null)"
  [ -z "$r47o" ] && ok "devin-sandbox --deny-read-file: 拒否の場所の外のファイルも sandbox-exec で読めない" || ng "devin-sandbox --deny-read-file: 読めた"
fi
# gate: 「No problems found.」と、段も位置も無い箇条書きの指摘が並んだら PASS にしない。High の見出しの下の「無し」の小見出しは
# High の中身に数えない（47 周目の指摘）
out="$(python3 -I - "$here" <<'PY47' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("No problems found.\n\n1. The app stops at startup.\n", None),
    ("No problems found.\n- The app stops at startup.\n", None),
    ("1. The app stops at startup.\n\nNo problems found.\n", None),
    ("No problems found.\n", "pass"),
    ("- None.\n\nNo problems found.\n", "pass"),
    ("[Low] a.py:1 typo\n  - Suggestion: fix the word\n", "must-address"),
    ("## High\n### No issues found\n\nNo problems found.\n", "pass"),
    ("```\n## High\n### No issues found\n```\nNo problems found.\n", "pass"),
    ("## High\n### Race in the cache\n\nNo problems found.\n", "block"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
print("ok")
PY47
)"
[ "$out" = "ok" ] && ok "gate: No problems found. と段の無い箇条書きの指摘を PASS にせず、High の下の「無し」の小見出しで block にしない" || ng "gate（47 周目 指摘なしと箇条書き）: $out"
# run-reviews.sh の link_target: --local の未追跡のリンクの先は、末尾の改行も含めてそのまま取る（$(readlink) は末尾の改行を
# 落とし、元と違う先を指すリンクを写す。47 周目の指摘）
mkdir -p "$T/r47l"; ln -s $'dv.js\n' "$T/r47l/nl"; ln -s 'a b' "$T/r47l/sp"
o47l="$( fn="$(sed -n '/^link_target() {$/,/^}$/p' "$here/run-reviews.sh")"; eval "$fn"
  link_target "$T/r47l/nl" && [ "$lt" = $'dv.js\n' ] && link_target "$T/r47l/sp" && [ "$lt" = 'a b' ] && ! link_target "$T/r47l/none" 2>/dev/null && echo ok )"
[ "$o47l" = ok ] && ok "link_target: リンクの先を末尾の改行も含めてそのまま取り、読めなければ偽を返す" || ng "link_target（47 周目）: $o47l"
# gate（48 周目の指摘）: 独立した行の「Priority: P1」は High。「No problems found.」があっても、Findings の見出しの下の
# 文章の指摘は PASS にしない。位置の行番号の後ろが「.js」のように続けば、ファイル名の途中として読まない
out="$(python3 -I - "$here" <<'PY48' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("[Low] a.py:1 typo\nPriority: P1\n", "block"),
    ("[Low] a.py:1 typo\nSeverity: P0\n", "block"),
    ("[Low] a.py:1 typo in the priority list\n", "must-address"),
    ("No problems found.\n\n## Findings\nThe app crashes at startup.\n", None),
    ("## Findings\nThe app crashes at startup.\n\nNo problems found.\n", None),
    ("## Findings\nNo problems found.\n", "pass"),
    ("## Summary\nThe change looks fine.\n\nNo problems found.\n", "pass"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
for l, want in [("[Medium] foo:1.js:10 bad", ("foo:1.js", 10)), ("[Medium] a.py:10. bad", ("a.py", 10)),
                ("[Medium] a.py:10:5 bad", ("a.py", 10)), ("[Medium] (a.py:10) bad", ("a.py", 10))]:
    s, _, t = gate.devin_line_info(l)
    assert gate.devin_loc(l, t) == want, (l, want, gate.devin_loc(l, t))
print("ok")
PY48
)"
[ "$out" = "ok" ] && ok "gate: Priority: P1 の行は High、Findings の下の文章は PASS にせず、foo:1.js:10 を foo の 1 行目にしない" || ng "gate（48 周目）: $out"
# run-reviews.sh の devin_read_args: 本物の認証のファイルが HOME の下（実体で見る）なら、HOME の拒否で足りるので
# --deny-read-file を出さない（日本語を含む XDG_DATA_HOME で、プロファイルを作れずに毎回切り替わらないように。48 周目の指摘）
r48h="$T/r48h"; r48d="$T/r48d"; r48r="$T/r48r"; mkdir -p "$r48h/データ/devin" "$r48d/data/devin" "$r48r" \
  && printf 'token = "x"\n' > "$r48h/データ/devin/credentials.toml" \
  && ( cd "$r48r" && git init -q -b main && echo x > a && G add . && G commit -qm i ) >/dev/null 2>&1
o48b="$( fn="$(sed -n '/^devin_read_args() {$/,/^}$/p' "$here/run-reviews.sh")"; eval "$fn"
  HOME="$r48h"; devin_data_real="$r48h/データ"; repo_top="$r48r"; tmp_root="$T/r48tmp"; out=""; wt=""; py=python3; devin_bin=/usr/bin/true
  devin_git=(git)
  devin_read_args "$r48d" "" devin 2>/dev/null | tr '\0' '\n' )"
! printf '%s\n' "$o48b" | grep -qxF -- "--deny-read-file" && printf '%s\n' "$o48b" | grep -qxF -- "--signed-read-file" \
  && ok "devin_read_args: HOME の下の本物の認証には --deny-read-file を出さない（HOME の拒否で断る）" || ng "devin_read_args（48 周目 HOME の下）: $o48b"
# escalation-check: UTF-8 のロケールで不正なバイトの行に一致しない grep（GNU grep など）でも、名前の照合はバイトで行い、
# 秘密情報のファイル（不正なバイトを含むフォルダの .env）を見落とさない（49 周目の指摘）
mkdir -p "$T/u8bin"; cat > "$T/u8bin/grep" <<'SH'
#!/bin/bash
# UTF-8 のロケールでは、不正な UTF-8 のバイトを含む行に一致しない grep のまね（LC_ALL=C なら素通し）
n=0; seen=0; for a in "$@"; do [ $seen = 1 ] && n=$((n+1)); [ "$a" = -- ] && seen=1; done
if [ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" != C ] && [ $seen = 1 ] && [ $n = 1 ]; then
  /usr/bin/perl -ne 'print unless /[\x80-\xff]/' | /usr/bin/grep "$@"; exit $?
fi
exec /usr/bin/grep "$@"
SH
chmod +x "$T/u8bin/grep"
r49="$T/r49"; mkdir -p "$r49" && ( cd "$r49" && git init -q -b main && echo x > a && G add . && G commit -qm i && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && b="$(printf 'TOKEN=x\n' | git hash-object -w --stdin)" \
  && git update-index --add --cacheinfo "100644,$b,$(printf 'd\377/.env')" && G commit -qm s ) >/dev/null 2>&1   # macOS は不正なバイトの名前のファイルを作れないので index に直接置く
o49="$(cd "$r49" && PATH="$T/u8bin:$PATH" LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 "$ESC" --base origin/main 2>/dev/null)"
printf '%s' "$o49" | python3 -I -c 'import json, sys; sp = json.load(sys.stdin).get("secret_paths"); sys.exit(0 if sp else 1)' \
  && ok "escalation-check: UTF-8 のロケールで不正なバイトの行を落とす grep でも、秘密情報のファイルを見落とさない" || ng "escalation-check（49 周目 不正な UTF-8）: $o49"
# gate（49 周目の指摘）: 太字の Findings の見出し・空白を含むパスの行番号の区切り・言語付きのコード例の設定値・Impact の説明
out="$(python3 -I - "$here" <<'PY49' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
cases = [
    ("No problems found.\n\n**Findings**\nThe app crashes at startup.\n", None),
    ("[Low] a.yml:3 the default is noisy\n\n```yaml\nalert:\n  severity: high\n```\n", "must-address"),
    ("[Low] a.py:1 slow loop\n  Impact: high CPU usage on large inputs.\n", "must-address"),
    ("[Low] a.py:1 typo\nSeverity: High\n", "block"),
    ("[Low] a.py:1 typo\nImpact: High.\n", "block"),
    ("[Low] a.py:1 typo\n```\nRisk: High.\n```\n", "block"),
]
for text, want in cases:
    v, lv = gate.devin_verdict(text)
    assert v == want, (text, want, v, lv)
for l, want in [("[Medium] db/query notes:12.sql:42 bad", ("db/query notes:12.sql", 42)), ("[Medium] src/role checks.py:42 bad", ("src/role checks.py", 42))]:
    s, _, t = gate.devin_line_info(l)
    assert gate.devin_loc(l, t) == want, (l, want, gate.devin_loc(l, t))
print("ok")
PY49
)"
[ "$out" = "ok" ] && ok "gate: 太字の Findings・空白を含むパスの行番号・言語付きのコード例・Impact の説明を正しく読む" || ng "gate（49 周目）: $out"
# run-reviews.sh の devin_read_args: 本物の認証が HOME の下でも、許し直す devin の実体のフォルダの下なら --deny-read-file を出す（49 周目の指摘）
r49h="$T/r49h"; r49d="$T/r49d"; r49r="$T/r49r"; mkdir -p "$r49h/share/devin" "$r49d/data/devin" "$r49r" \
  && printf 'token = "x"\n' > "$r49h/share/devin/credentials.toml" && printf '#!/bin/sh\n' > "$r49h/share/devin/devin" && chmod +x "$r49h/share/devin/devin" \
  && ( cd "$r49r" && git init -q -b main && echo x > a && G add . && G commit -qm i ) >/dev/null 2>&1
o49r="$( fn="$(sed -n '/^devin_read_args() {$/,/^}$/p' "$here/run-reviews.sh")"; eval "$fn"
  HOME="$r49h"; devin_data_real="$r49h/share"; repo_top="$r49r"; tmp_root="$T/r49tmp"; out=""; wt=""; py=python3; devin_bin="$r49h/share/devin/devin"
  devin_git=(git)
  devin_read_args "$r49d" "" devin 2>/dev/null | tr '\0' '\n' )"
printf '%s\n' "$o49r" | grep -A1 -xF -- "--deny-read-file" | grep -qxF "$r49h/share/devin/credentials.toml" \
  && ok "devin_read_args: 許し直す devin の実体のフォルダの下の本物の認証には --deny-read-file を出す" || ng "devin_read_args（49 周目）: $o49r"
echo "== PASS $pass / FAIL $fail =="
[ $fail -eq 0 ]
