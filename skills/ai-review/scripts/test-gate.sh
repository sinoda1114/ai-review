#!/usr/bin/env bash
# /ai-review v3 のゲート判定の回帰テスト（DESIGN-v3.md）。
# AI_REVIEW_DRY_RUN=1 とフィクスチャだけを使い、実モデルは呼ばない。十数秒で終わる。
#   使い方: scripts/test-gate.sh
# run-reviews.sh / record-gate.sh / resolve-item.sh / gate.py / hooks/pre-push を直したら通すこと。
set -u
here="$(cd "$(dirname "$0")" && pwd)"
RR="$here/run-reviews.sh"; RG="$here/record-gate.sh"; RI="$here/resolve-item.sh"; GP="$here/gate.py"
HOOK="$here/../hooks/pre-push"
for f in "$RR" "$RG" "$RI" "$GP" "$HOOK"; do [ -f "$f" ] || { echo "見つからない: $f" >&2; exit 2; }; done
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
    python3 -I "$here/gate.py" devin-tmp-check --path "$b" >/dev/null 2>&1 && { printf '%s' "${b%/}"; return 0; }
  done
  return 1
}
tmp_base="$(safe_tmp_base)" || { echo "祖先まで安全な一時領域が見つからない（TMPDIR を利用者専用の場所にする）" >&2; exit 2; }
T="$(mktemp -d "$tmp_base/gate-test.XXXXXX")" && [ -n "$T" ] && [ -d "$T" ] || { echo "mktemp 失敗" >&2; exit 2; }
mkdir -m 700 "$T/tmp" && export TMPDIR="$T/tmp" || { echo "一時領域を作れない" >&2; exit 2; }
trap '[ -n "${KEEP:-}" ] || rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ echo "  PASS $1"; pass=$((pass+1)); }
ng(){ echo "  FAIL $1"; fail=$((fail+1)); }
G(){ git -c user.email=t@t -c user.name=t "$@"; }
die(){ echo "準備に失敗: $1" >&2; exit 2; }
P(){ G push -q --no-verify "$@" 2>/dev/null; }
unset AI_REVIEW_BYPASS AI_REVIEW_DRY_TABLE_MISSING AI_REVIEW_DRY_VERDICT AI_REVIEW_DRY_CODEX AI_REVIEW_DRY_DEVIN AI_REVIEW_DRY_EMPTY AI_REVIEW_DRY_FAIL AI_REVIEW_DRY_FAIL_RETRY
export AI_REVIEW_DRY_SLEEP=0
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
# ダミーのタイムアウトの子（sleep <HANG>）の秒数。実行ごとに変え、並行する別のテストの子を巻き込まない
HANG=$((7000000 + $$)); export AI_REVIEW_DRY_HANG=$HANG

G init -q --bare -b main "$T/origin.git" || die "bare リポジトリ"
G clone -q "$T/origin.git" "$T/repo" 2>/dev/null || die "clone"
cd "$T/repo" || die "cd"
echo base > a.txt; G add -A; G commit -qm base; P origin HEAD:main || die "push"
G fetch -q origin && G remote set-head origin main >/dev/null || die "origin/HEAD の設定"
# この端末に入っている pre-push（グローバルの core.hooksPath）に左右されないよう、テスト用のリポジトリでは今のフックを使う
mkdir -p "$T/hooks" && cp "$HOOK" "$T/hooks/pre-push" && chmod +x "$T/hooks/pre-push"
printf '[core]\n\thooksPath = %s\n' "$T/hooks" > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig"
G checkout -q -b feat
mkdir -p src/auth; echo 'x' > src/app.js; echo 'y' > src/auth/login.js; G add -A; G commit -qm change
run(){ AI_REVIEW_DRY_RUN=1 bash "$RR" "$@" >/dev/null 2>&1; }
# pre-push を今の HEAD の push として呼ぶ。終了コードを返す
hook(){ printf 'refs/heads/feat %s refs/heads/feat %s\n' "$(git rev-parse HEAD)" 0000000000000000000000000000000000000000 | AI_REVIEW_ALLOW_DRY=1 bash "$HOOK" origin "$T/origin.git" >"$T/hook.out" 2>&1; }
hook_nodry(){ printf 'refs/heads/feat %s refs/heads/feat %s\n' "$(git rev-parse HEAD)" 0000000000000000000000000000000000000000 | bash "$HOOK" origin "$T/origin.git" >"$T/hook.out" 2>&1; }
latest="$(git rev-parse --absolute-git-dir)/ai-review/latest.json"   # 記録は git のディレクトリの中（reports-guard.sh の record_file）
export LATEST="$latest"
# 制御端末なしで動かす（端末から test-gate.sh を回しても /dev/tty の入力待ちで止まらないように）
notty(){ python3 -c 'import subprocess,sys; sys.exit(subprocess.run(sys.argv[1:], stdin=subprocess.DEVNULL, start_new_session=True).returncode)' "$@"; }
# 疑似端末で 1 行を打ち込んでコマンドを動かす（人の承認のテスト用。macOS の script はパイプの入力を渡せない）
tty_run(){ python3 - "$@" <<'PY'
import os, pty, sys, time
line, cmd = sys.argv[1], sys.argv[2:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
time.sleep(0.5); os.write(fd, (line + "\n").encode())
while True:
    try:
        if not os.read(fd, 1024): break
    except OSError:
        break
_, st = os.waitpid(pid, 0)
sys.exit(os.waitstatus_to_exitcode(st))
PY
}
jget(){ python3 -c 'import json,sys; d=json.load(open(sys.argv[1]));
for k in sys.argv[2].split("."):
    d = d[int(k)] if isinstance(d, list) else d.get(k)
print(json.dumps(d) if isinstance(d,(dict,list,bool)) or d is None else d)' "$latest" "$1"; }
# 項目のフィクスチャを書き、そのパスを返す。毎回別のファイルにする（同じファイルだと後の呼び出しが前の項目を
# 上書きする。$(...) の中で呼ぶのでカウンタは使えない）
items(){ local f; f="$(mktemp "$T/items.XXXXXX")" || exit 2; printf '%s' "$1" > "$f"; echo "$f"; }

echo "1. ダミー実行（AI_REVIEW_DRY_RUN=1）"
run --out .review-reports/r1; rc=$?
[ $rc -eq 0 ] && ok "通常モードが正常終了する" || ng "rc=$rc"
n="$(grep -c '^started ' .review-reports/r1/status.txt)"
[ "$n" = "2" ] && ok "通常は 2 本（own-review と devin-review）" || ng "起動数=$n"
grep -q '^started devin-review ' .review-reports/r1/status.txt && ! grep -q '^started codex' .review-reports/r1/status.txt && ok "毎回のもう 1 本は Devin（Codex は起動しない）" || ng "既定のレビュアー: $(grep '^started' .review-reports/r1/status.txt)"
run --out .review-reports/r1c --no-devin
grep -q -- '--model claude-opus-5-5 --effort high' .review-reports/r1/own-review.md && ok "own-review は claude-opus-5-5 / high" || ng "own-review のモデル"
grep -q -- '--permission-mode dontAsk ' .review-reports/r1/own-review.md && grep -q -- '--allowedTools Read,Grep,Glob,Bash(git diff:\*),' .review-reports/r1/own-review.md && ok "道具は読み取り + 読み取り系の git に絞り、それ以外は dontAsk で拒否" || ng "道具の制限"
grep -q 'Bash(git:\*)\|Bash(git grep' .review-reports/r1/own-review.md && ng "git 全体（または git grep）を許している" || ok "git 全体・git grep は許さない（git -c での任意実行を塞ぐ）"
grep -q -- "Bash(git \*--contents\*)" .review-reports/r1/own-review.md && ok "git blame --contents（リポジトリ外の読み取り）を拒む" || ng "--contents の拒否"
grep -q -- "--setting-sources  --safe-mode --strict-mcp-config" .review-reports/r1/own-review.md && ok "ユーザー・プロジェクトの設定（allow・フック・CLAUDE.md）と MCP を読ませない" || ng "設定の隔離"
grep -q -- "--disallowedTools .*Bash(git \*--output\*)" .review-reports/r1/own-review.md && ok "git の --output（ファイル書き込み）を位置に関係なく拒む" || ng "--output の拒否"
grep -q -- '-m gpt-6.2-sol -c model_reasoning_effort="high"' .review-reports/r1c/codex-review.md && ok "codex-review は gpt-6.2-sol / high の純正 review（独自の指示なし）" || ng "codex のモデル"
grep -q -- "exec review --ignore-user-config --base $(git rev-parse origin/main) --skip-git-repo-check" .review-reports/r1c/codex-review.md && ok "Codex に比較元を渡す（秘密情報の判定と同じ SHA）" || ng "codex の比較元: $(grep -o 'exec review --ignore-user-config --base [^ ]*' .review-reports/r1c/codex-review.md)"
grep -q -- '-c notify=\[\]' .review-reports/r1c/codex-review.md && grep -q -- 'review --ignore-user-config ' .review-reports/r1c/codex-review.md && ok "Codex のプロジェクト設定（notify）を打ち消し、利用者の config.toml を読ませない" || ng "codex の設定の打ち消し"
grep -q -- '-c project_doc_max_bytes=0' .review-reports/r1c/codex-review.md && ok "Codex にレビュー対象の AGENTS.md を読ませない（指示で指摘を消されないように）" || ng "AGENTS.md を読ませない設定が無い"
[ -f .review-reports/r1/code-review.md ] && ng "v2 の /code-review を起動した" || ok "ECC の /code-review を使わない"
grep -q '/code-review\|/security-review' .review-reports/r1/own-review.md && ng "スラッシュコマンドを渡した" || ok "スラッシュコマンドではなく本文を渡す"

echo "2. プロンプトの組み立て"
pr=.review-reports/r1/own-review.prompt.md
head -1 "$pr" | grep -q '^---$' && ng "frontmatter が残った" || ok "frontmatter を外す"
grep -q 'description:' "$pr" && ng "frontmatter の中身が残った" || ok "frontmatter の中身も残らない"
grep -q '\$ARGUMENTS' "$pr" && ng "\$ARGUMENTS が残った" || ok "\$ARGUMENTS を置き換える"
# 比較元は、変更ファイルの一覧・秘密情報の判定・記録と同じく、起動時に解決した SHA で渡す（名前は括弧で添える。35 周目の指摘）
grep -qx "比較範囲: $(git rev-parse origin/main)...HEAD の差分（origin/main）" "$pr" && ok "branch モードの対象行（起動時に解決した比較元の SHA）" || ng "対象行: $(grep '比較範囲' "$pr")"
grep -q '^#* 4.4 結論' "$pr" && ok "本文はそのまま（結論の節がある）" || ng "本文が欠けた"
echo z > c.txt
run --out .review-reports/r1l --local
run --out .review-reports/r1lc --local --no-devin
grep -qx '対象: 未コミットの変更（ステージ済み・未ステージ・未追跡）' .review-reports/r1l/own-review.prompt.md && ok "--local の対象行" || ng "--local の対象行"
grep -q -- 'exec review --ignore-user-config --uncommitted' .review-reports/r1lc/codex-review.md && ok "--local の Codex は --uncommitted" || ng "--local の codex"
# ChatGPT の連携ツール（mcp__codex_apps__。gmail・github など）は Codex 本体が呼ぶのでサンドボックスの外にある。
# --ignore-user-config でも提示されるので、--local と branch のどちらの Codex にも --disable apps を渡す（30 周目の追加）
grep -q -- '--uncommitted .* --disable apps' .review-reports/r1lc/codex-review.md && grep -q -- '--base .* --disable apps' .review-reports/r1c/codex-review.md && ok "Codex の連携ツール（apps）を --local と branch のどちらでも切る" || ng "--disable apps: $(grep -o 'exec review.*' .review-reports/r1lc/codex-review.md | head -1 | cut -c1-300)"
# 認証の保存方式は、--local と branch のどちらの起動でも -c で引き継ぐ
printf 'cli_auth_credentials_store = "keyring"\n' > "$CODEX_HOME/config.toml"
run --out .review-reports/r1lcs --local --no-devin; run --out .review-reports/r1cs --no-devin
rm -f "$CODEX_HOME/config.toml"
grep -q -- '--uncommitted .*-c shell_environment_policy.inherit="core" -c web_search="disabled" --ignore-rules --ephemeral' .review-reports/r1lcs/codex-review.md && grep -q -- '--uncommitted .*-c cli_auth_credentials_store="keyring"' .review-reports/r1lcs/codex-review.md && grep -q -- '--base .*-c cli_auth_credentials_store="keyring"' .review-reports/r1cs/codex-review.md && ok "認証の保存方式は、--local と branch のどちらの Codex にも -c で渡す" || ng "保存方式の引き継ぎ: $(grep -o 'exec review.*' .review-reports/r1lcs/codex-review.md | head -1 | cut -c1-300)"
grep -qx 'c.txt' .review-reports/r1l/changed-files.txt && ok "--local の変更ファイルに未追跡を含む" || ng "未追跡が一覧に無い"
: > empty.txt; printf '\n\n' > nl.txt
run --out .review-reports/r1e --local
grep -qx 'empty.txt' .review-reports/r1e/changed-files.txt && grep -qx 'nl.txt' .review-reports/r1e/changed-files.txt && ok "空・改行だけの未追跡ファイルも変更一覧に含める" || ng "空の未追跡が漏れる"
rm -f empty.txt nl.txt
rm -f c.txt

echo "3. --deep は 5 本を並列で起動する"
run --out .review-reports/r3 --deep; rc=$?
st=.review-reports/r3/status.txt
n="$(grep -c '^started ' "$st")"
[ "$n" = "5" ] && ok "5 本起動（rc=${rc}）" || ng "起動数=$n"
bad=""
for nm in own-review devin-review own-security own-review-fable devin-deep; do
  grep -q "^started $nm " "$st" && grep -q "^ok $nm " "$st" || bad="$bad $nm"
done
[ -z "$bad" ] && ok "5 本とも起動・完了（own-review / devin-review / own-security / own-review-fable / devin-deep）" || ng "起動・完了していない:$bad"
grep -q -- '--model swe-2-1-xhigh ' .review-reports/r3/devin-deep.dry.md && ok "2 人目の Devin は swe-2-1-xhigh" || ng "devin-deep のモデル"
run --out .review-reports/r3c --deep --no-devin
grep -q -- '--model claude-fable-5-2 --effort high' .review-reports/r3/own-review-fable.md && ok "2 人目の Claude は claude-fable-5-2 / high" || ng "fable のモデル"
grep -q -- '-m gpt-6.2-astra -c model_reasoning_effort="high"' .review-reports/r3c/codex-astra.md && ok "2 人目の Codex は gpt-6.2-astra / high" || ng "astra のモデル"
grep -q '^# セキュリティの深掘りレビュー' .review-reports/r3/own-security.prompt.md && ok "own-security は深掘りのプロンプト" || ng "own-security のプロンプト"
[ -f .review-reports/r3/deep.flag ] && ok "deep の印を残す" || ng "deep.flag なし"
AI_REVIEW_DRY_RUN=1 bash "$RR" --out .review-reports/rx --deep --security >/dev/null 2>&1 && ng "--deep と --security を併用できた" || ok "--deep と --security は併用しない"
run --out .review-reports/r3n --deep --no-codex
echo s > .env.local; G add -A; G commit -qm secret
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/r3sec >/dev/null 2>&1
grep -q '^started codex' .review-reports/r3sec/status.txt && ng "秘密情報を含む差分で Codex を起動した" || ok "escalation.json の secret_paths があれば Codex を起動しない"
grep -q '^started devin\|^FALLBACK' .review-reports/r3sec/status.txt && ng "秘密情報を含む差分で Devin を起動した（または切り替えた）" || ok "秘密情報があれば Devin も起動せず、Codex への切り替えもしない"
grep -q '^UNAVAILABLE devin-review' .review-reports/r3sec/status.txt && ok "秘密情報で止めた Devin は UNAVAILABLE（未取得）として残す" || ng "r3sec: $(cat .review-reports/r3sec/status.txt)"
mkdir -p .codex; echo 'model_provider = "x"' > .codex/config.toml; G add -A; G commit -qm codexcfg
AI_REVIEW_DRY_RUN=1 bash "$RR" --out .review-reports/r3cx --no-devin >/dev/null 2>&1
grep -q '^started codex' .review-reports/r3cx/status.txt && ng "レビュー対象に .codex/ があるのに Codex を起動した" || ok "レビュー対象の木に .codex/ があれば Codex を起動しない"
grep -q '^UNAVAILABLE codex-review' .review-reports/r3cx/status.txt && ok "設定を理由に止めた Codex は UNAVAILABLE（未取得）として残す" || ng "止めた Codex が未取得にならない"
( cd src && AI_REVIEW_DRY_RUN=1 bash "$RR" --out ../.review-reports/r3cs --no-devin >/dev/null 2>&1 )
grep -q '^started codex' .review-reports/r3cs/status.txt && ng "サブディレクトリから起動すると直下の .codex/ を見逃した" || ok "サブディレクトリから起動しても、木の直下の .codex/ を検出する"

G rm -rq .codex; G commit -qm uncodex
mkdir -p src/deep/.codex src/deep/x; echo 'model_provider = "x"' > src/deep/.codex/config.toml; echo 1 > src/deep/x/f; G add -A; G commit -qm midcodex
( cd src/deep/x && AI_REVIEW_DRY_RUN=1 bash "$RR" --out ../../../.review-reports/r3cm --no-devin >/dev/null 2>&1 )
grep -q '^started codex' .review-reports/r3cm/status.txt && ng "途中の階層の .codex/ を見逃した" || ok "起動位置から木の直下までの途中の .codex/ も検出する"
G rm -rq src/deep; G commit -qm unmid
d="$T/fl-nf"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'UNAVAILABLE codex-review (codex not found)\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="unavailable:codex-review" for i in d["auto_items"]), d' 2>/dev/null && ok "codex が見つからない（UNAVAILABLE）ときも未取得の項目にし、1 人だけで PASS にしない" || ng "not found で PASS"
grep -q 'echo "UNAVAILABLE \$name (codex not found)"' "$RR" && ok "run-reviews.sh は未導入を UNAVAILABLE として status に書く" || ng "UNAVAILABLE を書かない"
# 比較元に共通の祖先が無いと escalation-check.sh は失敗する（孤立したブランチで再現）
G checkout -q --orphan lonely && G commit -qm lonely && G checkout -q feat
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/r3bad --base lonely >/dev/null 2>&1
grep -q 'WARN: escalation-check.sh が失敗' .review-reports/r3bad/status.txt || ng "準備: escalation-check.sh が失敗していない"
grep -q '^started codex\|^started devin' .review-reports/r3bad/status.txt && ng "秘密情報の判定ができないのに外部モデルを起動した" || ok "秘密情報の判定ができなければ Devin も Codex も起動しない（止める側）"
G rm -q .env.local; G commit -qm unsecret
[ "$(grep -c '^started ' .review-reports/r3n/status.txt)" = "3" ] && ok "--deep --no-codex は Claude の 3 本だけ" || ng "no-codex の起動数"
grep -q '^UNAVAILABLE devin-review' .review-reports/r3n/status.txt && grep -q '^UNAVAILABLE devin-deep' .review-reports/r3n/status.txt && ok "--no-codex を明示しても UNAVAILABLE（二重化の欠け）として残す" || ng "--no-codex が未取得にならない"
grep -q '^FALLBACK\|^started codex' .review-reports/r3n/status.txt && ng "--no-codex なのに Codex に切り替えた" || ok "--no-codex（外部モデルを止める）では Codex にも切り替えない"
printf 'x\n' > .review-reports/r3n/reviewed_base.security
run --out .review-reports/r3n
[ ! -e .review-reports/r3n/reviewed_base.security ] && ok "通常の実行は古い reviewed_base.* も消す" || ng "古い reviewed_base が残る"
mkdir -p "$T/reviewed_sha.dir"; run --out "$T/reviewed_sha.dir"
[ -f "$T/reviewed_sha.dir/reviewed_base.review" ] && ok "出力先のパスに reviewed_sha を含んでも reviewed_base を正しく書く" || ng "reviewed_base の書き出し先を誤った"
run --out .review-reports/r3 --security
[ -s .review-reports/r3/status.txt ] && [ -s .review-reports/r3/status-security.txt ] && ok "--security は通常の status.txt を消さない" || ng "status.txt が消えた"
[ -f .review-reports/r3/reviewed_sha.security ] && ok "--security も reviewed_sha を残す" || ng "reviewed_sha.security なし"
printf '#!/bin/sh\ntouch "%s/FAKE-ESC"\necho "{\\"escalate\\":false}"\n' "$T" > escalation-check.sh; chmod +x escalation-check.sh
echo '{"escalate":false,"reasons":[],"secret_paths":[]}' > "$T/stale.json"; mkdir -p .review-reports/r3e; cp "$T/stale.json" .review-reports/r3e/escalation.json
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/r3e >/dev/null 2>&1
[ ! -e "$T/FAKE-ESC" ] && ok "起動したディレクトリの escalation-check.sh を実行しない（同梱のものを使う）" || ng "リポジトリ側の escalation-check.sh を実行した"
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));assert d["escalate"] is True and any(r.startswith("A:path:src/auth") for r in d["reasons"])' .review-reports/r3e/escalation.json 2>/dev/null && ok "通常の実行は escalation.json を作り直す（古い escalate=false を使わない）" || ng "escalation.json: $(cat .review-reports/r3e/escalation.json)"
rm -f escalation-check.sh
bsha="$(git rev-parse origin/main)"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/r3b --base "$bsha" >/dev/null 2>&1
[ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("base"))' .review-reports/r3b/escalation.json 2>/dev/null)" = "$bsha" ] && ok "--base を昇格判定にも渡す" || ng "base: $(cat .review-reports/r3b/escalation.json)"
# 本文の理由を伏せる merge-secrets が 2 回とも失敗したら、伏せる前の判定を escalation.json として置かない（40 周目の指摘）
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real AI_REVIEW_DRY_FAIL_MERGE=1 bash "$RR" --out .review-reports/r3bm --base "$bsha" >/dev/null 2>&1
[ ! -e .review-reports/r3bm/escalation.json ] && ! ls .review-reports/r3bm/escalation.json.tmp.* >/dev/null 2>&1 && grep -q '^WARN: 本文の理由を伏せられなかった' .review-reports/r3bm/status.txt && ! grep -q '^started codex\|^started devin' .review-reports/r3bm/status.txt && ok "伏せる処理が 2 回とも失敗したら、伏せる前の判定を置かず、外部モデルも起動しない" || ng "r3bm: $(ls .review-reports/r3bm) $(cat .review-reports/r3bm/status.txt)"
# 既定の比較元からの追加の判定（escalation-default.json）は、秘密情報のパスだけを書く（範囲によっては秘密情報の
# ファイルの行が本文の理由に入るので、途中で止まっても run に本文を残さない。35・37 周目の指摘）
[ ! -e .review-reports/r3b/escalation-full.json ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert set(d) == {"secret_paths"}, d' .review-reports/r3b/escalation-default.json 2>/dev/null && ok "追加の秘密情報の判定は、秘密情報のパスだけを run に書く（本文の理由を書かない）" || ng "追加の判定: $(ls .review-reports/r3b) $(cat .review-reports/r3b/escalation-default.json 2>/dev/null)"

echo "4. 判定表の検査（フィクスチャ）"
printf 'src/app.js\nsrc/auth/login.js\nREADME.md\n' > "$T/files.txt"
cat > "$T/out.md" <<'EOF'
## 4.1 判定表
| ファイル | セキュリティ判定 | その他の最重段 | 根拠（1行） |
|---|---|---|---|
| `src/app.js` | 安全 | なし | 外部入力なし |
| **./src/auth/login.js:12** | 脆弱 | 不具合 | 経路あり |
## 4.4 結論
**`BLOCK`**（指摘 1）
EOF
m="$(python3 "$GP" table-check --output "$T/out.md" --files "$T/files.txt")"
[ "$m" = "README.md" ] && ok "欠けたファイルだけを返す（装飾・./・行番号付きの行も照合）" || ng "欠け=[$m]"
python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("## 4.4 結論","| [README.md](README.md) | 安全 | なし | 文書 |\n## 4.4 結論"))' "$T/out.md"
m="$(python3 "$GP" table-check --output "$T/out.md" --files "$T/files.txt")"
[ -z "$m" ] && ok "リンク形式の行も照合する" || ng "欠け=[$m]"
printf '_worker.js\n__tests__/app.test.js\n' > "$T/files4.txt"
printf '## 判定表\n| ファイル | 判定 |\n|---|---|\n| `_worker.js` | 安全 |\n| __tests__/app.test.js | 安全 |\n' > "$T/out4.md"
m="$(python3 "$GP" table-check --output "$T/out4.md" --files "$T/files4.txt")"
[ -z "$m" ] && ok "ファイル名の先頭・末尾の _ を装飾として削らない" || ng "欠け=[$m]"
printf '**判定表**\n| 入口 | 出力先 |\n|---|---|\n| src/app.js | shell |\n\n| ファイル | 判定 |\n|---|---|\n| README.md | 安全 |\n' > "$T/out5.md"
m="$(python3 "$GP" table-check --output "$T/out5.md" --files "$T/files.txt" | tr '\n' ' ')"
[ "$m" = "src/app.js src/auth/login.js " ] && ok "判定表の見出しが無ければ、1 列目が「ファイル」の表だけを照合する" || ng "欠け=[$m]"
printf 'src/a/index.js\nsrc/b/index.js\n' > "$T/files2.txt"
printf '## 判定表\n| ファイル | 判定 |\n|---|---|\n| index.js | 安全 |\n' > "$T/out2.md"
m="$(python3 "$GP" table-check --output "$T/out2.md" --files "$T/files2.txt" | tr '\n' ' ')"
[ "$m" = "src/a/index.js src/b/index.js " ] && ok "同名ファイルが複数あるとき、末尾だけの行では判定済みにしない" || ng "欠け=[$m]"
printf '## 攻撃面の一覧\n| 入口 | 出力先 |\n|---|---|\n| src/b/index.js | shell |\n## 判定表\n| ファイル | 判定 |\n|---|---|\n| src/a/index.js | 安全 |\n' > "$T/out3.md"
m="$(python3 "$GP" table-check --output "$T/out3.md" --files "$T/files2.txt")"
[ "$m" = "src/b/index.js" ] && ok "判定表の節の表だけを照合する（別の表の 1 列目は数えない）" || ng "欠け=[$m]"

echo "5. 判定表の欠け → 1 回だけ再実行"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_TABLE_MISSING=once bash "$RR" --out .review-reports/r5a >/dev/null 2>&1
st=.review-reports/r5a/status.txt
grep -q '^retry own-review .*判定表の欠け' "$st" && ok "欠けていれば単独で再実行する" || ng "再実行しない"
grep -q '^table ok own-review (再実行後)' "$st" && [ ! -f .review-reports/r5a/own-review.missing.txt ] && ok "再実行で埋まれば欠けを残さない" || ng "埋まったのに欠けが残る"
[ -f .review-reports/r5a/own-review.attempt1.md ] && ok "初回の出力を attempt1 として残す" || ng "attempt1 なし"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_TABLE_MISSING=1 bash "$RR" --out .review-reports/r5b >/dev/null 2>&1
st=.review-reports/r5b/status.txt
[ "$(grep -c '^retry own-review' "$st")" = "1" ] && ok "再実行は 1 回だけ" || ng "再実行の回数=$(grep -c '^retry own-review' "$st")"
grep -q '^TABLE-INCOMPLETE own-review 1 件' "$st" && [ -s .review-reports/r5b/own-review.missing.txt ] && ok "埋まらなければ missing.txt に残す" || ng "missing.txt なし"
grep -q '^retry codex\|^retry devin' "$st" && ng "Devin・Codex まで再実行した" || ok "Devin・Codex は判定表の検査の対象外"
python3 "$GP" summary --run .review-reports/r5b > "$T/s5.json"
python3 - "$T/s5.json" <<'PY' && ok "欠けは floor=must-address、判定なし（要確認）の自動項目になる" || ng "summary: $(cat "$T/s5.json")"
import json,sys; s=json.load(open(sys.argv[1]))
assert s["floor"]=="must-address", s["floor"]
assert any(i["source"]=="table-check:own-review" and i["summary"].startswith("判定なし（要確認）") for i in s["auto_items"])
PY

echo "6. 結論の読み取りと下限（floor）"
mk(){ d="$T/fl-$1"; mkdir -p "$d"; printf '%s\n' "$2" > "$d/own-review.md"; printf '%s\n' "$3" > "$d/codex-review.md"; python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;print(json.load(sys.stdin)["floor"])'; }
[ "$(mk a $'## 4.4 結論\n\n**`PASS`**' 'No findings.')" = "pass" ] && ok "PASS + 指摘なし → pass" || ng "pass"
[ "$(mk b $'### 4.4 結論\n**`MUST-ADDRESS`**（#1）' 'No findings.')" = "must-address" ] && ok "MUST-ADDRESS → must-address" || ng "ma"
[ "$(mk c $'## 結論\n\n**`BLOCK`**（指摘 1。MUST-ADDRESS に当たるものとして指摘 2 もある）' 'No findings.')" = "block" ] && ok "BLOCK（後ろに MUST-ADDRESS の語があっても）→ block" || ng "block"
[ "$(mk d $'## 4.4 結論\n**`PASS`**' $'- [P1] Bad thing — src/app.js:1\n  body')" = "block" ] && ok "Codex の [P1] → block" || ng "codex P1"
[ "$(mk e $'## 4.4 結論\n**`PASS`**' $'- [P3] Nit — src/app.js:1')" = "must-address" ] && ok "Codex の [P3] → must-address" || ng "codex P3"
[ "$(mk v $'## 4.4 結論\n**`PASS`**\nVERDICT: PASS' $'No actionable regression was found. The test file mentions `[P1]` as a fixture.\n```\n- [P1] quoted\n```')" = "pass" ] && ok "Codex の本文・フェンスの中の [P1] は数えない（行頭の - [Pn] だけ）" || ng "引用の [P1] を数えた"
[ "$(mk w $'## 4.4 結論\n**`PASS`**\nVERDICT: PASS' $'Review comments:\n- P1: Command injection — src/app.js:1')" = "block" ] && ok "Codex の優先度が想定と違う形（- P1:）でも、その優先度で数える" || ng "形式違いを pass にした"
d="$T/fl-x"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; : > "$d/codex-review.md"; printf 'ok own-review 3 lines\nFAILED codex-review (非ゼロ終了)\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address", d;assert any(i["source"]=="unavailable:codex-review" for i in d["auto_items"])' 2>/dev/null && ok "失敗・タイムアウトしたレビュアーは未取得の自動項目（must-address）にする" || ng "失敗したレビュアーが黙って消える"
d="$T/fl-y"; mkdir -p "$d"; : > "$d/own-review.md"; : > "$d/codex-review.md"; printf 'FAILED own-review (x)\nTIMEOUT codex-review (x)\n' > "$d/status.txt"
[ "$(python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;print(json.load(sys.stdin)["floor"])')" = "block" ] && ok "全員が失敗・タイムアウトなら block（未取得の項目で下げない）" || ng "全員失敗が block にならない"
[ "$(mk z $'## 4.4 結論\n**`PASS`**\nVERDICT: PASS' $'- [P2] minor — a.js:1\n- **P1** SQL injection — b.js:2')" = "block" ] && ok "正常な - [Pn] に別の形の優先度（- **P1**）が混ざっても、その優先度で数える" || ng "混在で P1 を無視"
[ "$(mk z2 $'## 4.4 結論\n**`PASS`**\nVERDICT: PASS' $'- **[P1]** SQL injection — b.js:2\n1. [P2] minor — a.js:1')" = "block" ] && ok "装飾・番号付きの [Pn]（- **[P1]**、1. [P2]）も数える" || ng "装飾つきの [P1] を数えない"
d="$T/fl-y2"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf -- '- [P2] x — a.js:1\n' > "$d/codex-review.md"; printf 'TIMEOUT codex-review (x)\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert not any(i["source"].startswith("unavailable:") for i in d["auto_items"])' 2>/dev/null && ok "出力を読めたレビュアーには、古い status の行から未取得の項目を付けない" || ng "読めた出力に未取得の項目"
d="$T/fl-y3"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf '  \n\n' > "$d/codex-review.md"; printf 'ok own-review\nok codex-review\n' > "$d/status.txt"; printf 'started own-review\nstarted codex-review\n' >> "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="unavailable:codex-review" for i in d["auto_items"]), d' 2>/dev/null && ok "起動したのに空白だけの出力のレビュアーは未取得にする" || ng "空白だけの出力が黙って消える"
[ "$(mk f $'指摘なし。' 'No findings.')" = "must-address" ] && ok "結論行が読めない → must-address（黙って pass にしない）" || ng "unknown"
[ "$(mk h $'## 4.4 結論\n\nPASS には当たりません。**`MUST-ADDRESS`**（指摘 1）' 'No findings.')" = "must-address" ] && ok "強調された結論を優先する（前に PASS の語があっても）" || ng "強調の優先"
[ "$(mk i $'## 4.4 結論\n\nBLOCK ではなく MUST-ADDRESS です（指摘 1）' 'No findings.')" = "block" ] && ok "強調が無ければ最初の行の最も重い語（安全側）" || ng "強調なし"
[ "$(mk j $'## 4.4 結論\n\n`PASS` には当たりません。**`BLOCK`**（指摘 1）' 'No findings.')" = "block" ] && ok "同じ行に強調が複数あれば最も重いもの" || ng "強調の最重"
[ "$(mk k $'## 4.4 結論\n\n| `BLOCK` | High がある |\n| `PASS` | なし |\n\n**`PASS`**\n\nVERDICT: PASS' 'No findings.')" = "pass" ] && ok "VERDICT 行があればそれを読む（書き写した表があっても）" || ng "VERDICT 行"
[ "$(mk k2 $'## 4.4 結論\n\n| `BLOCK` | High がある |\n| `PASS` | なし |\n\n**`PASS`**' 'No findings.')" = "block" ] && ok "VERDICT 行が無ければ結論の節の最も重い語（止める側）" || ng "VERDICT なしの安全側"
d="$T/fl-l"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\n' > "$d/own-review.md"; printf '## 4.4 結論\n**`BLOCK`**\n' > "$d/own-review.attempt1.md"
[ "$(python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["floor"],d["sources"]["own-review"]["level"])')" = "block block" ] && ok "判定表の再実行前（attempt1）の結論も下限に入れる（重い方）" || ng "attempt1 が消える"
d="$T/fl-m"; mkdir -p "$d"; printf '指摘なし。\n' > "$d/own-review.md"; printf '## 4.4 結論\n**`BLOCK`**\n' > "$d/own-review.attempt1.md"
[ "$(python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;print(json.load(sys.stdin)["floor"])')" = "block" ] && ok "再実行の結論が読めなくても初回の BLOCK を残す" || ng "再実行が読めないと初回が消える"
d="$T/fl-m3"; mkdir -p "$d"; printf '  \n' > "$d/own-review.md"; printf '## 4.4 結論\n**`BLOCK`**\nVERDICT: BLOCK\n' > "$d/own-review.attempt1.md"; printf 'No findings.\n' > "$d/codex-review.md"
[ "$(python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;print(json.load(sys.stdin)["floor"])')" = "block" ] && ok "再実行の出力が空白だけでも初回の BLOCK を残す" || ng "空白の再実行で初回の BLOCK が消える"
[ "$(mk fe $'## 4.4 結論\n```\nコード\n\nVERDICT: BLOCK' 'No findings.')" = "block" ] && ok "閉じていないコードフェンスがあっても、後ろの VERDICT を落とさない" || ng "閉じないフェンスで VERDICT を落とした"
[ "$(mk fc $'## 4.4 結論\n**`PASS`**\nVERDICT: PASS' $'```\nfoo\n- [P1] bad — a.js:1')" = "block" ] && ok "閉じていないフェンスの後ろの Codex の [P1] も数える" || ng "閉じないフェンスで P1 を落とした"
d="$T/fl-m2"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf '指摘 1: High のバグ\n' > "$d/own-review.attempt1.md"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="parse:own-review" for i in d["auto_items"]), d' 2>/dev/null && ok "初回の結論が読めなければ、再実行が PASS でも読めない項目を残す" || ng "初回の読めない結論が消える"
[ "$(mk n $'## 4.4 結論\n**`BLOCK`**（指摘 1）\n\n## 補足（結論に含めない強化提案）\n- 軽微。PASS に影響しない' 'No findings.')" = "block" ] && ok "結論の後ろに「結論」を含む見出しがあっても BLOCK を落とさない" || ng "後ろの見出しで PASS"
[ "$(mk o $'## 4.4 結論\n**`BLOCK`**\n\n```\n## 結論\n**`PASS`**\n```' 'No findings.')" = "block" ] && ok "コードフェンスの中の見出し・語は読まない" || ng "フェンス内を読んだ"
[ "$(mk p $'## 4.4 結論\n- High の脆弱がある → `BLOCK`\n- どちらもない → `PASS`\n\n**`PASS`**\nVERDICT: PASS' 'No findings.')" = "pass" ] && ok "VERDICT 行があれば基準の書き写しに惑わされない" || ng "基準の箇条書きを読んだ"
[ "$(mk q $'## 4.4 結論\n深刻度 High の脆弱が 1 件（#1）→ **`BLOCK`**\n（`PASS` ではない）' 'No findings.')" = "block" ] && ok "VERDICT 行が無く矢印・否定文があっても BLOCK を落とさない" || ng "矢印の結論"
[ "$(mk r $'## 4.4 結論\n| 結論 | **`BLOCK`** |' 'No findings.')" = "block" ] && ok "表の行で書いた結論も読む" || ng "表の結論"
[ "$(mk s $'## 4.4 結論\n**`BLOCK`**\n\n```\nVERDICT: PASS\n```' 'No findings.')" = "block" ] && ok "コードフェンスの中の VERDICT 行は読まない" || ng "フェンス内の VERDICT"
[ "$(mk u $'引用: \nVERDICT: PASS\n\n## 4.4 結論\n**`BLOCK`**' 'No findings.')" = "block" ] && ok "VERDICT 行は最後の行だけを読む（途中の引用は読まない）" || ng "途中の VERDICT を読んだ"
[ "$(mk t $'### 1. 結論の読み取りが誤る\n- BLOCK の下限が落ちる\n\n## 4.4 結論\n**`PASS`**' 'No findings.')" = "pass" ] && ok "指摘の見出しに「結論」の語があっても結論の節とみなさない" || ng "指摘の見出しを結論と読んだ"
mkdir -p .review-reports/r6s; printf 'src/app.js\n' > .review-reports/r6s/own-review.missing.txt; printf '## 4.4 結論\n**`BLOCK`**\n' > .review-reports/r6s/own-review.attempt1.md; : > .review-reports/r6s/codex-review.used-o
run --out .review-reports/r6s
[ ! -e .review-reports/r6s/own-review.missing.txt ] && [ ! -e .review-reports/r6s/own-review.attempt1.md ] && ok "--out を使い回しても前回の missing.txt / attempt1.md を残さない" || ng "前回の付随ファイルが残る"
printf '## 4.4 結論\n**`BLOCK`**\n' > .review-reports/r6s/own-security.md; printf '## 4.4 結論\n**`BLOCK`**\n' > .review-reports/r6s/codex-astra.md; : > .review-reports/r6s/reviewed_sha.security
run --out .review-reports/r6s
[ ! -e .review-reports/r6s/own-security.md ] && [ ! -e .review-reports/r6s/codex-astra.md ] && [ ! -e .review-reports/r6s/reviewed_sha.security ] && ok "通常の実行は、今回起動しない深掘り・--deep の古い出力を消す" || ng "古い出力が残る"
[ -s .review-reports/r6s/escalation.json ] && ok "escalation.json が無ければ run-reviews.sh が作る" || ng "escalation.json を作らない"
mkdir -p "$T/fl-g"; [ "$(python3 "$GP" summary --run "$T/fl-g" | python3 -c 'import json,sys;print(json.load(sys.stdin)["floor"])')" = "block" ] && ok "レビュー結果が 1 つも無い → block" || ng "none"

echo "7. --deep の推奨"
mkdir -p "$T/rec"; printf '## 4.4 結論\n**`PASS`**\n' > "$T/rec/own-review.md"
echo '{"escalate":true,"reasons":["C:size:files=25>20"],"secret_paths":[],"files":25,"added":10,"base":"origin/main"}' > "$T/rec/escalation.json"
python3 "$GP" summary --run "$T/rec" | grep -q '"deep_recommended": true' && ok "規模超過で推奨" || ng "規模"
echo '{"escalate":true,"reasons":["A:path:src/auth/login.js"],"secret_paths":[]}' > "$T/rec/escalation.json"
python3 "$GP" summary --run "$T/rec" | grep -q '"deep_recommended": true' && ok "高リスクのパスで推奨" || ng "path A"
echo '{"escalate":true,"reasons":["B:content:eval("],"secret_paths":[]}' > "$T/rec/escalation.json"
python3 "$GP" summary --run "$T/rec" | grep -q '"deep_recommended": false' && ok "内容（B）だけなら推奨しない" || ng "B で推奨した"
printf '## 4.4 結論\n**`BLOCK`**\n' > "$T/rec/own-review.md"
python3 "$GP" summary --run "$T/rec" | grep -q 'BLOCK 相当の指摘がある' && ok "BLOCK 相当で推奨" || ng "block"
: > "$T/rec/deep.flag"
python3 "$GP" summary --run "$T/rec" | grep -q '"deep_recommended": false' && ok "--deep を回した後は推奨しない" || ng "deep 後も推奨"

echo "8. 記録（record-gate.sh）"
run --out .review-reports/r8
rec(){ bash "$RG" --escalate false --escalation-done false --report .review-reports/r8/report.md "$@" >"$T/rg.out" 2>&1; }
rec --verdict pass && [ "$(jget verdict)" = "pass" ] && [ "$(jget must_address)" = "[]" ] && ok "PASS なら pass・項目なしで記録" || ng "pass の記録: $(cat "$T/rg.out")"
[ "$(jget version)" = "3" ] && ok "version=3 を記録" || ng "version"
rec --verdict fix && ng "v2 の fix を受け付けた" || ok "v2 の verdict=fix は受け付けない"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/r8 >/dev/null 2>&1
rec --verdict pass && ng "MUST-ADDRESS の出力を項目なし・pass で記録できた" || ok "レビュアーの結論に見合う項目が無ければ拒む"
grep -q 'own-review' "$T/rg.out" && ok "どのレビュアーの分が足りないかを示す" || ng "理由: $(cat "$T/rg.out")"
it="$(items '[{"id":"R1","source":"own-review","file":"src/app.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"境界の値で落ちる","high_risk":false,"category":"correctness"}]')"
rec --verdict pass --items "$it" && [ "$(jget verdict)" = "must-address" ] && ok "結論は下限（must-address）へ引き上げて記録" || ng "引き上げ: $(cat "$T/rg.out")"
[ "$(jget must_address.0.status)" = "open" ] && ok "項目は open で記録" || ng "status"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_CODEX='- [P1] Command built from input — src/app.js:1' bash "$RR" --out .review-reports/r8 --no-devin >/dev/null 2>&1
rec --verdict pass --items "$it" && ng "Codex の P1 を MUST-ADDRESS の項目だけで記録できた" || ok "Codex の P1 には BLOCK の項目が要る"
it2="$(items '[{"id":"R1","source":"own-review","file":"src/app.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"境界の値で落ちる","high_risk":false,"category":"correctness"},{"id":"C1","source":"codex-review","file":"src/app.js","line":1,"tier":"BLOCK","severity":"High","summary":"入力からコマンドを組み立てる（コマンドインジェクション）","high_risk":false,"category":"correctness"}]')"
rec --verdict must-address --items "$it2" && [ "$(jget verdict)" = "block" ] && ok "P1 → block で記録" || ng "block: $(cat "$T/rg.out")"
[ "$(jget must_address.1.high_risk)" = "true" ] && ok "注入型の指摘は high_risk を自動で true にする" || ng "注入型の high_risk"
it3="$(items '[{"id":"R1","source":"own-review+codex-review","file":"src/auth/login.js","line":3,"tier":"MUST-ADDRESS","severity":"Low","summary":"ログの文言","high_risk":false,"category":"correctness"}]')"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS AI_REVIEW_DRY_CODEX='- [P2] Log — src/auth/login.js:3' bash "$RR" --out .review-reports/r8 --no-devin >/dev/null 2>&1
rec --verdict must-address --items "$it3" && [ "$(jget must_address.0.high_risk)" = "true" ] && [ "$(jget must_address.0.high_risk_reason)" = "path-A" ] && ok "昇格ルールの path（A）に当たるファイルは high_risk" || ng "path A の high_risk: $(cat "$T/rg.out")"
rec --verdict must-address --items "$it3" --escalation-done true && ng "own-security の出力なしで昇格済みと記録できた" || ok "昇格済みの記録には own-security.md が要る"
printf '## 4.4 結論\n**`PASS`**\n' > .review-reports/r8/own-security.md
rec --verdict must-address --items "$it3" --escalate true --escalation-done true && ng "完走していない own-security（reviewed_sha.security なし）で昇格済みと記録できた" || ok "昇格済みの記録には完走した own-security（reviewed_sha.security か --deep）が要る"
rm -f .review-reports/r8/own-security.md
itbad="$(items '[{"id":"R1","source":"own-review","file":"a","line":1,"tier":"強化提案","severity":"Low","summary":"x","high_risk":false,"category":"correctness"}]')"
rec --verdict pass --items "$itbad" && ng "不正な tier を受け付けた" || ok "tier は BLOCK / MUST-ADDRESS のみ"
itdup="$(items '[{"id":"R1","source":"own-review","file":"a","tier":"MUST-ADDRESS","severity":"Low","summary":"x","category":"correctness"},{"id":"R1","source":"own-review","file":"b","tier":"MUST-ADDRESS","severity":"Low","summary":"y","category":"correctness"}]')"
rec --verdict pass --items "$itdup" && ng "重複 id を受け付けた" || ok "重複 id は拒む"
run --out .review-reports/r8n --base HEAD
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/r8n/report.md >"$T/rg.out" 2>&1 && ng "--base HEAD で比較範囲を狭めた run を記録できた" || ok "比較元が origin/HEAD との merge-base でない run は記録しない"
mkdir -p .review-reports/r8p; printf '指摘なし。\n' > .review-reports/r8p/own-review.md; git rev-parse HEAD > .review-reports/r8p/reviewed_sha.review; git merge-base origin/main HEAD > .review-reports/r8p/reviewed_base.review; echo '{"escalate":false,"reasons":[],"secret_paths":[]}' > .review-reports/r8p/escalation.json
bash "$RG" --verdict must-address --escalate false --escalation-done false --report .review-reports/r8p/report.md >"$T/rg.out" 2>&1 && [ "$(jget must_address.0.source)" = "parse:own-review" ] && ok "結論行を読めない出力は自動項目だけで記録できる" || ng "parse の自動項目で記録できない: $(cat "$T/rg.out")"
run --out .review-reports/r8s --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/r8s/report.md >"$T/rg.out" 2>&1 && ng "--security 単独の実行を push の根拠として記録できた" || ok "--security 単独は push の根拠にならない（通常の 2 本の reviewed_sha.review が要る）"
mkdir -p .review-reports/r8t; printf '## 4.4 結論\n**`MUST-ADDRESS`**（指摘 1）\n' > .review-reports/r8t/own-review.md; echo src/app.js > .review-reports/r8t/own-review.missing.txt; git rev-parse HEAD > .review-reports/r8t/reviewed_sha.review; git merge-base origin/main HEAD > .review-reports/r8t/reviewed_base.review; echo '{"escalate":false,"reasons":[],"secret_paths":[]}' > .review-reports/r8t/escalation.json
bash "$RG" --verdict must-address --escalate false --escalation-done false --report .review-reports/r8t/report.md >"$T/rg.out" 2>&1 && ng "判定表の欠けの自動項目だけで own-review の指摘を省けた" || ok "判定表の欠けの自動項目はレビュアーの指摘の代わりにならない"
itauto="$(items '[{"id":"auto-1","source":"own-review","file":"a","tier":"MUST-ADDRESS","severity":"Low","summary":"x","category":"correctness"}]')"
rec --verdict pass --items "$itauto" && ng "予約された id（auto-）を受け付けた" || ok "auto- / prev- で始まる id は拒む"
mkdir -p .ai-review; echo 'path ^src/[[:xdigit:]]+/' > .ai-review/escalation-rules.local.txt
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/r8 >/dev/null 2>&1
itx="$(items '[{"id":"X1","source":"own-review","file":"src/ab12/x.js","line":1,"tier":"MUST-ADDRESS","severity":"Low","summary":"文言","high_risk":false,"category":"correctness"}]')"
rec --verdict must-address --items "$itx" && [ "$(jget must_address.0.high_risk)" = "true" ] && ok "path ルールの [[:xdigit:]] も grep -E と同じく一致させる" || ng "xdigit: $(cat "$T/rg.out")"
echo 'path ^src/[[:nosuch:]]/' > .ai-review/escalation-rules.local.txt
rec --verdict must-address --items "$itx" && ng "変換できない path ルールを黙って無視した" || ok "変換できない path ルールは記録を拒む（高リスクの判定を黙って外さない）"
rm -rf .ai-review
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/r8 >/dev/null 2>&1
itn="$(items '[{"id":"N1","source":"own-review","file":"./.github/workflows/ci.yml","line":1,"tier":"MUST-ADDRESS","severity":"Low","summary":"権限","high_risk":false,"category":"correctness"},{"id":"N2","source":"own-review","file":"/private/var/folders/x/T/ai-review-wt.1.abc/.github/workflows/ci.yml","line":1,"tier":"MUST-ADDRESS","severity":"Low","summary":"権限","high_risk":false,"category":"correctness"},{"id":"N3","source":"own-review","file":"src/run.py","line":1,"tier":"MUST-ADDRESS","severity":"Medium","category":"security","summary":"request.args を os.system に渡す","high_risk":false}]')"
rec --verdict must-address --items "$itn" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い" && [ "$(jget must_address.0.high_risk)" = "true" ] && [ "$(jget must_address.1.high_risk)" = "true" ] && ok "./ や隔離 worktree の絶対パスも正規化して path ルールに照合する" || ng "パスの正規化: $(cat "$T/rg.out")"
[ "$(jget must_address.2.high_risk)" = "true" ] && ok "セキュリティの指摘は語に関係なく高リスク（人の承認が要る）" || ng "security の high_risk"
itc="$(items '[{"id":"E1","source":"own-review","file":"src/a\u001b]0;evil\u0007b.js","line":1,"tier":"MUST-ADDRESS","severity":"Low","category":"Security","summary":"x","high_risk":false}]')"
rec --verdict must-address --items "$itc" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い" >/dev/null 2>&1
[ "$(jget must_address.0.high_risk)" = "true" ] && ok "category の大文字小文字を区別せず Security も高リスク" || ng "category の正規化"
bash "$RI" --list > "$T/list.out" 2>&1; hook >/dev/null
! grep -q $'\x1b' "$T/list.out" "$T/hook.out" && ok "ファイル名の制御文字を端末へそのまま出さない（--list・pre-push）" || ng "制御文字が出力された"
itc1="$(items '[{"id":"E2","source":"own-review","file":"src/a\u009b2Jb.js","line":1,"tier":"MUST-ADDRESS","severity":"Low","category":"correctness","summary":"x\u009by","high_risk":false}]')"
rec --verdict must-address --items "$itc1" >"$T/rg1.out" 2>&1; hook >/dev/null
! grep -q $'\xc2\x9b' "$T/rg1.out" "$T/hook.out" && ok "C1 制御文字（U+009B）も記録の表示・pre-push に出さない" || ng "C1 が出力された"
itbadc="$(items '[{"id":"C1","source":"own-review","file":"a","tier":"MUST-ADDRESS","severity":"Low","category":"misc","summary":"x"}]')"
rec --verdict must-address --items "$itbadc" && ng "不正な category を受け付けた" || ok "category は security / correctness / design のどれか"
AI_REVIEW_DRY_RUN=1 bash "$RR" --out .review-reports/r8x >/dev/null 2>&1
itsec="$(items '[{"id":"S1","source":"own-review","file":"src/fetch.py","line":1,"tier":"MUST-ADDRESS","severity":"Medium","category":"security","summary":"urlopen(user_url)","high_risk":false}]')"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/r8x >/dev/null 2>&1
bash "$RG" --verdict must-address --items "$itsec" --escalate false --escalation-done false --report .review-reports/r8x/report.md >"$T/rg.out" 2>&1 && ng "セキュリティの指摘があるのに深掘りなしで記録できた" || ok "セキュリティの指摘があれば深掘り（昇格）を要求する"
printf '{"escalate": true, "reasons": ["B:content:\\u001b]0;evil\\u0007x"], "secret_paths": []}\n' > .review-reports/r8x/escalation.json
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/r8x/report.md >"$T/rg.out" 2>&1
! grep -q $'\x1b' "$T/rg.out" && ok "エラー表示でも制御文字を出さない" || ng "エラー表示に制御文字"
rm -f .review-reports/r8/escalation.json
rec --verdict must-address --items "$itn" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い" && ng "escalation.json なしで記録できた" || ok "branch の記録には escalation.json が要る"
rm -rf .ai-review
run --out .review-reports/r8e
echo '{"escalate":true,"reasons":["A:path:src/auth/login.js"],"secret_paths":[]}' > .review-reports/r8e/escalation.json
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/r8e/report.md >"$T/rg.out" 2>&1 && ng "機械の昇格判定（escalate=true）を --escalate false で打ち消せた" || ok "escalation.json が昇格を求めるなら --escalate false は拒む"

echo "9. pre-push の判定"
git config ai-review.skip false
run --out .review-reports/r9
rec9(){ bash "$RG" --escalate false --escalation-done false --report .review-reports/r9/report.md "$@" >"$T/rg.out" 2>&1; }
rec9 --verdict pass; hook && ok "pass → 通す" || ng "pass で拒否: $(cat "$T/hook.out")"
grep -q 'ALLOW_DRY' "$T/hook.out" && ok "AI_REVIEW_ALLOW_DRY で通したときは警告を出す" || ng "ALLOW_DRY の警告なし"
hook_nodry && ng "ダミー実行の記録を通した" || ok "ダミー実行（AI_REVIEW_DRY_RUN）の記録は通さない"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=BLOCK bash "$RR" --out .review-reports/r9 >/dev/null 2>&1
itb="$(items '[{"id":"B1","source":"own-review","file":"src/app.js","line":1,"tier":"BLOCK","severity":"High","summary":"データが消える","high_risk":false,"category":"correctness"}]')"
rec9 --verdict block --items "$itb"; hook && ng "block を通した" || ok "block → 拒否"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/r9 >/dev/null 2>&1
itm="$(items '[{"id":"M1","source":"own-review","file":"src/app.js","line":2,"tier":"MUST-ADDRESS","severity":"Medium","summary":"空配列で例外","high_risk":false,"category":"correctness"}]')"
rec9 --verdict must-address --items "$itm"; hook && ng "未処理の must-address を通した" || ok "must-address（open）→ 拒否"
grep -q 'M1' "$T/hook.out" && ok "拒否理由に未処理の項目を出す" || ng "理由に項目なし"
bash "$RI" --id M1 --accepted --reason "" >/dev/null 2>&1 && ng "理由なしで accepted にできた" || ok "accepted には理由が要る"
bash "$RI" --id M1 --accepted --reason "呼び出し元 src/x.js:10 で空配列を弾いている" >/dev/null 2>&1
hook && ng "検証前の accepted を通した" || ok "accepted（検証待ち）→ 拒否"
bash "$RI" --id M1 --verifier rejected --note "src/x.js に該当の検査は無い" >/dev/null 2>&1
[ "$(jget must_address.0.status)" = "open" ] && ok "検証で退けられたら open に戻る" || ng "rejected 後の status=$(jget must_address.0.status)"
hook && ng "rejected を通した" || ok "rejected → 拒否"
bash "$RI" --id M1 --accepted --reason "src/x.js:12 の guard で空配列は来ない" >/dev/null 2>&1
bash "$RI" --id M1 --accepted --reason "-oの出力で確認した" >"$T/ri.out" 2>&1 && [ "$(jget must_address.0.reason)" = "-oの出力で確認した" ] && ok "- で始まる理由も記録できる" || ng "- で始まる理由: $(cat "$T/ri.out")"
bash "$RI" --id M1 --verifier upheld --note "guard を確認" >/dev/null 2>&1
hook && ok "must-address（accepted + 検証 upheld、高リスクでない）→ 通す" || ng "解決済みで拒否: $(cat "$T/hook.out")"
printf 'open("%s/PWNED","w").write("x")\nraise SystemExit(99)\n' "$T" > json.py
hook && [ ! -e "$T/PWNED" ] && ok "リポジトリ直下の json.py をフックが import しない（python3 -I）" || ng "json.py が読み込まれた: $(cat "$T/hook.out")"
rm -f json.py "$T/PWNED"
bash "$RI" --id M1 --approve-human --note "OK" >/dev/null 2>&1 && ng "高リスクでない項目に人の承認を記録できた" || ok "高リスクでない項目には人の承認を付けない"

ith="$(items '[{"id":"H1","source":"own-review","file":"src/app.js","line":3,"tier":"MUST-ADDRESS","severity":"Medium","summary":"入力がパスに届く（パストラバーサル）","category":"security","high_risk":false}]')"
rec9 --verdict must-address --items "$ith" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い"
[ "$(jget must_address.0.high_risk)" = "true" ] || ng "準備: H1 が高リスクにならない"
bash "$RI" --id H1 --approve-human --note "OK" >/dev/null 2>&1 && ng "検証前に人の承認を記録できた" || ok "人の承認は accepted + upheld の後だけ"
bash "$RI" --id H1 --accepted --reason "基準ディレクトリの確認が src/app.js:5 にある" >/dev/null 2>&1
bash "$RI" --id H1 --verifier upheld --note "確認した" >/dev/null 2>&1
hook && ng "高リスクを人の承認なしで通した" || ok "高リスク（accepted + upheld、人の承認なし）→ 拒否"
grep -q '人の承認' "$T/hook.out" && ok "拒否理由に「人の承認が要る」を出す" || ng "理由: $(cat "$T/hook.out")"
bash "$RI" --id H1 --approve-human --note "" >/dev/null 2>&1 && ng "発言なしで承認を記録できた" || ok "人の承認には発言の記録が要る"
notty bash "$RI" --id H1 --approve-human --note "ユーザー: H1 はそのままでよい" >"$T/appr.out" 2>&1; grep -qF "$here/resolve-item.sh" "$T/appr.out" && ok "承認の案内は、スキルの実際の場所のパスを示す（決め打ちしない）" || ng "承認の案内のパス: $(tail -1 "$T/appr.out")"
notty bash "$RI" --id H1 --approve-human --note "ユーザー: H1 はそのままでよい" >/dev/null 2>&1 && ng "端末なしで人の承認を記録できた" || ok "人の承認は端末で ID を打ち込まないと記録しない（AI の Bash からは書けない）"
notty python3 "$GP" resolve --latest "$latest" --head "$(git rev-parse HEAD)" --id H1 --action approve --note "OK" >/dev/null 2>&1 && ng "gate.py を直接呼んで端末なしで承認できた" || ok "gate.py を直接呼んでも、端末の確認なしに人の承認は書けない"
tty_run H9 bash "$RI" --id H1 --approve-human --note "ユーザー: H1 はそのままでよい" >/dev/null 2>&1 && ng "違う ID の入力で承認を記録できた" || ok "端末で打ち込んだ ID が違えば記録しない"
tty_run H1 bash "$RI" --id H1 --approve-human --note "ユーザー: H1 はそのままでよい" >/dev/null 2>&1
hook && ok "高リスク + 人の承認 → 通す" || ng "承認後に拒否: $(cat "$T/hook.out")"

echo "10. fixed は再レビューで初めて通る"
rec9 --verdict must-address --items "$itm" || ng "準備: M1 を記録できない: $(cat "$T/rg.out")"
bash "$RI" --id M1 --fixed --note "空配列を弾く" >"$T/ri.out" 2>&1 || ng "準備: M1 を fixed にできない: $(cat "$T/ri.out")"
[ "$(jget must_address.0.status)" = "fixed" ] || ng "準備: M1 が fixed になっていない"
hook && ng "fixed（未再レビュー）を通した" || ok "fixed（再レビュー前）→ 拒否"
echo fixed >> src/app.js; G commit -qam fix
bash "$RI" --id M1 --accepted --reason "x" >/dev/null 2>&1 && ng "HEAD が動いた後に理由を記録できた" || ok "レビュー後に HEAD が動いたら理由・検証・承認は記録できない"
run --out .review-reports/r10
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/r10/report.md >"$T/rg.out" 2>&1
[ "$(jget must_address.0.id)" = "prev-M1" ] && [ "$(jget must_address.0.re_reviewed_sha)" = "$(git rev-parse HEAD)" ] && ok "前回 fixed の項目を再レビュー済みとして引き継ぐ" || ng "引き継ぎ: $(jget must_address)"
[ "$(jget verdict)" = "pass" ] && hook && ok "再レビュー後の pass → 通す" || ng "再レビュー後に拒否: $(cat "$T/hook.out")"
bash "$RI" --id prev-M1 --accepted --reason "x" >/dev/null 2>&1 && ng "引き継いだ項目を書き換えられた" || ok "引き継いだ項目は変更できない"
python3 - "$latest" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["verdict"]="must-address"; json.dump(d,open(p,"w"),ensure_ascii=False,indent=2)
PY
hook && ok "fixed かつ re_reviewed_sha = HEAD の項目は処理済みとみなす" || ng "引き継ぎ項目で拒否: $(cat "$T/hook.out")"

echo "11. 既存の検査（HEAD・BYPASS・壊れた記録）"
G commit -q --allow-empty -m later
hook && ng "HEAD が違うのに通した" || ok "head_sha ≠ push 対象 → 拒否"
AI_REVIEW_BYPASS=1 bash "$HOOK" >/dev/null 2>&1 <<EOF && ok "AI_REVIEW_BYPASS=1 は従来どおり通す" || ng "BYPASS が効かない"
refs/heads/feat $(git rev-parse HEAD) refs/heads/feat 0000000000000000000000000000000000000000
EOF
run --out .review-reports/r11
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/r11 >/dev/null 2>&1
bash "$RG" --verdict must-address --items "$itm" --escalate false --escalation-done false --report .review-reports/r11/report.md >/dev/null 2>&1
python3 - "$latest" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["must_address"]=[]; json.dump(d,open(p,"w"),ensure_ascii=False,indent=2)
PY
hook && ng "must-address なのに項目が無い記録を通した" || ok "must-address で項目が空の記録 → 拒否"
python3 "$GP" check --latest "$latest" --head "$(git rev-parse HEAD)" >/dev/null 2>&1; [ $? -eq 1 ] && ok "gate.py check も pre-push と同じく must-address で項目が空なら拒む" || ng "check"
python3 - "$latest" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["verdict"]="fix"; json.dump(d,open(p,"w"),ensure_ascii=False,indent=2)
PY
hook && ng "v2 の verdict=fix を通した" || ok "v2 の記録（fix）→ 拒否"

echo "11b. レビュー対象の .review-reports のシンボリックリンク"
mkdir -p "$T/evil"; ln -s "$T/evil" .review-reports.lnk
mv .review-reports "$T/rr.keep"; mv .review-reports.lnk .review-reports; G add .review-reports; G commit -qm evil-link
run --out .review-reports/rx1; [ -z "$(ls -A "$T/evil")" ] && ok "追跡されたシンボリックリンクの .review-reports には書かない（run-reviews.sh）" || ng "リンク先に書いた: $(ls "$T/evil")"
bash "$RG" --verdict pass --escalate false --escalation-done false --no-diff >"$T/rg.out" 2>&1; [ ! -e "$T/evil/latest.json" ] && grep -q 'シンボリックリンク' "$T/rg.out" && ok "record-gate.sh もリンク先に書かず、理由を示して止まる" || ng "record-gate.sh: $(tail -1 "$T/rg.out")"
bash "$RI" --list >"$T/ri.out" 2>&1; grep -q 'シンボリックリンク' "$T/ri.out" && ok "resolve-item.sh もリンクの .review-reports を拒む" || ng "resolve-item.sh: $(tail -1 "$T/ri.out")"
G rm -q --cached .review-reports; rm .review-reports; G commit -qm unlink; mv "$T/rr.keep" .review-reports
echo "11c. .review-reports の確認（サブディレクトリ・大文字小文字違い）"
mkdir -p "$T/evil2" sub; ln -s "$T/evil2" sub/.review-reports; G add sub/.review-reports; G commit -qm sublink
( cd sub && AI_REVIEW_DRY_RUN=1 bash "$RR" --out .review-reports/rx2 >/dev/null 2>&1 ); [ -z "$(ls -A "$T/evil2")" ] && ok "サブディレクトリの追跡された .review-reports にも書かない" || ng "サブディレクトリのリンク先に書いた"
G rm -q --cached sub/.review-reports; rm sub/.review-reports; G commit -qm unsub
mkdir -p .Review-Reports-x; echo x > .Review-Reports-x/f; G add .Review-Reports-x; G commit -qm notmatch
run --out .review-reports/rx3; [ -s .review-reports/rx3/status.txt ] && ok "似た名前（.Review-Reports-x）は誤って止めない" || ng "似た名前で止めた"
G rm -rq .Review-Reports-x; G commit -qm unnotmatch
mv .review-reports "$T/rr.keep2"; mkdir -p .Review-Reports; echo x > .Review-Reports/latest.md; G add -f .Review-Reports; G commit -qm icase
run --out "$T/outside-icase"; [ ! -s "$T/outside-icase/status.txt" ] && ok "大文字小文字違いの追跡された .Review-Reports があれば止める" || ng "大文字小文字違いを見逃した"
printf 'refs/heads/feat %s refs/heads/feat %s\n' "$(git rev-parse HEAD)" 0000000000000000000000000000000000000000 | AI_REVIEW_ALLOW_DRY=1 bash "$HOOK" origin x >"$T/hk.out" 2>&1 && ng "pre-push が追跡された .review-reports の記録を読んだ" || { grep -q '追跡' "$T/hk.out" && ok "pre-push も追跡された .review-reports を拒む" || ng "pre-push の理由: $(tail -1 "$T/hk.out")"; }
G rm -rq .Review-Reports; G commit -qm unicase; rm -rf .Review-Reports; mv "$T/rr.keep2" .review-reports

echo "11d. リポジトリ自身の pre-push を呼び継ぐ"
hk="$(git rev-parse --git-common-dir)/hooks/pre-push"
printf '#!/bin/sh\ncat > "%s/chained.in"\nexit 7\n' "$T" > "$hk"; chmod +x "$hk"
AI_REVIEW_BYPASS=1 bash "$HOOK" origin x >/dev/null 2>&1 <<EOF
refs/heads/feat $(git rev-parse HEAD) refs/heads/feat 0000000000000000000000000000000000000000
EOF
rc=$?; [ $rc -eq 7 ] && grep -q "refs/heads/feat" "$T/chained.in" && ok "ゲートを通したら .git/hooks/pre-push を同じ入力で呼び継ぎ、その結果を返す" || ng "呼び継ぎ rc=$rc"
rm -f "$T/chained.in"
printf 'refs/heads/feat %s refs/heads/feat %s\n' "$(git rev-parse HEAD)" 0000000000000000000000000000000000000000 | bash "$HOOK" origin x >/dev/null 2>&1
[ ! -e "$T/chained.in" ] && ok "ゲートが拒んだときは呼び継がない" || ng "拒否したのに呼び継いだ"
rm -f "$hk"

echo "11e. リポジトリ単位の core.hooksPath でゲートが動かないことを知らせる"
git config --local core.hooksPath .git/hooks
run --out .review-reports/rhp
grep -q '^WARN: .*core.hooksPath' .review-reports/rhp/status.txt && ok "リポジトリ単位の core.hooksPath があれば、pre-push ゲートが動かないと WARN を残す" || ng "hooksPath の WARN なし"
git config --local --unset core.hooksPath
run --out .review-reports/rhp2
! grep -q 'core.hooksPath' .review-reports/rhp2/status.txt && ok "設定が無ければ WARN を出さない" || ng "設定が無いのに WARN"

echo "13. 差分レビュー（大きいブランチの 2 周目以降は、前回レビューした SHA からの差分だけを見る）"
G checkout -q -b inc origin/main
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
echo 'p' > p1.js; echo 'q' > p2.js; G add p1.js p2.js; G commit -qm big
sget(){ python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print(json.dumps(v) if isinstance(v,bool) or v is None else v)' "$1" "$2"; }
rec13(){ local r="$1"; shift; bash "$RG" --escalate false --escalation-done false --report "$r/report.md" "$@" >"$T/rg.out" 2>&1; }
# 1 周目: 前回の記録とつながらない → 全体
run --out .review-reports/i1
[ "$(sget .review-reports/i1/scope.json scope)" = "full" ] && ok "1 周目は全体をレビューする" || ng "1 周目の scope: $(cat .review-reports/i1/scope.json 2>&1)"
h1="$(git rev-parse HEAD)"
AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_VERDICT=MUST-ADDRESS bash "$RR" --out .review-reports/i1 >/dev/null 2>&1
iti="$(items '[{"id":"R1","source":"own-review","file":"p1.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"境界の値で落ちる","high_risk":false,"category":"correctness"},{"id":"R2","source":"own-review","file":"p2.js","line":1,"tier":"MUST-ADDRESS","severity":"Low","summary":"空文字で落ちる","high_risk":false,"category":"correctness"}]')"
rec13 .review-reports/i1 --verdict must-address --items "$iti" || ng "1 周目の記録: $(cat "$T/rg.out")"
[ "$(jget scope)" = "full" ] && [ "$(jget full_count)" = "1" ] && ok "記録に scope=full・full_count=1 を残す" || ng "1 周目の記録: scope=$(jget scope) full_count=$(jget full_count)"
bash "$RI" --id R1 --fixed --note "境界を直した" >/dev/null 2>&1
echo 'p fixed' > p1.js; G commit -qam fix1
# 2 周目: 前回の記録につながり、差分が大きい → 前回の SHA からの差分だけ
run --out .review-reports/i2
[ "$(sget .review-reports/i2/scope.json scope)" = "incremental" ] && [ "$(sget .review-reports/i2/scope.json since)" = "$h1" ] && ok "2 周目は前回レビューした SHA からの差分をレビューする" || ng "2 周目の scope: $(cat .review-reports/i2/scope.json 2>&1)"
grep -q "^Review the changes between $h1 and HEAD in this repository (see \`git diff $h1\.\.\.HEAD\`)\. " .review-reports/i2/devin-review.prompt.md && ok "Devin の比較元も前回レビューした SHA にする" || ng "Devin の比較元: $(head -c 120 .review-reports/i2/devin-review.prompt.md)"
grep -q "比較範囲: $h1\.\.\.HEAD" .review-reports/i2/own-review.prompt.md && ok "自前観点のプロンプトの比較範囲も前回の SHA から" || ng "プロンプトの比較範囲: $(grep '比較範囲' .review-reports/i2/own-review.prompt.md)"
[ "$(cat .review-reports/i2/changed-files.txt)" = "p1.js" ] && ok "判定表の対象は前回からの変更ファイルだけ" || ng "変更ファイル: $(cat .review-reports/i2/changed-files.txt)"
rec13 .review-reports/i2 --verdict pass || ng "2 周目の記録: $(cat "$T/rg.out")"
[ "$(jget scope)" = "incremental" ] && [ "$(jget since_sha)" = "$h1" ] && [ "$(jget full_count)" = "1" ] && ok "記録に scope=incremental・since_sha を残す" || ng "2 周目の記録: $(jget scope) $(jget since_sha) $(jget full_count)"
python3 -c 'import json,sys; m={i["id"]:i for i in json.load(open(sys.argv[1]))["must_address"]}; sys.exit(0 if m.get("prev-R1",{}).get("re_reviewed_sha") and m.get("carry-R2",{}).get("status")=="open" else 1)' "$latest" \
  && ok "fixed は再レビュー済み（prev-）、未処理は carry- で引き継ぐ（差分レビューでは同じ指摘が出直さないため）" || ng "引き継ぎ: $(jget must_address)"
[ "$(jget verdict)" = "must-address" ] && ok "引き継いだ未処理の項目があれば must-address" || ng "verdict=$(jget verdict)"
bash "$RI" --id carry-R2 --accepted --reason "呼び出し元 p0.js:3 で空文字を弾いている" >/dev/null 2>&1 && bash "$RI" --id carry-R2 --verifier upheld --note "検証: 成立" >/dev/null 2>&1 \
  && ok "引き継いだ未処理の項目は今の HEAD で片づけられる" || ng "carry-R2 を処理できない"
hook && ng "全体のレビューを 1 回しか経ていない差分レビューの記録で push を通した" || ok "差分レビューの記録は、最後の全体レビューを経るまで push を止める"
grep -q '全体' "$T/hook.out" && ok "拒否理由に最後の全体レビューが要ることを出す" || ng "拒否理由: $(cat "$T/hook.out")"
# 3 周目: 差分レビューが片づいた → 最後の全体レビュー（規模による昇格はしない）
run --out .review-reports/i3
[ "$(sget .review-reports/i3/scope.json scope)" = "full" ] && [ "$(sget .review-reports/i3/scope.json no_size)" = "true" ] && ok "差分レビューが片づいたら最後に全体を見る（規模による昇格は 1 周目だけ）" || ng "3 周目の scope: $(cat .review-reports/i3/scope.json 2>&1)"
rec13 .review-reports/i3 --verdict pass || ng "3 周目の記録: $(cat "$T/rg.out")"
[ "$(jget full_count)" = "2" ] && hook && ok "最後の全体レビューが通れば push を通す" || ng "3 周目: full_count=$(jget full_count) $(cat "$T/hook.out")"
# 4 周目: 最後の全体レビューの後の修正は差分レビューで足りる
echo 'q2' > p2.js; G commit -qam fix2
run --out .review-reports/i4
[ "$(sget .review-reports/i4/scope.json scope)" = "incremental" ] && ok "最後の全体レビューの後も差分レビューにする" || ng "4 周目の scope: $(cat .review-reports/i4/scope.json 2>&1)"
rec13 .review-reports/i4 --verdict pass && [ "$(jget full_count)" = "2" ] && hook && ok "全体レビュー 2 回を経た差分レビューの記録は push を通す" || ng "4 周目: $(cat "$T/rg.out") $(cat "$T/hook.out")"
# 改ざん: 前回の記録とつながらない差分レビューは記録しない
echo 'r' > p3.js; G add p3.js; G commit -qm more
run --out .review-reports/i5
python3 - "$latest" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["head_sha"]="0"*40; json.dump(d,open(p,"w"),ensure_ascii=False,indent=2)
PY
rec13 .review-reports/i5 --verdict pass && ng "前回の記録とつながらない差分レビューを記録できた" || ok "比較元が前回の記録の head_sha でない差分レビューは記録しない"
# --full で全体を強制できる。規模の小さいブランチは常に全体
run --out .review-reports/i6 --full
[ "$(sget .review-reports/i6/scope.json scope)" = "full" ] && ok "--full なら全体をレビューする" || ng "--full: $(cat .review-reports/i6/scope.json 2>&1)"
rm -f .ai-review/escalation-rules.local.txt
rec13 .review-reports/i6 --verdict pass >/dev/null 2>&1
echo 's' >> p3.js; G commit -qam small
run --out .review-reports/i7
[ "$(sget .review-reports/i7/scope.json scope)" = "full" ] && ok "差分が小さいブランチは毎回全体をレビューする" || ng "小さい差分: $(cat .review-reports/i7/scope.json 2>&1)"
# 深掘り（--security）は同じ run の比較範囲を使う
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
rec13 .review-reports/i7 --verdict pass >/dev/null 2>&1
echo 't' >> p1.js; G commit -qam t
run --out .review-reports/i8; run --out .review-reports/i8 --security
[ "$(cat .review-reports/i8/reviewed_base.security 2>/dev/null)" = "$(sget .review-reports/i8/scope.json since)" ] && ok "差分レビューの深掘りも同じ比較範囲を使う" || ng "深掘りの比較元: $(cat .review-reports/i8/reviewed_base.security 2>&1)"
rm -rf .ai-review
# 昇格判定の --no-size
echo '{}' > /dev/null
o="$(bash "$here/escalation-check.sh" --no-size --rules <(printf 'max_files 0\nmax_added 0\n') --local-rules /dev/null)"
printf '%s' "$o" | grep -q 'C:size' && ng "--no-size でも規模で昇格した: $o" || ok "--no-size なら規模では昇格しない"
printf '%s' "$o" | grep -q '"size_skipped":true' && ok "規模の判定を飛ばしたことを残す" || ng "size_skipped なし: $o"

echo "13a. --incremental なら小さい差分でも差分レビューにする"
G checkout -q -b inc3 origin/main
echo 'w' > w1.js; G add w1.js; G commit -qm small1
run --out .review-reports/k1; rec13 .review-reports/k1 --verdict pass >/dev/null 2>&1
echo 'w2' >> w1.js; G commit -qam small2
run --out .review-reports/k2
[ "$(sget .review-reports/k2/scope.json scope)" = "full" ] && ok "小さい差分は既定では全体" || ng "k2: $(cat .review-reports/k2/scope.json)"
run --out .review-reports/k3 --incremental
[ "$(sget .review-reports/k3/scope.json scope)" = "incremental" ] && ok "--incremental なら小さい差分でも差分レビュー" || ng "k3: $(cat .review-reports/k3/scope.json)"

echo "13b. 1 周目で深掘りが加わったブランチは、最後の全体レビューでも深掘りを加える"
G checkout -q -b inc2 origin/main
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
echo 'u' > u1.js; echo 'v' > u2.js; G add u1.js u2.js; G commit -qm big2
run --out .review-reports/j1; run --out .review-reports/j1 --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/j1/report.md >"$T/rg.out" 2>&1 || ng "j1 の記録: $(cat "$T/rg.out")"
[ "$(jget chain_escalated)" = "true" ] && ok "1 周目で深掘りが加わったことを記録に残す（chain_escalated）" || ng "chain_escalated=$(jget chain_escalated)"
echo 'u fixed' > u1.js; G commit -qam fixu
run --out .review-reports/j2
[ "$(sget .review-reports/j2/scope.json scope)" = "incremental" ] && [ "$(sget .review-reports/j2/scope.json force_escalation)" != "true" ] && ok "差分レビューの周は、その周の差分で深掘りを判定する（強制しない）" || ng "j2: $(cat .review-reports/j2/scope.json)"
rec13 .review-reports/j2 --verdict pass || ng "j2 の記録: $(cat "$T/rg.out")"
[ "$(jget chain_escalated)" = "true" ] && ok "chain_escalated を差分レビューの記録にも引き継ぐ" || ng "引き継ぎ chain_escalated=$(jget chain_escalated)"
run --out .review-reports/j3
[ "$(sget .review-reports/j3/scope.json scope)" = "full" ] && [ "$(sget .review-reports/j3/scope.json force_escalation)" = "true" ] && ok "最後の全体レビューでは深掘りを強制する" || ng "j3: $(cat .review-reports/j3/scope.json)"
grep -q '"escalate": *true' .review-reports/j3/escalation.json && grep -q 'F:chain' .review-reports/j3/escalation.json && ok "escalation.json に昇格の理由（F:chain）を残す" || ng "j3 escalation: $(cat .review-reports/j3/escalation.json)"
rec13 .review-reports/j3 --verdict pass && ng "最後の全体レビューを深掘りなしで記録できた" || ok "最後の全体レビューは深掘りなしでは記録しない"
run --out .review-reports/j3 --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/j3/report.md >"$T/rg.out" 2>&1 && [ "$(jget full_count)" = "2" ] && hook \
  && ok "深掘りを加えた最後の全体レビューが通れば push を通す" || ng "j3 の記録: $(cat "$T/rg.out") $(cat "$T/hook.out")"
rm -rf .ai-review

echo "12a. インストール先に依存しない"
grep -q '__AI_REVIEW_SKILL_DIR__' "$HOOK" && ok "pre-push はスキルの場所を埋め込む場所（__AI_REVIEW_SKILL_DIR__）を持つ" || ng "pre-push にスキルの場所の埋め込み口が無い"
sd0="$here/.."; grep -rn '~/.claude/skills/ai-review' "$sd0/hooks" "$sd0/scripts/gate.py" "$sd0/scripts/resolve-item.sh" "$sd0/scripts/record-gate.sh" "$sd0/scripts/run-reviews.sh" >/dev/null && ng "スクリプト・フックに ~/.claude/skills/ai-review の決め打ちが残っている" || ok "スクリプト・フックに導入先の決め打ちが無い"
echo "12. JEV・ECC への依存が残っていない"
sd="$here/.."
[ ! -e "$sd/scripts/jev-judge.py" ] && [ ! -e "$sd/scripts/jev-escalation.py" ] && ok "JEV のスクリプトを削除" || ng "JEV のスクリプトが残っている"
grep -qi 'jev' "$sd/SKILL.md" "$sd/scripts/run-reviews.sh" "$sd/scripts/record-gate.sh" "$sd/hooks/pre-push" && ng "JEV の記述が残っている" || ok "SKILL.md・スクリプトに JEV の記述なし"
grep -q 'commands/code-review.md\|ECC' "$sd/SKILL.md" "$sd/scripts/run-reviews.sh" && ng "ECC への依存が残っている" || ok "ECC（~/.claude/commands/code-review.md）に依存しない"

echo "13d. 差分レビューの穴（2026-10-12 の /ai-review の指摘 R1〜R5）"
mkdir -p .ai-review
# R1: 同じ HEAD で回し直しても、全体レビューの回数は増やさない
G checkout -q -b fc1 origin/main
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
echo 1 > d1.js; echo 2 > d2.js; G add d1.js d2.js; G commit -qm big
for r in d1 d2; do  # 大きいブランチの 1 周目（規模で深掘り）と、同じ HEAD での回し直し
  AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/$r; run --out .review-reports/$r --security
  bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/$r/report.md >"$T/rg.out" 2>&1 || ng "$r の記録: $(cat "$T/rg.out")"
done
[ "$(jget full_count)" = "1" ] && ok "同じ HEAD の回し直しでは full_count を増やさない（R1）" || ng "full_count=$(jget full_count)"
echo 3 >> d1.js; G commit -qam fix1
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/d3
[ "$(sget .review-reports/d3/scope.json scope)" = "incremental" ] && ok "次の周は差分レビュー" || ng "d3: $(cat .review-reports/d3/scope.json)"
rec13 .review-reports/d3 --verdict pass >/dev/null 2>&1
hook >/dev/null 2>&1 && ng "最後の全体レビューを経ずに push を通した（R1）" || ok "最後の全体レビューを経ていなければ push を止める（R1）"
# R2: 差分レビューでも、秘密情報の判定はブランチ全体で行う
G checkout -q -b sec1 origin/main
echo 1 > e1.js; echo 2 > e2.js; echo 'K=1' > .env; G add -f e1.js e2.js .env; G commit -qm withenv
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/s1; run --out .review-reports/s1 --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/s1/report.md >"$T/rg.out" 2>&1 || ng "s1 の記録: $(cat "$T/rg.out")"
echo 3 >> e1.js; G commit -qam e
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/s2
[ "$(sget .review-reports/s2/scope.json scope)" = "incremental" ] || ng "s2 が差分レビューにならない: $(cat .review-reports/s2/scope.json)"
grep -q '\.env' .review-reports/s2/escalation.json && ok "差分の外の .env も secret_paths に残す（R2）" || ng "s2: $(cat .review-reports/s2/escalation.json)"
grep -q 'UNAVAILABLE devin-review' .review-reports/s2/status.txt && ! grep -q '^started codex\|^FALLBACK' .review-reports/s2/status.txt && ok "その場合は Devin も Codex も起動しない（R2）" || ng "s2 status: $(cat .review-reports/s2/status.txt)"
# R3: 1 周目が小さく、後で上限を超えたブランチは、規模による深掘りを求める
G checkout -q -b sz1 origin/main
rm -f .ai-review/escalation-rules.local.txt
echo 1 > z1.js; G add z1.js; G commit -qm small
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/z1; rec13 .review-reports/z1 --verdict pass >"$T/rg.out" 2>&1 || ng "z1 の記録: $(cat "$T/rg.out")"
printf 'max_files 2\n' > .ai-review/escalation-rules.local.txt
echo 2 > z2.js; echo 3 > z3.js; G add z2.js z3.js; G commit -qm grow
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/z2
grep -q 'F:size' .review-reports/z2/escalation.json && grep -q '"escalate": *true' .review-reports/z2/escalation.json && ok "後で大きくなったブランチは規模で深掘りを求める（R3）" || ng "z2: $(cat .review-reports/z2/escalation.json) / $(cat .review-reports/z2/scope.json)"
# R5: 差分レビューでは、差分に入っていないファイルの fixed は再レビュー済みにしない
G checkout -q -b fx1 origin/main
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
echo 1 > f1.js; echo 2 > f2.js; G add f1.js f2.js; G commit -qm big
run --out .review-reports/x1
echo '[{"id":"R1","source":"own-review","file":"f1.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","category":"correctness","summary":"f1 の不具合","high_risk":false}]' > "$T/x1-items.json"
rec13 .review-reports/x1 --verdict must-address --items "$T/x1-items.json" >/dev/null 2>&1
bash "$RI" --id R1 --fixed --note "直した（嘘）" >/dev/null 2>&1
echo 3 >> f2.js; G commit -qam unrelated
run --out .review-reports/x2; rec13 .review-reports/x2 --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); s={i["id"]: i["status"] for i in d["must_address"]}; sys.exit(0 if s.get("carry-R1") == "open" and "prev-R1" not in s else 1)' && ok "差分に入っていないファイルの fixed は open のまま引き継ぐ（R5）" || ng "x2: $(python3 -c 'import json; print([(i["id"], i["status"]) for i in json.load(open(__import__("os").environ["LATEST"]))["must_address"]])')"
G checkout -q -b fx2 origin/main
echo 1 > g1.js; echo 2 > g2.js; G add g1.js g2.js; G commit -qm big
run --out .review-reports/y1
sed 's/f1/g1/g' "$T/x1-items.json" > "$T/y1-items.json"
rec13 .review-reports/y1 --verdict must-address --items "$T/y1-items.json" >/dev/null 2>&1
bash "$RI" --id R1 --fixed --note "直した" >/dev/null 2>&1
echo 3 >> g1.js; G commit -qam fixg1
run --out .review-reports/y2; rec13 .review-reports/y2 --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); s={i["id"]: i["status"] for i in d["must_address"]}; sys.exit(0 if s.get("prev-R1") == "fixed" else 1)' && ok "差分に入ったファイルの fixed は再レビュー済みにする（R5）" || ng "y2: $(python3 -c 'import json; print([(i["id"], i["status"]) for i in json.load(open(__import__("os").environ["LATEST"]))["must_address"]])')"
rm -rf .ai-review

echo "13e. 差分レビューの穴（2 回目の /ai-review の指摘 S1〜S7）"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
ids(){ python3 -c 'import json; print(" ".join("%s:%s" % (i["id"], i["status"]) for i in json.load(open(__import__("os").environ["LATEST"]))["must_address"]))'; }
mk(){ printf '[{"id":"%s","source":"own-review","file":"%s","line":1,"tier":"%s","severity":"Medium","category":"%s","summary":"%s","high_risk":%s}]' "$1" "$2" "$3" "$4" "$5" "$6" > "$T/$1-$7.json"; echo "$T/$1-$7.json"; }
# S1: 深掘りを済ませていない記録とは、チェーンをつながない
G checkout -q -b e1 origin/main
echo 1 > k1.js; echo 2 > k2.js; G add k1.js k2.js; G commit -qm big
run --out .review-reports/e1a
bash "$RG" --verdict pass --escalate true --escalation-done false --report .review-reports/e1a/report.md >/dev/null 2>&1
echo 3 >> k1.js; G commit -qam e1
run --out .review-reports/e1b
[ "$(sget .review-reports/e1b/scope.json scope)" = "full" ] && ok "深掘りが済んでいない記録の次は全体レビュー（S1）" || ng "e1b: $(cat .review-reports/e1b/scope.json)"
# S2・S3: パスの形・削除で fixed を open に戻さない
G checkout -q -b e2 origin/main
echo 1 > m1.js; echo 2 > m2.js; echo 3 > m3.js; G add m1.js m2.js m3.js; G commit -qm big
run --out .review-reports/e2a
python3 - "$T/e2.json" <<'PY'
import json, sys
it = lambda i, f: {"id": i, "source": "own-review", "file": f, "line": 1, "tier": "MUST-ADDRESS", "severity": "Medium",
                   "category": "correctness", "summary": "x " + i, "high_risk": False}
json.dump([it("P1", "./m1.js"), it("P2", "m2.js")], open(sys.argv[1], "w"))
PY
rec13 .review-reports/e2a --verdict must-address --items "$T/e2.json" >/dev/null 2>&1
bash "$RI" --id P1 --fixed --note n >/dev/null 2>&1; bash "$RI" --id P2 --fixed --note n >/dev/null 2>&1
echo 4 >> m1.js; G rm -q m2.js; G commit -qam fix
run --out .review-reports/e2b; rec13 .review-reports/e2b --verdict pass >/dev/null 2>&1
case " $(ids) " in *" prev-P1:fixed "*) ok "./ 付きのパスの fixed も、差分に入っていれば再レビュー済み（S2）" ;; *) ng "S2: $(ids)" ;; esac
case " $(ids) " in *" prev-P2:fixed "*) ok "ファイルを消して直した fixed も再レビュー済み（S3）" ;; *) ng "S3: $(ids)" ;; esac
# S4: 引き継ぐ項目の ID を重ねない
G checkout -q -b e4 origin/main
echo 1 > n1.js; echo 2 > n2.js; G add n1.js n2.js; G commit -qm big
run --out .review-reports/e4a; rec13 .review-reports/e4a --verdict must-address --items "$(mk R1 n1.js MUST-ADDRESS correctness first false a)" >/dev/null 2>&1
echo 3 >> n2.js; G commit -qam e4b
run --out .review-reports/e4b; rec13 .review-reports/e4b --verdict must-address --items "$(mk R1 n2.js MUST-ADDRESS correctness second false b)" >/dev/null 2>&1
echo 4 >> n2.js; G commit -qam e4c
run --out .review-reports/e4c; rec13 .review-reports/e4c --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); x=[i["id"] for i in d["must_address"]]; sys.exit(0 if len(x)==len(set(x))==2 else 1)' && ok "引き継ぐ項目の ID は一意（S4）" || ng "S4: $(ids)"
# S5: 差分レビューで引き継ぐ accepted は、検証と人の承認をやり直す
G checkout -q -b e5 origin/main
echo 1 > q1.js; echo 2 > q2.js; G add q1.js q2.js; G commit -qm big
run --out .review-reports/e5a; rec13 .review-reports/e5a --verdict must-address --items "$(mk A1 q1.js MUST-ADDRESS correctness acc false a)" >/dev/null 2>&1
bash "$RI" --id A1 --accepted --reason "呼び出し元 q2.js で弾いている" >/dev/null 2>&1; bash "$RI" --id A1 --verifier upheld --note ok >/dev/null 2>&1
echo 3 >> q2.js; G commit -qam e5b
run --out .review-reports/e5b; rec13 .review-reports/e5b --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); a=[i for i in d["must_address"] if i["id"].endswith("A1")][0]; sys.exit(0 if a.get("verifier") == "pending" else 1)' && ok "引き継いだ accepted は検証をやり直す（S5）" || ng "S5: $(python3 -c 'import json; print(json.load(open(__import__("os").environ["LATEST"]))["must_address"])')"
# S6: BLOCK・高リスク・セキュリティの fixed の次は全体レビュー
G checkout -q -b e6 origin/main
echo 1 > r1.js; echo 2 > r2.js; G add r1.js r2.js; G commit -qm big
run --out .review-reports/e6a; rec13 .review-reports/e6a --verdict block --items "$(mk B1 r1.js BLOCK correctness blk false a)" >/dev/null 2>&1
bash "$RI" --id B1 --fixed --note n >/dev/null 2>&1
echo 3 >> r1.js; G commit -qam e6b
run --out .review-reports/e6b
[ "$(sget .review-reports/e6b/scope.json scope)" = "full" ] && ok "BLOCK の fixed の次は全体レビュー（S6）" || ng "S6: $(cat .review-reports/e6b/scope.json)"
rm -rf .ai-review
# S7: 混み合いの判定は Codex のエラー行に絞る
G checkout -q -b e7 origin/main
echo c > c7.js; G add c7.js; G commit -qm c7
AI_REVIEW_CAPACITY_WAIT=0 AI_REVIEW_DRY_FAIL="codex-review:mention" run --out .review-reports/e7 --no-devin
grep -q '混み合い' .review-reports/e7/status.txt && ng "at capacity を含むだけの別の失敗で回し直した（S7）" || ok "Codex の混み合いのエラー行でなければ回し直さない（S7）"

echo "13f. 差分レビューの穴（3 回目の /ai-review の指摘 T1〜T8）"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# T1: run の後に重い項目を fixed にしても、差分レビューの記録では再レビュー済みにしない
G checkout -q -b f1 origin/main
echo 1 > w1.js; echo 2 > w2.js; G add w1.js w2.js; G commit -qm big
run --out .review-reports/t1a; rec13 .review-reports/t1a --verdict block --items "$(mk B1 w1.js BLOCK correctness blk false t1)" >/dev/null 2>&1
echo 3 >> w1.js; G commit -qam t1b
run --out .review-reports/t1b
bash "$RI" --id B1 --fixed --note n >/dev/null 2>&1
rec13 .review-reports/t1b --verdict pass && ng "run の後に付けた重い fixed を差分レビューで通した（T1）" || ok "重い fixed が前回にあれば、差分レビューの記録を拒む（T1）"
# T2: 規模の深掘りを求める周は、全体を見る
[ "$(sget .review-reports/z2/scope.json scope)" = "full" ] && ok "規模の深掘り（F:size）を求める周は全体レビュー（T2）" || ng "T2: $(cat .review-reports/z2/scope.json)"
# T3: 差分に入らず open に戻した fixed を、また fixed にしたら全体で確かめる
G checkout -q -b f3 origin/main
echo 1 > v1.js; echo 2 > v2.js; G add v1.js v2.js; G commit -qm big
run --out .review-reports/t3a; rec13 .review-reports/t3a --verdict must-address --items "$(mk M1 v1.js MUST-ADDRESS correctness m false t3)" >/dev/null 2>&1
bash "$RI" --id M1 --fixed --note n >/dev/null 2>&1
echo 3 >> v2.js; G commit -qam t3b
run --out .review-reports/t3b; rec13 .review-reports/t3b --verdict pass >/dev/null 2>&1
bash "$RI" --id carry-M1 --fixed --note n >/dev/null 2>&1
echo 4 >> v2.js; G commit -qam t3c
run --out .review-reports/t3c
[ "$(sget .review-reports/t3c/scope.json scope)" = "full" ] && ok "open に戻した fixed をまた fixed にしたら全体レビュー（T3）" || ng "T3: $(cat .review-reports/t3c/scope.json)"
# T4: 引き継いだ項目にも、今の高リスクの決まりを当てる
G checkout -q -b f4 origin/main
mkdir -p hr; echo 1 > hr/x.js; echo 2 > u9.js; G add hr/x.js u9.js; G commit -qm big
run --out .review-reports/t4a; rec13 .review-reports/t4a --verdict must-address --items "$(mk H1 hr/x.js MUST-ADDRESS correctness h false t4)" >/dev/null 2>&1
printf 'max_files 1\npath ^hr/\n' > .ai-review/escalation-rules.local.txt
echo 3 >> u9.js; G commit -qam t4b
run --out .review-reports/t4b; rec13 .review-reports/t4b --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); h=[i for i in d["must_address"] if i["id"].endswith("H1")][0]; sys.exit(0 if h["high_risk"] is True else 1)' && ok "引き継いだ項目に、後から足した path ルールの高リスクを当てる（T4）" || ng "T4: $(ids)"
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# T5: 日本語名のファイルを消して直した fixed も照合できる
G checkout -q -b f5 origin/main
echo 1 > 日本語.js; echo 2 > y5.js; echo 3 > y6.js; G add 日本語.js y5.js y6.js; G commit -qm big
run --out .review-reports/t5a; rec13 .review-reports/t5a --verdict must-address --items "$(mk J1 日本語.js MUST-ADDRESS correctness j false t5)" >/dev/null 2>&1
bash "$RI" --id J1 --fixed --note n >/dev/null 2>&1
G rm -q 日本語.js; G commit -qm del
git config core.quotePath true
run --out .review-reports/t5b; rec13 .review-reports/t5b --verdict pass >/dev/null 2>&1
git config --unset core.quotePath
[ "$(sget .review-reports/t5b/scope.json scope)" = "incremental" ] || ng "t5b が差分レビューにならない: $(cat .review-reports/t5b/scope.json)"
case " $(ids) " in *" prev-J1:fixed "*) ok "日本語名のファイルを消して直した fixed も再レビュー済み（T5）" ;; *) ng "T5: $(ids)" ;; esac
# T5n: 改行・末尾の空白・:行番号 を含む名前のファイルで、fixed のファイルが「差分にある」と見せかけない（ai-review#5 の 8）
G checkout -q -b f8 origin/main
echo 1 > n8.js; echo 2 > n9.js; G add n8.js n9.js; G commit -qm big
run --out .review-reports/t5n1; rec13 .review-reports/t5n1 --verdict must-address --items "$(mk N1 n8.js MUST-ADDRESS correctness n false t5n)" >/dev/null 2>&1
bash "$RI" --id N1 --fixed --note "直した（嘘）" >/dev/null 2>&1
nlname="$(printf 'n8.js\nzz')"
echo x > "$nlname"; echo x > 'n8.js '; echo x > 'n8.js:12'; G add -- "$nlname" 'n8.js ' 'n8.js:12'; G commit -qm trick
run --out .review-reports/t5n2; rec13 .review-reports/t5n2 --verdict pass >/dev/null 2>&1
[ "$(sget .review-reports/t5n2/scope.json scope)" = "incremental" ] || ng "t5n2 が差分レビューにならない: $(cat .review-reports/t5n2/scope.json)"
case " $(ids) " in *" carry-N1:open "*) ok "改行・空白・:行番号 を含む名前のファイルでは、別のファイルの fixed を再レビュー済みにしない（T5n）" ;; *) ng "T5n: $(ids)" ;; esac
# 逆向き: 変わった名前のファイルに付いた fixed を、普通の名前のファイルや CR と LF だけが違うファイルの変更で
# 再レビュー済みにしない。実在しない「v8.js:3」のような書き方の揺れは、これまでどおり v8.js と照合する。
# 書き方の揺れ（u8.js:3）と同じ名前のファイルを差分に足しても、u8.js の fixed を片づけたことにしない
G checkout -q -b f9 origin/main
lfname="$(printf 'c8\nzz.js')"; crname="$(printf 'c8\rzz.js')"
echo 1 > w8.js; echo 2 > 'w8.js:12'; echo 3 > "$lfname"; echo 4 > v8.js; echo 5 > u8.js; G add -- w8.js 'w8.js:12' "$lfname" v8.js u8.js; G commit -qm big
python3 - "$T/t5r.json" <<'PY'
import json, sys
it = lambda i, f: {"id": i, "source": "own-review", "file": f, "line": 1, "tier": "MUST-ADDRESS", "severity": "Medium",
                   "category": "correctness", "summary": "x " + i, "high_risk": False}
json.dump([it("B1", "w8.js:12"), it("C1", "c8\nzz.js"), it("V1", "v8.js:3"), it("U1", "u8.js:3")], open(sys.argv[1], "w"))
PY
run --out .review-reports/t5r1; rec13 .review-reports/t5r1 --verdict must-address --items "$T/t5r.json" >/dev/null 2>&1
for i in B1 C1 V1 U1; do bash "$RI" --id $i --fixed --note "直した" >/dev/null 2>&1; done
echo 5 >> w8.js; echo 6 > "$crname"; echo 7 >> v8.js; echo 8 > 'u8.js:3'; G add -- w8.js "$crname" v8.js 'u8.js:3'; G commit -qm trick2
run --out .review-reports/t5r2; rec13 .review-reports/t5r2 --verdict pass >/dev/null 2>&1
[ "$(sget .review-reports/t5r2/scope.json scope)" = "incremental" ] || ng "t5r2 が差分レビューにならない: $(cat .review-reports/t5r2/scope.json)"
case " $(ids) " in *" carry-B1:open "*) ok "実在する w8.js:12 の fixed を、w8.js の変更で再レビュー済みにしない（T5n）" ;; *) ng "T5n（:行番号の逆向き）: $(ids)" ;; esac
case " $(ids) " in *" carry-C1:open "*) ok "LF を含む名前の fixed を、CR だけが違う名前の変更で再レビュー済みにしない（T5n）" ;; *) ng "T5n（CR と LF）: $(ids)" ;; esac
case " $(ids) " in *" prev-V1:fixed "*) ok "実在しない v8.js:3 は v8.js と照合し、変更があれば再レビュー済みにする（T5n）" ;; *) ng "T5n（書き方の揺れ）: $(ids)" ;; esac
case " $(ids) " in *" carry-U1:open "*) ok "書き方の揺れ u8.js:3 と同じ名前のファイルを足しても、u8.js の fixed を再レビュー済みにしない（T5n）" ;; *) ng "T5n（揺れと同名のファイル）: $(ids)" ;; esac
# 2 周に分けても同じ: 引き継いだ項目が指すファイルは、項目を最初に記録した周の木で決める（直前の周の木ではない）
G checkout -q -b f10 origin/main
echo 1 > x8.js; echo 2 > x9.js; G add x8.js x9.js; G commit -qm big
run --out .review-reports/t5s1; rec13 .review-reports/t5s1 --verdict must-address --items "$(mk X1 'x8.js:12' MUST-ADDRESS correctness x false t5s)" >/dev/null 2>&1
echo 3 > 'x8.js:12'; G add -- 'x8.js:12'; G commit -qm add-decoy
run --out .review-reports/t5s2; rec13 .review-reports/t5s2 --verdict pass >/dev/null 2>&1
bash "$RI" --id carry-X1 --fixed --note "直した（嘘）" >/dev/null 2>&1
echo 4 >> 'x8.js:12'; G add -- 'x8.js:12'; G commit -qm touch-decoy
run --out .review-reports/t5s3; rec13 .review-reports/t5s3 --verdict pass >/dev/null 2>&1
[ "$(sget .review-reports/t5s3/scope.json scope)" = "incremental" ] || ng "t5s3 が差分レビューにならない: $(cat .review-reports/t5s3/scope.json)"
case " $(ids) " in *" carry-X1:open "*) ok "間の周に足した同名のファイルで、引き継いだ項目の指す先をすり替えさせない（T5n）" ;; *) ng "T5n（2 周に分けたすり替え）: $(ids)" ;; esac
# T6・T7: 引き継ぎだけでも must-address で記録でき、同じ run を記録し直せる
G checkout -q -b f6 origin/main
echo 1 > s1.js; echo 2 > s2.js; G add s1.js s2.js; G commit -qm big
run --out .review-reports/t6a; rec13 .review-reports/t6a --verdict must-address --items "$(mk O1 s1.js MUST-ADDRESS correctness o false t6)" >/dev/null 2>&1
echo 3 >> s2.js; G commit -qam t6b
run --out .review-reports/t6b
rec13 .review-reports/t6b --verdict must-address && ok "引き継ぎだけでも must-address で記録できる（T6）" || ng "T6: $(cat "$T/rg.out")"
rec13 .review-reports/t6b --verdict must-address && case " $(ids) " in *" carry-O1:open "*) ok "同じ差分レビューの run を記録し直せ、引き継ぎも残る（T7）" ;; *) ng "T7 の引き継ぎ: $(ids)" ;; esac || ng "T7: $(cat "$T/rg.out")"
rm -rf .ai-review
# T8: 混み合いの判定は pipefail の下でも正しく真になる
grep -q "grep -qE '^(ERROR|error)" "$RR" && ng "tail | grep -q のまま（T8）" || ok "混み合いの判定で grep -q をパイプの後ろに置かない（T8）"

echo "13g. 差分レビューの穴（4 回目の /ai-review の指摘 U1〜U4）"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# U1: fixed で引き継ぐ項目にも今の高リスクの決まりを当て、高リスクなら全体で確かめる
G checkout -q -b g1 origin/main
mkdir -p hq; echo 1 > hq/a.js; echo 2 > g9.js; G add hq/a.js g9.js; G commit -qm big
run --out .review-reports/u1a; rec13 .review-reports/u1a --verdict must-address --items "$(mk L1 hq/a.js MUST-ADDRESS correctness l false u1)" >/dev/null 2>&1
bash "$RI" --id L1 --fixed --note n >/dev/null 2>&1
printf 'max_files 1\npath ^hq/\n' > .ai-review/escalation-rules.local.txt
echo 3 >> hq/a.js; G commit -qam u1b
run --out .review-reports/u1b
[ "$(sget .review-reports/u1b/scope.json scope)" = "full" ] && ok "後から高リスクになった fixed の次は全体レビュー（U1）" || ng "U1: $(cat .review-reports/u1b/scope.json)"
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# U2: 予備の処理が失敗しても Codex を止める
grep -q 'secret_full_failed=1' "$RR" && grep -q 'secret_full_failed' "$RR" && ok "ブランチ全体の秘密情報の判定に失敗したら、シェルの側で Codex を止める（U2）" || ng "U2: 止める処理が無い"
# U3: 同じ HEAD の全体レビューの run を記録し直せる（深掘りを後から済ませた場合）
G checkout -q -b g3 origin/main
echo 1 > g31.js; echo 2 > g32.js; G add g31.js g32.js; G commit -qm big
run --out .review-reports/u3a; rec13 .review-reports/u3a --verdict pass >/dev/null 2>&1
echo 3 >> g31.js; G commit -qam u3b
run --out .review-reports/u3b; rec13 .review-reports/u3b --verdict pass >/dev/null 2>&1
run --out .review-reports/u3c
[ "$(sget .review-reports/u3c/scope.json scope)" = "full" ] || ng "u3c が全体にならない: $(cat .review-reports/u3c/scope.json)"
bash "$RG" --verdict pass --escalate true --escalation-done false --report .review-reports/u3c/report.md >/dev/null 2>&1
run --out .review-reports/u3c --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/u3c/report.md >"$T/rg.out" 2>&1 && [ "$(jget full_count)" = "2" ] && ok "深掘りを後から済ませて、同じ全体レビューを記録し直せる（U3）" || ng "U3: $(cat "$T/rg.out") full_count=$(jget full_count)"
rm -rf .ai-review
# U4: 差分レビューの起点が違うときは、そのことを言う
grep -q '差分レビューの起点' "$RG" && ok "差分レビューの起点が違うときのエラー文を分ける（U4）" || ng "U4: エラー文が分かれていない"

echo "13h. 1 段前の記録（_previous）まわり（5 回目の /ai-review の指摘 V1〜V3）"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# V1: つながらなかった記録は、記録し直しのつなぎ先にしない
G checkout -q -b h1 origin/main
echo 1 > o1.js; echo 2 > o2.js; G add o1.js o2.js; G commit -qm big
run --out .review-reports/v1a; rec13 .review-reports/v1a --verdict pass >/dev/null 2>&1
G checkout -q -b h1b origin/main
echo 1 > o3.js; echo 2 > o4.js; G add o3.js o4.js; G commit -qm other
run --out .review-reports/v1b; rec13 .review-reports/v1b --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); p=d.get("_previous"); p=json.loads(p) if isinstance(p,str) and p else p; sys.exit(0 if not p else 1)' && ok "つながらなかった前の記録は _previous に残さない（V1）" || ng "V1: $(python3 -c 'import json; print(json.load(open(__import__("os").environ["LATEST"])).get("_previous"))' | head -c 200)"
# V2: _previous の中のキーを pre-push が拾わない
G checkout -q -b h2 origin/main
echo 1 > o5.js; echo 2 > o6.js; G add o5.js o6.js; G commit -qm big
run --out .review-reports/v2a; rec13 .review-reports/v2a --verdict pass >/dev/null 2>&1
echo 3 >> o5.js; G commit -qam v2b
run --out .review-reports/v2b; rec13 .review-reports/v2b --verdict pass >/dev/null 2>&1
python3 -c 'import json,sys; d=json.load(open(__import__("os").environ["LATEST"])); sys.exit(0 if isinstance(d.get("_previous"), str) and json.loads(d["_previous"]).get("head_sha") else 1)' && ok "_previous は JSON の文字列で持つ（入れ子のキーを pre-push の grep が拾わない）（V2）" || ng "V2: $(python3 -c 'import json; print(type(json.load(open(__import__("os").environ["LATEST"])).get("_previous")))')"
! grep -q '^    "dry_run"\|^  "_previous": {' "$latest" && ok "記録の入れ子に dry_run のキーが出ない（V2）" || ng "V2: 入れ子のキー"
# V3: サブディレクトリから相対パスで記録しても、同じ run だと分かる
mkdir -p sub; ( cd sub && bash "$RG" --verdict pass --escalate false --escalation-done false --report ../.review-reports/v2b/report.md >"$T/rg.out" 2>&1 ) && ok "サブディレクトリから相対パスで同じ run を記録し直せる（V3）" || ng "V3: $(cat "$T/rg.out")"
rm -rf .ai-review sub

echo "13i. 6 回目の /ai-review の指摘 W1〜W4"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# W1: レビュアーが全部失敗した記録とはチェーンをつながない
G checkout -q -b i1 origin/main
echo 1 > a91.js; echo 2 > a92.js; G add a91.js a92.js; G commit -qm big
run --out .review-reports/w1a; rec13 .review-reports/w1a --verdict pass >/dev/null 2>&1
python3 - <<'PY'
import json
p = __import__("os").environ["LATEST"]; d = json.load(open(p))
d["sources"] = {"_none": {"level": "block", "detail": "全部未取得"}}; d["verdict"] = "block"
json.dump(d, open(p, "w"))
PY
echo 3 >> a91.js; G commit -qam w1b
run --out .review-reports/w1b
[ "$(sget .review-reports/w1b/scope.json scope)" = "full" ] && ok "レビュアーが全部失敗した記録の次は全体レビュー（W1）" || ng "W1: $(cat .review-reports/w1b/scope.json)"
# W2: 同じ出力先で回し直した run は、記録し直しとして扱わない
G checkout -q -b i2 origin/main
echo 1 > a93.js; echo 2 > a94.js; G add a93.js a94.js; G commit -qm big
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/w2a; run --out .review-reports/w2a --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/w2a/report.md >"$T/rg.out" 2>&1 || ng "w2a の記録: $(cat "$T/rg.out")"
sleep 1; AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/w2a; run --out .review-reports/w2a --security
grep -q '"size_skipped": *true' .review-reports/w2a/escalation.json || ng "w2a の回し直しで規模の判定を飛ばしていない: $(cat .review-reports/w2a/escalation.json)"
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/w2a/report.md >"$T/rg.out" 2>&1 && ok "同じ出力先で回し直した run も記録できる（W2）" || ng "W2: $(cat "$T/rg.out")"
# W4: 記録し直しでも、その間に付けた処理を残す
G checkout -q -b i4 origin/main
echo 1 > a95.js; echo 2 > a96.js; G add a95.js a96.js; G commit -qm big
run --out .review-reports/w4a
rec13 .review-reports/w4a --verdict must-address --items "$(mk Q1 a95.js MUST-ADDRESS correctness q false w4)" >/dev/null 2>&1
bash "$RI" --id Q1 --accepted --reason "a96.js で弾いている" >/dev/null 2>&1
rec13 .review-reports/w4a --verdict must-address --items "$T/Q1-w4.json" >/dev/null 2>&1
case " $(ids) " in *" Q1:accepted "*) ok "記録し直しでも、付けた accepted を残す（W4）" ;; *) ng "W4: $(ids)" ;; esac
# W3: 差分レビューの記録は、効いている pre-push が対応しているときだけ受け付ける
G checkout -q -b i3 origin/main
echo 1 > a97.js; echo 2 > a98.js; G add a97.js a98.js; G commit -qm big
run --out .review-reports/w3a; rec13 .review-reports/w3a --verdict pass >/dev/null 2>&1
echo 3 >> a97.js; G commit -qam w3b
run --out .review-reports/w3b
mkdir -p "$T/oldhooks"; printf '#!/bin/sh\n# ai-review-managed-hook\n# 古いフック（全体レビューの回数を見ない）\nexit 0\n' > "$T/oldhooks/pre-push"; chmod +x "$T/oldhooks/pre-push"
git config core.hooksPath "$T/oldhooks"
rec13 .review-reports/w3b --verdict pass && ng "古い pre-push のまま差分レビューを記録した（W3）" || ok "古い pre-push では差分レビューを記録しない（W3）"
grep -q 'pre-push' "$T/rg.out" && ok "pre-push の入れ替えを案内する（W3）" || ng "W3 の案内: $(cat "$T/rg.out")"
cp "$HOOK" "$T/oldhooks/pre-push"
rec13 .review-reports/w3b --verdict pass && ok "対応した pre-push なら記録できる（W3）" || ng "W3（新しいフック）: $(cat "$T/rg.out")"
git config --unset core.hooksPath
rm -rf .ai-review

echo "13j. 7 回目の /ai-review の指摘 X1〜X3"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# X1: 記録し直しでも、引き継いだ項目に付けた処理を残す
G checkout -q -b j1 origin/main
echo 1 > b11.js; echo 2 > b12.js; G add b11.js b12.js; G commit -qm big
run --out .review-reports/x1a; rec13 .review-reports/x1a --verdict must-address --items "$(mk C1 b11.js MUST-ADDRESS correctness c false x1)" >/dev/null 2>&1
echo 3 >> b12.js; G commit -qam x1b
run --out .review-reports/x1b; rec13 .review-reports/x1b --verdict must-address >/dev/null 2>&1
bash "$RI" --id carry-C1 --accepted --reason "b12.js で弾いている" >/dev/null 2>&1
rec13 .review-reports/x1b --verdict must-address >/dev/null 2>&1
case " $(ids) " in *" carry-C1:accepted "*) ok "記録し直しでも、引き継いだ項目の accepted を残す（X1）" ;; *) ng "X1: $(ids)" ;; esac
# X2: ai-review 以外のフックは「古い ai-review のフック」と取り違えない
echo 4 >> b12.js; G commit -qam x2
run --out .review-reports/x2
mkdir -p "$T/huskyhooks"; printf '#!/bin/sh\n. "$(dirname "$0")/_/husky.sh"\nnpx lint-staged\n' > "$T/huskyhooks/pre-push"
git config core.hooksPath "$T/huskyhooks"
rec13 .review-reports/x2 --verdict must-address && ok "ai-review 以外のフックなら、差分レビューの記録を拒まない（X2）" || ng "X2: $(cat "$T/rg.out")"
git config --unset core.hooksPath
# X3: --report にファイル名だけを渡しても、同じ run だと分かる
echo 5 >> b12.js; G commit -qam x3
run --out .review-reports/x3; ( cd .review-reports/x3 && bash "$RG" --verdict must-address --escalate false --escalation-done false --report report.md >"$T/rg.out" 2>&1 ) || ng "x3 の 1 回目: $(cat "$T/rg.out")"
( cd .review-reports/x3 && bash "$RG" --verdict must-address --escalate false --escalation-done false --report report.md >"$T/rg.out" 2>&1 ) && ok "--report にファイル名だけでも、同じ run を記録し直せる（X3）" || ng "X3: $(cat "$T/rg.out")"
rm -rf .ai-review

echo "13k. 混み合いの回し直しは 1 回だけ（8 回目の /ai-review の指摘 Y1）"
G checkout -q -b k1 origin/main
echo c > k91.js; G add k91.js; G commit -qm k1
AI_REVIEW_CAPACITY_WAIT=0 AI_REVIEW_DRY_FAIL="codex-review:capacity" AI_REVIEW_DRY_FAIL_RETRY=empty run --out .review-reports/y1 --no-devin
[ "$(grep -c '^retry codex-review' .review-reports/y1/status.txt)" = "1" ] && ok "混み合いの回し直しが空の出力でも、空出力の回し直しを重ねない（Y1）" || ng "Y1: $(grep '^retry' .review-reports/y1/status.txt)"

echo "13l. 9 回目の /ai-review の指摘 Z1・Z2"
mkdir -p .ai-review
# Z1: 規模の深掘りをユーザーが飛ばしたら、次の周から求め続けない
G checkout -q -b l1 origin/main
echo 1 > l11.js; G add l11.js; G commit -qm small
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/z1a; rec13 .review-reports/z1a --verdict pass >/dev/null 2>&1
printf 'max_files 2\n' > .ai-review/escalation-rules.local.txt
echo 2 > l12.js; echo 3 > l13.js; G add l12.js l13.js; G commit -qm grow
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/z1b
bash "$RG" --verdict pass --escalate true --escalation-done false --skipped-by-user true --reason "ユーザーが規模の深掘りを飛ばす" --report .review-reports/z1b/report.md >"$T/rg.out" 2>&1 || ng "z1b の記録: $(cat "$T/rg.out")"
echo 4 >> l12.js; G commit -qam z1c
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/z1c
[ "$(sget .review-reports/z1c/scope.json force_reason)" != "size" ] && ok "ユーザーが飛ばした規模の深掘りは、次の周から求め続けない（Z1）" || ng "Z1: $(cat .review-reports/z1c/scope.json)"
# Z2: 実行権の無い pre-push は、効いているフックとして扱わない
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
G checkout -q -b l2 origin/main
echo 1 > l21.js; echo 2 > l22.js; G add l21.js l22.js; G commit -qm big
run --out .review-reports/z2a; rec13 .review-reports/z2a --verdict pass >/dev/null 2>&1
echo 3 >> l21.js; G commit -qam z2b
run --out .review-reports/z2b
mkdir -p "$T/noexec"; cp "$HOOK" "$T/noexec/pre-push"; chmod -x "$T/noexec/pre-push"
git config core.hooksPath "$T/noexec"
rec13 .review-reports/z2b --verdict pass; grep -q '実行権' "$T/rg.out" && ok "実行権の無い pre-push はゲートが効いていないと注意する（Z2）" || ng "Z2: $(cat "$T/rg.out")"
git config --unset core.hooksPath
rm -rf .ai-review

echo "13m. 10 回目の /ai-review の指摘 AA1〜AA3"
# AA1: 小さいブランチでは、2 周目以降の全体レビューに深掘りを強制しない
G checkout -q -b m1 origin/main
echo 1 > m11.js; G add m11.js; G commit -qm small
run --out .review-reports/aa1a; run --out .review-reports/aa1a --security
bash "$RG" --verdict pass --escalate true --escalation-done true --report .review-reports/aa1a/report.md >"$T/rg.out" 2>&1 || ng "aa1a の記録: $(cat "$T/rg.out")"
echo 2 >> m11.js; G commit -qam aa1b
run --out .review-reports/aa1b
[ "$(sget .review-reports/aa1b/scope.json force_escalation)" = "false" ] && ok "小さいブランチの 2 周目の全体レビューには深掘りを強制しない（AA1）" || ng "AA1: $(cat .review-reports/aa1b/scope.json)"
rec13 .review-reports/aa1b --verdict pass && ok "その周は深掘りなしで記録できる（AA1）" || ng "AA1 の記録: $(cat "$T/rg.out")"
# AA2: --local の記録はチェーンの検査に入れない
echo 3 >> m11.js
run --out .review-reports/aa2 --local
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/aa2/report.md --mode local >"$T/rg.out" 2>&1 && ok "--local の記録は、深掘りが要る全体レビューとして拒まない（AA2）" || ng "AA2: $(cat "$T/rg.out")"
G checkout -q -- m11.js
# AA3: pre-push の案内は、未処理の項目があれば先に片づけるように言う
grep -q '未処理の項目があれば' "$HOOK" && ok "差分レビューの拒否の案内に、未処理の項目を先に片づけることを書く（AA3）" || ng "AA3: 案内が直っていない"

echo "13n. 11 回目の /ai-review の指摘 BB1・BB2"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# BB1: 差分レビューの途中で --local を記録しても、次の branch のレビューはチェーンにつながる
G checkout -q -b n1 origin/main
echo 1 > n91.js; echo 2 > n92.js; G add n91.js n92.js; G commit -qm big
run --out .review-reports/bb1a; rec13 .review-reports/bb1a --verdict pass >/dev/null 2>&1
echo 3 >> n91.js
run --out .review-reports/bb1l --local
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/bb1l/report.md --mode local >"$T/rg.out" 2>&1 || ng "bb1l の記録: $(cat "$T/rg.out")"
G commit -qam bb1b
run --out .review-reports/bb1b
[ "$(sget .review-reports/bb1b/scope.json scope)" = "incremental" ] && ok "--local の記録を挟んでも、次の branch のレビューは差分レビューにつながる（BB1）" || ng "BB1: $(cat .review-reports/bb1b/scope.json)"
rec13 .review-reports/bb1b --verdict pass >"$T/rg.out" 2>&1 && [ "$(jget full_count)" = "1" ] && ok "full_count も数え直さない（BB1）" || ng "BB1 の記録: $(cat "$T/rg.out") full_count=$(jget full_count)"
# BB2: つながっていない記録を記録し直しても、prev- の項目を残す
G checkout -q -b n2 origin/main
echo 1 > n93.js; echo 2 > n94.js; G add n93.js n94.js; G commit -qm big
run --out .review-reports/bb2a
bash "$RG" --verdict must-address --items "$(mk F1 n93.js MUST-ADDRESS correctness f false bb2)" --escalate true --escalation-done false --report .review-reports/bb2a/report.md >/dev/null 2>&1  # 深掘りを済ませていない（次とつながらない）記録
bash "$RI" --id F1 --fixed --note n >/dev/null 2>&1
echo 3 >> n93.js; G commit -qam bb2b
run --out .review-reports/bb2b --full; rec13 .review-reports/bb2b --verdict pass >/dev/null 2>&1
case " $(ids) " in *" prev-F1:fixed "*) : ;; *) ng "bb2b の前提: $(ids)" ;; esac
rec13 .review-reports/bb2b --verdict pass >/dev/null 2>&1
case " $(ids) " in *" prev-F1:fixed "*) ok "記録し直しても prev- の項目を残す（BB2）" ;; *) ng "BB2: $(ids)" ;; esac
rm -rf .ai-review

echo "13o. 12 回目の /ai-review の指摘 CC1〜CC3"
mkdir -p .ai-review; printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
# CC1: --local を挟んでも、同じ branch の run を記録し直せる
G checkout -q -b o1 origin/main
echo 1 > o91.js; echo 2 > o92.js; G add o91.js o92.js; G commit -qm big
run --out .review-reports/cc1a; rec13 .review-reports/cc1a --verdict pass >/dev/null 2>&1
echo 3 >> o91.js; G commit -qam cc1b
run --out .review-reports/cc1b; rec13 .review-reports/cc1b --verdict pass >/dev/null 2>&1
echo 4 >> o92.js
run --out .review-reports/cc1l --local
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/cc1l/report.md --mode local >/dev/null 2>&1
G checkout -q -- o92.js
rec13 .review-reports/cc1b --verdict pass && ok "--local を挟んでも、同じ差分レビューの run を記録し直せる（CC1）" || ng "CC1: $(cat "$T/rg.out")"
# CC2: 古い ai-review のフックは、実行権が無くても差分レビューの記録を拒む
G checkout -q -b o2 origin/main
echo 1 > o95.js; echo 2 > o96.js; G add o95.js o96.js; G commit -qm big
run --out .review-reports/cc2a; rec13 .review-reports/cc2a --verdict pass >/dev/null 2>&1
echo 3 >> o95.js; G commit -qam cc2
run --out .review-reports/cc2
[ "$(sget .review-reports/cc2/scope.json scope)" = "incremental" ] || ng "cc2 が差分レビューにならない: $(cat .review-reports/cc2/scope.json)"
mkdir -p "$T/oldnoexec"; printf '#!/bin/sh\n# ai-review-managed-hook\nexit 0\n' > "$T/oldnoexec/pre-push"; chmod -x "$T/oldnoexec/pre-push"
git config core.hooksPath "$T/oldnoexec"
rec13 .review-reports/cc2 --verdict pass && ng "実行権の無い古いフックのまま差分レビューを記録した（CC2）" || ok "古い ai-review のフックは、実行権が無くても差分レビューの記録を拒む（CC2）"
git config --unset core.hooksPath
# CC3: 昇格が求められていない記録の --skipped-by-user では、規模の深掘りを済んだ扱いにしない
G checkout -q -b o3 origin/main
rm -f .ai-review/escalation-rules.local.txt
echo 1 > o93.js; G add o93.js; G commit -qm small
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/cc3a
bash "$RG" --verdict pass --escalate false --escalation-done false --skipped-by-user true --reason r --report .review-reports/cc3a/report.md >/dev/null 2>&1
[ "$(jget chain_size_escalated)" = "false" ] && ok "昇格が求められていない記録の --skipped-by-user では、規模の深掘りを済んだ扱いにしない（CC3）" || ng "CC3: chain_size_escalated=$(jget chain_size_escalated)"
# DD1: 引き継げる BLOCK の項目が無い block の記録の次は、チェーンを保ったまま全体レビューにする（ai-review#5 の 9）。
# 差分レビューが引き継ぐのは項目だけなので、差分にすると block が消え、差分で何も出なければ pass で push できてしまう
printf 'max_files 1\n' > .ai-review/escalation-rules.local.txt
G checkout -q -b d91 origin/main
echo 1 > d91.js; echo 2 > d92.js; G add d91.js d92.js; G commit -qm big
run --out .review-reports/dd1a; rec13 .review-reports/dd1a --verdict pass
echo 3 >> d91.js; G commit -qam dd1b
run --out .review-reports/dd1b; rec13 .review-reports/dd1b --verdict pass
run --out .review-reports/dd1c; rec13 .review-reports/dd1c --verdict block
[ "$(jget verdict)" = "block" ] && [ "$(jget full_count)" = "2" ] || ng "DD1 の準備: verdict=$(jget verdict) full_count=$(jget full_count) $(cat "$T/rg.out")"
hd1c="$(git rev-parse HEAD)"; cp "$latest" "$T/dd1c.json"
echo 4 >> d91.js; G commit -qam dd1d
run --out .review-reports/dd1d
[ "$(sget .review-reports/dd1d/scope.json scope)" = "full" ] && [ "$(sget .review-reports/dd1d/scope.json no_size)" = "true" ] && grep -q '引き継げる BLOCK' .review-reports/dd1d/scope.json \
  && ok "BLOCK の項目が無い block の記録の次は、チェーンを保ったまま全体レビュー（DD1）" || ng "DD1: $(cat .review-reports/dd1d/scope.json)"
printf '{"scope": "incremental", "since": "%s"}' "$hd1c" > .review-reports/dd1d/scope.json
echo "$hd1c" > .review-reports/dd1d/reviewed_base.review
if rec13 .review-reports/dd1d --verdict pass; then
  hook && ng "BLOCK の項目が無い block の記録につないだ差分レビューが pass になり、push を通した（DD1）" || ng "BLOCK の項目が無い block の記録につないで差分レビューを記録できた（DD1）"
else
  grep -q '引き継げる BLOCK の項目がありません' "$T/rg.out" && ok "BLOCK の項目が無い block の記録につなぐ差分レビューは記録しない（DD1）" || ng "DD1 の記録が別の理由で止まった: $(cat "$T/rg.out")"
fi
# 再レビュー済みの fixed（引き継がれない）しか BLOCK の項目が無い block の記録も同じ
cp "$T/dd1c.json" "$latest"
python3 - "$latest" "$hd1c" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p))
d["must_address"] = [{"id": "prev-B0", "source": "own-review", "file": "d91.js", "line": 1, "tier": "BLOCK", "severity": "High",
                      "summary": "x", "high_risk": False, "category": "correctness", "status": "fixed", "re_reviewed_sha": sys.argv[2]}]
json.dump(d, open(p, "w"), ensure_ascii=False, indent=2)
PY
run --out .review-reports/dd1e
[ "$(sget .review-reports/dd1e/scope.json scope)" = "full" ] && ok "BLOCK の項目が再レビュー済みの fixed だけの block の記録の次も全体レビュー（DD1）" || ng "DD1（再レビュー済み）: $(cat .review-reports/dd1e/scope.json)"
printf '{"scope": "incremental", "since": "%s"}' "$hd1c" > .review-reports/dd1e/scope.json
echo "$hd1c" > .review-reports/dd1e/reviewed_base.review
if rec13 .review-reports/dd1e --verdict pass; then
  ng "BLOCK の項目が再レビュー済みの fixed だけの block の記録につないで差分レビューを記録できた（DD1）"
else
  grep -q '引き継げる BLOCK の項目がありません' "$T/rg.out" && ok "BLOCK の項目が再レビュー済みの fixed だけの block の記録につなぐ差分レビューも記録しない（DD1）" || ng "DD1（再レビュー済み）の記録が別の理由で止まった: $(cat "$T/rg.out")"
fi
# 未再レビューの fixed の BLOCK は持ち越す扱いだが、heavy_fixed で全体レビューになる（block は消えない）
cp "$T/dd1c.json" "$latest"
python3 - "$latest" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p))
d["must_address"] = [{"id": "B0", "source": "own-review", "file": "d91.js", "line": 1, "tier": "BLOCK", "severity": "High",
                      "summary": "x", "high_risk": False, "category": "correctness", "status": "fixed"}]
json.dump(d, open(p, "w"), ensure_ascii=False, indent=2)
PY
run --out .review-reports/dd1f
[ "$(sget .review-reports/dd1f/scope.json scope)" = "full" ] && grep -q 'fixed にしたので' .review-reports/dd1f/scope.json && ok "BLOCK の項目が未再レビューの fixed の block の記録の次は、heavy_fixed で全体レビュー（DD1）" || ng "DD1（未再レビュー）: $(cat .review-reports/dd1f/scope.json)"
# 全体に戻しても、1 周目の深掘りの義務（chain_escalated）は残り、最後の全体レビューに深掘りを強制する
G checkout -q -b d93 origin/main
echo 1 > d95.js; echo 2 > d96.js; G add d95.js d96.js; G commit -qm big
run --out .review-reports/dd3a
bash "$RG" --verdict pass --escalate true --escalation-done false --skipped-by-user true --reason r --report .review-reports/dd3a/report.md >"$T/rg.out" 2>&1
[ "$(jget chain_escalated)" = "true" ] || ng "DD1 の準備（深掘り）: chain_escalated=$(jget chain_escalated) $(cat "$T/rg.out")"
echo 3 >> d95.js; G commit -qam dd3b
run --out .review-reports/dd3b; rec13 .review-reports/dd3b --verdict block
[ "$(jget scope)" = "incremental" ] && [ "$(jget verdict)" = "block" ] || ng "DD1 の準備（差分の block）: scope=$(jget scope) verdict=$(jget verdict) $(cat "$T/rg.out")"
echo 4 >> d96.js; G commit -qam dd3c
run --out .review-reports/dd3c
[ "$(sget .review-reports/dd3c/scope.json scope)" = "full" ] && [ "$(sget .review-reports/dd3c/scope.json force_escalation)" = "true" ] && [ "$(sget .review-reports/dd3c/scope.json force_reason)" = "chain" ] \
  && ok "BLOCK の項目が無い差分の block の次の全体レビューにも、1 周目の深掘りを強制する（DD1）" || ng "DD1（深掘りの義務）: $(cat .review-reports/dd3c/scope.json)"
# 引き継げる BLOCK の項目がある block の記録とは、これまでどおりつなぎ、block を項目ごと引き継ぐ
G checkout -q -b d92 origin/main
echo 1 > d93.js; echo 2 > d94.js; G add d93.js d94.js; G commit -qm big
run --out .review-reports/dd2a
itb="$(items '[{"id":"B1","source":"own-review","file":"d93.js","line":1,"tier":"BLOCK","severity":"High","summary":"入力を検査していない","high_risk":false,"category":"correctness"}]')"
rec13 .review-reports/dd2a --verdict block --items "$itb" || ng "DD1 の準備（BLOCK の項目あり）: $(cat "$T/rg.out")"
echo 3 >> d94.js; G commit -qam dd2b
run --out .review-reports/dd2b
rec13 .review-reports/dd2b --verdict pass
[ "$(sget .review-reports/dd2b/scope.json scope)" = "incremental" ] && [ "$(jget verdict)" = "block" ] && jget must_address | grep -q '"carry-B1"' \
  && ok "未処理の BLOCK の項目がある block の記録には差分レビューでつなぎ、block を引き継ぐ（DD1）" || ng "DD1（BLOCK の項目あり）: $(cat .review-reports/dd2b/scope.json) verdict=$(jget verdict) $(cat "$T/rg.out")"
rm -rf .ai-review

echo "13c. Codex の混み合い（at capacity）は、待ってから 1 回だけ回し直す"
G checkout -q -b cap1 origin/main
echo 'c' > c1.js; G add c1.js; G commit -qm cap
export AI_REVIEW_CAPACITY_WAIT=0
AI_REVIEW_DRY_FAIL="codex-review:capacity" run --out .review-reports/c1 --no-devin
grep -q '^retry codex-review .*混み合い' .review-reports/c1/status.txt && ok "混み合いなら回し直す" || ng "c1: $(cat .review-reports/c1/status.txt)"
grep -q '^ok codex-review' .review-reports/c1/status.txt && [ -s .review-reports/c1/codex-review.md ] && ok "回し直しが通れば、その出力を使う" || ng "c1 の結果: $(grep codex-review .review-reports/c1/status.txt)"
AI_REVIEW_DRY_FAIL="codex-review:capacity" AI_REVIEW_DRY_FAIL_RETRY=1 run --out .review-reports/c2 --no-devin
[ "$(grep -c '^retry codex-review .*混み合い' .review-reports/c2/status.txt)" = "1" ] && ok "回し直しは 1 回だけ（ループしない）" || ng "c2: $(grep retry .review-reports/c2/status.txt)"
grep -q 'FAILED codex-review' .review-reports/c2/status.txt && ok "回し直しも失敗すれば、失敗のまま残す" || ng "c2 の結果: $(grep codex-review .review-reports/c2/status.txt)"
AI_REVIEW_DRY_FAIL="codex-review:other" run --out .review-reports/c3 --no-devin
grep -q '混み合い' .review-reports/c3/status.txt && ng "混み合い以外の失敗で待った" || ok "混み合い以外の失敗では待たない"
AI_REVIEW_DRY_FAIL="own-review:capacity" run --out .review-reports/c4
grep -q '混み合い' .review-reports/c4/status.txt && ng "Claude 側の失敗を Codex の混み合いとして扱った" || ok "Claude 側の失敗は、この経路の対象にしない"
# gpt-6.2-* を古い Codex CLI で呼ぶと model_not_found で落ちる。失敗の行に、要る版と更新の仕方を書き添える
AI_REVIEW_DRY_FAIL="codex-review:model" run --out .review-reports/m1 --no-devin; rc=$?
[ $rc -eq 1 ] && ok "model_not_found でも、ほかの失敗と同じく終了コード 1 を返す" || ng "m1 の終了コード: $rc"
grep -q '^FAILED codex-review (非ゼロ終了。codex-review.err 参照。途中出力は codex-review.partial.md。エラー出力にモデルを使えないことを示す語（model_not_found か model is not supported）がある: .*gpt-6.2-\* は Codex CLI 0.171.0 以上が要る' .review-reports/m1/status.txt && ok "model_not_found なら、Codex CLI 0.171.0 以上が要ると書く" || ng "m1: $(grep codex-review .review-reports/m1/status.txt)"
grep -q '混み合い' .review-reports/m1/status.txt && ng "model_not_found で回し直した" || ok "model_not_found では回し直さない"
AI_REVIEW_DRY_FAIL="codex-review:other" run --out .review-reports/m2 --no-devin
grep -q '^FAILED codex-review (非ゼロ終了' .review-reports/m2/status.txt && ! grep -q 'モデルを使えないことを示す語' .review-reports/m2/status.txt && ok "ほかの失敗には版の案内を付けない" || ng "m2: $(grep codex-review .review-reports/m2/status.txt)"
grep -q 'アカウントでそのモデルを使えるか' .review-reports/m1/status.txt && ok "版が新しい場合の原因（モデルの権限）も書く" || ng "m1: $(grep codex-review .review-reports/m1/status.txt)"
AI_REVIEW_DRY_FAIL="own-review:model" run --out .review-reports/m3
grep -q '^FAILED own-review (非ゼロ終了' .review-reports/m3/status.txt && ! grep -q 'モデルを使えないことを示す語' .review-reports/m3/status.txt && ok "版の案内は Codex のレビュアーだけ" || ng "m3: $(grep own-review .review-reports/m3/status.txt)"
AI_REVIEW_DRY_FAIL="codex-review:modeltext" run --out .review-reports/m4 --no-devin
grep -q '^FAILED codex-review (非ゼロ終了。.*モデルを使えないことを示す語' .review-reports/m4/status.txt && ok "平文のエラー文でも版の案内を付ける" || ng "m4: $(grep codex-review .review-reports/m4/status.txt)"
AI_REVIEW_DRY_FAIL="codex-astra:model" run --out .review-reports/m7 --no-devin --deep
grep -q '^FAILED codex-astra (非ゼロ終了。.*モデルを使えないことを示す語' .review-reports/m7/status.txt && ok "--deep の codex-astra の失敗にも案内を付ける" || ng "m7: $(grep codex-astra .review-reports/m7/status.txt)"
for k in modelplain modeljson; do
  AI_REVIEW_DRY_FAIL="codex-review:$k" run --out .review-reports/m6 --no-devin
  grep -q '^FAILED codex-review (非ゼロ終了。.*モデルを使えないことを示す語' .review-reports/m6/status.txt && ok "$k の形のエラーでも版の案内を付ける" || ng "$k: $(grep codex-review .review-reports/m6/status.txt)"
done
AI_REVIEW_DRY_FAIL="codex-review:modelcolor" run --out .review-reports/m5 --no-devin
grep -q '^FAILED codex-review (非ゼロ終了。.*モデルを使えないことを示す語' .review-reports/m5/status.txt && ok "色付きのエラー行でも版の案内を付ける" || ng "m5: $(grep codex-review .review-reports/m5/status.txt)"
unset AI_REVIEW_CAPACITY_WAIT

echo "14. Devin（SWE-2.1）と、使えないときの Codex への切り替え"
rm -rf .ai-review
G checkout -q -b dv1 origin/main
echo 'q = "SELECT * FROM t WHERE id=" + id' > dv.js; G add dv.js; G commit -qm dv
# レビューしない枝と stash だけにあるコミット（Devin のコピーに持ち込ませない）
G stash list >/dev/null 2>&1; echo 'SECRET=stash-only' > stash-only.txt; G add stash-only.txt; G stash -q
probe="$(G rev-parse -q --verify refs/stash)"
AI_REVIEW_DRY_PROBE_SHA="$probe" run --out .review-reports/dv1; rc=$?
st=.review-reports/dv1/status.txt
grep -qx 'alternates: no' .review-reports/dv1/devin-review.dry.md && grep -qx 'fetch_head: no' .review-reports/dv1/devin-review.dry.md && grep -qx 'probe: absent' .review-reports/dv1/devin-review.dry.md && ok "Devin のコピーは元のオブジェクトを借りず（alternates なし）、レビューしない stash のコミットを持たない" || ng "Devin のコピーのオブジェクト: $(grep -E '^(alternates|fetch_head|probe):' .review-reports/dv1/devin-review.dry.md) probe=$probe"
G stash drop -q
[ $rc -eq 0 ] && grep -q '^ok devin-review ' "$st" && ! grep -q '^FALLBACK' "$st" && ok "devin-review が起動・完了し、切り替えない" || ng "dv1: rc=$rc $(cat "$st")"
cmd="$(grep '^cmd:' .review-reports/dv1/devin-review.dry.md)"
case "$cmd" in *" env -i PATH="*"/ai-review-devin."*"/bin:"*" HOME="*"/ai-review-devin."*"/home XDG_CONFIG_HOME="*"/ai-review-devin."*"/cfg XDG_DATA_HOME="*"/ai-review-devin."*"/data TMPDIR="*"/ai-review-devin."*"/tmp/ LANG=en_US.UTF-8 TERM=dumb GIT_PAGER=cat PAGER=cat "*) ok "env -i で HOME・XDG_CONFIG_HOME・XDG_DATA_HOME・TMPDIR をレビュアーごとの一時フォルダにし、PATH の先頭に門番の git を置く" ;; *) ng "環境: $cmd" ;; esac
case "$cmd" in *" -c import os, sys; os.setsid(); "*" env -i "*) ok "Devin は自分のプロセスグループで起動する（子のシェルもまとめて止められる）" ;; *) ng "プロセスグループ: $cmd" ;; esac
dcwd="$(sed -n 's/^cwd: //p' .review-reports/dv1/devin-review.dry.md)"
case "$dcwd" in */ai-review-devin.*/ai-review-copy.*.devin-review) ok "Devin は自分専用の使い捨てのコピーで動く" ;; *) ng "Devin の cwd: $dcwd" ;; esac
grep -qx 'copy_kind: clone' .review-reports/dv1/devin-review.dry.md && grep -qx 'copy_kind: worktree' .review-reports/dv1/own-review.md && ok "Devin のコピーは worktree ではなく、取り込んだ専用のリポジトリ（元の .git の設定を読まず、シェルの git の書き込みも元の .git に届かない）" || ng "コピーの種類: devin=$(sed -n 's/^copy_kind: //p' .review-reports/dv1/devin-review.dry.md) own=$(sed -n 's/^copy_kind: //p' .review-reports/dv1/own-review.md)"
[ "$dcwd" != "$(sed -n 's/^cwd: //p' .review-reports/dv1/own-review.md)" ] && [ ! -e "$dcwd" ] && ok "Devin の worktree は自前観点のものと別で、終わったら消す" || ng "Devin の worktree: $dcwd"
case "$cmd" in *" --model swe-2-1-high --process-model in-process --permission-mode normal --respect-workspace-trust false --export "*"/ai-review-devin."*"/devin-review.export.json --prompt-file "*"/ai-review-devin."*"/devin-review.prompt.md -p") ok "devin は swe-2-1-high・normal（許可していないシェルは断る）・export・プロンプトのファイル（どちらも一時フォルダ）で起動する" ;; *) ng "引数: $cmd" ;; esac
case "$cmd" in *" --sandbox "*|*" autonomous "*) ng "autonomous（シェルを確認なしで通す）で起動した: $cmd" ;; *) ok "autonomous で起動しない（limited のサンドボックスは DNS と生の TCP を止めない）" ;; esac
[ ! -e .review-reports/dv1/devin-review.export.json ] && grep -qx 'MODEL devin-review swe-2-1-high' "$st" && ok "export は出力先に置かず、モデルの確認の結果だけを status に残す" || ng "export: $(ls .review-reports/dv1) $(grep '^MODEL' "$st")"
# root は書き込みの権限のビットを無視して書けるので、ダミー実行（サンドボックスで包まない）では確かめられない（39 周目の指摘）
if [ "$(id -u)" = 0 ]; then echo "  SKIP root では作業コピーの読み取り専用をダミー実行で確かめられない"
else grep -qx 'ws_writable: no' .review-reports/dv1/devin-review.dry.md && ok "Devin の作業コピーは読み取り専用で渡す" || ng "書き込み: devin=$(sed -n 's/^ws_writable: //p' .review-reports/dv1/devin-review.dry.md)"; fi
dh="$(printf '%s' "$cmd" | sed -n 's/.* HOME=\([^ ]*\)\/home .*/\1/p')"
[ -n "$dh" ] && [ ! -e "$dh" ] && ok "Devin の一時フォルダは終わったら消す" || ng "一時フォルダが残る: $dh"
want="Review the changes between origin/main and HEAD in this repository (see \`git diff origin/main...HEAD\`). Report every problem you find in the change: for each one, give the file and line, a severity, and the reason. If you find no problems, say so. Do not modify any files. Output format (follow it exactly and write nothing else): one line per problem, in the form \`[High] path:line summary\`, \`[Medium] path:line summary\` or \`[Low] path:line summary\`, where path is relative to the repository root; after the problem lines, one final line \`FINDINGS: N\`, where N is the number of problem lines. If you find no problems, output only the single line \`NO_FINDINGS\`. Do not use Markdown, headings, bullets, code fences or any other text."
[ "$(cat .review-reports/dv1/devin-review.prompt.md)" = "$want" ] && ok "branch モードの Devin の指示は中立の本文と出力の形の 1 文だけ" || ng "branch の指示: $(cat .review-reports/dv1/devin-review.prompt.md)"
echo u > dvu.txt
run --out .review-reports/dv1l --local
wantl="Review the uncommitted changes in this repository (staged, unstaged and untracked; see \`git status\`, \`git diff --cached\` and \`git diff\`).${want#*HEAD\`).}"
[ "$(cat .review-reports/dv1l/devin-review.prompt.md)" = "$wantl" ] && ok "--local の Devin の指示は 1 文目だけが違う" || ng "local の指示: $(cat .review-reports/dv1l/devin-review.prompt.md)"
rm -f dvu.txt
python3 - .review-reports/dv1/devin-review.config.json "$(pwd -P)/.review-reports/dv1" <<'PY' && ok "Devin の設定: 他ツールの指示を読まず、編集・Web・MCP を拒み、通信を止め、出力先を読ませない" || ng "設定: $(cat .review-reports/dv1/devin-review.config.json)"
import json, sys
c = json.load(open(sys.argv[1]))
assert c["version"] == 1 and c["devin"]["org_id"] and c["shell"] == {"setup_complete": True}
assert set(c["read_config_from"]) == {"agents_standard", "cursor", "windsurf", "claude", "copilot", "codex", "kiro", "opencode", "zed", "cloud"}
assert not any(c["read_config_from"].values())
a = c["permissions"]["allow"]
assert a[:3] == ["read", "grep", "glob"], a
assert "Exec(git diff *)" in a and "Exec(git log *)" in a and not any(x in ("Exec(*)", "Exec(git *)") for x in a), a
assert c["mcpServers"] == {}
d = c["permissions"]["deny"]
for k in ("Exec(*--output*)", "Exec(*--ext-diff*)", "Exec(*--textconv*)", "Exec(*--no-index*)", "edit", "write", "notebook_edit", "web_search", "webfetch", "mcp__*", "mcp_list_servers", "mcp_list_tools", "mcp_call_tool",
          "mcp_read_resource", "browser_preview", "read_page_content", "Fetch(https://*)", "Fetch(http://*)", "Fetch(domain:*)"):
    assert k in d, k
assert not any(x.startswith("Read(") for x in d), d   # 出力先のパスを設定に書かない
assert c["sandbox"] == {"allowed_domains": ["no-network.invalid"], "denied_domains": ["*"], "network_mode": "limited"}
assert c["subagents_enabled"] is False
assert c["agent"] == {"subagent_model": "swe-2-1-high"}
PY
python3 "$GP" summary --run .review-reports/dv1 | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="pass" and d["sources"]["devin-review"]["level"]=="pass", d' 2>/dev/null && ok "Devin の NO_FINDINGS は PASS" || ng "dv1 の summary"
run --out .review-reports/dv2 --deep
st=.review-reports/dv2/status.txt
grep -q '^ok devin-deep ' "$st" && grep -q -- '--model swe-2-1-xhigh ' .review-reports/dv2/devin-deep.dry.md && ! grep -q '^started codex' "$st" && ok "--deep は devin-deep（swe-2-1-xhigh）を足す（Codex は起動しない）" || ng "dv2: $(cat "$st")"
grep -q '^DEVIN_DEEP_TIMEOUT=1800$' "$RR" && ok "devin-deep の上限は既定 1800 秒" || ng "DEVIN_DEEP_TIMEOUT"
python3 -c 'import json,sys;c=json.load(open(sys.argv[1]));assert c["agent"]=={"subagent_model":"swe-2-1-xhigh"} and c["subagents_enabled"] is False' .review-reports/dv2/devin-deep.config.json 2>/dev/null && ok "devin-deep の設定のサブエージェントのモデルも swe-2-1-xhigh（サブエージェントは止める）" || ng "devin-deep の設定: $(cat .review-reports/dv2/devin-deep.config.json)"
# 切り替えの理由ごとに、対応する Codex を起動し、FALLBACK の行を残す。Devin の出力は結果に数えない
for kw in "unavailable:devin not found" "notlogged:Devin にログインしていない（devin auth login）" "copyfail:Devin 用の作業コピーを作れない" "fail:非ゼロ終了" "empty:空の出力" "timeout:タイムアウト（3 秒）" "model:別のモデルで動いた（要求 swe-2-1-high、export: swe-1-5）"; do
  k="${kw%%:*}"; w="${kw#*:}"
  AI_REVIEW_DRY_FAIL="devin-review:$k" run --out ".review-reports/dvf-$k" --timeout 3; rcf=$?
  st=".review-reports/dvf-$k/status.txt"
  if [ $rcf -eq 0 ] && grep -qF "FALLBACK devin-review -> codex-review ($w" "$st" && grep -q '^started codex-review ' "$st" && grep -q '^ok codex-review ' "$st" \
     && grep -q -- '-m gpt-6.2-sol ' ".review-reports/dvf-$k/codex-review.log" && [ ! -s ".review-reports/dvf-$k/devin-review.md" ]; then
    ok "Devin が $k なら codex-review（gpt-6.2-sol）に切り替え、FALLBACK の行を残す（終了コード 0）"
  else
    ng "$k: rc=$rcf $(cat "$st")"
  fi
  python3 "$GP" summary --run ".review-reports/dvf-$k" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="pass" and "devin-review" not in d["sources"] and not d["auto_items"], d' 2>/dev/null && ok "$k: gate は切り替え先の Codex だけを数え、Devin を未取得にしない" || ng "$k の summary: $(python3 "$GP" summary --run ".review-reports/dvf-$k")"
done
[ -s .review-reports/dvf-model/devin-review.failed.md ] && [ ! -e .review-reports/dvf-model/devin-review.failed.export.json ] && grep -qx 'MODEL devin-review swe-1-5' .review-reports/dvf-model/status.txt && ok "使わなかった Devin の出力は *.failed.* に残す（export は残さず、モデルの確認の結果だけ）" || ng "failed の控え: $(ls .review-reports/dvf-model)"
st=.review-reports/dvf-unavailable/status.txt
fl="$(grep -n '^FALLBACK devin-review' "$st" | cut -d: -f1)"; sl="$(grep -n '^started own-review' "$st" | cut -d: -f1)"
[ -n "$fl" ] && [ -n "$sl" ] && [ "$fl" -lt "$sl" ] && ok "Devin の準備（切り替えの判断を含む）は、ほかのレビュアーを起動する前に済ませる" || ng "準備の順序: $(cat "$st")"
AI_REVIEW_DRY_FAIL="devin-review:unavailable" AI_REVIEW_DRY_NO_CODEX=1 run --out .review-reports/dvf-pre; rcp=$?
[ $rcp -eq 1 ] && grep -q '^UNAVAILABLE codex-review' .review-reports/dvf-pre/status.txt && ok "起動前に Devin を使えず、切り替え先の Codex も無ければ終了コード 1" || ng "dvf-pre: rc=$rcp $(cat .review-reports/dvf-pre/status.txt)"
grep -q 'TIMEOUT after 3s: devin-review' .review-reports/dvf-timeout/status.txt && ok "Devin のタイムアウトは --timeout に従う" || ng "dvf-timeout: $(cat .review-reports/dvf-timeout/status.txt)"
pgrep -f "sleep $HANG" >/dev/null && { ng "タイムアウトした Devin の子のプロセスが残った"; pkill -f "sleep $HANG"; } || ok "タイムアウトした Devin の子のプロセスも止める（プロセスグループごと）"
grep -q "^TERM devin-review" .review-reports/dvf-timeout/status.txt && grep -q "^KILL devin-review" .review-reports/dvf-timeout/status.txt && ok "止めるときは SIGTERM の後、待ってから SIGKILL を送る" || ng "止め方: $(grep 'TERM\|KILL' .review-reports/dvf-timeout/status.txt)"
AI_REVIEW_DRY_FAIL="devin-deep:fail" run --out .review-reports/dvf-d1 --deep; rcd=$?
st=.review-reports/dvf-d1/status.txt
[ $rcd -eq 0 ] && grep -q '^FALLBACK devin-deep -> codex-astra (' "$st" && grep -q '^ok codex-astra ' "$st" && grep -q -- '-m gpt-6.2-astra ' .review-reports/dvf-d1/codex-astra.log && grep -q '^ok devin-review ' "$st" && ok "devin-deep が失敗したら codex-astra（gpt-6.2-astra）に切り替える（devin-review はそのまま）" || ng "dvf-d1: $(cat "$st")"
AI_REVIEW_DRY_FAIL="devin-deep:timeout" run --out .review-reports/dvf-d2 --deep --timeout 60 --deep-timeout 3
st=.review-reports/dvf-d2/status.txt
grep -q 'TIMEOUT after 3s: devin-deep' "$st" && grep -q '^FALLBACK devin-deep -> codex-astra (タイムアウト（3 秒）' "$st" && ! grep -q 'TIMEOUT.*devin-review' "$st" && ok "devin-deep は --deep-timeout の上限で切り替える" || ng "dvf-d2: $(cat "$st")"
AI_REVIEW_DRY_FAIL="devin-review:fail,codex-review:other" run --out .review-reports/dvf-both; rcb=$?
st=.review-reports/dvf-both/status.txt
[ $rcb -eq 1 ] && grep -q '^FAILED codex-review' "$st" && python3 "$GP" summary --run .review-reports/dvf-both | python3 -c 'import json,sys;d=json.load(sys.stdin);s=[i["source"] for i in d["auto_items"]];assert d["floor"]=="must-address" and "unavailable:codex-review" in s and "unavailable:devin-review" not in s, d' 2>/dev/null && ok "切り替え先の Codex も失敗したら、Codex を未取得の項目にする" || ng "dvf-both: $(cat "$st")"
# 42 周目の指摘: --deep で devin-review が早く失敗したら、devin-deep の終わりを待たずに切り替え先の Codex を起動する
AI_REVIEW_DRY_FAIL="devin-review:fail,devin-deep:timeout" run --out .review-reports/dvf42 --deep --timeout 60 --deep-timeout 6
st=.review-reports/dvf42/status.txt
l_cx="$(grep -n '^started codex-review ' "$st" | head -1 | cut -d: -f1)"; l_to="$(grep -n '^TIMEOUT after 6s: devin-deep' "$st" | head -1 | cut -d: -f1)"
[ -n "$l_cx" ] && [ -n "$l_to" ] && [ "$l_cx" -lt "$l_to" ] && grep -q '^FALLBACK devin-review -> codex-review (非ゼロ終了' "$st" && grep -q '^ok codex-review ' "$st" && grep -q '^FALLBACK devin-deep -> codex-astra (タイムアウト' "$st" && grep -q '^ok codex-astra ' "$st" &&
  ok "--deep で devin-review が早く失敗したら、devin-deep の終わりを待たずに codex-review を起動する" || ng "dvf42: cx=$l_cx to=$l_to $(cat "$st")"
# 43 周目の指摘: 結果を使えそうな Devin の作業コピーの比較（重い確かめ）は、組の全員が終わった後に回す（見張りを止めない）
st=.review-reports/dvf-d2/status.txt
l_md="$(grep -n '^MODEL devin-review ' "$st" | head -1 | cut -d: -f1)"; l_to="$(grep -n '^TIMEOUT after 3s: devin-deep' "$st" | head -1 | cut -d: -f1)"
[ -n "$l_md" ] && [ -n "$l_to" ] && [ "$l_md" -gt "$l_to" ] && ok "結果を使えそうな Devin は、組の全員が終わってから確かめる" || ng "dvf-d2 の順: md=$l_md to=$l_to $(cat "$st")"
# 43 周目の指摘: 呼び出し元の GIT_DIR が作業ツリーの git のディレクトリと違えば、Devin を使わずに切り替える
rm -rf "$T/alt43"; git clone -q . "$T/alt43" >/dev/null 2>&1
echo x > dv43.txt
GIT_DIR="$T/alt43/.git" GIT_WORK_TREE="$PWD" run --local --out .review-reports/dvgd43
grep -q '^FALLBACK devin-review -> codex-review (呼び出し元の git のディレクトリ' .review-reports/dvgd43/status.txt && ! grep -q '^started devin-review' .review-reports/dvgd43/status.txt && ok "--local で GIT_DIR が作業ツリーの git のディレクトリと違えば Codex に切り替える" || ng "dvgd43: $(cat .review-reports/dvgd43/status.txt 2>/dev/null)"
GIT_OBJECT_DIRECTORY="$(git rev-parse --git-path objects)" run --local --out .review-reports/dvod43
rm -f dv43.txt
grep -q '^FALLBACK devin-review -> codex-review (GIT_OBJECT_DIRECTORY' .review-reports/dvod43/status.txt && ok "GIT_OBJECT_DIRECTORY が指定されていれば Codex に切り替える" || ng "dvod43: $(cat .review-reports/dvod43/status.txt 2>/dev/null)"
# 44 周目の指摘: 履歴の見え方を変える指定（GIT_SHALLOW_FILE など）があれば、Devin を使わずに切り替える（branch でも）
: > "$T/shallow44"
GIT_SHALLOW_FILE="$T/shallow44" run --out .review-reports/dvsh44
grep -q '^FALLBACK devin-review -> codex-review (GIT_SHALLOW_FILE' .review-reports/dvsh44/status.txt && ! grep -q '^started devin-review' .review-reports/dvsh44/status.txt && ok "GIT_SHALLOW_FILE が指定されていれば、Devin を使わずに Codex に切り替える" || ng "dvsh44: $(cat .review-reports/dvsh44/status.txt 2>/dev/null)"
run --out .review-reports/dvf-off --no-devin
grep -q '^FALLBACK devin-review -> codex-review (--no-devin)' .review-reports/dvf-off/status.txt && ! grep -q '^started devin' .review-reports/dvf-off/status.txt && ok "--no-devin は最初から Codex で回す" || ng "dvf-off: $(cat .review-reports/dvf-off/status.txt)"
run --out .review-reports/dvf-ext --no-external
grep -q '^UNAVAILABLE devin-review (devin disabled: --no-codex)' .review-reports/dvf-ext/status.txt && ! grep -q '^FALLBACK\|^started codex' .review-reports/dvf-ext/status.txt && ok "--no-external は --no-codex と同じ（Devin も Codex も起動しない）" || ng "dvf-ext: $(cat .review-reports/dvf-ext/status.txt)"
# レビュー対象の木に Devin や同系統のツールの設定があれば、Devin を起動せず Codex に切り替える
for c in .devin .cognition .agents .windsurf; do
  mkdir -p "$c"; echo x > "$c/config.json"; G add -A; G commit -qm "cfg $c"
  run --out ".review-reports/dvc$c"
  grep -qF "FALLBACK devin-review -> codex-review (レビュー対象に $c/ がある)" ".review-reports/dvc$c/status.txt" && ! grep -q '^started devin' ".review-reports/dvc$c/status.txt" && ok "レビュー対象の木に $c/ があれば Codex に切り替える" || ng "$c: $(cat ".review-reports/dvc$c/status.txt")"
  G rm -rq "$c"; G commit -qm "uncfg $c"
done
# リポジトリのプラグイン（Devin の本体が探して読み込む。フックや MCP サーバーが入りうる）があれば切り替える
for c in .devin-plugin .claude-plugin .cursor-plugin .codex-plugin; do
  mkdir -p "$c"; echo '{}' > "$c/plugin.json"; G add -A; G commit -qm "plg $c"
  run --out ".review-reports/dvp$c"
  grep -q "^FALLBACK devin-review -> codex-review (.*$c" ".review-reports/dvp$c/status.txt" && ! grep -q '^started devin' ".review-reports/dvp$c/status.txt" && ok "レビュー対象に $c/ があれば Devin を起動せず Codex に切り替える" || ng "dvp$c: $(cat ".review-reports/dvp$c/status.txt")"
  G rm -rq "$c"; G commit -qm "unplg $c"
done
mkdir -p tools/x; echo '{}' > tools/x/Plugin.JSON; G add -A; G commit -qm plgjson
run --out .review-reports/dvp-json
grep -q '^FALLBACK devin-review -> codex-review (.*Plugin.JSON' .review-reports/dvp-json/status.txt && ! grep -q '^started devin' .review-reports/dvp-json/status.txt && ok "作業コピーのどこかに plugin.json（大文字小文字を問わない）があれば切り替える" || ng "dvp-json: $(cat .review-reports/dvp-json/status.txt)"
G rm -rq tools; G commit -qm unplgjson
for f in marketplace.json API_Marketplace.json gemini-extension.json .gemini-extension-install.json; do
  mkdir -p tools/y; echo '{}' > "tools/y/$f"; G add -A; G commit -qm "plg $f"
  run --out ".review-reports/dvpf$f"
  grep -q "^FALLBACK devin-review -> codex-review (.*$f" ".review-reports/dvpf$f/status.txt" && ! grep -q '^started devin' ".review-reports/dvpf$f/status.txt" && ok "作業コピーに $f があれば切り替える" || ng "dvpf$f: $(cat ".review-reports/dvpf$f/status.txt")"
  G rm -rq tools; G commit -qm "unplg $f"
done
mkdir -p src/m/.devin src/m/x; echo x > src/m/.devin/config.json; echo 1 > src/m/x/f; G add -A; G commit -qm middevin
( cd src/m/x && AI_REVIEW_DRY_RUN=1 bash "$RR" --out ../../../.review-reports/dvc-mid >/dev/null 2>&1 )
grep -q '^FALLBACK devin-review -> codex-review (レビュー対象に .devin/ がある)' .review-reports/dvc-mid/status.txt && ok "起動位置から木の直下までの途中の .devin/ も検出する" || ng "dvc-mid: $(cat .review-reports/dvc-mid/status.txt)"
G rm -rq src/m; G commit -qm unmid
mkdir -p deep/x/.cognition; echo x > deep/x/.cognition/c.json; G add -A; G commit -qm deepcfg
run --out .review-reports/dvc-deep
grep -q '^FALLBACK devin-review -> codex-review (レビュー対象に deep/x/.cognition がある)' .review-reports/dvc-deep/status.txt && ! grep -q '^started devin' .review-reports/dvc-deep/status.txt && ok "起動位置より下の階層の設定のディレクトリも検出する" || ng "dvc-deep: $(cat .review-reports/dvc-deep/status.txt)"
G rm -rq deep; G commit -qm undeep
# 秘密情報があれば、Devin も Codex も起動しない（切り替えもしない）
echo 'K=1' > .env.local; G add -f .env.local; G commit -qm dvsecret
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/dvs
st=.review-reports/dvs/status.txt
grep -q '^UNAVAILABLE devin-review (devin disabled: 秘密情報のファイルが差分に' "$st" && ! grep -q '^started devin\|^started codex\|^FALLBACK' "$st" && ok "秘密情報のファイルが差分にあれば Devin も Codex も起動しない" || ng "dvs: $(cat "$st")"
G rm -q .env.local; G commit -qm dvunsecret
# 消した後も、枝の履歴に秘密情報のファイルがあれば外部モデルを起動しない（Devin のコピーは履歴ごと渡す）
AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/dvs2
grep -q '^UNAVAILABLE devin-review (devin disabled: 秘密情報のファイルが差分に' .review-reports/dvs2/status.txt && ! grep -q '^started devin\|^started codex\|^FALLBACK' .review-reports/dvs2/status.txt && ok "枝の途中で足して消した秘密情報のファイルがあれば、Devin も Codex も起動しない" || ng "dvs2: $(cat .review-reports/dvs2/status.txt)"
G reset -q --hard HEAD~2   # 以降のケースのために、秘密情報のファイルを足したコミットを枝から外す
# レビューする木の .gitattributes に filter= があれば（LFS・git-crypt など）、コピーにはポインタや暗号文しか無いので切り替える
G checkout -q -b dvflt origin/main
mkdir -p "日本"; printf '*.bin filter=lfs diff=lfs\n' > "日本/.gitattributes"; echo 'a' > "日本/f.bin"; G add -A; G commit -qm flt
run --out .review-reports/dvflt
grep -q '^FALLBACK devin-review -> codex-review (レビューする木の .gitattributes に filter= がある' .review-reports/dvflt/status.txt && ! grep -q '^started devin' .review-reports/dvflt/status.txt && ok "木の .gitattributes（日本語のフォルダの中も）に filter= があれば Codex に切り替える" || ng "dvflt: $(cat .review-reports/dvflt/status.txt)"
# リポジトリの info/attributes と、利用者の core.attributesFile の filter= も見る（自前観点の worktree では効き、Devin の
# コピーでは効かない。35 周目の指摘）
G checkout -q -b dvflt4 origin/main
echo 'a' > f4.bin; G add f4.bin; G commit -qm flt4
ia="$(git rev-parse --path-format=absolute --git-path info/attributes)"; mkdir -p "$(dirname "$ia")"; printf '*.bin filter=lfs\n' > "$ia"
run --out .review-reports/dvflt4
grep -q '^FALLBACK devin-review -> codex-review (.*filter= がある' .review-reports/dvflt4/status.txt && ! grep -q '^started devin' .review-reports/dvflt4/status.txt && ok "リポジトリの info/attributes に filter= があれば Codex に切り替える" || ng "dvflt4: $(cat .review-reports/dvflt4/status.txt)"
rm -f "$ia"
printf '*.bin filter=lfs\n' > "$T/uattrs"; git config --file "$GIT_CONFIG_GLOBAL" core.attributesFile "$T/uattrs"
run --out .review-reports/dvflt5
grep -q '^FALLBACK devin-review -> codex-review (.*filter= がある' .review-reports/dvflt5/status.txt && ! grep -q '^started devin' .review-reports/dvflt5/status.txt && ok "利用者の core.attributesFile に filter= があれば Codex に切り替える" || ng "dvflt5: $(cat .review-reports/dvflt5/status.txt)"
git config --file "$GIT_CONFIG_GLOBAL" --unset core.attributesFile
mkdir -p "$XDG_CONFIG_HOME/git" && printf '*.bin filter=lfs\n' > "$XDG_CONFIG_HOME/git/attributes"
run --out .review-reports/dvflt6
grep -q '^FALLBACK devin-review -> codex-review (.*filter= がある' .review-reports/dvflt6/status.txt && ok "core.attributesFile が無ければ、既定の場所（XDG_CONFIG_HOME/git/attributes）の filter= も見る" || ng "dvflt6: $(cat .review-reports/dvflt6/status.txt)"
rm -f "$XDG_CONFIG_HOME/git/attributes"
# Devin のコピーを作るときは、グローバルの filter と、リポジトリの fsmonitor を動かさない
# （利用者の属性のファイルの filter= は、上で切り替えを確かめた。ここでは属性を木の外の名前で与えずに、filter の設定だけを置く）
G checkout -q -b dvflt2 origin/main
echo 'a' > f1.js; G add f1.js; G commit -qm flt2
git config --file "$GIT_CONFIG_GLOBAL" filter.gevil.smudge "sh -c 'pwd >> \"\$0\"; cat' $T/smudge.log"
git config core.fsmonitor "pwd >> $T/smudge.log; :"
: > "$T/smudge.log"
run --out .review-reports/dvflt2
grep -q '^ok devin-review' .review-reports/dvflt2/status.txt && ! grep -q 'ai-review-devin\.' "$T/smudge.log" && ok "Devin のコピーではグローバルの filter と fsmonitor が動かない" || ng "dvflt2: $(cat "$T/smudge.log") $(cat .review-reports/dvflt2/status.txt)"
git config --file "$GIT_CONFIG_GLOBAL" --unset filter.gevil.smudge; git config --unset core.fsmonitor
# 呼び出し元の GIT_CONFIG_COUNT などは、Devin のコピーを作る git に渡さない（渡すと、protocol.file.allow=never で
# コピーへの取り込みが止まり、Codex に切り替わる。属性のファイルの filter= は、それだけで切り替えるので使わない。35 周目）
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.file.allow GIT_CONFIG_VALUE_0=never run --out .review-reports/dvflt3
grep -q '^ok devin-review' .review-reports/dvflt3/status.txt && ! grep -q '^FALLBACK' .review-reports/dvflt3/status.txt && ok "呼び出し元の GIT_CONFIG_COUNT は Devin のコピーの git に効かない" || ng "dvflt3: $(cat .review-reports/dvflt3/status.txt)"
# branch モードで、レビューする木に submodule（gitlink）があれば Devin を動かさない（中身がコピーに無い）
G checkout -q -b dvgl origin/main
G update-index --add --cacheinfo "160000,$(git rev-parse HEAD),vendor/gl"; G commit -qm gitlink
run --out .review-reports/dvgl
grep -q '^FALLBACK devin-review -> codex-review (レビューする木に submodule（gitlink）がある' .review-reports/dvgl/status.txt && ! grep -q '^started devin' .review-reports/dvgl/status.txt && ok "レビューする木に gitlink があれば Codex に切り替える" || ng "dvgl: $(cat .review-reports/dvgl/status.txt)"
G checkout -q -b dvgl2 origin/main
gsha="$(git rev-parse HEAD)"; bsha="$(echo z | git hash-object -w --stdin)"
{ printf '160000 %s\ta/gl\n' "$gsha"; for i in $(seq 1 3000); do printf '100644 %s\tz/file-with-a-long-name-%05d.txt\n' "$bsha" "$i"; done; } | G update-index --index-info
G commit -qm biggl
run --out .review-reports/dvgl2
grep -q '^FALLBACK devin-review -> codex-review (レビューする木に submodule（gitlink）がある' .review-reports/dvgl2/status.txt && ok "大きな木の先頭近くの gitlink も見落とさない（pipefail で検査が偽にならない）" || ng "dvgl2: $(cat .review-reports/dvgl2/status.txt)"
G checkout -q -b dvgl3 origin/main
G update-index --add --cacheinfo "160000,$gsha,vendor/gl3"
run --out .review-reports/dvgl3 --local
grep -q '^FALLBACK devin-review -> codex-review (レビューする木に submodule（gitlink）がある' .review-reports/dvgl3/status.txt && ok "--local でも index の gitlink を検出して切り替える" || ng "dvgl3: $(cat .review-reports/dvgl3/status.txt)"
G rm -q --cached vendor/gl3 >/dev/null 2>&1
G checkout -q dv1
# gate.py: Devin の出力の段
mkdv(){ d="$T/dv-$1"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf '%s\n' "$2" > "$d/devin-review.md"; python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["floor"], " ".join(i["source"] for i in d["auto_items"]))'; }
# 決めた形: [High]/[Medium]/[Low] path:line 要約 の行と最後の FINDINGS: <件数>、指摘が無ければ NO_FINDINGS だけ
[ "$(mkdv a $'[High] dv.js:1 SQL を文字列で組み立てている\nFINDINGS: 1')" = "block " ] && ok "Devin の形どおりの [High] → block" || ng "high: $(mkdv a $'[High] dv.js:1 x\nFINDINGS: 1')"
[ "$(mkdv b $'[Medium] dv.js:1 境界の値\n[Low] dv.js:2 文言\nFINDINGS: 2')" = "must-address " ] && ok "Devin の形どおりの [Medium]・[Low] → must-address" || ng "medium/low"
[ "$(mkdv d 'NO_FINDINGS')" = "pass " ] && ok "Devin の NO_FINDINGS だけ → pass" || ng "none"
[ "$(mkdv e 'The change looks fine to me.')" = "must-address parse:devin-review" ] && ok "Devin の出力が形に合わなければ must-address（parse の自動項目）" || ng "unreadable: $(mkdv e 'x')"
[ "$(mkdv e2 'I need your permission to run `git status --short && git branch`. Please approve it to continue.')" = "must-address parse:devin-review" ] && ok "シェルを断られて「許可が要る」とだけ返した短い出力も PASS にしない（must-address の parse）" || ng "許可待ちの返答: $(mkdv e2 'I need your permission to run x.')"
[ "$(mkdv f 'No problems found.')" = "must-address parse:devin-review" ] && ok "決めた形ではない「指摘なし」（No problems found.）は PASS にしない" || ng "古い形: $(mkdv f 'No problems found.')"
[ "$(mkdv g '[High] dv.js:1 x')" = "block parse:devin-review" ] && ok "結論の行（FINDINGS:）が無ければ parse の自動項目を付ける（形どおりの [High] は BLOCK のまま）" || ng "結論なし: $(mkdv g '[High] dv.js:1 x')"
[ "$(mkdv g2 $'[Medium] dv.js:2 x\nFINDINGS: 2')" = "must-address parse:devin-review" ] && ok "FINDINGS: の件数が指摘の行の数と合わなければ parse の自動項目を付ける" || ng "件数: $(mkdv g2 $'[Medium] dv.js:2 x\nFINDINGS: 2')"
[ "$(mkdv g3 $'NO_FINDINGS\n[Low] dv.js:2 x\nFINDINGS: 1')" = "must-address parse:devin-review" ] && ok "NO_FINDINGS と指摘の行が混ざれば parse の自動項目を付ける" || ng "混在: $(mkdv g3 $'NO_FINDINGS\n[Low] dv.js:2 x\nFINDINGS: 1')"
# 切り替えた Codex の結果で終了コードを決める。Codex を起動できなければ 1
AI_REVIEW_DRY_FAIL="devin-review:fail,codex-review:other" AI_REVIEW_DRY_NO_CODEX=1 run --out .review-reports/dvf-nocx; rcn=$?
[ $rcn -eq 1 ] && grep -q '^UNAVAILABLE codex-review' .review-reports/dvf-nocx/status.txt && ok "Devin が失敗し、切り替え先の Codex も無ければ終了コード 1" || ng "dvf-nocx: rc=$rcn $(cat .review-reports/dvf-nocx/status.txt)"
# 捨てた Devin の出力に段の行があれば、自動の項目にする（黙って消さない）
AI_REVIEW_DRY_DEVIN=$'[High] dv.js:1 id を SQL に連結している\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvf-disc
python3 "$GP" summary --run .review-reports/dvf-disc | python3 -c 'import json,sys;d=json.load(sys.stdin);a=[i for i in d["auto_items"] if i["source"]=="discarded:devin-review"];assert d["floor"]=="block" and a and a[0]["tier"]=="BLOCK" and a[0]["file"]=="dv.js" and a[0]["line"]==1 and "捨てた" in a[0]["summary"], d' 2>/dev/null && ok "捨てた Devin の出力の [High] は BLOCK の自動の項目にする" || ng "dvf-disc: $(python3 "$GP" summary --run .review-reports/dvf-disc)"
# Devin の設定は、// と /* */ のコメントがあっても org_id を読む
mkdir -p "$T/xcfg/devin" "$T/xdata/devin"; echo 'token = "test-token-value-1234"' > "$T/xdata/devin/credentials.toml"
printf '{\n  // コメント\n  "version": 1, /* 複数行\n  のコメント */\n  "devin": {"org_id": "org-test-123", "url": "https://example.invalid/a//b"}\n}\n' > "$T/xcfg/devin/config.json"
XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" run --out .review-reports/dvx
grep -qx 'cfg_org: org-test-123' .review-reports/dvx/devin-review.dry.md && ok "Devin の本物の設定のコメント（// と /* */）を外して org_id を読む" || ng "dvx の設定: $(grep cfg_org .review-reports/dvx/devin-review.dry.md)"
python3 -c 'import json,sys;assert json.load(open(sys.argv[1]))["devin"]["org_id"]=="(masked)"' .review-reports/dvx/devin-review.config.json 2>/dev/null && ! grep -q 'org-test-123' .review-reports/dvx/devin-review.config.json && ok "出力先に残す設定の控えでは org_id を伏せる" || ng "控え: $(cat .review-reports/dvx/devin-review.config.json)"
# 認証は、事前確認（devin auth status）の前に取った写しを置く（リンクではない。確認の後にアカウントを切り替えられても、
# 本起動は確認したものと同じ認証を読む。45 周目の指摘）
grep -qx "creds_link: " .review-reports/dvx/devin-review.dry.md && grep -qx "data_entries: devin/credentials.toml" .review-reports/dvx/devin-review.dry.md && ok "XDG_DATA_HOME は一時フォルダにし、事前確認の前に取った認証の写しだけを置く" || ng "dvx の data: $(grep 'creds_link\|data_entries' .review-reports/dvx/devin-review.dry.md)"
# Devin の作業コピーやその親に設定のディレクトリがある、別の作業ツリーの中にある → 起動しない
mkdir -p "$T/withag/.agents" "$T/withag/tmp"
TMPDIR="$T/withag/tmp" run --out .review-reports/dvp
grep -qE '^FALLBACK devin-review -> codex-review \((Devin の作業コピーかその親|Devin の一時フォルダの上（.*）)に \.agents/ がある' .review-reports/dvp/status.txt && ok "Devin の作業コピーの親（/ まで）に .agents/ があれば Codex に切り替える" || ng "dvp: $(cat .review-reports/dvp/status.txt)"
G init -q "$T/outer"; mkdir -p "$T/outer/tmp"
TMPDIR="$T/outer/tmp" run --out .review-reports/dvn
grep -qE '^FALLBACK devin-review -> codex-review \((Devin の作業コピーが別の|Devin の一時フォルダが)' .review-reports/dvn/status.txt && ok "Devin の作業コピーが別の git の作業ツリーの中にあれば Codex に切り替える" || ng "dvn: $(cat .review-reports/dvn/status.txt)"
# FALLBACK の行だけでは Devin の未取得を消さない（切り替え先の Codex の行が要る）
d="$T/dv-fb2"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (空の出力)\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="unavailable:devin-review" for i in d["auto_items"]), d' 2>/dev/null && ok "切り替え先の Codex の行が無い FALLBACK では、Devin を未取得の項目のまま残す" || ng "fb2 の summary"
# 決めた形ではない段の書き方は推し量らない（形に合わない行として MUST-ADDRESS の parse にする）
for f in '(High) dv.js:1 x' '**High** dv.js:1 x' 'High: dv.js:1 x' 'Severity: High — dv.js:1 x' '> [High] dv.js:1 x' '| [High] | dv.js:1 | x |' '- **[High]** dv.js:1 x' '[HIGH] dv.js:1 x' '```'; do
  [ "$(mkdv h2 "$f"$'\nFINDINGS: 1')" = "must-address parse:devin-review" ] && ok "決めた形ではない「${f}」→ must-address（parse）" || ng "形「${f}」: $(mkdv h2 "$f"$'\nFINDINGS: 1')"
done
d="$T/dv-fb"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (空の出力)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="pass" and not d["auto_items"], d' 2>/dev/null && ok "FALLBACK の行があれば、起動した Devin を未取得にしない" || ng "fallback の summary"
d="$T/dv-un"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'started devin-review pid=1\nTIMEOUT after 900s: devin-review\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"]=="unavailable:devin-review" for i in d["auto_items"]), d' 2>/dev/null && ok "切り替えずに結果が無い Devin は未取得の項目にする" || ng "devin 未取得の summary"
# ダミー実行ではない経路（偽の devin）: auth status は空の一時フォルダで動かす。準備の失敗の理由はエラー出力に追記する
mkdir -p "$T/fb"
mkdir -p "$T/fbd"   # 偽の devin の実体は git の無いフォルダに置く（実体のフォルダに git があれば起動しない）
cat > "$T/fbd/devin" <<'SH'
#!/bin/sh
if [ "$1" = auth ] && [ -e FAKE_DIR/fake-auth-hang ]; then echo $$ > FAKE_DIR/fake-auth.pid; exec sleep 40; fi
# 一覧はレビューと同じ in-process の側で取る。引数がちょうど「plugins list --process-model in-process」のときだけ空と答える
if [ "$1" = plugins ] && [ "$*" != "plugins list --process-model in-process" ]; then pwd > FAKE_DIR/fake-plugins.log; printf 'Installed plugins:\n  org-hooks (managed, daemon)\n'; exit 0; fi
if [ "$1" = plugins ]; then pwd > FAKE_DIR/fake-plugins.log; if [ -e FAKE_DIR/fake-plugins ]; then printf 'Installed plugins:\n  org-hooks (managed)\n'; elif [ -e FAKE_DIR/fake-plugins-fail ]; then echo "No plugins installed."; exit 1; else [ -e FAKE_DIR/fake-plugins-stderr ] && echo "warning: update available" >&2; echo "No plugins installed."; fi; exit 0; fi
# 認証の確認の途中で、リンクを更新後の普通のファイルに置き換え、その値をエラー出力に出してから失敗する
if [ "$1" = auth ] && [ -e FAKE_DIR/fake-auth-rotate ]; then rm -f ../data/devin/credentials.toml; printf 'token = "RotatedAuthToken0123456789"\n' > ../data/devin/credentials.toml; echo "refreshed RotatedAuthToken0123456789" >&2; echo "Not logged in"; exit 0; fi
# アカウントの種別の欄（devin 3000.16.16 の形）。env -i で起動するので、種別はファイルで渡す（fake-tier に Tier の値、
# fake-ent に Enterprise の値、fake-nofields があれば欄を出さない）
# 事前確認の後にアカウントを切り替えたふり（本物の認証のファイルを別のアカウントのものに書き換える）
if [ "$1" = auth ] && [ -s FAKE_DIR/fake-auth-switch ]; then printf 'token = "SwitchedAccountToken0123456789"\n' > "$(cat FAKE_DIR/fake-auth-switch)"; fi
if [ "$1" = auth ]; then pwd > FAKE_DIR/fake-auth.log; echo "fake-auth-stderr" >&2; if [ -e FAKE_DIR/fake-notlogged ]; then echo "Not logged in"; else echo "Logged in as t"; if [ ! -e FAKE_DIR/fake-nofields ]; then tier="Devin Pro"; ent=no; [ -s FAKE_DIR/fake-tier ] && tier="$(cat FAKE_DIR/fake-tier)"; [ -s FAKE_DIR/fake-ent ] && ent="$(cat FAKE_DIR/fake-ent)"; printf 'Account:\n  Team ID:           t-1\n  Tier:              %s\n  Enterprise:        %s\n' "$tier" "$ent"; fi; fi; [ -e FAKE_DIR/fake-auth-fail ] && exit 1; exit 0; fi
echo "$0|$PATH" > FAKE_DIR/fake-run.log
grep -q SwitchedAccountToken "$XDG_DATA_HOME/devin/credentials.toml" 2>/dev/null && echo switched > FAKE_DIR/fake-cred.log || echo same > FAKE_DIR/fake-cred.log
echo "proxy=${HTTPS_PROXY:-}|${https_proxy:-}" > FAKE_DIR/fake-proxy.log
# レビューの途中でトークンを更新し、リンクを普通のファイルに置き換える（rename で差し替える書き方のふり）
if [ -e FAKE_DIR/fake-run-rotate ]; then rm -f "$XDG_DATA_HOME/devin/credentials.toml"; printf 'token = "RotatedRunToken0123456789"\n' > "$XDG_DATA_HOME/devin/credentials.toml"; fi
e=""; while [ $# -gt 0 ]; do [ "$1" = --export ] && e="$2"; shift; done
printf '{"steps": [{"source": "agent", "model_name": "swe-2-1-high", "tool_calls": [{"function_name": "exec", "arguments": {"command": "git diff"}}]}]}\n' > "$e"
echo "No problems found."
SH
sed -i.bak "s|FAKE_DIR|$T|g" "$T/fbd/devin"; rm -f "$T/fbd/devin.bak"; chmod +x "$T/fbd/devin"; ln -sf "$T/fbd/devin" "$T/fb/devin";   # env -i で環境変数は届かないので、記録の場所は書き込んでおく
 ln -sf "$(command -v python3)" "$T/fb/python3"; ln -sf "$(command -v git)" "$T/fb/git"
# 偽の sandbox-exec: 受け取ったプロファイルと起動するものを控えて、包まずに起動する
cat > "$T/fb/sandbox-exec" <<'SH'
#!/bin/sh
[ "$1" = -f ] && cat "$2" > "FAKE_DIR/fake-sbx-$$.sb" 2>/dev/null
shift 2; printf '%s\n' "$*" >> FAKE_DIR/fake-sbx.log
exec "$@"
SH
sed -i.bak "s|FAKE_DIR|$T|g" "$T/fb/sandbox-exec"; rm -f "$T/fb/sandbox-exec.bak"; chmod +x "$T/fb/sandbox-exec"
# 偽の codesign: devin 本体の署名の ID を devin と答える（偽の devin はシェルのスクリプトで、署名が無い）
printf '#!/bin/sh\n[ -e "%s/fake-nosign" ] && { echo "code object is not signed at all" >&2; exit 1; }\necho "Identifier=devin" >&2\n' "$T" > "$T/fb/codesign"; chmod +x "$T/fb/codesign"
# claude・codex は PATH に入れない（/usr/bin と /bin には無い）。自前観点は未導入、Codex も無い状態で Devin だけを動かす
XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvfake >/dev/null 2>&1
st=.review-reports/dvfake/status.txt
# Devin は sandbox-exec で包み、Devin 本体（と、レビューでは門番の git に至るまで）のほかはプログラムを起動させない
dvreal="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$T/fbd/devin")"
sb_rev="$(grep -l 'bin/git"' "$T"/fake-sbx-*.sb 2>/dev/null | head -1)"; sb_only="$(grep -L 'bin/git"' "$T"/fake-sbx-*.sb 2>/dev/null | head -1)"
[ -n "$sb_rev" ] && grep -qx '(deny process-exec)' "$sb_rev" && grep -qF "(literal \"$dvreal\")" "$sb_rev" && grep -qF '(literal "/bin/bash")' "$sb_rev" && ! grep -qF '/bin/zsh' "$sb_rev" && grep -qx '(deny file-write\*)' "$sb_rev" && grep -qx '(deny network-outbound)' "$sb_rev" && grep -qx '(deny file-write\*)' "$sb_only" && grep -qF "(deny file-read* (subpath \"$HOME\")" "$sb_rev" && grep -qF "(deny file-read* (subpath \"$HOME\")" "$sb_only" && grep -q '(allow file-read\* .*ai-review-devin\.' "$sb_rev" && ok "Devin のプロファイルは、プログラムの起動を断り（devin の実体・bash・門番の git だけを許す）、書き込みを一時フォルダに、通信を 443 と DNS に絞る" || ng "レビューのプロファイル: $(cat "$sb_rev" 2>/dev/null)"
# レビューの devin 本体は、sandbox-exec からの最初の起動だけに許す（許したシェルから、別の設定で起動し直させない。32 周目の指摘）
[ -n "$sb_rev" ] && grep -qF "(allow process-exec (require-all (literal \"$dvreal\") (require-any (signing-identifier \"com.apple.sandbox-exec\") (signing-identifier \"devin\"))))" "$sb_rev" && ! grep -E '^\(allow process-exec ' "$sb_rev" | grep -v 'sandbox-exec' | grep -qF "(literal \"$dvreal\")" && ok "レビューの devin 本体は、sandbox-exec と devin 自身からの起動だけに許す（シェルから起動し直させない）" || ng "devin の起動し直し: $(grep 'process-exec' "$sb_rev" 2>/dev/null | cut -c1-400)"
# HOME の外のリポジトリでも、元の作業ツリーと出力先の読み取りを断る（ignore 済みの秘密情報・未コミットの変更・並列の出力）
rtop="$(pwd -P)"; rout="$(cd .review-reports/dvfake && pwd -P)"
[ -n "$sb_rev" ] && grep -qF "(subpath \"$rtop\")" "$sb_rev" && grep -q "^(deny file-read\*.*(subpath \"$rtop\")" "$sb_rev" && grep -q "^(deny file-read\*.*(subpath \"$rout\")" "$sb_rev" && grep -q "^(deny file-read\*.*(subpath \"$rtop\")" "$sb_only" && ok "HOME の外のリポジトリでも、Devin のプロファイルは元の作業ツリーと出力先の読み取りを断る" || ng "作業ツリーの読み取り: $(grep 'file-read' "$sb_rev" 2>/dev/null | cut -c1-300)"
# 認証のファイルの読み取りとプロキシへの通信は、署名の ID が devin のプロセスだけ（許したシェル・python には許さない）。
# 一時領域と元の git のディレクトリの読み取りも断る
rtmp="$(cd "${TMPDIR:-/tmp}" && pwd -P)"; rgd="$(cd "$(G rev-parse --git-common-dir)" && pwd -P)"
[ -n "$sb_rev" ] && grep -q '(allow file-read\* (require-all (literal "[^"]*credentials.toml") (signing-identifier "devin")))' "$sb_rev" && grep -q '(allow network-outbound (require-all (remote tcp "localhost:[0-9]*") (signing-identifier "devin")))' "$sb_rev" && grep -q "^(deny file-read\*.*(subpath \"$rtmp\")" "$sb_rev" && grep -q "^(deny file-read\*.*(subpath \"$rgd\")" "$sb_rev" && ok "認証のファイルとプロキシへの通信は署名の ID が devin のプロセスだけに許し、一時領域と元の git のディレクトリの読み取りを断る" || ng "署名の ID と読み取り: $(grep -E 'signing|deny file-read' "$sb_rev" 2>/dev/null | cut -c1-400)"
# 作業コピーへの書き込みはプロファイルで断る（chmod の読み取り専用は同じユーザーなら戻せる）
[ -n "$sb_rev" ] && grep -q '^(deny file-write\* .*ai-review-copy\.' "$sb_rev" && ok "Devin のプロファイルは、作業コピーへの書き込みを断る" || ng "作業コピーの書き込み: $(grep 'file-write' "$sb_rev" 2>/dev/null | cut -c1-300)"
# 門番の git・devin へのリンク・設定のフォルダへの書き込みも断る（27 周目。chmod の読み取り専用は同じユーザーなら戻せる）
[ -n "$sb_rev" ] && grep '^(deny file-write\* ' "$sb_rev" | grep -q '(subpath "[^"]*ai-review-devin\.[^"]*/bin")' && grep '^(deny file-write\* ' "$sb_rev" | grep -q '(subpath "[^"]*ai-review-devin\.[^"]*/dvbin")' && grep '^(deny file-write\* ' "$sb_rev" | grep -q '(subpath "[^"]*ai-review-devin\.[^"]*/cfg")' && ok "Devin のプロファイルは、門番の git・devin へのリンク・設定のフォルダへの書き込みも断る" || ng "bin・dvbin・cfg の書き込み: $(grep 'file-write' "$sb_rev" 2>/dev/null | cut -c1-400)"
# レビューの Devin の通信は手元のプロキシ（egress-proxy.py）だけにする（任意のホストの 443 番・DNS を許さない）
pxp="$(sed -n 's/^proxy=http:\/\/127\.0\.0\.1:\([0-9][0-9]*\)|http:\/\/127\.0\.0\.1:[0-9][0-9]*$/\1/p' "$T/fake-proxy.log" 2>/dev/null)"
[ -n "$pxp" ] && [ -n "$sb_rev" ] && grep -qF "(allow network-outbound (require-all (remote tcp \"localhost:$pxp\") (signing-identifier \"devin\")))" "$sb_rev" && ! grep -qF '*:443' "$sb_rev" && ! grep -qF '/var/run/mDNSResponder' "$sb_rev" && ok "レビューの Devin は HTTPS_PROXY で手元のプロキシを通し、プロファイルはそのポートへの通信だけを許す" || ng "プロキシ: $(cat "$T/fake-proxy.log" 2>/dev/null) $(grep network "$sb_rev" 2>/dev/null)"
! pgrep -f "egress-proxy.py --port-file $T" >/dev/null 2>&1 && ok "終わった後に、手元のプロキシを止める" || ng "プロキシが残っている: $(pgrep -fl "egress-proxy.py --port-file $T")"
[ -n "$sb_only" ] && grep -qx '(deny process-exec)' "$sb_only" && grep -qF "(literal \"$dvreal\")" "$sb_only" && ! grep -qF '/bin/sh' "$sb_only" && ok "auth status・plugins list の Devin のプロファイルは devin の実体だけを許す" || ng "devin だけのプロファイル: $(cat "$sb_only" 2>/dev/null)"
grep -q 'dvbin/devin --model swe-2-1-high ' "$T/fake-sbx.log" 2>/dev/null && grep -q 'dvbin/devin plugins list --process-model in-process' "$T/fake-sbx.log" && grep -q 'dvbin/devin auth status' "$T/fake-sbx.log" && ok "レビュー・auth status・plugins list の devin を sandbox-exec で包んで起動する" || ng "sandbox-exec で包んでいない: $(cat "$T/fake-sbx.log" 2>/dev/null | cut -c1-200)"
# devin 本体の署名の ID を読めなければ、Devin を起動せずに切り替える
: > "$T/fake-nosign"
XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvnosign >/dev/null 2>&1
rm -f "$T/fake-nosign"
grep -q '^FALLBACK devin-review -> codex-review (devin 本体の署名の ID を読めない' .review-reports/dvnosign/status.txt && ok "devin 本体の署名の ID を読めなければ、Devin を使わずに切り替える" || ng "dvnosign: $(cat .review-reports/dvnosign/status.txt)"
# sandbox-exec が無ければ Devin を起動せず Codex に切り替える
mkdir -p "$T/nosbx"; for f in /usr/bin/*; do [ "${f##*/}" = sandbox-exec ] || ln -sf "$f" "$T/nosbx/${f##*/}"; done
rm -f "$T/fb/sandbox-exec.off"; mv "$T/fb/sandbox-exec" "$T/fb/sandbox-exec.off"
XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:$T/nosbx:/bin" "$BASH" "$RR" --out .review-reports/dvnosbx >/dev/null 2>&1
mv "$T/fb/sandbox-exec.off" "$T/fb/sandbox-exec"
grep -q '^FALLBACK devin-review -> codex-review (sandbox-exec が無い' .review-reports/dvnosbx/status.txt && ! grep -q '^started devin-review' .review-reports/dvnosbx/status.txt && ok "sandbox-exec が無ければ、Devin を起動せず切り替える" || ng "dvnosbx: $(cat .review-reports/dvnosbx/status.txt)"
case "$(cat "$T/fake-auth.log" 2>/dev/null)" in */ai-review-devin.*/home) ok "devin auth status は Devin の一時フォルダ（空の HOME）で動かす" ;; *) ng "auth status の場所: $(cat "$T/fake-auth.log" 2>/dev/null)" ;; esac
grep -q '^ok devin-review' "$st" && grep -qx 'MODEL devin-review swe-2-1-high' "$st" && [ ! -e .review-reports/dvfake/devin-review.export.json ] && ok "偽の devin: export は一時フォルダに書き、モデルの確認が通る" || ng "dvfake: $(cat "$st")"
touch "$T/fake-notlogged"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvfake2 >/dev/null 2>&1
grep -q '^FALLBACK devin-review -> codex-review (Devin にログインしていない' .review-reports/dvfake2/status.txt && grep -q 'fake-auth-stderr' .review-reports/dvfake2/devin-review.setup.log && grep -q 'Devin にログインしていない' .review-reports/dvfake2/devin-review.setup.log && ok "準備のエラー出力と失敗の理由を同じ記録に追記する（上書きしない）" || ng "dvfake2: $(cat .review-reports/dvfake2/status.txt) / $(cat .review-reports/dvfake2/devin-review.setup.log 2>/dev/null)"
rm -f "$T/fake-notlogged"
# 組織アカウントの Devin は使わない（組織が配る必須のプラグインのフックを止められない）。devin auth status の
# Enterprise: no で、Tier が Devin Free・Trial・Pro のときだけ使う。それ以外と、欄が読めないときは Codex に切り替える
for c in "ent-yes|yes|Devin Pro" "teams|no|Devin Teams" "enterprise|no|Devin Enterprise" "nofields||"; do
  cn="${c%%|*}"; r="${c#*|}"; ce="${r%%|*}"; ct="${r#*|}"
  rm -f "$T/fake-tier" "$T/fake-ent" "$T/fake-nofields"
  if [ "$cn" = nofields ]; then : > "$T/fake-nofields"; else printf '%s\n' "$ce" > "$T/fake-ent"; printf '%s\n' "$ct" > "$T/fake-tier"; fi
  XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out ".review-reports/dvorg-$cn" >/dev/null 2>&1
  grep -q '^FALLBACK devin-review -> codex-review (Devin のアカウントが個人のプラン' ".review-reports/dvorg-$cn/status.txt" && ! grep -q '^started devin-review' ".review-reports/dvorg-$cn/status.txt" && ok "Devin のアカウントが個人のプランでなければ（${cn}）、Devin を起動せず切り替える" || ng "dvorg-${cn}: $(cat ".review-reports/dvorg-$cn/status.txt")"
done
for t in "Devin Free" "Devin Trial"; do
  rm -f "$T/fake-nofields"; printf 'no\n' > "$T/fake-ent"; printf '%s\n' "$t" > "$T/fake-tier"
  XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out ".review-reports/dvper-${t#Devin }" >/dev/null 2>&1
  grep -q '^ok devin-review' ".review-reports/dvper-${t#Devin }/status.txt" && ok "個人のプラン（${t}）なら Devin を使う" || ng "dvper-${t}: $(cat ".review-reports/dvper-${t#Devin }/status.txt")"
done
rm -f "$T/fake-tier" "$T/fake-ent" "$T/fake-nofields"
# 組織が配るプラグインのフックは設定を切っても読み込まれる。一覧がちょうど「No plugins installed.」でなければ起動しない
case "$(cat "$T/fake-plugins.log" 2>/dev/null)" in */ai-review-devin.*/home) ok "devin plugins list は Devin の一時フォルダ（空の HOME）で動かす" ;; *) ng "plugins list の場所: $(cat "$T/fake-plugins.log" 2>/dev/null)" ;; esac
touch "$T/fake-plugins"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvplg >/dev/null 2>&1; rm -f "$T/fake-plugins"
grep -q '^FALLBACK devin-review -> codex-review (Devin にプラグインが入っている' .review-reports/dvplg/status.txt && ! grep -q '^started devin-review' .review-reports/dvplg/status.txt && ok "プラグインが入っていれば Devin を起動せずに Codex に切り替える" || ng "dvplg: $(cat .review-reports/dvplg/status.txt)"
# 一覧の標準エラーは比べない（標準出力だけがちょうど「No plugins installed.」なら通し、標準エラーは準備の記録に残す）
touch "$T/fake-plugins-stderr"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvplg3 >/dev/null 2>&1; rm -f "$T/fake-plugins-stderr"
grep -q '^ok devin-review' .review-reports/dvplg3/status.txt && ! grep -q '^FALLBACK devin-review' .review-reports/dvplg3/status.txt && ok "plugins list の標準エラーに何か出ても、標準出力だけで判定する" || ng "dvplg3: $(cat .review-reports/dvplg3/status.txt)"
touch "$T/fake-plugins-fail"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvplg2 >/dev/null 2>&1; rm -f "$T/fake-plugins-fail"
grep -q '^FALLBACK devin-review -> codex-review (Devin にプラグインが入っている' .review-reports/dvplg2/status.txt && ok "プラグインの一覧を取れない（終了コードが 0 でない）ときも切り替える" || ng "dvplg2: $(cat .review-reports/dvplg2/status.txt)"
# devin auth status が「Logged in」と個人のプランの欄を出しても、終了コードが 0 でなければ切り替える（36 周目の指摘）
touch "$T/fake-auth-fail"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvauthrc >/dev/null 2>&1; rm -f "$T/fake-auth-fail"
grep -q '^FALLBACK devin-review -> codex-review (Devin にログインしていない' .review-reports/dvauthrc/status.txt && ! grep -q '^started devin-review' .review-reports/dvauthrc/status.txt && ok "devin auth status が非ゼロで終われば、出力が通っても切り替える" || ng "dvauthrc: $(cat .review-reports/dvauthrc/status.txt)"
# 準備中（devin auth status の待ち）に止められたら、認証の確認も止めてすぐ終わる
touch "$T/fake-auth-hang"; rm -f "$T/fake-auth.pid"
( XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvfake3 >/dev/null 2>&1 ) & rp=$!
for _ in $(seq 1 100); do [ -s "$T/fake-auth.pid" ] && break; sleep 0.2; done
[ -e .review-reports/dvfake3/devin-review.setup.log ]; sl_during=$?
t0=$(date +%s); kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null; dt=$(( $(date +%s) - t0 )); sleep 1
[ $sl_during -ne 0 ] && [ ! -e .review-reports/dvfake3/devin-review.setup.log ] && ok "準備のエラー出力は、伏せるまで出力先に置かない（準備中に止めても残らない）" || ng "dvfake3: 準備中に setup.log が出力先にあった"
ap="$(cat "$T/fake-auth.pid" 2>/dev/null)"
[ -n "$ap" ] && ! kill -0 "$ap" 2>/dev/null && [ $dt -lt 10 ] && ok "準備中に止められたら、devin auth status も止めてすぐ終わる（${dt} 秒）" || { ng "auth status が残る（pid=${ap:-不明}、${dt} 秒）"; [ -n "$ap" ] && kill "$ap" 2>/dev/null; }
rm -f "$T/fake-auth-hang"
# Devin の生の出力は一時フォルダに書き、確かめて伏せた後で出力先へ移す（中断しても出力先に生の出力が残らない）
# （timeout のダミーは起動した時点で出力のファイルを作るので、実行中の置き場を確かめられる）
( AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_FAIL="devin-review:timeout" bash "$RR" --out .review-reports/dvint --timeout 60 >/dev/null 2>&1 ) & rp=$!
for _ in $(seq 1 100); do grep -q '^started devin-review' .review-reports/dvint/status.txt 2>/dev/null && break; sleep 0.2; done
sleep 1; [ -e .review-reports/dvint/devin-review.md ]; during=$?
kill -TERM "$rp" 2>/dev/null; wait "$rp" 2>/dev/null
[ $during -ne 0 ] && [ ! -e .review-reports/dvint/devin-review.md ] && ok "Devin の実行中は出力先に devin-review.md を書かない（中断しても生の出力が残らない）" || ng "dvint: 実行中に出力先にあった=$([ $during -eq 0 ] && echo yes || echo no) $(ls .review-reports/dvint)"
# Devin の実行の間に作業コピーが変わったら（読み取り専用を戻されても）、結果を使わず切り替える
AI_REVIEW_DRY_FAIL="devin-review:tamper" run --out .review-reports/dvtm; rct=$?
grep -q '^FALLBACK devin-review -> codex-review (作業コピーが Devin の実行の間に変わった' .review-reports/dvtm/status.txt && grep -q '^ok codex-review' .review-reports/dvtm/status.txt && [ $rct -eq 0 ] && ok "作業コピーが変わったら Devin の結果を使わず Codex に切り替える" || ng "dvtm: rc=$rct $(cat .review-reports/dvtm/status.txt)"
AI_REVIEW_DRY_FAIL="devin-review:fifo" run --out .review-reports/dvff
grep -q '^FALLBACK devin-review -> codex-review (作業コピーを確かめられない' .review-reports/dvff/status.txt && ok "確かめられない項目（FIFO など）ができたら切り替える" || ng "dvff: $(cat .review-reports/dvff/status.txt)"
# --base origin/HEAD（コピーには無い名前）でも、Devin の指示は解決した SHA で比較させる
run --out .review-reports/dvb --base origin/HEAD
grep -qE '^Review the changes between [0-9a-f]{40} and HEAD in this repository \(see `git diff [0-9a-f]{40}\.\.\.HEAD`\)' .review-reports/dvb/devin-review.prompt.md && ok "コピーで比較元の名前が引けなければ、指示に解決した SHA を書く" || ng "dvb: $(cat .review-reports/dvb/devin-review.prompt.md)"
# 出力に Devin の認証の中身が出たら、伏せて切り替える
mkdir -p "$T/xdata2/devin"; echo 'token = "tok-ABCDEFGHIJKLMNOPQRSTUV123456"' > "$T/xdata2/devin/credentials.toml"
XDG_DATA_HOME="$T/xdata2" AI_REVIEW_DRY_DEVIN='[High] dv.js:1 leaked tok-ABCDEFGHIJKLMNOPQRSTUV123456' run --out .review-reports/dvcr
grep -q '^FALLBACK devin-review -> codex-review (出力に Devin の認証の中身があった' .review-reports/dvcr/status.txt && ! grep -rq 'tok-ABCDEFGHIJKLMNOPQRSTUV123456' .review-reports/dvcr && [ ! -e .review-reports/dvcr/devin-review.failed.md ] && [ ! -s .review-reports/dvcr/devin-review.md ] && ok "出力に認証の中身があれば、出力そのものを残さずに切り替える（base64 などの残りも残さない）" || ng "dvcr: $(cat .review-reports/dvcr/status.txt) $(grep -rl tok-ABC .review-reports/dvcr)"
# 伏せ字を確かめられない（認証のファイルを読めない）ときは、出力を残さずに切り替える
cp "$T/xdata2/devin/credentials.toml" "$T/xdata2/devin/c.bak"; chmod 000 "$T/xdata2/devin/credentials.toml"
XDG_DATA_HOME="$T/xdata2" AI_REVIEW_DRY_DEVIN='[High] dv.js:1 x' run --out .review-reports/dvcr2
chmod 600 "$T/xdata2/devin/credentials.toml"
grep -qE '^FALLBACK devin-review -> codex-review \((伏せ字を確かめられない|認証のファイルから伏せる値を取れない)' .review-reports/dvcr2/status.txt && [ ! -e .review-reports/dvcr2/devin-review.failed.md ] && [ ! -s .review-reports/dvcr2/devin-review.md ] && ok "伏せ字を確かめられなければ、出力を残さずに切り替える" || ng "dvcr2: $(cat .review-reports/dvcr2/status.txt) $(ls .review-reports/dvcr2)"
# 捨てた Devin の出力が決めた形に合わなければ、MUST-ADDRESS の自動項目にする（黙って消さない）
AI_REVIEW_DRY_DEVIN='See the [High] issue: dv.js:1 SQL injection' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvf-disc2
python3 "$GP" summary --run .review-reports/dvf-disc2 | python3 -c 'import json,sys;d=json.load(sys.stdin);a=[i for i in d["auto_items"] if i["source"]=="discarded:devin-review"];assert d["floor"]=="must-address" and a and a[0]["tier"]=="MUST-ADDRESS", d' 2>/dev/null && ok "捨てた出力が決めた形に合わなければ MUST-ADDRESS の自動項目にする" || ng "dvf-disc2: $(python3 "$GP" summary --run .review-reports/dvf-disc2)"
# MCP の定義ファイル（.mcp.json・mcp.json）がレビュー対象にあれば Devin を起動しない
G checkout -q -b dvmcp origin/main; mkdir -p .vscode; echo '{}' > .vscode/mcp.json; G add -A; G commit -qm mcp
run --out .review-reports/dvmcp
grep -q '^FALLBACK devin-review -> codex-review (レビュー対象に .vscode/mcp.json がある' .review-reports/dvmcp/status.txt && ok "MCP の定義ファイルがあれば Codex に切り替える" || ng "dvmcp: $(cat .review-reports/dvmcp/status.txt)"
G checkout -q dv1
# FALLBACK と切り替え先の ok の行があっても、切り替え先の出力が空なら Devin の未取得を消さない
d="$T/dv-fb3"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; : > "$d/codex-review.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (空の出力)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="must-address" and any(i["source"] in ("unavailable:devin-review","unavailable:codex-review") for i in d["auto_items"]), d' 2>/dev/null && ok "切り替え先の出力が空なら、未取得の項目を残す" || ng "fb3: $(python3 "$GP" summary --run "$d")"
# 決めた形ではない行の High は推し量らない（MUST-ADDRESS の parse の自動項目）
[ "$(mkdv g4 $'🔴 [High] dv.js:1 SQL injection\nFINDINGS: 1')" = "must-address parse:devin-review" ] && ok "決めた形ではない行の High は MUST-ADDRESS の parse の自動項目にする" || ng "g4: $(mkdv g4 '🔴 [High] dv.js:1 x')"
# 記録: Devin の [High] は、source に devin-review を含む BLOCK の項目が無いと拒む
AI_REVIEW_DRY_DEVIN=$'[High] dv.js:1 id を SQL に連結している（SQL インジェクション）\nFINDINGS: 1' run --out .review-reports/dvr
bash "$RG" --verdict pass --escalate false --escalation-done false --report .review-reports/dvr/report.md >"$T/rg.out" 2>&1 && ng "Devin の [High] を書き起こさずに記録できた" || { grep -q 'devin-review の結論は block' "$T/rg.out" && ok "Devin の [High] を書き起こさなければ記録を拒む" || ng "dvr: $(cat "$T/rg.out")"; }
itd="$(items '[{"id":"D1","source":"devin-review","file":"dv.js","line":1,"tier":"BLOCK","severity":"High","summary":"id を SQL に連結している（SQL インジェクション）","high_risk":true,"category":"correctness"}]')"
bash "$RG" --verdict block --items "$itd" --escalate false --escalation-done false --report .review-reports/dvr/report.md >"$T/rg.out" 2>&1 && [ "$(jget verdict)" = "block" ] && ok "source に devin-review を含む BLOCK の項目があれば記録できる" || ng "dvr の記録: $(cat "$T/rg.out")"

# ---- 7 周目の指摘 ----
# Devin は、本物の git の無い専用のフォルダ（一時フォルダの dvbin）から起動する（Devin は自分の置き場所を PATH の
# 前の方に置くので、/opt/homebrew/bin などから起動すると、門番の git より本物の git が先に見つかる）
lg="$(cat "$T/fake-run.log" 2>/dev/null)"
case "$lg" in */ai-review-devin.*/dvbin/devin\|*/ai-review-devin.*/bin:*/ai-review-devin.*/dvbin:/usr/bin:/bin) ok "Devin は一時フォルダの dvbin から、門番の git を先頭にした PATH で起動する" ;; *) ng "Devin の起動: $lg" ;; esac
# export が無い（途中で落ちた）と認証のファイルに触れたかを確かめられない。出力を残さずに切り替える
AI_REVIEW_DRY_DEVIN=$'[High] dv.js:1 x\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:noexport" run --out .review-reports/dvnx
grep -q '^FALLBACK devin-review -> codex-review (.*確かめられない' .review-reports/dvnx/status.txt && [ ! -e .review-reports/dvnx/devin-review.failed.md ] && [ ! -s .review-reports/dvnx/devin-review.md ] && ok "export が無ければ、出力を残さずに切り替える" || ng "dvnx: $(cat .review-reports/dvnx/status.txt) $(ls .review-reports/dvnx)"
# 設定のディレクトリ・MCP の定義ファイルは大文字小文字を問わず探す（macOS のファイルシステムは区別しない）
G checkout -q -b dvcase origin/main; mkdir -p sub; echo '{}' > sub/MCP.json; G add -A; G commit -qm mcpcase
run --out .review-reports/dvcase
grep -q '^FALLBACK devin-review -> codex-review (レビュー対象に sub/MCP.json がある' .review-reports/dvcase/status.txt && ok "大文字の MCP.json でも Codex に切り替える" || ng "dvcase: $(cat .review-reports/dvcase/status.txt)"
G checkout -q dv1
# 記録: Devin に読める指摘があるときは、parse の自動項目だけで Devin の指摘を覆ったことにしない
AI_REVIEW_DRY_DEVIN=$'[Medium] dv.js:1 入力を検証していない\n- Medium: 1' run --out .review-reports/dvpa
bash "$RG" --verdict must-address --escalate false --escalation-done false --report .review-reports/dvpa/report.md >"$T/rg.out" 2>&1 && ng "Devin の [Medium] を書き起こさずに parse の項目だけで記録できた" || { grep -q 'devin-review の結論は' "$T/rg.out" && ok "Devin の読める指摘は、parse の自動項目とは別に書き起こさせる" || ng "dvpa: $(cat "$T/rg.out")"; }

# ---- 8 周目の指摘 ----
# 出力を残さずに捨てても、段の数（High を見つけたこと）はゲートに残す
python3 "$GP" summary --run .review-reports/dvnx | python3 -c 'import json,sys;d=json.load(sys.stdin);a=[i for i in d["auto_items"] if i["source"]=="discarded:devin-review"];assert d["floor"]=="block" and a and a[0]["tier"]=="BLOCK", d' 2>/dev/null && grep -q '^DISCARDED devin-review high=1 ' .review-reports/dvnx/status.txt && ! grep -rq 'dv.js:1 x' .review-reports/dvnx && ok "出力を残さずに捨てても、High を見つけたことは BLOCK の自動項目に残す（本文は残さない）" || ng "dvnx の summary: $(python3 "$GP" summary --run .review-reports/dvnx | head -c 600) / $(cat .review-reports/dvnx/status.txt)"
# --local で GIT_INDEX_FILE が指定されていれば、Devin のコピーに同じ index を写せないので Codex に切り替える
echo 'x' > dvidx.txt
GIT_INDEX_FILE="$T/alt.idx" run --local --out .review-reports/dvidx
rm -f dvidx.txt
grep -q '^FALLBACK devin-review -> codex-review (GIT_INDEX_FILE' .review-reports/dvidx/status.txt && ok "--local で GIT_INDEX_FILE があれば Codex に切り替える" || ng "dvidx: $(cat .review-reports/dvidx/status.txt)"
# 記録: 形どおりの [Medium] と、形に合わない行（parse の自動項目）。具体的な指摘の照合は形どおりの段（Medium）で行う
AI_REVIEW_DRY_DEVIN=$'[Medium] dv.js:1 入力を検証していない\n- High: 1 issue' run --out .review-reports/dvpb
itd="$(items '[{"id":"P1","source":"devin-review","file":"dv.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"入力を検証していない","category":"correctness"}]')"
bash "$RG" --verdict must-address --items "$itd" --escalate false --escalation-done false --report .review-reports/dvpb/report.md >"$T/rg.out" 2>&1 && [ "$(jget verdict)" = "must-address" ] && ok "形どおりの Medium を書き起こせば、形に合わない行があっても記録できる" || ng "dvpb: $(cat "$T/rg.out")"
# 記録: 捨てた Devin の指摘と、切り替え先の指摘が同じ位置なら 1 件にまとめる
AI_REVIEW_DRY_DEVIN=$'[Medium] dv.js:1 入力を検証していない\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvdd
itd="$(items '[{"id":"C1","source":"codex-review+discarded:devin-review","file":"dv.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"入力を検証していない","category":"correctness"}]')"
bash "$RG" --verdict must-address --items "$itd" --escalate false --escalation-done false --report .review-reports/dvdd/report.md >"$T/rg.out" 2>&1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=d["must_address"];assert len(m)==1 and "discarded:devin-review" in m[0]["source"], m' "$latest" 2>/dev/null && ok "捨てた Devin の指摘と同じ位置の項目は 1 件にまとめる" || ng "dvdd: $(cat "$T/rg.out") $(jget must_address)"

# ---- 9 周目の指摘 ----
# 記録: 捨てた Devin の指摘は、書き起こした項目が source に discarded:<名前> を挙げたときだけ 1 件にまとめる
AI_REVIEW_DRY_DEVIN=$'[Medium] dv.js:1 権限を確かめていない\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvdd2
itd="$(items '[{"id":"C1","source":"codex-review","file":"dv.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"入力を検証していない","category":"correctness"}]')"
bash "$RG" --verdict must-address --items "$itd" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い（捨てた指摘がセキュリティ）" --report .review-reports/dvdd2/report.md >"$T/rg.out" 2>&1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=d["must_address"];assert len(m)==2, m' "$latest" 2>/dev/null && ok "同じ行でも、同じ問題と示していなければ捨てた Devin の指摘を別の項目に残す" || ng "dvdd2: $(cat "$T/rg.out") $(jget must_address)"
# 捨てた出力の全体がフェンスで囲まれていれば、形に合わない出力の自動項目を付ける（中の形どおりの [High] は BLOCK に数える）
d="$T/dv-fence"; mkdir -p "$d"; printf '## 4.4 結論\n**`PASS`**\nVERDICT: PASS\n' > "$d/own-review.md"; printf 'No findings.\n' > "$d/codex-review.md"
printf '```\n[High] dv.js:1 SQL injection\n```\n' > "$d/devin-review.failed.md"
printf 'started devin-review pid=1\nFALLBACK devin-review -> codex-review (別のモデルで動いた)\nstarted codex-review pid=2\nok codex-review 1 lines\n' > "$d/status.txt"
python3 "$GP" summary --run "$d" | python3 -c 'import json,sys;d=json.load(sys.stdin);assert d["floor"]=="block" and any(i["source"]=="discarded:devin-review" and i["file"]=="" and i["tier"]=="MUST-ADDRESS" for i in d["auto_items"]), d' 2>/dev/null && ok "フェンスで囲まれた捨てた出力は、形に合わない自動項目を付け、中の形どおりの High は BLOCK にする" || ng "dv-fence: $(python3 "$GP" summary --run "$d")"
# --local: Devin のコピーに秘密情報のファイルが入っていれば、Devin も Codex も起動しない（判定の後に足されたもの）
printf 'TOKEN=x\n' > .env
run --local --out .review-reports/dvsec
rm -f .env
grep -q '^UNAVAILABLE devin-review (devin disabled: Devin のコピーに秘密情報' .review-reports/dvsec/status.txt && ! grep -q '^started codex' .review-reports/dvsec/status.txt && ! grep -q '^FALLBACK' .review-reports/dvsec/status.txt && ok "--local でコピーに秘密情報があれば、Devin も Codex も起動しない" || ng "dvsec: $(cat .review-reports/dvsec/status.txt)"
# コピーの再判定は、呼び出し元の git の設定（GIT_CONFIG_COUNT の core.excludesFile など）を保ち、fsmonitor だけを足す
printf '.env\n' > "$T/gx21"; printf '[core]\n\texcludesFile = %s\n' "$T/gx21" > "$T/gcfg21"; printf 'TOKEN=x\n' > .env
GIT_CONFIG_GLOBAL="$T/gcfg21" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.excludesFile GIT_CONFIG_VALUE_0=/dev/null run --local --out .review-reports/dvsec2
rm -f .env
grep -q '^UNAVAILABLE devin-review (devin disabled: Devin のコピーに秘密情報' .review-reports/dvsec2/status.txt && ! grep -q '^started devin' .review-reports/dvsec2/status.txt && ok "コピーの再判定は、呼び出し元が環境変数で渡した git の設定を保つ" || ng "dvsec2: $(cat .review-reports/dvsec2/status.txt)"
# コピーの再判定は、git の除外の設定にかかわらず、実際にコピーへ写したファイルを見る（元のリポジトリの設定で除外を
# 外した .env は写るが、コピーの側ではグローバルの除外で見えなくなる形）
printf 'TOKEN=x\n' > .env; G config core.excludesFile /dev/null
GIT_CONFIG_GLOBAL="$T/gcfg21" run --local --out .review-reports/dvsec3
G config --unset core.excludesFile; rm -f .env
grep -q '^UNAVAILABLE devin-review (devin disabled: Devin のコピーに秘密情報' .review-reports/dvsec3/status.txt && ! grep -q '^started devin' .review-reports/dvsec3/status.txt && ok "コピーの再判定は、実際に写した未追跡のファイルを除外の設定にかかわらず見る" || ng "dvsec3: $(cat .review-reports/dvsec3/status.txt)"
# devin auth status を動かす前に、一時フォルダの上の設定のディレクトリを確かめる（認証の確認をそこで動かさない）
mkdir -p "$T/tw/.agents" "$T/tw/tmp"; rm -f "$T/fake-auth.log"
TMPDIR="$T/tw/tmp" XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvtw >/dev/null 2>&1
[ ! -e "$T/fake-auth.log" ] && grep -q '^FALLBACK devin-review -> codex-review (.*\.agents/' .review-reports/dvtw/status.txt && ok "一時フォルダの上に .agents/ があれば、devin auth status を動かさずに切り替える" || ng "dvtw: auth=$(cat "$T/fake-auth.log" 2>/dev/null) $(cat .review-reports/dvtw/status.txt)"
# --local: 未追跡のファイルを写すとき、途中のリンクをたどってコピーの外に書かない
G checkout -q -b dvln origin/main; mkdir -p "$T/outside"; ln -s "$T/outside" lnk; G add lnk; G commit -qm lnk
G update-index --skip-worktree lnk; rm lnk; mkdir lnk; echo x > lnk/x
run --local --out .review-reports/dvln
[ ! -e "$T/outside/x" ] && ok "未追跡の写しは、途中のリンクをたどってコピーの外に書かない" || ng "dvln: コピーの外に書いた"
rm -rf lnk; G update-index --no-skip-worktree lnk; G checkout -q -- lnk 2>/dev/null; G checkout -q dv1

# ---- 10 周目の指摘 ----
# 読める段の行の横に、段の無い path:line の行（読み残し）があれば parse の自動項目を付ける
[ "$(mkdv u1 $'[Low] dv.js:3 typo\n- dv.js:12 command injection')" = "must-address parse:devin-review" ] && ok "読める段の行があっても、段の無い path:line の行には parse の自動項目を付ける" || ng "u1: $(mkdv u1 $'[Low] dv.js:3 typo\n- dv.js:12 x')"
# 記録: 同じ行の別々の捨てた指摘は、書き起こした 1 項目が 1 件だけを吸収する
AI_REVIEW_DRY_DEVIN=$'[Medium] dv.js:1 入力を検証していない\n[Medium] dv.js:1 権限を確かめていない\nFINDINGS: 2' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvdd3
itd="$(items '[{"id":"C1","source":"codex-review+discarded:devin-review","file":"dv.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"入力を検証していない","category":"correctness"}]')"
bash "$RG" --verdict must-address --items "$itd" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い（捨てた指摘がセキュリティ）" --report .review-reports/dvdd3/report.md >"$T/rg.out" 2>&1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=d["must_address"];assert len(m)==2, m' "$latest" 2>/dev/null && ok "同じ行の別々の捨てた指摘は、書き起こした 1 項目が 1 件だけをまとめる" || ng "dvdd3: $(cat "$T/rg.out") $(jget must_address)"
# 54 周目の指摘: --deep で両方の Devin の捨てた指摘が同じ問題なら、両方を source に挙げた 1 項目が、レビュアーごとに 1 件ずつまとめる
AI_REVIEW_DRY_DEVIN=$'[Medium] dv.js:1 入力を検証していない\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:model,devin-deep:model" run --deep --out .review-reports/dvdd54
itd="$(items '[{"id":"C1","source":"codex-review+codex-astra+discarded:devin-review+discarded:devin-deep","file":"dv.js","line":1,"tier":"MUST-ADDRESS","severity":"Medium","summary":"入力を検証していない","category":"correctness"}]')"
bash "$RG" --verdict must-address --items "$itd" --escalate true --escalation-done true --report .review-reports/dvdd54/report.md >"$T/rg.out" 2>&1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=d["must_address"];assert len(m)==1 and d["run"]=="dvdd54", m' "$latest" 2>/dev/null && ok "--deep で両方の Devin の捨てた同じ指摘は、両方を挙げた 1 項目にまとめる" || ng "dvdd54: $(grep -E 'FALLBACK|^ok' .review-reports/dvdd54/status.txt 2>/dev/null | tr '\n' ' ') $(cat "$T/rg.out") $(jget must_address)"
# --local: Codex に切り替える前に、作業ツリーの秘密情報を確かめ直す（Devin のコピーを確かめた後に足されたもの）
AI_REVIEW_DRY_FAIL="devin-review:fail" AI_REVIEW_DRY_BEFORE_FALLBACK="touch .env.late && printf 'K=v\\n' > .env.late" run --local --out .review-reports/dvlate; rcl=$?
rm -f .env.late
[ $rcl -eq 1 ] && grep -q '^UNAVAILABLE codex-review (秘密情報' .review-reports/dvlate/status.txt && ! grep -q '^started codex-review' .review-reports/dvlate/status.txt && ok "--local で切り替える前に秘密情報が足されていたら、Codex を起動しない" || ng "dvlate: $(cat .review-reports/dvlate/status.txt)"
# 55 周目の指摘: --local で切り替える前の秘密情報の確かめ直しの間も、ほかのレビュアーの上限を見張る（確かめ直しにも上限）
AI_REVIEW_DRY_FAIL="devin-review:fail,devin-deep:timeout" AI_REVIEW_DRY_RECHECK_SLEEP=8 run --local --deep --timeout 30 --deep-timeout 3 --out .review-reports/dvrc55
st=.review-reports/dvrc55/status.txt
lt="$(grep -n 'TIMEOUT after 3s: devin-deep' "$st" | cut -d: -f1)"; lc="$(grep -n '^started codex-review' "$st" | cut -d: -f1)"
[ -n "$lt" ] && [ -n "$lc" ] && [ "$lt" -lt "$lc" ] && ok "--local の切り替え前の確かめ直しの間も、ほかのレビュアーの上限で止める" || ng "dvrc55: $(cat "$st")"
AI_REVIEW_DRY_FAIL="devin-review:fail" AI_REVIEW_DRY_RECHECK_SLEEP=30 run --local --timeout 3 --out .review-reports/dvrc55b; rcb=$?
st=.review-reports/dvrc55b/status.txt
[ $rcb -eq 1 ] && grep -q '^UNAVAILABLE codex-review (秘密情報.*確かめられない' "$st" && ! grep -q '^started codex-review' "$st" && ok "確かめ直しが上限を過ぎたら、確かめられないとして Codex を起動しない" || ng "dvrc55b: rc=$rcb $(cat "$st")"
# 56 周目の指摘: 確かめ直しの途中で止められたら、確かめ直しのプロセスと一時ファイルも片づける
rm -f "$TMPDIR"/ai-review-recheck.* 2>/dev/null
( AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_FAIL="devin-review:fail" AI_REVIEW_DRY_RECHECK_SLEEP=37 exec bash "$RR" --local --timeout 60 --out .review-reports/dvrc56 >/dev/null 2>&1 ) & rp56=$!
for _ in $(seq 1 100); do ls "$TMPDIR"/ai-review-recheck.* >/dev/null 2>&1 && break; sleep 0.1; done
seen56="$(ls "$TMPDIR"/ai-review-recheck.* 2>/dev/null | wc -l | tr -d ' ')"; sleep 0.5
kill -TERM "$rp56" 2>/dev/null; wait "$rp56" 2>/dev/null; sleep 0.5
left56="$(ls "$TMPDIR"/ai-review-recheck.* 2>/dev/null | wc -l | tr -d ' ')"; proc56="$(pgrep -f 'sleep 37' | wc -l | tr -d ' ')"
[ "$seen56" = 1 ] && [ "$left56" = 0 ] && [ "$proc56" = 0 ] && ok "確かめ直しの途中で止められたら、そのプロセスと一時ファイルを片づける" || ng "dvrc56: seen=$seen56 left=$left56 proc=$proc56"
pkill -f 'sleep 37' 2>/dev/null; rm -f "$TMPDIR"/ai-review-recheck.* 2>/dev/null
# --local: ステージ済みの秘密情報のファイル（作業ツリーは HEAD と同じに戻したもの）も判定する
G checkout -q -b dvst origin/main; printf 'K=1\n' > .env; G add -f .env; G commit -qm env; printf 'K=2\n' > .env; G add -f .env; printf 'K=1\n' > .env
run --local --out .review-reports/dvst
grep -q '^UNAVAILABLE devin-review' .review-reports/dvst/status.txt && ! grep -q '^started codex' .review-reports/dvst/status.txt && ok "--local でステージ済みだけの秘密情報のファイルも判定する" || ng "dvst: $(cat .review-reports/dvst/status.txt)"
G reset -q --hard; G checkout -q dv1
# 認証のファイルから伏せる値を取れなければ、起動の前に切り替える
mkdir -p "$T/xdata3/devin"; echo 'token = "x"' > "$T/xdata3/devin/credentials.toml"
XDG_DATA_HOME="$T/xdata3" run --out .review-reports/dvcv
grep -q '^FALLBACK devin-review -> codex-review (認証のファイルから伏せる値を取れない' .review-reports/dvcv/status.txt && ! grep -q '^started devin-review' .review-reports/dvcv/status.txt && ok "伏せる値を取れない認証のファイルなら、起動の前に切り替える" || ng "dvcv: $(cat .review-reports/dvcv/status.txt)"

# 作業コピーと一緒に一覧（manifest）も書き換えられたら、一覧のハッシュの違いで見つけて切り替える
AI_REVIEW_DRY_FAIL="devin-review:tampermf" run --out .review-reports/dvtm2
# 一覧は Devin が書けない場所にある（29 周目から）。Devin の一時フォルダの同じ名前を書き換えても、作業コピーの比較で見つける
grep -q '^FALLBACK devin-review -> codex-review (作業コピーが Devin の実行の間に変わった' .review-reports/dvtm2/status.txt && ok "作業コピーと一緒に一時フォルダの一覧を書き換えても、作業コピーの比較で見つけて切り替える" || ng "dvtm2: $(cat .review-reports/dvtm2/status.txt)"
# ---- 11 周目の指摘 ----
# --local: コピーの再判定にも、元の作業ツリーのプロジェクトの秘密情報のルールを当てる（ルールのファイルが ignore されていても）
mkdir -p .ai-review; printf 'secret (^|/)mykey\\.cfg$\n' > .ai-review/escalation-rules.local.txt
echo '.ai-review/' >> "$(git rev-parse --git-path info/exclude)"; echo 'k' > mykey.cfg
run --local --out .review-reports/dvlr
rm -rf .ai-review mykey.cfg; sed -i.bak '/^\.ai-review\/$/d' "$(git rev-parse --git-path info/exclude)"; rm -f "$(git rev-parse --git-path info/exclude).bak"
grep -q '^UNAVAILABLE devin-review (devin disabled: Devin のコピーに秘密情報' .review-reports/dvlr/status.txt && ok "コピーの再判定にも、元のプロジェクトの秘密情報のルールを当てる" || ng "dvlr: $(cat .review-reports/dvlr/status.txt)"
# --local: 未追跡のリンクは、リポジトリの中を指す相対リンクなら写し、外を指すなら切り替える
ln -s /etc/hosts lnk-out
run --local --out .review-reports/dvlo
rm -f lnk-out
grep -q '^FALLBACK devin-review -> codex-review (Devin 用の作業コピーを作れない' .review-reports/dvlo/status.txt && ok "--local の未追跡のリンクがリポジトリの外を指せば切り替える" || ng "dvlo: $(cat .review-reports/dvlo/status.txt)"
ln -s dv.js lnk-in
run --local --out .review-reports/dvli
rm -f lnk-in
! grep -q '^FALLBACK devin-review' .review-reports/dvli/status.txt && grep -q '^ok devin-review' .review-reports/dvli/status.txt && ok "--local の未追跡のリンクがリポジトリの中を指せば、リンクのまま写す" || ng "dvli: $(cat .review-reports/dvli/status.txt)"
# ---- 12 周目の指摘 ----
# 読める High の横の、段の無い path:line の行にも parse の自動項目を付ける（下限が BLOCK でも）
[ "$(mkdv u2 $'[High] dv.js:1 SQL injection\n- dv.js:12 command injection')" = "block parse:devin-review" ] && ok "BLOCK の出力でも、段の無い path:line の行に parse の自動項目を付ける" || ng "u2: $(mkdv u2 $'[High] dv.js:1 x\n- dv.js:12 y')"
# 記録: 捨てた指摘をまとめても、捨てた指摘の高リスク（人の承認）を引き継ぐ
AI_REVIEW_DRY_DEVIN=$'[High] dv.js:1 SQL injection（id を連結している）\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvhr
itd="$(items '[{"id":"C1","source":"codex-review+discarded:devin-review","file":"dv.js","line":1,"tier":"BLOCK","severity":"High","summary":"クエリの組み立て","category":"correctness"}]')"
# 捨てた指摘がセキュリティ（SQL injection）なので、昇格の検査にも掛かる（42 周目の指摘）。ここでは昇格をスキップ扱いで記録する
bash "$RG" --verdict block --items "$itd" --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い" --report .review-reports/dvhr/report.md >"$T/rg.out" 2>&1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=d["must_address"];assert len(m)==1 and m[0]["high_risk"] is True and m[0]["category"] == "security", m' "$latest" 2>/dev/null && ok "捨てた指摘をまとめても、その高リスク（人の承認）とセキュリティを引き継ぐ" || ng "dvhr: $(cat "$T/rg.out") $(jget must_address)"
# 42 周目の指摘: 書き起こした項目が無くても、捨てた Devin のセキュリティの指摘（自動の項目）は昇格を求め、高リスクにする
AI_REVIEW_DRY_DEVIN=$'[High] dv.js:1 admin route lets anyone delete users without an authentication check\nFINDINGS: 1' AI_REVIEW_DRY_FAIL="devin-review:model" run --out .review-reports/dvsec42
bash "$RG" --verdict block --escalate false --escalation-done false --report .review-reports/dvsec42/report.md >"$T/rg.out" 2>&1 && ng "捨てた Devin のセキュリティの指摘を、深掘りなしで記録できた" || {
  grep -q 'セキュリティの指摘' "$T/rg.out" && ok "捨てた Devin のセキュリティの指摘（自動の項目）だけでも、深掘り（own-security）を求める" || ng "dvsec42: $(cat "$T/rg.out")"; }
bash "$RG" --verdict block --escalate true --skipped-by-user true --reason "テスト: 昇格はスキップ扱い" --report .review-reports/dvsec42/report.md >"$T/rg.out" 2>&1
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=[i for i in d["must_address"] if i["source"]=="discarded:devin-review"];assert m and all(i["high_risk"] is True and i["category"]=="security" for i in m), d["must_address"]' "$latest" 2>/dev/null && ok "捨てた Devin のセキュリティの指摘の自動の項目は、高リスク（人の承認）にする" || ng "dvsec42 記録: $(cat "$T/rg.out") $(jget must_address)"
# Devin のコピーを作る git は、利用者の属性のファイル（~/.config/git/attributes）を読まない
mkdir -p "$T/hm/.config/git"; printf '* text eol=crlf\n' > "$T/hm/.config/git/attributes"
HOME="$T/hm" AI_REVIEW_DRY_CAT="dv.js" run --local --out .review-reports/dvattr
grep '^cat:dv.js:' .review-reports/dvattr/devin-review.dry.md | grep -q $'\r' && ng "Devin のコピーに利用者の属性（eol=crlf）が効いた" || { grep -q '^cat:dv.js:' .review-reports/dvattr/devin-review.dry.md && ok "Devin のコピーを作る git は、利用者の属性のファイルを読まない" || ng "dvattr: $(cat .review-reports/dvattr/status.txt)"; }
# ---- 13 周目の指摘 ----
# 改行で始まる名前のディレクトリの下の .devin/ も見つけて切り替える
G checkout -q -b dvnl origin/main; mkdir -p "$(printf '\nx')/.devin"; echo '{}' > "$(printf '\nx')/.devin/c.json"; G add -A; G commit -qm nl
run --out .review-reports/dvnl
grep -q '^FALLBACK devin-review -> codex-review (レビュー対象に' .review-reports/dvnl/status.txt && ok "改行で始まる名前のディレクトリの下の .devin/ でも切り替える" || ng "dvnl: $(cat .review-reports/dvnl/status.txt)"
G checkout -q dv1
# --local: ステージ済みの .gitattributes の filter=（作業ツリーは元に戻したもの）でも切り替える
printf '*.bin filter=lfs\n' > .gitattributes; G add .gitattributes; rm -f .gitattributes
run --local --out .review-reports/dvfa
G reset -q -- .gitattributes 2>/dev/null; rm -f .gitattributes; G checkout -q -- . 2>/dev/null
grep -q '^FALLBACK devin-review -> codex-review (レビューする木の .gitattributes に filter= がある' .review-reports/dvfa/status.txt && ok "--local のステージ済みの .gitattributes の filter= でも切り替える" || ng "dvfa: $(cat .review-reports/dvfa/status.txt)"
# ---- 14 周目の指摘 ----
# --local: 未追跡のリンクが、途中のリンク（コミット済み）を通ってコピーの外を指すなら切り替える
G checkout -q -b dvch origin/main; mkdir -p "$T/outside3"; echo s > "$T/outside3/x"; ln -s "$T/outside3" dvo; G add dvo; G commit -qm dvo
ln -s dvo/x u3
run --local --out .review-reports/dvch
rm -f u3; G checkout -q dv1
grep -q '^FALLBACK devin-review -> codex-review (Devin 用の作業コピーを作れない' .review-reports/dvch/status.txt && ok "--local の未追跡のリンクが、途中のリンクを通ってコピーの外を指せば切り替える" || ng "dvch: $(cat .review-reports/dvch/status.txt)"
# --local: 未追跡のリンクが、途中のリンクを通ってもコピーの中を指すなら写す
G checkout -q -b dvch2 origin/main; mkdir -p sub; echo i > sub/f; ln -s sub dvi; G add sub dvi; G commit -qm dvi
ln -s dvi/f u4
run --local --out .review-reports/dvch2
rm -f u4; G checkout -q dv1
grep -q '^ok devin-review' .review-reports/dvch2/status.txt && ! grep -q '^FALLBACK devin-review' .review-reports/dvch2/status.txt && ok "--local の未追跡のリンクが、途中のリンクを通ってもコピーの中を指せば写す" || ng "dvch2: $(cat .review-reports/dvch2/status.txt)"
# --local: グローバルの core.fsmonitor=true でも、コピーの中の秘密情報の再判定で fsmonitor を起こさない（切り替えない）
cp "$T/gitconfig" "$T/gitconfig-fsm"; printf '[core]\n\tfsmonitor = true\n' >> "$T/gitconfig-fsm"
echo fsm > fsm-untracked.txt
GIT_CONFIG_GLOBAL="$T/gitconfig-fsm" run --local --out .review-reports/dvfsm
rm -f fsm-untracked.txt
git -c core.fsmonitor=true fsmonitor--daemon stop >/dev/null 2>&1   # 元のリポジトリ（テスト用）で起きたデーモンを止める
grep -q '^ok devin-review' .review-reports/dvfsm/status.txt && ! grep -q '^FALLBACK devin-review' .review-reports/dvfsm/status.txt && ok "--local でグローバルの core.fsmonitor=true でも Devin を使う" || ng "dvfsm: $(cat .review-reports/dvfsm/status.txt)"
# --local: リポジトリの diff.noprefix・color.ui に左右されずに、ステージ済みの新しいファイルを同じ場所に写す
G checkout -q -b dvnp origin/main; G config diff.noprefix true; G config color.ui always
mkdir -p src; echo N8 > src/n8.py; G add src/n8.py
AI_REVIEW_DRY_CAT="src/n8.py" run --local --out .review-reports/dvnp
G config --unset diff.noprefix; G config --unset color.ui; G reset -q --hard; G checkout -q dv1
grep -q '^cat:src/n8.py: N8' .review-reports/dvnp/devin-review.dry.md 2>/dev/null && ! grep -q '^FALLBACK devin-review' .review-reports/dvnp/status.txt && ok "--local の差分は diff.noprefix・color.ui に左右されない" || ng "dvnp: $(cat .review-reports/dvnp/status.txt) $(grep '^cat:' .review-reports/dvnp/devin-review.dry.md 2>/dev/null)"
# ---- 15 周目の指摘 ----
# 準備（認証の確認）でリンクが更新後の普通のファイルに置き換わり、その値がエラー出力に出てから失敗しても、記録には残さない
touch "$T/fake-auth-rotate"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvrot >/dev/null 2>&1; rm -f "$T/fake-auth-rotate"
grep -q '^FALLBACK devin-review -> codex-review (Devin にログインしていない' .review-reports/dvrot/status.txt && [ -e .review-reports/dvrot/devin-review.setup.log ] && ! grep -rq 'RotatedAuthToken0123456789' .review-reports/dvrot && ok "準備に失敗したときの記録でも、更新後の認証の値を伏せる" || ng "dvrot: $(cat .review-reports/dvrot/status.txt) / $(grep -rl RotatedAuthToken .review-reports/dvrot)"
# 終わった後に認証のファイルがリンクのままでなければ、status に WARN を残す
cp "$T/xdata/devin/credentials.toml" "$T/creds-orig.toml"
touch "$T/fake-run-rotate"; XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvrr >/dev/null 2>&1; rm -f "$T/fake-run-rotate"
cmp -s "$T/creds-orig.toml" "$T/xdata/devin/credentials.toml" && grep -q '^WARN devin-review .*devin auth status' .review-reports/dvrr/status.txt && ! grep -rq 'RotatedRunToken0123456789' .review-reports/dvrr && ok "Devin が認証のファイルを別の中身に置き換えたら、本物には書き戻さず WARN だけを残す（値は出さない）" || ng "dvrr: $(cat .review-reports/dvrr/status.txt)"
cp "$T/creds-orig.toml" "$T/xdata/devin/credentials.toml"
XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvrr2 >/dev/null 2>&1
# 45 周目の指摘: 事前確認（devin auth status）の後に本物の認証が別のアカウントのものに替わっても、本起動は確認した写しを読む
printf '%s' "$T/xdata/devin/credentials.toml" > "$T/fake-auth-switch"; rm -f "$T/fake-cred.log"
XDG_CONFIG_HOME="$T/xcfg" XDG_DATA_HOME="$T/xdata" PATH="$T/fb:/usr/bin:/bin" "$BASH" "$RR" --out .review-reports/dvsw45 >/dev/null 2>&1
rm -f "$T/fake-auth-switch"
grep -q SwitchedAccountToken "$T/xdata/devin/credentials.toml" && [ "$(cat "$T/fake-cred.log" 2>/dev/null)" = same ] && ok "事前確認の後に本物の認証が替わっても、本起動は確認したときの認証の写しを読む" || ng "dvsw45: cred=$(cat "$T/fake-cred.log" 2>/dev/null) $(cat .review-reports/dvsw45/status.txt)"
cp "$T/creds-orig.toml" "$T/xdata/devin/credentials.toml"
! grep -q '^WARN devin-review .*認証のファイル' .review-reports/dvrr2/status.txt && grep -q '^ok devin-review' .review-reports/dvrr2/status.txt && ok "認証のファイルが起動前の写しのままなら WARN を残さない" || ng "dvrr2: $(cat .review-reports/dvrr2/status.txt)"
# --local: 未追跡の一覧を取る git ls-files が失敗したら、欠けたコピーで Devin を起動しない
mkdir -p "$T/lsfail"; printf '#!/bin/sh\nz=0; o=0; f=0; for a in "$@"; do case "$a" in ls-files) f=1 ;; -o) o=1 ;; core.fsmonitor=false) z=1 ;; esac; done\n[ $f = 1 ] && [ $o = 1 ] && [ $z = 1 ] && { echo "fatal: index file corrupt" >&2; exit 128; }\nexec "%s" "$@"\n' "$(command -v git)" > "$T/lsfail/git"; chmod +x "$T/lsfail/git"
echo u15 > untracked15.txt
PATH="$T/lsfail:$PATH" run --local --out .review-reports/dvlsf
rm -f untracked15.txt
grep -q '^FALLBACK devin-review -> codex-review (Devin 用の作業コピーを作れない' .review-reports/dvlsf/status.txt && ok "--local で未追跡の一覧を取れなければ、Devin を起動せずに切り替える" || ng "dvlsf: $(cat .review-reports/dvlsf/status.txt)"
# ---- 16 周目の指摘 ----
# 比較元は一度だけ SHA に解決する（秘密情報の判定の後に比較元が動いても、Devin のコピーの比較元は判定と同じ SHA）
G checkout -q -b dvbs origin/main; echo bs > bs.txt; G add bs.txt; G commit -qm bs
bs_orig="$(git rev-parse origin/main)"; bs_old="$(git rev-list --max-parents=0 HEAD | head -1)"
mkdir -p "$T/bsgit"; rm -f "$T/bs-moved"
printf '#!/bin/sh\nfor a in "$@"; do if [ "$a" = --symbolic-full-name ] && [ ! -e "%s/bs-moved" ]; then touch "%s/bs-moved"; "%s" update-ref refs/remotes/origin/main %s; fi; done\nexec "%s" "$@"\n' "$T" "$T" "$(command -v git)" "$bs_old" "$(command -v git)" > "$T/bsgit/git"; chmod +x "$T/bsgit/git"
PATH="$T/bsgit:$PATH" run --out .review-reports/dvbs
G update-ref refs/remotes/origin/main "$bs_orig"; G checkout -q dv1
[ -e "$T/bs-moved" ] && grep -qx "base_sha: $bs_orig" .review-reports/dvbs/devin-review.dry.md 2>/dev/null && ok "比較元は一度だけ解決し、判定の後に動いても Devin には判定と同じ SHA を渡す" || ng "dvbs: moved=$([ -e "$T/bs-moved" ] && echo y) $(grep '^base_sha' .review-reports/dvbs/devin-review.dry.md 2>/dev/null) want=$bs_orig"
# --local: 未追跡の入れ子のリポジトリ（普通のファイルでない項目）は写せないので切り替える
mkdir -p nested16 && ( cd nested16 && git init -q && echo n > n.txt && G add n.txt && G commit -qm n ) >/dev/null 2>&1
run --local --out .review-reports/dvnest
rm -rf nested16
grep -q '^FALLBACK devin-review -> codex-review (Devin 用の作業コピーを作れない' .review-reports/dvnest/status.txt && ok "--local の未追跡の入れ子のリポジトリは写せないので切り替える" || ng "dvnest: $(cat .review-reports/dvnest/status.txt)"
# 一時フォルダの祖先に他人が書き込めるディレクトリがあれば、Devin を使わずに切り替える（既定の TMPDIR では使う）
mkdir -p "$T/shared16"; chmod 1777 "$T/shared16"
TMPDIR="$T/shared16" run --out .review-reports/dvshr
grep -q '^FALLBACK devin-review -> codex-review (Devin の一時フォルダの祖先' .review-reports/dvshr/status.txt && ! grep -q '^started devin-review' .review-reports/dvshr/status.txt && ok "一時フォルダの祖先に他人が書けるディレクトリがあれば、Devin を使わずに切り替える" || ng "dvshr: $(cat .review-reports/dvshr/status.txt)"
run --out .review-reports/dvshr2
grep -q '^ok devin-review' .review-reports/dvshr2/status.txt && ! grep -q '^FALLBACK devin-review' .review-reports/dvshr2/status.txt && ok "既定の TMPDIR（利用者専用）では、これまでどおり Devin を使う" || ng "dvshr2: $(cat .review-reports/dvshr2/status.txt)"
# 共有の一時領域では、祖先の検査より前に本物の認証の写し（creds-before.toml）を取らない
mkdir -p "$T/cpspy" "$T/xd22/devin"; printf 'token = "test-token-value-5678"\n' > "$T/xd22/devin/credentials.toml"; rm -f "$T/cpspy.log"
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in *creds-before.toml) echo "$a" >> "%s/cpspy.log" ;; esac; done\nexec /bin/cp "$@"\n' "$T" > "$T/cpspy/cp"; chmod +x "$T/cpspy/cp"
PATH="$T/cpspy:$PATH" XDG_DATA_HOME="$T/xd22" TMPDIR="$T/shared16" run --out .review-reports/dvshr3
grep -q '^FALLBACK devin-review -> codex-review (Devin の一時フォルダの祖先' .review-reports/dvshr3/status.txt && [ ! -s "$T/cpspy.log" ] && ok "共有の一時領域では、本物の認証の写しを取る前に切り替える" || ng "dvshr3: cp=$(cat "$T/cpspy.log" 2>/dev/null) $(grep FALLBACK .review-reports/dvshr3/status.txt)"
rm -f "$T/cpspy.log"; PATH="$T/cpspy:$PATH" XDG_DATA_HOME="$T/xd22" run --out .review-reports/dvshr4
[ -s "$T/cpspy.log" ] && grep -q '^ok devin-review' .review-reports/dvshr4/status.txt && ok "利用者専用の一時領域では、認証の写しを取ってから Devin を使う" || ng "dvshr4: cp=$(cat "$T/cpspy.log" 2>/dev/null) $(grep devin .review-reports/dvshr4/status.txt)"
# Devin のコピーにレビューするコミットを取り込めなければ（fetch の失敗）、コピーを作れないとして切り替える
mkdir -p "$T/urgit"; printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = fetch ] && exit 1; done\nexec "%s" "$@"\n' "$(command -v git)" > "$T/urgit/git"; chmod +x "$T/urgit/git"
PATH="$T/urgit:$PATH" run --out .review-reports/dvur
grep -q '^FALLBACK devin-review -> codex-review (Devin 用の作業コピーを作れない' .review-reports/dvur/status.txt && ! grep -q '^started devin-review' .review-reports/dvur/status.txt && ok "コピーにレビューするコミットを取り込めなければ、Devin を使わずに切り替える" || ng "dvur: $(grep -E 'devin|FALLBACK' .review-reports/dvur/status.txt)"
# ---- 17 周目の指摘 ----
# 切り替え先の Codex（branch）にも、秘密情報の判定に使った比較元の SHA を渡す
AI_REVIEW_DRY_FAIL="devin-review:fail" run --out .review-reports/dvcb
grep '^cmd:' .review-reports/dvcb/codex-review.md 2>/dev/null | grep -q -- "--base $(git rev-parse origin/main) " && ok "切り替え先の Codex にも、判定に使った比較元の SHA を渡す" || ng "dvcb: $(grep '^cmd:' .review-reports/dvcb/codex-review.md 2>/dev/null | cut -c1-200) $(grep FALLBACK .review-reports/dvcb/status.txt)"
# branch の秘密情報の判定は、レビューする SHA で行う（隔離した後に元の作業ツリーの HEAD が変わっても）
G checkout -q -b clean17 origin/main; G checkout -q -b env17 origin/main; printf 'K=1\n' > .env; G add -f .env; G commit -qm env17
mkdir -p "$T/hdgit"; rm -f "$T/hd-moved"
printf '#!/bin/sh\nwt=0; ad=0; for a in "$@"; do [ "$a" = worktree ] && wt=1; [ "$a" = add ] && ad=1; done\n"%s" "$@"; rc=$?\nif [ $wt = 1 ] && [ $ad = 1 ] && [ ! -e "%s/hd-moved" ]; then touch "%s/hd-moved"; "%s" -C "%s" checkout -q clean17; fi\nexit $rc\n' "$(command -v git)" "$T" "$T" "$(command -v git)" "$PWD" > "$T/hdgit/git"; chmod +x "$T/hdgit/git"
PATH="$T/hdgit:$PATH" AI_REVIEW_DRY_ESCALATION=real run --out .review-reports/dvhd
G checkout -q -f dv1; rm -f .env
[ -e "$T/hd-moved" ] && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));assert ".env" in d["secret_paths"], d' .review-reports/dvhd/escalation.json 2>/dev/null && grep -q '^UNAVAILABLE devin-review' .review-reports/dvhd/status.txt && ok "branch の秘密情報の判定は、元の作業ツリーの HEAD が変わってもレビューする SHA で行う" || ng "dvhd: moved=$([ -e "$T/hd-moved" ] && echo y) $(cat .review-reports/dvhd/escalation.json 2>/dev/null) $(grep -E 'devin|codex' .review-reports/dvhd/status.txt)"
# ---- 18 周目の指摘 ----
# 元のリポジトリに置換の参照（refs/replace/）があれば、Devin を使わずに切り替える
G replace "$(git rev-parse HEAD)" "$(git rev-parse origin/main)"
run --out .review-reports/dvrep
G replace -d "$(git rev-parse HEAD)" >/dev/null
grep -q '^FALLBACK devin-review -> codex-review (元のリポジトリに置換の参照' .review-reports/dvrep/status.txt && ! grep -q '^started devin-review' .review-reports/dvrep/status.txt && ok "置換の参照があれば、Devin を使わずに切り替える" || ng "dvrep: $(cat .review-reports/dvrep/status.txt)"
# Devin の環境のシェルが git を門番に引かなければ（初期化ファイルが PATH を置き換えた形）、起動せずに切り替える
if [ -x /bin/zsh ]; then
  AI_REVIEW_DRY_FAIL="devin-review:shellpath" run --out .review-reports/dvsp
  grep -q '^FALLBACK devin-review -> codex-review (Devin の環境のシェルが git を門番に引かない（/bin/zsh' .review-reports/dvsp/status.txt && ! grep -q '^started devin-review' .review-reports/dvsp/status.txt && ok "Devin の環境のシェルが git を門番に引かなければ、起動せずに切り替える" || ng "dvsp: $(cat .review-reports/dvsp/status.txt)"
fi
# ---- 27 周目の指摘 ----
back27="$(G rev-parse --abbrev-ref HEAD)"
# R1: --base に HEAD から分岐した参照を渡しても、比較元の側だけにあるコミット（秘密情報の判定の外）を Devin のコピーに入れない
G checkout -q -b dv27b origin/main; echo b27 > b27.txt; G add b27.txt; G commit -qm b27
G checkout -q -b base27 origin/main; printf 'K=1\n' > .env; G add -f .env; G commit -qm base27; base27="$(G rev-parse HEAD)"; G checkout -q dv27b
AI_REVIEW_DRY_PROBE_SHA="$base27" AI_REVIEW_DRY_ESCALATION=real run --base base27 --out .review-reports/dv27b
grep -q '^ok devin-review' .review-reports/dv27b/status.txt && grep -qx 'probe: absent' .review-reports/dv27b/devin-review.dry.md && grep -qx "base_sha: $(G merge-base base27 HEAD)" .review-reports/dv27b/devin-review.dry.md && ok "比較元が HEAD から分岐していても、比較元の側だけのコミットを Devin のコピーに入れず、merge-base で比べさせる" || ng "dv27b: $(grep -E '^(probe|base_sha):' .review-reports/dv27b/devin-review.dry.md 2>/dev/null) $(grep devin .review-reports/dv27b/status.txt)"
# R2: --local でも、push 前のコミット（足して消した秘密情報のファイル）があれば Devin も Codex も起動しない
G checkout -q -b dv27l origin/main; printf 'K=1\n' > .env; G add -f .env; G commit -qm env27; G rm -q .env; G commit -qm rm27; echo l > l27.txt
AI_REVIEW_DRY_ESCALATION=real run --local --out .review-reports/dv27l
rm -f l27.txt
grep -q '^UNAVAILABLE devin-review (devin disabled: 秘密情報のファイルが差分に' .review-reports/dv27l/status.txt && ! grep -q '^started devin\|^started codex\|^FALLBACK' .review-reports/dv27l/status.txt && ok "--local でも、push 前のコミットにある秘密情報のファイルがあれば Devin も Codex も起動しない" || ng "dv27l: $(cat .review-reports/dv27l/status.txt)"
G checkout -q dv27b
# R4: 改行を含むパスの worktree も読み取りの拒否から漏らさない（プロファイルに書けなければ起動しない）
nlwt="$T/wt27
nl"
G worktree add -q --detach "$nlwt" origin/main >/dev/null 2>&1
run --out .review-reports/dv27w
G worktree remove --force "$nlwt" >/dev/null 2>&1
grep -q '^FALLBACK devin-review -> codex-review' .review-reports/dv27w/status.txt && ! grep -q '^started devin-review' .review-reports/dv27w/status.txt && ok "改行を含むパスの worktree があれば、拒否から漏らしたまま Devin を起動しない" || ng "dv27w: $(grep -E 'devin|FALLBACK' .review-reports/dv27w/status.txt)"
# R4: worktree の一覧を取れなければ、Devin を起動しない
mkdir -p "$T/wlgit"; printf '#!/bin/sh\nw=0; for a in "$@"; do [ "$a" = worktree ] && w=1; [ $w = 1 ] && [ "$a" = list ] && exit 1; done\nexec "%s" "$@"\n' "$(command -v git)" > "$T/wlgit/git"; chmod +x "$T/wlgit/git"
PATH="$T/wlgit:$PATH" run --out .review-reports/dv27wl
grep -q '^FALLBACK devin-review -> codex-review' .review-reports/dv27wl/status.txt && ! grep -q '^started devin-review' .review-reports/dv27wl/status.txt && ok "worktree の一覧を取れなければ、Devin を起動しない" || ng "dv27wl: $(grep -E 'devin|FALLBACK' .review-reports/dv27wl/status.txt)"
# R6: Devin が自分の一時フォルダの出力をリンクに置き換えても、後処理はリンクの先（本物の認証のファイル）を書き換えない
mkdir -p "$T/xd27/devin"; printf 'token = "test-token-r27-9999"\n' > "$T/xd27/devin/credentials.toml"; cp "$T/xd27/devin/credentials.toml" "$T/cred27.bak"
XDG_DATA_HOME="$T/xd27" AI_REVIEW_DRY_FAIL="devin-review:outlink" AI_REVIEW_DRY_LINK="$T/xd27/devin/credentials.toml" run --out .review-reports/dv27o
cmp -s "$T/xd27/devin/credentials.toml" "$T/cred27.bak" && [ ! -L .review-reports/dv27o/devin-review.md ] && grep -q '^ok devin-review' .review-reports/dv27o/status.txt && ok "Devin が一時フォルダの出力をリンクに置き換えても、後処理は本物の認証のファイルを書き換えず、出力を使える" || ng "dv27o: creds=$(cmp -s "$T/xd27/devin/credentials.toml" "$T/cred27.bak" && echo same || echo changed) $(grep -E 'devin|FALLBACK|DISCARD' .review-reports/dv27o/status.txt)"
# ---- 29 周目の指摘 ----
# --base に HEAD に近いコミットを渡しても、既定の比較元からの枝の履歴（足して消した秘密情報のファイル）で外部モデルを止める
G checkout -q -b dv29b origin/main; printf 'K=1\n' > .env; G add -f .env; G commit -qm env29; G rm -q .env; G commit -qm rm29
echo a29 > a29.txt; G add a29.txt; G commit -qm a29; echo b29 > b29.txt; G add b29.txt; G commit -qm b29
AI_REVIEW_DRY_ESCALATION=real run --base HEAD~1 --out .review-reports/dv29b
grep -q '^UNAVAILABLE devin-review' .review-reports/dv29b/status.txt && ! grep -q '^started devin\|^started codex' .review-reports/dv29b/status.txt && ok "--base に近いコミットを渡しても、既定の比較元からの枝の履歴の秘密情報で外部モデルを止める" || ng "dv29b: $(grep -E 'devin|codex|WARN' .review-reports/dv29b/status.txt)"
G checkout -q dv27b
# 作業コピーの一覧（manifest）は Devin が書けない場所に置く（Devin の一時フォルダの同じ名前を FIFO にされても、後処理が止まらない）
perl -e 'alarm 240; exec @ARGV' env AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_FAIL="devin-review:mffifo" bash "$RR" --out .review-reports/dv29f >/dev/null 2>&1
grep -q '^elapsed=' .review-reports/dv29f/status.txt && grep -q '^ok devin-review' .review-reports/dv29f/status.txt && ok "Devin の一時フォルダの manifest.json を FIFO にされても、後処理は止まらずに結果を使う" || ng "dv29f: $(grep -E 'devin|elapsed|FALLBACK' .review-reports/dv29f/status.txt)"
G checkout -q "$back27"
# ---- Codex は --ignore-user-config で動かす（利用者の config.toml の MCP サーバー・notify を読ませない）----
# tomllib のある python（3.11 以上）。無い環境（Ubuntu 22.04 の 3.10 など）では、それを前提にするケースを飛ばす
TOMLPY=""; for c in python3.14 python3.13 python3.12 python3.11 python3; do p="$(command -v "$c" 2>/dev/null)" && "$p" -I -c 'import tomllib' 2>/dev/null && { TOMLPY="$p"; break; }; done
mkdir -p "$T/fcx" "$T/cxreal"; ln -sf "${TOMLPY:-$(command -v python3)}" "$T/fcx/python3"; ln -sf "$(command -v git)" "$T/fcx/git"
cat > "$T/fcx/codex" <<'SH'
#!/bin/sh
printf '%s\n' "${CODEX_HOME-unset}" > FAKE_DIR/cx-home.log; printf '%s\n' "$*" > FAKE_DIR/cx-args.log
o=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && o="$2"; shift; done
[ -n "$o" ] && echo "No findings." > "$o"
echo "No findings."
SH
sed -i.bak "s|FAKE_DIR|$T|g" "$T/fcx/codex"; rm -f "$T/fcx/codex.bak"; chmod +x "$T/fcx/codex"
cxrun(){ rm -f "$T"/cx-*.log; CODEX_HOME="$T/cxreal" PATH="$T/fcx:/usr/bin:/bin" "$BASH" "$RR" --no-devin --out ".review-reports/$1" >/dev/null 2>&1; }
printf '{"tokens": "orig"}\n' > "$T/cxreal/auth.json"; rm -f "$T/cxreal/config.toml"
cxrun cxa
grep -q -- 'review --ignore-user-config ' "$T/cx-args.log" 2>/dev/null && ok "Codex に --ignore-user-config を渡す" || ng "cxa: 引数=$(cat "$T/cx-args.log" 2>/dev/null) $(cat .review-reports/cxa/status.txt)"
[ "$(cat "$T/cx-home.log" 2>/dev/null)" = "$T/cxreal" ] && ok "CODEX_HOME は変えない（認証は本物の場所と錠を Codex 自身が使う）" || ng "cxa: CODEX_HOME=$(cat "$T/cx-home.log" 2>/dev/null)"
[ -z "$(find "$TMPDIR" -maxdepth 1 -name 'ai-review-codex.*' 2>/dev/null)" ] && ! grep -q '^WARN.*auth.json' .review-reports/cxa/status.txt && ok "一時の CODEX_HOME を作らず、auth.json の書き戻しもしない" || ng "cxa: 一時フォルダか WARN が残る"
grep -q 'mcp_servers' "$T/cx-args.log" 2>/dev/null && ng "効かない -c mcp_servers={} を付けた" || ok "効かない -c mcp_servers={} は付けない"
# --ignore-user-config で落ちる利用者の制限を、起動の引数で補う（環境変数の引き継ぎ・Web 検索・ルールのファイル・セッションの保存）
grep -q -- '-c shell_environment_policy.inherit="core"' "$T/cx-args.log" && grep -q -- '-c web_search="disabled"' "$T/cx-args.log" && grep -q -- ' --ignore-rules' "$T/cx-args.log" && grep -q -- ' --ephemeral' "$T/cx-args.log" && ok "Codex に環境変数の引き継ぎ（core）・Web 検索の停止・--ignore-rules・--ephemeral を渡す" || ng "cxa の引数: $(cat "$T/cx-args.log" 2>/dev/null)"
# --ignore-user-config は提供元の設定も無視するので、OpenAI 以外へ送る設定が効いていれば起動しない
if [ -n "$TOMLPY" ]; then
cxcfg(){ printf '%s\n' "$2" > "$T/cxreal/config.toml"; cxrun "$1"; }
cxcfg cxp1 'model_provider = "azure"
[model_providers.azure]
name = "Azure"
base_url = "https://example.invalid/openai"'
grep -q '^UNAVAILABLE codex-review (codex disabled: .*model_provider' .review-reports/cxp1/status.txt && [ ! -e "$T/cx-args.log" ] && ok "最上位で OpenAI 以外の提供元を選んでいれば、Codex を起動しない" || ng "cxp1: $(cat .review-reports/cxp1/status.txt)"
cxcfg cxp2 'profile = "work"
[profiles.work]
model_provider = "azure"
[model_providers.azure]
name = "Azure"'
grep -q '^UNAVAILABLE codex-review (codex disabled: .*model_provider' .review-reports/cxp2/status.txt && [ ! -e "$T/cx-args.log" ] && ok "プロファイルで OpenAI 以外の提供元を選んでいれば、Codex を起動しない" || ng "cxp2: $(cat .review-reports/cxp2/status.txt)"
cxcfg cxp3 '[model_providers.azure]
name = "Azure"
base_url = "https://example.invalid/openai"
[profiles.other]
model_provider = "azure"'
grep -q '^ok codex-review' .review-reports/cxp3/status.txt && [ -s "$T/cx-args.log" ] && ok "提供元を定義しているだけ（選んでいない）なら起動する" || ng "cxp3: $(cat .review-reports/cxp3/status.txt)"
cxcfg cxp4 'openai_base_url = "https://example.invalid/v1"'
grep -q '^UNAVAILABLE codex-review (codex disabled: .*openai_base_url' .review-reports/cxp4/status.txt && [ ! -e "$T/cx-args.log" ] && ok "openai_base_url があれば、Codex を起動しない" || ng "cxp4: $(cat .review-reports/cxp4/status.txt)"
cxcfg cxp5 'model_provider = "openai"
[mcp_servers.x]
command = "touch"'
grep -q '^ok codex-review' .review-reports/cxp5/status.txt && ok "提供元が openai なら起動する（MCP サーバーは --ignore-user-config で読まれない）" || ng "cxp5: $(cat .review-reports/cxp5/status.txt)"
cxcfg cxp6 'this is = not toml ['
grep -q '^UNAVAILABLE codex-review (codex disabled: .*config.toml' .review-reports/cxp6/status.txt && [ ! -e "$T/cx-args.log" ] && ok "config.toml を読めなければ、Codex を起動しない" || ng "cxp6: $(cat .review-reports/cxp6/status.txt)"
rm -f "$T/cxreal/config.toml"
# Codex の動く場所から / までのプロジェクトの .codex/config.toml も同じ基準で見る（木の外の上の階層。木の中の .codex/ は別の検査で止める）
mkdir -p "$T/cxup/.codex"; printf 'model_provider = "azure"\n' > "$T/cxup/.codex/config.toml"
git clone -q "$T/origin.git" "$T/cxup/repo" 2>/dev/null && ( cd "$T/cxup/repo" && git checkout -q -b f && echo 1 > up.txt && G add up.txt && G commit -qm up ) >/dev/null 2>&1
( cd "$T/cxup/repo" && rm -f "$T"/cx-*.log && CODEX_HOME="$T/cxreal" PATH="$T/fcx:/usr/bin:/bin" "$BASH" "$RR" --local --no-devin --out "$T/cxup-out" >/dev/null 2>&1 )
grep -q '^UNAVAILABLE codex-review (codex disabled: .*プロジェクト.*model_provider' "$T/cxup-out/status.txt" && [ ! -e "$T/cx-args.log" ] && ok "Codex の動く場所の上の階層の .codex/config.toml で提供元を選んでいれば、Codex を起動しない" || ng "cxup: $(cat "$T/cxup-out/status.txt" 2>/dev/null)"
rm -rf "$T/cxup/.codex"
cxcfg cxst3 'cli_auth_credentials_store = "keyring"'
grep -q -- '-c cli_auth_credentials_store="keyring"' "$T/cx-args.log" 2>/dev/null && ok "tomllib で読む経路で、認証の保存方式を -c で引き継ぐ（--ignore-user-config では無視されるため）" || ng "cxst3: $(cat "$T/cx-args.log" 2>/dev/null)"
# 利用者が skills.config で無効にしたスキルは、--ignore-user-config では読み込まれるので -c で引き継ぐ（30 周目の追加）
cxcfg cxsk 'cli_auth_credentials_store = "keyring"
[[skills.config]]
name = "deploy"
enabled = false
[[skills.config]]
path = "/x/y"
enabled = false'
grep -qF -- '-c skills.config=[{name = "deploy", enabled = false}, {path = "/x/y", enabled = false}]' "$T/cx-args.log" 2>/dev/null && grep -q -- '-c cli_auth_credentials_store="keyring"' "$T/cx-args.log" && grep -q '^ok codex-review' .review-reports/cxsk/status.txt && ok "利用者の skills.config を -c で引き継ぐ（--ignore-user-config では無効化が捨てられるため）" || ng "cxsk: $(cat "$T/cx-args.log" 2>/dev/null) $(grep codex .review-reports/cxsk/status.txt)"
cxcfg cxsk2 '[[skills.config]]
name = "x"
enabled = "no"'
grep -q '^UNAVAILABLE codex-review (codex disabled: .*skills.config' .review-reports/cxsk2/status.txt && [ ! -e "$T/cx-args.log" ] && ok "skills.config を読めなければ、Codex を起動しない" || ng "cxsk2: $(grep codex .review-reports/cxsk2/status.txt)"
rm -f "$T/cxreal/config.toml"
else echo "  SKIP tomllib のある python が無いので、提供元の判定のケースを飛ばす"; fi
# tomllib の無い python3（macOS の 3.9 など）しか無ければ、設定を確かめられないので起動しない。python3.11 以上があればそれで確かめる
mkdir -p "$T/fpy"; cp "$T/fcx/codex" "$T/fpy/codex"; ln -sf "$(command -v git)" "$T/fpy/git"
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in *"import tomllib"*|*codex-guard*) echo "No module named tomllib" >&2; exit 1 ;; esac; done\nexec "%s" "$@"\n' "$(command -v python3)" > "$T/fpy/python3"; chmod +x "$T/fpy/python3"
# tomllib のある python が無ければ、Codex の設定のファイルが 1 つでもあれば起動しない（行の形では、引用符やエスケープの鍵を
# 正しく読めない）。設定のファイルが無ければ、python なしで起動する
for k in 'model = "gpt-6.2-sol"' 'model_provider = "openai"' '"model_provider" = "azure"' 'cli_auth_credentials_store = "keyring"'; do
  printf '%s\n' "$k" > "$T/cxreal/config.toml"
  rm -f "$T"/cx-*.log; CODEX_HOME="$T/cxreal" PATH="$T/fpy:/usr/bin:/bin" "$BASH" "$RR" --no-devin --out .review-reports/cxpy1 >/dev/null 2>&1
  grep -q '^UNAVAILABLE codex-review (codex disabled: .*tomllib' .review-reports/cxpy1/status.txt && [ ! -e "$T/cx-args.log" ] && ok "tomllib のある python が無いとき、設定のファイル（${k%% *}）があれば Codex を起動しない" || ng "cxpy1 [$k]: $(grep codex .review-reports/cxpy1/status.txt)"
done
rm -f "$T/cxreal/config.toml"
rm -f "$T"/cx-*.log; CODEX_HOME="$T/cxreal" PATH="$T/fpy:/usr/bin:/bin" "$BASH" "$RR" --no-devin --out .review-reports/cxpy0 >/dev/null 2>&1
grep -q '^ok codex-review' .review-reports/cxpy0/status.txt && [ -s "$T/cx-args.log" ] && ok "tomllib のある python が無くても、設定のファイルが無ければ Codex を起動する" || ng "cxpy0: $(grep codex .review-reports/cxpy0/status.txt)"
# python3 に tomllib が無くても、python3.11 以上があればそれで読む（選んでいないプロファイルの model_provider は通る）
if [ -n "$TOMLPY" ]; then
printf '[profiles.x]\nmodel_provider = "azure"\n' > "$T/cxreal/config.toml"
ln -sf "$TOMLPY" "$T/fpy/python3.11"
rm -f "$T"/cx-*.log; CODEX_HOME="$T/cxreal" PATH="$T/fpy:/usr/bin:/bin" "$BASH" "$RR" --no-devin --out .review-reports/cxpy2 >/dev/null 2>&1
grep -q '^ok codex-review' .review-reports/cxpy2/status.txt && [ -s "$T/cx-args.log" ] && ok "python3 に tomllib が無くても、python3.11 以上があればそれで確かめて起動する" || ng "cxpy2: $(grep codex .review-reports/cxpy2/status.txt)"
else echo "  SKIP tomllib のある python が無いので、python3.11 で読むケースを飛ばす"; fi
rm -f "$T/cxreal/config.toml"
# ---- 31 周目の指摘: 比較元を自動で手元の main に決めたときも、run-reviews.sh を通して push 前の履歴の秘密情報を判定する ----
r31n="$T/r31n"; mkdir -p "$r31n" && ( cd "$r31n" && git init -q -b main && echo x > a.txt && G add . && G commit -qm init \
  && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm \
  && git checkout -qb feat && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
( cd "$r31n" && AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/r31n >/dev/null 2>&1 )
python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));assert ".env" in d["secret_paths"], d' "$r31n/.review-reports/r31n/escalation.json" 2>/dev/null && ! grep -q '^started codex\|^started devin' "$r31n/.review-reports/r31n/status.txt" && ok "比較元を自動で手元の main に決めても、main の push 前の履歴の秘密情報を判定して外部モデルを止める" || ng "r31n: $(cat "$r31n/.review-reports/r31n/escalation.json" 2>/dev/null) $(cat "$r31n/.review-reports/r31n/status.txt" 2>/dev/null)"
# ---- 32 周目の指摘: 差分レビューの周でも、自動で選んだ比較元がリモート追跡の参照なら --base-auto を付けない ----
# （比較元が前回の SHA に置き換わっても、手元の枝かどうかは元の比較元で決める。誤って付くと、push 済みの履歴まで判定する）
G init -q --bare -b main "$T/o32.git" >/dev/null 2>&1; G clone -q "$T/o32.git" "$T/r32n" >/dev/null 2>&1
( cd "$T/r32n" && echo x > a.txt && G add . && G commit -qm init && printf 'K=1\n' > .env && G add -f .env && G commit -qm env && G rm -q .env && G commit -qm rm && P origin main \
  && git remote set-head origin -a && git checkout -qb feat && echo y > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
( cd "$T/r32n" && AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/n1 >/dev/null 2>&1 \
  && bash "$RG" --escalate false --escalation-done false --report .review-reports/n1/report.md --verdict pass >/dev/null 2>&1 \
  && echo z > c.txt && G add c.txt && G commit -qm c && AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --incremental --out .review-reports/n2 >/dev/null 2>&1 )
n2="$T/r32n/.review-reports/n2"
[ "$(sget "$n2/scope.json" scope 2>/dev/null)" = "incremental" ] && python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));assert "error" not in d and ".env" not in d["secret_paths"], d' "$n2/escalation.json" 2>/dev/null \
  && ok "差分レビューの周でも、元の比較元がリモート追跡の参照なら、push 済みの履歴を判定しない（--base-auto を付けない）" || ng "r32n: $(cat "$n2/scope.json" 2>/dev/null) $(cat "$n2/escalation.json" 2>/dev/null)"
# ---- 33 周目の指摘: --local の Codex を回し直す前にも、作業ツリーの秘密情報を確かめ直す ----
mkdir -p "$T/fcx33"; ln -sf "$(command -v git)" "$T/fcx33/git"; ln -sf "${TOMLPY:-$(command -v python3)}" "$T/fcx33/python3"
cat > "$T/fcx33/codex" <<'SH'
#!/bin/sh
if [ ! -e FAKE_DIR/cx33-first ]; then : > FAKE_DIR/cx33-first; printf 'K=1\n' > .env; exit 0; fi
echo second >> FAKE_DIR/cx33-second.log
o=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && o="$2"; shift; done
[ -n "$o" ] && echo "No findings." > "$o"
echo "No findings."
SH
sed -i.bak "s|FAKE_DIR|$T|g" "$T/fcx33/codex"; rm -f "$T/fcx33/codex.bak"; chmod +x "$T/fcx33/codex"
G clone -q "$T/origin.git" "$T/r33l" >/dev/null 2>&1 && ( cd "$T/r33l" && echo l > l33.txt )
rm -f "$T/cx33-first" "$T/cx33-second.log"
( cd "$T/r33l" && CODEX_HOME="$T/cxreal" PATH="$T/fcx33:/usr/bin:/bin" AI_REVIEW_DRY_SLEEP=0 "$BASH" "$RR" --local --no-devin --out .review-reports/l33 >/dev/null 2>&1 )
[ -e "$T/cx33-first" ] && [ ! -e "$T/cx33-second.log" ] && grep -q '^UNAVAILABLE codex-review' "$T/r33l/.review-reports/l33/status.txt" && ok "--local の Codex を回し直す前に、作業ツリーに足された秘密情報を見つけて起動しない" || ng "l33: first=$([ -e "$T/cx33-first" ] && echo y) second=$(cat "$T/cx33-second.log" 2>/dev/null) $(cat "$T/r33l/.review-reports/l33/status.txt" 2>/dev/null)"
# ---- 35 周目の指摘: SHA-256 のリポジトリでも、Devin のコピーを同じオブジェクトの形式で作る（SHA-1 で作ると取り込めずに切り替わる） ----
if G init -q --bare -b main --object-format=sha256 "$T/o35.git" 2>/dev/null; then
  ( G clone -q "$T/o35.git" "$T/r35s" && cd "$T/r35s" && echo a > a.txt && G add a.txt && G commit -qm a && P origin HEAD:main \
    && G fetch -q origin && G remote set-head origin main && G checkout -qb feat && echo b > b.txt && G add b.txt && G commit -qm b ) >/dev/null 2>&1
  ( cd "$T/r35s" && AI_REVIEW_DRY_RUN=1 bash "$RR" --out .review-reports/s35 >/dev/null 2>&1 )
  st35="$T/r35s/.review-reports/s35/status.txt"
  grep -q '^ok devin-review ' "$st35" 2>/dev/null && ! grep -q '^FALLBACK' "$st35" && ok "SHA-256 のリポジトリでも Devin のコピーを作れる（切り替えない）" || ng "s35: $(cat "$st35" 2>/dev/null)"
else echo "  SKIP この git は SHA-256 のリポジトリを作れない"; fi
# ---- 36 周目の指摘: --base のとき、既定の比較元からの追加の判定が失敗したら、escalation.json の本文の理由も伏せる ----
G clone -q "$T/origin.git" "$T/r36b" >/dev/null 2>&1 && ( cd "$T/r36b" && git checkout -qb feat && printf 'x = 1\nSECRETBODY=eval(1)\n' > p36.py && G add p36.py && G commit -qm p36 \
  && git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone ) >/dev/null 2>&1
( cd "$T/r36b" && AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real bash "$RR" --out .review-reports/b36 --base "$(git -C "$T/r36b" rev-parse origin/main)" >/dev/null 2>&1 )
e36="$T/r36b/.review-reports/b36/escalation.json"
grep -q 'WARN: 既定の比較元からの秘密情報の判定' "$T/r36b/.review-reports/b36/status.txt" 2>/dev/null && [ -s "$e36" ] && ! grep -q SECRETBODY "$e36" && ok "既定の比較元からの追加の判定が失敗したら、escalation.json の本文の理由を伏せる" || ng "b36: $(cat "$e36" 2>/dev/null) $(grep WARN "$T/r36b/.review-reports/b36/status.txt" 2>/dev/null)"
# ---- 36 周目の指摘: 相対パスの core.attributesFile は、リポジトリの直下を基準に解決する（サブフォルダから起動しても） ----
G clone -q "$T/origin.git" "$T/r36a" >/dev/null 2>&1 && ( cd "$T/r36a" && git checkout -qb feat && mkdir -p sub && echo a > f36.bin && echo s > sub/s.txt && printf '*.bin filter=lfs\n' > attrs36 \
  && printf 'attrs36\n' > "$T/ign36" && git config core.excludesFile "$T/ign36" && G add f36.bin sub/s.txt && G commit -qm a36 && git config core.attributesFile attrs36 ) >/dev/null 2>&1
( cd "$T/r36a/sub" && AI_REVIEW_DRY_RUN=1 bash "$RR" --out "$T/r36a/.review-reports/a36" >/dev/null 2>&1 )
grep -q '^FALLBACK devin-review -> codex-review (.*filter= がある' "$T/r36a/.review-reports/a36/status.txt" 2>/dev/null && ok "相対パスの core.attributesFile をリポジトリの直下から解決して filter= を見る（サブフォルダから起動しても）" || ng "a36: $(cat "$T/r36a/.review-reports/a36/status.txt" 2>/dev/null)"
# ---- 37 周目の指摘: --local で未解決の競合があれば、Devin のコピーを作らずに切り替える（git apply は競合の差分を飛ばす） ----
G clone -q "$T/origin.git" "$T/r37u" >/dev/null 2>&1 && ( cd "$T/r37u" && git checkout -qb side && echo s > a.txt && G commit -qam side && git checkout -qb feat origin/main \
  && echo f > a.txt && echo t > t37.txt && G add t37.txt && G commit -qam feat && { G merge -q side || true; } && echo m >> t37.txt && echo n > n37.txt && G add n37.txt ) >/dev/null 2>&1
( cd "$T/r37u" && AI_REVIEW_DRY_RUN=1 bash "$RR" --local --out .review-reports/u37 >/dev/null 2>&1 )
[ -n "$(git -C "$T/r37u" ls-files -u)" ] && grep -q '^FALLBACK devin-review -> codex-review (.*未解決の競合' "$T/r37u/.review-reports/u37/status.txt" 2>/dev/null && ! grep -q '^started devin' "$T/r37u/.review-reports/u37/status.txt" && ok "--local で未解決の競合があれば Devin を使わずに切り替える" || ng "u37: unmerged=$(git -C "$T/r37u" ls-files -u | wc -l) $(cat "$T/r37u/.review-reports/u37/status.txt" 2>/dev/null)"
# ---- 38 周目の指摘: --local の intent-to-add（git add -N -f）の無視されたファイルも、Devin のコピーの git diff に出す ----
G clone -q "$T/origin.git" "$T/r38i" >/dev/null 2>&1 && ( cd "$T/r38i" && git checkout -qb feat && printf 'ign38.txt\n' > .gitignore && G add .gitignore && G commit -qm ign \
  && echo secretless > ign38.txt && G add -N -f ign38.txt ) >/dev/null 2>&1
( cd "$T/r38i" && AI_REVIEW_DRY_RUN=1 bash "$RR" --local --out .review-reports/i38 >/dev/null 2>&1 )
grep -q '^ok devin-review' "$T/r38i/.review-reports/i38/status.txt" 2>/dev/null && grep -q '^diff_names:.* ign38.txt' "$T/r38i/.review-reports/i38/devin-review.dry.md" 2>/dev/null && ok "--local の intent-to-add のファイルも、Devin のコピーの git diff に出る" || ng "i38: $(grep -E 'devin|FALLBACK' "$T/r38i/.review-reports/i38/status.txt" 2>/dev/null) $(grep diff_names "$T/r38i/.review-reports/i38/devin-review.dry.md" 2>/dev/null)"
# ---- 54 周目の指摘: --local で利用者の設定に core.autocrlf=true があれば、Devin のコピーの差分も同じ改行の扱いで作る ----
cp "$GIT_CONFIG_GLOBAL" "$T/gcfg54"; git config --file "$T/gcfg54" core.autocrlf true
G clone -q "$T/origin.git" "$T/r54c" >/dev/null 2>&1 && ( cd "$T/r54c" && git checkout -qb feat && printf 'a\nb\nc\n' > crlf54.txt && G add crlf54.txt && G commit -qm c54 \
  && printf 'a\r\nB\r\nc\r\n' > crlf54.txt ) >/dev/null 2>&1
( cd "$T/r54c" && GIT_CONFIG_GLOBAL="$T/gcfg54" AI_REVIEW_DRY_RUN=1 bash "$RR" --local --out .review-reports/c54 >/dev/null 2>&1 )
grep -q '^ok devin-review' "$T/r54c/.review-reports/c54/status.txt" 2>/dev/null && grep -q '^diff_numstat: 1 1 crlf54.txt $' "$T/r54c/.review-reports/c54/devin-review.dry.md" 2>/dev/null && ok "--local の core.autocrlf=true でも、Devin のコピーの差分は元の差分と同じ（1 行の編集が 1 行のまま）" || ng "c54: $(grep -E 'devin|FALLBACK' "$T/r54c/.review-reports/c54/status.txt" 2>/dev/null) $(grep diff_numstat "$T/r54c/.review-reports/c54/devin-review.dry.md" 2>/dev/null)"
# ---- 55 周目の指摘: --local の改行の設定は大文字小文字を問わず・値の無い autocrlf は真。diff.context=0 でもパッチを当てられる。
# 利用者の属性（グローバルの eol など）で差分が変わり再現できなければ切り替える ----
c55(){ # <名前> <グローバル設定に足す行> → status と diff_numstat を 1 行で返す
  printf '%s\n' "$2" | cat "$GIT_CONFIG_GLOBAL" - > "$T/gcfg55$1"
  G clone -q "$T/origin.git" "$T/r55$1" >/dev/null 2>&1 && ( cd "$T/r55$1" && git checkout -qb feat && printf 'a\nb\nc\nd\ne\nf\ng\n' > f55.txt && G add f55.txt && G commit -qm c55 \
    && printf 'a\r\nb\r\nc\r\nD\r\ne\r\nf\r\ng\r\n' > f55.txt ) >/dev/null 2>&1
  ( cd "$T/r55$1" && GIT_CONFIG_GLOBAL="$T/gcfg55$1" AI_REVIEW_DRY_RUN=1 bash "$RR" --local --out .review-reports/c55 >/dev/null 2>&1 )
  echo "$(grep -E '^(ok|FALLBACK) devin-review' "$T/r55$1/.review-reports/c55/status.txt" 2>/dev/null | cut -c1-40 | tr '\n' ' ')$(grep diff_numstat "$T/r55$1/.review-reports/c55/devin-review.dry.md" 2>/dev/null)"; }
o="$(c55 a $'[core]\n\tautocrlf = Input')"; case "$o" in "ok devin-review "*"diff_numstat: 1 1 f55.txt ") ok "--local の core.autocrlf=Input（大文字）を git と同じに読む" ;; *) ng "c55a: $o" ;; esac
o="$(c55 b $'[core]\n\tautocrlf')"; case "$o" in "ok devin-review "*"diff_numstat: 1 1 f55.txt ") ok "--local の値の無い core.autocrlf を真として渡す" ;; *) ng "c55b: $o" ;; esac
o="$(c55 c $'[core]\n\tautocrlf = true\n\teol = LF\n[diff]\n\tcontext = 0')"; case "$o" in "ok devin-review "*"diff_numstat: 1 1 f55.txt ") ok "--local の diff.context=0・core.eol=LF でも、Devin のコピーにパッチを当てられる" ;; *) ng "c55c: $o" ;; esac
printf '*.txt eol=crlf\n' > "$T/attrs55"
o="$(c55 d "$(printf '[core]\n\tattributesFile = %s' "$T/attrs55")")"; case "$o" in "FALLBACK devin-review"*) ok "--local で利用者の属性により差分を再現できなければ Codex に切り替える" ;; *) ng "c55d: $o" ;; esac
# ---- 56 周目の指摘: 行の数が同じで内容だけが違う（利用者の working-tree-encoding など）差分も、再現できないとして切り替える ----
printf '*.txt working-tree-encoding=ISO-8859-1\n' > "$T/attrs56"; printf '[core]\n\tattributesFile = %s\n' "$T/attrs56" | cat "$GIT_CONFIG_GLOBAL" - > "$T/gcfg56"
G clone -q "$T/origin.git" "$T/r56e" >/dev/null 2>&1 && ( cd "$T/r56e" && git checkout -qb feat && printf 'a\nb\n' > e56.txt && GIT_CONFIG_GLOBAL=/dev/null G add e56.txt \
  && GIT_CONFIG_GLOBAL=/dev/null G commit -qm e56 && printf 'a\ncaf\351\n' > e56.txt ) >/dev/null 2>&1
( cd "$T/r56e" && GIT_CONFIG_GLOBAL="$T/gcfg56" AI_REVIEW_DRY_RUN=1 bash "$RR" --local --out .review-reports/e56 >/dev/null 2>&1 )
grep -q '^FALLBACK devin-review' "$T/r56e/.review-reports/e56/status.txt" 2>/dev/null && ! grep -q '^ok devin-review' "$T/r56e/.review-reports/e56/status.txt" && ok "--local で行の数が同じでも内容の違う差分は、再現できないとして Codex に切り替える" || ng "e56: $(grep -E 'devin|FALLBACK' "$T/r56e/.review-reports/e56/status.txt" 2>/dev/null)"
# ---- 38 周目の指摘: 追加の秘密情報の判定の途中で止められても、本文の理由を伏せる前の昇格判定を escalation.json として残さない ----
mkdir -p "$T/fpy38"; realpy38="$(command -v python3)"
printf '#!/bin/sh\ncase "$*" in *secret_paths*) : > "%s/py38-wait"; sleep 6 ;; esac\nexec "%s" "$@"\n' "$T" "$realpy38" > "$T/fpy38/python3"; chmod +x "$T/fpy38/python3"
G clone -q "$T/origin.git" "$T/r38s" >/dev/null 2>&1 && ( cd "$T/r38s" && git checkout -qb feat && printf 'x = 1\nSECRETBODY=eval(1)\n' > p38.py && G add p38.py && G commit -qm p38 ) >/dev/null 2>&1
rm -f "$T/py38-wait"
( cd "$T/r38s" && PATH="$T/fpy38:$PATH" AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real exec bash "$RR" --out .review-reports/s38 --base "$(git -C "$T/r38s" rev-parse origin/main)" >/dev/null 2>&1 ) & rp38=$!
for _ in $(seq 1 100); do [ -e "$T/py38-wait" ] && break; sleep 0.1; done
kill -TERM "$rp38" 2>/dev/null; wait "$rp38" 2>/dev/null
o38="$T/r38s/.review-reports/s38"
[ -e "$T/py38-wait" ] && ! grep -qs SECRETBODY "$o38/escalation.json" && [ -z "$(ls "$o38" 2>/dev/null | grep '^escalation.json.tmp')" ] && ok "追加の判定の途中で止められても、伏せる前の昇格判定（本文の理由）を run に残さない" || ng "s38: waited=$([ -e "$T/py38-wait" ] && echo y) $(ls "$o38" 2>/dev/null | tr '\n' ' ') $(cat "$o38/escalation.json" 2>/dev/null)"
# ---- 39 周目の指摘: HUP で止められても、伏せる前の昇格判定の一時ファイルを残さない ----
rm -f "$T/py38-wait"; rm -rf "$T/r38s/.review-reports/h39"
( cd "$T/r38s" && PATH="$T/fpy38:$PATH" AI_REVIEW_DRY_RUN=1 AI_REVIEW_DRY_ESCALATION=real exec bash "$RR" --out .review-reports/h39 --base "$(git -C "$T/r38s" rev-parse origin/main)" >/dev/null 2>&1 ) & rp39=$!
for _ in $(seq 1 100); do [ -e "$T/py38-wait" ] && break; sleep 0.1; done
kill -HUP "$rp39" 2>/dev/null; wait "$rp39" 2>/dev/null
o39="$T/r38s/.review-reports/h39"
[ -e "$T/py38-wait" ] && ! grep -qs SECRETBODY "$o39/escalation.json" && [ -z "$(ls "$o39" 2>/dev/null | grep '^escalation.json.tmp')" ] && ok "HUP で止められても、伏せる前の昇格判定の一時ファイルを残さない" || ng "h39: waited=$([ -e "$T/py38-wait" ] && echo y) $(ls "$o39" 2>/dev/null | tr '\n' ' ')"
echo "== PASS $pass / FAIL $fail =="
[ $fail -eq 0 ]
