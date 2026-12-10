# ai-review — push 前に通す AI のレビューゲート

Claude Code のスキルです。`git push` の前に、2 つの AI（Claude と Devin。Devin を使えないときは Codex）に独立して差分をレビューさせ、**脆弱性とバグを見つけたら push を止めます**。

- Claude 側は、ベンチマークで作り込んだ自前のレビュー観点（プロンプト）を使います。もう一方は Devin CLI（Cognition の SWE-2.1）に、観点を足さない中立の指示を渡します。Devin を使えない・失敗したときは、Codex CLI の純正 review 機能に自動で切り替えます。
- 結論は `BLOCK`（直すまで止める）/ `MUST-ADDRESS`（1 件ずつ片づけるまで止める）/ `PASS` の 3 段です。
- 認証・決済・スキーマなど高リスクの差分では、セキュリティ専用の観点による深掘りが自動で加わります。
- git の pre-push フックが記録を確かめ、レビューを通していない push を止めます。ただし、`AI_REVIEW_BYPASS=1` や `git push --no-verify`、リポジトリ単位の `core.hooksPath` で迂回できます（`/ai-review` は後者を見つけると警告します）。

仕組みの全体像（図つき）は [`ai-review-v3-before-after.html`](ai-review-v3-before-after.html) にあります（ダウンロードしてブラウザで開いてください）。

## 仕組み（要約）

```
commit（何回でも）
  │  /ai-review
  ▼
HEAD の clean な worktree を作る ─ 未コミットの変更や作業中の書き換えを混ぜない
  │
  ├─ 昇格の判定（パス・危険な API の追加行・規模・秘密情報）
  │
  ├─ 並列・独立に ┬ own-review    … 自前の観点を claude -p に直接渡す（Claude Opus）
  │               └ devin-review  … Devin CLI に中立の指示（SWE-2.1 high）
  │                  └ 使えなければ codex review（Codex 純正 review、GPT-6.2 Sol）に自動で切り替え
  │               （高リスクなら own-security、--deep なら Fable・Devin xhigh も加えて 5 本）
  ▼
結論の下限（生の出力から機械的に決まる）と、指摘の和集合で結論を出す
  │  MUST-ADDRESS は 1 件ずつ「直す」か「理由を記録し、別のサブエージェントが検証」
  ▼
git push ─ pre-push フックが記録（git のディレクトリの中の ai-review/latest.json）を確かめる
```

- レビュアーは、ユーザーやレビュー対象の設定（CLAUDE.md、フック、`.claude/`・`.codex/`・`.devin/`、`AGENTS.md`）を読まない形で起動し、道具は読み取りと読み取り系の git だけに絞ります。レビュー対象のコードにレビュアーを乗っ取られないようにするためです。
- 自前観点（claude）の道具の許可・拒否と設定の隔離が効いているかは、`skills/ai-review/scripts/probe-permissions.sh` で実機で確かめられます。このスクリプトは Devin を起動せず、Codex も今の起動の引数（`--ignore-user-config` など）では起動しないので、Devin と Codex の隔離は確かめられません。Devin の隔離（sandbox-exec のプロファイル・門番の git・作業コピー）は、`test-units.sh` の sandbox-exec の実測と `test-gate.sh` のダミー実行で確かめています。

## 必要なもの

| もの | 用途 |
|---|---|
| Claude Code CLI（`claude`） | 自前観点のレビュアー。Opus 5.5 を使う |
| Devin CLI（`devin`） | 二重レビューのもう一方（SWE-2.1。Devin CLI では追加の費用なしで使える）。`devin auth login` でログインしておく。macOS の `sandbox-exec` で包んで動かすので、`sandbox-exec` の無い環境（Linux など）では Codex に切り替わる |
| Codex CLI（`codex`） | Devin を使えないときの切り替え先（GPT-6.2 Sol。0.171.0 以上）。Devin も Codex も使えないと Claude 側だけになり、毎回「未取得」の項目として記録に残る |
| python3（3.8 以上、標準ライブラリのみ。Codex の設定のファイルがあるなら 3.11 以上が必要） | 結論の判定と記録。Codex を起動する前に、利用者とプロジェクトの `config.toml` の送り先の設定を tomllib（3.11 以上）で確かめる。設定のファイルがあって tomllib のある python が無いと、Codex を起動しない |
| git、bash | ― |

macOS と Linux で動かしています。Windows は WSL で使ってください。

## 導入

### スクリプトで入れる（おすすめ）

```bash
git clone https://github.com/sinoda1114/ai-review.git
cd ai-review
./install.sh
```

clone する場所は `~/.claude/skills/` の外にしてください（`~/.claude/skills/ai-review` の中から `install.sh` を実行すると、何もせずに止まります。`--hook-only` のときを除く）。

`install.sh` は次の 3 つを行います。中身を読んでから実行してください。

1. 前提のコマンドを確かめる
2. スキルを `~/.claude/skills/ai-review` として入れる（このリポジトリへのシンボリックリンク。`--copy` でコピー）
3. pre-push フックをグローバルの `core.hooksPath`（無ければ `~/.git-hooks`）に置く。別の pre-push フックがあれば止まる（`--force` で退避して入れる）

置き場所（`core.hooksPath` のディレクトリ）は自分の持ち物、その親は / まで自分か root の持ち物であることを確かめます。他人が書き込めるときも、フックを差し替えられるので止まります。グループで書き込めるときも止まりますが、利用者ごとの専用グループ（Ubuntu などの既定）は除きます。専用とみなすのは、グループ名が利用者名と、gid が uid と同じで、`getent` で見てほかのメンバーも、そのグループを主に使う利用者もいないときです（macOS では除きません）。止まったときは `chmod go-w <ディレクトリ>` で直してください。例外として、root の持ち物でスティッキービット付きの場所（`/tmp` の形）は親として通しますが、その下に置くと、消えた後に他人に作り直されうるので注意を出します。本人の持ち物でも、他人が書き込めるスティッキービット付きの場所は止まります。以前の版で作った `~/.git-hooks` が共有のグループに書き込める（775）ときは、`chmod go-w ~/.git-hooks` で直してから実行してください。

### プラグインとして入れる

```
/plugin marketplace add sinoda1114/ai-review
/plugin install ai-review@ai-review
```

プラグインで入るのはスキルだけです。**pre-push フックは入らない**ので、止める仕組みが要るなら、このリポジトリを clone して `./install.sh --hook-only` を実行してください。フックだけを入れます。判定はプラグインのスキルが書いた記録で行い、clone の場所は、フックが案内する手順のパスにだけ使います。案内される手順のスクリプトは clone 側のものなので、clone はプラグインと同じ版に保ってください。

`--hook-only` を付けずに `install.sh` を実行すると、`~/.claude/skills/ai-review` にもスキルが入り、プラグインと合わせて 2 つ読み込まれます。プラグインを使うなら、どちらか一方にしてください。

## 使い方

```
/ai-review            # origin/HEAD から HEAD までのコミット済み差分をレビューする（push 前のゲート）
/ai-review --local    # 未コミットの変更をレビューする（途中の確認。ゲートにはならない）
/ai-review --deep     # 強化版。レビュアーを 5 本にする
/ai-review --full     # 差分レビューにせず、必ずブランチ全体を見る
```

- 大きいブランチ（既定で 20 ファイルか 1,000 行を超える）では、2 周目以降は前回レビューした時点からの差分だけを見て、項目が片づいたら最後に 1 回だけ全体を見ます。直すたびに全体を見直して周回が延びるのを防ぐためです（[`DESIGN-v3.md`](skills/ai-review/DESIGN-v3.md) §10）。

- 各リポジトリで初回だけ `git remote set-head origin -a` が必要です。
- 高リスクの項目を「直さない」と決めたときは、ユーザー自身が端末で `resolve-item.sh --id <ID> --approve-human` を実行して承認します（AI は代行しません）。
- どうしてもレビューせずに push するときだけ `AI_REVIEW_BYPASS=1 git push`。

## 測った結果

この形は、OWASP Benchmark から抽出した脆弱性のデータと、実際の fix コミットから作ったバグのデータで、方式を比べて決めました。設計に使っていない確認用のデータでの結果です。

| 項目 | 結果 |
|---|---|
| 脆弱性（OWASP Benchmark 110 件、確認用） | 自前観点 × Opus 5.5 で Score 1.000（見逃し 0・誤検知 0）。参考: Claude Code 公式 `/code-review` × Opus 5.5 は 0.855 |
| バグのある変更 46 件 | すべて検出（BLOCK 28・MUST-ADDRESS 18） |
| バグのない変更 21 件 | 止めすぎ 0（BLOCK した 4 件はどれも本物のバグだった） |
| 所要時間 | 通常 3.5〜7 分、深掘り込み 7〜15 分、`--deep` 7.5〜15 分（Codex で測った値。Devin の xhigh は high より時間がかかり、`--deep` はもっと延びうる。Devin が終わってから Codex に切り替えると、最悪で両方の上限の和になる。`--deep` の devin-deep なら 1,800 秒 + 900 秒） |
| Devin（SWE-2.1、中立の指示） | 実在のオープンソースの脆弱性 20 件で high が 2 回とも 19/20（誤検知 0）、max が 2 回とも 20/20。OWASP 110 件は high・max とも 2 回とも 1.000。`--deep` の xhigh は high・max と同点で、時間切れが max より少なかった。汎用のエージェントに中立の指示を渡したときの数字で、公式のレビュー機能の数字ではない（[`DESIGN-v3.md`](skills/ai-review/DESIGN-v3.md) の 2026-12-07 の追記） |

経緯と数字の詳細は [`docs/ai-review-deep-plan.md`](docs/ai-review-deep-plan.md) にあります。

## 限界

- **人の承認は技術的には強制できません**。承認の記録（git のディレクトリの中の `ai-review/latest.json`）は、作業中の AI も書けるファイルです。端末での ID の入力で誤って書く経路は塞いでいますが、迂回はできます。手順と記録で担保する前提です。
- **クラウド（claude.ai/code）では動きません**（Devin CLI・Codex CLI が無いため）。
- Devin 自身のファイルを読む道具は、設定の読み取りの拒否を無視します（拒否が効くのはシェルだけ）。Codex の read-only サンドボックスと同じく、レビュー対象の外のファイルを読みうる限界があります（Devin は下の `sandbox-exec` で本物の HOME の読み取りを断るので、読めるのは HOME の外のファイルと、自分の一時フォルダに置いた認証の写しなど）。Devin のシェルは git の読み取りだけに絞り（通信・書き込みのコマンドは断られる）、作業コピーは読み取り専用で渡し、起動の前後で中身を比べます。さらに Devin は macOS の `sandbox-exec` で包み、Devin 本体・bash・門番の git のほかはプログラムを起動させず、書き込みは Devin の一時フォルダに絞り、本物の HOME・元の作業ツリー・出力先の読み取りを断ります（作業コピーなど要るものだけを許し直す）。通信は手元のプロキシ（`egress-proxy.py`）のポートだけを許し、プロキシは実測した Cognition のホスト（`api.devin.ai`・`server.codeium.com`・`unleash.codeium.com`）の 443 番だけに中継します（DNS も許さない）。認証は一時フォルダに置いた写しを読ませ（本物の認証のファイルの読み取りは許さない）、その写しとプロキシへの通信は、devin 本体（署名の ID で見分ける）だけに許します。一時領域と元のリポジトリの git のディレクトリ・worktree の読み取りも断ります。それ以外の場所（`/etc` など）は読めます。読めるものを Cognition のサービスへ送ることは止められません。
- Devin のシェルは git の読み取りだけで、編集・書き込みの道具も拒んでいます（どちらも実機で確かめました）。そのうえで、Devin には専用の使い捨てのコピー（空のリポジトリに、レビューするコミットと比較元から辿れるオブジェクトだけを取り込んだもの）を読み取り専用で渡し、起動の前後で中身を比べます。
- Devin CLI には、プロジェクトの設定（`.devin/` など）を読ませないフラグがありません。作業コピーかその親に設定のディレクトリがあれば Devin を起動せず、Codex に切り替えます。
- **組織アカウントの Devin は自動で使いません**。組織が配る必須のプラグインはセッションの開始時に入るので、起動の前の `devin plugins list` の確認では見えません。そのフックは道具の拒否の外で動き、レビュー対象を受け取って、利用者の権限でコマンドを実行できます。そこで起動の前に `devin auth status` を読み、`Enterprise: no` で `Tier:` が `Devin Free`・`Devin Trial`・`Devin Pro` のときだけ Devin を使います。それ以外（`Devin Teams`・`Devin Enterprise`、欄が読めない）は Codex に切り替えます。個人アカウントには組織が配るプラグインが無いので、起きません。
- **コストは測っていません**。
- 本物だが急がない指摘を「後回し」にする片づけ方がまだ無く、直すか理由を検証させるかの 2 択です。
- 結論の判定は AI の出力の書式（`VERDICT:` 行や、Devin に決めた形（`[High] path:line 要約` の行と最後の `FINDINGS: <件数>`、指摘が無ければ `NO_FINDINGS` だけ）、Codex の `[P1]` など）に頼っています。Devin の出力が決めた形に合わなければ、段を推し量らずに MUST-ADDRESS 以上にします（PASS にしない）。

## このリポジトリの中身

| パス | 中身 |
|---|---|
| `skills/ai-review/` | スキル本体（`SKILL.md`・`DESIGN-v3.md`・プロンプト・スクリプト・フック） |
| `install.sh`、`.claude-plugin/` | 導入スクリプト、プラグインの定義 |
| `tests/` | 導入スクリプトのテスト（スキルのテストは `skills/ai-review/scripts/test-*.sh`） |
| `ai-review-v3-before-after.html` | v2 から v3 で変わったところ（図つき） |
| `docs/` | 設計と判断の記録（計画、ゲートの設計、部品の検証） |
| `work-summary/`、`history/` | 作業の記録と過去の版 |

## ライセンス

MIT
