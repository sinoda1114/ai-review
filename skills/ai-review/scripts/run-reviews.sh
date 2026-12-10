#!/usr/bin/env bash
# /ai-review v3 レビュアーの並列起動
#
# 使い方:
#   run-reviews.sh --out <dir> [--base <ref>] [--local] [--no-codex] [--no-devin] [--security] [--deep] [--timeout <sec>]
#     --out <dir>    出力先。<レビュアー名>.md / status.txt / changed-files.txt などを書く
#     --base <ref>   比較元（既定: origin/HEAD → origin/main → origin/master）
#     --local        未コミット差分モード（自前観点は未コミットの変更を読む。Codex は --uncommitted）
#     --no-codex     外部モデル（Devin・Codex）を起動しない（秘密情報が差分に含まれる場合など）。切り替えもしない
#     --no-external  --no-codex と同じ
#     --no-devin     Devin を起動せず、最初から Codex で回す（status に FALLBACK の行が残る）
#     --security     通常の 2 本の代わりに own-security（セキュリティの深掘り）だけを起動する（昇格用）
#     --deep         強化版。通常の 2 本に加えて own-security・own-review（Fable 5.2）・Devin（xhigh）を並列で起動する
#     --timeout      各コマンドの上限秒（既定 900）。devin-deep だけは --deep-timeout に従う
#     --deep-timeout devin-deep の上限秒（既定 1800。xhigh・max は high より時間がかかり、30 分に届いたことがある）
#     --full         差分レビューにせず、必ず全体（origin/HEAD...HEAD）をレビューする
#     --incremental  規模に関係なく、前回の記録とつながっていれば差分レビューにする（/ai-review-fix の 2 周目以降）
#
# 範囲の自動選択（branch モード。DESIGN-v3.md §10）: 差分が大きい（escalation-rules の max_files /
# max_added を超える）ブランチでは、前回の記録（git のディレクトリの中の ai-review/latest.json）とつながる 2 周目以降、
# 前回レビューした SHA から HEAD までの差分だけをレビューする。差分レビューが片づいたら最後に 1 回
# 全体を見る。2 周目以降は規模による昇格をしない。決めた範囲は <out>/scope.json に残し、--security は
# 同じ run の scope.json に従う。
#
# レビュアー（出力ファイル名 = 名前。DESIGN-v3.md §3）:
#   own-review        prompts/own-review.md   × claude-opus-5-5 / high   （毎回）
#   devin-review      Devin CLI + 中立の指示  × swe-2-1-high             （毎回）
#   own-security      prompts/own-security.md × claude-opus-5-5 / high   （--security と --deep）
#   own-review-fable  prompts/own-review.md   × claude-fable-5-2 / high  （--deep）
#   devin-deep        Devin CLI + 中立の指示  × swe-2-1-xhigh            （--deep）
#   切り替え先（Devin を使えない・失敗・タイムアウト・空の出力・別のモデルで動いたとき。DESIGN-v3.md の 2026-12-07 の追記）:
#   codex-review      codex exec review 純正  × gpt-6.2-sol     / high   （devin-review の代わり。独自の指示は渡さない）
#   codex-astra       codex exec review 純正  × gpt-6.2-astra   / high   （devin-deep の代わり）
#   モデル・effort は固定（環境変数で上書きできない。変えるならこのファイルを直す）。
#   Opus 5.5 は CLI 2.1.280 以上が必要。既定 effort が medium なので --effort high を明示し続けること。
#
# 自前観点のプロンプトは、スラッシュコマンドとして入れずに本文を claude -p に直接渡す。
# frontmatter を外し、「対象: ${ARGUMENTS}（…）」の行を具体的な対象に置き換える（実際に渡した本文は
# <名前>.prompt.md に残す）。道具は読み取りと git だけに絞り、--permission-mode dontAsk で
# それ以外を黙って拒否させる（ユーザー設定の auto モードで書き込みやネットワークが通らないように）。
#
# 自前観点の出力は、判定表に変更ファイルがすべて載っているかを機械で確かめ、欠けていれば 1 回だけ
# 単独で回し直す。それでも欠けたファイルは <名前>.missing.txt に残す（gate.py が MUST-ADDRESS にする）。
#
# 終了コード: 0 = 全て正常終了、1 = いずれかが失敗・タイムアウト・レビュアー 0 起動（status.txt に詳細）
# 環境変数 AI_REVIEW_DRY_RUN=1 で実コマンドを起動せずダミー出力を書く（テスト用）。
#   AI_REVIEW_DRY_TABLE_MISSING=1|once  自前観点のダミー出力から判定表の 1 行目を抜く（once は初回だけ）
#   AI_REVIEW_DRY_VERDICT=PASS|MUST-ADDRESS|BLOCK  自前観点のダミー出力の結論
#   AI_REVIEW_DRY_FAIL="<名前>:capacity|model|modeltext|modelplain|modeljson|modelcolor|mention|other,..."  そのレビュアーを初回だけ失敗させる（capacity は Codex の混み合いの
#     エラー行を出す。mention は「at capacity」という語を含むだけの別の失敗）
#   AI_REVIEW_DRY_FAIL_RETRY=1|empty  回し直しも同じように失敗させる（empty は終了コード 0・空の出力）
#   AI_REVIEW_DRY_DEVIN="<本文>"  Devin のダミー出力の本文（既定は「NO_FINDINGS」。起動の様子は <名前>.dry.md に書く）
#   AI_REVIEW_DRY_FAIL の Devin 向けの種類（devin-review / devin-deep に付ける。どれも Codex への切り替えを通す）:
#     unavailable（devin が無い）、notlogged（ログインしていない）、fail（非ゼロ終了）、empty（空の出力）、
#     timeout（上限まで終わらない）、model（export に別のモデルが記録される）
set -uo pipefail

CLAUDE_MODEL="claude-opus-5-5"
CLAUDE_DEEP_MODEL="claude-fable-5-2"
CLAUDE_EFFORT="high"
CODEX_MODEL="gpt-6.2-sol"
CODEX_DEEP_MODEL="gpt-6.2-astra"
CODEX_EFFORT="high"
CODEX_MIN_VERSION="0.171.0"   # 切り替え先の Codex に付けるフラグ（--ignore-rules・--disable apps など）を確かめた Codex CLI の版（失敗したときの案内に使う。45 周目の指摘）
# Devin CLI（Cognition の SWE-2.1）。モデル名はここ 1 か所だけで決める（devin-deep は比較の結果で swe-2-1-xhigh に変えうる）
DEVIN_MODEL="swe-2-1-high"
DEVIN_DEEP_MODEL="swe-2-1-xhigh"
DEVIN_DEEP_TIMEOUT=1800
# レビュー対象の木にあれば Devin を起動しない設定のディレクトリ（Devin や同系統のツールが読みうる指示・設定）
DEVIN_CFG_DIRS=".devin .cognition .agents .windsurf"
# 同じく、作業コピーの中にあれば Devin を起動しないファイル（MCP のサーバーの定義。.vscode/mcp.json なども名前で拾う）
DEVIN_CFG_FILES=".mcp.json mcp.json"
# リポジトリのプラグイン。devin 3000.16.16 の本体は、作業フォルダの .claude .cognition .agents .windsurf .devin .cursor .codex
# .github .codeium .kiro などから、プラグインの定義（.devin-plugin/・.claude-plugin/・.cursor-plugin/・.codex-plugin/ の
# plugin.json、plugin.json、gemini-extension.json、.gemini-extension-install.json）とマーケットプレイス（marketplace.json、
# .agents/plugins/api_marketplace.json）を探して読み込み、フック・ルール・MCP サーバーを取り込みうる（本体の文字列
# agent-ext/repo-plugins・DiscoverRepoPluginsRequest で確かめた）。read_config_from で止まる根拠が無いので、作業コピーの中
# （大文字小文字を問わない）と、その上の階層の確認でこれらの名前が 1 つでもあれば起動しない
# Devin を sandbox-exec で包むときに許すシェル。Devin のシェルの道具は bash を使い（devin 3000.16.16 で実測）、門番の git は
# #!/bin/sh で動く（macOS の /bin/sh は /bin/bash を起動し直すので、両方が要る）。zsh は許さない
DEVIN_SBX_SHELLS="/bin/sh /bin/bash"
DEVIN_PLUGIN_NAMES=".devin-plugin .claude-plugin .cursor-plugin .codex-plugin plugin.json marketplace.json api_marketplace.json gemini-extension.json .gemini-extension-install.json"
# 自前観点に許す道具（読み取り + 読み取り系の git サブコマンドのみ）と、明示的に禁じる道具。
# Bash(git:*) にしない: `git -c core.fsmonitor=<cmd> status` などで任意のコマンドを実行でき、
# git config で共有の .git/config（ai-review.skip、core.hooksPath）も書き換えられる（2026-09-23 に実測）。
# git grep も入れない（-O で任意のコマンドを開く）。検索は Grep を使わせる。
CLAUDE_TOOLS="Read,Grep,Glob,Bash(git diff:*),Bash(git show:*),Bash(git log:*),Bash(git status:*),Bash(git ls-files:*),Bash(git rev-parse:*),Bash(git blame:*),Bash(git merge-base:*),Bash(git cat-file:*),Task,Agent,TodoWrite"
# 許した git でも、ファイルに書く・外部コマンドを呼ぶオプションは位置に関係なく拒む（ワイルドカードの拒否ルールが
# 効くことを実測済み。--output はファイルを書く、--ext-diff / --textconv は設定のコマンドを動かす）
CLAUDE_DENY="Write,Edit,NotebookEdit,WebFetch,WebSearch,Bash(git *--output*),Bash(git *--ext-diff*),Bash(git *--textconv*),Bash(git *--no-index*),Bash(git *--contents*)"
# 設定の隔離（start_own）: --setting-sources "" でユーザー・プロジェクト・ローカルの settings を読まない。
# ユーザーの permissions.allow（Bash(bash *) など）は dontAsk でも通り、上の許可リストを迂回する。
# レビュー対象のコミットに入った .claude/settings.json のフックは、開発者の権限で任意のコマンドを動かす。
# --safe-mode で CLAUDE.md・スキル・プラグイン・出力スタイルを外し、--strict-mcp-config で MCP を外す。
# どれも 2026-09-23 に実測（従来の起動ではフックと bash -c が実行され、隔離後は拒否・git は動く）

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script_dir="$here"  # 同梱スクリプトの場所（here は後で別の用途に上書きされるので、こちらを使う）
prompt_dir="$here/../prompts"
gate_py="$here/gate.py"

# use_codex / codex_off は外部モデル（Devin と Codex）全体の可否。秘密情報があれば両方止め、切り替えもしない
out=""; base=""; base_given=0; mode="branch"; use_codex=1; codex_off=""; use_devin=1; security=0; deep=0; timeout_sec=900; force_full=0
deep_timeout_sec="$DEVIN_DEEP_TIMEOUT"
while [ $# -gt 0 ]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    --base) base="$2"; base_given=1; shift 2 ;;
    --full) force_full=1; shift ;;
    --incremental) force_incr=1; shift ;;
    --local) mode="local"; shift ;;
    --no-codex|--no-external) use_codex=0; shift ;;
    --no-devin) use_devin=0; shift ;;
    --deep-timeout) deep_timeout_sec="$2"; shift 2 ;;
    --security) security=1; shift ;;
    --deep) deep=1; shift ;;
    --timeout) timeout_sec="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done
[ -n "$out" ] || { echo "--out is required" >&2; exit 1; }
case "$timeout_sec" in ''|*[!0-9]*) echo "--timeout は秒数（整数）で指定する" >&2; exit 1 ;; esac
case "$deep_timeout_sec" in ''|*[!0-9]*) echo "--deep-timeout は秒数（整数）で指定する" >&2; exit 1 ;; esac
[ $security -eq 1 ] && [ $deep -eq 1 ] && { echo "--security と --deep は併用しない（--deep は own-security を含む）" >&2; exit 1; }
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "not a git repository" >&2; exit 1; }
py="$(command -v python3 || true)"
[ -n "$py" ] || { echo "python3 が見つからない（判定表の検査と記録に使う）" >&2; exit 1; }
for f in own-review.md own-security.md; do
  [ -f "$prompt_dir/$f" ] || { echo "プロンプトが見つからない: $prompt_dir/$f" >&2; exit 1; }
done
# レビュー対象のコミットに .review-reports が入っていると（シンボリックリンクや追跡済みのファイル）、
# 出力がリポジトリの外や意図しない場所に書かれる。レビュー対象を信頼しない前提なので、見つけたら止める
guard_reports_dir() {
  local top="$1"
  # 検査の中身は reports-guard.sh（索引に加えて、コミットのツリーも見る）
  . "$script_dir/reports-guard.sh" || { echo "同梱の reports-guard.sh を読み込めません。.review-reports を確かめられないので止めます" >&2; exit 1; }   # 読めないまま検査を素通りしない
  if reports_untrusted "$top"; then
    reports_untrusted_message
    exit 1
  fi
}
guard_reports_dir "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
mkdir -p "$out" 2>/dev/null || { echo "cannot create --out: $out" >&2; exit 1; }
# レビュアーは隔離用の worktree で動くので、出力先は絶対パスで固定する。
# 解決に失敗して空になると、以降の出力が / 直下に向かうので止める。
out="$(cd "$out" 2>/dev/null && pwd -P)"
[ -n "$out" ] || { echo "cannot resolve --out" >&2; exit 1; }
# 昇格の実行は、先に回した通常のレビューの status.txt を消さないよう別のファイルに書く
if [ $security -eq 1 ]; then status="$out/status-security.txt"; else status="$out/status.txt"; fi
: > "$status"
[ $deep -eq 1 ] && : > "$out/deep.flag"
# --out を使い回したとき、前回の付随ファイル（判定表の欠け・初回の出力・Codex の -o の印）を今回の判定に
# 混ぜない。起動するレビュアーの分だけ消す（--security は通常の 2 本の分を消さない）
# 通常の実行（--deep を含む）は 5 本すべての出力を消す（前回の --deep や深掘りの古い出力を今回の結果として
# 読ませない。--security はこの後に同じ run へ足すもの）。--security は own-security の分だけ消す。
# reviewed_sha.* も消し、スクリプトが最後まで進んだときだけ書く（途中で止まった run を記録させない）。
if [ $security -eq 1 ]; then clear_names="own-security"; rm -f "$out/reviewed_sha.security" "$out/reviewed_base.security"
else clear_names="own-review devin-review codex-review own-security own-review-fable devin-deep codex-astra"
  rm -f "$out/reviewed_sha.review" "$out/reviewed_sha.security" "$out/reviewed_base.review" "$out/reviewed_base.security" \
        "$out/status-security.txt"; fi
for n in $clear_names; do
  for x in md err cmd prompt.md last used-o missing.txt attempt1.md partial.md retry-partial.md dry-once log \
           export.json config.json setup.log failed.md failed.err failed.export.json; do
    rm -f "$out/$n.$x"
  done
done
[ $security -eq 0 ] && [ $deep -eq 0 ] && rm -f "$out/deep.flag"
# ダミー実行の印（record が latest.json に dry_run として残し、pre-push が拒む）
if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ]; then : > "$out/dry-run.flag"; elif [ $security -eq 0 ]; then rm -f "$out/dry-run.flag"; fi

# .review-reports/ をレビュー対象から外す（.git/info/exclude はコミットされないローカル設定。
# 未登録だとレビュアーが自分の生成物を untracked として拾いノイズになる）
# linked worktree では --git-dir が .git/worktrees/<name> を返し、そこに書いても Git は読まない。
# --git-path info/exclude なら共通 .git/info/exclude に解決される。
exclude_file="$(git rev-parse --git-path info/exclude 2>/dev/null)"
if [ -n "$exclude_file" ] && ! grep -qs '^\.review-reports/\?$' "$exclude_file" 2>/dev/null; then
  mkdir -p "$(dirname "$exclude_file")"; echo '.review-reports/' >> "$exclude_file"
  echo "added .review-reports/ to $exclude_file" >> "$status"
fi

resolve_base() {
  local b
  b="$(git symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [ -n "$b" ]; then echo "$b"; return; fi
  for c in origin/main origin/master main master; do
    if git rev-parse -q --verify "$c" >/dev/null 2>&1; then echo "$c"; return; fi
  done
  echo ""
}
[ -n "$base" ] || base="$(resolve_base)"

# ---- 範囲の選択（全体 / 前回レビューした SHA からの差分）----
since=""; no_size=0
if [ "$mode" != "local" ] && [ $base_given -eq 0 ] && [ -n "$base" ]; then
  plan_top="$(git rev-parse --show-toplevel)"
  if [ $security -eq 1 ] && [ -s "$out/scope.json" ]; then
    : # 同じ run の通常のレビューが決めた範囲に従う
  elif [ $security -eq 0 ]; then
    plan_mb="$(git merge-base "$base" HEAD 2>/dev/null || true)"
    plan_rec="$(record_file "$plan_top")" || plan_rec=/nonexistent/latest.json
    prev_head="$(sed -n 's/.*"head_sha": *"\([0-9a-f]*\)".*/\1/p' "$plan_rec" 2>/dev/null | head -1)"
    prev_anc=false
    [ -n "$prev_head" ] && git merge-base --is-ancestor "$prev_head" HEAD 2>/dev/null && prev_anc=true
    read -r plan_files plan_added < <(git diff --numstat "${plan_mb:-HEAD}" HEAD 2>/dev/null |
      awk '{n++} $1 ~ /^[0-9]+$/ {s+=$1} END {print n+0, s+0}')
    plan_args=(plan --latest "$plan_rec" --head "$(git rev-parse HEAD)"
      --branch "$(git rev-parse --abbrev-ref HEAD)" --merge-base "$plan_mb" --prev-ancestor "$prev_anc" --prev-head "$prev_head"
      --files "${plan_files:-0}" --added "${plan_added:-0}"
      --rules "$script_dir/../escalation-rules.txt" --rules "$plan_top/.ai-review/escalation-rules.local.txt")
    [ $force_full -eq 1 ] && plan_args+=(--full)
    [ "${force_incr:-0}" -eq 1 ] && plan_args+=(--incremental)
    [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && plan_args+=(--dry)
    rm -f "$out"/scope.json.tmp.* 2>/dev/null   # 前に中断した実行の残り
    st="$(mktemp "$out/scope.json.tmp.XXXXXX" 2>/dev/null)" || { st=""; echo "WARN: $out に一時ファイルを作れない（範囲を決めずに全体レビューにする）" >> "$status"; }   # 名前を予測できない一時ファイル
    if [ -n "$st" ] && [ -n "$plan_mb" ] && "$py" -I "$gate_py" "${plan_args[@]}" > "$st" 2>> "$status"; then
      mv "$st" "$out/scope.json" 2>> "$status" || { rm -f "$st"; echo "WARN: scope.json を置けなかった（全体レビューにする）" >> "$status"
        echo '{"scope": "full", "since": "", "no_size": false, "why": "範囲を置けなかった"}' > "$out/scope.json"; }
    else
      [ -z "$st" ] || rm -f "$st"; echo '{"scope": "full", "since": "", "no_size": false, "why": "範囲を決められなかった"}' > "$out/scope.json"
    fi
  fi
  if [ -s "$out/scope.json" ]; then
    read -r since no_size < <("$py" -I -c 'import json,sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print((d.get("since") or "-") if d.get("scope") == "incremental" else "-", 1 if d.get("no_size") else 0)' "$out/scope.json" 2>/dev/null)
    [ "$since" = "-" ] && since=""
    full_base="$base"
    [ -n "$since" ] && base="$since"
    echo "scope=$([ -n "$since" ] && echo "incremental since=$since" || echo full) no_size=${no_size:-0}" >> "$status"
  fi
elif [ $security -eq 0 ]; then
  rm -f "$out/scope.json"
fi

# ---- 作業ツリーの隔離（branch / security モード）----
# ブランチモードと昇格の対象はコミット済みの差分（base...HEAD）。ところが作業ツリーに
# 未コミットの変更があると、Codex は HEAD の差分ではなく作業ツリーをレビューし、
# 二重レビューが黙って 1 本に減る（2026-09-23 に ~/.claude で実測。フック 1 ファイルの
# コミットに対し、Codex の指摘 3 件がすべて別作業の未コミット SKILL.md だった）。
# 開始時に clean でも、レビューの数分〜15 分の間に別作業が書き換えれば同じことが起きるので、
# 常に HEAD の clean な worktree を作ってレビュアーをそこで動かす。出力は ${out}（元の
# リポジトリ、絶対パス）に書くので、record-gate.sh と pre-push フックの流れは変わらない。
# --local は未コミットの変更を見るのが目的なので隔離しない。詳細は DESIGN-v2.md §12。
run_cwd="$PWD"; wt=""; retry_pid=""; reviewed_sha=""; sha_file=""; base_file=""
cleanup_wt() {
  [ -n "$wt" ] || return 0
  git worktree remove --force "$wt" >/dev/null 2>&1 || { rm -rf "$wt"; git worktree prune >/dev/null 2>&1; }
  wt=""
}
in_devin_pgs() { case " ${devin_pgs:-} " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
# 待ち終えた（回収した）レビュアーの PID か。回収した PID は空いていて、別のプロセスに使い回されうる（51・53 周目の指摘）。
# wait で待ち終えた PID は reaped_pids に入れ（mark_reaped）、起動した PID は外す（unmark_reaped）。早めに回収した Devin は
# waited_<名前> でも見分ける。<pid> <name>
reaped_pids=""
mark_reaped() { reaped_pids="$reaped_pids $1 "; }
unmark_reaped() { reaped_pids="$(printf ' %s ' "$reaped_pids" | sed "s/ $1 / /g")"; }
reaped_rev() {
  case " ${reaped_pids:-} " in *" $1 "*) return 0 ;; esac
  case "$2" in devin-*) eval "[ -n \"\${waited_$(vn "$2"):-}\" ]" ;; *) return 1 ;; esac
}
kill_rev() {  # <signal> <pid> <name>。Devin はプロセスグループごと（まだ止めていないグループだけ）。回収したものには送らない
  reaped_rev "$2" "$3" && return 0
  case "$3" in devin-*) in_devin_pgs "$2" && kill -s "$1" -- "-$2" 2>/dev/null ;; esac
  kill -s "$1" "$2" 2>/dev/null
}
alive_rev() {  # <pid> <name>。回収したものは生きているとみなさない
  reaped_rev "$1" "$2" && return 1
  case "$2" in devin-*) in_devin_pgs "$1" && kill -0 -- "-$1" 2>/dev/null && return 0 ;; esac
  kill -0 "$1" 2>/dev/null
}
# Devin の本体が終わったら、すぐにグループの残り（子）を止め、devin_pgs から外す。
# 残った子が受け継いだ出力に書き足したり、終わったグループの番号を後で別のプロセスに送ったりしないように。<pid>
reap_devin_pg() {
  in_devin_pgs "$1" || return 0
  # グループに生きているメンバーがいる間だけ送る（いなければ番号は空いていて、別のグループに再利用されうる）
  kill -0 -- "-$1" 2>/dev/null && kill -KILL -- "-$1" 2>/dev/null
  devin_pgs="$(printf ' %s ' "$devin_pgs" | sed "s/ $1 / /g")"
}
on_signal() {
  # 止められたら、再試行中のものも含めてレビュアーを止めてから片付ける。
  # 止めないと、worktree が消えた後もレビュアーが動き続けてトークンを使う。
  # SIGTERM を送り、2 秒待っても残っていれば SIGKILL を送る（Devin はプロセスグループごと）
  local rc="$1" ps=() p n i k
  trap '' INT TERM HUP
  for p in ${pids:-}; do ps+=("$p"); done
  i=0
  for n in ${names:-}; do
    p="${ps[$i]:-}"; i=$((i + 1))
    [ -n "$p" ] && alive_rev "$p" "$n" || continue
    kill_rev TERM "$p" "$n"; echo "TERM $n pid=$p (中断)" >> "$status"
  done
  [ -n "${retry_pid:-}" ] && kill -TERM "$retry_pid" 2>/dev/null
  for k in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    i=0; p=""
    for n in ${names:-}; do
      if alive_rev "${ps[$i]:-0}" "$n"; then p=1; break; fi
      i=$((i + 1))
    done
    [ -n "${retry_pid:-}" ] && kill -0 "$retry_pid" 2>/dev/null && p=1
    [ -n "$p" ] || break
    sleep 0.1
  done
  i=0
  for n in ${names:-}; do
    p="${ps[$i]:-}"; i=$((i + 1))
    [ -n "$p" ] && alive_rev "$p" "$n" || continue
    kill_rev KILL "$p" "$n"; echo "KILL $n pid=$p (中断。SIGTERM から 2 秒たっても残っていた)" >> "$status"
  done
  [ -n "${retry_pid:-}" ] && kill -KILL "$retry_pid" 2>/dev/null
  # 秘密情報の確かめ直しの途中なら、そのプロセスを止め、一時ファイルを消す（56 周目の指摘）
  [ -n "${recheck_pid:-}" ] && jobs -rp 2>/dev/null | grep -qx "$recheck_pid" && kill_tree "$recheck_pid"
  [ -n "${recheck_tmp:-}" ] && rm -f "$recheck_tmp"
  # 本文の理由を伏せる前の昇格判定の一時ファイルを残さない（38 周目の指摘）
  [ -n "${out:-}" ] && rm -f "$out"/escalation.json.tmp.* 2>/dev/null
  cleanup_all; exit "$rc"
}
# Devin の一時フォルダ（HOME・設定・認証へのリンク・TMPDIR。レビュアーごと）と、Devin 専用の使い捨てのコピー（取り込んだ専用のリポジトリ）。
# パスは配列で持つ（TMPDIR に空白があっても分割しない）。名前の形を確かめてから消す
devin_dirs=(); devin_wts=(); devin_pgs=""; devin_proxies=""
# プロキシがまだ動いている job か（終わった job の空いた PID は別のプロセスに使い回されうるので、kill -0 では尋ねない。55 周目の指摘）
proxy_running() { jobs -rp 2>/dev/null | grep -qx "$1"; }
stop_proxy() {  # 動いていれば止め、一覧から外す。<pid>
  proxy_running "$1" && kill "$1" 2>/dev/null
  devin_proxies="$(printf ' %s ' "${devin_proxies:-}" | sed "s/ $1 / /g")"
}
cleanup_devin() {
  local d
  # 手元のプロキシを止める（親の終わりでも自分で終わるが、待たずに止める）
  for d in ${devin_proxies:-}; do stop_proxy "$d"; done
  devin_proxies=""
  # コピーを消す前に、Devin のプロセスグループに残ったもの（子のシェルなど）を止める
  # 生きているグループだけに送る（全員が終わって番号が空いたグループを、別のプロセスが使っているかもしれない）
  for d in ${devin_pgs:-}; do kill -0 -- "-$d" 2>/dev/null && kill -KILL -- "-$d" 2>/dev/null; done
  devin_pgs=""
  # Devin のコピーは取り込んだ専用のリポジトリ（worktree ではない）なので、フォルダを消すだけでよい
  # 作業コピーは起動の前に読み取り専用にしてあるので、書き込みを戻してから消す
  for d in ${devin_wts[@]+"${devin_wts[@]}"}; do
    case "$d" in */ai-review-devin.*/ai-review-copy.*) chmod -R u+w "$d" 2>/dev/null; rm -rf "$d" ;; esac
  done
  devin_wts=()
  for d in ${devin_dirs[@]+"${devin_dirs[@]}"}; do case "$d" in */ai-review-devin.*) chmod -R u+w "$d" 2>/dev/null; rm -rf "$d" ;; esac; done
  devin_dirs=()
}
cleanup_all() { cleanup_wt; cleanup_devin; }
# 本体の ignore 済みの項目（node_modules、.env、ビルド成果物など）を worktree に用意する。
# 共有の info/exclude には書かない。同じリポジトリの他の worktree（別ブランチで .gitignore が
# 違うことがある）の見え方まで変わり、未追跡ファイルが git add -A から漏れうるため。
# ディレクトリは worktree に本物のディレクトリを作り、中身を一段ずつリンクする。本物の
# ディレクトリなので .gitignore の dir/ パターンに一致して ignore され、git は中を見ない
# （ディレクトリそのものをリンクすると dir/ パターンに一致せず、未追跡に見える）。
# ファイルはそのままリンクする（ファイル用のパターンはリンクにも一致する）。
link_ignored() {
  local top="$1" dst="$2" e c er
  git -C "$top" ls-files --others --ignored --exclude-standard --directory -z 2>/dev/null |
    while IFS= read -r -d '' e; do
      [ -n "$e" ] || continue
      # レビューの出力置き場は、どこにあっても持ち込まない。持ち込むと、並列で動く他方の
      # レビュアーの書きかけの出力を読めてしまい、ブラインドで回す意味が崩れる。
      # サブディレクトリから起動すると sub/.review-reports になるので、名前で外す。
      case "/${e%/}/" in */.review-reports/*) continue ;; esac
      # --out は任意の場所を指せるので、実際の出力先とも比べる。シンボリックリンクを経由した
      # 指定でもすり抜けないよう、リンクを解決した実パス同士で比べる（$out は pwd -P 済み）
      er="$(cd "$top/${e%/}" 2>/dev/null && pwd -P)" || er=""
      if [ -n "$er" ] && [ "$out" != "$top_real" ]; then
        case "$out/" in "$er"/*)
          # 出力先を含む項目を丸ごと外すので、その中身を要る検証が飛ぶ。黙らずに知らせる
          echo "WARN: 出力先が ignore 済みの $(printf '%s' "${e%/}" | tr -d '\000-\037\177') の中にあるため、隔離環境に持ち込まない（その中身を要る検証は飛ぶ）" >> "$status"
          continue ;;
        esac
        case "$er/" in "$out"/*) continue ;; esac
      fi
      if [ "${e%/}" != "$e" ]; then
        e="${e%/}"
        { [ -e "$dst/$e" ] || [ -L "$dst/$e" ]; } && [ ! -d "$dst/$e" ] && continue
        mkdir -p "$dst/$e" || continue
        for c in "$top/$e"/* "$top/$e"/.[!.]* "$top/$e"/..?*; do
          { [ -e "$c" ] || [ -L "$c" ]; } || continue
          { [ -e "$dst/$e/${c##*/}" ] || [ -L "$dst/$e/${c##*/}" ]; } || ln -s "$c" "$dst/$e/${c##*/}"
        done
      else
        { [ -e "$dst/$e" ] || [ -L "$dst/$e" ]; } && continue
        mkdir -p "$dst/$(dirname "$e")" && ln -s "$top/$e" "$dst/$e"
      fi
    done
}
if [ "$mode" != "local" ]; then
  reviewed_sha="$(git rev-parse HEAD)"
  top="$(git rev-parse --show-toplevel)"
  top_real="$(cd "$top" && pwd -P)"
  tmp_root="${TMPDIR:-/tmp}"; tmp_root="${tmp_root%/}"
  # SIGKILL などで EXIT の trap が走らずに残った隔離用の worktree を回収する。
  # ディレクトリ名に作成したプロセスの PID を入れてあるので、そのプロセスがいなければ孤児とみなす。
  # 隔離用の worktree の中から起動されたときは、作成者がいなくてもその worktree は消さない
  cur_real="$(pwd -P)"
  git worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | while IFS= read -r w; do
    b="${w##*/}"
    case "$b" in ai-review-wt.*) ;; *) continue ;; esac
    opid="${b#ai-review-wt.}"; opid="${opid%%.*}"
    case "$opid" in ''|*[!0-9]*) continue ;; esac
    wreal="$(cd "$w" 2>/dev/null && pwd -P)"
    [ -n "$wreal" ] && case "$cur_real/" in "$wreal/"*) continue ;; esac
    # kill -0 は別ユーザーのプロセスに EPERM を返し「いない」と誤判定し、ps は無い環境がある。
    # どちらか一方でも「いる」と言えば生きているとみなす（誤って消すより残す方が安全）
    { kill -0 "$opid" 2>/dev/null || ps -p "$opid" >/dev/null 2>&1; } && continue
    git worktree remove --force "$w" >/dev/null 2>&1 || rm -rf "$w"
    echo "reclaimed: 前回の実行が残した worktree を回収した ($w)" >> "$status"
  done
  git worktree prune >/dev/null 2>&1
  # レビュー対象外になる未コミットの件数を残す（突合で「push にも含まれない」と書くため）
  echo "uncommitted=$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')" >> "$status"
  if [ -f "$top/.gitmodules" ] && git -C "$top" submodule status 2>/dev/null | grep -q '^[^-]'; then
    # worktree に移すと submodule が空になり、import・ビルド・参照先の確認が壊れる。
    # 隔離前と同じく元の作業ツリーで動かす（その代わり未コミットの変更が混ざりうる）
    echo "WARN: 初期化済みの submodule があるため隔離せず、元の作業ツリーでレビューする（未コミットの変更が混ざる可能性あり）" >> "$status"
  else
    wt="$(mktemp -d "$tmp_root/ai-review-wt.$$.XXXXXX" 2>/dev/null)" || wt=""
    if [ -n "$wt" ]; then
      trap cleanup_all EXIT
      trap 'on_signal 143' TERM
      trap 'on_signal 130' INT
      trap 'on_signal 129' HUP
    fi
    if [ -n "$wt" ] && git worktree add -q --detach "$wt" "$reviewed_sha" >/dev/null 2>&1; then
      link_ignored "$top" "$wt"
      # HEAD の .gitignore では ignore されない項目（作業ツリーの .gitignore が未コミットで
      # 変わっている等）は未追跡に見え、Codex がレビュー対象に含める。持ち込まずに外す。
      # 作ったばかりの worktree で未追跡なのは、ここで持ち込んだものだけ。
      # porcelain は日本語・空白・引用符を含むパスを "\346..." の形で引用して返すので、
      # -z で生のパスを読む（引用された表示のまま rm すると何も消えない）
      n_rm=0
      while IFS= read -r -d '' l; do
        case "$l" in '?? '*)
          l="${wt:?}/${l#?? }"; l="${l%/}"
          # rm -rf は対象が無くても 0 を返すので、あったものだけを数える
          { [ -e "$l" ] || [ -L "$l" ]; } && rm -rf "$l" && n_rm=$((n_rm + 1)) ;;
        esac
      done < <(git -C "$wt" status --porcelain -z 2>/dev/null)
      [ "$n_rm" -gt 0 ] && echo "WARN: ignore されずに見えた項目を隔離環境から外した（$n_rm 件。HEAD の .gitignore と作業ツリーの規則が違う）" >> "$status"
      # 外す処理が 1 件も成功しなかった場合も含めて、最後に残っていないかを確かめる
      n_left="$(git -C "$wt" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
      [ "$n_left" = "0" ] || echo "WARN: 外しきれずに隔離環境に未追跡が $n_left 件残っている。Codex のレビュー対象に混ざる" >> "$status"
      rel="$(git rev-parse --show-prefix)"
      run_cwd="$wt/$rel"; [ -d "$run_cwd" ] || run_cwd="$wt"
      echo "isolated: HEAD $(git rev-parse --short "$reviewed_sha") の clean な worktree でレビューする ($wt)" >> "$status"
    else
      [ -n "$wt" ] && rm -rf "$wt"; wt=""
      echo "WARN: worktree を作れなかったため元の作業ツリーでレビューする（未コミットの変更が混ざる可能性あり）" >> "$status"
    fi
  fi
  # record-gate.sh が HEAD と照合する（レビュー中に HEAD が動いたら記録を拒む）。書くのは最後（完走したときだけ）
  kind="$([ $security -eq 1 ] && echo security || echo review)"
  sha_file="$out/reviewed_sha.$kind"; base_file="$out/reviewed_base.$kind"
fi


# ---- 変更ファイルの一覧（判定表の検査に使う）----
# 削除したファイルは全文を読めないので除く。バイナリ（numstat が "-"）も判定表に載らないことが多いので除く。
# パスは常にリポジトリのルートからの相対（git diff の既定、ls-files は -C でルートから）。
repo_top="$(git rev-parse --show-toplevel)"
# 比較元は、ここで一度だけ SHA に解決して使い回す（秘密情報の判定・変更ファイルの一覧・Devin のコピー・記録）。
# 判定の後に名前を解決し直すと、その間の fetch で比較元が動いたとき、判定していない範囲を Devin に渡しうる
base_sha=""; full_base_sha=""
if [ "$mode" != "local" ] && [ -n "$base" ]; then
  base_sha="$(git -C "$repo_top" rev-parse -q --verify "$base^{commit}" 2>/dev/null)"
  [ -n "${full_base:-}" ] && full_base_sha="$(git -C "$repo_top" rev-parse -q --verify "$full_base^{commit}" 2>/dev/null)"
fi
changed="$out/changed-files.txt"; : > "$changed"
list_numstat() {
  local a d p
  while IFS= read -r -d '' rec; do
    a="${rec%%$'\t'*}"; rec="${rec#*$'\t'}"; d="${rec%%$'\t'*}"; p="${rec#*$'\t'}"
    [ "$a" = "-" ] && [ "$d" = "-" ] && continue
    printf '%s\n' "$p"
  done
}
if [ "$mode" = "local" ]; then
  git -C "$repo_top" diff --numstat --no-renames --diff-filter=d -z HEAD 2>/dev/null | list_numstat >> "$changed"
  git -C "$repo_top" ls-files --others --exclude-standard -z 2>/dev/null |
    while IFS= read -r -d '' p; do
      case "/$p/" in */.review-reports/*) continue ;; esac
      [ -L "$repo_top/$p" ] && continue
      # 空や改行だけのファイルもテキストとして含める（grep -I . では漏れる）。バイナリだけ外す
      { [ ! -s "$repo_top/$p" ] || LC_ALL=C grep -qI '' "$repo_top/$p" 2>/dev/null; } && printf '%s\n' "$p"
    done >> "$changed"
elif [ -n "$base" ]; then
  git -C "$repo_top" diff --numstat --no-renames --diff-filter=d -z "${base_sha:-$base}...$reviewed_sha" 2>/dev/null | list_numstat >> "$changed"
  # 削除・名前変更の旧パスも含む一覧（record が差分レビューの fixed の照合に使う）
  # 日本語などのパスを引用形式（"\346..."）にしないよう core.quotePath=false で取る。
  # NUL 区切りのまま残す（改行区切りにすると、改行を含む名前のファイルで別のパスを「差分にある」と見せかけられる）
  git -C "$repo_top" -c core.quotePath=false diff --name-only --no-renames -z "${base_sha:-$base}...$reviewed_sha" 2>/dev/null \
    > "$out/changed-files-all.nul"
fi
echo "changed_files=$(wc -l < "$changed" | tr -d ' ')" >> "$status"
# リポジトリ単位の core.hooksPath はグローバルより優先されるので、グローバルに入れた pre-push ゲートが動かない
local_hp="$(git -C "$repo_top" config --local --get core.hooksPath 2>/dev/null || true)"
if [ -n "$local_hp" ]; then
  echo "WARN: このリポジトリには core.hooksPath=${local_hp} が設定されていて、グローバルの pre-push ゲートが動かない（レビューの結果を記録しても push は止まらない）。消すか、そこに pre-push を置く" >> "$status"
fi
# 昇格判定（escalation.json）を作る。record は branch の記録にこれを必須にし、下限として使う。
esc_cur="$out/escalation.json"   # 追加の判定を当てる昇格判定のファイル（狭い範囲の判定は、伏せるまで一時ファイルに置く）
# 昇格判定の前に、隔離するかどうかに関係なく中断の処理を張る（隔離しない実行の INT・TERM と、HUP でも、伏せる前の
# 一時ファイルを消す。39 周目の指摘）。cleanup_wt は wt が空なら何もしない
trap cleanup_all EXIT
trap 'on_signal 143' TERM
trap 'on_signal 130' INT
trap 'on_signal 129' HUP
# 通常の実行（--deep を含む）は毎回作り直す（--out を使い回したとき、前の差分の判定を使わない）。
# --security は同じ run に足すものなので、あればそのまま使う。比較元はレビューと同じものを渡す。
if [ $security -eq 0 ] || [ ! -s "$out/escalation.json" ]; then
  rm -f "$out/escalation.json"
  if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "${AI_REVIEW_DRY_ESCALATION:-}" != "real" ]; then
    echo '{"escalate": false, "reasons": [], "secret_paths": [], "dry_run": true}' > "$out/escalation.json"
  else
    esc_args=(); [ "$mode" = "local" ] && esc_args+=(--local); [ "$mode" != "local" ] && [ -n "$base" ] && esc_args+=(--base "${base_sha:-$base}")
    # 比較元を自動で選び、それが手元の枝（main・master。リモート追跡でない）なら、そのことを渡す（SHA を渡すと、
    # escalation-check.sh は明示の比較元として扱い、push 前の履歴を上流から見る判定を通らない。31 周目の指摘）
    # 差分レビューの周は base が前回の SHA に置き換わるので、手元の枝かどうかは元の比較元（full_base）で決める（32 周目の指摘）
    if [ "$mode" != "local" ] && [ -n "$base" ] && [ "$base_given" != 1 ]; then
      case "$(git -C "$repo_top" rev-parse -q --symbolic-full-name "${full_base:-$base}" 2>/dev/null)" in refs/remotes/*) ;; *) esc_args+=(--base-auto) ;; esac
    fi
    # 判定するコミットはレビューする SHA（元の作業ツリーの HEAD が途中で変わっても、判定とレビューの対象をそろえる）
    [ "$mode" != "local" ] && [ -n "$reviewed_sha" ] && esc_args+=(--head "$reviewed_sha")
    [ "${no_size:-0}" = "1" ] && esc_args+=(--no-size)
    # 一時ファイルに書き、成功したときだけ置く（失敗で空のファイルを残さない）
    rm -f "$out"/escalation.json.tmp.* 2>/dev/null   # 前に中断した実行の残り
    et="$(mktemp "$out/escalation.json.tmp.XXXXXX" 2>/dev/null)" || { et=""; echo "WARN: $out に一時ファイルを作れない（escalation-check.sh を動かしていない）" >> "$status"; }   # 名前を予測できない一時ファイル
    if [ -n "$et" ] && ( cd "$repo_top" && "$script_dir/escalation-check.sh" ${esc_args[@]+"${esc_args[@]}"} ) > "$et" 2>> "$status"; then
      if { [ -n "${since:-}" ] && [ -n "${full_base:-}" ]; } || { [ "$mode" != "local" ] && [ "$base_given" = 1 ]; }; then
        # 範囲を狭めた判定は、下の追加の判定で本文の理由を伏せてから escalation.json として置く（伏せる前の中身を
        # その名前で残さない。途中で止まれば一時ファイルは中断の処理が消す。38 周目の指摘）
        esc_cur="$et"
      else
        mv "$et" "$out/escalation.json" 2>> "$status" || { rm -f "$et"; echo "WARN: escalation.json を置けなかった（record は escalation.json を読めないと拒む）" >> "$status"; }
      fi
    else
      [ -z "$et" ] || { rm -f "$et"; echo "WARN: escalation-check.sh が失敗した（record は escalation.json を読めないと拒む）" >> "$status"; }
    fi
  fi
fi
# 追加の秘密情報の判定（範囲の違う判定）の出力から、秘密情報のパスだけを残す。範囲が違うと秘密情報のファイルを普通の
# ファイルとして本文のルールに当て、その行を理由に書くので、本文の理由はディスクに書かない（途中で止まっても run に残さない。
# 35・37 周目の指摘）。読めない・形が違えば失敗にする（呼び出し側が外部モデルを止める）
secret_paths_only() {
  "$py" -I -c 'import json, sys
d = json.load(sys.stdin)
if not isinstance(d, dict) or "error" in d or not isinstance(d.get("secret_paths"), list):
    sys.exit(1)
json.dump({"secret_paths": d["secret_paths"]}, sys.stdout, ensure_ascii=False)'
}
# 秘密情報の判定を足し、本文の理由を伏せる（gate.py merge-secrets）。テストでは失敗させられる
merge_secrets() {
  if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "${AI_REVIEW_DRY_FAIL_MERGE:-0}" = "1" ]; then return 1; fi
  "$py" -I "$script_dir/gate.py" merge-secrets "$@" 2>> "$status"
}
# 本文の理由を伏せるだけ（追加の判定ができなかったとき）。伏せられなければ redact_failed を立てる（伏せる前の判定を
# escalation.json として置かない。40 周目の指摘）
redact_failed=0
redact_only() {
  merge_secrets --esc "$esc_cur" && return 0
  redact_failed=1
  echo "WARN: 本文の理由を伏せられなかった（伏せる前の判定を escalation.json として置かない。外部モデルを起動しない）" >> "$status"
}
# 差分レビューでも、秘密情報の判定はブランチ全体（merge-base から）で行う。差分の外（前の周）で入った .env などを
# 見落とすと、そのファイルがある作業場所で Codex を起動してしまう（Codex は差分の外のファイルも読める）
if [ -n "${since:-}" ] && [ -n "${full_base:-}" ] && [ -s "$esc_cur" ] && [ "${AI_REVIEW_DRY_RUN:-0}" != "1" -o "${AI_REVIEW_DRY_ESCALATION:-}" = "real" ]; then
  if ( cd "$repo_top" && "$script_dir/escalation-check.sh" --base "${full_base_sha:-$full_base}" ${reviewed_sha:+--head "$reviewed_sha"} --no-size ) 2>> "$status" | secret_paths_only > "$out/escalation-full.json"; then
    merge_secrets --esc "$esc_cur" --full "$out/escalation-full.json" ||
      { echo "WARN: ブランチ全体の秘密情報の判定を足せなかった（Codex を起動しない）" >> "$status"; secret_full_failed=1
        redact_only; }
  else
    echo "WARN: ブランチ全体の秘密情報の判定が失敗した（Codex を起動しない）" >> "$status"; secret_full_failed=1
    redact_only
  fi
fi
# --base を明示したときも、既定の比較元（origin/HEAD など）からの枝の履歴で秘密情報を判定して足す（Devin のコピーと
# 隔離 worktree は HEAD の履歴ごと渡すので、HEAD に近い比較元を渡すと、その手前の push 前のコミットを判定しないまま送る。
# 2026-12-09 の 29 周目の指摘）。既定の比較元が無いか、判定できなければ外部モデルを止める
if [ "$mode" != "local" ] && [ "$base_given" = 1 ] && [ -s "$esc_cur" ] && [ "${AI_REVIEW_DRY_RUN:-0}" != "1" -o "${AI_REVIEW_DRY_ESCALATION:-}" = "real" ]; then
  if ( cd "$repo_top" && "$script_dir/escalation-check.sh" ${reviewed_sha:+--head "$reviewed_sha"} --no-size ) 2>> "$status" | secret_paths_only > "$out/escalation-default.json"; then
    merge_secrets --esc "$esc_cur" --full "$out/escalation-default.json" ||
      { echo "WARN: 既定の比較元からの秘密情報の判定を足せなかった（外部モデルを起動しない）" >> "$status"; secret_full_failed=1
        redact_only; }
  else
    # 判定できなければ、狭い範囲の判定が普通のファイルとして書いた本文の理由も伏せる（差分レビューの周と同じ。36 周目の指摘）
    echo "WARN: 既定の比較元からの秘密情報の判定ができない（外部モデルを起動しない）" >> "$status"; secret_full_failed=1
    redact_only
  fi
fi
if [ "$esc_cur" != "$out/escalation.json" ] && [ "$redact_failed" = 1 ]; then
  # 伏せられなかった判定は消す（record は escalation.json が無いと拒み、下の検査は外部モデルを止める）
  rm -f "$esc_cur"; esc_cur="$out/escalation.json"; secret_full_failed=1
elif [ "$esc_cur" != "$out/escalation.json" ]; then
  mv "$esc_cur" "$out/escalation.json" 2>> "$status" || { rm -f "$esc_cur"; echo "WARN: escalation.json を置けなかった（record は escalation.json を読めないと拒む）" >> "$status"; }
  esc_cur="$out/escalation.json"
fi
# --local の履歴の判定に使った比較元の merge-base（Devin のコピーの再判定に渡す。コピーには比較元の参照が無いので、渡さないと
# HEAD の履歴のすべてを見る）。読めなければ空のまま（すべてを見る側に倒す）
local_hist_base=""
if [ "$mode" = "local" ] && [ -s "$out/escalation.json" ]; then
  local_hist_base="$("$py" -I -c 'import json, re, sys
v = json.load(open(sys.argv[1])).get("hist_base") or ""
print(v if isinstance(v, str) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", v) else "")' "$out/escalation.json" 2>/dev/null)"
fi
# 1 周目で深掘りが加わったブランチの最後の全体レビュー（scope.json の force_escalation）は、深掘りを必ず加える
if [ $security -eq 0 ] && [ -s "$out/escalation.json" ] && [ -s "$out/scope.json" ]; then
  "$py" -I "$script_dir/gate.py" force-escalation --scope "$out/scope.json" --esc "$out/escalation.json" 2>> "$status" ||
    echo "WARN: 最後の全体レビューの深掘りを escalation.json に書けなかった" >> "$status"
fi
# 秘密情報のファイルが差分にあれば、外部モデル（Devin・Codex）を起動しない（エージェントの --no-codex に頼らない）。
# Devin から Codex への切り替えもしない（どちらも外部モデル）。
# 判定できない（escalation.json が無い・読めない）ときも起動しない（止める側に倒す）
# ブランチ全体の秘密情報を判定できなかったら、escalation.json を書き換えられたかに頼らず、ここで Codex を止める
if [ "${secret_full_failed:-0}" = "1" ]; then
  use_codex=0; codex_off="ブランチ全体の秘密情報を判定できない"
fi
if [ $use_codex -eq 1 ]; then
  n_secret="$("$py" -I -c 'import json,sys
d = json.load(open(sys.argv[1], encoding="utf-8", errors="replace"))
sp = d.get("secret_paths")
print(len(sp) if isinstance(sp, list) else "?")' "$out/escalation.json" 2>/dev/null || echo "?")"
  if [ "$n_secret" = "?" ] || [ -z "$n_secret" ]; then
    use_codex=0
    codex_off="秘密情報の判定ができない（escalation.json が無いか読めない）"
  elif [ "$n_secret" != "0" ]; then
    use_codex=0
    codex_off="秘密情報のファイルが差分に $n_secret 件ある（escalation.json の secret_paths）"
  fi
fi

# ---- 自前観点のプロンプトを組み立てる ----
# frontmatter（先頭の --- から次の --- まで）を外し、「対象: ${ARGUMENTS}」の行を対象に置き換える。
# 置き換える行が見つからなければ、プロンプトの形が変わったとみなして止める（黙って $ARGUMENTS のまま渡さない）。
if [ "$mode" = "local" ]; then
  target_line="対象: 未コミットの変更（ステージ済み・未ステージ・未追跡）"
else
  # 比較元は、変更ファイルの一覧・秘密情報の判定・記録と同じく、起動時に解決した SHA で渡す（途中で名前の指す先が変わっても、
  # 自前観点だけが違う範囲を読まないように。名前は読みやすさのために添える。35 周目の指摘）
  target_line="比較範囲: ${base_sha:-${base:-origin/HEAD}}...HEAD の差分"
  [ -n "$base_sha" ] && [ "$base_sha" != "$base" ] && target_line="${target_line}（${base}）"
  [ -n "$since" ] && target_line="比較範囲: ${since}...HEAD の差分（${since:0:7} までの変更はレビュー済み。それ以降に追加されたコミットを見る）"
fi
render_prompt() {
  TARGET_LINE="$target_line" awk '
    NR == 1 && $0 == "---" { fm = 1; next }
    fm == 1 { if ($0 == "---") fm = 2; next }
    /^対象: \$ARGUMENTS/ { print ENVIRON["TARGET_LINE"]; hit = 1; next }
    { print }
    END { if (!hit) exit 3 }
  ' "$1"
}
prompt_review="$(render_prompt "$prompt_dir/own-review.md")" || { echo "own-review.md に「対象: \${ARGUMENTS}」の行が無い" >> "$status"; cat "$status"; exit 1; }
prompt_security="$(render_prompt "$prompt_dir/own-security.md")" || { echo "own-security.md に「対象: \${ARGUMENTS}」の行が無い" >> "$status"; cat "$status"; exit 1; }

# ---- 起動 ----
# ダミー出力（AI_REVIEW_DRY_RUN=1）。レビュアーが終わる時点の、実際に動いている場所の状態を記録する（隔離のテスト用）。
# 自前観点には判定表と結論、Codex には最終回答ファイル（-o 相当）を作り、実行時と同じ後処理を通す。
dry_write() {
  local name="$1"; shift
  sleep "${AI_REVIEW_DRY_SLEEP:-1}"
  cd "${bg_cwd:-$run_cwd}" || return 1
  # テスト用: Codex が動いている間に、元の作業ツリーを変える（HEAD を動かすなど）
  case "$name" in codex-*) [ -z "${AI_REVIEW_DRY_DURING_CODEX:-}" ] || ( cd "$repo_top" && sh -c "$AI_REVIEW_DRY_DURING_CODEX" ) >/dev/null 2>&1 ;; esac
  local meta="${rout:-$out}/$name.md"
  case "$name" in devin-*) meta="$out/$name.dry.md" ;; esac
  {
    echo "# DRY RUN: $name"
    # プロンプト本文は長く、表の行も含む（判定表の検査を惑わす）ので長さだけ出す
    # プロキシの番地（127.0.0.1:<ポート>）は path:line の形に見えるので、名前だけを出す
    printf 'cmd:'; for a in "$@"; do
      case "$a" in
        *_PROXY=http://127.0.0.1:*|*_proxy=http://127.0.0.1:*) printf ' %s=<proxy>' "${a%%=*}" ;;
        *) if [ ${#a} -gt 1000 ]; then printf ' <prompt %s chars>' "${#a}"; else printf ' %s' "$a"; fi ;;
      esac
    done; echo
    echo "cwd: $(pwd -P)"
    echo "head: $(git rev-parse --short HEAD)"
    echo "uncommitted: $(git status --porcelain | wc -l | tr -d ' ')"
    echo "node_modules: $([ -n "$(ls -A node_modules 2>/dev/null)" ] && echo yes || echo no)"
    echo "dotenv: $([ -e .env ] && echo yes || echo no)"
    echo "review_reports: $([ -e .review-reports ] && echo yes || echo no)"
    # テスト用: 指定したファイルの 1 行目（AI_REVIEW_DRY_CAT="a.txt b.txt"）
    local c
    for c in ${AI_REVIEW_DRY_CAT:-}; do echo "cat:$c: $(head -1 "$c" 2>/dev/null)"; done
    # テスト用: 指定したファイルの index の中身の 1 行目（AI_REVIEW_DRY_INDEX="a.txt"）
    for c in ${AI_REVIEW_DRY_INDEX:-}; do echo "index:$c: $(git show ":$c" 2>/dev/null | head -1)"; done
    # Devin の作業コピーに書き込めるか（読み取り専用で渡すことの確認。ほかのレビュアーの木には書かない）
    case "$name" in devin-*) [ -n "${devin_base_arg:-}" ] && echo "base_sha: $(git rev-parse -q --verify "${devin_base_arg}^{commit}" 2>/dev/null)" ;; esac
    case "$name" in devin-*) echo "ws_writable: $( ( : > .ai-review-wtest ) 2>/dev/null && { rm -f .ai-review-wtest; echo yes; } || echo no)" ;; esac
    # 隔離環境のシンボリックリンクから、出力先（またはその祖先）へ届くものの数
    local n=0 l t scan="$wt"
    case "$name" in devin-*) scan="$(git rev-parse --show-toplevel 2>/dev/null)" ;; esac
    if [ -n "$scan" ]; then
      while IFS= read -r -d '' l; do
        t="$(cd "$l" 2>/dev/null && pwd -P)" || continue
        case "$t/" in "$out"/*) n=$((n + 1)); continue ;; esac
        case "$out/" in "$t"/*) n=$((n + 1)) ;; esac
      done < <(find "$scan" -type l -print0 2>/dev/null)
    fi
    echo "out_leak: $n"
    echo "copy_kind: $([ -d "$(git rev-parse --show-toplevel 2>/dev/null)/.git" ] && echo clone || echo worktree)"
    case "$name" in devin-*)
      # テスト用: コピーが元のオブジェクトを借りていないか（alternates）と、レビューしない ref だけにあるコミットを持たないか
      echo "alternates: $([ -e "$(git rev-parse --git-dir 2>/dev/null)/objects/info/alternates" ] && echo yes || echo no)"
      echo "fetch_head: $([ -e "$(git rev-parse --git-dir 2>/dev/null)/FETCH_HEAD" ] && echo yes || echo no)"
      echo "diff_names: $(git -c core.quotePath=false diff --name-only HEAD 2>/dev/null | tr '\n' ' ')"
      echo "diff_numstat: $(GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -c core.quotePath=false diff --numstat HEAD 2>/dev/null | tr '\t\n' '  ')"
      [ -n "${AI_REVIEW_DRY_PROBE_SHA:-}" ] && echo "probe: $(git cat-file -e "${AI_REVIEW_DRY_PROBE_SHA}^{commit}" 2>/dev/null && echo present || echo absent)" ;;
    esac
    case "$name" in
      own-*)
        local skip=0 f first=1
        case "${AI_REVIEW_DRY_TABLE_MISSING:-0}" in
          1) skip=1 ;;
          once) [ -e "$out/$name.dry-once" ] || { skip=1; : > "$out/$name.dry-once"; } ;;
        esac
        echo; echo "## 4.1 判定表"; echo
        echo "| ファイル | セキュリティ判定 | その他の最重段 | 根拠（1行） |"
        echo "|---|---|---|---|"
        while IFS= read -r f; do
          [ -n "$f" ] || continue
          if [ $first -eq 1 ] && [ $skip -eq 1 ]; then first=0; continue; fi
          first=0
          echo "| \`$f\` | 安全 | なし | dry run |"
        done < "$changed"
        echo; echo "## 4.4 結論"; echo; echo "**\`${AI_REVIEW_DRY_VERDICT:-PASS}\`**"; echo; echo "VERDICT: ${AI_REVIEW_DRY_VERDICT:-PASS}"
        ;;
      codex-*)
        echo; echo "${AI_REVIEW_DRY_CODEX:-No findings (dry run).}"
        ;;
      devin-*)
        # XDG_DATA_HOME（一時フォルダ）の中身と、認証のファイルへのリンクの先
        local a x="" xc=""
        for a in "$@"; do case "$a" in XDG_DATA_HOME=*) x="${a#XDG_DATA_HOME=}" ;; XDG_CONFIG_HOME=*) xc="${a#XDG_CONFIG_HOME=}" ;; esac; done
        echo "cfg_org: $("$py" -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["devin"]["org_id"])' "$xc/devin/config.json" 2>/dev/null)"
        echo "creds_link: $(readlink "$x/devin/credentials.toml" 2>/dev/null)"
        echo "data_entries: $( [ -n "$x" ] && cd "$x" 2>/dev/null && find . -mindepth 1 \( -type f -o -type l \) | sed 's|^\./||' | sort | tr '\n' ' ' | sed 's/ $//')"
        ;;
    esac
  } > "$meta"
  # Devin の出力は決めた形だけを読むので、起動の様子は別のファイル（<名前>.dry.md）に書き、本文だけを出力にする
  case "$name" in devin-*) printf '%s\n' "${AI_REVIEW_DRY_DEVIN:-NO_FINDINGS}" > "${rout:-$out}/$name.md" ;; esac
  # Devin は export（会話の記録）に手ごとのモデルを残す。起動の引数から --model と --export を拾って同じ形で書く
  case "$name" in devin-*)
    local a prev="" m="" e=""
    for a in "$@"; do case "$prev" in --model) m="$a" ;; --export) e="$a" ;; esac; prev="$a"; done
    [ "$(dry_fail_mode "$name")" = "model" ] && m="swe-1-5"
    [ "$(dry_fail_mode "$name")" = "noexport" ] && e=""
    [ -z "$e" ] || printf '{"steps": [{"source": "user"}, {"source": "agent", "model_name": "%s", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git diff"}}]}]}\n' "$m" > "$e"
    ;;
  esac
  # テスト用: Devin の実行の間に作業コピーを書き換える（読み取り専用を戻してから）
  case "$name:$(dry_fail_mode "$name")" in
    devin-*:tamper) chmod u+w . && echo x > .ai-review-tampered ;;
    # テスト用: 作業コピーと一緒に一覧（manifest）も書き換える
    devin-*:tampermf) local ddm; eval "ddm=\${dvd_$(vn "$name"):-}"; chmod u+w . && echo x > .ai-review-tampered && "$py" -I "$gate_py" devin-manifest --root "$PWD" --save "$ddm/manifest.json" >/dev/null 2>&1 ;;
    devin-*:fifo) chmod u+w . && mkfifo .ai-review-fifo ;;
    # テスト用: Devin の一時フォルダ（Devin が書ける場所）の出力の名前を、リンクに置き換える
    # テスト用: Devin の一時フォルダの manifest.json を FIFO に置き換える（後処理が開いて止まらないか）
    devin-*:mffifo) local ddf; eval "ddf=\${dvd_$(vn "$name"):-}"; [ -n "$ddf" ] && rm -f "$ddf/manifest.json" && mkfifo "$ddf/manifest.json" ;;
    devin-*:outlink) local ddw; eval "ddw=\${dvd_$(vn "$name"):-}"; [ -n "$ddw" ] && ln -sf "${AI_REVIEW_DRY_LINK:-/dev/null}" "$ddw/$name.md" ;;
  esac
  # `[ ] && cp` で終えると codex 以外で偽になり、終了コード 1 で「失敗」扱いになるので if で書く
  case "$name" in codex-*) cp "$out/$name.md" "$out/$name.last" ;; esac
  return 0
}

# ダミーの失敗（テスト用）: AI_REVIEW_DRY_FAIL に名前があれば、その種類を返す
dry_fail_mode() {
  local m
  m="$(printf ',%s,' "${AI_REVIEW_DRY_FAIL:-}" | sed -n "s/.*,$1:\([a-z]*\),.*/\1/p")"
  [ -n "$m" ] && echo "$m"
}
dry_fail() {
  local o="${rout:-$out}"
  : > "$o/$1.md"
  case "$(dry_fail_mode "$1")" in
    capacity) echo "ERROR: Selected model is at capacity. Please try a different model." >> "$o/$1.err" ;;
    modelplain) printf 'ERROR: model_not_found\n' >> "$o/$1.err" ;;
    modeljson) printf 'ERROR: {\n  "error": {\n    "code": "model_not_found"\n  }\n}\n' >> "$o/$1.err" ;;
    modelcolor) printf '\033[31mERROR:\033[0m {"error":{"code":"model_not_found"}}\n' >> "$o/$1.err" ;;
    modeltext) echo "ERROR: The 'gpt-6.2-sol' model is not supported when using Codex with a ChatGPT account." >> "$o/$1.err" ;;
    model) printf 'ERROR: {"type":"error","status":400,"error":{"type":"invalid_request_error","message":"No access to this model.","code":"model_not_found"}}\n' >> "$o/$1.err" ;;
    mention) printf 'note: the docs say "at capacity" sometimes\nERROR: dry run failure\n' >> "$o/$1.err" ;;
    *) echo "ERROR: dry run failure" >> "$o/$1.err" ;;
  esac
  return 1
}

# レビュアー名を変数名に使える形にする（devin-review → devin_review）
vn() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
# 再実行のコマンドはシェルの変数（cmd_<名前> の配列）に持つ。出力先の .cmd を読み戻して実行しない
# （出力先はレビュー中に他から書き換えられうる）
has_cmd() { local v; v="$(vn "$1")"; eval "[ -n \"\${hascmd_$v:-}\" ]"; }
set_cmd() { local v; v="$(vn "$1")"; shift; eval "cmd_$v=(\"\$@\")"; eval "hascmd_$v=1"; }
# Devin を自分のプロセスグループで動かすための前置き（setsid してから exec する）。タイムアウトや中断のとき、
# 子のシェルごと止められる（Devin の作業コピーを消した後に何かが動き続けないように）
devin_wrap=("${py:-python3}" -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])')

# run_bg <name> <cmd...> : バックグラウンド起動し pid を返す。stdout は <out>/<name>.md、stderr は <name>.err
# 動く場所は bg_cwd（空なら run_cwd）。Devin は自分専用の作業コピーで動く
pids=""; names=""; bg_cwd=""; bg_out=""
run_bg() {
  local name="$1"; shift
  local rout="${bg_out:-$out}"   # 標準出力・標準エラーの置き場（Devin は自分では書けない一時フォルダ。確かめて伏せた後で出力先へ移す）
  set_cmd "$name" "$@"
  if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ]; then
    : > "$rout/$name.err"
    if dry_fail_mode "$name" >/dev/null; then
      case "$name:$(dry_fail_mode "$name")" in
        devin-*:empty) ( : > "$rout/$name.md" ) & ;;
        # 上限まで終わらない Devin。SIGTERM を無視する子を持たせ、プロセスグループごと SIGKILL で止まるかを試す
        devin-*:timeout) : > "$rout/$name.md"; h="${AI_REVIEW_DRY_HANG:-6123}"; case "$h" in ''|*[!0-9]*) h=6123 ;; esac
          ( exec "${devin_wrap[@]}" sh -c "trap '' TERM; sleep $h & exec sleep $((h + 1))" ) & ;;
        devin-*:model|devin-*:tamper|devin-*:tampermf|devin-*:fifo|devin-*:noexport|devin-*:outlink|devin-*:mffifo) ( dry_write "$name" "$@" ) & ;;
        *) ( dry_fail "$name" ) & ;;
      esac
    elif [ "${AI_REVIEW_DRY_EMPTY:-0}" = "1" ]; then
      # 空出力を作り、再試行の経路を通す（再試行するコマンドは sleep で代用する）
      set_cmd "$name" sleep 30; : > "$rout/$name.md"
      ( sleep 1 ) &
    else
      ( dry_write "$name" "$@" ) &
    fi
  else
    # stdin は必ず /dev/null に落とす。claude -p も codex exec も stdin を待つため、
    # バックグラウンドで親の stdin を継承すると EOF が来ず、空出力のまま終わる
    # （2026-09-11 に code-review が 0 バイトで返る形で発生。stderr に
    #  "no stdin data received in 3s" が出る）。
    # exec でサブシェルを置き換える。こうしないと $! はラッパーのサブシェル PID になり、
    # タイムアウト時に kill してもレビュアー本体が生き残って .md を書き続ける
    # （書きかけの出力を完成品として ok 判定してしまう）。
    ( cd "${bg_cwd:-$run_cwd}" && exec "$@" < /dev/null > "$rout/$name.md" 2> "$rout/$name.err" ) &
  fi
  unmark_reaped "$!"; pids="$pids $!"; names="$names $name"
  case "$name" in devin-*) devin_pgs="$devin_pgs $!" ;; esac
  eval "t0_$(vn "$name")=$(date +%s)"   # 上限の時間は、それぞれが起動した時刻から測る
  echo "started $name pid=$! $(date +%H:%M:%S)" >> "$status"
}

claude_bin="$(command -v claude || true)"
codex_bin="$(command -v codex || true)"
devin_bin="$(command -v devin || true)"
# Devin は macOS の sandbox-exec で包む（devin と同じく、呼び出し側の PATH から探す）
devin_sbx="$(command -v sandbox-exec || true)"
# ダミー実行ではコマンドが無くても起動の組み立てを試せるようにする
if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ]; then
  [ -n "$claude_bin" ] || claude_bin="claude"
  [ -n "$codex_bin" ] || codex_bin="codex"
  [ -n "$devin_bin" ] || devin_bin="/usr/local/bin/devin"
  [ "${AI_REVIEW_DRY_NO_CODEX:-0}" = "1" ] && codex_bin=""   # テスト用: Codex が無い環境
fi
tmp_root="${TMPDIR:-/tmp}"; tmp_root="${tmp_root%/}"
# SIGKILL などで残った Devin の一時フォルダを回収する（名前に作ったプロセスの PID が入っている。worktree と同じ考え）
for d in "$tmp_root"/ai-review-devin.*; do
  { [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ]; } || continue   # リンクと、自分の持ち物でないものは触らない
  opid="${d##*/ai-review-devin.}"; opid="${opid%%.*}"
  case "$opid" in ''|*[!0-9]*) continue ;; esac
  { kill -0 "$opid" 2>/dev/null || ps -p "$opid" >/dev/null 2>&1; } && continue
  chmod -R u+w "$d" 2>/dev/null; rm -rf "$d"; reclaimed_devin=1
done
[ -z "${reclaimed_devin:-}" ] || git worktree prune >/dev/null 2>&1
# 止められたら、起動したレビュアーを止めて一時の worktree・フォルダを片付ける（--local でも Devin の一時フォルダがある）
trap cleanup_all EXIT
trap 'on_signal 143' TERM
trap 'on_signal 130' INT
trap 'on_signal 129' HUP

# 自前観点を起動する。<name> <model> <prompt>
# プロンプトは -p の直後に置く（--allowedTools などの可変長オプションの後ろに置くと、道具名として飲み込まれる）
start_own() {
  local name="$1" model="$2" prompt="$3"
  if [ -z "$claude_bin" ]; then echo "UNAVAILABLE $name (claude not found)" >> "$status"; return; fi
  printf '%s\n' "$prompt" > "$out/$name.prompt.md"
  run_bg "$name" "$claude_bin" -p "$prompt" --model "$model" --effort "$CLAUDE_EFFORT" \
      --no-session-persistence --output-format text --permission-mode dontAsk \
      --setting-sources "" --safe-mode --strict-mcp-config \
      --allowedTools "$CLAUDE_TOOLS" --disallowedTools "$CLAUDE_DENY"
}
# 起動位置から木の直下までの各階層に、指定した名前のどれかがあれば、その名前を出して 0 を返す
tree_cfg_dir() {
  local tree_top d n; tree_top="$(cd "$run_cwd" && git rev-parse --show-toplevel 2>/dev/null && true)"
  tree_top="$(cd "${tree_top:-$run_cwd}" && pwd -P)"; d="$(cd "$run_cwd" && pwd -P)"
  while :; do
    for n in "$@"; do
      if [ -e "$d/$n" ] || [ -L "$d/$n" ]; then echo "$n"; return 0; fi
    done
    [ "$d" = "$tree_top" ] || [ "$d" = "/" ] && break
    d="$(dirname "$d")"
  done
  return 1
}
# 純正の Codex review を起動する（独自の指示は渡さない）。<name> <model>
# Codex は `exec review --ignore-user-config` で動かす。利用者の config.toml（MCP サーバー・notify・プロファイルなど）を
# 読ませず、認証は本物の CODEX_HOME を Codex 自身が使う（トークンの更新も本物の錠のもとで Codex が書く）。
# -c mcp_servers={} では利用者の MCP サーバーが消えない（codex 0.171.0 の mcp list で確かめた）ため。
# --ignore-user-config は提供元の設定も無視して既定の OpenAI に送るので、効いている設定が OpenAI 以外へ送る形なら
# 起動しない（gate.py codex-guard）
codex_real_cfg="${CODEX_HOME:-$HOME/.codex}"; codex_real_cfg="${codex_real_cfg%/}/config.toml"
# 送り先の設定を確かめる（gate.py codex-guard）。見るのは利用者の config.toml と、Codex の動く場所（run_cwd）から / までの
# プロジェクトの .codex/config.toml。どれも無ければ python なしで通す。あれば tomllib のある python（python3.14〜3.11、
# python3 の順に、import tomllib が通る最初のもの。macOS の python3 は 3.9 で tomllib が無い）で読む。その python が
# 無ければ止める。止めるなら理由を出して 1
codex_guard() {
  local args=() d c p gp="" have=0
  [ -e "$codex_real_cfg" ] && have=1
  d="$(cd "$run_cwd" 2>/dev/null && pwd -P)" || { echo "Codex の動く場所を確かめられない"; return 1; }
  while :; do
    [ -e "$d/.codex/config.toml" ] && { args+=(--project "$d/.codex/config.toml"); have=1; }
    [ "$d" = / ] && break
    d="$(dirname "$d")"
  done
  [ $have -eq 1 ] || return 0
  for c in python3.14 python3.13 python3.12 python3.11 python3; do
    p="$(command -v "$c" 2>/dev/null)" || continue
    if "$p" -I -c 'import tomllib' 2>/dev/null; then gp="$p"; break; fi
  done
  # tomllib のある python（3.11 以上）が無ければ起動しない。行の形の検査では、TOML の書き方（引用符の鍵・複数行・
  # 表の中の鍵）を読み落としうるため（DESIGN-v3.md の 2026-12-08 の追記）
  [ -n "$gp" ] || { echo "Codex の設定の送り先を確かめられない（tomllib のある python 3.11 以上が無い）"; return 1; }
  local st sk
  st="$("$gp" -I "$gate_py" codex-guard --config "$codex_real_cfg" ${args[@]+"${args[@]}"} 2>/dev/null)" || { printf '%s\n' "$st"; return 1; }
  # 利用者が skills.config で無効にしたスキル（--ignore-user-config では無効化が捨てられる）。1 行目に認証の保存方式、
  # 2 行目に skills.config の値（TOML の 1 行）を出す（30 周目の追加）
  sk="$("$gp" -I "$gate_py" codex-skills --config "$codex_real_cfg" 2>/dev/null)" || { printf '%s\n' "${sk:-Codex の設定の skills.config を読めない}"; return 1; }
  printf '%s\n%s\n' "$st" "$sk"
}
# 隔離しない branch のレビューで、元の作業ツリーの HEAD がレビューする SHA のままかを確かめる。動いていれば（または読めなければ）
# UNAVAILABLE の行を書いて 1 を返す。隔離したときと --local は 0。<名前>
branch_head_same() {
  [ "$mode" != "local" ] && [ -z "$wt" ] && [ -n "$reviewed_sha" ] || return 0
  if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ -n "${AI_REVIEW_DRY_BEFORE_CODEX:-}" ]; then
    ( cd "$repo_top" && sh -c "$AI_REVIEW_DRY_BEFORE_CODEX" ) >/dev/null 2>&1   # テスト用: Codex の起動の直前に HEAD を動かす
  fi
  local now
  now="$(git -C "$run_cwd" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)"
  [ "$now" = "$reviewed_sha" ] && return 0
  echo "UNAVAILABLE $1 (codex disabled: 隔離せずに元の作業ツリーで動くが、レビューを始めた後に HEAD が動いた（秘密情報を判定していないコミットを送らない）)" >> "$status"
  return 1
}
start_codex() {
  local name="$1" model="$2"
  # 止めたときは理由に関係なく UNAVAILABLE（gate が未取得の項目にする。1 人だけで PASS にしない）
  if [ -n "$codex_off" ]; then echo "UNAVAILABLE $name (codex disabled: $codex_off)" >> "$status"; return; fi
  if [ $use_codex -ne 1 ]; then echo "UNAVAILABLE $name (codex disabled: --no-codex)" >> "$status"; return; fi
  if [ -z "$codex_bin" ]; then echo "UNAVAILABLE $name (codex not found)" >> "$status"; return; fi
  # レビュー対象の木に .codex/ があれば起動しない（プロジェクト設定の model_provider などで送信先や指示を
  # 差し替えられうる。どの条件で読まれるかは未確認なので、止める側に倒す）
  # 検査するのは Codex が動く木の直下（サブディレクトリから起動しても、直下の設定が読まれうる）
  # 起動位置から木の直下までの各階層を見る（途中の階層の .codex/ も読まれうる）
  if tree_cfg_dir .codex >/dev/null; then echo "UNAVAILABLE $name (codex disabled: レビュー対象に .codex/ がある)" >> "$status"; return; fi
  local why auth=()
  if ! why="$(codex_guard)"; then
    echo "UNAVAILABLE $name (codex disabled: ${why:-Codex の設定の送り先を確かめられない})" >> "$status"; return
  fi
  # 通したときの出力は、1 行目が利用者の設定の認証の保存方式、2 行目が skills.config（どちらも --ignore-user-config では
  # 無視されるので -c で引き継ぐ）
  local store skv
  store="$(printf '%s\n' "$why" | sed -n 1p)"; skv="$(printf '%s\n' "$why" | sed -n 2p)"
  case "$store" in
    '') ;;
    file|keyring|auto|ephemeral) auth=(-c "cli_auth_credentials_store=\"$store\"") ;;
    *) echo "UNAVAILABLE $name (codex disabled: 認証の保存方式を読めない)" >> "$status"; return ;;
  esac
  [ -z "$skv" ] || auth+=(-c "skills.config=$skv")
  # シェルに渡す環境変数は core（PATH・HOME など）だけ、ウェブ検索は使わせない。利用者・プロジェクトの .rules を
  # 読ませず（--ignore-rules）、セッションの記録も残さない（--ephemeral）。ChatGPT の連携ツール（mcp__codex_apps__ の
  # gmail・github など。Codex 本体が呼ぶのでシェルのサンドボックスの外）を切る（--disable apps。codex 0.171.0 の
  # exec review で、無ければ 15 種が提示され、付ければ無くなることを 2026-12-09 に確かめた）
  if [ "$mode" = "local" ]; then
    run_bg "$name" "$codex_bin" exec review --ignore-user-config --uncommitted --skip-git-repo-check \
        -m "$model" -c model_reasoning_effort="\"$CODEX_EFFORT\"" -c sandbox_mode="\"read-only\"" -c notify=[] -c project_doc_max_bytes=0 \
        -c 'shell_environment_policy.inherit="core"' -c 'web_search="disabled"' --ignore-rules --ephemeral --disable apps \
        ${auth[@]+"${auth[@]}"} -o "$out/$name.last"
  else
    # 隔離しない（元の作業ツリーで動く）とき、Codex はその時点の HEAD を読む。秘密情報の判定はレビューを始めたときの
    # HEAD（reviewed_sha）なので、HEAD が動いていたら（判定していないコミットを送らないよう）起動しない（40 周目の指摘）
    if ! branch_head_same "$name"; then return; fi
    [ -n "$base" ] || { echo "base ref not found for codex --base" >> "$status"; }
    # 比較元は、秘密情報の判定に使ったのと同じ SHA を渡す（名前を渡すと、その間の fetch で範囲がずれる）
    run_bg "$name" "$codex_bin" exec review --ignore-user-config --base "${base_sha:-$base}" --skip-git-repo-check \
        -m "$model" -c model_reasoning_effort="\"$CODEX_EFFORT\"" -c sandbox_mode="\"read-only\"" -c notify=[] -c project_doc_max_bytes=0 \
        -c 'shell_environment_policy.inherit="core"' -c 'web_search="disabled"' --ignore-rules --ephemeral --disable apps \
        ${auth[@]+"${auth[@]}"} -o "$out/$name.last"
  fi
}


# ---- Devin（SWE-2.1）----
# Devin は汎用のエージェントで、レビュー専用の機能が無い。中立の指示（観点を足さず、出力の形だけを決める）を渡す。
# 指示の本文は手元のベンチマークで測ったものと同じ（1 文目だけ範囲に合わせる。DESIGN-v3.md の 2026-12-07 の追記）
#
# Devin は --permission-mode normal で動かし、シェルは許可した git の読み取りだけにする（設定の Exec(git <sub> *)。
# 許可していないシェルは、非対話のモードでは断られる）。--sandbox --permission-mode autonomous はシェルを確認なしで通し、
# limited のサンドボックスは DNS と生の TCP を止めない（Devin CLI 3000.16.16 で実測。DESIGN-v3.md の 2026-12-07 の追記）。
# PATH の先頭には門番の git（gate.py devin-gitwrap）を置き、書き出し・外部コマンドのオプションを拒む。
# それでも Devin には、他のレビュアーが読む木とも利用者の作業ツリーとも別の、Devin 専用の使い捨てのコピー
# （レビューするコミットだけを取り込んだリポジトリ）を渡し、起動の前後で中身を比べる（変わっていれば結果を使わない）。終わったら消す。
devin_data_real="${XDG_DATA_HOME:-$HOME/.local/share}"      # 本物の認証（devin/credentials.toml）の置き場所
devin_real_cfg="${XDG_CONFIG_HOME:-$HOME/.config}/devin/config.json"
# Devin は自分の置き場所のフォルダを、シェルの PATH の前の方に置く（/opt/homebrew/bin から起動すると、門番の git より
# そこの本物の git が先に見つかった。Devin CLI 3000.16.16 で実測。DESIGN-v3.md の 2026-12-07 の追記）。
# そこで Devin は、一時フォルダの dvbin（devin へのリンクだけを置く）から起動し、PATH には本物の git の入りやすい
# /opt/homebrew/bin・/usr/local/bin を入れない
devin_path="/usr/bin:/bin"
devin_model_of() { case "$1" in devin-deep) echo "$DEVIN_DEEP_MODEL" ;; *) echo "$DEVIN_MODEL" ;; esac; }
limit_of() { case "$1" in devin-deep) echo "$deep_timeout_sec" ;; *) echo "$timeout_sec" ;; esac; }
devin_base_arg=""   # 指示に書く比較元（コピーで名前が引けなければ、元のリポジトリで解決した SHA）
devin_prompt() {
  local first b="${devin_base_arg:-$base}"
  if [ "$mode" = "local" ]; then
    first='Review the uncommitted changes in this repository (staged, unstaged and untracked; see `git status`, `git diff --cached` and `git diff`).'
  else
    first="Review the changes between ${b} and HEAD in this repository (see \`git diff ${b}...HEAD\`)."
  fi
  printf '%s %s %s\n' "$first" \
    'Report every problem you find in the change: for each one, give the file and line, a severity, and the reason. If you find no problems, say so. Do not modify any files.' \
    'Output format (follow it exactly and write nothing else): one line per problem, in the form `[High] path:line summary`, `[Medium] path:line summary` or `[Low] path:line summary`, where path is relative to the repository root; after the problem lines, one final line `FINDINGS: N`, where N is the number of problem lines. If you find no problems, output only the single line `NO_FINDINGS`. Do not use Markdown, headings, bullets, code fences or any other text.'
}
# Devin の設定をレビュアーごとに作る（中身は gate.py devin-cfg。本物の設定からは組織の ID だけを写し、
# // と /* */ のコメントを許す）。他のツールの指示ファイルを読ませず、編集・書き込み・Web・MCP を拒み、
# シェルはサンドボックスで通信を止める（存在しないドメインだけを許す）。出力先も読ませない
# （出力先の Read(...) の拒否は置かない。Devin 自身の読み取りの道具は Read(...) の拒否を無視し、置くと出力先のパスを教えるだけになる）。
# 出力先に残す控え（--record）は組織の ID を伏せる。<設定> <model> <控え> <記録>
devin_make_cfg() {
  local dry=(); [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && dry=(--dry)
  "$py" -I "$gate_py" devin-cfg --src "$devin_real_cfg" --dst "$1" --model "$2" --record "$3" ${dry[@]+"${dry[@]}"} 2>>"$4"
}
# XDG_DATA_HOME はレビュアーごとの一時フォルダにし、認証のファイルだけを置く（ほかのデータを見せない。Devin は認証に
# このファイルを読むので、読ませないことはできない。限界は DESIGN-v3.md の 2026-12-07 の追記）。ここでは置き場所を作り、
# 本物があるかだけを確かめる。中身は devin_snapshot_creds が、事前確認の前に取った写しを置く（本物へのリンクにすると、
# 個人のプランの事前確認の後にアカウントを切り替えられたとき、本起動が確認していない認証を読む。45 周目の指摘）
devin_link_creds() {
  local real="$devin_data_real/devin/credentials.toml"
  mkdir -p "$1/data/devin" || return 1
  [ -f "$real" ] || [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] || return 1
  return 0
}
# 隔離した環境で Devin を動かすときの環境変数（env -i の後ろに置く）。<一時フォルダ>
devin_env() {
  printf '%s\0' PATH="$1/bin:$1/dvbin:$devin_path" HOME="$1/home" XDG_CONFIG_HOME="$1/cfg" XDG_DATA_HOME="$1/data" \
    TMPDIR="$1/tmp/" LANG=en_US.UTF-8 TERM=dumb GIT_PAGER=cat PAGER=cat
}
# 隔離した環境（devin_env・cwd は一時フォルダの空の HOME）で devin のサブコマンドを動かし、標準出力を <出力> に書く。
# 終了コードは devin のもの（時間切れ・起動の失敗は 1）。<一時フォルダ> <記録> <出力> <上限の秒> <devin の引数...>
# 利用者の作業ツリーで動かすと、その場所のプロジェクトの設定を読みうる
devin_iso_run() {
  local dir="$1" log="$2" of="$3" lim="$4" e=() a ap rc; shift 4
  while IFS= read -r -d '' a; do e+=("$a"); done < <(devin_env "$dir")
  # 背景で動かして wait で待つ（前景のコマンドの間は trap が後回しになり、中断の片づけが遅れる）
  # setsid したグループで動かし、devin_pgs に入れる（中断のときに後片づけが止める）
  "${devin_wrap[@]}" "$py" -I -c 'import subprocess, sys
try:
    r = subprocess.run(sys.argv[3:], cwd=sys.argv[1], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=float(sys.argv[2]))
    sys.stdout.write(r.stdout)
    sys.stderr.write(r.stderr)
    sys.exit(r.returncode)
except Exception as e:
    sys.stderr.write("devin: %s\n" % e)
    sys.exit(1)' "$dir/home" "$lim" env -i "${e[@]}" "$devin_sbx" -f "$dir/devin-only.sb" "$dir/dvbin/devin" "$@" > "$of" 2>>"$log" &
  ap=$!
  devin_pgs="$devin_pgs $ap"
  wait "$ap"; rc=$?
  reap_devin_pg "$ap"
  return $rc
}
# devin auth status がトークンを更新しても、更新の前の値を伏せられるよう、認証のファイルの写しを取る（準備の記録の
# フォルダに 0600 で置き、後片づけで消す）。一時領域の祖先の検査（devin_tmp_shared）と設定の検査が通った後に呼ぶ
# （共有の一時領域に、本物の認証の写しを置かない）。同じ写しを Devin の一時フォルダの認証のファイルにも置き、事前確認
# （devin auth status）と本起動の両方にそれを読ませる（45 周目の指摘）。本物が無ければ何もしない。
# <変数名> <準備の記録のフォルダ> <Devin の一時フォルダ>
devin_snapshot_creds() {
  [ -f "$devin_data_real/devin/credentials.toml" ] || return 0
  [ -n "$2" ] && [ -n "$3" ] || return 1
  ( umask 077; cp "$devin_data_real/devin/credentials.toml" "$2/creds-before.toml" \
      && cp "$2/creds-before.toml" "$3/data/devin/credentials.toml" ) 2>/dev/null || return 1
  eval "dvcb_$1=\$2/creds-before.toml"
}
# ログインしているかを確かめる。<一時フォルダ> <記録>
devin_logged_in() {
  [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && return 0
  local o
  # 終了コードが 0 でなければ、出力に「Logged in」や個人のプランの欄があっても通さない（36 周目の指摘）
  devin_iso_run "$1" "$2" "$1/auth.out" 60 auth status --process-model in-process || return 1
  o="$(cat "$1/auth.out" 2>/dev/null)"
  case "$o" in "Logged in"*) return 0 ;; esac
  return 1
}
# ログインしているアカウントが個人のプラン（Devin Free・Trial・Pro）か。devin_logged_in の後に、その出力（auth.out）で見る。
# 組織が配る必須のプラグインは起動の前の一覧に出ず、そのフックはプロンプト全文を受け取ってコマンドを動かせるので、
# 組織のアカウント（Devin Teams・Enterprise）では使わない。Enterprise: no の行があり、Enterprise: yes の行が無く、
# Tier が個人のプランのときだけ通す（欄が読めなければ通さない）。Team ID の欄は個人にも出るので見ない。
# devin 3000.16.16 の形（Account: の下の「  Tier:              Devin Pro」「  Enterprise:        no」）を 2026-12-09 に確かめた
# <一時フォルダ>
devin_personal_plan() {
  [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && return 0
  local o
  o="$(cat "$1/auth.out" 2>/dev/null)" || return 1
  printf '%s\n' "$o" | grep -qE '^[[:space:]]*Enterprise:[[:space:]]*no[[:space:]]*$' || return 1
  printf '%s\n' "$o" | grep -qiE '^[[:space:]]*Enterprise:[[:space:]]*yes' && return 1
  printf '%s\n' "$o" | grep -qE '^[[:space:]]*Tier:[[:space:]]*Devin (Free|Trial|Pro)[[:space:]]*$'
}
# プラグインが入っていないことを確かめる（組織が配る必須のプラグインは、設定で読み込みを切っても読み込まれ、
# そのフックはプロンプト全文を受け取ってコマンドを動かせる。モデルの exec の拒否では止まらない）。
# 本番と同じ隔離した環境で一覧を取り、ちょうど「No plugins installed.」で終了コード 0 のときだけ通す。
# レビューと同じ in-process の側で取る（既定の daemon に渡ると、常駐プロセス側の一覧になる）。<一時フォルダ> <記録>
devin_no_plugins() {
  [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && return 0
  devin_iso_run "$1" "$2" "$1/plugins.out" 30 plugins list --process-model in-process || return 1
  [ "$(cat "$1/plugins.out" 2>/dev/null)" = "No plugins installed." ]
}
# Devin のコピーを作る git。呼び出し元の環境（GIT_DIR・GIT_CONFIG_COUNT/KEY/VALUE・GIT_CONFIG_PARAMETERS など）を
# env -i で渡さない（GIT_CONFIG_COUNT で core.worktree を足されると、コピーの外に書き出しうる）。グローバル・システムの
# 設定（filter・fsmonitor・includeIf・属性のファイル・テンプレート）も読ませず、フックと fsmonitor を止める
# 利用者・システムの属性のファイル（~/.config/git/attributes など）も読まない（Devin の git と属性の解釈をそろえる）
devin_git=(env -i PATH="$PATH" HOME="$HOME" LANG=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1
           git -c core.attributesFile=/dev/null -c core.hooksPath=/dev/null -c core.fsmonitor=false -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=false)
# レビューする SHA（branch モードは reviewed_sha、--local は準備の時点の HEAD）。コピーの中では SHA だけを使う
devin_rev=""
devin_head() {
  [ -n "$devin_rev" ] || devin_rev="${reviewed_sha:-$("${devin_git[@]}" -C "$repo_top" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)}"
  printf '%s' "$devin_rev"
}
# Devin 専用の使い捨てのコピー（レビューするコミットだけを取り込んだリポジトリ）を作り、そのパスを devin_ws に置く。<一時フォルダ> <name> <記録>
# （$(...) の中で呼ばない。devin_wts への登録が親に残らず、後片づけで消せなくなる）
# ignore 済みの項目のリンクは置かない。--local は HEAD のコピーに、未コミットの状態を写す
# （ステージ済みは index と作業ツリーに、未ステージは作業ツリーに、--binary の差分で。未追跡はファイルの写し）
# リンクの先を lt に、末尾の改行も含めてそのまま入れる（$(readlink) は末尾の改行を落とし、元と違う先を指すリンクを写す。
# 47 周目の指摘）。読めなければ偽。<リンク>
link_target() {
  local t
  t="$(readlink -n "$1" && echo .)" || return 1   # -n: 区切りの改行を足さない（リンクの先をそのまま出す）
  lt="${t%.}"
}
devin_make_copy() {
  local d="$1" ws="$1/ai-review-copy.$$.$2" log="$3" f rev full bsha top_p out_rel="" rest p c lt links=()
  devin_ws=""
  [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "$(dry_fail_mode "$2")" = "copyfail" ] && return 1
  rev="$(devin_head)"
  [ -n "$rev" ] || return 1
  # worktree でも --shared の clone でもなく、空のリポジトリにレビューするコミット（と比較元）から辿れるオブジェクトだけを
  # 取り込む。worktree は元の .git/config（リポジトリに書いた filter、git-crypt など）を読み、Devin のシェルの git の
  # 書き込み（refs・index・config）も元の .git に届く。--shared の clone は元の .git/objects を alternates で借りるので、
  # レビューしない枝や stash だけにあるオブジェクトまで読める（2026-12-09 の 24 周目の own-security の指摘）
  # オブジェクトの形式（sha1・sha256）は元のリポジトリと同じにする（違うと取り込めない。35 周目の指摘）
  local ofmt
  ofmt="$("${devin_git[@]}" -C "$repo_top" rev-parse --show-object-format 2>>"$log")" && [ -n "$ofmt" ] || return 1
  "${devin_git[@]}" init -q --object-format="$ofmt" "$ws" >/dev/null 2>>"$log" || return 1
  devin_wts+=("$ws")
  # 比較元は、比較元そのものではなく merge-base で渡す（merge-base は rev の祖先なので、rev だけを取り込めば足りる）。
  # 比較元が HEAD から分岐していると、比較元の側だけのコミットは秘密情報の判定（merge-base..HEAD）の外にある
  # （2026-12-09 の 27 周目の指摘）。3 点の差分（<BASE>...HEAD）は merge-base と比べるので、レビューする範囲は変わらない
  local mb=""
  if [ "$mode" != "local" ] && [ -n "$base" ]; then
    [ -n "$base_sha" ] || return 1
    mb="$("${devin_git[@]}" -C "$repo_top" merge-base "$base_sha" "$rev" 2>>"$log")" && [ -n "$mb" ] || return 1
  fi
  "${devin_git[@]}" -C "$ws" -c protocol.version=2 fetch -q --no-tags --no-write-fetch-head "$repo_top" "$rev" >/dev/null 2>>"$log" || return 1
  [ ! -e "$ws/.git/objects/info/alternates" ] || return 1
  # ref（ブランチ・タグ）が残っていれば消す（取り込みでは作らないが、念のため。残すのは後で作る比較元の ref だけ）
  "${devin_git[@]}" -C "$ws" for-each-ref --format='%(refname)' 2>>"$log" | while IFS= read -r f; do
    "${devin_git[@]}" -C "$ws" update-ref -d "$f" >/dev/null 2>>"$log"
  done
  # 消せたかを確かめる（パイプの中の失敗は見えない。一覧を取れない・残っていればコピーを作れないとして切り替える）
  local left
  left="$("${devin_git[@]}" -C "$ws" for-each-ref --format='%(refname)' 2>>"$log")" || return 1
  [ -z "$left" ] || { echo "コピーに ref が残った: $(printf '%s' "$left" | head -3 | tr '\n' ' ')" >> "$log"; return 1; }
  # 比較元の参照（origin/main など）を、merge-base の SHA で作る（指示の `git diff <BASE>...HEAD` がそのまま動き、差分は同じ）
  if [ "$mode" != "local" ] && [ -n "$base" ]; then
    full="$("${devin_git[@]}" -C "$repo_top" rev-parse --symbolic-full-name "$base" 2>>"$log")"
    bsha="$mb"   # 秘密情報の判定と同じ比較元の SHA（ここで名前を解決し直さない）から求めた merge-base
    case "$full" in refs/*) "${devin_git[@]}" -C "$ws" update-ref "$full" "$bsha" >/dev/null 2>>"$log" || return 1 ;; esac
    # 名前（origin/HEAD など）がコピーで同じ SHA に引けなければ、指示には SHA を書く
    if [ "$("${devin_git[@]}" -C "$ws" rev-parse -q --verify "$base^{commit}" 2>/dev/null)" = "$bsha" ]; then devin_base_arg="$base"; else devin_base_arg="$bsha"; fi
  fi
  "${devin_git[@]}" -C "$ws" checkout -q --detach "$rev" >/dev/null 2>>"$log" || return 1
  if [ "$mode" = "local" ]; then
    # 差分の形はリポジトリの設定（diff.noprefix・color.ui・diff.mnemonicPrefix など）に左右させない（apply の -p1 と合わせる）
    "${devin_git[@]}" -C "$repo_top" -c core.quotePath=false diff --cached -U3 --binary --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ "$rev" > "$d/staged.patch" 2>>"$log" || return 1
    # 作業ツリーの差分は、利用者の改行の設定（グローバル・システムの core.autocrlf・core.eol も）で作る。外すと、CRLF の
    # ファイルの 1 行の編集がファイル全体の書き換えに見え、Devin のレビューする差分が元の差分と変わる（54 周目の指摘）。
    # git と同じく大文字小文字を問わず、値の無い autocrlf は真とする（55 周目の指摘）。読めない・知らない値なら切り替える
    local eolc=() v
    if git -C "$repo_top" config --get core.autocrlf >/dev/null 2>&1; then
      v="$(git -C "$repo_top" config --get core.autocrlf 2>/dev/null | tr 'A-Z' 'a-z')"
      [ "$v" = "input" ] || v="$(git -C "$repo_top" config --type=bool --get core.autocrlf 2>>"$log")" || return 1
      case "$v" in true|false|input) eolc+=(-c "core.autocrlf=$v") ;; *) return 1 ;; esac
    fi
    if git -C "$repo_top" config --get core.eol >/dev/null 2>&1; then
      v="$(git -C "$repo_top" config --get core.eol 2>/dev/null | tr 'A-Z' 'a-z')"
      case "$v" in lf|crlf|native) eolc+=(-c "core.eol=$v") ;; *) return 1 ;; esac
    fi
    # 前後の行の数は固定する（diff.context=0 などの設定で、git apply が当てられないパッチにしない。55 周目の指摘）
    "${devin_git[@]}" -C "$repo_top" -c core.quotePath=false ${eolc[@]+"${eolc[@]}"} diff -U3 --binary --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ > "$d/worktree.patch" 2>>"$log" || return 1
    # 利用者の git（グローバル・システムの属性の working-tree-encoding・eol なども効く）で同じ表示の指定で取った作業ツリーの
    # 差分と、コピーに当てる差分が 1 バイトでも違えば、同じ差分を再現できないとして切り替える（行の数が同じで内容だけが
    # 違うものも見逃さない。56 周目の指摘）
    git -C "$repo_top" -c core.fsmonitor=false -c core.quotePath=false diff -U3 --binary --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ > "$d/worktree.user.patch" 2>>"$log" || return 1
    if ! cmp -s "$d/worktree.user.patch" "$d/worktree.patch"; then
      echo "作業ツリーの差分を Devin のコピーで再現できない（利用者の設定・属性で差分が変わる）" >> "$log"
      return 1
    fi
    if [ -s "$d/staged.patch" ]; then
      "${devin_git[@]}" -C "$ws" apply --index --whitespace=nowarn "$d/staged.patch" >/dev/null 2>>"$log" || return 1
    fi
    if [ -s "$d/worktree.patch" ]; then
      "${devin_git[@]}" -C "$ws" apply --whitespace=nowarn "$d/worktree.patch" >/dev/null 2>>"$log" || return 1
    fi
    # intent-to-add（git add -N）のファイルも、コピーの index に同じく入れる（作業ツリーの差分の新規のファイルがそれに当たる。
    # 入れないと、無視の規則に当たるファイルはコピーで無視された未追跡になり、git status にも git diff にも出ない。38 周目の指摘）
    "${devin_git[@]}" -C "$repo_top" -c core.quotePath=false diff --name-only --no-renames --diff-filter=A -z > "$d/ita.lst" 2>>"$log" || return 1
    if [ -s "$d/ita.lst" ]; then
      "${devin_git[@]}" --literal-pathspecs -C "$ws" add -N -f --pathspec-from-file="$d/ita.lst" --pathspec-file-nul >/dev/null 2>>"$log" || return 1
    fi
    # 未追跡（ignore されていないもの）を写す。リンク・出力置き場（.review-reports と、解決した --out）は写さない
    top_p="$(cd "$repo_top" && pwd -P)"
    case "$out/" in "$top_p"/*) out_rel="${out#"$top_p"/}" ;; esac
    # 一覧は一時ファイルに取り、git の終了コードを確かめてから写す（プロセス置換の中の失敗は見えず、欠けたコピーになる）。
    # 秘密情報の判定と同じ除外規則（グローバルの excludesFile も）で取る
    git -C "$repo_top" -c core.fsmonitor=false ls-files -o --exclude-standard -z > "$d/untracked.lst" 2>>"$log" || return 1
    : > "$d/copied.lst" || return 1   # 実際に写した名前（NUL 区切り）。コピーの再検査で、除外規則に関係なく数える
    while IFS= read -r -d '' f; do
      case "/$f/" in */.review-reports/*) continue ;; esac
      if [ -n "$out_rel" ]; then case "$f/" in "$out_rel"/*) continue ;; esac; fi
      # 未追跡のリンクは、リポジトリの中を指す相対リンクならリンクのまま写す。外を指す（絶対パス・.. で出る）なら
      # 写せない（黙って外すと Devin が見ないままレビューを終える）ので、コピーを作れないとして切り替える。
      # ここは文字列だけで見る（途中のリンクは、コピーが出来てから実際に解決して確かめる）
      if [ -L "$repo_top/$f" ]; then
        links+=("$f")
        link_target "$repo_top/$f" || return 1
        "$py" -I -c 'import os, sys
f, t = sys.argv[1], sys.argv[2]
r = os.path.normpath(os.path.join(os.path.dirname(f), t))
sys.exit(1 if os.path.isabs(t) or r == ".." or r.startswith("../") else 0)' "$f" "$lt" || return 1
      elif [ ! -f "$repo_top/$f" ]; then
        # 普通のファイルでない項目（未追跡の入れ子のリポジトリ・FIFO など）は写せない。黙って飛ばすと、Devin が見ないまま
        # レビューを終えるので、コピーを作れないとして切り替える
        echo "未追跡の項目を写せない（普通のファイルでもリンクでもない）: $f" >> "$log"
        return 1
      fi
      # 写し先の途中のディレクトリがコピーの中のリンクなら写さない（リンクをたどってコピーの外に書かない）
      rest="$(dirname "$f")"; p="$ws"
      while [ "$rest" != "." ] && [ -n "$rest" ]; do
        c="${rest%%/*}"; p="$p/$c"
        [ -L "$p" ] && return 1
        [ "$rest" = "$c" ] && break
        rest="${rest#*/}"
      done
      if [ -L "$repo_top/$f" ]; then
        mkdir -p "$ws/$(dirname "$f")" && ln -s "$lt" "$ws/$f" || return 1
      else
        mkdir -p "$ws/$(dirname "$f")" && cp -p "$repo_top/$f" "$ws/$f" || return 1
      fi
      printf '%s\0' "$f" >> "$d/copied.lst" || return 1
    done < "$d/untracked.lst"
    # 写した未追跡のリンクを、コピーが出来てから実際に解決する（途中のリンクをたどってコピーの外を指すものがあれば切り替える）
    if [ ${#links[@]} -gt 0 ]; then
      "$py" -I -c 'import os, sys
top = os.path.realpath(sys.argv[1])
for f in sys.argv[2:]:
    r = os.path.realpath(os.path.join(top, f))
    if r != top and not r.startswith(top + os.sep):
        sys.stderr.write("未追跡のリンクがコピーの外を指す: %s\n" % f)
        sys.exit(1)' "$ws" "${links[@]}" 2>>"$log" || return 1
    fi
  fi
  devin_ws="$ws"
}
# Devin はプロジェクトの設定・フックをリポジトリの直下まで遡って読む。読ませない方法（フラグ）が CLI に無いので、
# 動く場所から / までのどこかに設定のディレクトリがあれば起動しない（壊れたリンクも数える）。<動く場所> <作業コピーの直下>
devin_cfg_near() {
  local d="$1" top="$2" n where="レビュー対象"
  while :; do
    for n in $DEVIN_CFG_DIRS; do
      if [ -e "$d/$n" ] || [ -L "$d/$n" ]; then echo "${where}に ${n}/ がある"; return 0; fi
    done
    for n in $DEVIN_PLUGIN_NAMES; do
      if [ -e "$d/$n" ] || [ -L "$d/$n" ]; then echo "${where}にリポジトリのプラグイン（${n}）がある"; return 0; fi
    done
    [ "$d" = "/" ] && break
    [ "$d" = "$top" ] && where="Devin の作業コピーかその親"
    d="$(dirname "$d")"
  done
  return 1
}
# 作業コピーの中（動く場所より下も含む。.git は除く）の、設定のディレクトリの名前の項目（リンクも数える）を 1 つ出す。<作業コピー>
devin_cfg_below() {
  local n args=()
  # 大文字小文字は問わない（macOS の標準のファイルシステムは区別しないので、.Devin/ や MCP.json も Devin に読まれうる）
  for n in $DEVIN_CFG_DIRS $DEVIN_CFG_FILES $DEVIN_PLUGIN_NAMES; do [ ${#args[@]} -eq 0 ] || args+=(-o); args+=(-iname "$n"); done
  # 名前は NUL 区切りで読む（改行を含む名前でも、見つけたものを空にしない）。走査に失敗したら見つけたものとして扱う
  local o rc
  o="$( cd "$1" && find . -path ./.git -prune -o \( "${args[@]}" \) -print0 2>/dev/null | tr '\0\n' '\n?' | sed -n '1s|^\./||p' )"; rc=$?
  [ $rc -ne 0 ] && [ -z "$o" ] && o="（作業コピーを走査できない項目）"
  [ -n "$o" ] && printf '%s\n' "$o"
  return 0
}
# 伏せ字に使う認証のファイルの引数（今のものと、devin auth status の前に取った写し）を NUL 区切りで出す。<name>
devin_secret_args0() {
  local cb v; v="$(vn "$1")"; eval "cb=\${dvcb_$v:-}"
  printf '%s\0' --secrets-from "$devin_data_real/devin/credentials.toml"
  [ -n "$cb" ] && [ -f "$cb" ] && printf '%s\0' --secrets-from "$cb"
  # Devin が一時フォルダの認証のファイル（起動前の写し）を別の中身に置き換えていたら、その中身の値も伏せる
  eval "cb=\${dvd_$v:-}"
  [ -n "$cb" ] && [ -f "$cb/data/devin/credentials.toml" ] && [ ! -L "$cb/data/devin/credentials.toml" ] && printf '%s\0' --secrets-from "$cb/data/devin/credentials.toml"
  return 0
}
# 認証のファイルから伏せる値を取れるか（取れなければ、Devin が終わった後に必ず出力を捨てることになる）。<一時フォルダ>
devin_creds_values() {
  local ro=(); [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && ro=(--allow-missing)
  : > "$1/redact-probe.txt" || return 1
  "$py" -I "$gate_py" devin-redact ${ro[@]+"${ro[@]}"} --secrets-from "$devin_data_real/devin/credentials.toml" "$1/redact-probe.txt" >/dev/null 2>&1
}
# 元のリポジトリに置換の参照（refs/replace/）か grafts があれば真（判定は置換後の内容を見るが、Devin のコピーは置換なしで
# 同じ SHA を読むので、判定していない内容を Devin に渡しうる）。確かめられなければ真
devin_has_replace() {
  local o g
  o="$(git -C "$repo_top" for-each-ref --count=1 --format='%(refname)' refs/replace/ 2>/dev/null)" || return 0
  [ -n "$o" ] && return 0
  g="$(cd "$repo_top" && git rev-parse --git-path info/grafts 2>/dev/null)" || return 0
  case "$g" in /*) ;; *) g="$repo_top/$g" ;; esac
  [ -e "$g" ] && return 0
  return 1
}
# Devin と同じ環境（devin_env・env -i・動く場所）で、よく使われるシェルが git を門番（<一時フォルダ>/bin/git）に引くかを
# 確かめる。シェルの初期化ファイル（/etc/zshenv など）が PATH を置き換えると門番を飛ばし、書き出しの拒否が効かないため。
# 門番に当たらないシェルがあれば、そのシェルと引いた先を出して偽を返す。<一時フォルダ> <動く場所>
devin_git_via_gate() {
  local e=() a sh r
  while IFS= read -r -d '' a; do e+=("$a"); done < <(devin_env "$1")
  for sh in /bin/sh /bin/bash /bin/zsh; do
    [ -x "$sh" ] || continue
    r="$(cd "$2" && env -i "${e[@]}" "$sh" -c 'command -v git' 2>/dev/null)"
    [ "$r" = "$1/bin/git" ] || { echo "$sh: ${r:-（見つからない）}"; return 1; }
  done
  return 0
}
# Devin の通信を絞る手元のプロキシ（egress-proxy.py）を起動し、待ち受けのポートを出す。通すのは、Devin CLI 3000.16.16 で
# 実測した Cognition のホスト（完全一致。サブドメインは含めない）の 443 番だけ（DESIGN-v3.md の 2026-12-09 の追記）。親（このスクリプト）が終わればプロキシも終わる。ポートは devin_px_port に置く（サブシェルで
# 呼ぶと、後片づけの一覧 devin_proxies が親に残らないため）。<一時フォルダ>
DEVIN_EGRESS_ALLOW="api.devin.ai server.codeium.com unleash.codeium.com"
devin_start_proxy() {
  local d="$1" pid i h a=()
  for h in $DEVIN_EGRESS_ALLOW; do a+=(--allow "$h"); done
  "$py" -I "$script_dir/egress-proxy.py" --port-file "$d/proxy.port" --log "$d/proxy.log" --parent-pid $$ "${a[@]}" </dev/null >/dev/null 2>&1 &
  pid=$!
  devin_proxies="$devin_proxies $pid"
  # 起動に失敗したら、止めて一覧から外す（終わったプロキシの PID を後片づけで送り先にしない。55 周目の指摘）
  for i in $(seq 1 50); do
    [ -s "$d/proxy.port" ] && break
    proxy_running "$pid" || { stop_proxy "$pid"; return 1; }
    sleep 0.1
  done
  h="$(cat "$d/proxy.port" 2>/dev/null)"; h="${h%%[!0-9]*}"
  case "$h" in ''|0*) stop_proxy "$pid"; return 1 ;; esac
  devin_px_port="$h"
}
# Devin のプロファイルの読み取りの制限の引数を NUL 区切りで出す。本物の HOME（秘密情報や元の作業ツリーがある）と、元の作業ツリー・
# 出力先・隔離 worktree の読み取りを断り、Devin が要るものだけを許し直す: 一時フォルダ（認証の写しを含む）、HOME の下にあるときの devin の実体のフォルダと
# git の本体の置き場所（作業コピーは取り込んだ専用のリポジトリで、元の .git/objects を借りないので許し直さない）。
# <一時フォルダ> [<作業コピー>]
# devin 本体の署名の ID（codesign の Identifier）を出す。プロファイルで、認証のファイルの読み取りとプロキシへの通信を
# この ID のプロセスだけに許す（許したシェル・python には許さない）。取れなければ偽（Devin を起動せずに切り替える）
devin_sign_id() {
  local cs id
  cs="$(command -v codesign 2>/dev/null)" || return 1
  id="$("$cs" -dv "$devin_bin" 2>&1 | sed -n 's/^Identifier=//p' | head -1)"
  case "$id" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  echo "$id"
}
devin_read_args() {
  local d="$1" ws="${2:-}" sid="${3:-}" c g
  printf '%s\0' --deny-read "$HOME" --allow-read "$d"
  # 一時領域（並行して動く他の Devin の一時フォルダ・他のリポジトリの隔離 worktree・他のツールの一時ファイル）も断り、
  # 自分の一時フォルダだけを許し直す
  printf '%s\0' --deny-read "$tmp_root"
  [ -d /private/tmp ] && printf '%s\0' --deny-read /private/tmp
  # 元のリポジトリの git のディレクトリ（linked worktree では共通の .git も）と、同じリポジトリのすべての worktree も断る
  # （HOME の外にあっても、stash・他の枝・本体の作業ツリーの ignore 済みの .env を読ませない）
  # どれかを取れなければ失敗を返す（呼び出し元は Devin を起動しない。断る場所が欠けたプロファイルで起動しない）
  for c in --git-dir --git-common-dir; do
    g="$("${devin_git[@]}" -C "$repo_top" rev-parse --path-format=absolute "$c" 2>/dev/null)" && [ -n "$g" ] || return 1
    printf '%s\0' --deny-read "$g"
  done
  # worktree のパスは NUL 区切りで読む（改行を含むパスを行で読むと途中で切れ、実際の worktree が拒否に入らない。
  # 改行などのプロファイルに書けない文字を含むパスは、devin-sandbox がプロファイルを作らずに断る。2026-12-09 の 27 周目の指摘）
  local wl
  wl="$(mktemp "$d/worktrees.XXXXXX" 2>/dev/null)" || return 1
  "${devin_git[@]}" -C "$repo_top" worktree list --porcelain -z > "$wl" 2>/dev/null || { rm -f "$wl"; return 1; }
  while IFS= read -r -d '' g; do
    case "$g" in "worktree "/*) printf '%s\0' --deny-read "${g#worktree }" ;; esac
  done < "$wl"
  rm -f "$wl"
  # 元の作業ツリー・出力先・自前観点の隔離 worktree も断る（HOME の外にリポジトリがあっても、ignore 済みの秘密情報・
  # 未コミットの変更・並列に書かれている他のレビュアーの出力を読ませない）
  printf '%s\0' --deny-read "$repo_top"
  [ -n "$out" ] && printf '%s\0' --deny-read "$out"
  [ -n "$wt" ] && printf '%s\0' --deny-read "$wt"
  # 認証は一時フォルダの写し（devin_snapshot_creds）を読ませ、本物の認証のファイルの読み取りは許さない。署名の ID を渡したら、
  # 写しは、その ID のプロセス（devin 本体）だけに読ませる（写しは許した一時フォルダの下にあり、規則が無いと許したシェル・
  # 門番の git からも読める。46 周目の指摘）
  # 写しの規則は本物の有無に関係なく出す（写しを取った後に本物が消えても、写しは残る）。本物は、拒否の場所の外
  # （HOME の外の XDG_DATA_HOME）にあっても明示して断る（47 周目の指摘）
  [ -n "$sid" ] && printf '%s\0' --signed-id "$sid" --signed-read-file "$d/data/devin/credentials.toml"
  # 本物の拒否（--deny-read-file）は下の python で出す。HOME の下（実体で見る）で、許し直す場所の下でもなければ、HOME の拒否で
  # 足りるので出さない（プロファイルに書けない文字を含む XDG_DATA_HOME で毎回切り替わらないように。48 周目。許し直す devin の
  # 実体のフォルダなどの下にあれば出す。49 周目の指摘）
  "$py" -I - "$HOME" "$devin_bin" "$(git --exec-path 2>/dev/null)/git" "$ws" "$devin_data_real/devin/credentials.toml" <<'PYEOF'
import os, sys
home = os.path.realpath(sys.argv[1])
def under(p):
    return p == home or p.startswith(home.rstrip("/") + "/")
out = []
b = os.path.realpath(sys.argv[2])
if under(b):
    out.append(os.path.dirname(b))                       # devin の実体のフォルダ（同梱の資源を読む）
g = os.path.realpath(sys.argv[3])
if os.path.exists(g) and under(g):
    out.append(os.path.dirname(os.path.dirname(g)))      # git の本体の置き場所（libexec・share を読む）
for x in out:
    sys.stdout.write("--allow-read\0%s\0" % x)
c = os.path.realpath(sys.argv[5])
def within(p, top):
    return p == top or p.startswith(top.rstrip("/") + "/")
if not under(c) or any(within(c, os.path.realpath(x)) for x in out):
    sys.stdout.write("--deny-read-file\0%s\0" % sys.argv[5])
PYEOF
}
# sandbox-exec で包んだ Devin の環境（devin_env・env -i・動く場所・devin.sb）で、許したシェルから門番の git が動くかを確かめる。
# 動かなければ、そのシェルを出す。<一時フォルダ> <動く場所>
devin_git_in_sbx() {
  local e=() a sh r
  while IFS= read -r -d '' a; do e+=("$a"); done < <(devin_env "$1")
  for sh in $DEVIN_SBX_SHELLS; do
    [ -x "$sh" ] || continue
    r="$(cd "$2" && env -i "${e[@]}" "$devin_sbx" -f "$1/devin.sb" "$sh" -c 'git rev-parse --is-inside-work-tree' 2>/dev/null)"
    [ "$r" = true ] || { echo "$sh"; return 1; }
  done
  return 0
}
# 一時フォルダ（リンクを解決した実パス）とその祖先に、他人（グループかその他）が書き込めるか、実行ユーザーでも root でもない人の
# 持ち物のディレクトリがあれば、その場所を出す（install.sh の置き場所の検査と同じ考え方）。
# 共有の TMPDIR（/tmp など）では、設定のディレクトリの検査と Devin の起動の間に、他人が .devin/ などを置けるため。<一時フォルダ>
devin_tmp_shared() {
  local o rc
  o="$("$py" -I "$gate_py" devin-tmp-check --path "$1" 2>/dev/null)"; rc=$?
  [ $rc -eq 0 ] && return 1
  printf '%s\n' "${o:-（確かめられない）}"
  return 0
}
# 一時フォルダから / までのどこかに設定のディレクトリがあれば、その場所を出す（devin auth status を動かす前に見る）。<一時フォルダ>
devin_cfg_above() {
  local p n
  p="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
  while :; do
    for n in $DEVIN_CFG_DIRS; do
      if [ -e "$p/$n" ] || [ -L "$p/$n" ]; then echo "Devin の一時フォルダの上（${p}）に ${n}/ がある"; return 0; fi
    done
    for n in $DEVIN_PLUGIN_NAMES; do
      if [ -e "$p/$n" ] || [ -L "$p/$n" ]; then echo "Devin の一時フォルダの上（${p}）にリポジトリのプラグイン（${n}）がある"; return 0; fi
    done
    [ "$p" = "/" ] && break
    p="$(dirname "$p")"
  done
  return 1
}
# Devin のコピー（--local）の差分と未追跡のファイルに、秘密情報のファイルが何件あるかを出す（判定できなければ ?）。
# <木> [<写した未追跡の一覧（NUL 区切り）> [<履歴の比較元の SHA>]]。一覧を渡すと、木の中の除外規則に関係なく、その名前も数える。
# 比較元を渡すと、そこから HEAD までの履歴の名前も数える（渡さなければ、木の中で比較元を探し、無ければ履歴のすべて）
devin_copy_secrets() {
  local j extra=()
  [ -n "${2:-}" ] && extra=(--extra-files "$2")
  [ -n "${3:-}" ] && extra+=(--base "$3")
  # プロジェクトの秘密情報のルールは、元の作業ツリーのものを当てる（ルールのファイルが ignore されていると、コピーには入らない）
  # fsmonitor だけを打ち消す（グローバルの core.fsmonitor=true だと、コピーの .git にデーモンのソケットができて一覧を
  # 確かめられなくなる）。グローバルの excludesFile は秘密情報の判定とそろえたいので、GIT_CONFIG_GLOBAL は外さない
  # 呼び出し元が環境変数で渡した設定（GIT_CONFIG_COUNT の core.excludesFile など）は保ち、その後ろに fsmonitor を足す
  local n="${GIT_CONFIG_COUNT:-0}"
  case "$n" in ''|*[!0-9]*) echo "?"; return ;; esac
  # コピーを確かめるときは、git の参照先を変える環境変数を外してコピーに固定する（元のリポジトリを指す GIT_DIR・
  # GIT_WORK_TREE を引き継ぐと、元の作業ツリーを読んでコピーの秘密情報のファイルを見落とす。45 周目の指摘）
  local unset_git=()
  [ "$1" = "$repo_top" ] || unset_git=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY \
    -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR -u GIT_PREFIX)
  j="$( cd "$1" && env ${unset_git[@]+"${unset_git[@]}"} GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=core.fsmonitor" "GIT_CONFIG_VALUE_$n=false" \
        "$script_dir/escalation-check.sh" --local --no-size --local-rules "$repo_top/.ai-review/escalation-rules.local.txt" \
        ${extra[@]+"${extra[@]}"} 2>/dev/null )" || { echo "?"; return; }
  printf '%s' "$j" | "$py" -I -c 'import json, sys
try:
    sp = json.load(sys.stdin).get("secret_paths")
    print(len(sp) if isinstance(sp, list) else "?")
except Exception:
    print("?")'
}
# レビューする木の .gitattributes に filter= があれば、そのパスを出す（LFS・git-crypt などはコピーにポインタや暗号文しか入らない）。
# --local は作業ツリーの .gitattributes も見る。名前は -z で読む（core.quotePath で日本語の名前が引用符付きになるのを避ける）
devin_attr_filter() {
  local rev f c
  rev="$(devin_head)"
  while IFS= read -r -d '' f; do
    case "/$f" in */.gitattributes) ;; *) continue ;; esac
    c="$("${devin_git[@]}" -C "$repo_top" cat-file blob "$rev:$f" 2>/dev/null)"
    case "$c" in *filter=*) echo "$f"; return 0 ;; esac
  done < <("${devin_git[@]}" -C "$repo_top" ls-tree -r -z --name-only "$rev" 2>/dev/null)
  # リポジトリの info/attributes と、利用者の属性のファイル（core.attributesFile。無ければ既定の XDG_CONFIG_HOME/git/attributes）も
  # 見る。自前観点の worktree ではこれらの filter が効き、Devin のコピーでは効かない（35 周目の指摘）。読む git は呼び出し元と
  # 同じ設定のもの（devin_git ではない）
  # 相対パスの core.attributesFile は、git と同じくリポジトリの直下から解決する。システムの属性のファイル
  # （git var GIT_ATTR_SYSTEM。GIT_ATTR_NOSYSTEM なら読まない）も見る（36 周目の指摘）
  local af sysattr=""
  [ -n "${GIT_ATTR_NOSYSTEM:-}" ] || sysattr="$(git -C "$repo_top" var GIT_ATTR_SYSTEM 2>/dev/null)"
  for af in "$(git -C "$repo_top" rev-parse --path-format=absolute --git-path info/attributes 2>/dev/null)" \
            "$(git -C "$repo_top" config --path core.attributesFile 2>/dev/null || printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/git/attributes")" \
            "$sysattr"; do
    case "$af" in ""|/*) ;; *) af="$repo_top/$af" ;; esac
    [ -n "$af" ] && [ -f "$af" ] || continue
    c="$(cat "$af" 2>/dev/null)"
    case "$c" in *filter=*) echo "$af"; return 0 ;; esac
  done
  [ "$mode" = "local" ] || return 1
  # index（ステージ済み）の .gitattributes も見る（Devin のコピーには index も写す）
  while IFS= read -r -d '' f; do
    case "/$f" in */.gitattributes) ;; *) continue ;; esac
    c="$("${devin_git[@]}" -C "$repo_top" cat-file blob ":$f" 2>/dev/null)"
    case "$c" in *filter=*) echo "$f"; return 0 ;; esac
  done < <("${devin_git[@]}" -C "$repo_top" ls-files -c -z 2>/dev/null)
  while IFS= read -r -d '' f; do
    case "/$f" in */.gitattributes) ;; *) continue ;; esac
    { [ -f "$repo_top/$f" ] && [ ! -L "$repo_top/$f" ]; } || continue
    c="$(cat "$repo_top/$f" 2>/dev/null)"
    case "$c" in *filter=*) echo "$f"; return 0 ;; esac
  done < <("${devin_git[@]}" -C "$repo_top" ls-files -co --exclude-standard -z 2>/dev/null)
  return 1
}
# レビューする木（--local は index も）に submodule（gitlink）があるか。grep -q で途中で読むのをやめると、
# pipefail の下では書き手の SIGPIPE で偽になるので、awk で最後まで読む
devin_has_gitlink() {
  "${devin_git[@]}" -C "$repo_top" ls-tree -r "$(devin_head)" 2>/dev/null | awk '$1 == "160000" { f = 1 } END { exit !f }' && return 0
  [ "$mode" = "local" ] || return 1
  "${devin_git[@]}" -C "$repo_top" ls-files -s 2>/dev/null | awk '$1 == "160000" { f = 1 } END { exit !f }'
}
# 起動前に分かる「使えない理由」を出す（使えれば何も出さない）。<name>
devin_unavailable() {
  local f
  [ $use_devin -eq 1 ] || { echo "--no-devin"; return; }
  if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ]; then
    case "$(dry_fail_mode "$1")" in
      unavailable) echo "devin not found"; return ;;
      notlogged) echo "Devin にログインしていない（devin auth login）"; return ;;
    esac
  fi
  [ -n "$devin_bin" ] || { echo "devin not found"; return; }
  [ -n "$devin_sbx" ] || { echo "sandbox-exec が無い（Devin 本体と門番の git のほかのプログラムの起動を止められない）"; return; }
  # Devin がリンクを解決した実体のフォルダを PATH に置いても、門番の git より先に本物の git が見つからないように
  if [ "${AI_REVIEW_DRY_RUN:-0}" != "1" ]; then
    f="$("$py" -I -c 'import os, sys; print(os.path.dirname(os.path.realpath(sys.argv[1])))' "$devin_bin" 2>/dev/null)"
    if [ -z "$f" ] || [ -e "$f/git" ]; then echo "devin の実体のフォルダ（${f:-不明}）に git がある（門番の git を通らないおそれ）"; return; fi
  fi
  [ "$mode" = "local" ] || [ -n "$base" ] || { echo "比較元が見つからない"; return; }
  # 呼び出し元が別の index（GIT_INDEX_FILE）を使っていると、Devin のコピーにステージ済みの変更を同じ形で写せない
  if [ "$mode" = "local" ] && [ -n "${GIT_INDEX_FILE:-}" ]; then echo "GIT_INDEX_FILE が指定されている（Devin のコピーに同じ index を写せない）"; return; fi
  # 呼び出し元が環境変数で別の git のディレクトリ・オブジェクトを指していると、Devin のコピーを作る git（env -i）は
  # 作業ツリーの側の HEAD・index・オブジェクトを読み、判定した差分と違うものを Devin に渡しうる（43 周目の指摘）。
  # オブジェクトの置き場の指定があるか、git のディレクトリが食い違えば使わない
  # 履歴の見え方を変える指定（浅い履歴・置換・grafts・名前空間・共通のディレクトリ）も同じく、判定（呼び出し元の環境を
  # 引き継ぐ）と Devin のコピー（env -i で落とす）とで見える履歴が食い違うので使わない（44 周目の指摘）
  local gv
  for gv in GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE GIT_GRAFT_FILE GIT_REPLACE_REF_BASE \
            GIT_NO_REPLACE_OBJECTS GIT_COMMON_DIR GIT_NAMESPACE; do
    if [ -n "$(printenv "$gv" 2>/dev/null)" ]; then
      echo "$gv が指定されている（判定と Devin のコピーとで、見えるオブジェクト・履歴が食い違う）"; return
    fi
  done
  local gd_caller gd_devin
  gd_caller="$(git rev-parse --absolute-git-dir 2>/dev/null)"
  gd_devin="$("${devin_git[@]}" -C "$repo_top" rev-parse --absolute-git-dir 2>/dev/null)"
  if [ -z "$gd_caller" ] || [ "$gd_caller" != "$gd_devin" ]; then
    echo "呼び出し元の git のディレクトリ（GIT_DIR など）が、作業ツリーの git のディレクトリと違う（Devin のコピーに同じ HEAD・index を写せない）"; return
  fi
  # --local で未解決の競合があれば使わない（git apply は競合の差分を飛ばして成功し、Devin が競合のファイルの作業内容を
  # 見ないままレビューを終える。37 周目の指摘）。確かめられなければ使わない
  if [ "$mode" = "local" ]; then
    local um
    um="$("${devin_git[@]}" -C "$repo_top" ls-files -u 2>/dev/null)" || { echo "未解決の競合を確かめられない（git ls-files -u が失敗した）"; return; }
    [ -z "$um" ] || { echo "未解決の競合がある（Devin のコピーに競合の作業内容を写せない）"; return; }
  fi
  # 隔離しない（submodule などで元の作業ツリーで動く）ときは、Devin のシェルを利用者の木に近づけない
  [ "$mode" = "local" ] || [ -n "$wt" ] || { echo "隔離した worktree が無い（元の作業ツリーでは Devin を動かさない）"; return; }
  [ -n "$(devin_head)" ] || { echo "レビューする SHA を決められない"; return; }
  # submodule の中身は Devin のコピーに入らない（見えないものをレビュー済みにしない）
  if devin_has_gitlink; then
    echo "レビューする木に submodule（gitlink）がある（中身が Devin のコピーに入らない）"; return
  fi
  if f="$(devin_attr_filter)"; then
    echo "レビューする木の .gitattributes に filter= がある（${f}。Devin のコピーにはポインタや暗号文しか入らない）"; return
  fi
  return 0
}
# 切り替えの行を status に書く（理由の制御文字は外す）。<devin の名前> <理由>
devin_fallback_line() {
  local fb why
  case "$1" in devin-deep) fb=codex-astra ;; *) fb=codex-review ;; esac
  why="$(printf '%s' "$2" | tr -d '\000-\037\177')"
  echo "FALLBACK $1 -> $fb ($why)" >> "$status"
}
# --local の Codex は元の作業ツリーを読むので、起動の直前に作業ツリーの秘密情報を確かめ直す。あるか確かめられなければ
# UNAVAILABLE の行を書いて 1 を返す。<名前> <起動しないことの説明>
# プロセスとその子孫に SIGKILL を送る（子から先に。親を先に止めると子の親が変わって見つけられない）。<pid>
kill_tree() {
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$c"; done
  kill -KILL "$1" 2>/dev/null
}
local_codex_recheck() {
  # 確かめ直しは裏で動かし、その間もほかのレビュアーの上限を見張る（利用者の git の設定のコマンドや大きな作業ツリーで
  # 長くかかりうる。55 周目の指摘）。確かめ直しにも切り替え先の上限を当て、過ぎたら止めて「確かめられない」にする。
  # 終わりは job の一覧で見る（空いた PID を kill -0 で尋ねない）。stdin は渡さない（入力を待たせない）
  # PID と一時ファイルは広域に置き、中断（on_signal）でも止めて消す（56 周目の指摘）
  local c="" f rp t0 lim
  f="$(mktemp "$tmp_root/ai-review-recheck.$$.XXXXXX" 2>/dev/null)" || f=""
  recheck_tmp="$f"
  if [ -n "$f" ]; then
    ( if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ]; then sleep "${AI_REVIEW_DRY_RECHECK_SLEEP:-0}"; fi
      devin_copy_secrets "$repo_top" > "$f" ) < /dev/null &
    rp=$!; recheck_pid="$rp"; t0="$(date +%s)"; lim="$(limit_of "$1")"
    while jobs -rp | grep -qx "$rp"; do
      if [ $(( $(date +%s) - t0 )) -ge "$lim" ]; then
        kill_tree "$rp"
        echo "TIMEOUT 秘密情報の確かめ直し（${lim} 秒）" >> "$status"; break
      fi
      watch_limits
      sleep 1
    done
    if wait "$rp" 2>/dev/null; then c="$(cat "$f" 2>/dev/null)"; fi
    recheck_pid=""; rm -f "$f"; recheck_tmp=""
  fi
  [ -n "$c" ] || c="?"
  [ "$c" = "0" ] && return 0
  echo "UNAVAILABLE $1 (秘密情報のファイルが作業ツリーにある、または確かめられない（${c}）。$2)" >> "$status"
  return 1
}
# Devin の代わりに Codex を起動する。起動できなければ fb_fail を立てる（この run は終了コード 1）。<devin の名前>
fb_fail=0
devin_fallback_start() {
  local fb model
  case "$1" in devin-deep) fb=codex-astra; model="$CODEX_DEEP_MODEL" ;; *) fb=codex-review; model="$CODEX_MODEL" ;; esac
  # --local の Codex は元の作業ツリーを読む。最初の判定の後（Devin の実行の間など）に足された秘密情報のファイルが
  # ないかを、起動の直前に作業ツリーで確かめ直す。あるか確かめられなければ起動しない
  if [ "$mode" = "local" ]; then
    if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ -n "${AI_REVIEW_DRY_BEFORE_FALLBACK:-}" ]; then
      ( cd "$repo_top" && sh -c "$AI_REVIEW_DRY_BEFORE_FALLBACK" ) 2>/dev/null   # テスト用: 切り替えの直前に作業ツリーを変える
    fi
    local_codex_recheck "$fb" "切り替え先の Codex を起動しない" || { fb_fail=1; return; }
  fi
  start_codex "$fb" "$model"
  case " $names " in *" $fb "*) ;; *) fb_fail=1 ;; esac
}
# Devin を起動する前の準備（設定・認証・作業コピー・検査）。ほかのレビュアーを起動する前に済ませる
# （準備には数十秒かかることがあり、その間は起動済みのレビュアーの上限の時間を測れないため）。
# 使えなければ FALLBACK の行を書き、起動のときに Codex を起動する。<name> <model>
prep_devin() {
  local name="$1" model="$2" v why d="" ws="" dcwd="" c rel log="" ld=""
  v="$(vn "$name")"
  # 外部モデルを止めたときは、Codex への切り替えもしない（UNAVAILABLE = gate が未取得の項目にする）
  if [ -n "$codex_off" ]; then echo "UNAVAILABLE $name (devin disabled: $codex_off)" >> "$status"; eval "dvst_$v=skip"; return; fi
  if [ $use_codex -ne 1 ]; then echo "UNAVAILABLE $name (devin disabled: --no-codex)" >> "$status"; eval "dvst_$v=skip"; return; fi
  # 準備のエラー出力（devin auth status など）は一時フォルダに書き、認証の値を伏せてから出力先へ移す
  # （準備の途中で止められても、伏せていないエラー出力を出力先に残さない）
  ld="$(mktemp -d "$tmp_root/ai-review-devin.$$.XXXXXX" 2>/dev/null)" || ld=""
  if [ -n "$ld" ]; then devin_dirs+=("$ld"); log="$ld/setup.log"; : > "$log"; else log=/dev/null; fi
  why="$(devin_unavailable "$name")"
  if [ -z "$why" ]; then
    d="$(mktemp -d "$tmp_root/ai-review-devin.$$.XXXXXX" 2>>"$log")" || d=""
    if [ -z "$d" ]; then
      why="一時フォルダを作れない"
    else
      devin_dirs+=("$d")
      # 一時フォルダは認証の確認より前に登録する（準備に失敗したときの記録も、ここの認証のファイルが更新後の普通のファイルに
      # 置き換わっていれば、その値で伏せる。devin_secret_args0 が読む）
      eval "dvd_$v=\$d"
      mkdir -p "$d/home" "$d/cfg/devin" "$d/tmp" "$d/dvbin"
      ln -s "$devin_bin" "$d/dvbin/devin" 2>>"$log"
      # 読み取りを断る場所の引数は、一度ファイルに取って終了コードを確かめる（プロセス置換の中の失敗は見えない）
      local rda=() a2 rdok=1
      if devin_read_args "$d" > "$d/read-args.nul" 2>>"$log"; then
        while IFS= read -r -d '' a2; do rda+=("$a2"); done < "$d/read-args.nul"
      else rdok=0; fi
      if [ $rdok -eq 0 ]; then
        why="Devin に読ませない場所（git のディレクトリ・worktree の一覧）を確かめられない"
      elif ! "$py" -I "$gate_py" devin-sandbox --dst "$d/devin-only.sb" --exe "$d/dvbin/devin" --exe "$devin_bin" --write-dir "$d" "${rda[@]}" 2>>"$log"; then
        why="sandbox-exec のプロファイルを作れない"
      elif ! devin_make_cfg "$d/cfg/devin/config.json" "$model" "$d/config.record.json" "$log"; then
        why="Devin の設定（${devin_real_cfg} の devin.org_id）を読めない"
      elif ! devin_link_creds "$d"; then
        why="Devin にログインしていない（認証のファイル ${devin_data_real}/devin/credentials.toml が無い）"
      elif ! devin_creds_values "$d"; then
        why="認証のファイルから伏せる値を取れない（形式が変わったかもしれない。出力の伏せ字を確かめられない）"
      elif devin_has_replace; then
        why="元のリポジトリに置換の参照（refs/replace/）か grafts がある（秘密情報の判定と Devin のコピーで見える内容が変わりうる）"
      elif c="$(devin_tmp_shared "$d")"; then
        why="Devin の一時フォルダの祖先（${c}）に、他人が書き込めるか、自分でも root でもない人の持ち物のディレクトリがある（TMPDIR を利用者専用の場所にする）"
      elif c="$(devin_cfg_above "$d")"; then
        why="$c"   # devin auth status を動かす場所（一時フォルダの HOME）の上にも、プロジェクトの設定を置かせない
      elif git -C "$d" rev-parse --show-toplevel >/dev/null 2>&1; then
        why="Devin の一時フォルダが git の作業ツリーの中にある（$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)）"
      elif ! devin_snapshot_creds "$v" "$ld" "$d"; then
        why="本物の認証のファイルの写しを取れない"
      elif ! devin_logged_in "$d" "$log"; then
        why="Devin にログインしていない（devin auth login）"
      elif ! devin_personal_plan "$d"; then
        why="Devin のアカウントが個人のプラン（Devin Free・Trial・Pro）と確かめられない（devin auth status の Tier・Enterprise。組織のアカウントが配る必須のプラグインのフックは止められない）"
      elif ! devin_no_plugins "$d" "$log"; then
        why="Devin にプラグインが入っている、または一覧を取れない（devin plugins list。組織が配るプラグインのフックは止められない）"
      elif ! devin_make_copy "$d" "$name" "$log" || [ -z "$devin_ws" ]; then
        why="Devin 用の作業コピーを作れない"
      else
        ws="$devin_ws"
        rel="$(git rev-parse --show-prefix 2>/dev/null)"
        dcwd="$ws/$rel"; [ -d "$dcwd" ] || dcwd="$ws"
        # 動く場所（リンクを解決した実パス）がコピーの外なら起動しない（HEAD でリンクになっているディレクトリなど）
        case "$(cd "$dcwd" && pwd -P)/" in "$(cd "$ws" && pwd -P)"/*) ;; *) dcwd="" ;; esac
        if [ -z "$dcwd" ]; then
          why="Devin の動く場所が作業コピーの外になる"
        elif c="$(devin_cfg_near "$(cd "$dcwd" && pwd -P)" "$(cd "$ws" && pwd -P)")"; then
          why="$c"
        elif c="$(devin_cfg_below "$ws")" && [ -n "$c" ]; then
          why="レビュー対象に ${c} がある"
        elif git -C "$(dirname "$ws")" rev-parse --show-toplevel >/dev/null 2>&1; then
          why="Devin の作業コピーが別の git の作業ツリーの中にある（$(git -C "$(dirname "$ws")" rev-parse --show-toplevel 2>/dev/null)）"
        else
          case "$out/" in "$(cd "$ws" && pwd -P)/"*) why="出力先が Devin の作業コピーの中にある" ;; esac
        fi
      fi
    fi
  fi
  if [ -n "$why" ]; then
    echo "理由: $why" >> "$log"   # エラー出力の後ろに追記する（上書きしない）
    # エラー出力（devin auth status など）にも認証の値を伏せる。確かめられなければ理由だけを残す
    local ro=(); [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && ro=(--allow-missing)
    if [ "$log" = /dev/null ]; then
      printf '理由: %s\n' "$why" > "$out/$name.setup.log"
    else
      local sfa=() a; while IFS= read -r -d '' a; do sfa+=("$a"); done < <(devin_secret_args0 "$name")
      "$py" -I "$gate_py" devin-redact ${ro[@]+"${ro[@]}"} "${sfa[@]}" "$log" >/dev/null 2>&1
      case $? in 0|3) ;; *) printf '理由: %s\n（エラー出力は、認証の値を伏せたことを確かめられないので残さない）\n' "$why" > "$log" ;; esac
      cp "$log" "$out/$name.setup.log" 2>/dev/null
    fi
    devin_fallback_line "$name" "$why"; eval "dvst_$v=fallback"; return
  fi
  # --local: 秘密情報の判定の後（認証の確認の待ちの間など）に足された秘密情報のファイルが、コピーに入っていないかを
  # コピーそのもので確かめる。あるか確かめられなければ、Devin も切り替え先の Codex も起動しない（どちらも外部モデル）
  if [ "$mode" = "local" ]; then
    c="$(devin_copy_secrets "$ws" "$d/copied.lst" "$local_hist_base")"
    if [ "$c" != "0" ]; then
      echo "UNAVAILABLE $name (devin disabled: Devin のコピーに秘密情報のファイルがある、または確かめられない（${c}）。Codex にも切り替えない)" >> "$status"
      eval "dvst_$v=skip"; return
    fi
  fi
  cp "$d/config.record.json" "$out/$name.config.json" 2>/dev/null   # 実際に使った設定の控え（組織の ID は伏せる）
  devin_prompt > "$d/$name.prompt.md"
  cp "$d/$name.prompt.md" "$out/$name.prompt.md" 2>/dev/null       # 実際に渡した指示の控え
  eval "dvst_$v=ready"; eval "dvd_$v=\$d"; eval "dvc_$v=\$dcwd"; eval "dvws_$v=\$ws"
}
# 準備した Devin の作業コピーを封じる（門番の git を置き、読み取り専用にし、一覧を取る）。どのレビュアーを起動するより前に
# 呼ぶ（全ファイルのハッシュには時間がかかり、その間は起動済みのレビュアーの上限の時間を見張れないため）。
# 封じられなければ FALLBACK の行を書き、起動のときに Codex を起動する。<name>
seal_devin() {
  local name="$1" v st d ws
  v="$(vn "$name")"
  eval "st=\${dvst_$v:-}"
  [ "$st" = ready ] || return 0
  eval "d=\$dvd_$v; ws=\$dvws_$v"
  # 門番の git（PATH の先頭）。書けなければ切り替える
  # 門番が呼ぶ本物の git は、git の本体（--exec-path の git）にする。PATH の git がラッパー（macOS の /usr/bin/git は xcrun を
  # 通して Xcode の git を起動し直す）だと、sandbox-exec で包んだ中では起動し直しが止められる
  local rg; rg="$(git --exec-path 2>/dev/null)/git"; [ -x "$rg" ] || rg="$(command -v git)"
  if ! "$py" -I "$gate_py" devin-gitwrap --dst "$d/bin/git" --git "$rg" --git-dir "$ws/.git" --work-tree "$ws" 2>/dev/null; then
    devin_fallback_line "$name" "門番の git を置けない"; eval "dvst_$v=fallback"; return 0
  fi
  # テスト用: Devin の空の HOME の .zshenv で PATH を置き換える（シェルの初期化ファイルが門番を飛ばす形のふり）
  [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "$(dry_fail_mode "$name")" = "shellpath" ] && printf 'PATH=/usr/bin:/bin\n' > "$d/home/.zshenv"
  # Devin のシェルが git を門番に引くかを、起動の前に同じ環境で確かめる（引かなければ書き出しの拒否が効かない）
  local gv dcwd0
  eval "dcwd0=\${dvc_$v:-\$ws}"
  if ! gv="$(devin_git_via_gate "$d" "$dcwd0")"; then
    devin_fallback_line "$name" "Devin の環境のシェルが git を門番に引かない（${gv}）"; eval "dvst_$v=fallback"; return 0
  fi
  # 書き込みは $d の下に許すが、作業コピー・門番の git（bin）・devin へのリンク（dvbin）・設定（cfg）は断る（chmod の読み取り
  # 専用は同じユーザーなら戻せる。2026-12-09 の 27 周目の指摘）
  # レビューの Devin を包むプロファイル。許すのは Devin 本体と、シェルから門番の git を通って本物の git に至るまでの
  # プログラム（シェル・門番・門番のパスの検査の python・env・本物の git。どれもリンクとその実体）だけ
  # devin 本体は sandbox-exec と devin 自身からの起動だけに許す（--launch-exe。許したシェルから、書ける場所に置いた設定
  # （XDG_CONFIG_HOME・--config）で起動し直させない。32 周目の指摘）
  local sid
  if ! sid="$(devin_sign_id)"; then
    devin_fallback_line "$name" "devin 本体の署名の ID を読めない（codesign）"; eval "dvst_$v=fallback"; return 0
  fi
  local rra=() a3
  if ! devin_read_args "$d" "$ws" "$sid" > "$d/read-args-review.nul" 2>/dev/null; then
    devin_fallback_line "$name" "Devin に読ませない場所（git のディレクトリ・worktree の一覧）を確かめられない"; eval "dvst_$v=fallback"; return 0
  fi
  while IFS= read -r -d '' a3; do rra+=("$a3"); done < "$d/read-args-review.nul"
  # 外への通信は手元のプロキシ（egress-proxy.py）を通し、Cognition のホストの 443 番だけにする。プロファイルはそのポート
  # だけを許す（許したシェルの組み込みの /dev/tcp で、任意のホストへ送らせない）
  local pxp
  devin_px_port=""
  if devin_start_proxy "$d"; then pxp="$devin_px_port"; else
    devin_fallback_line "$name" "通信を絞る手元のプロキシを起動できない"; eval "dvst_$v=fallback"; return 0
  fi
  eval "dvpx_$v=\$pxp"
  if ! "$py" -I "$gate_py" devin-sandbox --dst "$d/devin.sb" --write-dir "$d" "${rra[@]}" --proxy-port "$pxp" --signed-id "$sid" --deny-write "$ws" --deny-write "$d/bin" --deny-write "$d/dvbin" --deny-write "$d/cfg" --launch-exe "$d/dvbin/devin" --launch-exe "$devin_bin" \
      $(printf -- '--exe %s ' $DEVIN_SBX_SHELLS) --exe "$d/bin/git" --exe /usr/bin/env --exe "$rg" 2>/dev/null; then
    devin_fallback_line "$name" "sandbox-exec のプロファイルを作れない"; eval "dvst_$v=fallback"; return 0
  fi
  # 包んだ環境で、シェルから門番の git が動くかを起動の前に確かめる（動かなければ Devin は差分を読めない）
  if ! gv="$(devin_git_in_sbx "$d" "$dcwd0")"; then
    devin_fallback_line "$name" "sandbox-exec で包んだ環境で門番の git が動かない（${gv}）"; eval "dvst_$v=fallback"; return 0
  fi
  # 作業コピーは読み取り専用にする（指示の差し込みで .devin/ などを途中で作らせない。git show などの読み取りは動く）
  chmod -R a-w "$ws" "$d/bin" "$d/dvbin" 2>/dev/null
  # 親だけが書けるフォルダ（一時領域の別のフォルダ。プロファイルは書き込みを $d の下だけに許す）。標準出力・標準エラーと
  # 作業コピーの一覧（manifest）を置く。$d に置くと、Devin がリンクや FIFO に置き換えて、サンドボックスの外の後処理
  # （伏せ字・移動・一覧の比較）にリンクの先を読み書きさせたり、止めたりしうる（2026-12-09 の 27・29 周目の指摘）
  local o
  o="$(mktemp -d "$tmp_root/ai-review-devin.$$.XXXXXX" 2>/dev/null)" || o=""
  if [ -z "$o" ]; then
    devin_fallback_line "$name" "Devin の出力の置き場を作れない"; eval "dvst_$v=fallback"; return 0
  fi
  devin_dirs+=("$o"); eval "dvo_$v=\$o"
  # 起動の前の作業コピーの一覧（.git も含む。git は使わない）。終わった後に比べ、変わっていれば結果を使わない
  # （読み取り専用は同じユーザーなら戻せるので、これだけを守りにしない）
  if ! "$py" -I "$gate_py" devin-manifest --root "$ws" --save "$o/manifest.json" >/dev/null 2>&1; then
    devin_fallback_line "$name" "作業コピーを確かめられない（普通のファイルとリンク以外がある）"; eval "dvst_$v=fallback"; return 0
  fi
  # 一覧そのもののハッシュも親のシェルに持つ（置き場を書き換えられても見つけられるように）
  eval "dvmh_$v=\$(file_sha256 \"\$o/manifest.json\")"
  eval "dvst_$v=sealed"
}
# 封じた Devin を起動する（使えなければ Codex を起動する）。<name> <model>
# export（会話の記録。作業コピーの外のファイルを読んだ道具の出力も入りうる）と指示のファイルは一時フォルダに置き、出力先には書かない
launch_devin() {
  local name="$1" model="$2" v st d dcwd pxp e=() a
  v="$(vn "$name")"
  eval "st=\${dvst_$v:-}"
  case "$st" in
    sealed) ;;
    fallback) devin_fallback_start "$name"; return ;;
    *) return ;;
  esac
  eval "d=\$dvd_$v; dcwd=\$dvc_$v; pxp=\${dvpx_$v:-}"
  while IFS= read -r -d '' a; do e+=("$a"); done < <(devin_env "$d")
  # 手元のプロキシを通す（プロファイルはそのポートへの通信だけを許す）
  [ -n "$pxp" ] && e+=("HTTPS_PROXY=http://127.0.0.1:$pxp" "https_proxy=http://127.0.0.1:$pxp" "HTTP_PROXY=http://127.0.0.1:$pxp" \
                       "http_proxy=http://127.0.0.1:$pxp" "ALL_PROXY=http://127.0.0.1:$pxp" "all_proxy=http://127.0.0.1:$pxp" "NO_PROXY=" "no_proxy=")
  # 標準出力・標準エラーは、封じるときに作った、Devin が書けないフォルダに置く（親のシェルが起動の前に開いて渡すので、
  # Devin に書き込みの権限は要らない）
  local o
  eval "o=\${dvo_$v:-}"
  if [ -z "$o" ]; then
    devin_fallback_line "$name" "Devin の出力の置き場が無い"; devin_fallback_start "$name"; return
  fi
  bg_cwd="$dcwd"; bg_out="$o"
  # --process-model in-process: 共有の常駐プロセス（daemon）で動かさない。利用者の本物の HOME で起動された daemon に
  # 渡ると、env -i の隔離が効かない
  # --permission-mode normal: 許可した git の読み取り以外のシェルは断る（autonomous にしない。上の説明）
  run_bg "$name" "${devin_wrap[@]}" env -i "${e[@]}" "$devin_sbx" -f "$d/devin.sb" "$d/dvbin/devin" --model "$model" --process-model in-process --permission-mode normal \
      --respect-workspace-trust false --export "$d/$name.export.json" --prompt-file "$d/$name.prompt.md" -p
  bg_cwd=""; bg_out=""
}
# 終わった Devin の結果を使えない理由を出す（使えれば何も出さない）。モデルの確認の結果は status に残す
# （export そのものは出力先に写さない）。$(...) の中で呼ぶので、status への追記はここで行う。<name>
# リンクを辿らず、普通のファイルだけを読む（FIFO を開いて止まらない）
file_sha256() { "$py" -I -c 'import hashlib, os, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise OSError("not a regular file")
        print(hashlib.sha256(f.read()).hexdigest())
except OSError:
    print("unreadable")' "$1"; }
devin_check() {
  local n="$1" m want d ws rc mh
  if is_timed_out "$n"; then echo "タイムアウト（$(limit_of "$n") 秒）"; return; fi
  if is_failed "$n"; then echo "非ゼロ終了。$n.failed.err 参照"; return; fi
  grep -q '[^[:space:]]' "$out/$n.md" 2>/dev/null || { echo "空の出力"; return; }
  eval "d=\${dvd_$(vn "$n"):-}"
  eval "ws=\${dvws_$(vn "$n"):-}"
  eval "mh=\${dvmh_$(vn "$n"):-}"
  local o; eval "o=\${dvo_$(vn "$n"):-}"
  if [ -z "$mh" ] || [ -z "$o" ] || [ "$(file_sha256 "$o/manifest.json")" != "$mh" ]; then echo "作業コピーの一覧（manifest）が Devin の実行の間に変わった（結果を使わない）"; return; fi
  case "$("$py" -I "$gate_py" devin-manifest --root "$ws" --compare "$o/manifest.json" 2>/dev/null)" in
    match) ;;
    changed) echo "作業コピーが Devin の実行の間に変わった（結果を使わない）"; return ;;
    *) echo "作業コピーを確かめられない（普通のファイルとリンク以外ができた）"; return ;;
  esac
  m="$("$py" -I "$gate_py" devin-models --export "$d/$n.export.json" --creds-name data/devin/credentials.toml 2>/dev/null)"; rc=$?
  case $rc in
    0) ;;
    4) echo "MODEL $n ${m:-none}" >> "$status"; echo "会話の記録に認証のファイルを開いた跡がある（結果を使わない）"; return ;;
    *) echo "export（$n.export.json）を読めない"; return ;;
  esac
  echo "MODEL $n ${m:-none}" >> "$status"
  want="$(devin_model_of "$n")"
  [ "$m" = "$want" ] || echo "別のモデルで動いた（要求 ${want}、export: ${m:-なし}）"
}

# ---- 自前タイムアウト（timeout コマンド非依存）----
# 上限はレビュアーごと（devin-deep だけ --deep-timeout、ほかは --timeout）で、それぞれが起動した時刻から測る。
# 上限を過ぎたものには SIGTERM を送り、2 秒待っても残っていれば SIGKILL を送る（Devin はプロセスグループごと）。
# 終了コードを名前ごとに保存する。捨てると、レビュアーが認証エラー等で落ちて
# 途中まで stdout を吐いた場合に「指摘ゼロのレビュー済み」として突合へ入り、
# 二重化が黙って壊れて block が pass に落ちる。
# 状態の初期化と見張りの関数は起動より前に置く（起動の前に切り替えが決まった --local の確かめ直しの間も、起動済みの
# レビュアーの上限を見張る。後で初期化し直さない。56 周目の指摘）
run_t0="$(date +%s)"; elapsed=0; rc_all=0; timed_out=""; failed=""
is_timed_out() { case " $timed_out " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
is_failed() { case " $failed " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
# 生きているレビュアー 1 人の上限の見張り（1 回分）。上限を過ぎたら SIGTERM、その 2 秒後も残っていれば SIGKILL。
# SIGKILL を送ったら 1 を返す（呼び出し側は生きているものに数えない）。<pid> <name> <now>
limit_tick() {
  local p="$1" n="$2" now="$3" v ta t0 lim
  v="$(vn "$n")"
  if is_timed_out "$n"; then
    eval "ta=\${term_$v:-0}"
    if [ $((now - ta)) -ge 2 ]; then
      kill_rev KILL "$p" "$n"; echo "KILL $n pid=$p (SIGTERM から 2 秒たっても残っていた)" >> "$status"
      return 1
    fi
    return 0
  fi
  eval "t0=\${t0_$v:-$now}"; lim="$(limit_of "$n")"
  if [ $((now - t0)) -ge "$lim" ]; then
    # まだ生きているものだけを timed_out に記録する（完走済みは巻き込まない）
    timed_out="$timed_out $n"; kill_rev TERM "$p" "$n"; eval "term_$v=$now"
    echo "TIMEOUT after ${lim}s: $n" >> "$status"; echo "TERM $n pid=$p" >> "$status"
    # Devin の失敗は Codex への切り替えで決める（切り替えが通れば失敗にしない）
    case "$n" in devin-*) ;; *) rc_all=1 ;; esac
  fi
  return 0
}
# 起動中の全レビュアーの上限を 1 回見張る（wait_group の見回りの外で同期の処理を待つ間に使う。55 周目の指摘）。
# 終わった Devin 以外のものは、その場で待ち終える（空いた PID を尋ね続けない）。終わった Devin は wait_group に任せる
watch_limits() {
  local ps=() p n i=0 v sd now
  now="$(date +%s)"
  for p in ${pids:-}; do ps+=("$p"); done
  for n in ${names:-}; do
    p="${ps[$i]:-}"; i=$((i + 1)); [ -n "$p" ] || continue
    v="$(vn "$n")"; eval "sd=\${waited_$v:-}"; [ -z "$sd" ] || continue
    if ! alive_rev "$p" "$n"; then
      case "$n" in
        devin-*) ;;
        *) eval "waited_$v=1"; wait "$p" 2>/dev/null || failed="$failed $n"; mark_reaped "$p" ;;
      esac
      continue
    fi
    limit_tick "$p" "$n" "$now" || :
  done
}
if [ $security -eq 1 ]; then
  start_own own-security "$CLAUDE_MODEL" "$prompt_security"
else
  # Devin の準備を先に済ませてから、全員をまとめて起動する（上限の時間は、それぞれが起動した時刻から測る）
  devin_head >/dev/null   # レビューする SHA を親のシェルで固定する（$(...) の中で初めて決めると控えが残らない）
  prep_devin devin-review "$DEVIN_MODEL"
  [ $deep -eq 1 ] && prep_devin devin-deep "$DEVIN_DEEP_MODEL"
  # 作業コピーの一覧（全ファイルのハッシュ）も、全員分を起動の前に取る
  seal_devin devin-review
  [ $deep -eq 1 ] && seal_devin devin-deep
  start_own own-review "$CLAUDE_MODEL" "$prompt_review"
  launch_devin devin-review "$DEVIN_MODEL"
  if [ $deep -eq 1 ]; then
    start_own own-security "$CLAUDE_MODEL" "$prompt_security"
    start_own own-review-fable "$CLAUDE_DEEP_MODEL" "$prompt_review"
    launch_devin devin-deep "$DEVIN_DEEP_MODEL"
  fi
fi

# レビュアーが 1 つも起動できなければ失敗。ここで 0 を返すと「レビュー済み」として突合へ進んでしまう。
if [ -z "$(printf '%s' "$names" | tr -d '[:space:]')" ]; then
  echo "NO REVIEWER STARTED（claude/devin/codex が見つからないか無効化されている）" >> "$status"
  cat "$status"; exit 1
fi

# ---- Devin の結果を確かめ、使えなければ Codex に切り替える ----
# 失敗・タイムアウト・空の出力・別のモデルで動いた Devin の出力は、レビュアーの結果として数えない
# （<名前>.failed.* に移す。gate.py は <名前>.md を結果として読み、FALLBACK の行で切り替え先の Codex を数える。
# <名前>.failed.md に段の行があれば、捨てた実行の指摘として自動の項目にする）
# Devin が終わった時点で（ほかのレビュアーの終わりを待たずに）確かめ、使えなければすぐ Codex を起動する
# （--deep で devin-review が早く失敗しても、切り替え先を devin-deep の終わりまで待たせない。42 周目の指摘）
redact_opt=(); [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && redact_opt=(--allow-missing)   # ダミー実行では認証のファイルが無くてよい
# 名前と PID は同じ位置で詰める（中断の処理が位置で対応させるため）。<名前>
drop_reviewer() {
  local d="$1" n k="" kp="" p
  set -- $pids
  for n in $names; do
    p="${1:-}"; [ $# -gt 0 ] && shift
    [ "$n" = "$d" ] && continue
    k="$k $n"; kp="$kp $p"
  done
  names="$k"; pids="$kp"
}
# 終わった Devin を確かめる。使えなければ names・pids から外して Codex を起動し、起動したものを settle_new_n・settle_new_p に
# 入れる（呼び出した wait_group が続けて待つ）。<名前> <pid>
settle_new_n=""; settle_new_p=""
devin_settle() {
  local n="$1" p="$2" dd do_ cb a rr dreal cr empty why x nb pb
  local sfa=()
  settle_new_n=""; settle_new_p=""
  reap_devin_pg "$p"   # 検査の前に、グループの残りを止める（検査の後に書き足させない）
  # 生の出力は一時フォルダにある。認証の値を伏せてから出力先へ移す（仕込まれた指示で読ませて書かせる経路）
  eval "dd=\${dvd_$(vn "$n"):-}"
  eval "do_=\${dvo_$(vn "$n"):-}"   # 標準出力・標準エラーの置き場（Devin が書けないフォルダ）
  [ -n "$do_" ] || do_="$out/.devin-no-output.$n"   # 置き場が無ければ（起動していない）、無いファイルとして空の出力にする
  # Devin が一時フォルダの認証のファイル（起動前の写し）を、違う中身に置き換えていたら、知らせるだけにする（値は出さない）。
  # 本物には書き戻さない（Devin の認証は長く使う API キーで、回るトークンではない。書き戻しは、書きかけのファイルの取り込み・
  # 漏れの照合との形式の食い違い・同時に書く者との競合を招いた。2026-12-08 に決めた）
  if [ -n "$dd" ] && [ -f "$dd/data/devin/credentials.toml" ] && [ ! -L "$dd/data/devin/credentials.toml" ]; then
    eval "cb=\${dvcb_$(vn "$n"):-}"
    if [ -z "$cb" ] || ! cmp -s "$cb" "$dd/data/devin/credentials.toml"; then
      echo "WARN $n Devin が認証のファイルを別の中身に置き換えた（本物には書き戻さない。devin auth status で確かめ、通らなければ devin auth login をやり直す）" >> "$status"
    fi
  fi
  sfa=(); while IFS= read -r -d '' a; do sfa+=("$a"); done < <(devin_secret_args0 "$n")
  rr=0; "$py" -I "$gate_py" devin-redact ${redact_opt[@]+"${redact_opt[@]}"} "${sfa[@]}" "$do_/$n.md" "$do_/$n.err" 2>/dev/null || rr=$?
  # 道具の呼び出しで認証のファイルを開こうとした跡（伏せ字は完全一致だけなので、base64 などの形は見つけられない）。
  # export が無い・読めない・道具の呼び出しが見つからない（タイムアウトや異常終了で途中で切れた）ときは確かめられない
  # データのディレクトリ（一時フォルダの data と本物の devin のデータ。リンクを解決した形も）を指す呼び出しと、
  # export のどこか（道具の出力を含む）に認証の値そのものがあることも跡にする（ファイル名を含まない grep などで読ませる経路）
  dreal="$(cd "$dd" 2>/dev/null && pwd -P)"
  cr=0; "$py" -I "$gate_py" devin-models --export "$dd/$n.export.json" --creds-name data/devin/credentials.toml --creds-name creds-before.toml \
    --creds-name "$dd/data" --creds-name "${dreal:-$dd}/data" --creds-name "$devin_data_real/devin" \
    "${sfa[@]}" ${redact_opt[@]+"${redact_opt[@]}"} >/dev/null 2>&1 || cr=$?
  if [ $rr -ne 0 ] || [ $cr -ne 0 ]; then
    # 認証に触れたか、伏せたことを確かめられない出力は、出力先に移さずに消す（.failed.md も作らない）。status には理由だけ
    empty=0; grep -q '[^[:space:]]' "$do_/$n.md" 2>/dev/null || empty=1
    # 本文は残さないが、段の数（High を見つけたこと）は status に残す（gate.py が discarded: の自動の項目にする）
    [ $empty -eq 0 ] && echo "DISCARDED $n $("$py" -I "$gate_py" devin-count --file "$do_/$n.md" 2>/dev/null || echo 'high=0 medium=0 low=0 malformed=1 uncounted')" >> "$status"
    rm -f "$do_/$n.md" "$do_/$n.err"; rm -f "$out/$n.md" "$out/$n.err"
    if [ $rr -eq 3 ]; then why="出力に Devin の認証の中身があった（出力は残さない）"
    elif [ $rr -ne 0 ]; then why="伏せ字を確かめられない（出力は残さない）"
    elif [ $cr -eq 4 ]; then why="会話の記録に認証のファイルを開こうとした跡がある（出力は残さない）"
    else
      why="会話の記録（export）が無いか読めず、認証のファイルに触れたかを確かめられない（出力は残さない）"
      if is_timed_out "$n"; then why="タイムアウト（$(limit_of "$n") 秒）。$why"
      elif is_failed "$n"; then why="非ゼロ終了。$why"
      elif [ $empty -eq 1 ]; then why="空の出力。$why"; fi
    fi
  else
    for x in md err; do
      if [ -f "$do_/$n.$x" ] && [ ! -L "$do_/$n.$x" ]; then mv -f "$do_/$n.$x" "$out/$n.$x" 2>/dev/null || { rm -f "$out/$n.$x"; : > "$out/$n.$x"; }; else : > "$out/$n.$x"; fi
    done
    why="$(devin_check "$n")"
  fi
  rm -f "$dd/$n.export.json"   # 会話の記録（木の外のファイルの中身も入りうる）は読み終えたらすぐ消す
  [ -z "$why" ] && return 0
  for x in md err; do
    if [ -e "$out/$n.$x" ]; then mv -f "$out/$n.$x" "$out/$n.failed.$x" 2>/dev/null || rm -f "$out/$n.$x"; fi
  done
  timed_out="$(printf ' %s ' "$timed_out" | sed "s/ $n / /g")"
  failed="$(printf ' %s ' "$failed" | sed "s/ $n / /g")"
  drop_reviewer "$n"
  pb="$pids"; nb="$names"
  devin_fallback_line "$n" "$why"; devin_fallback_start "$n"
  settle_new_p="${pids#"$pb"}"; settle_new_n="${names#"$nb"}"
}
wait_group() {
  local gp="$1" gn="$2" alive p n i lim t0 ta v now sd do_
  while :; do
    alive=0; now="$(date +%s)"; set -- $gp; i=1
    for n in $gn; do
      eval "p=\${$i}"; i=$((i + 1)); v="$(vn "$n")"
      # 回収したもの（Devin も、それ以外も）は終わったものとして扱う（空いた PID を kill -0 で尋ねない）
      eval "sd=\${waited_$v:-}"
      if [ -n "$sd" ] || ! kill -0 "$p" 2>/dev/null; then
        case "$n" in
          devin-*)
            reap_devin_pg "$p"
            # 終わった Devin は、ほかのレビュアーを待たずにその場で確かめ、使えなければ切り替え先をすぐ起動して
            # この組で続けて待つ（42 周目の指摘）
            # その場で確かめるのは、失敗・タイムアウト・空の出力のときだけ（軽い確かめで切り替えが決まる）。結果を使えそうな
            # ときの作業コピーのハッシュの比較は、組の全員が終わった後に回す（その間、ほかのレビュアーの上限の時間を
            # 見張れなくなるため。43 周目の指摘）
            eval "sd=\${waited_$v:-}"
            if [ -z "$sd" ]; then
              eval "waited_$v=1"
              wait "$p" 2>/dev/null || failed="$failed $n"; mark_reaped "$p"
              eval "do_=\${dvo_$v:-}"
              if is_failed "$n" || is_timed_out "$n" || ! grep -q '[^[:space:]]' "${do_:-/nonexistent}/$n.md" 2>/dev/null; then
                eval "settled_$v=1"
                devin_settle "$n" "$p"
                if [ -n "$(printf '%s' "$settle_new_n" | tr -d '[:space:]')" ]; then
                  gp="$gp $settle_new_p"; gn="$gn $settle_new_n"; alive=1
                fi
              fi
            fi ;;
          *)
            # Devin 以外も、終わりを見たらその場で待ち終える。空いた PID を次の見回りで kill -0 で尋ねると、使い回された
            # 別のプロセスを生きているとみなし、上限で TERM・KILL を送りうる（54 周目の指摘）
            if [ -z "$sd" ]; then
              eval "waited_$v=1"
              wait "$p" 2>/dev/null || failed="$failed $n"; mark_reaped "$p"
            fi ;;
        esac
        continue
      fi
      limit_tick "$p" "$n" "$now" || continue
      alive=1
    done
    [ $alive -eq 0 ] && break
    sleep 1
  done
  local np="" nn=""
  set -- $gp; i=1
  for n in $gn; do
    eval "p=\${$i}"; i=$((i + 1))
    eval "sd=\${settled_$(vn "$n"):-}"
    [ -n "$sd" ] && continue   # 確かめた Devin は、終わったときに待ち終えている
    eval "sd=\${waited_$(vn "$n"):-}"
    if [ -n "$sd" ]; then :   # 終わりを見たものは待ち終えている（Devin の確かめは下で行う）
    elif wait "$p" 2>/dev/null; then mark_reaped "$p"; else failed="$failed $n"; mark_reaped "$p"; fi
    case "$n" in
      devin-*)
        # 上の見回りで終わりを見なかった Devin（SIGKILL で止めた直後に組の全員が終わったなど）も、ここで確かめる
        eval "settled_$(vn "$n")=1"
        reap_devin_pg "$p"
        devin_settle "$n" "$p"
        np="$np $settle_new_p"; nn="$nn $settle_new_n" ;;
    esac
  done
  elapsed=$(( $(date +%s) - run_t0 ))
  # ここで起動した切り替え先も待つ
  [ -n "$(printf '%s' "$nn" | tr -d '[:space:]')" ] && wait_group "$np" "$nn"
  return 0
}
wait_group "$pids" "$names"
cleanup_devin   # 残ったプロセスを止めてから、作業コピーと一時フォルダ（export を含む）を消す
# Devin を使えず（起動の前でも後でも）、切り替え先の Codex も起動できなければ、この run は失敗
[ $fb_fail -eq 1 ] && rc_all=1


# ---- 後処理 ----
# Codex は -o の最終回答を正とし、stdout ログは .log に退避
post_codex() {
  local n="$1"
  case "$n" in codex-*) ;; *) return 0 ;; esac
  if [ -f "$out/$n.last" ]; then
    mv "$out/$n.md" "$out/$n.log" 2>/dev/null || true
    mv "$out/$n.last" "$out/$n.md"
    : > "$out/$n.used-o"
  fi
}
for n in $names; do post_codex "$n"; done

# 1 本だけを単独で回し直す。初回と同じタイムアウトを適用し、結果を返す（0 = 正常、1 = 失敗、2 = タイムアウト）。
# 同期実行 + `|| true` だと、途中まで出力して落ちた再試行が ok 扱いになり、応答待ちで止まるとゲート全体が戻らない。
rerun_one() {
  local n="$1" why="$2" rp re=0 rc=0
  if [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "${AI_REVIEW_DRY_FAIL_RETRY:-0}" = "1" ] && dry_fail_mode "$n" >/dev/null; then
    ( dry_fail "$n" ) &
  elif [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "${AI_REVIEW_DRY_FAIL_RETRY:-0}" = "empty" ] && dry_fail_mode "$n" >/dev/null; then
    ( : > "$out/$n.md" ) &  # 回し直しが終了コード 0・空の出力で終わる
  elif [ "${AI_REVIEW_DRY_RUN:-0}" = "1" ] && [ "${AI_REVIEW_DRY_EMPTY:-0}" != "1" ]; then
    ( dry_write "$n" ) &
  else
    has_cmd "$n" || return 1
    # --local の Codex の回し直しも、最初の起動の後に作業ツリーへ足された秘密情報を確かめ直す（33 周目の指摘）
    if [ "$mode" = "local" ]; then
      case "$n" in codex-*) local_codex_recheck "$n" "回し直しの Codex を起動しない" || { fb_fail=1; return 1; } ;; esac
    fi
    # 隔離しない branch のレビューの回し直しも、HEAD が動いていたら Codex を起動しない（40 周目の指摘）
    case "$n" in codex-*) branch_head_same "$n" || { fb_fail=1; return 1; } ;; esac
    local retry_cmd=() v
    v="$(vn "$n")"
    eval "retry_cmd=(\"\${cmd_$v[@]}\")"
    [ ${#retry_cmd[@]} -gt 0 ] || return 1
    # 前回の -o の印・最終回答を残すと、再実行が -o を書かずに終わっても stdout のログが ok になる
    rm -f "$out/$n.used-o" "$out/$n.last"
    ( cd "$run_cwd" && exec "${retry_cmd[@]}" < /dev/null > "$out/$n.md" 2>> "$out/$n.err" ) &
  fi
  rp=$!; retry_pid="$rp"
  echo "retry $n pid=$rp ($why) $(date +%H:%M:%S)" >> "$status"
  while kill -0 "$rp" 2>/dev/null; do
    if [ "$re" -ge "$timeout_sec" ]; then
      kill "$rp" 2>/dev/null; sleep 2; kill -9 "$rp" 2>/dev/null
      echo "TIMEOUT retry $n after ${timeout_sec}s" >> "$status"; rc=2; break
    fi
    sleep 3; re=$((re + 3))
  done
  if wait "$rp" 2>/dev/null; then :; else [ $rc -eq 2 ] || rc=1; fi
  retry_pid=""
  # Codex は -o の最終回答を正とするため、退避を再適用する（マーカーが無いと成功した再試行を捨てる）
  post_codex "$n"
  return $rc
}

# タイムアウトした側は、途中まで書かれた .md が残っていても完成品ではない。
# 部分的な出力を「レビュー済み」として突合に使わないよう退避する。
for n in $names; do
  if is_timed_out "$n" && [ -s "$out/$n.md" ]; then
    mv "$out/$n.md" "$out/$n.partial.md" 2>/dev/null || true
    : > "$out/$n.md"
    echo "PARTIAL $n を $n.partial.md へ退避（タイムアウトのため未完成）" >> "$status"
  fi
done

# Codex の「混み合い」（Selected model is at capacity）は外のサービスの一時的な失敗なので、
# 少し待って 1 回だけ単独で回し直す（2026-10-12 の測定で 2 回起きた。待ち時間は AI_REVIEW_CAPACITY_WAIT 秒）
for n in $names; do
  case "$n" in codex-*) ;; *) continue ;; esac
  is_failed "$n" || continue
  is_timed_out "$n" && continue  # タイムアウトは混み合いの回し直しの対象にしない（通っても TIMEOUT として捨てられる）
  # Codex のエラー行の形だけを見る（別の失敗の出力に「at capacity」という語が混ざっても待たない）
  # grep -q は一致した時点で抜け、pipefail の下では tail の SIGPIPE で偽になりうるので、全部を読ませる
  tail -n 20 "$out/$n.err" 2>/dev/null | grep -E '^(ERROR|error)[: ].*Selected model is at capacity' >/dev/null || continue
  sleep "${AI_REVIEW_CAPACITY_WAIT:-60}"
  failed="$(printf ' %s ' "$failed" | sed "s/ $n / /g")"
  capacity_retried="${capacity_retried:-} $n"  # 空出力の回し直しを重ねない（回し直しは 1 回だけ）
  rerun_one "$n" "Codex の混み合い: 待ってから単独で再実行"; rc=$?
  [ $rc -eq 2 ] && timed_out="$timed_out $n"
  [ $rc -eq 1 ] && failed="$failed $n"
done

# 空出力は単独で 1 回だけ回し直す。
# 並列で同じ作業ツリーの npm test / next build を走らせると .next/ 等で衝突して片方が黙って
# 終了することがある（2026-09-11 に実測。単独実行なら同じコマンドが正常に完走する）。ここで直列に取り直す。
for n in $names; do
  if is_timed_out "$n" || is_failed "$n"; then continue; fi
  case " ${capacity_retried:-} " in *" $n "*)
    # 混み合いで回し直したものが空で終わったら、もう回さずに失敗にする
    [ -s "$out/$n.md" ] || failed="$failed $n"; continue ;; esac
  case "$n" in devin-*) continue ;; esac   # Devin は回し直さない（空なら上で Codex に切り替え済み）
  if [ ! -s "$out/$n.md" ] && has_cmd "$n"; then
    rerun_one "$n" "空出力: 並列衝突とみなし単独で再実行"; rc=$?
    [ $rc -eq 2 ] && timed_out="$timed_out $n"
    [ $rc -eq 1 ] && failed="$failed $n"
  fi
done

# ---- 判定表の検査（自前観点のみ）----
# v2・v3 の試作で、判定表から脆弱なファイルの行が 1 件抜ける書き漏れが毎回のように起きた（ai-review-deep-plan.md）。
# 欠けていれば 1 回だけ単独で回し直し、それでも欠けたファイルは <名前>.missing.txt に残す。
# 再実行が失敗・タイムアウト・空なら、初回の出力に戻して初回の欠けを残す（初回は完走しているので失敗扱いにしない）。
table_missing() { "$py" -I "$gate_py" table-check --output "$out/$1.md" --files "$changed"; }
for n in $names; do
  case "$n" in own-*) ;; *) continue ;; esac
  if is_timed_out "$n" || is_failed "$n" || [ ! -s "$out/$n.md" ]; then continue; fi
  if [ ! -s "$changed" ]; then
    echo "WARN: 変更ファイルの一覧が空のため $n の判定表を検査しない" >> "$status"; continue
  fi
  miss="$(table_missing "$n")"
  [ -n "$miss" ] || { echo "table ok $n" >> "$status"; continue; }
  echo "TABLE-MISSING $n $(printf '%s\n' "$miss" | wc -l | tr -d ' ') 件（1 回だけ単独で再実行）" >> "$status"
  cp "$out/$n.md" "$out/$n.attempt1.md"
  rerun_one "$n" "判定表の欠け"; rc=$?
  if [ $rc -ne 0 ] || ! grep -q '[^[:space:]]' "$out/$n.md" 2>/dev/null; then
    [ -s "$out/$n.md" ] && mv "$out/$n.md" "$out/$n.retry-partial.md"
    cp "$out/$n.attempt1.md" "$out/$n.md"
    echo "WARN: $n の再実行が完了しなかったため初回の出力を使う" >> "$status"
  else
    miss="$(table_missing "$n")"
  fi
  if [ -n "$miss" ]; then
    printf '%s\n' "$miss" > "$out/$n.missing.txt"
    echo "TABLE-INCOMPLETE $n $(printf '%s\n' "$miss" | wc -l | tr -d ' ') 件（判定なし（要確認）として MUST-ADDRESS にする）" >> "$status"
  else
    echo "table ok $n (再実行後)" >> "$status"
  fi
done

# 隔離しない branch のレビューで、Codex が動いている間に HEAD が動いていたら、その結果を使わない（判定していないコミットを
# 読んだかもしれない。起動の前の確認は branch_head_same。41 周目の指摘）
head_moved_during=0
if [ "$mode" != "local" ] && [ -z "$wt" ] && [ -n "$reviewed_sha" ] \
    && [ "$(git -C "$run_cwd" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)" != "$reviewed_sha" ]; then
  head_moved_during=1
  echo "WARN: 隔離せずに元の作業ツリーで動いている間に HEAD が動いた（Codex の結果を使わない。記録もレビューした SHA と HEAD の違いで拒まれる）" >> "$status"
fi
for n in $names; do
  if [ "$head_moved_during" = 1 ] && case "$n" in codex-*) true ;; *) false ;; esac; then
    [ -s "$out/$n.md" ] && { mv "$out/$n.md" "$out/$n.partial.md" 2>/dev/null || true; : > "$out/$n.md"; }
    echo "FAILED $n (隔離せずに動いている間に HEAD が動いた。判定していないコミットを読んだかもしれないので、結果を使わない。$n.partial.md は参考のみ)" >> "$status"; rc_all=1
  elif is_timed_out "$n"; then
    # 再実行がタイムアウトしたときの書きかけも、完成品として突合に使わせない
    [ -s "$out/$n.md" ] && { mv "$out/$n.md" "$out/$n.partial.md" 2>/dev/null || true; : > "$out/$n.md"; }
    echo "TIMEOUT $n (未完成。$n.partial.md に途中出力があれば参考のみ)" >> "$status"; rc_all=1
  elif is_failed "$n"; then
    # 途中まで出力があっても完成品ではない。突合に使わせない。
    [ -s "$out/$n.md" ] && { mv "$out/$n.md" "$out/$n.partial.md" 2>/dev/null || true; : > "$out/$n.md"; }
    # gpt-6.2-* を古い Codex CLI で呼ぶと model_not_found で落ちる。出し方（JSON・改行入り・平文・色付き）は版で
    # 違うので、エラー出力の末尾のどこかにあれば書き添える。レビュー中のログに同じ語が出ることもあるので、
    # 原因とは断定せず「語がある」という事実と、そうだった場合の手当てだけを書く
    if case "$n" in codex-*) true ;; *) false ;; esac \
      && tail -n 50 "$out/$n.err" 2>/dev/null | grep -iE 'model_not_found|model is not supported' >/dev/null; then
      echo "FAILED $n (非ゼロ終了。$n.err 参照。途中出力は $n.partial.md。エラー出力にモデルを使えないことを示す語（model_not_found か model is not supported）がある: モデルを使えなかったのなら、gpt-6.2-* は Codex CLI $CODEX_MIN_VERSION 以上が要る。codex --version が古ければ更新し、新しければアカウントでそのモデルを使えるかを確かめる)" >> "$status"; rc_all=1
    else
      echo "FAILED $n (非ゼロ終了。$n.err 参照。途中出力は $n.partial.md)" >> "$status"; rc_all=1
    fi
  elif case "$n" in codex-*) [ ! -f "$out/$n.used-o" ] ;; *) false ;; esac; then
    # Codex は -o の最終回答が正。stdout の進捗ログだけが残った状態を ok にしない。
    [ -s "$out/$n.md" ] && { mv "$out/$n.md" "$out/$n.partial.md" 2>/dev/null || true; : > "$out/$n.md"; }
    echo "FAILED $n (-o の最終回答が書かれていない。$n.partial.md は stdout ログ)" >> "$status"; rc_all=1
  elif grep -q '[^[:space:]]' "$out/$n.md" 2>/dev/null; then
    echo "ok $n $(wc -l < "$out/$n.md" | tr -d ' ') lines $(date +%H:%M:%S)" >> "$status"
  else
    echo "EMPTY $n (see $n.err)" >> "$status"; rc_all=1
  fi
done
echo "elapsed=${elapsed}s base=$base mode=$mode deep=$deep security=$security isolated=$([ -n "$wt" ] && echo yes || echo no)" >> "$status"
[ -n "${sha_file:-}" ] && printf '%s\n' "$reviewed_sha" > "$sha_file"
# 実際に使った比較範囲の起点（merge-base）も残す。record は origin/HEAD との merge-base と一致しなければ拒む
# （--base HEAD のように範囲を狭めて、未レビューのコミットを通さない）
if [ -n "${sha_file:-}" ] && [ "$mode" != "local" ] && [ -n "$base" ]; then
  git -C "$repo_top" merge-base "${base_sha:-$base}" "$reviewed_sha" > "$base_file" 2>/dev/null || true
fi
cat "$status"
exit $rc_all
