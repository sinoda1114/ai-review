#!/usr/bin/env bash
# run-reviews.sh の隔離と record-gate.sh の SHA 照合の回帰テスト（DESIGN-v2.md §12）。
# AI_REVIEW_DRY_RUN=1 で実レビュアーは起動しない（トークンを使わない）。数十秒で終わる。
#   使い方: scripts/test-isolation.sh [run-reviews.sh のパス]
# run-reviews.sh / record-gate.sh を直したら通すこと。
set -u
RR="${1:-$(cd "$(dirname "$0")" && pwd)/run-reviews.sh}"
RR="$(cd "$(dirname "$RR")" && pwd)/$(basename "$RR")" || exit 2   # 相対パスでも動くように
RG="$(dirname "$RR")/record-gate.sh"
[ -f "$RR" ] && [ -f "$RG" ] || { echo "run-reviews.sh / record-gate.sh が見つからない" >&2; exit 2; }
# 準備に失敗したらここで止める。続けると、一時リポジトリではなく呼び出し元で git を操作しかねない
# Devin の起動を前提とするので、祖先まで「他人が書き込めず、自分か root の持ち物」の一時領域で動かす
# （共有の /tmp では Devin を使わずに切り替える。共有の領域からの切り替えは別のケースで確かめる）
safe_tmp_base() {
  local b
  local d n bad
  # 候補: TMPDIR、利用者専用の実行時の場所（Linux）、利用者専用の一時の場所（macOS）、ホームの下
  for b in "${TMPDIR:-/tmp}" "${XDG_RUNTIME_DIR:-}" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" "$HOME/.cache/ai-review-test"; do
    [ -n "$b" ] || continue
    [ -d "$b" ] || mkdir -p -m 700 "$b" 2>/dev/null
    # 祖先に Devin の設定のディレクトリがある場所では、Devin を使わずに切り替わるので候補にしない
    d="$(cd "$b" 2>/dev/null && pwd -P)" || continue; bad=""
    while :; do
      for n in .devin .cognition .agents .windsurf .devin-plugin .claude-plugin plugin.json .cursor-plugin .codex-plugin marketplace.json api_marketplace.json gemini-extension.json .gemini-extension-install.json; do [ -e "$d/$n" ] && bad=1; done
      [ "$d" = / ] && break; d="$(dirname "$d")"
    done
    [ -z "$bad" ] || continue
    python3 -I "$(dirname "$RR")/gate.py" devin-tmp-check --path "$b" >/dev/null 2>&1 && { printf '%s' "${b%/}"; return 0; }
  done
  return 1
}
tmp_base="$(safe_tmp_base)" || { echo "祖先まで安全な一時領域が見つからない（TMPDIR を利用者専用の場所にする）" >&2; exit 2; }
T="$(mktemp -d "$tmp_base/rr-test.XXXXXX")" && [ -n "$T" ] && [ -d "$T" ] || { echo "mktemp 失敗" >&2; exit 2; }
mkdir -m 700 "$T/tmp" && export TMPDIR="$T/tmp" || { echo "一時領域を作れない" >&2; exit 2; }
# Devin の設定と認証は一時フォルダの下を見る（開発者の本物の ~/.config/devin・~/.local/share/devin を読まない）
export XDG_CONFIG_HOME="$T/xdg-cfg" XDG_DATA_HOME="$T/xdg-data"
# Codex の本物の CODEX_HOME（config.toml の提供元の判定）にも触れない
export CODEX_HOME="$T/codex-home"; mkdir -p "$CODEX_HOME"
# ダミー実行は devin 本体の署名（codesign）に依存させない（Linux には codesign が無く、devin の無い macOS ではダミーの
# devin に署名が無い）。署名の ID を devin と答える偽物を置く（読めないときの切り替えは、別のケースで確かめる）
mkdir -p "$T/fcs" && printf '#!/bin/sh\necho "Identifier=devin" >&2\n' > "$T/fcs/codesign" && chmod +x "$T/fcs/codesign" && export PATH="$T/fcs:$PATH"
# sandbox-exec の無い環境（Linux など）では、Devin の起動を前提にするダミー実行のために、包まずに起動する偽物を置く
# （sandbox-exec が無いときに Codex に切り替えることは、PATH を指定した別のケースで確かめる）
if ! command -v sandbox-exec >/dev/null 2>&1; then
  mkdir -p "$T/fsbx" && printf '#!/bin/sh\nshift 2; exec "$@"\n' > "$T/fsbx/sandbox-exec" && chmod +x "$T/fsbx/sandbox-exec" && export PATH="$T/fsbx:$PATH"
fi
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
# ダミーのタイムアウトの子（sleep <HANG>）の秒数。実行ごとに変え、並行する別のテストの子を巻き込まない
HANG=$((8000000 + $$)); export AI_REVIEW_DRY_HANG=$HANG
ok(){ echo "  PASS $1"; pass=$((pass+1)); }
ng(){ echo "  FAIL $1"; fail=$((fail+1)); }
G(){ git -c user.email=t@t -c user.name=t "$@"; }
die(){ echo "準備に失敗: $1" >&2; exit 2; }
# 一時リポジトリへの push にはグローバルの pre-push フック（ai-review のゲート）を効かせない。
# 効くと push が拒まれ、origin/main ができないまま別の条件で試すことになる
P(){ G push -q --no-verify "$@" 2>/dev/null; }
G init -q --bare -b main "$T/origin.git" || die "bare リポジトリ"
G clone -q "$T/origin.git" "$T/repo" 2>/dev/null || die "clone"
cd "$T/repo" || die "cd"
[ "$(pwd -P)" = "$(cd "$T/repo" && pwd -P)" ] || die "作業ディレクトリの確認"
echo base > a.txt; G add -A; G commit -qm base; P origin HEAD:main || die "push"
# push 直後は origin/main の追跡用の参照が無いので fetch してから origin/HEAD を張る。
# 失敗を捨てると、比較元がローカルの main に落ちて本物と違う条件で試すことになる
G fetch -q origin && G remote set-head origin main >/dev/null || die "origin/HEAD の設定"
echo committed > a.txt; G commit -qam change
printf 'node_modules/\n.env\ncache/\nlinkout\n' > .gitignore; mkdir -p sub && echo k > sub/keep.txt; G add .gitignore sub; G commit -qm ignore
mkdir -p node_modules/pkg && echo x > node_modules/pkg/i.js; echo SECRET=1 > .env
# Devin のダミー実行は、起動の様子を <名前>.dry.md に書く（出力の本文は決めた形だけ）
mdf(){ if [ -e "$1/$2.dry.md" ]; then echo "$1/$2.dry.md"; else echo "$1/$2.md"; fi; }
field(){ sed -n "s/^$3: //p" "$(mdf "$1" "$2")"; }
# 項目名に / を含むとき（cat:sub/f.txt など）
fieldp(){ awk -v k="$3: " 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$(mdf "$1" "$2")"; }
wt_count(){ git worktree list | wc -l | tr -d ' '; }
excl="$(git rev-parse --git-path info/exclude)"
# .review-reports/ の行は run-reviews.sh が最初の実行で恒久的に足す既存の仕様。それ以外が変わらないかを見る
excl_now(){ grep -v '^\.review-reports/$' "$excl" 2>/dev/null; }
run(){ AI_REVIEW_DRY_RUN=1 bash "$RR" "$@" >/dev/null 2>&1; }
HEADSHA="$(git rev-parse --short HEAD)"

echo "1. clean な作業ツリーでも隔離する（レビュー中に書き換えられても混ざらないように）"
mkdir -p .review-reports/run-prev && echo "他方の書きかけ" > .review-reports/run-prev/codex-review.md
excl_before="$(excl_now)"
run --out "$T/o1"
[ "$(field "$T/o1" own-review cwd)" != "$(pwd -P)" ] && ok "worktree で動く" || ng "元のリポジトリで動いた"
grep -q '^isolated:' "$T/o1/status.txt" && ok "status.txt に隔離を記録" || ng "記録なし"
[ "$(field "$T/o1" own-review node_modules)" = "yes" ] && ok "node_modules の中身が使える" || ng "node_modules が空"
[ "$(field "$T/o1" own-review dotenv)" = "yes" ] && ok ".env など ignore 済みのファイルも使える" || ng ".env なし"
[ "$(field "$T/o1" own-review uncommitted)" = "0" ] && ok "リンクが未追跡として見えない（0 件）" || ng "未コミット=$(field "$T/o1" own-review uncommitted)"
[ "$(field "$T/o1" own-review review_reports)" = "no" ] && ok ".review-reports はリンクしない（他方の出力を読めない）" || ng ".review-reports が見える"
[ "$(excl_now)" = "$excl_before" ] && ok "共有の info/exclude を変えない" || ng "info/exclude が変わった"
[ "$(wt_count)" = "1" ] && ok "終了後に worktree が消える" || ng "残った: $(wt_count)"

echo "1b. レビューの出力置き場を持ち込まない（どこに置いても）"
( cd sub && AI_REVIEW_DRY_RUN=1 bash "$RR" --out .review-reports/run-sub >/dev/null 2>&1 )
[ "$(field "$T/repo/sub/.review-reports/run-sub" own-review review_reports)" = "no" ] && ok "サブディレクトリから起動しても、ネストした .review-reports をリンクしない" || ng "ネストした .review-reports が見える"
rm -rf sub/.review-reports
run --out cache/review-run
[ "$(field "$T/repo/cache/review-run" own-review out_leak)" = "0" ] && ok "--out を別の ignore 済みの場所に向けても、隔離環境から出力先へ届かない" || ng "出力先へ届く: $(field "$T/repo/cache/review-run" own-review out_leak)"
rm -rf cache
mkdir -p node_modules/.rev
run --out node_modules/.rev/run
[ "$(field "$T/repo/node_modules/.rev/run" own-review out_leak)" = "0" ] && grep -q '^WARN: 出力先が ignore 済みの node_modules の中にある' "$T/repo/node_modules/.rev/run/status.txt" && ok "出力先を含む ignore 済みの項目は持ち込まず、WARN で知らせる" || ng "出力先へ届くか WARN が無い"
rm -rf node_modules/.rev
mkdir -p "$T/elsewhere"; ln -s "$T/elsewhere" linkout
run --out linkout/run
[ "$(field "$T/elsewhere/run" own-review out_leak)" = "0" ] && ok "ignore 済みのシンボリックリンク経由の --out でも出力先へ届かない" || ng "リンク経由で出力先へ届く: $(field "$T/elsewhere/run" own-review out_leak)"
rm -f linkout; rm -rf "$T/elsewhere"

echo "2-3. 未コミットの変更あり（変更 + 未追跡）"
echo DIRTY > a.txt; echo junk > untracked.txt
run --out "$T/o2"
[ "$(field "$T/o2" own-review cwd)" != "$(pwd -P)" ] && [ "$(field "$T/o2" devin-review cwd)" != "$(pwd -P)" ] && ok "両レビュアーとも worktree で動く" || ng "cwd がずれた"
[ "$(field "$T/o2" devin-review uncommitted)" = "0" ] && [ "$(field "$T/o2" devin-review head)" = "$HEADSHA" ] && ok "Devin も HEAD の clean な worktree を見る" || ng "devin: head=$(field "$T/o2" devin-review head) 未コミット=$(field "$T/o2" devin-review uncommitted)"
dh="$(sed -n 's/^cmd:.* HOME=\([^ ]*\)\/home .*/\1/p' "$T/o2/devin-review.dry.md")"
case "$dh" in "$(pwd -P)"/*|"$(field "$T/o2" devin-review cwd)"/*|"") ng "Devin の HOME がリポジトリか worktree の中にある（${dh}）" ;; *) ok "Devin の HOME はリポジトリ・worktree の外の一時フォルダ" ;; esac
[ "$(field "$T/o2" devin-review cwd)" != "$(field "$T/o2" own-review cwd)" ] && ok "Devin は自前観点と別の、自分専用の worktree で動く（シェルの書き込みが他のレビュアーに届かない）" || ng "Devin と自前観点が同じ worktree"
[ "$(field "$T/o2" devin-review node_modules)" = "no" ] && [ "$(field "$T/o2" devin-review dotenv)" = "no" ] && ok "Devin の worktree には ignore 済みの項目（node_modules・.env）へのリンクを置かない" || ng "Devin の worktree: node_modules=$(field "$T/o2" devin-review node_modules) dotenv=$(field "$T/o2" devin-review dotenv)"
[ "$(field "$T/o2" devin-review out_leak)" = "0" ] && ok "Devin の worktree から出力先へ届くリンクが無い" || ng "out_leak=$(field "$T/o2" devin-review out_leak)"
[ "$(field "$T/o2" own-review head)" = "$HEADSHA" ] && ok "HEAD を見る" || ng "head=$(field "$T/o2" own-review head)"
[ "$(field "$T/o2" own-review uncommitted)" = "0" ] && ok "未コミットの変更・未追跡が見えない（0 件）" || ng "未コミット=$(field "$T/o2" own-review uncommitted)"
grep -q '^uncommitted=2$' "$T/o2/status.txt" && ok "対象外になった未コミットの件数を status.txt に残す" || ng "件数の記録なし"
[ "$(cat a.txt)" = "DIRTY" ] && [ -f untracked.txt ] && ok "元の未コミット変更は無傷" || ng "元の変更が壊れた"
git checkout -q -- a.txt; rm -f untracked.txt

echo "4. --local（未コミットを見るモード）は隔離しない"
echo DIRTY4 > a.txt; echo st > staged4.txt; G add staged4.txt; echo un > untracked4.txt
echo staged > sub/keep.txt; G add sub/keep.txt; echo k > sub/keep.txt   # ステージした後、作業ツリーだけ元に戻した
AI_REVIEW_DRY_CAT="a.txt staged4.txt sub/keep.txt" AI_REVIEW_DRY_INDEX="sub/keep.txt" run --out "$T/o4" --local
[ "$(field "$T/o4" own-review cwd)" = "$(pwd -P)" ] && ok "元のリポジトリで動く" || ng "cwd=$(field "$T/o4" own-review cwd)"
dc4="$(field "$T/o4" devin-review cwd)"
case "$dc4" in "$(pwd -P)"|"$(pwd -P)"/*|"") ng "--local の Devin が元のリポジトリで動いた（${dc4}）" ;; *) ok "--local の Devin は、未コミットの状態を写した使い捨てのコピーで動く" ;; esac
[ "$(field "$T/o4" devin-review uncommitted)" = "$(git status --porcelain | wc -l | tr -d ' ')" ] && ok "コピーにも未コミットの変更（ステージ済み・未ステージ・未追跡）が同じ件数ある" || ng "コピーの未コミット=$(field "$T/o4" devin-review uncommitted) 元=$(git status --porcelain | wc -l | tr -d ' ')"
[ "$(field "$T/o4" devin-review cat:a.txt)" = "DIRTY4" ] && [ "$(field "$T/o4" devin-review cat:staged4.txt)" = "st" ] && ok "コピーの中身は作業ツリーと同じ（未ステージ・ステージ済み）" || ng "コピーの中身: a=$(field "$T/o4" devin-review cat:a.txt) staged=$(field "$T/o4" devin-review cat:staged4.txt)"
[ -n "$dc4" ] && [ ! -e "$dc4" ] && ok "--local の Devin のコピーは終わったら消す" || ng "コピーが残る: $dc4"
[ "$(cat a.txt)" = "DIRTY4" ] && git diff --cached --name-only | grep -qx staged4.txt && ok "元の作業ツリーと index は変わらない" || ng "元の作業ツリーか index が変わった"
[ "$(fieldp "$T/o4" devin-review index:sub/keep.txt)" = "staged" ] && [ "$(fieldp "$T/o4" devin-review cat:sub/keep.txt)" = "k" ] && ok "ステージ済みの変更は index に、作業ツリーの変更は作業ツリーに写す（ステージ後に戻した変更も失わない）" || ng "index=$(fieldp "$T/o4" devin-review index:sub/keep.txt) 作業ツリー=$(fieldp "$T/o4" devin-review cat:sub/keep.txt)"
G reset -q staged4.txt sub/keep.txt; rm -f staged4.txt untracked4.txt; git checkout -q -- a.txt sub/keep.txt
echo "4b. --local の Devin のコピーに、--out の中身を写さない（.review-reports 以外の場所でも）"
mkdir -p outx/run; echo leak > outx/run/old.txt; echo DIRTY4b > a.txt
AI_REVIEW_DRY_CAT="outx/run/old.txt a.txt" run --out outx/run --local
[ -z "$(fieldp "$T/repo/outx/run" devin-review cat:outx/run/old.txt)" ] && [ "$(field "$T/repo/outx/run" devin-review cat:a.txt)" = "DIRTY4b" ] && ok "出力先（解決したパス）の中のファイルはコピーに写さない" || ng "出力先の中身が写った: $(fieldp "$T/repo/outx/run" devin-review cat:outx/run/old.txt)"
rm -rf outx; git checkout -q -- a.txt
echo "4c. --local の Devin のコピーに、利用者のグローバルの除外設定で外したファイルを写さない（秘密情報の判定と同じ規則）"
printf '.gsecret\n' > "$T/gexcl"; printf '[core]\n\texcludesFile = %s\n' "$T/gexcl" > "$T/gcfg4c"
echo S=1 > .gsecret; echo DIRTY4c > a.txt
GIT_CONFIG_GLOBAL="$T/gcfg4c" AI_REVIEW_DRY_CAT=".gsecret a.txt" run --out "$T/o4c" --local
[ -z "$(fieldp "$T/o4c" devin-review cat:.gsecret)" ] && [ "$(fieldp "$T/o4c" devin-review cat:a.txt)" = "DIRTY4c" ] && ok "グローバルの excludesFile で外したファイルはコピーに入らない" || ng "除外したファイルが写った: $(fieldp "$T/o4c" devin-review cat:.gsecret)"
rm -f .gsecret; git checkout -q -- a.txt

echo "5. --security も隔離する"
run --out "$T/o5" --security
[ "$(field "$T/o5" own-security cwd)" != "$(pwd -P)" ] && ok "worktree で動く" || ng "元のリポジトリで動いた"

echo "6. --out"
run --out rel-out
[ -s "$T/repo/rel-out/own-review.md" ] && ok "相対パスでも元のリポジトリに書かれる" || ng "rel-out に出力なし"; rm -rf rel-out
AI_REVIEW_DRY_RUN=1 bash "$RR" --out /dev/null/x >/dev/null 2>&1; rc=$?
[ ${rc} -ne 0 ] && ok "作れない出力先では起動せず失敗する（exit ${rc}）" || ng "作れない出力先で成功扱い"

echo "7. レビュー中に本体が書き換えられても混ざらず、共有設定にも触れない"
( AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_SLEEP=3 bash "$RR" --out "$T/o7" >/dev/null 2>&1 ) & rp=$!
# 隔離の有無に関係なく必ず出る行を待つ（isolated: を待つと、隔離しない版では
# レビューが終わってから書き換えることになり、何も試さずに通ってしまう）
for _ in $(seq 1 50); do grep -q '^started own-review' "$T/o7/status.txt" 2>/dev/null && break; sleep 0.2; done
mid_excl="$(excl_now)"
echo RACE > a.txt; echo late > late.txt                      # 開始後に別作業が書き換える
wait "$rp"
[ "$(field "$T/o7" own-review uncommitted)" = "0" ] && ok "開始後の書き換えは見えない" || ng "混ざった: 未コミット=$(field "$T/o7" own-review uncommitted)"
[ "$mid_excl" = "$excl_before" ] && ok "実行中も info/exclude は変わらない（他の worktree に影響しない）" || ng "実行中に info/exclude が変わった"
git checkout -q -- a.txt; rm -f late.txt

echo "8. 止められた場合"
mkdir -p "$T/tmp8"
( TMPDIR="$T/tmp8" AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_SLEEP=30 bash "$RR" --out "$T/o8" >/dev/null 2>&1 ) & rp=$!
for _ in $(seq 1 50); do grep -q '^started devin-review' "$T/o8/status.txt" 2>/dev/null && break; sleep 0.2; done
for _ in $(seq 1 50); do grep -q '^isolated:' "$T/o8/status.txt" 2>/dev/null && break; sleep 0.2; done
kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null; sleep 1
[ "$(wt_count)" = "1" ] && ok "worktree が消える" || ng "残った: $(wt_count)"
alive=""; for p in $(sed -n 's/^started .* pid=\([0-9]*\).*/\1/p' "$T/o8/status.txt"); do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
[ -z "$alive" ] && ok "レビュアーも止まる" || { ng "生き残った:$alive"; for p in $alive; do kill "$p" 2>/dev/null; done; }
grep -q '^started devin-review' "$T/o8/status.txt" && [ -z "$(ls "$T/tmp8" | grep '^ai-review-devin\.')" ] && ok "止められたら Devin の一時フォルダも消す" || ng "Devin の一時フォルダ: $(ls "$T/tmp8")"

echo "8d. 止められたら、Devin に SIGTERM を送り、2 秒待ってから SIGKILL を送る（プロセスグループごと）"
mkdir -p "$T/tmp8d"
( TMPDIR="$T/tmp8d" AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_FAIL="devin-review:timeout" bash "$RR" --out "$T/o8d" >/dev/null 2>&1 ) & rp=$!
for _ in $(seq 1 50); do grep -q '^started devin-review' "$T/o8d/status.txt" 2>/dev/null && break; sleep 0.2; done
sleep 1; kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null; sleep 1
grep -q '^TERM devin-review .*中断' "$T/o8d/status.txt" && grep -q '^KILL devin-review' "$T/o8d/status.txt" && ok "中断のときも SIGTERM の後、待ってから SIGKILL を送る" || ng "中断の止め方: $(cat "$T/o8d/status.txt")"
pgrep -f "sleep $HANG" >/dev/null && { ng "中断した Devin の子が残った"; pkill -f "sleep $HANG"; } || ok "中断した Devin の子（SIGTERM を無視する）も止まる"
[ -z "$(ls "$T/tmp8d" | grep '^ai-review-devin\.')" ] && ok "中断の後、読み取り専用にした作業コピーも消せる" || ng "残った: $(ls "$T/tmp8d")"

echo "8e. Devin の後に Codex へ切り替えた後で止められても、切り替え先の Codex を止める（名前と PID の対応を保つ）"
( AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_SLEEP=15 AI_REVIEW_DRY_FAIL="devin-review:fail" bash "$RR" --out "$T/o8e" >/dev/null 2>&1 ) & rp=$!
for _ in $(seq 1 300); do grep -q '^started codex-review' "$T/o8e/status.txt" 2>/dev/null && break; sleep 0.2; done
cpid="$(sed -n 's/^started codex-review pid=\([0-9]*\).*/\1/p' "$T/o8e/status.txt")"
kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null; sleep 1
[ -n "$cpid" ] && ! kill -0 "$cpid" 2>/dev/null && grep -q "^TERM codex-review pid=$cpid" "$T/o8e/status.txt" && ok "切り替え先の Codex も止まる" || { ng "Codex が止まらない（pid=${cpid:-不明}）: $(cat "$T/o8e/status.txt")"; [ -n "$cpid" ] && kill "$cpid" 2>/dev/null; }

echo "8c. TMPDIR に空白があっても、Devin の一時フォルダを壊さずに片付ける"
mkdir -p "$T/tmp sp"
TMPDIR="$T/tmp sp" AI_REVIEW_DRY_RUN=1 bash "$RR" --out "$T/o8c" >/dev/null 2>&1; rc8c=$?
[ $rc8c -eq 0 ] && grep -q '^ok devin-review' "$T/o8c/status.txt" && [ -z "$(ls "$T/tmp sp")" ] && [ -d "$T/tmp sp" ] && ok "空白を含む TMPDIR でも動き、一時フォルダは残らない" || ng "空白の TMPDIR: rc=$rc8c $(ls "$T/tmp sp") $(cat "$T/o8c/status.txt")"
( AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_EMPTY=1 bash "$RR" --out "$T/o8b" >/dev/null 2>&1 ) & rp=$!
for _ in $(seq 1 100); do grep -q '^retry .* pid=' "$T/o8b/status.txt" 2>/dev/null && break; sleep 0.2; done
rpid="$(sed -n 's/^retry .* pid=\([0-9]*\).*/\1/p' "$T/o8b/status.txt" | head -1)"
kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null; sleep 1
[ -n "$rpid" ] && ! kill -0 "$rpid" 2>/dev/null && ok "再試行中のレビュアーも止まる" || { ng "再試行が生き残った（pid=${rpid:-不明}）"; [ -n "$rpid" ] && kill "$rpid" 2>/dev/null; }

echo "9. 異常終了で残った worktree の回収"
tmp_root="${TMPDIR:-/tmp}"; tmp_root="${tmp_root%/}"
dead="$tmp_root/ai-review-wt.999999.test$$"; live="$tmp_root/ai-review-wt.$$.test$$"
git worktree add -q --detach "$dead" HEAD && git worktree add -q --detach "$live" HEAD
run --out "$T/o9"
git worktree list | grep -q "ai-review-wt.999999.test$$" && ng "作成者のいない worktree が残った" || ok "作成者のいない worktree を回収する"
git worktree list | grep -q "ai-review-wt.$$.test$$" && ok "作成者が生きている worktree には触れない" || ng "生きている worktree まで消した"
grep -q '^reclaimed:' "$T/o9/status.txt" && ok "回収を status.txt に記録" || ng "記録なし"
git worktree remove --force "$live" 2>/dev/null; rm -rf "$dead" "$live"; git worktree prune
cur="$tmp_root/ai-review-wt.999998.cur$$"; git worktree add -q --detach "$cur" HEAD
( cd "$cur" && AI_REVIEW_DRY_RUN=1 bash "$RR" --out "$T/o9c" >/dev/null 2>&1 )
[ -d "$cur" ] && git worktree list | grep -q "ai-review-wt.999998.cur$$" && ok "起動した場所の worktree は、作成者がいなくても回収しない" || ng "使用中の worktree を消した"
git worktree remove --force "$cur" 2>/dev/null; rm -rf "$cur"; git worktree prune

echo "10. ignore の規則が HEAD と作業ツリーで違う項目（未コミットの .gitignore 変更）"
printf 'extra/\n日本語/\nwith space/\n' >> .gitignore
mkdir -p extra "日本語" "with space"; echo e > extra/f.txt; echo j > "日本語/f.txt"; echo s > "with space/f.txt"
run --out "$T/o10"
[ "$(field "$T/o10" own-review uncommitted)" = "0" ] && ok "HEAD では ignore されない項目は持ち込まない（日本語・空白の名前も含め 0 件）" || ng "未コミット=$(field "$T/o10" own-review uncommitted)"
grep -q '^WARN: ignore されずに見えた項目を隔離環境から外した（3 件' "$T/o10/status.txt" && ok "外した件数を WARN で残す（3 件）" || ng "WARN の件数が違う: $(grep '^WARN: ignore' "$T/o10/status.txt")"
grep -q '^WARN: 外しきれず' "$T/o10/status.txt" && ng "外しきれなかった" || ok "外しきれない項目は無い"
git checkout -q -- .gitignore; rm -rf extra "日本語" "with space"

echo "11. 初期化済みの submodule があれば隔離しない（空の submodule で検証させない）"
G init -q --bare -b main "$T/sub.git"; G clone -q "$T/sub.git" "$T/subsrc" 2>/dev/null
( cd "$T/subsrc" && echo s > s.txt && G add -A && G commit -qm s && P origin HEAD:main )
if G -c protocol.file.allow=always submodule add -q "$T/sub.git" vendor/sub >/dev/null 2>&1 && G commit -qm sub; then
  [ -f .gitmodules ] && git submodule status | grep -q '^[^-]' || ng "準備: submodule が初期化されていない"
  run --out "$T/o11d"
  grep -q '^FALLBACK devin-review -> codex-review (隔離した worktree が無い' "$T/o11d/status.txt" && ! grep -q '^started devin' "$T/o11d/status.txt" && ok "隔離しない（元の作業ツリーで動く）ときは Devin を起動せず Codex に切り替える" || ng "o11d: $(cat "$T/o11d/status.txt")"
run --out "$T/o11"
[ "$(field "$T/o11" own-review cwd)" = "$(pwd -P)" ] && ok "元の作業ツリーで動く" || ng "隔離してしまった"
grep -q '^WARN: 初期化済みの submodule' "$T/o11/status.txt" && ok "WARN で残す" || ng "WARN なし"
  grep -q '^started codex-review' "$T/o11d/status.txt" && ok "隔離しないときも、HEAD が動いていなければ Codex を起動する" || ng "o11d（Codex）: $(cat "$T/o11d/status.txt")"
  # 隔離しないとき、Codex は元の作業ツリーの HEAD を読む。起動の前に HEAD が動いていたら（判定していないコミットを送らないよう）
  # 起動しない（40 周目の指摘）
  AI_REVIEW_DRY_BEFORE_CODEX='git -c user.email=t@t -c user.name=t commit -q --allow-empty -m moved' run --out "$T/o11h"
  grep -q '^UNAVAILABLE codex-review (.*HEAD' "$T/o11h/status.txt" && ! grep -q '^started codex' "$T/o11h/status.txt" && ok "隔離しないとき、レビューを始めた後に HEAD が動いたら Codex を起動しない" || ng "o11h: $(cat "$T/o11h/status.txt")"
  [ "$(git log -1 --format=%s)" = "moved" ] && G reset -q --hard HEAD~1
  # Codex が動いている間に HEAD が動いたら、その結果を使わない（41 周目の指摘）
  AI_REVIEW_DRY_DURING_CODEX='git -c user.email=t@t -c user.name=t commit -q --allow-empty -m moved2' run --out "$T/o11m"
  grep -q '^FAILED codex-review (.*HEAD' "$T/o11m/status.txt" && ! grep -q '^ok codex-review' "$T/o11m/status.txt" && [ ! -s "$T/o11m/codex-review.md" ] && ok "隔離しないとき、Codex が動いている間に HEAD が動いたら結果を使わない" || ng "o11m: $(cat "$T/o11m/status.txt")"
  [ "$(git log -1 --format=%s)" = "moved2" ] && G reset -q --hard HEAD~1
G reset -q --hard HEAD~1; rm -rf vendor .gitmodules; git config --remove-section submodule.vendor/sub 2>/dev/null; rm -rf .git/modules
else
  ng "準備: submodule を追加できない"
fi

echo "12. record-gate.sh の照合"
HEADSHA="$(git rev-parse --short HEAD)"
run --out "$T/o12"
(bash "$RG" --verdict pass --escalate false --escalation-done false --report "$T/o12/report.md" >/dev/null 2>&1) && ok "HEAD が同じなら記録できる" || ng "同じ HEAD で拒まれた"
G commit -q --allow-empty -m "レビュー後に積まれたコミット"
(bash "$RG" --verdict pass --escalate false --escalation-done false --report "$T/o12/report.md" >/dev/null 2>&1) && ng "未レビューのコミットに pass を記録できてしまう" || ok "レビュー後に HEAD が動いたら記録を拒む"
mkdir -p "$T/o12b"
(bash "$RG" --verdict pass --escalate false --escalation-done false --report "$T/o12b/report.md" >/dev/null 2>&1) && ng "reviewed_sha が無くても記録できてしまう" || ok "reviewed_sha が無ければ記録を拒む"
(bash "$RG" --verdict pass --escalate false --escalation-done false >/dev/null 2>&1) && ng "--report も --no-diff も無しで記録できてしまう" || ok "--report も --no-diff も無ければ拒む"
(bash "$RG" --verdict pass --escalate false --escalation-done false --no-diff >/dev/null 2>&1) && ng "差分があるのに --no-diff で記録できてしまう" || ok "差分があれば --no-diff を拒む"
G checkout -q --detach origin/main
(bash "$RG" --verdict pass --escalate false --escalation-done false --no-diff >/dev/null 2>&1) && ok "本当に差分が無ければ --no-diff で記録できる" || ng "差分なしなのに --no-diff が拒まれた"
G checkout -q -

echo "== PASS $pass / FAIL $fail =="
[ $fail -eq 0 ]
