#!/usr/bin/env bash
# /ai-review v3 MUST-ADDRESS の 1 件を処理した記録（C 案。DESIGN-v3.md §6）
#
# 使い方（リポジトリ内のどこからでも。書き先は作業ツリーごとの git のディレクトリの中の ai-review/latest.json）:
#   resolve-item.sh --list
#   resolve-item.sh --id <ID> --fixed --label real|noise|fp [--note "<何を直したか>"]
#       直した。commit して /ai-review を再実行するまで push は通らない（再実行で「再レビュー済み」として引き継ぐ）
#   resolve-item.sh --id <ID> --accepted --label real|noise|fp --reason "<直さない理由。コードで確かめられる形で>"
#       直さない。理由は検証待ちになる
#   resolve-item.sh --id <ID> --verifier upheld|rejected --note "<検証したサブエージェントの結論>"
#       作業の文脈を持たない別のサブエージェントが、理由がコードで成り立つかを確かめた結果。
#       rejected なら項目は open に戻る
#   resolve-item.sh --defer-rest --reason "<ユーザーの判断（その言葉）と理由>" --issue <Issue の URL | none:<理由>> [--early]
#       周回の上限（5 周）に達した記録で、ユーザーが「残りを deferred にして止める」と判断したときだけ。
#       MUST-ADDRESS の Medium・Low で、セキュリティでも高リスクでもない open の項目をまとめて deferred にする。
#       上限の前に止めるのは、ユーザーが明示したときだけ（--early）。AI が自分では判断しない（DESIGN-v3.md §11）
#   resolve-item.sh --id <ID> --approve-human --note "<承認の理由>"
#       高リスク（high_risk=true）の項目だけ。ユーザー自身が端末で実行し、確認のため ID を打ち込む
#       （端末が無いと記録しない。AI が自分で承認してはいけない）
#
# --label は fixed と accepted に必須（2026-12-10 から 2 週間の測定。label-log.py が記録先に 1 行足す）:
#   real = 本物（直す価値のある問題）、noise = 不毛（正しいが直す価値が無い）、fp = 誤検知（問題ではない）
#
# 理由・検証・承認は、レビューした HEAD（latest.json の head_sha）に対してだけ記録できる。
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
id=""; action=""; reason=""; verdict=""; note=""; label=""; list=0; issue=""; early=0
while [ $# -gt 0 ]; do
  case "$1" in
    --list) list=1; shift ;;
    --id) id="$2"; shift 2 ;;
    --fixed) action="fixed"; shift ;;
    --accepted) action="accepted"; shift ;;
    --reason) reason="$2"; shift 2 ;;
    --verifier) action="verifier"; verdict="$2"; shift 2 ;;
    --approve-human) action="approve"; shift ;;
    --defer-rest) action="defer"; id="-"; shift ;;
    --issue) issue="$2"; shift 2 ;;
    --early) early=1; shift ;;
    --note) note="$2"; shift 2 ;;
    --label) label="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 1 ;;
  esac
done
py="$(command -v python3 || true)"
[ -n "$py" ] || { echo "python3 が見つかりません" >&2; exit 1; }
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "not a git repository" >&2; exit 1; }
cd "$(git rev-parse --show-toplevel)" || exit 1
# レビュー対象のコミットに .review-reports が入っていると（シンボリックリンクや追跡済みのファイル）、
# 出力がリポジトリの外や意図しない場所に書かれる。レビュー対象を信頼しない前提なので、見つけたら止める
guard_reports_dir() {
  local top="$1"
  # 検査の中身は reports-guard.sh（索引に加えて、コミットのツリーも見る）
  . "$here/reports-guard.sh" || { echo "同梱の reports-guard.sh を読み込めません。.review-reports を確かめられないので止めます" >&2; exit 1; }   # 読めないまま検査を素通りしない
  if reports_untrusted "$top"; then
    reports_untrusted_message
    exit 1
  fi
}
guard_reports_dir "$(pwd)"
f="$(record_file)" || { echo "git のディレクトリを確かめられません" >&2; exit 1; }
[ -f "$f" ] || { echo "記録（${f}）がありません。先に /ai-review を実行してください" >&2; exit 1; }

if [ $list -eq 1 ]; then
  exec "$py" -I "$here/gate.py" resolve --latest "$f" --list
fi
[ -n "$id" ] && [ -n "$action" ] || { echo "--id と処理（--fixed / --accepted / --verifier / --approve-human）か --defer-rest が要ります" >&2; exit 1; }
if [ "$action" = "fixed" ] || [ "$action" = "accepted" ]; then
  case "$label" in
    real|noise|fp) ;;
    "") echo "--label が要ります（real = 本物 / noise = 不毛 / fp = 誤検知）" >&2; exit 1 ;;
    *) echo "--label は real / noise / fp のどれかです: $label" >&2; exit 1 ;;
  esac
fi
if [ "$action" != "fixed" ] && [ "$action" != "accepted" ] && [ -n "$label" ]; then
  echo "--label は --fixed / --accepted にだけ付けます" >&2; exit 1
fi
if [ "$action" = "verifier" ]; then
  case "$verdict" in upheld|rejected) ;; *) echo "--verifier は upheld か rejected" >&2; exit 1 ;; esac
fi

# 人の承認の端末（/dev/tty）での確認は gate.py resolve が行う（gate.py を直接呼んでも迂回できないように）
# 値は --x=値 の形で渡す（- で始まる理由・メモを argparse がオプションと取り違えないように）
set -- resolve --latest "$f" --head="$(git rev-parse HEAD)" --id="$id" --action="$action" --reason="$reason" --note="$note"
[ -n "$verdict" ] && set -- "$@" --verdict "$verdict"
[ "$action" = "defer" ] && set -- "$@" --issue="$issue"
[ $early -eq 1 ] && set -- "$@" --early
tmp="$(mktemp "$(dirname "$f")/latest.json.tmp.XXXXXX")" || exit 1
if ! "$py" -I "$here/gate.py" "$@" > "$tmp"; then
  rm -f "$tmp"; exit 1
fi
mv "$tmp" "$f" || { rm -f "$tmp"; echo "記録（${f}）を置き換えられませんでした。片づけは記録されていません" >&2; exit 1; }
if [ "$action" = "verifier" ] && [ "$verdict" = "rejected" ]; then
  # accepted に付けた印は、理由が退けられたので数えない（付け直すまで）
  "$py" -I "$here/label-log.py" append --latest="$f" --id="$id" --action=rejected --repo="$(pwd)" \
    || echo "警告: 退けられたことを測定の記録に書けませんでした。片づけは記録済みです" >&2
fi
if [ -n "$label" ]; then
  # 測定の記録。失敗しても片づけ自体は済んでいるので止めないが、抜けが分かるように大きく知らせる
  # 値は --x=値 の形で渡す（- で始まる ID を argparse がオプションと取り違えないように）
  "$py" -I "$here/label-log.py" append --latest="$f" --id="$id" --label="$label" --action="$action" --repo="$(pwd)" \
    || echo "警告: 印（${label}）を測定の記録に書けませんでした。片づけは記録済みです" >&2
fi
warn_old_hook   # 古い版のフックが入っていれば、ゲートが正しく働かないことと入れ直しを知らせ、古い場所の記録を消す
"$py" -I "$here/gate.py" resolve --latest "$f" --list
