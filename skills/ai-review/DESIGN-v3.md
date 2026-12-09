# /ai-review v3 設計メモ（2026-09-23 確定）

別に用意したベンチマーク（OWASP Benchmark から抽出した確認用データと、実際の fix コミットから作ったバグのデータ）での測定を受けて `/ai-review` を刷新した記録。本メモは「なぜこの設計か」の正本。SKILL.md は「どう動くか」のみ書く。v2 の記録は `DESIGN-v2.md`（作業ツリーの隔離 §12 など、v3 でもそのまま有効な決定を含む）。

計画と測定の経緯: このリポジトリの `docs/ai-review-deep-plan.md`（進捗記録以降）、観点の設計: `docs/ai-review-own-guide-design.md`。

---

## 1. 何を変えたか（v2 → v3）

| 枠 | v2 | v3 |
|---|---|---|
| Claude 側（毎回） | `/code-review`（ユーザー環境の ECC 版が組み込み版を上書き）× Opus 5.5 | 同梱の自前観点 `prompts/own-review.md`（v5）× Opus 5.5 / high。本文を `claude -p` に直接渡す |
| Codex 側（毎回） | 純正 `codex exec review` × gpt-6-sol / high | **変更なし** |
| 昇格 | 公式 `/security-review` × Opus 5.5 | 同梱の `prompts/own-security.md` × Opus 5.5 / high |
| 強化版 | なし | `--deep`: own-security（常に）＋ own-review × Fable 5.2 ＋ Codex × Astra を通常の 2 本と並列（計 5 本） |
| 結論 | pass / fix / block（fix は push 可） | BLOCK / MUST-ADDRESS / PASS。MUST-ADDRESS は 1 件ずつ片づけるまで push 不可（C 案） |
| 突合 | 片方だけの指摘は裁定せず検証し、不採用にもできた | 和集合。指摘を落とさず、直さないものは理由を記録して別のサブエージェントが検証する |
| 判定表の欠け | 検査なし | 機械で検査し 1 回だけ再実行。埋まらなければ「判定なし（要確認）」= MUST-ADDRESS |
| JEV | 昇格トリガー F（既定）と `--jev`（手動） | 外した（`/pr-triage` には残る） |
| ECC 依存 | `~/.claude/commands/code-review.md` が前提 | なし。`~/.claude/commands/` が無い環境でも同じ動き |
| `--local` | `/code-review` のため index に `git add -A` し、退避・復元していた | index に触れない（自前観点が未コミット・未追跡を自分で読む）。昇格も `--local` で動く |

## 2. ベンチの結果（確認用データ。v5 の設計に使っていないもの）

### 2.1 Claude 側: 自前観点 v5 を採用

| 確認用データ | v5 × Opus 5.5 | ECC 版 × Opus 5.5（v2 の現行） |
|---|---|---|
| 2 つ目の確認用 OWASP 110 件 | 1.000（FN0 FP0） | —（1 つ目の確認用で 0.927〜0.982） |
| バグのある変更 46 件 | 46 件すべて検出。BLOCK 28 / MUST-ADDRESS 18 / 素通り 0 | 45〜46 件を止める |
| バグのない変更 21 件 | BLOCK 4 件（4 件とも本物のバグ、止めすぎ 0）、MUST-ADDRESS 14、PASS 3 | BLOCK 10 件（止めすぎ 4） |
| 1 回のコスト・時間（バグのない 25 件） | 約 $0.53・81 秒 | 約 $0.96・79 秒 |

- 経緯: v1（誤検知 14）→ v2（0.982、止める力がやや弱い）→ v3（止めすぎ: バグのない 18 件中 15 件を BLOCK）→ v4（結論を 3 段にし深刻度基準を明文化）→ v5（付随的な指摘が「脆弱/Low」に流れる原因を分析用データで特定し 3 文を修正）。
- 採点の抜き取り: バグ 46 件から 6 件を人が判定し直し、6 件とも一致。
- v2・v3 の試作では毎回のように判定表の行が 1 件書き漏れた（v3 の 0.964 はこれ）。→ 機械検査と再実行（§5）。
- 観点には評価データ固有の知識（特定のヘルパーの戻り値、定数で分岐を固定する手口など）を書いていない（計画書の制約）。

### 2.2 Codex 側: 純正 review × GPT-6 Sol のまま

- 確認用 2 の OWASP 0.964、バグ 46 件で 41 件検出（P1 26 件）、92 秒/カテゴリ。
- GPT-5.6 Sol は同等の精度で約 2 倍遅い。Astra は P1 で止める力が弱い（19 件）。
- **自前観点を Codex に渡すと悪化する**（分析用で 0.964 → 0.800）。Codex には独自の指示を渡さない。

### 2.3 昇格: 公式 `/security-review` → own-security

- 確認用 2 の OWASP で own-security × Opus 5.5 は 1.000、公式は 0.727（確信度 8 未満を捨てる仕様で 15 件見逃し）。82 秒/カテゴリ（公式は 153 秒）。
- バグのない変更 46 件で人を止めたのは 4 件（うち 3 件は本物のバグ）。
- 未確認: 深掘りが v5 に上乗せする効果（今のデータでは v5 だけで満点）。運用で「深掘りだけが見つけた指摘」を数える（§7）。

## 3. レビュアーと固定モデル

| 名前 | 中身 | モデル / effort | 起動 |
|---|---|---|---|
| own-review | `prompts/own-review.md` | claude-opus-5-5 / high | 毎回 |
| codex-review | `codex exec review`（純正） | gpt-6.2-sol / high | 毎回 |
| own-security | `prompts/own-security.md` | claude-opus-5-5 / high | 昇格・`--security`・`--deep` |
| own-review-fable | `prompts/own-review.md` | claude-fable-5-2 / high | `--deep` |
| codex-astra | `codex exec review`（純正） | gpt-6.2-astra / high | `--deep` |

2026-12-07 から、毎回のもう 1 本は devin-review（Devin CLI × swe-2-1-high）、`--deep` の 2 人目は devin-deep（swe-2-1-xhigh）に替わり、上の codex-review・codex-astra は Devin を使えないときの自動の切り替え先になった（§10 の前の「追記 2026-12-07」）。

- モデルと effort は `run-reviews.sh` の定数。環境変数で上書きできない（固定が契約）。
- 自前観点はスラッシュコマンドとして入れず、`run-reviews.sh` が frontmatter を外し、「対象: $ARGUMENTS（…）」の行を具体的な対象（branch: `比較範囲: <base>...HEAD の差分`、local: `対象: 未コミットの変更（ステージ済み・未ステージ・未追跡）`）に置き換えて `claude -p` に渡す。置き換える行が無ければ起動しない（黙って `$ARGUMENTS` のまま渡さない）。実際に渡した本文は `<名前>.prompt.md` に残る。
- 道具: `--allowedTools "Read,Grep,Glob,読み取り系の git サブコマンド（diff / show / log / status / ls-files / rev-parse / blame / merge-base / cat-file）,Task,Agent,TodoWrite"`、`--disallowedTools "Write,Edit,NotebookEdit,WebFetch,WebSearch,Bash(git *--output*),Bash(git *--ext-diff*),Bash(git *--textconv*),Bash(git *--no-index*),Bash(git *--contents*)"`（git の書き込み・外部コマンドのオプションを拒む。`Bash(git:*)` は `git -c core.fsmonitor=…` で任意実行できたので使わない。2026-09-23 実測）、`--permission-mode dontAsk`。ユーザー設定の既定が `auto` なので、`dontAsk` を明示しないと許可リスト外の Bash が通りうる。
- 設定の隔離: `--setting-sources "" --safe-mode --strict-mcp-config`。ユーザーの `permissions.allow`（`Bash(bash *)` など）は dontAsk でも通って許可リストを迂回し、レビュー対象のコミットに入った `.claude/settings.json` のフックは開発者の権限で動く。どちらも従来の起動で実行されることを 2026-09-23 に実測し、隔離後は拒否されること・読み取り系の git は動くこと・CLAUDE.md とフックの注入が消えることを確かめた。v3 の初回ゲート（自分自身のレビュー）で own-review と own-security が見つけた。
- プロンプトは `-p` の直後に置く。`--allowedTools` などの可変長オプションの後ろに置くと、道具名として飲み込まれる。

### 3.1 `--deep` の中身と根拠

計画の決定（強化版 1 回 15 分・$15 程度まで）に沿って、確認用データの比較から次を選んだ。

- own-security を毎回: 深掘りの閾値の揺れは自前観点では問題にならない（確信度で捨てない設計）。v2 案の「公式 `/security-review` を 2 回実行して和集合」は、own-security への置き換えで不要になった。
- own-review × Fable 5.2: モデル起因の誤読（誤判定の約 1 割、計画 1-2）への対策として、同じ観点を別モデルで読む 2 人目の Claude。
- Codex × Astra: 2 人目の Codex。P1 で止める力は Sol より弱いが、見逃しを拾う側に和集合で足す。
- 推奨表示（強制ではない）: `--deep` を回していないとき、差分が escalation-rules の `max_files` / `max_added` を超えた、BLOCK 相当の指摘がある、昇格ルールの path（A）に当たる、のどれかで `gate.py summary` と `record-gate.sh` が推奨を出し、SKILL.md がレポートに書かせる。

## 4. 結論の 3 段と機械の下限

| 結論 | own-review / own-security（§4.4 の結論行） | Codex | その他 |
|---|---|---|---|
| BLOCK | 深刻度 High の「脆弱・不具合」がある | `[P1]`（`[P0]` も含める） | レビュー結果が 1 つも無い |
| MUST-ADDRESS | Medium・Low の「脆弱・不具合」、または「要確認」 | `[P2]` / `[P3]` | 判定表の欠け、結論行を読めない出力 |
| PASS | 強化提案と設計の指摘だけ、または指摘なし | 指摘なし | — |

- ゲートの結論 = 全レビュアーの段の最も重いもの（和集合）。
- `gate.py summary` が生出力から下限（floor）を機械で決め、`record-gate.sh` は `--verdict`・floor・項目の段の最も重いものを記録する。エージェントの突合で結論を軽くできない。
- さらに、段が MUST-ADDRESS 以上のレビュアーについて、そのレビュアーを `source` に含む同じ段以上の項目が無ければ記録を拒む。1 人分の指摘を書き起こしで丸ごと落とすのを防ぐ。
- 結論行が読めない出力を PASS 扱いにしない（黙って通さない）。MUST-ADDRESS の自動項目にし、生出力を読んで片づけさせる。

## 5. 判定表の完全性

- `run-reviews.sh` が `changed-files.txt`（削除とバイナリを除く変更ファイル。ルートからの相対）を作り、自前観点の出力の表の 1 列目と照合する（`gate.py table-check`。バッククォート・太字・`./`・`:行番号`・リンク形式を許す）。
- 欠けがあれば初回の出力を `attempt1.md` に残して 1 回だけ単独で再実行する。再実行が失敗・タイムアウト・空なら初回の出力に戻す（初回は完走しているので失敗扱いにしない）。
- それでも欠けたファイルは `<名前>.missing.txt` に残し、記録時に「判定なし（要確認）」の MUST-ADDRESS 項目（source `table-check:<名前>`）になる。
- 再実行は直列（1 本ずつ）。`--deep` で 3 本とも欠けると最悪 3 回分の時間が足される。書き漏れは 1 件程度で再実行でほぼ埋まる想定。

## 6. MUST-ADDRESS の片づけ（C 案）

2026-09-23 のヒアリングで決めた「ゲートの立ち位置」（`ai-review-own-guide-design.md`）をそのまま実装した。

- 役割: ローカルの第 1 ゲート。サブスクリプションの範囲で早く安く回し、手前で潰す。PR のレビュー Bot は第 2 ゲート。
- v5 はバグのない変更の約半分で MUST-ADDRESS を出す。止めて人を呼ぶのではなく、作業中の AI が 1 件ずつ片づける形で吸収する（ユーザーは品質重視でこれを許容）。
- 1 件ごとに次のどちらか（`resolve-item.sh`）:
  - **fixed**: 直して commit し、新しい HEAD で `/ai-review` を再実行する。record-gate が前回の fixed 項目を「再レビュー済み」（`prev-<id>`、`re_reviewed_sha`）として引き継ぐ。再実行で同じ問題が出れば新しい open の項目になる。fixed のまま再実行しなければ push は通らない（そのコードはまだ誰もレビューしていないため）。
  - **accepted**: 直さない理由をコードで確かめられる形で記録する。**作業の文脈を持たない別のサブエージェント**が、理由がコードで成り立つかを検証する（悲観的な指示で反証を探させる）。upheld で片づく。rejected なら open に戻る。
- 高リスク（ア案）は upheld に加えて**人の承認**が要る。高リスク = 昇格ルールの path（A 区分: 認証・課金・DB・権限など）に当たるファイルの指摘、または外部入力がコマンド・SQL・パス・LDAP・XPath・テンプレート・リダイレクト・デシリアライズに届く注入型の指摘。記録時に機械で `high_risk=true` を足し、エージェントの申告では下げられない（語で拾うので拾いすぎはありうるが、人に聞く回数が増える側に倒れるだけ）。
- 人の承認は `approved_by: "human"` と、ユーザーの発言をそのまま `approval_note` に残す。SKILL.md は「チャットで尋ね、明示の承認があったときだけ記録。自分で承認しない」と定める。スクリプトは承認の真偽を確かめられないので、ここは手順と記録（監査できる発言の原文）で担保する。
- 理由・検証・承認はレビューした HEAD（`head_sha`）に対してだけ記録できる。HEAD が動いたら再実行から。
- BLOCK は直すしかない（pre-push が必ず止める）。誤検知だと考えるなら人に判断を仰ぎ、明示された場合だけ `AI_REVIEW_BYPASS=1`。
- 強化提案は項目にしない（止めない）。安く直せるものは直し、それ以外はレポートに残す。

### 6.1 pre-push の判定

| 記録 | 判定 |
|---|---|
| verdict = block | 拒否 |
| verdict = must-address、項目がすべて「fixed かつ re_reviewed_sha = レビュー済み SHA」または「accepted かつ verifier = upheld かつ（高リスクでない または approved_by = human）」 | 通す |
| verdict = must-address、それ以外の項目が 1 件でもある／項目が空 | 拒否（未処理の項目と理由を出す） |
| verdict = pass | 通す |
| verdict がそれ以外（v2 の fix を含む） | 拒否（再実行を求める） |

既存の検査（head_sha と push 対象の照合、mode = branch、昇格の未実施、`AI_REVIEW_BYPASS`、`ai-review.skip`）は v2 のまま。項目の検査に python3 を使い、見つからなければ拒否する（黙って通さない）。

## 7. 運用で確かめること

- レポートの「出所」列（和集合で誰が見つけたか）を蓄積し、「1 人だけが拾った本物の指摘」「深掘りだけが見つけた指摘」「`--deep` の追加 3 本だけが見つけた指摘」を数える。深掘りの上乗せ効果と `--deep` の費用対効果はここで答える。
- MUST-ADDRESS の件数、accepted の検証が rejected になった率、人に承認を求めた回数（止まった回数と手間）。
- 成功の物差し: PR で Bot が見つける件数、ベンチのスコア、止まった回数と手間（計画書と同じ）。

## 8. 外したもの

| 外したもの | 理由 |
|---|---|
| ECC 版 `/code-review` | 自前観点 v5 が確認用データで同等以上（OWASP 1.000、止めすぎ 0 vs 4、コスト約半分）。ユーザー環境の上書きに依存する構成は再現性がない（2026-09-23、素の環境では組み込み版の値だった事実が発覚） |
| 公式 `/security-review` | own-security が確認用 2 で 1.000 vs 0.727、約半分の時間。確信度 8 未満を捨てる仕様がゲートの「見逃しの方が高くつく」と合わない |
| JEV（`--jev` の型付け、昇格トリガー F） | 型付けは「怪しい指摘の見分け」に効かないと測定済み（AUC 0.50）で既定オフだった。トリガー F は grep の見逃しを 1 件救ったが、v3 は注入型・高リスクの判定を記録時に機械で行い、深掘りの推奨も出すので、外部 API キー依存の経路を残す理由が薄い。公開版は Claude Code と Codex CLI だけで動かす（計画書の決定）。`/pr-triage` には残す |
| v2 の「片方だけの指摘を不採用にする」裁定 | 和集合＋C 案に置き換えた。不採用にする代わりに、理由を記録して文脈のない検証者に確かめさせる |
| `--local` の index 退避・復元 | 自前観点は未コミット・未追跡を自分で読み、Codex は `--uncommitted`。index に触れる理由が無くなった |
| v2 の結論 `fix`（Medium 以下は push 可） | MUST-ADDRESS に置き換え。直すか理由を記録するまで止める |

## 9. 検証

- `scripts/test-gate.sh`（ダミー実行とフィクスチャのみ。実モデルを呼ばない）: レビュアーの起動数とモデル、プロンプトの組み立て、`--deep` の 5 本、判定表の検査と 1 回の再実行、結論の読み取りと下限、`--deep` の推奨、記録の検証（下限への引き上げ、レビュアーごとの網羅、高リスクの自動付与）、pre-push の各判定（block / must-address の open・検証待ち・rejected・upheld・高リスクの承認なし・承認あり / fixed の再レビュー前後 / pass / 壊れた記録）、JEV・ECC への依存が残っていないこと。
- `scripts/test-isolation.sh`（v2 から継続。レビュアー名だけ v3 に更新）: 作業ツリーの隔離と SHA の照合。
- 未実施: 実モデルでの通し実行（テストはトークンを使わない方針）。導入後の最初の実行で、`--permission-mode dontAsk` と道具の制限の下で own-review が差分を読めること、Codex の出力の `[P1]`〜`[P3]` の形が想定どおりであることを確かめる。

- Codex がレビュー対象の `.codex/config.toml` を読む経路: 起動に `-c notify=[]` を付けて notify は打ち消した。MCP は、`-c mcp_servers={}` では利用者が設定したサーバーが消えなかった（2026-12-08、codex 0.171.0 の `mcp list` で 15 件のまま）ので、`codex exec review --ignore-user-config` で動かす形に替えた（下の 2026-12-08 の追記）。信頼済みリポジトリの worktree で `model_provider`（送信先の差し替え）が読まれるかは未確認（2026-09-24、6 周目の own-security の指摘）。
- 人の承認（`--approve-human`）は、端末（/dev/tty）で項目の ID を打ち込んだときだけ記録する（2026-09-24、7 周目の own-security の指摘）。AI の Bash には端末が無いので誤って書く経路は塞げるが、疑似端末（python の pty など）を作れば AI でも通せる。技術的な強制ではなく、手順と記録で担保する前提は変わらない。

## 追記 2026-10-03: Codex 側のモデルを gpt-6-sol → gpt-6.1-sol

| 項目 | 変更前 | 変更後 | 根拠（OWASP 110 件、純正 `codex exec review`、2026-09-30） |
|---|---|---|---|
| codex-review | gpt-6-sol | gpt-6.1-sol | 0.964 → 0.982。全方式共通の最難関 00007（envp 差し替えによる BASH_ENV 注入）を初めて正解し、見逃しは 00050 の 1 件のみ。所要は 1 カテゴリ約 90 秒で同程度 |

- Codex CLI 0.155.1 では gpt-6.1-sol が ChatGPT アカウントで拒否されるため、0.159.1 以上が必要。
- Codex CLI 0.159 から `codex exec review` の本文が stdout に出なくなったが、`run-reviews.sh` は `-o` で最終メッセージを受けているため影響なし。

## 追記 2026-11-22: Codex 側のモデルを GPT-6.2 に揃える

| 項目 | 変更前 | 変更後 | 根拠（OWASP 110 件、純正 `codex exec review`、各 2 回、2026-11-18） |
|---|---|---|---|
| codex-review | gpt-6.1-sol | gpt-6.2-sol | 2 回の平均 0.973（0.964 / 0.982）。実在のオープンソースの脆弱性 20 件は 2 回とも全件検出、誤検知 0 |
| codex-astra（`--deep`） | gpt-6-astra | gpt-6.2-astra | 2 回の平均 0.955（1.000 / 0.909）。実在の 20 件は 2 回とも全件検出、誤検知 0 |

- gpt-6.2-* は Codex CLI 0.169.0 以上が要る（それより前の版では `model_not_found`）。0.171.0 で `codex exec review` と `-o` が動くことを確かめた。
- Codex 側の 2 本は同じ世代に揃えて、同時に上げる。
- 版の事前確認はしない（別のプロセスの打ち切り・後始末が要るため）。落ちたときにエラー出力の末尾に `model_not_found` か `model is not supported` の語があれば、要る版と、版が新しい場合の原因（アカウントのモデルの権限）を `status.txt` に書き添える。出し方は版で違い、レビュー中のログにも同じ語が出うるので、原因とは断定しない。`codex update` は 0.159.1 にもあることを確かめた。

## 追記 2026-12-07: 毎回のもう 1 本を Devin CLI（SWE-2.1）に替え、Codex は自動の切り替え先にする

### なぜ替えるか

- Codex 側（`codex exec review` × gpt-6.2-sol / gpt-6.2-astra）は、レビュー 1 回ごとのトークンの消費が大きい。ChatGPT のプランを $20 のものに移すので、毎回 Codex を回し続けるのは難しくなる。
- Cognition の SWE-2.1 は、Devin CLI では追加の費用なしで使える。手元のベンチマークでの検出力も Codex 側と同等以上だった（下の表）。
- Codex は消さずに、Devin を使えないときの切り替え先として残す。二重のレビューが黙って 1 本に減らないようにするため。

### レビュアー

| 名前 | 中身 | モデル | いつ |
|---|---|---|---|
| devin-review | Devin CLI + 中立の指示 | swe-2-1-high | 毎回（codex-review の代わり） |
| devin-deep | Devin CLI + 中立の指示 | swe-2-1-xhigh | `--deep`（codex-astra の代わり） |
| codex-review | `codex exec review`（純正。今までどおり） | gpt-6.2-sol / high | devin-review を使えないとき |
| codex-astra | `codex exec review`（純正。今までどおり） | gpt-6.2-astra / high | devin-deep を使えないとき |

- モデル名は `run-reviews.sh` の定数 `DEVIN_MODEL` / `DEVIN_DEEP_MODEL` の 1 か所で決める。
- devin-deep のモデルは、手元のベンチマークの xhigh と max の比較で `swe-2-1-xhigh` に決めた（2026-12-07）。精度は high・xhigh・max の 3 つとも同点だった（実在のオープンソースの脆弱性 2 回・難しい 10 件・OWASP）。時間切れは xhigh が 5 回、max が 8 回、出力なしは xhigh が 0 件、max が 1 件で、かかる時間はほぼ同じだった。
- 上限の時間は、devin-review が `--timeout`（既定 900 秒）、devin-deep が `--deep-timeout`（既定 1800 秒）。xhigh・max は high より時間がかかり、測定で 30 分に届いたことがあるため。

### 指示（中立。出力の形だけを決める）

Devin にはレビュー専用の機能が無いので、固定の指示を渡す。観点は足さず、出力の形だけを決める（形を決めることはユーザーが了承した）。本文は手元のベンチマークで測ったものと同じで、1 文目だけを範囲に合わせる。実際に渡した本文は `<名前>.prompt.md` に残る。

- branch: `` Review the changes between <BASE> and HEAD in this repository (see `git diff <BASE>...HEAD`). ``（差分レビューでは、自前観点・Codex と同じ前回の SHA が `<BASE>` になる）
- local: `` Review the uncommitted changes in this repository (staged, unstaged and untracked; see `git status`, `git diff --cached` and `git diff`). ``
- 続き（共通）: `Report every problem you find in the change: for each one, give the file and line, a severity, and the reason. If you find no problems, say so. Do not modify any files.`
- 出力の形（共通）: `` Start each problem on its own line with exactly one of `[High]`, `[Medium]` or `[Low]`, followed by `path:line` and the reason. If you find no problems, write exactly `No problems found.` on its own line. ``

`gate.py` は、行頭（表の先頭のセル `|`・引用の `>`・箇条書き・番号・見出しの後ろを含む）の段を数える。形は `[High]`・`(High)`・`**High**`・`High:`・`Severity: High`（大文字小文字は問わない）。High は BLOCK 相当、Medium / Low は MUST-ADDRESS 相当。どれも無く `No problems found.` の行があれば PASS。どれも無い出力と、段に見える語（`[High]`・行の途中の `High:` など）が決めた形ではなく書かれた出力は、読める行や `No problems found.` があっても `parse:devin-review` の自動の項目を付ける。その語に High があれば BLOCK、無ければ MUST-ADDRESS にする。集計の行で件数が 1 以上のものと、`No problems found.` と並んだ段の無い `path:line` の行も、読めない形の指摘として扱う。指摘の位置は、段の直後の `path:line` を使う（拡張子の無い `Dockerfile:12` も読む）。段のある行の後ろ（理由の部分）では、先頭の位置を除いて `[High]`・`(High)`・`**High**` の形だけを数える（`config/high:12` のような位置や、散文の `high:` を段として読み直さない）。インラインコード（`` `[High]` `` のような引用）の中の段の語は数えない。段の無い行では、位置（`levels/high:12` のような `path:line`）を外してから段の語を探す。見出しで段を分けた形（`### High`・`### High Severity Issues`）と、行頭の `High severity: …` も、読めない形の段として数える（High なら BLOCK）。位置のパスは角括弧・丸括弧を含みうる（`src/auth/[id]/page.tsx:42`・`app/(group)/page.tsx:3`）ので、`:<行>` の前までを取る（先頭の `(`・`[` は、位置を括った書き方として外す）。段の直後の位置にスラッシュと空白を含むもの（`src/auth/role checks.py:42`）は、空白を含めてパスにする（高リスクのパスの判定が切り詰めたパスで外れないように。スラッシュの無いものは、理由の文をパスにしないよう空白の後ろの名前だけを使う）。`[Critical]`・`[P0]`・`[P1]`・`**Blocker**`・`Critical:` は High に寄せる語として、表の 2 列目以降のセルの段（`| app.py:12 | High | … |`）とコロンの無い `severity High` は段の語として、読めない形の段に数える（High なら BLOCK）。読める段の行があっても、段の無い `path:line` の行があれば、MUST-ADDRESS の `parse:` の自動の項目を付ける（読み残しを書き起こさせる。下限が BLOCK のときも付ける）。表の先頭のセルが段のときは、セルの区切り（`|`）を外してからパスを読む。回答全体をコードフェンスで囲んだ出力は、フェンスの外に段の行も `No problems found.` も無いときに限り、フェンスの中も読む。フェンスの外に段の行があるときは、フェンスの中の `path:line` を伴う段の行も、読めない形の指摘として数える（High なら BLOCK）。外が `No problems found.` だけなら、フェンスの中は例のコードとして数えない。位置を囲む装飾（`**`・`` ` ``・`(`・`[` など）は、開きと閉じが対になっているときだけ外す（`_config.py` の `_` や `[slug]/page.tsx` の `[` はファイル名の一部として残す）。捨てた出力（`<名前>.failed.md`）にも同じ検出をかけ、読めない形の High は BLOCK の `discarded:` の項目にする。形がずれても軽い側に落とさないため。段の後ろが件数か none だけの行（`- High: 0`・`**Low:** none`・`| High | 0 |`・`- High: 0 issues`・`- Medium: None found`）は集計の行として数えない（`High: no input validation …` のような指摘は集計の行にしない）。Devin に読める指摘（段の行）があるときは、`parse:` の自動の項目だけでは Devin の指摘を書き起こしたことにならない（記録のとき、`parse:` 以外の source に Devin の名前を含む項目を、読めた段の重さで求める。たとえば読める `[Medium]` と位置の分からない `High: 1 issue` の集計が並んだときは、BLOCK の `parse:` の項目で判定の下限を BLOCK に保ちつつ、具体的な項目は MUST-ADDRESS で照合する）。捨てた Devin の指摘（`discarded:` の自動の項目）は、書き起こした項目が同じファイル・行で、source に `discarded:<名前>` を挙げて「同じ問題」と示したときだけ、記録のとき 1 件にまとめる（重い方の段にする）。書き起こした 1 項目がまとめるのは、捨てた指摘 1 件までにする（同じ行の別々の指摘を一緒に消さない）。まとめるときは、捨てた指摘の高リスク（人の承認）を引き継ぐ。同じ行の別の問題を黙って消さないため。Devin のコピーの絶対パス（`…/ai-review-devin.*/ai-review-copy.*/…`）は、高リスクの判定の前にリポジトリからの相対パスにする。位置を探す正規表現が長い行で詰まらないよう、1 行は 2,000 文字で切って読む。

### 測った結果（手元のベンチマーク）

| モデル | 実在のオープンソースの脆弱性 20 件 | OWASP Benchmark 110 件 |
|---|---|---|
| swe-2-1-high | 2 回とも 19/20、誤検知 0 | 2 回とも Score 1.000 |
| swe-2-1-max | 2 回とも 20/20 | 2 回とも Score 1.000 |
| swe-2-1-xhigh | high・max と同点（難しい 10 件も同点） | high・max と同点 |

- これは、汎用のエージェントに中立の指示を渡したときの数字で、公式のレビュー機能の数字ではない。Codex 側（純正の `codex exec review`）とは測っているものが違う。
- 出力の形の 1 文は、測定の後に足した。判定の観点は変えていないが、この 1 文を足した形そのものは測っていない。

### 隔離

ベンチマークで使った形をそのまま使う。

- `env -i` で環境を空にし、`HOME` をレビュアーごとの空の一時フォルダにする（`~/.claude`・`~/.agents` などを見せない）。`TMPDIR` もレビュアーごとに分ける。
- `XDG_CONFIG_HOME` もレビュアーごとの一時フォルダにし、`devin/config.json` を毎回作る。本物の設定からは組織の ID（`devin.org_id`）だけを写す。他のツールの指示ファイルと Devin Cloud（組織）の設定の読み込み（`read_config_from`。`cloud` を含む）をすべて切り、MCP サーバーの一覧を空にし（`"mcpServers": {}`）、編集・書き込み・Web 検索・Web 取得（`Fetch(...)`）・MCP の道具を拒む。シェルは、許可した git の読み取りのサブコマンド（`Exec(git log *)` など。log・show・diff・status・rev-parse・ls-files・blame・merge-base・cat-file）だけにし、書き出し・外部コマンドのオプション（`--output`・`--ext-diff`・`--textconv`・`--no-index`・`--contents`）を拒む。出力先（`--out`）の `Read(...)` の拒否は置かない（Devin の読み取りの道具は守らず、置くと出力先のパスを教えるだけになる。シェルは git の読み取りだけなので、シェルからは読めない）。実際に使った設定は `<名前>.config.json` に残る（組織の ID は `(masked)` に伏せる）。
- `XDG_DATA_HOME` もレビュアーごとの一時フォルダにし、中には本物の認証のファイル（`${XDG_DATA_HOME:-~/.local/share}/devin/credentials.toml`）の写し（`devin auth status` の事前確認の前に 0600 で取ったもの）だけを置く。ほかのデータを見せず、事前確認と本起動の両方が同じ写しを読む（確認の後に利用者がアカウントを切り替えても、確かめていない認証では起動しない。45 周目の指摘）。本物の認証のファイルは、拒否の場所の外（HOME の外の `XDG_DATA_HOME`）にあってもプロファイルで明示して読み取りを断り（47 周目の指摘）、写しは本物の有無に関係なく署名の ID が devin のプロセスだけに読ませる（写しは許した一時フォルダの下にあるので、規則が無いと許したシェル・門番の git からも読める。46 周目の指摘）。更新されたトークンは本物に書き戻さない（理由は後ろの「本物の認証のファイルには書き戻さない」の項）。`devin auth status` も同じ環境で、一時フォルダの空の `HOME` を動く場所にして呼ぶ（利用者の作業ツリーのプロジェクトの設定を読ませない）。本物の設定は `${XDG_CONFIG_HOME:-~/.config}/devin/config.json` から読み、`//` と `/* */` のコメントを外してから組織の ID を取る。
- `devin --permission-mode normal --respect-workspace-trust false --export <一時フォルダ>/<名前>.export.json --prompt-file <一時フォルダ>/<名前>.prompt.md -p` を、setsid したプロセスグループで動かす（タイムアウトや中断のとき、子のシェルごと止める。止めるときは、中断でも SIGTERM の 2 秒後に SIGKILL）。export（会話の記録）には、作業コピーの外のファイルを読んだ道具の出力も入りうるので、出力先には書かない。モデルの確認の結果だけを `status.txt` の `MODEL <名前> <モデル>` の行に残す。指示の控えは `<名前>.prompt.md` に写す。
- Devin の生の出力（標準出力・標準エラー）は、Devin が書けない別の一時フォルダに書く（親のシェルが起動の前に開いて渡す。Devin が書ける一時フォルダに置くと、リンクに置き換えられて、後処理の伏せ字と移動がリンクの先を読み書きしうる。27 周目の指摘）。後処理は出力と export をリンクを辿らず（`O_NOFOLLOW`）、普通のファイルであることを確かめて開く。作業コピーの一覧（manifest）も同じ Devin が書けないフォルダに置く（29 周目の指摘。FIFO に置き換えられて後処理が止まらないように）。プロファイルは、作業コピーに加えて門番の git（`bin`）・devin へのリンク（`dvbin`）・設定（`cfg`）への書き込みも断る。export が無い・読めない・道具の呼び出しが 1 つも見つからない（タイムアウトや異常終了で途中で切れた）・引数（`arguments` / `args`）を持たない道具の呼び出しがあるときも、認証のファイルに触れたかを確かめられないので、出力を残さずに切り替える。認証のファイルが空でないのに伏せる値が 1 つも取れない（形式が変わった）ときも、伏せたことを確かめられないものとする。認証に触れた跡は、道具の呼び出しの引数に認証のファイルの名前（`data/devin/credentials.toml`。大文字小文字を問わない。検索語や別のツールの `credentials.toml`、リポジトリの `tools/devin/credentials.toml` などでは捨てない）かデータのディレクトリ（一時フォルダの `data` と本物の devin のデータ。リンクを解決した形も）があること、または export のどこか（道具の出力を含む）に認証の値そのものがあることで見る（ファイル名を含まない grep で読ませ、回答では形を変えて書かせる経路も、道具の出力の生の値で見つかる）。本文を残さずに捨てたときも、段の数（`DISCARDED <名前> high=… medium=… low=…` の行）は `status.txt` に残し、`gate.py` が位置の無い `discarded:` の自動の項目にする（High を見つけたことを落とさない）。export は読み終えたらすぐに消す。本体が終わったらすぐにプロセスグループの残りを止め（終わったグループの番号は覚えておかない）、認証の値を伏せたことを確かめてから出力先へ移す。認証の値が見つかった・伏せたことを確かめられない（認証のファイルを読めないなど）・道具の呼び出しの引数に認証のファイルの名前がある（開こうとした跡）のどれかなら、出力そのものを消し（`.failed.md` も作らない）、`status.txt` に理由だけを残して Codex に切り替える。伏せ字は完全一致だけで、base64 などに変えた値は見つけられないため。中断したときは一時フォルダごと消す。`devin auth status` も setsid したグループで動かし、中断したら止める。準備のエラー出力は一時フォルダに書き、伏せ字を通してから出力先の `<名前>.setup.log` に写す（準備の途中で止められても、伏せていないエラー出力を出力先に残さない）。確かめられなければ理由だけを残す。
- Devin の準備（設定・認証の確認・作業コピー・検査）は、ほかのレビュアーを起動する前に済ませる。準備には数十秒かかることがあり、起動済みのレビュアーの上限の時間をその間は測れないため。上限の時間は、それぞれのレビュアーが起動した時刻から測る。準備のエラー出力と失敗の理由は `<名前>.setup.log` に追記する（失敗したときだけ残す）。

**シェルを git の読み取りに絞る（2026-12-07 の 3 回目の /ai-review の指摘と実機の確認で変更）**: 以前は `--sandbox --permission-mode autonomous` で動かしていた。Devin CLI 3000.16.16 で、レビュー対象に仕込まれた指示を想定して確かめると、次のことが分かった。
- autonomous ではシェルが確認なしで動く。`limited` のサンドボックスは HTTP の通信（プロキシ）を止めるが、DNS の問い合わせ（`nslookup`）と IP への生の TCP（`nc -z 1.1.1.1 80`）は通った。読んだファイルを外へ持ち出せる。
- `network_mode` に取れる値は `full` と `limited` だけで、全部を止める値は無い。
- サンドボックスの中のシェルは、作業フォルダ以外（`HOME`・`XDG_DATA_HOME`、リンクの先）には書けなかった。
- `--permission-mode normal` で、設定の `permissions.allow` に `Exec(git log *)` などを並べると、許可した git だけが動き、ほかのシェル（`nc`・`curl`・`nslookup`・`python3`・`head /etc/hosts`・リダイレクト・`git log; nc …` のような連結・`$(...)`・`git -c …`）は非対話のモードで断られた（`Tool execution was rejected`）。
- ただし `git diff --output=<パス>` は、拒否の規則（`Exec(*--output*)`）を足しても通った。そこで PATH の先頭に門番の git（`gate.py devin-gitwrap` が書く `<一時フォルダ>/bin/git`）を置き、許可したサブコマンド以外と、書き出し・外部コマンドのオプションを拒んでから本物の git を呼ぶ。diff・log の diff のオプションは省略形（`--outp=`）を受け付けないが、`cat-file`・`blame` などの parse-options のオプションは一意な先頭部分を受け付ける。そこで門番は、禁止したオプションの 3 文字目以降のすべての先頭部分（`--b`・`--batch-a`・`--cont` など）を拒む。`cat-file` はオブジェクトを 1 つ読む形（`-p`・`-t`・`-s`・`-e`）だけを許す。本物の git は `env -i` で呼び、呼び出し元の `GIT_EXTERNAL_DIFF`・`GIT_DIR`・`GIT_CONFIG_COUNT` などを渡さない。`GIT_DIR`・`GIT_WORK_TREE` は作業コピーに固定し、`safe.bareRepository=explicit` も渡す（作業コピーの中の、素のリポジトリの形のディレクトリを git のディレクトリとして見つけさせない。そこに書いた textconv・filter・fsmonitor を動かさない）。diff・log・show には `--no-ext-diff --no-textconv`、blame には `--no-textconv` を足す（外部の diff と textconv を使わず、git の組み込みの差分にする）。以前は `-c diff.external=` を渡していたが、git はこれを「空のコマンド」として動かそうとして、通常の `git diff` がパッチを出せずに失敗した（2026-12-07 の 5 回目の /ai-review の指摘。実機の Devin でも `error: cannot run :` を確かめた）。`rev-parse --disambiguate`（先頭部分が一致する全オブジェクトの列挙）も拒む。

**門番の git を必ず通す（2026-12-07 の 5 回目の /ai-review の指摘と実機の確認で変更）**: Devin CLI 3000.16.16 で、門番の git に呼ばれた記録を残して確かめると、`PATH=<一時フォルダ>/bin:/opt/homebrew/bin:…` の形で `/opt/homebrew/bin/devin` から起動したときは、Devin のシェルの `git` は門番を通らなかった（`git diff` は本物の git で動き、門番の記録には Devin 自身の `rev-parse` だけが残った）。Devin は自分の置き場所のフォルダを、シェルの PATH の前の方に置くとみられる（HOME の `.zshrc` などの起動ファイルは読まれなかった）。Devin へのリンクだけを置いたフォルダ（`<一時フォルダ>/dvbin`）から起動し、PATH を `<一時フォルダ>/bin:<一時フォルダ>/dvbin:/usr/bin:/bin` にすると、Devin のシェルの `git log`・`git diff`・`git log --outp=…` はすべて門番を通り、`--outp=` は門番に拒まれた。そこで Devin はこの形で起動し、PATH に `/opt/homebrew/bin`・`/usr/local/bin` を入れない。Devin の実体（リンクを解決した先）のフォルダに `git` があれば起動しない（Codex に切り替える）。
- 残りのメタ文字の形も確かめた（2026-12-07 の 6 回目の /ai-review の指摘）。`git log -1` の後ろに、バッククォート・`|`・`&&`・`||`・`&`・`<(...)`・`"${IFS}$(...)"`・改行で別のコマンド（`touch`）をつないだ 8 つの形は、どれも非対話のモードで断られ、印のファイルはできなかった。`git log -1 --format=%H${IFS}x` と `git log -1 $'\x3b' touch …` は動いたが、門番には `log -1 --format=%H x`・`log -1 ; touch …` という引数で届き、別のコマンドは動かなかった（シェルの変数の展開はされるが、コマンドの置き換えと連結は断られる）。
- 前に代入や別の語を付けた形も確かめた（2026-12-07 の 9 回目の /ai-review の指摘）。`PATH=/usr/bin git log -1 --output=…`・`FOO=1 git log -1`・`env git log -1`・`/usr/bin/git log -1 --output=…`・`PATH=/usr/bin GIT_EXTERNAL_DIFF=true git diff --ext-diff HEAD~1`・`command git …`・`\git …`・`exec git …` の 8 つは、どれも非対話のモードで断られた。許可の規則 `Exec(git <sub> *)` は、コマンドが `git` で始まる形にだけ一致する。
- `--sandbox` を足して守りを二層にする案も試したが、`--sandbox --permission-mode normal` では許可の一覧が効かず、上の 10 の形がすべてシェルで動いた（作業フォルダの外への `touch` だけがサンドボックスに止められた）。シェルの許可の一覧のほうが強い守りなので、`--sandbox` は付けない。
- `.mcp.json` に stdio の MCP サーバーを書いた作業コピーでも、そのコマンドは動かなかった（`read_config_from` をすべて切った設定）。
- 編集・書き込みの道具（設定の `edit`・`write` の拒否）で、作業コピーの中・`.git` の中・出力先・一時フォルダの `HOME` に書かせると、どれも「denied by a deny rule」で断られた。
- 門番の git は、全オブジェクト・全 ref の列挙（`--batch-all-objects`・`--all`・`--reflog`・`--branches`・`--tags`・`--remotes`・`--glob`）と、署名の検証（`--show-signature`・`%G` の書式。gpg を呼ぶ）も拒み、本物の git には `gpg.program=false` などを渡す。コピーの ref は、clone で写ったブランチ・タグを消し、比較元の ref だけを残す。

これは測った形（autonomous）と違う。シェルで使えるのは git の読み取りと Devin 自身の読み取りの道具だけになる。スモークでは、この形で同じ指摘（`[High] app.py:11`）が出た。

**Devin 専用の使い捨てのコピー（2026-12-07 の /ai-review の指摘で追加）**: シェルを絞った上でも、Devin には書き込まれても困らない場所を渡す。

- branch モード: Devin のためだけに空のリポジトリ（`git init`）を作り、`git fetch --no-tags --no-write-fetch-head <リポジトリの直下> <レビューする SHA>` で、そこから辿れるオブジェクトだけを取り込む（27 周目までは比較元の SHA も取り込んでいた）（2026-12-09 までは `git clone --shared --no-checkout` だった。下の 24 周目の追記）。そのうえで、レビューする HEAD を detached でチェックアウトする（自前観点の隔離 worktree とは別）。worktree にしないのは、worktree が元の `.git/config`（リポジトリに書いた filter、git-crypt など）を読み、Devin のシェルの git の書き込み（refs・index・config）も元の `.git` に届くため。取り込みは元の設定を写さず、remote も作らない。比較元の参照（`origin/main` など）は、比較元とレビューする SHA の merge-base で作り直す（指示の `git diff <BASE>...HEAD` がそのまま動き、差分は同じ）。指定した名前（`origin/HEAD` など）がコピーで同じ SHA に引けなければ、指示には解決した SHA を書く。コピーを作る git（元のリポジトリの読み取りも含む。clone・チェックアウト・`update-ref`・`git apply`）は、`env -i PATH=… HOME=… LANG=C GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1` と `-c core.hooksPath=/dev/null -c core.fsmonitor=false`（lfs の filter も空）で動かす。呼び出し元の `GIT_DIR`・`GIT_CONFIG_COUNT`/`KEY`/`VALUE`・`GIT_CONFIG_PARAMETERS` を渡さず（`GIT_CONFIG_COUNT` で `core.worktree` を足されると、コピーの外に書き出しうる）、グローバル・システムの filter・属性のファイル・fsmonitor・includeIf・テンプレートも効かせない（filter の名前を数える方法では、fsmonitor や includeIf だけで入る filter を拾えない）。コピーの中で使う参照は、元のリポジトリで完全な SHA に解決してから使う。
- 作業コピーは、Devin を起動する直前に読み取り専用にする（`chmod -R a-w`）。読み取り専用でもファイルの読み取りと `git show` が動くことを実機で確かめた。消すときは書き込みを戻してから消す。読み取り専用は同じユーザーなら戻せるので、これだけを守りにしない。起動の直前に作業コピーの一覧（`.git` を含む。Python の `os.walk` と `os.lstat` で、普通のファイルは sha256、リンクは指す先、ディレクトリはモード）を取り、終わった後に比べる。git はこの検査に使わない（植えられた `.git/config` でコマンドが動きうる）。普通のファイルとリンク以外（FIFO など）は読まずに「確かめられない」とする。一致しなければ（変わった、確かめられない）、Devin の結果を使わず Codex に切り替える。ignore 済みの項目（`node_modules`・`.env` など）へのリンクは置かない。
- レビューする木（`--local` は index も）に submodule（gitlink）があれば Devin を動かさない（中身がコピーに入らず、見えないものをレビュー済みにしてしまう）。Codex に切り替える。検査は awk で最後まで読む（`grep -q` で途中でやめると、`pipefail` の下では書き手の SIGPIPE で偽になり、大きな木で見落とす）。
- レビューする木（`--local` は作業ツリーも）のどこかの `.gitattributes` に `filter=` があれば（LFS・git-crypt など）Devin を動かさない。コピーでは filter が動かないので、ポインタや暗号文しか入らない。名前は `git ls-tree -r -z --name-only` で読む（`core.quotePath` で日本語の名前が引用符付きになるのを避ける）。Codex に切り替える。
- `--local`: HEAD のコピーを同じように作り、ステージ済みの差分（`git diff --cached --binary <SHA>`）を `git apply --index` で index と作業ツリーに、未ステージの差分（`git diff --binary`）を `git apply` で作業ツリーに当てる（ステージした後に作業ツリーだけ戻した変更も失わない）。ignore されていない未追跡のファイル（`git ls-files -o --exclude-standard`）を写す。この一覧だけは、秘密情報の判定と同じ git（利用者のグローバルの `core.excludesFile` を読む）で取る。グローバルの除外設定だけで外した `.env` などは秘密情報の判定に出てこないので、コピーにも入れない。リンクと出力置き場（`.review-reports` と、解決した `--out`）は写さない。コピーの中で「未コミットの変更を見よ」という指示（`git status`・`git diff`）がそのまま働く。作れなければ Codex に切り替える。
- 隔離しない実行（初期化済みの submodule があり、レビュアーが元の作業ツリーで動く場合）では Devin を動かさず、Codex に切り替える。
- Devin の動く場所（リンクを解決した実パス）が作業コピーの外になれば起動しない。出力先は Devin の作業コピーの外にある（中にあれば起動しない）。再実行のコマンドは出力先の `.cmd` から読み戻さず、シェルの変数に持つ。
- 終わったら（タイムアウト・中断を含む）、Devin のプロセスグループに残ったものを止めてから、作業コピーのフォルダを消す。
- Devin は `--process-model in-process` で動かす。既定では共有の常駐プロセス（daemon）の中で動くことがあり、その daemon が利用者の本物の HOME で起動されていると、`env -i` の隔離が効かない。
- 生成する設定では、サブエージェントを止め（`"subagents_enabled": false`）、万一動くときのモデルも要求したモデルにする（`"agent": {"subagent_model": <モデル>}`）。サブエージェントは組織が選んだモデルで動くことがあり、export のモデルの確認に出てこないため。サンドボックスの設定（`"denied_domains": ["*"]` など）は残すが、`--sandbox` を付けないので効かない（上の説明。シェルは許可した git だけ）。

**プロジェクトの設定**: Devin はプロジェクトのフックや設定を、リポジトリの直下まで遡って読む（docs.devin.ai の CLI の hooks の説明）。Devin CLI にはそれを読ませないフラグが無いので、作業コピーの中（起動位置より下の階層も含む）と、作業コピーの親の / までのどこかに `.devin/`・`.cognition/`・`.agents/`・`.windsurf/` があれば起動しない（壊れたリンクも数える）。作業コピーの中に MCP のサーバーの定義（`.mcp.json`・`mcp.json`。`.vscode/mcp.json` なども名前で拾う）があるときも起動しない。作業コピーの中の名前は大文字小文字を問わずに探す（macOS の標準のファイルシステムは区別しないので、`.Devin/`・`MCP.json` も読まれうる）。作業コピーが別の git の作業ツリーの中にあるとき（作業コピーの親で `git rev-parse --show-toplevel` が通る）も起動しない。どちらも Codex に切り替える。TMPDIR をホームの下に置き、ホームに `.agents/` などがある環境では、毎回 Codex に切り替わる。

**限界（直せない）**: Devin 自身のファイルを読む道具は `Read(...)` の拒否を無視する。Codex の read-only サンドボックスと同じく、木の外のファイル（他のレビュアーの出力や、リンクの先の認証のファイルを含む）を読みうる。読んだものは Devin のサービス（Cognition）に送られ、回答にも書かれうる。秘密情報の判定は差分（とブランチ全体）しか見ないので、差分の外の秘密情報はこの方針では守られない。シェルは許可した git の読み取りだけなので、シェルから外へ送る経路（DNS・TCP）と書き込みは閉じる。出力（`<名前>.md` と `.err`）に認証のファイルの値（名前に key・token・secret・password を含むキーの 8 文字以上の値と、キーに関係なく 16 文字以上の値。`://` を含む値と、メールアドレス・日時・UUID の形の値は伏せない）が出たら、`[REDACTED]` に伏せ、結果を使わずに Codex に切り替える。伏せるのは値と完全に一致するものだけで、base64 にしたものや区切ったものは見つけられない。そのため、会話の記録に認証のファイルを開いた跡があれば、それだけで結果を使わない。
- 認証のファイル: 以前は本物へのリンクを置いていたが、事前確認の後のアカウントの切り替えで確かめていない認証を読む（45 周目）ため、写しに変えた。写しは書き戻さないので、Devin がトークンを更新しても本物は変わらない（Devin の認証は長く使う API キーで回るトークンではない）。写しは署名の ID が devin のプロセスだけに読ませ、本物の認証のファイルの読み取りは許さない（46 周目）。
- alternates 経由の読み取り: Devin の読み取りの道具で alternates の先（元のリポジトリ）の `logs/HEAD`・`packed-refs`・`refs/stash` などを読めば、レビューしないコミットや stash の SHA が分かり、それを `git show <SHA>`・`git cat-file -p <SHA>` に渡せば、門番の git を通っても中身を読める。門番の git の、全 ref・全オブジェクトの列挙の拒否（`--all`・`--reflog`・`--batch-all-objects` など）は、この経路で回り込める。2026-12-09（24 周目の own-security の指摘）から、alternates で借りずに、レビューするコミットから辿れるオブジェクトだけをコピーに取り込むので、この経路は閉じた（レビューする枝の履歴は読める）。比較元は取り込まず、比較元の名前の参照は merge-base を指す（27 周目の指摘。比較元が HEAD から分岐していると、比較元の側だけのコミットは秘密情報の判定の外にある）。
- 組織が配る必須のプラグイン: 起動の前の `devin plugins list --process-model in-process` は、セッションの開始時に入るこのプラグインを見られない。そのフックは道具の拒否の外で動き、レビュー対象（プロンプト全文）を受け取って、利用者の権限でコマンドを動かせる。塞ぐ方法が無いので、組織アカウントでログインした Devin では使わない（利用者の決定）。2026-12-09 から、起動の前の `devin auth status` の出力で自動で見分ける（`devin_personal_plan`）。`Enterprise: no` の行があり、`Enterprise: yes` の行が無く、`Tier:` が `Devin Free`・`Devin Trial`・`Devin Pro` のときだけ使い、それ以外（`Devin Teams`・`Devin Enterprise`、欄が読めない）は起動せずに Codex に切り替える。devin 3000.16.16 では `Account:` の下に `  Tier:              Devin Pro`・`  Enterprise:        no` の形で出ることを確かめた。`Team ID` の欄は個人にも出るので見ない。個人アカウントには組織が配るプラグインが無いので、起きない。
- MCP: 生成する設定で MCP サーバーの一覧を空にし、MCP の道具も拒んでいる。`.mcp.json` のサーバーが起動しないことは確かめたが、ほかの名前の設定ファイル（`.vscode/mcp.json` など）までは試していない。`--respect-workspace-trust false` は、`devin --help` の説明どおりワークスペースの信頼の確認を飛ばす（作業コピーは信頼したものとして扱われる）。非対話で止まらないために付けている。作業コピーの直下に `.mcp.json`・`mcp_config.json`・`mcp.json`・`hooks.json`・`.claude/settings.json` を置いた作業コピーで、この旗と `read_config_from` をすべて切った設定で本物の Devin を動かすと、どれも動かなかった（2026-12-07 に確かめた）。
- 2026-12-08 に本物の devin 3000.16.16 で、作業フォルダに `.mcp.json`・`.cursor/mcp.json`・`.vscode/mcp.json`（目印のファイルを作る stdio サーバー）と `.claude/settings.json`（目印を作るフック）を置いて `--respect-workspace-trust false` で起動しても、目印は 1 つもできなかった。
- Devin のシェルが setsid で別のセッションに抜けたプロセスは、プロセスグループの停止では止まらない。今はシェルで許可した git しか動かないので、そうしたプロセスを作れない。
- 門番の git を通ることは、Devin CLI 3000.16.16 の起動の形（dvbin と PATH）で確かめたもので、後から確かめる仕組みは入れていない（書き込みの道は、許可の一覧と `Exec(*--output*)` などの拒否の規則でも閉じているため）。**Devin CLI のバージョンが変わったら、門番を通ること（門番に呼ばれた記録が残ること）を実機で確かめ直す。**
- 最悪の時間: Devin が終わってから切り替えると、Devin の上限に Codex の上限が足される（`--deep` の devin-deep なら 1,800 秒 + 900 秒）。

### 自動の切り替え

次のどれかなら、Devin の代わりに今までの Codex を起動する（devin-review → codex-review、devin-deep → codex-astra）。Codex の起動と読み取りは今までと同じ。`status.txt` に `FALLBACK devin-review -> codex-review (<理由>)` の行を残す。

- `--local` では、Devin のコピーを作った後で、コピーそのもの（ステージ済み・未ステージ・未追跡）に秘密情報の判定をかけ直す。秘密情報の判定の後（認証の確認を待つ間など）に足された `.env` などがコピーに入っていたら、または判定できなければ、Devin も切り替え先の Codex も起動しない（`UNAVAILABLE` の未取得の項目になる）。
- `devin auth status` がトークンを更新しても更新の前の値を伏せられるよう、認証の確認の前に認証のファイルの写しを、Devin の一時フォルダの外（準備の記録のフォルダ）に 0600 で取る。準備のエラー出力・Devin の出力・export の検査は、今の認証のファイルと写しの両方の値で行う。写しは後片づけで消す。
- `--local` のコピーの秘密情報の再判定には、元の作業ツリーのプロジェクトのルール（`.ai-review/escalation-rules.local.txt`）を当てる（ルールのファイルが ignore されていると、コピーには入らない）。切り替え先の Codex を秘密情報の再判定で止めたときは、この run を失敗（終了コード 1）にする。
- `--local` の未追跡のシンボリックリンクは、リポジトリの中を指す相対リンクならリンクのまま写す。外を指す（絶対パス・`..` で出る）リンクは写せないので、コピーを作れないとして切り替える（黙って外すと、Devin が見ないままレビューを終える）。コピーが出来た後に、写した未追跡のリンクを実際に解決し（realpath）、途中のリンクをたどってコピーの外を指すものがあれば、やはり切り替える。
- 秘密情報の判定（`escalation-check.sh --local`）の内容と規模の判定も、ステージ済み（index と HEAD の差）と作業ツリー（作業ツリーと HEAD の差）の追加行を合わせて見る（同じ行は 1 回、件数はファイルごとの多い方）。パスは引用しない形（`core.quotePath=false`）で取る（branch の差分・ステージ済み・作業ツリー・未追跡のどれも。`"`・`\`・制御文字を含む名前は、これでも引用されて秘密情報のルールに当たらないことがある）。件数はファイルごとの多い方を、タブで区切ったパス（空白を含むパスも 1 つ）ごとに取る。`--local` では、index（ステージ済み）の `.gitattributes` の `filter=` も見る。設定のディレクトリの検査は名前を NUL 区切りで読み、走査に失敗したら見つけたものとして切り替える。
- Devin のコピーを作る git は、利用者・システムの属性のファイルも読まない（`core.attributesFile=/dev/null`・`GIT_ATTR_NOSYSTEM=1`）。Devin が認証のファイルのリンクを普通のファイルに置き換えていたら、その中身の値も伏せ字に使う。
- `--local` で Codex に切り替えるときは、起動の直前に元の作業ツリーで秘密情報の判定をかけ直す（Devin の実行の間に足された `.env` などを、作業ツリーを読む Codex に渡さない）。あるか判定できなければ、切り替え先の Codex を起動しない（`UNAVAILABLE` の未取得の項目になる）。判定と起動の間のわずかな時間に足されたものまでは防げない。秘密情報の判定（`escalation-check.sh --local`）は、ステージ済み（index と HEAD の差）と未ステージ（作業ツリーと HEAD の差）のパスを別々に取って合わせる（ステージした後に作業ツリーだけ HEAD に戻したファイルも数える）。
- 認証のファイルから伏せる値を取れないとき（形式が変わったなど）は、Devin を起動する前に切り替える（終わってから毎回出力を捨てない）。
- 作業コピーの一覧（manifest）のハッシュは親のシェルに持ち、比べる前に一覧そのものが変わっていないかを確かめる（一覧は Devin と同じユーザーが書ける一時フォルダにあるため）。
- 作業コピーの封じ（門番の git・読み取り専用・一覧のハッシュ）は、全員分をどのレビュアーを起動するより前に済ませる（全ファイルのハッシュの間は、起動済みのレビュアーの上限の時間を見張れないため）。
- 秘密情報の判定（`escalation-check.sh`）は、変更の一覧を取る git（`diff`・`ls-files`）が 1 つでも失敗したら（index を読めないなど）、空や欠けた一覧から `secret_paths: []` を返さずに判定失敗（`error`・終了コード 2）にする。コピーの中で動かすときは `core.fsmonitor` だけを `GIT_CONFIG_COUNT` で打ち消す（グローバルの `core.fsmonitor=true` だとコピーの `.git` にデーモンのソケットができ、一覧を確かめられずに毎回切り替わる。グローバルの `excludesFile` は秘密情報の判定とそろえたいので、グローバルの設定そのものは外さない）。Devin のコピーを確かめ直すときは、実際に写した未追跡の名前の一覧（NUL 区切り）を `--extra-files` で渡し、コピーの中の除外規則（`.gitignore`・`core.excludesFile` など）に関係なくそれも数える（コピーの中で `ls-files --others --exclude-standard` だけを見ると、写した後に除外規則が変わった名前を数え落とす。2026-12-08 の 23 周目の指摘）。
- `--local` の差分は `--no-color --src-prefix=a/ --dst-prefix=b/` で作る（リポジトリの `diff.noprefix`・`color.ui` で、ステージ済みの新しいファイルが別の場所に置かれたり、apply が失敗したりしない）。
- 段の行の後ろ（理由の部分）にある、括弧・太字の Critical・Blocker・P0・P1 も High として数える（1 行に複数の指摘をまとめた形で、行頭の `[Medium]` だけを数えない。インラインコードの引用は数えない）。捨てた出力（`<名前>.failed.md`）に段の無い `path:line` の行があれば、通常の結果と同じく、原文を確かめる自動の項目にする。
- 門番の git は、引数（`=` の後ろと、短いオプションに続く値も）のうち実在する項目を、リンクを解決した実パスにして、作業コピーの外なら拒む。`git diff <パス> <パス>` は片方が木の外なら `--no-index` なしでも木の外のファイルを読み、`-O`・`--orderfile`・`--ignore-revs-file`・`blame -S` は値のファイルを読むため。
- 秘密情報の判定（`--local`）は、まだコミットの無いリポジトリでは HEAD の代わりに空の木と比べる（HEAD が無いのはふつうの状態）。それ以外の git の失敗は判定失敗のまま。
- `--local` の未追跡の一覧は一時ファイルに取り、`git ls-files` の終了コードを確かめてから写す（プロセス置換の中の失敗は見えない）。
- 本物の認証のファイルの写し（`creds-before.toml`）は、一時領域の祖先の検査と設定のディレクトリの検査が通った後、`devin auth status` の前に取る（共有の一時領域に本物の認証の写しを置かない）。Devin のコピーで、clone で写った ref を消した後にもう一度一覧を取り、残っていればコピーを作れないとして切り替える。`gate.py` は、フェンスの中の 1 件以上の集計の行（`High: 1 finding`）も、外が `No problems found.` のときに pass にしない。捨てた出力に決めた形の `[High]` があっても、決めた形ではない段の指摘の自動の項目を別に残す。
- Devin の一時フォルダは認証の確認より前に登録し、準備に失敗したときの記録も、そこの認証のファイルが普通のファイルに置き換わっていればその値で伏せる。終わった後に認証のファイルがリンクのままでなく、起動前の写しと中身が違えば、`status.txt` に `WARN` を残す（値は出さない。`devin auth status` で確かめ、通らなければ `devin auth login` をやり直すよう促す）。本物の認証のファイルには書き戻さない。Devin の認証は長く使う API キー（`windsurf_api_key` など）で回るトークンではなく、書き戻しは、書きかけのファイルの取り込み・漏れの照合との形式の食い違い・同時に書く者との競合を招いたため（2026-12-08 に、claude-env と合わせて書き戻しをやめた）。
- 本文を捨てた出力の `DISCARDED` の行に、段の無い `path:line` の行の有無（`unlabeled`）も残し、あれば確かめる自動の項目にする。フェンスの中の、位置付きの `[Critical]`・`[P1]` なども（フェンスの外に段の行があるとき）外と同じ重さで数える。
- 段の判定は、正規表現を 1 形ずつ足すのをやめ、段の無い `path:line` の行（unlabeled にする行）に、インラインコードと位置を外した後で単語の high・critical・blocker・p0・p1（大文字小文字を問わない、単語の区切り）があれば High とみなす。見出し（`### Critical`・`## High` など）の下の位置付きの行も、次の見出しまで見出しの段で数える。DISCARDED と `.failed.md` の判定も同じ規則（`devin_levels`）を使う。形がずれても軽い側に落とさないための規則で、誤って High にする側に倒れるのは受け入れる。
- 段の直後の空白を含むパスは、スラッシュを含むときに加えて、ルート直下に実在するとき（`Dockerfile production:12`）もパスとして読む（実在しなければ、今までどおり空白の前で切る）。
- 比較元（branch モード）は、変更ファイルの一覧を作る前に一度だけ SHA に解決し、秘密情報の判定・Devin のコピー・記録の merge-base で使い回す（判定の後に名前を解決し直すと、その間の fetch で比較元が動いたとき、判定していない範囲を Devin に渡しうる）。切り替え先の Codex の `--base` にも同じ SHA を渡す（codex 0.171.0 で SHA を受け付けることを確かめた）。branch の秘密情報の判定（通常の判定と、差分レビューのときの全体の判定）は `escalation-check.sh --head <reviewed_sha>` で、レビューする SHA を判定する（隔離した後に元の作業ツリーの HEAD が変わっても、判定とレビューの対象をそろえる）。
- `--local` の未追跡の項目のうち、普通のファイルでもリンクでもないもの（未追跡の入れ子のリポジトリなど）は写せないので、コピーを作れないとして切り替える。
- 段の付いた行の後半にある別の段（`[Medium] …; [High] … src/db/query.py:42`）は、フェンスの内外を問わず数える。段の直後の空白を含むパスは、段の印を含む候補と、最初の `/` より前に空白がある候補（実在しないもの）を採らない（理由の文を位置として飲み込まない）。内外が混ざっているかは、実際にフェンスの外にある行だけで見る（回答全体がフェンスのとき、同じ行を二重に数えない）。
- 門番の git のパスの検査は、重ねた短いオプション（`-pO<path>`・`-wS<path>`）の後ろの部分をすべて値の候補にし、今いる場所からと作業ツリーの直下からの両方で解決する。
- Devin の起動を前提とするテスト（`test-gate.sh`・`test-isolation.sh`）は、祖先まで安全で、祖先に Devin の設定のディレクトリが無い一時領域（`TMPDIR`、`XDG_RUNTIME_DIR`、macOS の利用者専用の一時の場所、`~/.cache/ai-review-test` の順に探す）の下に、利用者専用の `TMPDIR` を作って動かす。共有の領域から切り替わることは別のケースで確かめる。
- 段の行の形の外で書いた High（`Risk: High.` など）は、`devin_levels` で数える（2026-12-09 の 24 周目の指摘。それまでは `devin_verdict` だけが見ていたので、捨てた出力（`.failed.md`）と `DISCARDED` の数え方では High が消えた）。そこで読む行にも、他と同じく上限の長さ（`_DEVIN_MAX_LINE`）を当てる（長い行で正規表現が遅くならないように）。
- **通信を手元のプロキシに絞る（2026-12-09、24 周目の own-security の指摘）**: シェルの組み込み（`$(<file)` と `/dev/tcp`）はプログラムを起動しないので `process-exec` の拒否に当たらず、任意のホストの 443 番を許すと、Devin の認証の値などを第三者へ送れた。そこでレビューの Devin の起動ごとに、手元の CONNECT プロキシ（`scripts/egress-proxy.py`。標準ライブラリだけ）を 127.0.0.1 の空いたポートで起動し、Devin には `HTTPS_PROXY` などでそこを通させる。プロキシは `CONNECT <host>:443` のうち、許したホスト（25 周目から完全一致。下の追記）に当たるものだけを中継し、ほかのホスト・ポート・IP アドレスの直書き・CONNECT 以外は 403 で断る。プロファイルの通信は `(allow network-outbound (remote tcp "localhost:<ポート>"))` だけにし、DNS（mDNSResponder）も許さない（名前はプロキシが引く）。40 周目の own-security の指摘（名前に載せて外へ送れるか）を受けて、実機の `sandbox-exec` で確かめた: このプロファイルの中では、`getaddrinfo` で外の名前（example.com）を引けず、`localhost` は引ける。mDNSResponder の UNIX ソケットへの接続を足すと引けるので、名前解決はソケットを通り、`(deny network-outbound)` で止まっている。念のため、DNS-SD の mach サービス（`com.apple.dnssd.service`・`com.apple.mDNSResponder`・`com.apple.mDNSResponderHelper`）の `mach-lookup` も断る（`test-units.sh` に実機の確認を入れた）。許すホストは、本物の devin 3000.16.16 を記録だけのプロキシで動かして見た通信先（`api.devin.ai`・`server.codeium.com`・`unleash.codeium.com`。ほかに sentry と npm の registry があったが、断っても回答は通常どおり返った）から決めた。偽のプロキシを指すと devin が応答しないことで、`HTTPS_PROXY` に従うことも確かめた。プロキシは親（`run-reviews.sh`）が終われば自分で終わり、後片づけでも止める。起動できなければ Codex に切り替える。認証の確認とプラグインの一覧の Devin（devin 本体だけを許すプロファイル。シェルもレビュー対象も無い）は、今までどおり 443 番と DNS を許す。限界: 読めるものを Cognition のサービスへ送ることは止められない。
- **25 周目（2026-12-09）の追加**:
  - 段の行でない行の明示の重大度（`Severity: High`・`Risk: High.`・`**Priority**: Critical`・`high-severity` など）は、ほかの段の行や「No problems found.」と同じ出力にあっても High として数える（`_DEVIN_EXPLICIT_HIGH`。単なる `high` の語（`high-level` など）は、ほかに読める行があるときは数えない）。
  - 読み取りを断る範囲に、元のリポジトリの git のディレクトリ（`--git-dir` と、linked worktree では `--git-common-dir`）、同じリポジトリのすべての worktree（`git worktree list`）、一時領域（`TMPDIR` と `/private/tmp`。自分の一時フォルダだけを許し直す）を足した。
  - 認証のファイルの読み取りとプロキシへの通信は、署名の ID（`codesign -dv` の `Identifier`。devin 3000.16.16 は `devin`）が devin 本体と同じプロセスだけに許す（`(require-all (literal …) (signing-identifier "devin"))`。1 つの規則に並べた条件は「どれか」になるので、`require-all` を使う。`/bin/cat` で、ID が合えば読め、合わなければ `Operation not permitted` になることを確かめた）。許したシェル・python からは、認証のファイルを読めず、プロキシにもつなげない。署名の ID を読めなければ Codex に切り替える。プロセスの起動は許したものだけなので、別のプログラムに同じ ID を付けて動かすことはできない。レビューの devin 本体は、`sandbox-exec` と devin 自身からの起動だけに許す（`gate.py devin-sandbox --launch-exe`。`(allow process-exec (require-all (literal …) (require-any (signing-identifier "com.apple.sandbox-exec") (signing-identifier "devin"))))`。devin 3000.16.16 はレビューの経路で自分を起動し直すので、`sandbox-exec` からだけに許すと非ゼロ終了になり Codex に切り替わった（このリポジトリの外の小さいリポジトリで実測）。process-exec の `signing-identifier` は起動する側のプロセスの署名を見る。許したシェルから、書ける場所に置いた設定（`XDG_CONFIG_HOME`・`--config <パス>`）で devin を起動し直すと、外側で拒んだ道具・認証の読み取り・プロキシへの通信を取り戻せるため。2026-12-09 の 32 周目の own-security の指摘）。devin 3000.16.16 で、`sandbox-exec` からは `devin version` が動き、許した `/bin/bash` から devin（リンクと実体のどちらも）を起動すると `Operation not permitted` になることを確かめた。
  - プロキシの許可は、実測したホスト名の完全一致（`api.devin.ai`・`server.codeium.com`・`unleash.codeium.com`）にした。
  - codex-guard の単体テストは、tomllib のある python（3.11 以上）で動かし、無ければそのケースだけ飛ばす。
- **26 周目（2026-12-09）の追加**:
  - 認証のファイルは、ほかの読み取りの規則の後で、まず明示して断ってから署名の ID で許す（拒否の範囲の外に置いた認証のファイルが `(allow default)` で読めないように。SBPL は最後に当たった規則が効く）。
  - 作業コピーへの書き込みは、プロファイルの `(deny file-write* (subpath <作業コピー>))` で断る（`chmod` の読み取り専用は同じユーザーなら戻せ、レビュー中だけ変えて戻すと前後の比較でも見つからない）。
  - プロキシの記録のファイルは、起動時にリンクを辿らずに 1 度だけ開き、その記述子に書き続ける。
  - 明示の重大度の High はフェンスの中でも数え、打ち消し（`no high-severity issues`。否定の語だけ）と、High の直前に続けた範囲の言い方（`focused on the high-risk areas`）は数えない。`any`・`on the` は打ち消しにしない（`any unauthenticated user, high severity` を数える。27 周目の指摘）。段の行（`[Low] …`）の後ろの理由の文では、ラベルの形（`Risk: High`・`Severity: Critical`）だけを数える（`this is a high-risk operation` で [Low] を BLOCK にしない。30 周目の指摘）。
  - 秘密情報の判定（branch）は、枝の途中のコミットで足して消したファイルの名前（`<merge-base>..<HEAD>` のコミットの名前。マージでないコミットは `git log --no-merges --no-show-signature --no-renames --name-only`、マージのコミットは比較元の祖先である親との `git diff --name-only`。どの親も比較元の祖先でなければすべての親との差分。`log.diffMerges` などの設定に左右されないよう `git log -m` は使わない。28 周目の指摘）にも秘密情報のルールを当てる（Devin のコピーと隔離 worktree は履歴ごと渡すので、`git log -p` で読める）。`--local` も、比較元の merge-base から HEAD まで（push 前のコミット）の名前に同じルールを当てる（比較元の候補が無ければ上流 `@{upstream}`、それも無いか共通の祖先が無ければ HEAD の履歴のすべて。27・29 周目の指摘）。`--base` を明示したときも、既定の比較元からの枝の履歴で判定して足し、判定できなければ外部モデルを止める（29 周目）。差分の名前は改名の元の名前も数える（`--no-renames`。29 周目）。秘密情報のファイルの改名先・複写先（差分・履歴の `-M -C` の組と、`--local` の未追跡のファイルで中身が同じもの）も秘密情報にし、本文のルールに当てない。自動で選んだ比較元が手元の main・master（リモート追跡でない）なら、履歴は上流をリモート追跡の参照までたどった所から見る（無ければすべて）。履歴の `git log` は `--root` を付ける（`log.showRoot=false` でもルートコミットを数える。いずれも 30 周目）。複写は `--find-copies-harder` で変更していないファイルからのものも見て、改名・複写の元の名前も秘密情報のルールを当てる候補にする（変更していない `.env` の複写を見落とさない）。`--local` の未追跡のファイルは、中身が追跡済みのどのファイル（HEAD か index）と同じでも複写の組にする。`run-reviews.sh` は、比較元を自動で選んでそれが手元の枝なら `--base-auto` を渡す（SHA を渡すと明示の比較元として扱われ、push 前の履歴の判定を通らなかった。いずれも 31 周目）。
  - テストは、ダミー実行で devin 本体の署名（codesign）に依存しない（共通の準備で偽の codesign を置く）。
- **35 周目（2026-12-09）の追加**:
  - 件数付きの見出し（`## High Issues (2)`・`**High Issues (1)**`）の件数が、その段の行の数より多ければ、残りは読めない形の指摘として数える（High なら BLOCK）。件数 0 の見出しだけの出力は、High の単語の最後の救いにも数えない。
  - 追加の秘密情報の判定の出力（`escalation-full.json`・`escalation-default.json`）は、秘密情報のパスを足したら消す（範囲によっては、秘密情報のファイルの行が本文の理由に入る）。
  - 自前観点のプロンプトの比較範囲は、起動時に解決した比較元の SHA で書く（名前は括弧で添える）。
  - Devin のコピーは、元のリポジトリと同じオブジェクトの形式（sha1・sha256）で作る。
  - filter= の検査に、リポジトリの `info/attributes` と、利用者の `core.attributesFile`（無ければ `XDG_CONFIG_HOME/git/attributes`）を足した。
  - `--local` の複写の照合は、中身を `git hash-object --no-filters` で hash にする（clean フィルターを動かすと、`filter.<名前>.required` の失敗で判定全体が止まり、ハングや副作用も起きる）。CR を含むファイルは、行末の CR を外した中身の hash も照合する（`core.autocrlf` で index に LF で入れたファイルの CRLF の写し）。
- **36 周目（2026-12-09）の追加**:
  - `--base` のときの既定の比較元からの追加の判定が失敗したら、外部モデルを止めるのに加えて、`escalation.json` の本文の理由も伏せる（差分レビューの周と同じ）。
  - フェンスの中の件数付きの見出し（件数 1 以上）も、その段の指摘として数える（フェンスの外に段の行か「No problems found.」があるとき）。
  - filter= の検査は、相対パスの `core.attributesFile` をリポジトリの直下から解決し、git のシステムの属性のファイル（`git var GIT_ATTR_SYSTEM`）も見る。
  - `devin auth status` の終了コードが 0 でなければ、出力に関係なくログインしていないとみなす。
- **37 周目（2026-12-09）の追加**:
  - 追加の秘密情報の判定（`escalation-full.json`・`escalation-default.json`）は、秘密情報のパスだけをディスクに書く（本文の理由は書かない。途中で止まっても run に本文を残さない）。読めなければ失敗として外部モデルを止める。
  - `--local` で未解決の競合（`git ls-files -u`）があれば、Devin を使わずに切り替える（`git apply` は競合の差分を飛ばして成功する）。
  - Devin が起動の後で失敗したときの切り替えは、今までどおり全員の終了を待ってから行う（時間だけの問題で、結論と記録は変わらない。37 周目に accepted・検証 upheld）。42 周目に、Devin が終わった時点で切り替えるように改めた。
- **38 周目（2026-12-09）の追加**:
  - フェンスの中の段の行は、位置が無くても読めない形の指摘として数える（フェンスの外では位置の無い `[High]` も BLOCK なので、フェンスの有無で重さを変えない）。
  - `--local` の intent-to-add（`git add -N`）のファイルは、Devin のコピーの index にも同じく入れる（作業ツリーの差分の新規のファイルを `git add -N -f` する）。
  - 範囲を狭めた昇格判定は、追加の判定で本文の理由を伏せてから `escalation.json` として置く（それまでは一時ファイルに置き、中断の処理が消す）。
- **39 周目（2026-12-09）の追加**:
  - 段の見出し（`### High` など）の下の、位置も段も無い行頭の箇条書きも、見出しの段の読めない形の指摘として数える（「- None」「- N/A」「- No issues found.」「- なし」だけの行は数えない）。
  - 本文を捨てた Devin の出力が読めない形（段も位置も「No problems found.」も無い）なら、`DISCARDED` の行に `unreadable=1` を残し、確かめる項目（MUST-ADDRESS）にする。
  - 中断の処理（EXIT・INT・TERM・HUP）は、昇格判定の前に、隔離するかどうかに関係なく張る（伏せる前の昇格判定の一時ファイルを消すため）。
  - root で流すテストでは、ダミー実行の作業コピーの読み取り専用を確かめない（root は権限のビットを無視して書ける）。
- **42 周目（2026-12-10）の追加**:
  - 捨てた Devin の出力の自動の項目（`discarded:`）は、本文（指摘ごとの段の行とその続き、位置の無い項目は文章全体）にセキュリティの語があれば `category=security` にし、高リスク（人の承認）と昇格（own-security）の検査に掛ける。本文を残さない `DISCARDED` の行には `security=0/1` を残し、無い・数えられないときはあるとみなす。昇格の検査は自動の項目を取り込んだ後に行う。語の照合なので拾いすぎるが、深掘りと人の承認が増える側に倒れるだけとして受け入れる。
  - 段の見出しの下の「無し」だけの箇条書き（`- No high-severity issues found.` など）は、本体でもフェンスの中でも、見出しの中身の判定と同じ広さで指摘に数えない。
  - Devin は、終わった時点で（ほかのレビュアーを待たずに）確かめ、使えなければすぐに切り替え先の Codex を起動して同じ組で待つ（`--deep` で devin-review が早く失敗しても、devin-deep の終わりまで待たせない）。
- **43 周目（2026-12-10）の追加**:
  - 終わった Devin をその場で確かめるのは、失敗・タイムアウト・空の出力のときだけにする（軽い確かめで切り替えが決まる）。結果を使えそうなときの作業コピーのハッシュの比較は、組の全員が終わった後に回す（その間、ほかのレビュアーの上限の時間を見張れなくなるため）。
  - 呼び出し元の git のディレクトリ（`GIT_DIR` など）が作業ツリーの git のディレクトリと違うか、`GIT_OBJECT_DIRECTORY`・`GIT_ALTERNATE_OBJECT_DIRECTORIES` が指定されていれば、Devin を使わずに切り替える（Devin のコピーを作る git は `env -i` で動き、作業ツリーの側を読むため）。
  - 段の語だけの見出し（`## High:`・`**High**`・`High:`）は具体的な指摘にせず、まとまりの見出しとして下の中身で数える。Medium・Low のまとまりの見出しの下の、位置も段も無い箇条書きも、読めない形の指摘として数える。
- **44 周目（2026-12-10）の追加**:
  - 履歴の見え方を変える環境変数（`GIT_SHALLOW_FILE`・`GIT_GRAFT_FILE`・`GIT_REPLACE_REF_BASE`・`GIT_NO_REPLACE_OBJECTS`・`GIT_COMMON_DIR`・`GIT_NAMESPACE`）が指定されていれば、Devin を使わずに切り替える（判定は呼び出し元の環境を引き継ぎ、Devin のコピーは `env -i` で落とすので、見える履歴が食い違う）。
  - 秘密情報のファイルの改名先・複写先の一覧は、awk に環境変数で文字どおりに渡し（`-v` はバックスラッシュを解く）、読めなければ判定を止める。
  - 段の見出しの下の、段の無いより深い `#` の小見出し（`## High` の下の `### 指摘の名前`）は親の段を引き継ぐ。High の下の小見出しは、それ自体を High の読めない形の指摘にする。
  - 直前の指摘より深く字下げした位置の参照（補足）は、段の無い別の指摘に数えない（High の語があれば今までどおり High）。
  - `--local` で Devin が先に失敗したときの切り替え前の再検査は、見張りのループの中で同期に行う（有界で、上限を過ぎてまだ動くものは戻った後に止める。44 周目に accepted・検証 upheld）。
- **読み取りを断る範囲（2026-12-09、24 周目の指摘）**: 本物の HOME に加え、元の作業ツリー（`repo_top`）・出力先（`--out`）・自前観点の隔離 worktree の読み取りも断る（リポジトリが HOME の外にあっても、ignore 済みの `.env`・未コミットの変更・並列に書かれている他のレビュアーの出力を読ませない）。本物の devin 3000.16.16 で、HOME の外のリポジトリで通常の経路が通り、同じプロファイルで作業ツリーのファイルは `Operation not permitted`、`/etc/hosts` は読めることを確かめた。
- Critical・Blocker・P0・P1 の集計の行（`Critical: 1 finding`・`| P1 | 2 |`）は、フェンスの内外を問わず、件数が 1 以上なら High として数える（以前はフェンスの外だけだった）。タグの形でない High（`**Severity**: High`・`Risk: High.`・`high severity`）も、フェンスの外にあれば High として BLOCK にする（`Risk: Medium` のような High でない段は、これまでどおり読めない形の行として扱う）。2026-12-08 の 23 周目の指摘。
- フェンスの内外は 1 つの規則（開いた種類の印でだけ閉じる。閉じていなければ全体を外とみなす）で分ける。フェンスの外に段の行か「No problems found.」があるとき、フェンスの中の位置付きの行にも、明示の段と見出しの段（`### Critical` など）を当てる（外が「No problems found.」でも、中に位置付きの High があれば矛盾として重い側に倒す）。
- 秘密情報の判定（`escalation-check.sh`）は、パスを文字どおりに扱い（`GIT_LITERAL_PATHSPECS=1`）、名前の一覧を NUL 区切りで取る（`"`・`\`・制御文字を含む名前も引用を解いた名前でルールに当てる。改行を含む名前は 1 行に表せないので判定失敗にする）。
- 元のリポジトリに置換の参照（`refs/replace/`）か grafts があれば、Devin を使わずに切り替える（判定は置換後の内容を見るが、Devin のコピーは置換なしで同じ SHA を読む）。
- 起動の前に、Devin と同じ環境（`env -i`・同じ `PATH`・空の `HOME`・動く場所）で `/bin/sh`・`/bin/bash`・`/bin/zsh` の `-c 'command -v git'` が門番の git に当たることを確かめ、当たらなければ Codex に切り替える（シェルの初期化ファイルが `PATH` を置き換えると、門番を飛ばして書き出しの拒否が効かない）。ログインシェル（`-l`）は確かめていない（macOS の `path_helper` が `PATH` を並べ替えるので、Devin がログインシェルを使うなら門番を飛ばしうる。3000.16.16 では門番を通ることを実機で確かめた）。
- Codex（`codex-review`・`codex-astra`）は `codex exec review --ignore-user-config` で動かす（`-c notify=[]`・`-c project_doc_max_bytes=0` などはそのまま）。この指定では `$CODEX_HOME/config.toml` を読まず、認証はそのまま本物の `CODEX_HOME` を使う（codex 0.171.0 の `codex exec --help`）。実測では、本物の `CODEX_HOME` で既定なら MCP サーバーの子プロセスが 14 個起動するのに対し、指定ありでは 0 個だった。印のファイルを作る MCP サーバーと notify を書いた一時の `CODEX_HOME` でも、指定ありでは印ができず、回答は通常どおり返った。認証の場所と錠（`auth.lock` → `auth.json.lock`）は Codex 自身が使うので、一時の `CODEX_HOME`・リンク・トークンの書き戻しは要らない（トークンの更新の競合や、`CODEX_API_KEY` だけの環境で動かない問題も起きない）。ただし指定ありでは利用者の提供元の設定も無視され、既定の OpenAI に送られる。そこで起動前に本物の `${CODEX_HOME:-$HOME/.codex}/config.toml` を tomllib で読み（`gate.py codex-guard`）、効いている設定（最上位に、`profile` で選んだ `[profiles.<名前>]` を重ねたもの）で `model_provider` が openai 以外か、`openai_base_url`・`chatgpt_base_url`・`forced_chatgpt_workspace_id` があれば、Codex を起動せず `UNAVAILABLE` に理由を残す。提供元を `[model_providers.x]` で定義しているだけ（選んでいない）なら通す。Codex の動く場所から / までのプロジェクトの `.codex/config.toml` も同じ基準で見る（`--ignore-user-config` では、信頼済みのプロジェクトでも読まれないことを codex 0.171.0 で確かめた。信頼の記録が利用者の設定にあるため。それでも、送り先を選んだつもりのリポジトリなので断る。木の中の `.codex/` は別の検査で起動しない）。設定のファイルが 1 つも無ければ python なしで通し、あれば `python3.14`〜`python3.11`、`python3` の順に `import tomllib` が通る最初のもので読む（macOS の `python3` は 3.9 で tomllib が無い）。設定のファイルがあって tomllib のある python が見つからないときは、Codex を起動しない（以前は行の形で控えめに確かめていたが、TOML の書き方（`"model\u005fprovider"` のようなエスケープした鍵・複数行の値など）で読み落としうるので、2026-12-08 の 23 周目の指摘でやめた。設定のファイルがあるなら python 3.11 以上が要る）。効いている設定に `forced_login_method` があるときも起動しない（ログインの方式を縛る設定で、`--ignore-user-config` では無視されるため）。読めない・選んだプロファイルが無いときも起動しない。 認証の保存方式（`cli_auth_credentials_store`）も `--ignore-user-config` では無視され、キーチェーンだけに認証を置いた利用者がログインできなくなるので、利用者の設定の最上位にあれば（file・keyring・auto・ephemeral のどれか）`-c cli_auth_credentials_store="<値>"` で `--local` と branch のどちらの起動にも引き継ぐ。知らない値なら起動しない（codex 0.171.0 で、併せて渡せば効くこと・知らない値はエラーになることを確かめた。claude-env の codex-guard.sh と同じ）。 起動にはさらに `-c 'shell_environment_policy.inherit="core"'`（シェルに渡す環境変数を PATH・HOME などに絞り、利用者の環境の秘密を渡さない）・`-c 'web_search="disabled"'`（ウェブ検索を使わせない）・`--ignore-rules`（利用者とプロジェクトの `.rules` を読ませない）・`--ephemeral`（セッションの記録を残さない）を付ける（`--local` と branch の両方。codex 0.171.0 の `codex exec review --help` にあることを確かめた。2026-12-08 の 23 周目の指摘）。 ChatGPT の連携ツール（`mcp__codex_apps__` の名前空間。gmail・github・google_drive・vercel など 15 種）は `--ignore-user-config` と read-only のサンドボックスでも提示され、Codex 本体が呼ぶのでシェルのサンドボックスの外で動く（レビュー対象に仕込まれた指示でメールの送信や GitHub への書き込みができうる）。そこで `--disable apps`（`-c features.apps=false` と同じ）も付ける（codex 0.171.0 の `exec review` で、無ければ 15 種が提示され、付ければ無くなることを 2026-12-09 に確かめた）。利用者が `skills.config` で無効にしたスキルも `--ignore-user-config` では読み込まれるので、利用者の設定の `skills.config` を `gate.py codex-skills` で TOML の 1 行にし、`-c skills.config=<値>` で引き継ぐ（読めない形なら起動しない。`exec review` で、渡せば無効にしたスキルが一覧から外れることを同じ日に確かめた）。
- 作業コピーの中（大文字小文字を問わない）か、その上の階層の確認（動く場所から / まで、一時フォルダから / まで）で、`plugin.json`・`marketplace.json`・`api_marketplace.json`・`gemini-extension.json`・`.gemini-extension-install.json` という名前のファイル、または `.devin-plugin`・`.claude-plugin`・`.cursor-plugin`・`.codex-plugin` という名前の項目が 1 つでもあれば、Devin を起動せず Codex に切り替える。devin 3000.16.16 の本体には、リポジトリのプラグインを探して読み込む仕組みがある（本体の文字列 `agent-ext/repo-plugins`・`DiscoverRepoPluginsRequest`、探す名前 `.devin-plugin/plugin.json`・`.claude-plugin/plugin.json`・`.cursor-plugin/plugin.json`・`.codex-plugin/plugin.json`・`plugin.json`・`.github/plugin/plugin.json`・`gemini-extension.json`・`.gemini-extension-install.json`、マーケットプレイスの `.claude-plugin/marketplace.json`・`.agents/plugins/marketplace.json`・`.cursor-plugin/marketplace.json`・`.agents/plugins/api_marketplace.json`、探す場所 `.claude`・`.cognition`・`.agents`・`.windsurf`・`.devin`・`.cursor`・`.codex`・`.github`・`.codeium`・`.kiro`）。プラグインからフックと MCP サーバーが入りうり、設定の `read_config_from` で止まる根拠が無いため。このリポジトリ自身も `.claude-plugin/marketplace.json` を持つので、このリポジトリのレビューでは毎回 Codex に切り替わる（Devin は marketplace.json も読むので、受け入れる）。
- Devin は macOS の `sandbox-exec` で包む（`gate.py devin-sandbox`。プロファイルは `(version 1)` `(allow default)` `(deny process-exec)` `(allow process-exec (literal …) …)` と、`(deny lsopen)` `(deny appleevent-send)` `(deny job-creation)`、`(deny signal)` `(allow signal (target same-sandbox))`（許したシェルの `kill` で外のプロセスを止めさせない。2026-12-09 の 34 周目の own-security の指摘）と LaunchServices・Apple Events・ペーストボード・nsurlsessiond・キーチェーンの `mach-lookup` の拒否（launchd が代わりに起動するプロセスには process-exec の拒否が効かず、代わりに通信するデーモンはプロキシを通らないため。28・29 周目の指摘。`mach-lookup` を許可の一覧にする形は、Devin が要るサービスを実測できていないので入れていない） に、`(deny file-write*)` `(allow file-write* (subpath <Devin の一時フォルダ>) …/dev/null・/dev/tty・/dev/fd…)` と `(deny network-outbound)` `(allow network-outbound (remote tcp "*:443") (remote unix-socket (path-literal "/private/var/run/mDNSResponder")))` を足したもの。パスは JSON の文字列としてエスケープし、リンクとその実体の両方を書く）。止まるのは次のもの: 許したほかのプログラムの起動、Devin の一時フォルダ（HOME・TMPDIR・設定・export がある）の外への書き込み、443 の TCP と DNS のほかの通信。許したシェルのリダイレクト（`> ~/.zshenv`）や `/dev/tcp/<host>/80` もここで止まる（2026-12-08 の 21 周目の own-security の指摘。`sandbox-exec` で、外への書き込みと 80 番への接続が `Operation not permitted` になることを確かめた）。`devin auth status`・`devin plugins list` は devin 本体だけを許すプロファイルで包む。レビューの Devin はシェルから門番の git を使うので、本体に加えて、その道に要るものだけを許す: `/bin/bash`（Devin のシェルの道具が使う。3000.16.16 で実測）、`/bin/sh`（門番の git の `#!/bin/sh`。macOS の `/bin/sh` は `/bin/bash` を起動し直す）、門番の git、`/usr/bin/env`、git の本体（`git --exec-path` の git。PATH の git がラッパーだと、包んだ中で起動し直しが止まる）。zsh は許さない。起動の前に、包んだ環境で許したシェルから `git rev-parse --is-inside-work-tree` が門番を通って動くことを確かめ、動かなければ Codex に切り替える。`sandbox-exec` は devin と同じく呼び出し側の `PATH` から探し、無ければ（Linux など）Devin を起動せず Codex に切り替える。本物の devin 3000.16.16 で、絞ったプロファイルのまま通常の経路を通り（認証の確認・プラグインの一覧・`git diff` が動き、回答も通常どおり）、Devin の権限の確認を通った `ls` が `Operation not permitted` で止まることも確かめた（Devin 自身の `--permission-mode normal` の確認だけでは、git 以外のコマンドを止めきれていなかった）。読み取りは、本物の HOME（`~/.ssh`・`~/.aws`・元の作業ツリーの ignore 済みの `.env` など）を `(deny file-read* (subpath "<HOME>"))` で断り、その後ろで要るものだけを許し直す（SBPL は最後に当たった規則が効く）: Devin の一時フォルダ（作業コピー・設定・export・指示のファイル）、認証の写し（一時フォルダの下。署名の ID が devin のプロセスだけ）、作業コピーが借りるオブジェクトの置き場所（alternates の先の `.git/objects`。作業ツリーは読ませない）、HOME の下にあるときの devin の実体のフォルダ・git の本体の置き場所、そこに至る道の途中のリンク（literal）。許した場所の祖先のディレクトリは属性（`file-read-metadata`）だけを許す（git が alternates のパスを正規化するときに祖先をたどる。中身の一覧は読めない）。ASCII の印字可能文字の外、`"`、`\` を含むパスや、HOME そのものかその上を許し直す指定では、プロファイルを作らずに Codex に切り替える（2026-12-08 の 22 周目の own-security の指摘。claude-env と同じ形）。本物の devin 3000.16.16 で、HOME の下のリポジトリをレビューしても通常の経路が通り（`git diff` は門番と alternates を通って動く）、同じプロファイルで元の作業ツリーの `.env` と `~/.zshrc` は `Operation not permitted`、`/etc/hosts` は読めることを確かめた。限界: 本物の HOME の外（`/etc` など）は読める。シェルを許しているので、読めるもの（作業コピー・Devin 自身の認証の値・HOME の外のファイル）は 443 番で Cognition 以外にも送れる。許した git は引数つきで起動できる（Devin の権限の確認と門番の検査が守る）。門番のパスの検査はシェルの組み込み（`cd -P`・`pwd -P`・`[ -L ]`）だけで書き、python の起動は許さない（許すと、シェルの許可を抜けたときに python から拒否の一覧に無い mach サービスやプロセスグループの外へ出られる。リンクは先を確かめられないので、作業コピーの中のものも辿らずに拒む。2026-12-09 の 31 周目の指摘）。フックは `/bin/sh -c` で動くので、プログラムを起動しない処理や、許した git を呼ぶフックは止まらない。名前で断る検査（設定のディレクトリ・プラグインの名前）と設定の `read_config_from` が主な守りで、`sandbox-exec` はそれを補う。
- Devin の一時フォルダ（リンクを解決した実パス）とその祖先に、グループかその他が書き込めるディレクトリか、実行ユーザーでも root でもない人の持ち物のディレクトリ（`install.sh` の置き場所の検査と同じ考え方）があれば、Devin を使わずに Codex に切り替える（共有の `/tmp` などでは、検査と起動の間に他人が `.devin/` を置けるため）。macOS の既定の `TMPDIR`（利用者専用の `/var/folders/...`）では、これまでどおり Devin を使う。
- ログインを確かめた後、同じ隔離した環境（`HOME`・XDG・`PATH` を本番と同じにして `env -i`、動く場所はその `HOME`）で `devin plugins list --process-model in-process`（レビューと同じ in-process の側で一覧を取る）を 30 秒を上限に動かし、標準出力がちょうど `No plugins installed.` で終了コードが 0 のときだけ起動する（標準エラーは比べず、準備の記録に残す）。組織が配る必須のプラグインは、設定で読み込みを切っても読み込まれ、そのフック（`UserPromptSubmit` など）はプロンプト全文を受け取ってコマンドを動かせる。モデルの exec の拒否では止まらないので、入っていれば（一覧を取れないときも）Codex に切り替える。devin 3000.16.16 では、この環境で `No plugins installed.`・終了コード 0 になることを確かめた。
- `devin auth status` を動かす前に、一時フォルダ（空の `HOME` の親）から / までに設定のディレクトリが無いこと、一時フォルダが git の作業ツリーの中に無いことを確かめる（`TMPDIR` が `.devin/` のあるリポジトリの下を指すときに、認証の確認をそこで動かさない）。
- `--local` の未追跡のファイルを写すとき、写し先の途中のディレクトリがコピーの中のリンクなら写さない（コピーを作れないとして切り替える）。
- 起動する前に分かるもの: `--local` で `GIT_INDEX_FILE` が指定されている（Devin のコピーに同じ index を写せない）、`devin` が無い、ログインしていない（認証のファイルが無い、`devin auth status`）、アカウントが個人のプラン（Devin Free・Trial・Pro）と確かめられない（`devin auth status` の `Tier`・`Enterprise`）、設定の組織の ID を読めない、Devin 用の作業コピーを作れない、作業コピーかその親に上の設定のディレクトリがある、作業コピーが別の作業ツリーの中にある、隔離しない実行、比較元が無い、submodule（gitlink）がある、`.gitattributes` に `filter=` がある、`--no-devin`
- 終わってから分かるもの: 非ゼロ終了、タイムアウト、空の出力、export の記録で別のモデルが使われた（エージェントの手の `model_name` の集合が要求したモデル 1 つでない）、export を読めない

切り替えたときの Devin の出力は `<名前>.failed.md`・`.failed.err` に移す（export は出力先に置かないので残らない。モデルの確認の結果は `MODEL` の行に残る）。`gate.py` は `<名前>.md` を結果として読み、`FALLBACK` の行があり、かつ切り替え先の Codex 自身の行（started / UNAVAILABLE / FAILED / ok など）があるときだけ、Devin を未取得にしない（切り替え先の Codex で数える）。`<名前>.failed.md` に段の行があれば（別のモデルで動いた、答えを書いた後に非ゼロで終わった、など）、1 行ずつ `discarded:<名前>` の自動の項目にする（High は BLOCK、Medium / Low は MUST-ADDRESS）。捨てた実行の High を黙って消さないため。Codex も失敗すれば、今までどおり Codex が未取得の項目になる。終了コードは切り替え先の結果で決める（Codex が通れば 0、Codex も失敗するか起動できなければ 1。起動の前に切り替えた場合も同じ）。終わってから切り替えると、その分だけ時間が延びる（最大で Devin の上限 + Codex の上限）。

秘密情報のファイルが差分にあるとき（`--no-codex` と `--no-external` も同じ）は、Devin も Codex も起動せず、切り替えもしない（どちらも外部のモデル）。`UNAVAILABLE devin-review` の未取得の項目になる。

## 10. 差分レビュー（2026-10-12 追加）

### 10.1 何が問題だったか

大きいブランチで周回が収束しなかった。

| 事例 | 規模 | 周回 | 時間 |
|---|---|---|---|
| v3 自身のレビュー（2026-09-23〜24） | 14〜38 ファイル、追加 1,793〜2,528 行 | 11 周 | レビューだけで約 128 分 |
| 別のリポジトリの PR（2026-10） | 22 ファイル、+3,973 行 | 22 周 | 1 周 20〜30 分（直しを含む）、合計 7〜11 時間 |

原因は、毎周ブランチ全体を見直すこと。直すたびに差分が増え、見直すたびに別の角度の指摘が出る。規模による昇格（C 区分）も毎周発動し、own-security の分だけ毎周延びた。

### 10.2 決めたこと

- 差分が `max_files` / `max_added` を超えるブランチでは、前回の記録とつながる 2 周目以降、前回レビューした SHA から HEAD までの差分だけを見る（`run-reviews.sh` が `gate.py plan` で自動選択し、`scope.json` に残す）。
- 差分レビューが片づいたら、最後に 1 回だけ全体を見る。pre-push は全体のレビューを 2 回経ていない差分レビューの記録を通さない（`full_count`）。全体を見るのは最大 2 回になる。
- 深掘り（own-security）も通常のレビューと同じ範囲を見る（2 周目以降は差分、最初と最後は全体）。2 周目以降は、その周の差分の A・B 区分とセキュリティの指摘（D・E）で加わり、規模（C 区分）では加わらない（`escalation-check.sh --no-size`）。
- 1 周目で深掘りが加わったブランチは、最後の全体レビューでも深掘りを必ず加える（`gate.py plan` の `force_escalation`、理由 `F:chain`）。差分の外にある穴を、深掘りの観点でも 1 回見直すため。記録は、この全体レビューを深掘りなしでは受け付けない。
- 記録は、差分レビューの比較元が同じブランチ・同じ起点の前回の記録の `head_sha` で、HEAD の祖先であることを確かめる（チェーン）。つながらなければ全体に戻る。
- 差分レビューは前回より前のコードを見直さないので、前回の未処理の項目を `carry-<ID>` として引き継ぐ。
- 差分が小さいブランチは従来どおり毎回全体（差分レビューの得が小さく、最後の全体の 1 回分だけ損になるため）。

#### 抜け道を塞ぐ決まり（2026-10-12〜13 の /ai-review の指摘から）
差分レビューは「差分しか見ない」ので、記録の側で次を守る。どれも test-gate.sh の 13d・13e で確かめている。
- `full_count` を数えるのは「1 周目の全体」と「差分の周の後の全体」だけ。全体どうしの回し直し（同じ HEAD を含む）では増やさない。差分レビューの記録の後に、同じ HEAD で全体を見た場合は「最後の全体」として数える（本当にブランチ全体を見た run なので）。
- 秘密情報の判定は、差分レビューでもブランチ全体（merge-base から）で行う。判定できなければ Codex を起動しない。
- ブランチ全体が規模の上限を超えたのに、まだ規模による深掘り（または全体の深掘り）をしていなければ、差分レビューの周でも深掘りを求める（理由 `F:size`）。
- 深掘りを求められたのに済ませていない記録とは、チェーンをつながない（次は全体）。
- 結論が block なのに、引き継げる BLOCK の項目（再レビュー済みの fixed を除く）が無い記録の次は、全体レビューにする。記録の側も、その記録につなぐ差分レビューを拒む。差分レビューが引き継ぐのは項目だけなので、差分にすると block が消え、差分で何も出なければ pass で push できてしまう。チェーンは切らない（切ると `chain_escalated`・`full_count` が消え、最後の全体レビューへの深掘りの強制が外れる）（ai-review#5 の 9。test-gate.sh の DD1）。
- 差分レビューでは、差分にそのファイル（削除・名前変更の旧パスを含む。パスは正規化して比べる）が無い fixed を、再レビュー済みにせず open に戻す。
- BLOCK・高リスク・セキュリティの項目を fixed にしたら、次の周は全体で確かめる（差分レビューは「ファイルが差分にあるか」までしか確かめられない）。
- 差分レビューで引き継ぐ accepted は、検証をやり直し、人の承認も外す（理由が差分のどこに依存するかは機械では分からない）。
- 引き継ぐ項目の ID は、今回の項目と重ならないように番号を足す。
- 前回の `head_sha` は、SHA の形で、シェルが祖先を確かめた値と同じときだけ使う。
- Codex の混み合いの回し直しは 1 回だけ。回し直しが空の出力で終われば、空出力の回し直しを重ねずに失敗にする。
- 最後の全体レビューの後は、差分の大きさに関係なく差分レビューで push できる（「全体を見るのは最大 2 回」の意図どおり。レビュアーから、後で大きな機能を足す場合の上限を検討する提案が出ている）。
- 差分に入らず open に戻した項目をまた fixed にしたら、次の周は全体で確かめる。重い項目と合わせ、記録の側でも同じ条件で差分レビューの記録を拒む（run の後に fixed を付けても抜けられない）。
- 規模による深掘りを求める周（`F:size`）は全体を見る（差分だけの深掘りでは、規模の深掘りを済ませた扱いにしない）。
- 引き継いだ項目にも、今の高リスクの決まり（後から足した path ルールを含む）を当てる。
- 新しい項目が無く引き継ぎだけでも、must-address で記録できる。同じ差分レビューの run は記録し直せる（記録に 1 段前の記録を `_previous` として持つ）。

### 10.3 採らなかった案

| 案 | 採らなかった理由 |
|---|---|
| 3 周で打ち切り、以降は BLOCK・High だけ止める | v3 自身の 11 周では、4〜10 周目にも本物の High が出続けた。打ち切ると見逃す |
| Low では push を止めない | 指摘の 26%（74 件中 19 件）の手間は減るが、Low だけが残って周回が増えた周は 0 周。効果が小さいので後回し |
| 差分レビューだけで push を通す | 実測（§10.4）で、差分レビューが見逃した High 4 件のうち 2 件は、その周に変更していないファイルにあった。最後の全体を残す |

### 10.4 実測

v3 自身の 11 周（`~/.claude` のコミット 2379528 → 6c40f36。一直線の履歴）を、2〜11 周目を差分レビューにして再現した（2026-10-12）。通常の 2 本（own-review × Opus 5.5 ‖ codex-review × gpt-6.1-sol）、4 本並列で実行、全体レビュー 1 回を同じ条件で比べた。

| 項目 | 全体レビュー | 差分レビュー |
|---|---|---|
| 1 周の時間（同じ並列条件） | 793 秒（23 ファイル） | 93〜296 秒（平均 231 秒、3〜17 ファイル） |
| 11 周の合計（推定） | 793 秒 × 11 ≒ 145 分 | 全体 2 回 + 差分 10 回 ≒ 65 分（約 55% 減） |

元の 11 周で 2〜10 周目に出た「本物の不具合」の High は 9 件（1 周目の分は、差分レビューでも 1 周目は全体なので除く）。通常の 2 本だけでの結果:

| 結果 | 件数 | 中身 |
|---|---|---|
| 差分レビューで検出 | 5 件 | 4 件は元と同じ周、1 件は 1 周後（段は Low に下がったが MUST-ADDRESS で止まる） |
| 見逃し | 4 件 | 設定の読み込みでの許可リスト迂回（2 周目）、pre-push の json.py の import・--security 単独での記録・再実行時の初回 BLOCK の消失（3 周目） |

- 3 周目の 3 件のうち 2 件（`hooks/pre-push`・`record-gate.sh`）は、3 周目の差分（fc9d9e4..5a068bd）に含まれないファイルにあった。最後の全体レビューで拾う前提の部分。
- 再現の差分レビューは、元の記録に無い P1 を 4 件出した（結論行の上書き、秘密情報の判定の失敗時など）。
- 最後の全体レビューが見逃しを拾えるかは、確かめられない（最終の SHA では修正済みのため）。全体レビューの再現性（毎回違うものを拾う）に頼る部分で、限界として残る。
- 2026-10-12 の初回の集計は、周番号を 1 つずらして照合していた（zsh の配列は 1 始まり）。この表は照合し直した値。

**深掘り込みの再測定（2026-10-12）**: 同じ再現に own-security を足した。差分レビューの周は、その周の差分で判定した条件（A・B 区分、出力のセキュリティの指摘）に当たった 6 周（2・5・6・7・8・9 周目）に加え、最後の全体（6c40f36）にも加えた。

| 項目 | 毎回全体（元の運用） | 差分レビュー |
|---|---|---|
| 深掘りが加わった周 | 11 周すべて（テスト用データの `eval(` などで毎回 B 区分） | 差分レビュー 10 周のうち 6 周 + 最初と最後の全体 |
| 深掘り 1 回の時間 | 312 秒（全体） | 147〜310 秒（差分） |
| 11 周の合計（推定。通常の 2 本 + 深掘り） | (793 + 312) 秒 × 11 ≒ 203 分 | 約 97 分（約 52% 減） |

- 深掘りを足すと、見逃し 4 件のうち 2 件が加わった。設定の読み込みでの許可リスト迂回は 2 周目の深掘りが「要確認」（Medium、止まる）として出し、`--security` 単独での記録は 2 周目の深掘りが 1 周早く強化提案（Low、止まらない）として出した。見逃しは 2 件（pre-push の json.py、再実行時の初回 BLOCK の消失。どちらも 3 周目）。3 周目は、その周の差分にもレビューの出力にもセキュリティの条件が無く、深掘りが加わらなかった。
- 合計: 9 件中、止まる形で検出 6 件、止まらない形で検出 1 件、見逃し 2 件。
- own-security だけが出していた「要確認」4 件のうち、1 件（`.codex/config.toml` の送信先、7 周目）は同じ周に出た。1 件（git の前方一致の許可）は 2 周目に同じ領域の強化提案として出た。2 件（サブエージェントへの権限、`.claude/agents`）は出なかった。
- 最後の全体の深掘りは、新しい指摘を 6 件出した（Codex が読む AGENTS.md、pass のときの pre-push の項目の検査など）。最後の全体で深掘りを加える意味はある。
