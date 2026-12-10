#!/usr/bin/env bash
# /ai-review 昇格判定（機械判定。モデル不使用）
#
# 使い方:
#   escalation-check.sh [--base <ref>] [--local] [--rules <file>] [--local-rules <file>]
#     --base <ref>   比較元（既定: origin/HEAD の指す枝、無ければ origin/main / origin/master）
#     --local        未コミット差分（staged + unstaged + untracked）を対象にする。秘密情報は、比較元の merge-base から HEAD
#                    までの履歴（push 前のコミット）の名前にも当てる。--local の --base は、その履歴の比較元
#     --rules        共通ルール（既定: このスクリプトと同じディレクトリの ../escalation-rules.txt）
#     --local-rules  プロジェクト追記（既定: $PWD/.ai-review/escalation-rules.local.txt、無ければ無視）
#     --head <rev>   branch の判定で、HEAD の代わりに判定するコミット（既定: HEAD）。レビューする SHA を渡す
#                    （元の作業ツリーの HEAD が途中で変わっても、判定とレビューの対象をそろえる）
#     --extra-files <file>  --local で、未追跡の一覧に足す名前（NUL 区切り。ignore の設定に関係なく数える）。
#                    Devin のコピーの再検査で、実際に写した名前を渡す（コピーの中の除外規則で漏れないように）
#     --base-auto    --base の値は呼び出し側が自動で選んだ比較元（の SHA）。手元の枝なら、push 前の履歴を上流から（無ければ
#                    すべてを）見る（run-reviews.sh が渡す。31 周目の指摘）
#     --no-size      規模（max_files / max_added）では昇格させない。同じブランチの 2 周目以降に使う
#                    （規模による深掘りは 1 周目で済んでいる。DESIGN-v3.md §10）
#
# 出力: JSON 1 行を stdout に出す。
#   {"escalate":true|false,"reasons":[...],"secret_paths":[...],"files":N,"added":N,"base":"...","size_skipped":true|false,"hist_base":"..."}
# 終了コード: 0 = 判定完了（escalate の真偽は JSON で見る）、2 = git 取得失敗、またはルールの不正
#
# bash 3.2（macOS 既定）で動く。連想配列・mapfile は使わない。
set -uo pipefail
# 名前と本文の加工はバイトで行う（UTF-8 のロケールでは、grep・sed・tr が不正なバイトを含む行を落としたり止まったりし、
# 秘密情報のファイルを見落とす。49 周目の指摘）。JSON の書き出し（json_escape）と切り詰め（trunc_chars）はロケールに依らない。
# ルールの照合（grep -i）だけは、元のロケールでも照合して結果を合わせる（rule_grep。50 周目の指摘）
_user_lc_set="${LC_ALL+1}"; _user_lc="${LC_ALL-}"
export LC_ALL=C

# rule_grep <grep の引数…>: ルールの照合（-v は使わない）。元のロケール（UTF-8 なら CLÉ と clé を大文字小文字の違いとして扱う）と
# C（不正な UTF-8 のバイトを含む行も落とさない）の両方で照合し、どちらかで当たった行を出す。片方が失敗しても、もう片方で
# 当たった行は出す（51 周目の指摘）。終了コードは grep と同じ（どちらかが 2 以上なら 2、行が出れば 0、出なければ 1）
rule_grep() {
  local in o1 o2 r1 r2
  in="$(cat; printf x)"; in="${in%x}"
  o1="$(printf '%s' "$in" | if [ -n "$_user_lc_set" ]; then LC_ALL="$_user_lc" grep "$@"; else ( unset LC_ALL; exec grep "$@" ); fi)"; r1=$?
  o2="$(printf '%s' "$in" | grep "$@")"; r2=$?
  printf '%s\n%s\n' "$o1" "$o2" | awk 'NF && !seen[$0]++'
  { [ $r1 -gt 1 ] || [ $r2 -gt 1 ]; } && return 2
  [ $r1 -eq 0 ] || [ $r2 -eq 0 ] || return 1
}

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rules="$here/../escalation-rules.txt"
local_rules="$PWD/.ai-review/escalation-rules.local.txt"
base=""
mode="branch"
no_size=false
head=HEAD
extra_files=""
base_auto_flag=false

while [ $# -gt 0 ]; do
  case "$1" in
    --base) base="$2"; shift 2 ;;
    --local) mode="local"; shift ;;
    --rules) rules="$2"; shift 2 ;;
    --local-rules) local_rules="$2"; shift 2 ;;
    --no-size) no_size=true; shift ;;
    --head) head="$2"; shift 2 ;;
    --extra-files) extra_files="$2"; shift 2 ;;
    --base-auto) base_auto_flag=true; shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo '{"error":"not a git repository"}'; exit 2; }
# パスは文字どおりに扱う（ファイルごとの差分で、a* のような名前がパターンとして秘密情報のファイルにも当たらないように）
export GIT_LITERAL_PATHSPECS=1

# 名前の一覧は NUL 区切りで取り、改行区切りにして出す（core.quotePath=false でも、" ・\・制御文字を含む名前は引用符付きで
# 出て、秘密情報のルールに当たらない）。git が失敗するか、改行を含む名前があれば（1 行に表せない）失敗を返す
_ztmp="$(mktemp "${TMPDIR:-/tmp}/escalation-names.XXXXXX" 2>/dev/null)" || { echo '{"error":"一時ファイルを作れない"}'; exit 2; }
_mtmp="$(mktemp "${TMPDIR:-/tmp}/escalation-merges.XXXXXX" 2>/dev/null)" || { rm -f "$_ztmp"; echo '{"error":"一時ファイルを作れない"}'; exit 2; }
# 改名・複写の組（元と先を 1 行ずつ交互に）。秘密情報のファイルの改名先・複写先も秘密情報にするのに使う（30 周目の指摘）
_pairs="$(mktemp "${TMPDIR:-/tmp}/escalation-pairs.XXXXXX" 2>/dev/null)" || { rm -f "$_ztmp" "$_mtmp"; echo '{"error":"一時ファイルを作れない"}'; exit 2; }
# 追跡済みの blob と名前の一覧（大きなリポジトリでは引数・環境の上限を超えるので、ファイルで awk に渡す。32 周目の指摘）
_btmp="$(mktemp "${TMPDIR:-/tmp}/escalation-blobs.XXXXXX" 2>/dev/null)" || { rm -f "$_ztmp" "$_mtmp" "$_pairs"; echo '{"error":"一時ファイルを作れない"}'; exit 2; }
# 改行を含む名前の追跡済みのファイルの blob（木の全体を読むときは、その名前を外して blob だけをここに残す。41 周目の指摘）
_nltmp="$(mktemp "${TMPDIR:-/tmp}/escalation-nl.XXXXXX" 2>/dev/null)" || { rm -f "$_ztmp" "$_mtmp" "$_pairs" "$_btmp"; echo '{"error":"一時ファイルを作れない"}'; exit 2; }
trap 'rm -f "$_ztmp" "$_mtmp" "$_pairs" "$_btmp" "$_nltmp"' EXIT
names_z() {  # <サブコマンド> <引数…>
  local sub="$1"; shift
  git "$sub" -z "$@" > "$_ztmp" 2>/dev/null || return 1
  [ "$(LC_ALL=C tr -cd '\n' < "$_ztmp" | wc -c | tr -d ' ')" = 0 ] || return 1
  LC_ALL=C tr '\0' '\n' < "$_ztmp"
}

# .review-reports/ をここで先に除外する。--local の初回実行では run ディレクトリが既に作られており、
# 除外前に untracked として拾うと自分の生成物が対象に混ざる（git add -A で stage もされる）。
# --git-path で解決すると linked worktree でも共通 .git/info/exclude に書ける。
exclude_file="$(git rev-parse --git-path info/exclude 2>/dev/null)"
if [ -n "$exclude_file" ] && ! grep -qs '^\.review-reports/\?$' "$exclude_file" 2>/dev/null; then
  mkdir -p "$(dirname "$exclude_file")"; echo '.review-reports/' >> "$exclude_file"
fi

# 改名・複写の組を $_pairs に足す。<harder|soft> <サブコマンド> <引数…>（-z -M -C --name-status は足す）。
# harder なら変更していないファイルからの複写も見る（--find-copies-harder。-C だけでは同じコミットで変えたファイルしか
# 複写元にしない。31 周目の指摘）。履歴（git log・diff-tree）にはかけない（コミットごとに全部のファイルと比べて遅い。
# 履歴の複写は hist_blob_pairs が中身の同じものだけを照合する。32 周目の指摘）。名前に改行があれば失敗を返す
pairs_z() {
  local hard="$1" sub="$2" st a b h=(); shift 2
  [ "$hard" = harder ] && h=(--find-copies-harder)
  git "$sub" -z -M -C ${h[@]+"${h[@]}"} --name-status "$@" > "$_ztmp" 2>/dev/null || return 1
  [ "$(LC_ALL=C tr -cd '\n' < "$_ztmp" | wc -c | tr -d ' ')" = 0 ] || return 1
  while IFS= read -r -d '' st; do
    case "$st" in
      R[0-9]*|C[0-9]*) IFS= read -r -d '' a || return 1; IFS= read -r -d '' b || return 1; printf '%s\n%s\n' "$a" "$b" >> "$_pairs" || return 1 ;;
      [ACDMTUXB]*) IFS= read -r -d '' a || return 1 ;;
      *) ;;   # コミットの区切り（空の項目）
    esac
  done < "$_ztmp"
}

# 木の全体（ls-tree -r・ls-files -s）を、複写元の行（S<TAB>blob<TAB>名前）にして出す。<blob の欄の番号（ls-tree は 3、
# ls-files -s は 2）> <git の引数…>。変更していないファイルに改行を含む名前があっても判定を止めないよう、その名前は外し、
# blob だけを $_nltmp に残す（その中身を写したファイルがあれば、nl_guard が判定を止める。41 周目の指摘）
tree_s_lines() {
  local f="$1"; shift
  git "$@" -z > "$_ztmp" 2>/dev/null || return 1
  LC_ALL=C tr '\n\0' '\001\n' < "$_ztmp" | F="$f" NL="$_nltmp" LC_ALL=C awk -F'\t' '
    { split($1, x, " "); h = x[ENVIRON["F"] + 0]
      if (ENVIRON["F"] == 3 && x[2] != "blob") next
      if (index($0, "\001")) { print h >> ENVIRON["NL"]; next }
      print "S\t" h "\t" substr($0, length($1) + 2) }'
}
# 外した改行入りの名前のファイルと同じ中身（空でない）を、足すか書き換えたファイルがあれば失敗（複写元の名前を 1 行に表せず、
# 秘密情報の写しを見落としうる）。<blob_edges の入力のファイル>
nl_guard() {
  [ -s "$_nltmp" ] || return 0
  EMPTY="$(git hash-object -t blob /dev/null 2>/dev/null)" NL="$_nltmp" LC_ALL=C awk -F'\t' '
    FILENAME == ENVIRON["NL"] { if ($0 != "" && $0 != ENVIRON["EMPTY"]) b[$0] = 1; next }
    $1 == "E" && $2 ~ /^[AMT]/ && ($3 in b) { bad = 1 }
    END { exit bad }' "$_nltmp" "$1"
}

# 一覧を取る git が失敗したら、判定失敗（error）を返して止める。stdout は呼び出し側が失敗時に捨てるので stderr にも出す
# 履歴の名前（比較元から <head> までのコミットで変わったファイルの名前）。<比較元 or 空> <head>。比較元が空なら <head> の履歴のすべて。
# マージでないコミットは親との差分（git log --no-merges）。マージのコミットは、比較元の祖先である親との差分だけを数える
# （比較元の側から取り込んだ変更は、もともと判定の範囲の外。どの親も比較元の祖先でなければ、すべての親との差分を数える）。
# マージの差分は git log -m に頼らず git diff で取る（log.diffMerges=off で -m がマージの差分を出さなくなる）。
# 署名の検証の出力（log.showSignature）を名前に混ぜない。名前の変更は元の名前も数える（--no-renames）
# （2026-12-09 の 27・28 周目の指摘）。ルートコミットも数える（--root。log.showRoot=false でも。30 周目の指摘）。
# 改名・複写の組は $_pairs に足す
hist_names() {
  local hb="$1" hh="$2" range line m ps p sel all out="" mlist n
  if [ -n "$hb" ]; then range="$hb..$hh"; else range="$hh"; fi
  out="$(names_z log --root --no-merges --no-show-signature --no-renames --name-only --format= "$range")" || return 1
  pairs_z soft log --root --no-merges --no-show-signature --format= "$range" || return 1
  mlist="$(git rev-list --merges --parents "$range" 2>/dev/null)" || return 1
  : > "$_mtmp" || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    m="${line%% *}"; ps="${line#* }"
    sel=""; all=""
    for p in $ps; do
      all="$all $p"
      [ -n "$hb" ] && git merge-base --is-ancestor "$p" "$hb" 2>/dev/null && sel="$sel $p"
    done
    [ -n "$sel" ] || sel="$all"
    for p in $sel; do printf '%s %s\n' "$m" "$p"; done >> "$_mtmp" || return 1
  done <<MERGES
$mlist
MERGES
  # マージの差分は 1 つの git diff-tree --stdin でまとめて取る（マージごとにプロセスを起動しない。29 周目の指摘）
  if [ -s "$_mtmp" ]; then
    n="$(names_z diff-tree -r --no-renames --name-only --no-commit-id --stdin < "$_mtmp")" || return 1
    out="$out
$n"
    pairs_z soft diff-tree -r --no-commit-id --stdin < "$_mtmp" || return 1
  fi
  hist_blob_pairs "$hb" "$range" || return 1
  printf '%s\n' "$out"
}

# diff-tree --stdin -z の raw の出力（NUL を改行に直したもの）を、「C」（コミットの区切り）と
# 「E<TAB>状態<TAB>新しい blob<TAB>名前」の行にする
raw_lines() {
  awk 'want { print "E\t" st "\t" sha "\t" $0; want = 0; next }
       /^:/ { split($0, x, " "); sha = x[4]; st = x[5]; want = 1; next }
       NF { print "C" }'
}
# 中身（blob）の同じファイルの組を、$_pairs に辺として足す。<入力のファイル>。入力の行は次の 3 つ:
#   S<TAB>blob<TAB>名前   すぐに複写元として数える（比較元の木・追跡済みのファイル）
#   E<TAB>状態<TAB>blob<TAB>名前   区切りの中の変更。状態が A・M・T（種類の変更。リンクから普通のファイルなど。34 周目の
#       指摘）なら複写先にし、区切りの後で複写元にもする
#   C   区切り（コミット）。区切りの中の複写先は、それより前の複写元とだけ組にする（同じコミットで一緒に足した同じ中身の
#       ファイルどうしは組にしない）
# 組を全組み合わせで書き出さないように、中身ごとの中継の名前（//b/<blob>/<区切りの番号>。git のパスは / で始まらない）を
# 挟む: 複写元 → 中継、前の中継 → 新しい中継、中継 → 複写先。複写先のある中身の辺だけを書く（33 周目の指摘）
blob_edges() {
  EMPTY="$(git hash-object -t blob /dev/null 2>/dev/null)" awk '
    function skip(h) { return h == "" || h == ENVIRON["EMPTY"] || h ~ /^0+$/ }
    function edge(h, a, b) { ne++; eh[ne] = h; ea[ne] = a; eb[ne] = b }
    function reg(h, p,   nd) {
      if (skip(h) || ((h, p) in seen)) return
      seen[h, p] = 1
      if (!(h in nstep) || nstep[h] != step) {
        nd = "//b/" h "/" step
        if (h in cur) edge(h, cur[h], nd)
        cur[h] = nd; nstep[h] = step
      }
      edge(h, p, cur[h])
    }
    function flush(   a) {
      for (a = 1; a <= ng; a++) if (gs[a] ~ /^[AMT]/ && !skip(gh[a]) && (gh[a] in cur)) { edge(gh[a], cur[gh[a]], gp[a]); used[gh[a]] = 1 }
      for (a = 1; a <= ng; a++) if (gs[a] ~ /^[AMT]/) reg(gh[a], gp[a])
      ng = 0
    }
    { i = index($0, "\t"); k = i ? substr($0, 1, i - 1) : $0; r = substr($0, i + 1) }
    k == "C" { flush(); step++; next }
    k == "S" { j = index(r, "\t"); reg(substr(r, 1, j - 1), substr(r, j + 1)); next }
    k == "E" { j = index(r, "\t"); s = substr(r, 1, j - 1); r = substr(r, j + 1); j = index(r, "\t")
               ng++; gs[ng] = s; gh[ng] = substr(r, 1, j - 1); gp[ng] = substr(r, j + 1) }
    END { flush(); for (a = 1; a <= ne; a++) if (eh[a] in used) printf "%s\n%s\n", ea[a], eb[a] }' "$1" >> "$_pairs"
}
# 履歴で足したか書き換えたファイル（A・M）のうち、中身（blob）が、それより前（比較元の木か、前のコミット）にあったほかの
# ファイルと完全に同じものを、複写の組にする（変更していない秘密情報のファイルの複写・上書きを、--find-copies-harder なしで
# 見つける。32・33 周目の指摘）。<比較元 or 空> <範囲>。コミットは古い順に見る。マージの差分は hist_names が $_mtmp に
# 置いた組で取り、最後に見る
hist_blob_pairs() {
  local hb="$1" range="$2" t="" l="" c
  if [ -n "$hb" ]; then t="$(tree_s_lines 3 ls-tree -r "$hb")" || return 1; fi
  # マージも含めて親から子の順に並べ、マージは hist_names が $_mtmp に置いた組（マージ 親）に置き換える（マージで足した
  # 中身で後のコミットが上書きした形も、その中身を先に複写元に数える。34 周目の指摘）
  c="$(git rev-list --reverse --topo-order "$range" 2>/dev/null)" || return 1
  if [ -n "$c" ]; then
    l="$(printf '%s\n' "$c" | MT="$_mtmp" awk 'FILENAME == ENVIRON["MT"] { split($0, x, " "); if (x[1] != "") { mm[x[1]] = mm[x[1]] $0 "\n" } next }
           NF { if ($0 in mm) printf "%s", mm[$0]; else print }' "$_mtmp" - | names_z diff-tree -r --root --no-renames --raw --no-abbrev --stdin)" || return 1
  fi
  {
    [ -z "$t" ] || printf '%s\n' "$t"
    printf '%s\n' "$l" | raw_lines
  } > "$_btmp" || return 1
  nl_guard "$_btmp" || return 1
  blob_edges "$_btmp" || return 1
}

git_fail() {
  echo "ERROR: $1 が失敗した（変更の一覧を取れない）" >&2
  printf '{"error":"%s が失敗した（変更の一覧を取れない）"}\n' "$1"
  exit 2
}

# 自動で選んだ比較元が手元の枝（main・master。リモート追跡でない）なら、push 前の履歴は比較元からでは決まらない。
# 今の枝の上流（@{upstream}）を、リモート追跡の参照に着くまでたどり、その SHA を出す（上流が手元の枝なら、その上流をたどる）。
# 着かなければ空（履歴のすべてを見る）。比較元がリモート追跡の参照なら、その SHA を出す（30 周目の指摘）
pushed_base() {  # <比較元 or 空>
  local r="$1" full i=0
  if [ -n "$r" ]; then
    full="$(git rev-parse -q --symbolic-full-name "$r" 2>/dev/null)" || full=""
    case "$full" in refs/remotes/*) git rev-parse -q --verify "$r^{commit}" 2>/dev/null; return 0 ;; esac
  fi
  r='@{upstream}'
  while [ $i -lt 10 ]; do
    full="$(git rev-parse -q --symbolic-full-name "$r" 2>/dev/null)" || return 0
    case "$full" in
      refs/remotes/*) git rev-parse -q --verify "$r^{commit}" 2>/dev/null; return 0 ;;
      refs/heads/*) r="${full#refs/heads/}@{upstream}" ;;
      *) return 0 ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# 履歴の判定の比較元（hist_mb）を決める。<比較元の SHA or 空> <head>。共通の祖先が無い（終了コード 1。orphan の枝など）か、
# 比較元が空なら空（<head> の履歴のすべてを見る）。それ以外の失敗は判定の失敗にする（29 周目の指摘）
set_hist_mb() {
  local hb="$1" hh="$2" mbrc
  hist_mb=""
  [ -n "$hb" ] || return 0
  hist_mb="$(git merge-base "$hb" "$hh" 2>/dev/null)"; mbrc=$?
  [ $mbrc -eq 0 ] && [ -z "$hist_mb" ] && git_fail "git merge-base"
  [ $mbrc -eq 0 ] || [ $mbrc -eq 1 ] || git_fail "git merge-base"
  [ $mbrc -eq 0 ] || hist_mb=""
}

resolve_base() {
  local b
  b="$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [ -n "$b" ]; then echo "$b"; return; fi
  for c in origin/main origin/master main master; do
    if git rev-parse -q --verify "$c" >/dev/null 2>&1; then echo "$c"; return; fi
  done
  echo ""
}

if [ "$mode" = "branch" ]; then
  base_auto="$base_auto_flag"
  [ -n "$base" ] || { base="$(resolve_base)"; base_auto=true; }
  if [ -z "$base" ]; then
    echo '{"error":"base ref not found. run: git remote set-head origin -a"}'; exit 2
  fi
  merge_base="$(git merge-base "$base" "$head" 2>/dev/null || true)"
  [ -n "$merge_base" ] || { echo "{\"error\":\"no merge-base with $base\"}"; exit 2; }
  # 改名は元の名前も数える（--no-renames。改名の検出で改名先しか出ないと、改名した秘密情報のファイルを見落とす。29 周目の指摘）
  files="$(names_z diff --no-renames --name-only "$merge_base" "$head")" || git_fail "git diff --name-only"
  # 規模（max_files）は、改名を 1 件と数える（改名の検出あり。40 周目の指摘）
  size_files="$(names_z diff -M --name-only "$merge_base" "$head")" || git_fail "git diff -M --name-only"
  pairs_z harder diff "$merge_base" "$head" || git_fail "git diff --name-status"
  # 秘密情報のルールは、枝の途中のコミットで足して消したファイルの名前にも当てる（Devin のコピーと隔離 worktree は
  # 履歴ごと渡すので、最終の差分に無くても git log -p で読める。2026-12-09 の 26 周目の指摘）
  # マージのコミットも数える（既定の git log はマージの差分を出さず、マージで足して別のマージで消したファイルを見落とす。
  # 2026-12-09 の 27 周目の指摘）。数え方は hist_names
  # 自動で選んだ比較元が手元の main・master なら、push 前の履歴を上流から（無ければすべてを）見る（pushed_base。30 周目の指摘）
  hist_mb="$merge_base"
  if [ "$base_auto" = true ]; then
    case "$(git rev-parse -q --symbolic-full-name "$base" 2>/dev/null)" in
      refs/remotes/*) ;;
      *) set_hist_mb "$(pushed_base "$base")" "$head" ;;
    esac
  fi
  hist="$(hist_names "$hist_mb" "$head")" || git_fail "git log --name-only"
  hist_mb=""   # hist_base は --local の判定でだけ出す
  secret_candidates="$(printf '%s\n%s\n' "$files" "$hist" | awk 'NF && !seen[$0]++')"
  d_all="$(git diff --no-ext-diff --no-textconv "$merge_base" "$head" 2>/dev/null)" || git_fail "git diff"
  added_lines="$(printf '%s\n' "$d_all" | grep -E '^\+' | grep -vE '^\+\+\+' | sed 's/^+//')"
  # 規模判定は Git の追加行数（空行を含む）。本文行を数えると空行の大量追加が漏れる
  ns="$(git diff --no-ext-diff --no-textconv --numstat "$merge_base" "$head" 2>/dev/null)" || git_fail "git diff --numstat"
  added_count="$(printf '%s\n' "$ns" | awk '$1 ~ /^[0-9]+$/ {s+=$1} END {print s+0}')"
else
  hist_base="$base"   # --local の --base は、履歴の判定の比較元（Devin のコピーの再判定で、元のリポジトリの merge-base を渡す）
  base="(uncommitted)"
  # 比べる相手は HEAD。まだコミットが無いリポジトリでは空の木と比べる（HEAD が無いのはふつうの状態で、失敗ではない）。
  # それ以外の git の失敗は判定失敗にする
  if git rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1; then
    cmp=HEAD
  else
    cmp="$(git hash-object -t tree /dev/null 2>/dev/null)" || git_fail "git hash-object -t tree"
    [ -n "$cmp" ] || git_fail "git hash-object -t tree"
  fi
  # ステージ済み（index と HEAD の差）と未ステージ（作業ツリーと HEAD の差）を別々に取って合わせる。
  # ステージした後に作業ツリーだけ HEAD に戻したファイルは、作業ツリーと HEAD の差には出ない
  # 名前は NUL 区切りで取る（names_z。引用符付きの名前は秘密情報のルールに当たらない）
  # git が 1 つでも失敗したら（index を読めないなど）判定失敗にする。空や欠けた一覧から「秘密情報なし」を返さない
  # 改名は元の名前も数える（--no-renames。追跡済みの秘密情報のファイルを未コミットで改名した形。29 周目の指摘）
  t_wt="$(names_z diff --no-renames --name-only "$cmp")" || git_fail "git diff --name-only HEAD"
  t_ix="$(names_z diff --cached --no-renames --name-only "$cmp")" || git_fail "git diff --cached --name-only HEAD"
  tracked="$(printf '%s\n%s\n' "$t_wt" "$t_ix" | awk 'NF && !seen[$0]++')"
  pairs_z harder diff "$cmp" || git_fail "git diff --name-status HEAD"
  pairs_z harder diff --cached "$cmp" || git_fail "git diff --cached --name-status HEAD"
  untracked="$(names_z ls-files --others --exclude-standard)" || git_fail "git ls-files --others"
  if [ -n "$extra_files" ]; then
    # 足す名前も NUL 区切りで読む。読めないか、改行を含む名前があれば（1 行に表せない）判定失敗にする
    [ -f "$extra_files" ] && [ -r "$extra_files" ] || git_fail "--extra-files の読み取り"
    [ "$(LC_ALL=C tr -cd '\n' < "$extra_files" | wc -c | tr -d ' ')" = 0 ] || git_fail "--extra-files の読み取り"
    untracked="$(printf '%s\n%s\n' "$untracked" "$(LC_ALL=C tr '\0' '\n' < "$extra_files")" | awk 'NF && !seen[$0]++')"
  fi
  files="$(printf '%s\n%s\n' "$tracked" "$untracked" | sed '/^$/d')"
  # 規模（max_files）は、改名を 1 件と数える（改名の検出あり。40 周目の指摘）
  s_wt="$(names_z diff -M --name-only "$cmp")" || git_fail "git diff -M --name-only HEAD"
  s_ix="$(names_z diff --cached -M --name-only "$cmp")" || git_fail "git diff --cached -M --name-only HEAD"
  size_files="$(printf '%s\n%s\n%s\n' "$s_wt" "$s_ix" "$untracked" | awk 'NF && !seen[$0]++')"
  # 未追跡のファイルと、変更した追跡済みのファイル（作業ツリーと index）で、中身が追跡済みのファイル（HEAD か index）と
  # 同じもの（git を通さない mv・cp・上書き）を複写の組にする（複写元が秘密情報なら、下で複写先も秘密情報にする。
  # 変更していない秘密情報のファイルの複写も見る。30・31・33 周目の指摘）
  ulist="$(printf '%s\n%s\n' "$untracked" "$tracked" | awk 'NF && !seen[$0]++' | while IFS= read -r f; do [ -n "$f" ] && [ -f "$f" ] && [ ! -L "$f" ] && printf '%s\n' "$f"; done)"
  if [ -n "$ulist" ] || [ -n "$t_ix" ]; then
    uhash=""; uhash_lf=""
    if [ -n "$ulist" ]; then
      # 名前に ./ を付けて渡す（--stdin-paths は " で始まる行を引用符付きの名前として外す。32 周目の指摘）
      # 中身はそのまま hash にする（--no-filters。clean フィルターを動かすと、required の失敗で判定全体が止まり、ハングや
      # 副作用も起きる。35 周目の指摘）
      uhash="$(printf '%s\n' "$ulist" | sed 's|^|./|' | git hash-object --no-filters --stdin-paths 2>/dev/null)" || git_fail "git hash-object"
      [ "$(printf '%s\n' "$uhash" | wc -l)" = "$(printf '%s\n' "$ulist" | wc -l)" ] || git_fail "git hash-object"
      # CR を含むファイルは、行末の CR を外した中身の hash も照合する（core.autocrlf などで index には LF で入れたファイルの
      # CRLF の写しを、フィルターを動かさずに見つける）
      uhash_lf="$(printf '%s\n' "$ulist" | while IFS= read -r f; do
          if LC_ALL=C grep -q $'\r' "./$f" 2>/dev/null; then
            h="$(LC_ALL=C sed $'s/\r$//' "./$f" | git hash-object --no-filters --stdin 2>/dev/null)" && [ -n "$h" ] || exit 1
            printf '%s\t%s\n' "$h" "$f"
          fi
        done)" || git_fail "git hash-object"
    fi
    # 追跡済みの blob と名前（ls-tree は「モード 種類 SHA<TAB>名前」、ls-files -s は「モード SHA 段<TAB>名前」）。
    # index の、ステージした変更のあるファイルの blob も複写先にする（作業ツリーだけ戻した形）
    ix="$(tree_s_lines 2 ls-files -s)" || git_fail "git ls-files -s"
    # サブシェルで書く（中の exit 1 が外の git_fail に届くように。34 周目の指摘）
    (
      if [ "$cmp" = HEAD ]; then tree_s_lines 3 ls-tree -r HEAD || exit 1; fi
      printf '%s\n' "$ix" | awk 'NF'
      echo C
      [ -z "$ulist" ] || paste -d '\t' <(printf '%s\n' "$uhash") <(printf '%s\n' "$ulist") | awk 'NF { print "E\tA\t" $0 }'
      [ -z "${uhash_lf:-}" ] || printf '%s\n' "$uhash_lf" | awk 'NF { print "E\tA\t" $0 }'
      # 名前の一覧は環境変数でなくファイルで渡す（大きな一覧で上限を超えない。32 周目の指摘）。$_mtmp は履歴の判定が後で作り直す
      if [ -n "$t_ix" ]; then
        printf '%s\n' "$t_ix" > "$_mtmp" || exit 1
        printf '%s\n' "$ix" | MT="$_mtmp" awk -F'\t' 'FILENAME == ENVIRON["MT"] { if ($0 != "") w[$0] = 1; next }
          NF { p = substr($0, length($1) + length($2) + 3); if (p in w) print "E\tA\t" $2 "\t" p }' "$_mtmp" - || exit 1
      fi
    ) > "$_btmp" || git_fail "git ls-tree / ls-files -s"
    nl_guard "$_btmp" || git_fail "改行を含む名前のファイルの写しの判定"
    blob_edges "$_btmp" || git_fail "複写の組"
  fi
  # Devin のコピー（と、切り替え先の Codex が読む元のリポジトリ）は HEAD の履歴ごと渡すので、まだ push していないコミット
  # （比較元の merge-base から HEAD まで）で足して消したファイルの名前にも、秘密情報のルールを当てる。比較元が見つからなければ
  # HEAD の履歴のすべてを見る（2026-12-09 の 27 周目の指摘）
  hist=""
  if [ "$cmp" = HEAD ]; then
    # 比較元を渡されなければ、自動で選んだ比較元（リモート追跡の参照）か、今の枝の上流をリモート追跡の参照までたどったもの。
    # 手元の main・master は比較元にしない（main の上では範囲が空になり、push 前の履歴を見ない。30 周目の指摘）。
    # どれも無ければ HEAD の履歴のすべて（29 周目の指摘）
    [ -n "$hist_base" ] || hist_base="$(pushed_base "$(resolve_base)")"
    set_hist_mb "$hist_base" HEAD
    if [ -n "$hist_mb" ]; then
      hist="$(hist_names "$hist_mb" HEAD)" || git_fail "git log --name-only"
    else
      hist="$(hist_names "" HEAD)" || git_fail "git log --name-only"
    fi
  fi
  secret_candidates="$(printf '%s\n%s\n' "$files" "$hist" | awk 'NF && !seen[$0]++')"
  # 追加行は、ステージ済み（index と HEAD の差）と作業ツリー（作業ツリーと HEAD の差）を合わせて取る
  # （ステージした後に作業ツリーだけ HEAD に戻した変更も、Devin のコピーには index として入る）
  d_ix="$(git diff --no-ext-diff --no-textconv --cached "$cmp" 2>/dev/null)" || git_fail "git diff --cached HEAD"
  d_wt="$(git diff --no-ext-diff --no-textconv "$cmp" 2>/dev/null)" || git_fail "git diff HEAD"
  added_tracked="$(printf '%s\n%s\n' "$d_ix" "$d_wt" | grep -E '^\+' | grep -vE '^\+\+\+' | sed 's/^+//' | awk '!seen[$0]++')"
  added_untracked=""
  untracked_count=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # untracked のシンボリックリンクは辿らない（リポジトリ外のファイル本文を読んで理由に載せない）
    [ -L "$f" ] && continue
    if LC_ALL=C grep -qI . "$f" 2>/dev/null; then
      added_untracked="$added_untracked
$(cat "$f")"
      untracked_count=$((untracked_count + $(wc -l < "$f" | tr -d ' ')))
    fi
  done <<EOF
$untracked
EOF
  added_lines="$(printf '%s\n%s\n' "$added_tracked" "$added_untracked")"
  # 件数は、HEAD と比べた 2 つの差分（ステージ済みと作業ツリー）のファイルごとの多い方を足す（二重に数えない）
  ns_ix="$(git diff --no-ext-diff --no-textconv --cached --numstat "$cmp" 2>/dev/null)" || git_fail "git diff --cached --numstat HEAD"
  ns_wt="$(git diff --no-ext-diff --no-textconv --numstat "$cmp" 2>/dev/null)" || git_fail "git diff --numstat HEAD"
  added_count="$(( $( printf '%s\n%s\n' "$ns_ix" "$ns_wt" | awk -F'\t' '$1 ~ /^[0-9]+$/ { if ($1 > m[$3]) m[$3] = $1 } END { s = 0; for (k in m) s += m[k]; print s }') + untracked_count ))"
fi

file_count="$(printf '%s\n' "$size_files" | sed '/^$/d' | wc -l | tr -d ' ')"

reasons=""
secret_paths=""
max_files=""
max_added=""

# 文字単位で切り詰める。cut -c も awk substr も UTF-8 では実質バイト単位で切れ、
# 多バイト文字の途中で割れると JSON に不正バイトが混入して全体がパース不能になる。
# 日本語のコメント行は content ルールに日常的に当たるため確実に踏む。
# perl が無ければ切り詰めない。長い理由より不正 JSON の方が害が大きい。
trunc_chars() {
  if command -v perl >/dev/null 2>&1; then
    printf '%s' "$1" | perl -CS -ne 'print substr($_, 0, 120)'
  else
    printf '%s' "$1"
  fi
}

add_reason() { reasons="$reasons
$1"; }

# ルールの照合の終了コードが 2 以上（正規表現が不正など）なら、一致なしにせずに判定エラーで止める（secret_exempt と同じ。
# 一致なしにすると、秘密情報のファイルが外部モデルに渡りうる。56 周目の指摘）。<終了コード> <kind> <パターン>
rule_rc() {
  [ "$1" -gt 1 ] || return 0
  echo "ERROR: ${2} のルールを照合できません（パターンが不正かもしれません）: ${3}" >&2
  echo '{"error":"ルールを照合できません（escalation-rules.txt を確認してください）"}'
  exit 2
}
# ルールファイルを共通 → ローカルの順に読む
read_rules() {
  local f="$1"
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    kind="${line%%[[:space:]]*}"
    pat="${line#*[[:space:]]}"
    pat="$(printf '%s' "$pat" | sed 's/^[[:space:]]*//')"
    if [ "${secret_only:-0}" = "1" ] && [ "$kind" != "secret" ] && [ "$kind" != "secret_exempt" ]; then continue; fi
    if [ "${secret_only:-0}" = "0" ] && { [ "$kind" = "secret" ] || [ "$kind" = "secret_exempt" ]; }; then continue; fi
    case "$kind" in
      path)
        hit="$(printf '%s\n' "$files" | rule_grep -iE -m1 -- "$pat" | awk 'NR == 1')"; rule_rc $? "$kind" "$pat"
        [ -n "$hit" ] && add_reason "A:path:$hit"
        ;;
      content)
        # 秘密ファイル由来の行は本文を絶対に理由へ載せない（外部モデルにもレポートにも出さない）。
        # そのため判定対象を content_lines（secret パス除外済み）に限定する。
        hit="$(printf '%s\n' "$content_lines" | rule_grep -iE -m1 -- "$pat" | awk 'NR == 1')"; rule_rc $? "$kind" "$pat"
        [ -n "$hit" ] && add_reason "B:content:$(trunc_chars "$hit")"
        ;;
      secret)
        # 共通ルールとプロジェクトのルールの一致は分けて持つ。secret_exempt は共通ルールの一致にだけ効かせ、
        # プロジェクトが secret で明示したもの（外部へ送らない指定）は除外で消さない
        hit="$(printf '%s\n' "${secret_candidates:-$files}" | rule_grep -iE -- "$pat")"; rule_rc $? "$kind" "$pat"
        if [ -n "$hit" ]; then
          if [ "$f" = "$rules" ]; then
            secret_paths="$secret_paths
$hit"
          else
            local_secret_paths="$local_secret_paths
$hit"
          fi
        fi
        ;;
      secret_exempt)
        # 共通ルール（~/.claude 側）に書いたものだけ効かせる。プロジェクトのルールはレビュー対象の木にあり、
        # PR が自分で書き足せるため、そこからは秘密情報の判定を外させない（足す方向の secret だけ受ける）
        if [ "$f" = "$rules" ]; then
          secret_exempts="$secret_exempts
$pat"
        else
          echo "WARN: プロジェクトのルール（${f}）の secret_exempt は無視します（共通ルールにだけ書けます）" >&2
        fi
        ;;
      max_files) max_files="$pat" ;;
      max_added) max_added="$pat" ;;
    esac
  done < "$f"
}
# --- 2 パス構成 ---
# 1 パス目: secret ルールだけを適用して秘密ファイルを確定する。
# 2 パス目: 秘密ファイル由来の行を除いた content_lines に対して content ルールを適用する。
# こうしないと、tracked な .env の行が content ルールに一致したとき、その本文が
# reasons に入りレポートと外部モデルへ流出する（SKILL.md は「ファイル名だけ」と規定）。
# 改名・複写の元も、秘密情報のルールを当てる候補にする（変更していない .env からの複写は、元の名前が差分にも履歴にも出ない。
# 31 周目の指摘）
[ -s "$_pairs" ] && secret_candidates="$(printf '%s\n%s\n' "$secret_candidates" "$(awk 'NR % 2 == 1 && substr($0, 1, 2) != "//"' "$_pairs")" | awk 'NF && !seen[$0]++')"
secret_only=1
secret_exempts=""
local_secret_paths=""
read_rules "$rules"
read_rules "$local_rules"
secret_only=0
# 共通ルールの secret に一致したパスのうち、secret_exempt（共通ルールのみ）に一致するものを外す。
# プロジェクトのルールの secret 一致は除外の後に足す（プロジェクトの明示が共通の除外より優先）
# grep の終了コード 2 以上（パターンが不正）を「一致なし」と取り違えると、secret_paths が空になり
# 秘密情報が全部外れて外部モデルへ送られる。その場合は判定せずに止める（run-reviews.sh は記録させない）
while IFS= read -r ex; do
  [ -n "$ex" ] || continue
  # どちらかのロケールで除外に当たった名前を外す（UTF-8 として正しい名前は元のロケールで、不正なバイトの名前は C で当たる）
  exempted="$(printf '%s\n' "$secret_paths" | rule_grep -iE -- "$ex")"; rc=$?
  # 除外に当たった名前はファイルで awk に渡す（環境変数では大きさの上限で awk が起動できないことがある）。絞り込みに
  # 失敗したら、空の一覧で秘密情報を消さずに判定エラーにする（52 周目の指摘）
  frc=1; _extmp="$(mktemp "${TMPDIR:-/tmp}/escalation-exempt.XXXXXX" 2>/dev/null)" && printf '%s\n' "$exempted" > "$_extmp" \
    && { filtered="$(printf '%s\n' "$secret_paths" | awk 'NR == FNR { x[$0] = 1; next } !($0 in x)' "$_extmp" -)"; frc=$?; }
  [ -n "$_extmp" ] && rm -f "$_extmp"
  if [ $frc -ne 0 ]; then
    echo "ERROR: secret_exempt の絞り込みに失敗しました" >&2
    echo '{"error":"secret_exempt の絞り込みに失敗しました"}'
    exit 2
  fi
  if [ $rc -gt 1 ]; then
    # stdout は呼び出し側が失敗時に捨てるので、status.txt に残る stderr にも出す
    echo "ERROR: secret_exempt のパターンが不正です: ${ex}" >&2
    echo '{"error":"secret_exempt のパターンが不正です（escalation-rules.txt を確認してください）"}'
    exit 2
  fi
  secret_paths="$filtered"
done <<EXEOF
$secret_exempts
EXEOF
secret_paths="$(printf '%s\n%s\n' "$secret_paths" "$local_secret_paths" | awk 'NF && !seen[$0]++')"

# 秘密情報のファイルの改名先・複写先も秘密情報にする（改名先が秘密情報のルールに当たらない名前でも、本文は秘密情報のまま。
# 本文のルールに当てて理由に載せない。secret_exempt にも外させない。30 周目の指摘）。改名の連なり（.env → a → b）もたどる
secret_closure() {
  [ -s "$_pairs" ] || { printf '%s\n' "$secret_paths"; return; }
  # 一覧のパスは環境変数で文字どおりに渡す（awk -v はバックスラッシュをエスケープとして解く）。読めなければ判定を止める
  # （複写先を秘密情報にできないまま外部モデルを起動しない。44 周目の指摘）
  printf '%s\n' "$secret_paths" | AIR_PAIRS="$_pairs" awk '
    NF { s[$0] = 1; print }
    END {
      pf = ENVIRON["AIR_PAIRS"]
      n = 0
      while ((r = (getline a < pf)) > 0) { if ((getline b < pf) <= 0) break; n++; src[n] = a; dst[n] = b }
      if (r < 0) exit 3
      do {
        ch = 0
        for (i = 1; i <= n; i++) if ((src[i] in s) && !(dst[i] in s)) { s[dst[i]] = 1; print dst[i]; ch = 1 }
      } while (ch)
    }'
}
# 中身ごとの中継の名前（//b/…）は外す（git のパスは / で始まらない）
if ! sc="$(secret_closure)"; then
  echo "ERROR: 秘密情報のファイルの改名先・複写先の一覧を読めません" >&2
  echo '{"error":"秘密情報のファイルの改名先・複写先の一覧を読めません"}'
  exit 2
fi
secret_paths="$(printf '%s\n' "$sc" | awk 'substr($0, 1, 2) != "//"')"

content_lines="$added_lines"
if [ -n "$(printf '%s' "$secret_paths" | tr -d '[:space:]')" ]; then
  # 秘密ファイルを除いた一覧を作り、そこからだけ content 判定用の行を組み直す。
  # 「秘密があるから content 判定を全部やめる」は安全だが過剰で、eval( 等の
  # 本来拾うべき追加行を取りこぼす。除外は秘密ファイル単位に留める。
  safe_files="$(printf '%s\n' "$files" | sed '/^$/d')"
  while IFS= read -r sp; do
    [ -n "$sp" ] || continue
    safe_files="$(printf '%s\n' "$safe_files" | grep -vxF -- "$sp" || true)"
  done <<SECEOF
$secret_paths
SECEOF
  content_lines=""
  # ファイルの名前に完全一致する差分だけを取る（文字どおりのパスは、同じ名前のフォルダの中のファイルにも当たり、
  # 改名した元の名前のフォルダに足した秘密情報のファイルの本文を拾う。45 周目の指摘）
  diff_exact() { local p="$1"; shift; GIT_LITERAL_PATHSPECS=0 git diff --no-ext-diff --no-textconv "$@" -- ":(literal)$p" ":(exclude,literal)$p/"; }
  while IFS= read -r sf; do
    [ -n "$sf" ] || continue
    if [ "$mode" = "branch" ]; then
      chunk="$(diff_exact "$sf" "$merge_base" "$head" 2>/dev/null | grep -E '^\+' | grep -vE '^\+\+\+' | sed 's/^+//')"
    elif git ls-files --error-unmatch -- "$sf" >/dev/null 2>&1; then
      chunk="$( { diff_exact "$sf" --cached "$cmp" 2>/dev/null; diff_exact "$sf" "$cmp" 2>/dev/null; } | grep -E '^\+' | grep -vE '^\+\+\+' | sed 's/^+//' | awk '!seen[$0]++')"
    elif [ -L "$sf" ]; then
      chunk=""
    elif LC_ALL=C grep -qI . "$sf" 2>/dev/null; then
      chunk="$(cat "$sf" 2>/dev/null)"
    else
      chunk=""
    fi
    [ -n "$chunk" ] && content_lines="$content_lines
$chunk"
  done <<FEOF
$safe_files
FEOF
fi

reasons=""
read_rules "$rules"
read_rules "$local_rules"

if [ "$no_size" = "false" ]; then
[ -n "$max_files" ] && [ "$file_count" -gt "$max_files" ] && add_reason "C:size:files=$file_count>$max_files"
[ -n "$max_added" ] && [ "$added_count" -gt "$max_added" ] && add_reason "C:size:added=$added_count>$max_added"
fi

# JSON 文字列のエスケープ。制御文字を必ず潰す。
# 生のタブ・改行が混じると JSON が壊れ、SKILL.md §3.2 がこれを読めずゲートの
# 安全側の経路が死ぬ（content ルールはインデント行に当たるため日常的に起きる）。
# UTF-8 として正しい文字列か（iconv が無ければ、ASCII だけのときに正しいとみなす）
utf8_ok() {
  if command -v iconv >/dev/null 2>&1; then
    printf '%s' "$1" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1
  else
    ! printf '%s' "$1" | LC_ALL=C grep -q '[^ -~[:space:]]'
  fi
}
# JSON の文字列の中身にする。UTF-8 として正しくない文字列（UTF-8 でないファイル名など）は、0x80 以上のバイトを \u00XX に
# して、正しい JSON のまま 1 バイトも落とさずに書く（41 周目の指摘）
json_escape() {
  local raw8=0
  utf8_ok "$1" || raw8=1
  printf '%s' "$1" | RAW8="$raw8" LC_ALL=C awk '
    BEGIN { RS="\n"; ORS=""; if (ENVIRON["RAW8"] == "1") for (j = 128; j < 256; j++) hi[sprintf("%c", j)] = j }
    {
      if (NR > 1) printf "\\n"
      n = length($0)
      for (i = 1; i <= n; i++) {
        c = substr($0, i, 1); o = index(chars, c)
        if (c == "\\") printf "\\\\"
        else if (c == "\"") printf "\\\""
        else if (c == "\t") printf "\\t"
        else if (c == "\r") printf "\\r"
        else if (c in hi) printf "\\u%04x", hi[c]
        else {
          v = 0
          for (j = 0; j < 32; j++) if (c == sprintf("%c", j)) { v = 1; printf "\\u%04x", j; break }
          if (!v) printf "%s", c
        }
      }
    }'
}
to_json_array() {
  local out="" first=1 item
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    if [ $first -eq 1 ]; then first=0; else out="$out,"; fi
    out="$out\"$(json_escape "$item")\""
  done <<EOF
$1
EOF
  printf '[%s]' "$out"
}

escalate=false
[ -n "$(printf '%s' "$reasons" | sed '/^$/d')" ] && escalate=true

# hist_base: --local で履歴を判定した比較元の merge-base（空なら HEAD の履歴のすべてを見た）。Devin のコピーの再判定に渡す
printf '{"escalate":%s,"reasons":%s,"secret_paths":%s,"files":%s,"added":%s,"base":"%s","size_skipped":%s,"hist_base":"%s"}\n' \
  "$escalate" "$(to_json_array "$reasons")" "$(to_json_array "$secret_paths")" \
  "$file_count" "$added_count" "$(json_escape "$base")" "$no_size" "$(json_escape "${hist_mb:-}")"
