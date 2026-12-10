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
# ---- Devin の出力の形（決めた形だけを読む。50 周目で、自由な書き方を推し量る読み取りを削った）----
# 形: [High]/[Medium]/[Low] path:line 要約 の行と最後の FINDINGS: <件数>。指摘が無ければ NO_FINDINGS の 1 行だけ。
# 形どおりの High は BLOCK、Medium・Low は MUST-ADDRESS、NO_FINDINGS だけなら PASS。形に合わなければ MUST-ADDRESS 以上
out="$(python3 -I - "$here" <<'PYFMT' 2>&1
import sys, time
sys.path.insert(0, sys.argv[1])
import gate
bad = []
cases = [
    ("[High] app.py:11 SQL injection\nFINDINGS: 1\n", "block", 0),
    ("[Medium] a.py:3 race\n[Low] b.py:4 naming\nFINDINGS: 2\n", "must-address", 0),
    ("[Low] a.py:1 typo\r\nFINDINGS: 1\r\n", "must-address", 0),
    ("NO_FINDINGS\n", "pass", 0),
    ("\nNO_FINDINGS\n\n", "pass", 0),
    ("[High] a.py:1 x\n\n[Low] b.py:2 y\n\nFINDINGS: 2\n", "block", 0),
    # 形に合わない（推し量らない。PASS にしない）
    ("", "must-address", 1),
    ("No problems found.\n", "must-address", 1),
    ("The change looks fine to me.\n", "must-address", 1),
    ("[High] app.py:11 SQL injection\n", "block", 1),                    # 結論の行が無い
    ("[High] app.py:11 x\nFINDINGS: 2\n", "block", 1),                   # 件数が合わない
    ("FINDINGS: 0\n", "must-address", 1),                                # 指摘が無いなら NO_FINDINGS
    ("NO_FINDINGS\n[Low] a.py:1 x\nFINDINGS: 1\n", "must-address", 1),   # 混在
    ("[Medium] a.py:1 x\nFINDINGS: 1\nNO_FINDINGS\n", "must-address", 1),
    ("- [High] app.py:11 x\nFINDINGS: 1\n", "must-address", 1),          # 箇条書き
    ("**[High]** app.py:11 x\nFINDINGS: 1\n", "must-address", 1),        # 装飾
    ("[HIGH] app.py:11 x\nFINDINGS: 1\n", "must-address", 1),            # 大文字
    ("[High] app.py x\nFINDINGS: 1\n", "must-address", 1),               # 行番号が無い
    ("[High] app.py:11\nFINDINGS: 1\n", "must-address", 1),              # 要約が無い
    (" [High] app.py:11 x\nFINDINGS: 1\n", "must-address", 1),           # 行頭の空白
    ("Severity: Blocker app.py:1 x\n[Low] b.py:2 y\nFINDINGS: 1\n", "must-address", 1),   # 50 周目の R2 の形
    ("```\n[High] app.py:11 x\nFINDINGS: 1\n```\n", "block", 1),         # フェンス（50 周目の R7 の形。中の形どおりの行は数える）
    ("[Low] a.py:1 typo\n```yaml\nseverity: high\n```\nFINDINGS: 1\n", "must-address", 1),  # 50 周目の R4 の形
    ("[Low] a.py:1 typo\n## Findings\n- The app stops at startup.\nFINDINGS: 1\n", "must-address", 1),  # 50 周目の R5 の形
]
for t, want, mal in cases:
    v, lv = gate.devin_verdict(t)
    if v != want or bool(lv["malformed"]) != bool(mal):
        bad.append((t, v, want, lv))
# 位置: パスは最初の「:<数字><空白>」まで（空白を含むパス・後ろの別の位置）。コピーの絶対パスは相対にする
for t, want in (
    ("[High] src/a b.py:12 SQL injection; see util.py:4\nFINDINGS: 1", ("High", "src/a b.py", 12)),
    ("[Medium] db/query notes:12.sql:42 x\nFINDINGS: 1", ("Medium", "db/query notes:12.sql", 42)),
    ("[Low] /var/x/ai-review-devin.123.AbC/ai-review-copy.123.devin-review/.github/workflows/b.yml:3 x\nFINDINGS: 1",
     ("Low", ".github/workflows/b.yml", 3)),
):
    f = gate.devin_findings(t)
    if [(x[0], x[2], x[3]) for x in f] != [want]:
        bad.append(("loc", t, f))
# 形に合わない行は指摘に数えない（形どおりの行だけを数える）
if [(x[0], x[3]) for x in gate.devin_findings("[High] a.py:1 x\n- [High] b.py:2 y\nFINDINGS: 1")] != [("High", 1)]:
    bad.append("only formed lines")
# 指摘ごとのセキュリティの語（その行だけで見る）
if gate.devin_findings_security("[High] a.py:1 leaks the session token\n[Low] b.py:2 typo in the message\nFINDINGS: 2") != [True, False]:
    bad.append("security")
# 長い行でも読み取りが詰まらない
t0 = time.time()
gate.devin_verdict("[High] " + "a:1" * 200000 + "\nFINDINGS: 1")
gate.devin_verdict("[High] " + "a " * 200000 + ":1 x\nFINDINGS: 1")
if time.time() - t0 > 3:
    bad.append(("slow", time.time() - t0))
print("ok" if not bad else bad)
PYFMT
)"
[ "$out" = "ok" ] && ok "gate: Devin の出力は決めた形だけを読む（High は BLOCK、Medium・Low は MUST-ADDRESS、NO_FINDINGS は PASS、形に合わなければ MUST-ADDRESS 以上）" || ng "gate（決めた形）: $out"
# gate summary: 形に合わない出力は parse の自動項目（MUST-ADDRESS）、形どおりなら付けない
out="$(python3 -I - "$here" "$T" <<'PYFMT2' 2>&1
import os, sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
def run(name, files):
    d = os.path.join(sys.argv[2], "fmt-" + name); os.makedirs(d, exist_ok=True)
    files = dict({"own-review.md": "## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n"}, **files)
    for k, v in files.items():
        open(os.path.join(d, k), "w").write(v)
    return gate.summarize(d)
for body, floor, parse in (("[High] a.py:1 x\nFINDINGS: 1\n", "block", False), ("[Low] a.py:1 x\nFINDINGS: 1\n", "must-address", False),
                           ("NO_FINDINGS\n", "pass", False), ("No problems found.\n", "must-address", True),
                           ("[High] a.py:1 x\n", "block", True)):
    s = run("n%d" % len(bad) + str(abs(hash(body)) % 10000), {"devin-review.md": body})
    p = [i for i in s["auto_items"] if i["source"] == "parse:devin-review"]
    if s["floor"] != floor or bool(p) != parse or (p and p[0]["tier"] != "MUST-ADDRESS"):
        bad.append((body, s["floor"], p))
# 捨てた出力（.failed.md）: 形どおりの指摘は位置付きの項目、形に合わなければ MUST-ADDRESS の項目、NO_FINDINGS なら項目なし
fb = "FALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n"
s = run("f1", {"devin-review.failed.md": "[High] dv.js:1 admin route lets anyone delete users without an authentication check\n"
                                          "[Low] b.py:2 typo in the message\nFINDINGS: 2\n", "status.txt": fb, "codex-review.md": "No findings.\n"})
a = {(i["file"], i["line"]): i for i in s["auto_items"] if i["source"] == "discarded:devin-review"}
if not (s["floor"] == "block" and a[("dv.js", 1)]["tier"] == "BLOCK" and a[("dv.js", 1)]["category"] == "security"
        and a[("b.py", 2)]["category"] == "" and ("", None) not in a):
    bad.append(("failed", s))
s = run("f2", {"devin-review.failed.md": "The new admin endpoint lacks an authentication check.\n", "status.txt": fb, "codex-review.md": "No findings.\n"})
a = [i for i in s["auto_items"] if i["source"] == "discarded:devin-review"]
if not (s["floor"] == "must-address" and len(a) == 1 and a[0]["tier"] == "MUST-ADDRESS" and a[0]["category"] == "security"):
    bad.append(("failed-malformed", s))
s = run("f3", {"devin-review.failed.md": "NO_FINDINGS\n", "status.txt": fb, "codex-review.md": "No findings.\n"})
if s["floor"] != "pass" or s["auto_items"]:
    bad.append(("failed-none", s))
# 本文を残さない DISCARDED の行
for line, tier, cat in (("high=1 medium=0 low=0 malformed=0 security=1", "BLOCK", "security"),
                        ("high=0 medium=1 low=0 malformed=0 security=0", "MUST-ADDRESS", ""),
                        # 本文の無い形外れは、High だったかを確かめる元が無いので BLOCK（uncounted と同じ。56 周目の指摘）
                        ("high=0 medium=0 low=0 malformed=1 security=0", "BLOCK", ""),
                        ("high=1 medium=0 low=0 malformed=0", "BLOCK", "security"),
                        ("high=0 medium=0 low=0 malformed=1 uncounted", "BLOCK", "security"),
                        ("high=0 medium=0 low=0 malformed=0 security=0", None, None)):
    s = run("d" + str(abs(hash(line)) % 100000), {"status.txt": "started devin-review pid=1\nDISCARDED devin-review " + line + "\n" + fb,
                                                   "codex-review.md": "No findings.\n"})
    a = [i for i in s["auto_items"] if i["source"] == "discarded:devin-review"]
    if tier is None:
        if a or s["floor"] != "pass":
            bad.append((line, s))
    elif not (len(a) == 1 and a[0]["tier"] == tier and a[0]["category"] == cat):
        bad.append((line, a))
print("ok" if not bad else bad)
PYFMT2
)"
[ "$out" = "ok" ] && ok "gate summary: 形に合わない Devin の出力は MUST-ADDRESS の自動項目（本文を残さない DISCARDED の形外れは BLOCK）" || ng "gate summary（決めた形）: $out"
# devin-count: 段の数・形に合わないか・セキュリティの語の有無だけを出す（本文は出さない）
printf '[High] a.py:1 leaks the session token\n[Medium] b.py:2 y\nFINDINGS: 2\n' > "$T/dcf1.md"; printf 'The change looks fine.\n' > "$T/dcf2.md"
[ "$(python3 -I "$GP" devin-count --file "$T/dcf1.md")|$(python3 -I "$GP" devin-count --file "$T/dcf2.md")" = "high=1 medium=1 low=0 malformed=0 security=1|high=0 medium=0 low=0 malformed=1 security=0" ] \
  && ok "devin-count: 段の数・形に合わないか・セキュリティの語の有無だけを出す" || ng "devin-count: $(python3 -I "$GP" devin-count --file "$T/dcf1.md") / $(python3 -I "$GP" devin-count --file "$T/dcf2.md")"
# run-reviews.sh: Devin への指示は形だけを足す（判定の基準を足さない）。数えられなければ uncounted（BLOCK）を残す
grep -qF 'one final line `FINDINGS: N`, where N is the number of problem lines. If you find no problems, output only the single line `NO_FINDINGS`.' "$RR" \
  && grep -qF "echo 'high=0 medium=0 low=0 malformed=1 uncounted'" "$RR" && ok "run-reviews.sh: Devin に決めた形を指示し、数えられない出力は uncounted にする" || ng "run-reviews.sh の Devin の形"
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
printf '{"steps": [{"source": "agent", "model_name": "swe-2-1-high\\u001b[31m x;rm"}, {"source": "agent", "model_name": "%s"}]}\n' "$(printf 'm%.0s' $(seq 1 300))" > "$T/ex.json"
m="$(python3 -I "$GP" devin-models --export "$T/ex.json")"
case "$m" in *$'\033'*|*' '*|*';'*) ng "devin-models が制御文字・空白・記号をそのまま出す: $m" ;; *) [ ${#m} -le 220 ] && ok "devin-models はモデル名の文字を絞り、長さも切る" || ng "devin-models の長さ: ${#m}" ;; esac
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
# gate: 段の直後の、ルート直下の空白を含むファイル名（実在するもの）を切り詰めない
r36="$T/r36"; mkdir -p "$r36" && ( cd "$r36" && git init -q -b main && echo 'FROM x' > "Dockerfile production" ) >/dev/null 2>&1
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
if [ -n "$TOMLPY" ]; then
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
# run-reviews.sh の link_target: --local の未追跡のリンクの先は、末尾の改行も含めてそのまま取る（$(readlink) は末尾の改行を
# 落とし、元と違う先を指すリンクを写す。47 周目の指摘）
mkdir -p "$T/r47l"; ln -s $'dv.js\n' "$T/r47l/nl"; ln -s 'a b' "$T/r47l/sp"
o47l="$( fn="$(sed -n '/^link_target() {$/,/^}$/p' "$here/run-reviews.sh")"; eval "$fn"
  link_target "$T/r47l/nl" && [ "$lt" = $'dv.js\n' ] && link_target "$T/r47l/sp" && [ "$lt" = 'a b' ] && ! link_target "$T/r47l/none" 2>/dev/null && echo ok )"
[ "$o47l" = ok ] && ok "link_target: リンクの先を末尾の改行も含めてそのまま取り、読めなければ偽を返す" || ng "link_target（47 周目）: $o47l"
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
# escalation-check: ルールの照合は元のロケールでも行う（LC_ALL=C だけでは、UTF-8 として正しい非 ASCII の名前の大文字小文字を
# 区別し、プロジェクトの secret の CLÉ\.txt が clé.txt に当たらない。50 周目の指摘）。不正なバイトの名前（上の 49 周目）も見落とさない
r50="$T/r50"; mkdir -p "$r50" && ( cd "$r50" && git init -q -b main && echo x > a && G add . && G commit -qm i && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && b="$(printf 'K=v\n' | git hash-object -w --stdin)" \
  && git update-index --add --cacheinfo "100644,$b,clé.txt" && git update-index --add --cacheinfo "100644,$b,keep.txt" && G commit -qm s ) >/dev/null 2>&1
printf 'secret CLÉ\\.txt$\n' > "$T/r50-local.txt"
o50="$(cd "$r50" && PATH="/usr/bin:/bin" LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 /bin/bash "$ESC" --base origin/main --local-rules "$T/r50-local.txt" 2>/dev/null)"
printf '%s' "$o50" | python3 -I -c 'import json, sys; sp = json.load(sys.stdin).get("secret_paths"); sys.exit(0 if sp == ["clé.txt"] else 1)' \
  && ok "escalation-check: UTF-8 のロケールでは、非 ASCII の名前のルールを大文字小文字を問わずに当てる（CLÉ と clé）" || ng "escalation-check（50 周目 非 ASCII の大文字小文字）: $o50"
# devin-sandbox: 書ける場所（作業コピーを含む）のファイルを実行のコードとして写させない（許した本物の git に DYLD_INSERT_LIBRARIES で
# 書いた dylib を差し込ませない。50 周目の指摘）
mkdir -p "$T/sb50/w/tmp"; rm -f "$T/sb50/p.sb"
python3 -I "$GP" devin-sandbox --dst "$T/sb50/p.sb" --write-dir "$T/sb50/w" --exe /bin/bash --exe "$(command -v git)" 2>/dev/null
grep -qF "(deny file-map-executable (subpath \"$T/sb50/w\")" "$T/sb50/p.sb" && ok "devin-sandbox: 書ける場所のファイルの実行の写像を断る" || ng "devin-sandbox（50 周目）: $(cat "$T/sb50/p.sb" 2>/dev/null)"
if [ "$(uname)" = Darwin ] && command -v sandbox-exec >/dev/null 2>&1 && command -v clang >/dev/null 2>&1; then
  printf '#include <stdio.h>\n#include <stdlib.h>\n__attribute__((constructor)) static void hit(void){FILE*f=fopen(getenv("INJ_MARK"),"w");if(f){fputs("x",f);fclose(f);}}\n' > "$T/sb50/inj.c"
  rg50="$(python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$(command -v git)")"
  rm -f "$T/sb50/p2.sb"; python3 -I "$GP" devin-sandbox --dst "$T/sb50/p2.sb" --write-dir "$T/sb50/w" --exe /bin/bash --exe "$rg50" 2>/dev/null
  if clang -dynamiclib -o "$T/sb50/w/tmp/x.dylib" "$T/sb50/inj.c" 2>/dev/null; then
    INJ_MARK="$T/sb50/w/m0" DYLD_INSERT_LIBRARIES="$T/sb50/w/tmp/x.dylib" "$rg50" --version >/dev/null 2>&1
    sandbox-exec -f "$T/sb50/p2.sb" /bin/bash -c 'INJ_MARK="$1/m1" DYLD_INSERT_LIBRARIES="$1/tmp/x.dylib" "$2" --version' _ "$T/sb50/w" "$rg50" >/dev/null 2>&1
    v50="$(sandbox-exec -f "$T/sb50/p2.sb" /bin/bash -c '"$1" --version' _ "$rg50" 2>/dev/null)"
    if [ ! -e "$T/sb50/w/m0" ]; then echo "  SKIP この git には DYLD_INSERT_LIBRARIES が効かない（サンドボックスの外でも差し込めない）"
    else [ ! -e "$T/sb50/w/m1" ] && [ -n "$v50" ] && ok "sandbox-exec: 書ける場所の dylib は、許した git に差し込めない（git そのものは動く）" || ng "sandbox-exec（50 周目）: m1=$([ -e "$T/sb50/w/m1" ] && echo yes) v=$v50"; fi
  else echo "  SKIP clang で dylib を作れない"; fi
else echo "  SKIP sandbox-exec か clang が無い"; fi
# ---- 51 周目の指摘 ----
# escalation-check: 補助の C の照合が失敗しても、元のロケールで当たった秘密情報の名前を捨てない（rule_grep は出た行を出す）
o51a="$( fn="$(sed -n '/^rule_grep() {$/,/^}$/p' "$ESC")"; eval "$fn"; _user_lc_set=1; _user_lc=en_US.UTF-8; export LC_ALL=C
  mkdir -p "$T/u51bin"; printf '#!/bin/bash\n[ "${LC_ALL:-}" = C ] && exit 2\nexec /usr/bin/grep "$@"\n' > "$T/u51bin/grep"; chmod +x "$T/u51bin/grep"
  printf 'clé.txt\nkeep.txt\n' | PATH="$T/u51bin:$PATH" rule_grep -iE -- 'CLÉ\.txt$'; echo "rc=$?" )"
[ "$o51a" = "$(printf 'clé.txt\nrc=2')" ] && ok "rule_grep: C の照合が失敗しても、元のロケールの一致を出す（終了コードは 2）" || ng "rule_grep（51 周目）: $o51a"
# escalation-check: secret_exempt は、元のロケールか C のどちらかで当たれば外す（UTF-8 として正しい名前は元のロケールで、
# 不正なバイトの名前は C で当てる。和集合で残すと、CLÉ の除外が clé に効かない。51 周目の指摘）
r51="$T/r51"; mkdir -p "$r51" && ( cd "$r51" && git init -q -b main && echo x > a && G add . && G commit -qm i && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && b="$(printf 'K=v\n' | git hash-object -w --stdin)" \
  && git update-index --add --cacheinfo "100644,$b,clé.secret" && git update-index --add --cacheinfo "100644,$b,other.secret" && G commit -qm s ) >/dev/null 2>&1
{ grep -v '^secret' "$here/../escalation-rules.txt"; printf 'secret \\.secret$\nsecret_exempt ^CLÉ\\.secret$\n'; } > "$T/r51-rules.txt"
o51="$(cd "$r51" && PATH="/usr/bin:/bin" LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 /bin/bash "$ESC" --base origin/main --rules "$T/r51-rules.txt" 2>/dev/null)"
printf '%s' "$o51" | python3 -I -c 'import json, sys; sp = json.load(sys.stdin).get("secret_paths"); sys.exit(0 if sp == ["other.secret"] else 1)' \
  && ok "escalation-check: UTF-8 のロケールでは、非 ASCII の secret_exempt も大文字小文字を問わずに外す" || ng "escalation-check（51 周目 exempt）: $o51"
# gate: Devin の指摘のパスは、行番号を外す整形をかけない（docs/release:2026:12 は docs/release:2026 の 12 行目）
out="$(python3 -I - "$here" <<'PY51' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
f = gate.devin_findings("[High] docs/release:2026:12 x\nFINDINGS: 1")
print("ok" if [(x[2], x[3]) for x in f] == [("docs/release:2026", 12)] else f)
PY51
)"
[ "$out" = "ok" ] && ok "gate: Devin の指摘のパスから :数字 を削らない" || ng "gate（51 周目 パス）: $out"
# run-reviews.sh: 早めに待ち終えた（回収した）Devin の PID には、生きているかを尋ねず、シグナルも送らない（番号の使い回し。51 周目の指摘）
sleep 30 & p51=$!
o51k="$( fn="$(sed -n '/^in_devin_pgs() {/p; /^reaped_rev() {/,/^}$/p; /^kill_rev() {/,/^}$/p; /^alive_rev() {/,/^}$/p; /^vn() {/p' "$RR")"; eval "$fn"; devin_pgs=""
  waited_devin_review=1; alive_rev "$p51" devin-review && echo alive || echo dead; kill_rev TERM "$p51" devin-review; sleep 0.2
  kill -0 "$p51" 2>/dev/null && echo kept || echo killed )"
kill "$p51" 2>/dev/null; wait "$p51" 2>/dev/null
[ "$o51k" = "$(printf 'dead\nkept')" ] && ok "回収した Devin の PID は、生きているとみなさず、シグナルも送らない" || ng "kill_rev/alive_rev（51 周目）: $o51k"
python3 -I - "$RR" <<'PY' && ok "wait_group: 回収した Devin は kill -0 より前に終わったものとして扱う" || ng "wait_group（51 周目）: 回収済みの Devin に kill -0 を使う"
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
w = s[s.index("wait_group() {"):]
i = w.index('kill -0 "$p"')
assert "waited_" in w[w.rfind("\n", 0, i - 200):i], w[i - 300:i + 50]
PY
# ---- 52 周目の指摘 ----
# escalation-check: secret_exempt の絞り込み（awk）が失敗したら、空の一覧で秘密情報を消さずに判定エラーにする
mkdir -p "$T/a52bin"; printf '#!/bin/bash\ncase "$*" in *NR\\ ==\\ FNR*|*ENVIRON\\[\\"EX\\"\\]*) exit 2 ;; esac\nexec /usr/bin/awk "$@"\n' > "$T/a52bin/awk"; chmod +x "$T/a52bin/awk"
r52="$T/r52"; mkdir -p "$r52" && ( cd "$r52" && git init -q -b main && echo x > a && G add . && G commit -qm i && git update-ref refs/remotes/origin/main HEAD \
  && git checkout -qb feat && printf 'K=v\n' > .env && G add -f .env && G commit -qm s ) >/dev/null 2>&1
{ cat "$here/../escalation-rules.txt"; printf 'secret_exempt ^nothing-matches-this$\n'; } > "$T/r52-rules.txt"
o52="$(cd "$r52" && PATH="$T/a52bin:/usr/bin:/bin" /bin/bash "$ESC" --base origin/main --rules "$T/r52-rules.txt" 2>/dev/null)"; rc52=$?
[ $rc52 -eq 2 ] && printf '%s' "$o52" | grep -q '"error"' && ok "escalation-check: secret_exempt の絞り込みが失敗したら判定エラーにする（秘密情報を一覧から消さない）" || ng "escalation-check（52 周目 絞り込み）: rc=$rc52 $o52"
out="$(python3 -I - "$here" "$T" <<'PY52' 2>&1
import os, sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
# 捨てた Devin の指摘をまとめる位置の比較は、パスの末尾の :数字 を削らない（docs/release と docs/release:2026 は別のファイル）
ai = {"source": "discarded:devin-review", "file": "docs/release:2026", "line": 12}
if gate._same_loc({"file": "docs/release", "line": 12}, ai) or not gate._same_loc({"file": "./docs/release:2026", "line": 12}, ai):
    bad.append("same_loc")
if not gate._same_loc({"file": "`src/a.py`", "line": "3"}, {"file": "src/a.py", "line": 3}):
    bad.append("same_loc unwrap")
# 形の崩れた Devin の出力の parse の自動項目は、本文にセキュリティの語があれば category=security にする
d = os.path.join(sys.argv[2], "fmt52"); os.makedirs(d, exist_ok=True)
open(os.path.join(d, "own-review.md"), "w").write("## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n")
open(os.path.join(d, "devin-review.md"), "w").write("- [High] api.py:3 RCE via eval\nFINDINGS: 1\n")
p = [i for i in gate.summarize(d)["auto_items"] if i["source"] == "parse:devin-review"]
if not (p and p[0].get("category") == "security"):
    bad.append(("parse category", p))
open(os.path.join(d, "devin-review.md"), "w").write("- [Low] a.py:3 typo in the message\nFINDINGS: 1\n")
p = [i for i in gate.summarize(d)["auto_items"] if i["source"] == "parse:devin-review"]
if not (p and p[0].get("category", "") == ""):
    bad.append(("parse category none", p))
print("ok" if not bad else bad)
PY52
)"
[ "$out" = "ok" ] && ok "gate: 捨てた指摘の位置の比較は :数字 を削らず、形の崩れた出力の parse の項目にセキュリティの種別を付ける" || ng "gate（52 周目）: $out"
# ---- 53 周目の指摘 ----
# run-reviews.sh: 待ち終えた（回収した）レビュアーの PID には、Devin に限らずシグナルを送らない（中断のときに使い回された PID へ送らない）
sleep 30 & p53=$!
o53="$( fn="$(sed -n '/^in_devin_pgs() {/p; /^reaped_rev() {/,/^}$/p; /^kill_rev() {/,/^}$/p; /^alive_rev() {/,/^}$/p; /^vn() {/p' "$RR")"; eval "$fn"; devin_pgs=""
  reaped_pids=" $p53 "; alive_rev "$p53" own-review && echo alive || echo dead; kill_rev TERM "$p53" codex-review; sleep 0.2
  kill -0 "$p53" 2>/dev/null && echo kept || echo killed; reaped_pids=""; alive_rev "$p53" own-review && echo alive2 || echo dead2 )"
kill "$p53" 2>/dev/null; wait "$p53" 2>/dev/null
[ "$o53" = "$(printf 'dead\nkept\nalive2')" ] && ok "回収したレビュアー（Devin 以外も）の PID は、生きているとみなさず、シグナルも送らない" || ng "reaped_rev（53 周目）: $o53"
python3 -I - "$RR" <<'PY' && ok "run-reviews.sh: wait で待ち終えた PID を回収済みに記録し、起動した PID は外す" || ng "run-reviews.sh（53 周目）: 回収済みの記録が無い"
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
w = s[s.index("wait_group() {"):]
w = w[:w.index("\n}\n")]
assert w.count("mark_reaped") >= 2, "wait_group"
r = s[s.index("run_bg() {"):]
r = r[:r.index("\n}\n")]
assert "unmark_reaped" in r, "run_bg"
PY
# gate: 捨てた Devin の指摘の高リスクのパスの照合は、パスの末尾の :数字 を削らない（docs/release:2026 の規則が効く）
out="$(python3 -I - "$here" "$T" <<'PY53' 2>&1
import os, sys
sys.path.insert(0, sys.argv[1])
import gate
import re; pats = [re.compile(r"^docs/release:2026$", re.I)]
hr, why = gate.high_risk_of({"source": "discarded:devin-review", "file": "docs/release:2026", "line": 12, "summary": "x", "category": ""}, pats)
print("ok" if hr else (hr, why))
PY53
)"
[ "$out" = "ok" ] && ok "gate: 捨てた Devin の指摘の高リスクのパスは :数字 を削らずに照合する" || ng "gate（53 周目）: $out"
# gate: 捨てた Devin の指摘は、元の行のパスの候補（「:数字 空白」で切れるすべての位置）にも path ルールを当てる
# （app/v:2 x/billing/plan.ts を app/v と読んでも、高リスクを外さない。53 周目の R4 の検証の指摘）
out="$(python3 -I - "$here" <<'PY53B' 2>&1
import re, sys
sys.path.insert(0, sys.argv[1])
import gate
pats = [re.compile(r"(^|/)billing/", re.I)]
it = {"source": "discarded:devin-review", "file": "app/v", "line": 2, "category": "",
      "summary": "捨てた devin-review の実行（x）の指摘: [Medium] app/v:2 x/billing/plan.ts:7 rounding differs。切り替え先の結果と突き合わせ、コードで確かめる"}
hr, why = gate.high_risk_of(it, pats)
it2 = dict(it, source="codex-review")
hr2, _ = gate.high_risk_of(it2, pats)
print("ok" if hr and not hr2 else (hr, why, hr2))
PY53B
)"
[ "$out" = "ok" ] && ok "gate: 捨てた Devin の指摘は、元の行のパスの候補にも path ルールを当てる" || ng "gate（53 周目 R4）: $out"
# ---- 54 周目の指摘 ----
# gate: 捨てた指摘の位置の比較は、パスの _ の対を装飾として外さない（_index_ と index は別のファイル）
out="$(python3 -I - "$here" <<'PY54' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
bad = []
if gate._same_loc({"file": "_index_", "line": 3}, {"file": "index", "line": 3}):
    bad.append("_index_ == index")
if not gate._same_loc({"file": "`_index_`", "line": 3}, {"file": "_index_", "line": 3}):
    bad.append("`_index_` != _index_")
if not gate._same_loc({"file": "**src/a.py**", "line": 3}, {"file": "src/a.py", "line": 3}):
    bad.append("**src/a.py** != src/a.py")
print("ok" if not bad else bad)
PY54
)"
[ "$out" = "ok" ] && ok "gate: 捨てた指摘の位置の比較は、パスの _ の対を装飾として外さない" || ng "gate（54 周目 R3）: $out"
# run-reviews.sh: Devin 以外のレビュアーも、終わりを見たらその場で待ち終え、空いた PID を kill -0 で尋ね続けない
# （使い回された PID を生きているとみなして、上限で無関係なプロセスに TERM を送らない）
o54="$( fn="$(sed -n '/^in_devin_pgs() {/p; /^vn() {/p; /^is_timed_out() {/p; /^is_failed() {/p; /^limit_of() {/p; /^mark_reaped() {/p; /^reaped_rev() {/,/^}$/p; /^kill_rev() {/,/^}$/p; /^alive_rev() {/,/^}$/p; /^reap_devin_pg() {/,/^}$/p; /^wait_group() {/,/^}$/p' "$RR")"; eval "$fn"
  devin_pgs=""; reaped_pids=""; timed_out=""; failed=""; rc_all=0; run_t0="$(date +%s)"; timeout_sec=5; deep_timeout_sec=5; status="$T/st54"; : > "$status"
  sleep 0.2 & pa=$!; sleep 3 & pb=$!; seen=""; t0_own_review=$run_t0; t0_codex_review=$run_t0
  # pa の終わりを一度見た後は、kill -0 が成功する（PID が別のプロセスに使い回された形）
  kill() { if [ "${1:-}" = "-0" ] && [ "${2:-}" = "$pa" ]; then if [ -n "$seen" ]; then return 0; fi; command kill -0 "$pa" 2>/dev/null || { seen=1; return 1; }; return 0; fi
           if [ "${2:-}" = "$pa" ] || [ "${3:-}" = "$pa" ]; then echo "SENT $*" >> "$status"; return 0; fi; command kill "$@"; }
  wait_group "$pa $pb" "own-review codex-review"
  echo "timed_out=[${timed_out# }] sent=$(grep -c '^SENT' "$status")" )"
[ "$o54" = "timed_out=[] sent=0" ] && ok "Devin 以外のレビュアーも、終わったら空いた PID を尋ね続けず、使い回された PID にシグナルを送らない" || ng "wait_group（54 周目 R4）: $o54"
# ---- 55 周目の指摘 ----
# run-reviews.sh: 手元のプロキシは、まだ動いている job にだけ止める合図を送る（終わったプロキシの空いた PID に送らない）。
# 起動に失敗したプロキシは一覧から外す
o55="$( fn="$(sed -n '/^proxy_running() {/p; /^stop_proxy() {/,/^}$/p; /^cleanup_devin() {/,/^}$/p; /^devin_start_proxy() {/,/^}$/p' "$RR")"; eval "$fn"
  sent=""; kill() { case "$*" in -0*) command kill "$@" ;; *) sent="$sent [$*]"; command kill "$@" 2>/dev/null ;; esac; }
  devin_pgs=""; sleep 0.1 & p1=$!; sleep 5 & p2=$!; devin_proxies=" $p1 $p2 "; sleep 1
  cleanup_devin; echo "cleanup:$sent left=[$(printf '%s' "$devin_proxies" | tr -d ' ')]" | sed "s/$p1/P1/g; s/$p2/P2/g"
  sent=""; d55="$T/px55"; mkdir -p "$d55"; py="$T/py55"; printf '#!/bin/sh\nexit 3\n' > "$py"; chmod +x "$py"; script_dir="$T"; DEVIN_EGRESS_ALLOW="a.example"
  devin_proxies=""; devin_start_proxy "$d55" && echo started || echo "failed left=[$(printf '%s' "$devin_proxies" | tr -d ' ')]" )"
[ "$o55" = "$(printf 'cleanup: [P2] left=[]\nfailed left=[]')" ] && ok "プロキシは動いている job にだけ止める合図を送り、起動に失敗したものは一覧から外す" || ng "proxy（55 周目 R3）: $o55"
# ---- 56 周目の指摘 ----
# run-reviews.sh: 上限の見張り（limit_tick・watch_limits）と状態の初期化は、レビュアーの起動より前に置き、後で初期化し直さない
# （起動の前に切り替えが決まった --local の確かめ直しの間も、起動済みのレビュアーの上限を見張る）
l_watch="$(grep -n '^watch_limits() {' "$RR" | cut -d: -f1)"; l_tick="$(grep -n '^limit_tick() {' "$RR" | cut -d: -f1)"
l_launch="$(grep -n '^  prep_devin devin-review ' "$RR" | head -1 | cut -d: -f1)"; n_init="$(grep -c '^run_t0=' "$RR")"
[ -n "$l_watch" ] && [ -n "$l_tick" ] && [ -n "$l_launch" ] && [ "$l_watch" -lt "$l_launch" ] && [ "$l_tick" -lt "$l_launch" ] && [ "$n_init" = 1 ] \
  && [ "$(grep -n '^run_t0=' "$RR" | cut -d: -f1)" -lt "$l_launch" ] && ok "上限の見張りと状態の初期化は、レビュアーの起動より前に 1 回だけ" || ng "56 周目 R1: watch=$l_watch tick=$l_tick launch=$l_launch init=$n_init"
# gate: Devin の出力の行番号・件数がとても長い数字でも、例外で止まらずに形の崩れにする
out="$(python3 -I - "$here" <<'PY56' 2>&1
import sys
sys.path.insert(0, sys.argv[1])
import gate
big = "9" * 5000
bad = []
for t in ("[High] a.py:%s x\nFINDINGS: 1" % big, "[Low] a.py:3 x\nFINDINGS: %s" % big):
    try:
        lv = gate.devin_levels(t)
        if not lv["malformed"]:
            bad.append("not malformed")
    except Exception as e:
        bad.append(type(e).__name__)
print("ok" if not bad else bad)
PY56
)"
[ "$out" = "ok" ] && ok "gate: Devin の出力の長すぎる数字は形の崩れにする（例外で止まらない）" || ng "gate（56 周目 R4）: $out"
# escalation-check: path・content・secret のルールの正規表現が不正なら、一致なしにせずに止める（exit 2）
r56="$T/r56"; mkdir -p "$r56" && ( cd "$r56" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init && git checkout -qb feat \
  && echo 'K=1' > .env && echo 'y = eval(1)' > b.js && G add -f .env b.js && G commit -qm c ) >/dev/null 2>&1
for k in path content secret; do
  { cat "$here/../escalation-rules.txt"; printf '%s (^|/\\.env$\n' "$k"; } > "$T/r56-$k.txt"
  o="$(cd "$r56" && bash "$ESC" --base main --rules "$T/r56-$k.txt" 2>/dev/null)"; rc=$?
  [ $rc -eq 2 ] && printf '%s' "$o" | grep -q '"error"' && ok "escalation-check: 不正な ${k} のルールでは判定せずに止める" || ng "escalation-check（56 周目 R6 ${k}）: rc=$rc $o"
done
# escalation-check: --local の差分は、利用者の diff.external・textconv を通さずに取る（本文の照合・秘密情報の本文の除外が外れない）
r56x="$T/r56x"; mkdir -p "$r56x" && ( cd "$r56x" && git init -q -b main && echo x > a.js && G add . && G commit -qm init \
  && printf '#!/bin/sh\nexit 0\n' > "$T/extdiff56" && chmod +x "$T/extdiff56" && git config diff.external "$T/extdiff56" && echo 'y = eval(1)' >> a.js ) >/dev/null 2>&1
o="$(cd "$r56x" && bash "$ESC" --local 2>/dev/null)"
printf '%s' "$o" | grep -q 'B:content:' && ok "escalation-check: --local の差分は diff.external を通さずに取る" || ng "escalation-check（56 周目 ext-diff）: $o"
echo "== PASS $pass / FAIL $fail =="
[ $fail -eq 0 ]
