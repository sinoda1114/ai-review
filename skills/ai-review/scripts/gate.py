#!/usr/bin/env python3
"""/ai-review v3 のゲート判定の下請け（標準ライブラリのみ。モデル不使用）。

サブコマンド:
  table-check --output <レビュー出力> --files <changed-files.txt>
      自前観点（own-review / own-security）の判定表に、変更ファイルがすべて載っているかを見る。
      載っていないファイルを 1 行ずつ出す（全部あれば何も出さない）。終了コード 0。
  summary --run <run ディレクトリ>
      生出力から機械的に決まる「下限の結論」（floor）、判定表の欠け、--deep の推奨を JSON で出す。
      突合（メインのエージェント）はこの floor より軽い結論を付けられない。
  record --run <dir> --verdict <v> [--items <json>] ...（record-gate.sh から呼ぶ）
      latest.json を組み立てて標準出力に出す。
  resolve --latest <latest.json> --id <ID> ...（resolve-item.sh から呼ぶ）
      MUST-ADDRESS の 1 件の処理（fixed / accepted / 検証結果 / 人の承認）を記録する。
  check --latest <latest.json> --head <sha>
      pre-push と同じ基準で、未処理の項目を数える（テスト・確認用）。

結論の段（DESIGN-v3.md §4）:
  own-review / own-security の結論行 BLOCK / MUST-ADDRESS / PASS をそのまま使う。
  Codex の [P1] は BLOCK 相当、[P2] / [P3] は MUST-ADDRESS 相当。
  Devin の行頭の [High] は BLOCK 相当、[Medium] / [Low] は MUST-ADDRESS 相当。どちらも無く
  「No problems found.」の行があれば PASS、どちらも無い出力は読めないものとして MUST-ADDRESS。
  判定表の欠け（再実行しても埋まらない）と、結論行を読めない出力は MUST-ADDRESS。
  レビュー結果が 1 つも無ければ block。
"""
import argparse
import shlex
import datetime
import json
import os
import re
import sys

LEVEL = {"pass": 0, "must-address": 1, "block": 2}
TIER_LEVEL = {"MUST-ADDRESS": 1, "BLOCK": 2}
TOKEN_TO_VERDICT = {"PASS": "pass", "MUST-ADDRESS": "must-address", "BLOCK": "block"}
SEVERITIES = ("High", "Medium", "Low")

# 出力ファイル名（拡張子なし）= レビュアー名。項目の source はこの名前を "+" でつなぐ。
OWN_REVIEWERS = ("own-review", "own-security", "own-review-fable")
CODEX_REVIEWERS = ("codex-review", "codex-astra")
# Devin CLI（SWE-2.1）。失敗したときは run-reviews.sh が Codex に切り替え、status に FALLBACK の行を残す
DEVIN_REVIEWERS = ("devin-review", "devin-deep")
ALL_REVIEWERS = OWN_REVIEWERS + CODEX_REVIEWERS + DEVIN_REVIEWERS

# 注入型の指摘（外部入力がコマンド・SQL・パス・LDAP・XPath・テンプレート・リダイレクト・
# デシリアライズに届く）を summary から拾う語。人の承認が要る高リスクの判定を、エージェントの
# 申告だけに任せないための下限。拾いすぎは「人に聞く回数が増える」側に倒れるだけなので許容する。
INJECTION_RE = re.compile(
    r"injection|インジェクション|注入|command\s*exec|コマンド実行|os\s*command|"
    r"path\s*traversal|パストラバーサル|ディレクトリトラバーサル|ssti|"
    r"open\s*redirect|オープンリダイレクト|deserializ|デシリアライズ|逆シリアル化",
    re.I,
)
# セキュリティの指摘らしい語。捨てた Devin の出力（本文を読み直せない・切り替え前の）の自動の項目を category=security にして、
# 高リスク（人の承認）と昇格（own-security）の検査に掛けるために使う。書き起こした項目の category を待たずに決める下限なので、
# 拾いすぎは「深掘りと人の承認が増える」側に倒れるだけとして許容する（42 周目の指摘）
SECURITY_WORD_RE = re.compile(
    r"securit|vulnerab|exploit|attack|malicious|untrusted|xss|cross[- ]site|csrf|ssrf|xxe|\brce\b|remote code|"
    r"\bauth|unauthori[sz]|privilege|permission|access control|bypass|credential|secret|password|passwd|\btokens?\b|"
    r"api[ _-]?keys?|leak|sandbox|\bsql\b|\bcrypt|encrypt|signature|\bsession|cookie|\bcors\b|\btls\b|certificate|"
    r"sanitiz|escap|tamper|spoof|redos|denial of service|"
    r"脆弱|攻撃|悪意|認証|認可|権限|秘密|漏|流出|改ざん|なりすまし|迂回|サンドボックス|暗号|署名|トークン|パスワード|クッキー|"
    r"セッション|エスケープ|無害化",
    re.I,
)


def security_words(text):
    """文章にセキュリティの指摘らしい語（SECURITY_WORD_RE・INJECTION_RE）があるか。行は上限の長さで切って見る"""
    return any(SECURITY_WORD_RE.search(l[:2000]) or INJECTION_RE.search(l[:2000]) for l in str(text).splitlines())


# 出力先の語。単独では拾いすぎる（「SQL の結果が空のとき」など）ので、区分がセキュリティの項目にだけ使う

def die(msg, code=1):
    print(safe(msg), file=sys.stderr)
    sys.exit(code)


CATEGORY_ALIASES = {"security": "security", "セキュリティ": "security",
                    "correctness": "correctness", "正しさ": "correctness",
                    "design": "design", "設計": "design"}


def safe(s):
    """端末へ出す前に制御文字（タブ・改行は残す。C1 も含む）を ? にする。エスケープシーケンスを効かせない。"""
    return "".join("?" if (ord(c) < 32 and c not in "\t\n") or 127 <= ord(c) < 160 else c for c in str(s))


def now():
    return datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def _open_regular_nofollow(path, flags=os.O_RDONLY):
    """リンクを辿らずに開き、普通のファイルであることを確かめた fd を返す（Devin が書ける場所のファイルを、サンドボックスの外の
    後処理が読み書きするときに使う。リンクや FIFO なら OSError）"""
    fd = os.open(path, flags | os.O_NOFOLLOW | getattr(os, "O_NONBLOCK", 0))
    try:
        import stat
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("not a regular file: %s" % path)
    except BaseException:
        os.close(fd)
        raise
    return fd


def _read_nofollow(path, errors="surrogateescape"):
    with os.fdopen(_open_regular_nofollow(path), encoding="utf-8", errors=errors) as f:
        return f.read()


# ---------------------------------------------------------------- 判定表の検査

def _unwrap(c):
    """前後で対になった装飾（**x**、`x`、_x_ など）だけを外す。_worker.js の _ は残す。"""
    c = c.strip()
    changed = True
    while changed:
        changed = False
        for d in ("**", "__", "`", "*", "_"):
            if len(c) > 2 * len(d) and c.startswith(d) and c.endswith(d):
                c = c[len(d):-len(d)].strip()
                changed = True
    return c


def _clean_cell(c):
    c = c.strip()
    m = re.match(r"^\[([^\]]+)\]\([^)]*\)$", c)  # [path](path) の形
    if m:
        c = m.group(1)
    c = _unwrap(c)
    c = re.sub(r"^\./", "", c)
    c = re.sub(r":\d+(-\d+)?$", "", c)  # path:12 の形
    return _unwrap(c)


def _strip_root(f):
    """隔離 worktree や本体の絶対パスを外す。"""
    if f.startswith("/"):
        m = re.match(r"^.*?/ai-review-wt\.[^/]+/(.*)$", f) or \
            re.match(r"^.*?/ai-review-devin\.[^/]+/ai-review-copy\.[^/]+/(.*)$", f)   # Devin の使い捨てのコピー
        if m:
            f = m.group(1)
        else:
            root = os.getcwd().rstrip("/") + "/"
            if f.startswith(root):
                f = f[len(root):]
    return f


def _repo_path(f):
    """項目の file をリポジトリからの相対パスにする（./、隔離 worktree や本体の絶対パスを外す）。"""
    return _strip_root(_clean_cell(f or ""))


def _in_tree(rev, path):
    """path が rev の木にあるか。git が失敗したら None（呼び出し側は「分からない」を安全な側に倒す）"""
    if not (isinstance(rev, str) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", rev)):
        return None  # 記録から読んだ値なので、SHA の形でなければ git に渡さない
    if "\0" in path:
        return False  # NUL を含む名前のファイルは作れない
    import subprocess
    try:
        r = subprocess.run(["git", "--literal-pathspecs", "ls-tree", "-z", "--full-tree", "--name-only", rev, "--", path],
                           capture_output=True)
    except (OSError, ValueError):
        return None
    if r.returncode != 0:
        return None
    return path.encode("utf-8", "surrogateescape") in r.stdout.split(b"\0")


def _in_diff(f, changed, item_head):
    """項目の file が、差分の一覧（git が出した生のパスの集合）にあるか。
    項目が指すファイルを、項目を最初に記録したときの木（item_head）で 1 つに決めてから比べる。整形しない形
    （絶対パスと ./ だけ外す）がその木にあればそれ、無ければ整形（空白・:行番号・装飾を外す）した形。
    整形した形と整形しない形の両方で比べると、変わった名前のファイル（`n8.js:12`）を足したり、それに付いた
    fixed を `n8.js` の変更で片づけたりして、確かめていない fixed を再レビュー済みにできる（ai-review#5 の 8）。
    git で決められなければ一致にしない（fixed は open に戻る）"""
    f = f or ""
    raw = re.sub(r"^\./", "", _strip_root(f))
    exists = _in_tree(item_head, raw)
    if exists is None:
        return False
    return (raw if exists else _repo_path(f)) in changed


def _table_lines(text):
    """判定表の行を返す。「判定表」を含む見出しがあれば、その節の表だけ。無ければ出力中のすべての表。
    攻撃面の一覧など別の表の 1 列目にパスがあっても、判定表に載ったことにしないため。"""
    lines = text.splitlines()
    heads = [i for i, l in enumerate(lines) if re.match(r"^\s*#{1,6}\s.*判定表", l)]
    if heads:
        body = []
        for i in heads:
            for l in lines[i + 1:]:
                if re.match(r"^\s*#{1,6}\s", l):
                    break
                body.append(l)
        return [l.strip() for l in body if l.strip().startswith("|") and l.strip().count("|") >= 3]
    # 見出しが無ければ、ヘッダ行の 1 列目が「ファイル」の表だけ（攻撃面の一覧などの表を判定表と数えない）
    out, in_table = [], False
    for l in lines:
        s = l.strip()
        if not (s.startswith("|") and s.count("|") >= 3):
            in_table = False
            continue
        if not in_table:
            in_table = True
            use = _clean_cell(s.strip("|").split("|")[0]) == "ファイル"
        if use:
            out.append(s)
    return out


def table_paths(text):
    """判定表の 1 列目を集める（見出し行・区切り行も入るが、照合で無害）。"""
    cells = set()
    for s in _table_lines(text):
        first = s.strip("|").split("|")[0]
        c = _clean_cell(first)
        if c:
            cells.add(c)
    return cells


def missing_files(text, files):
    """判定表に載っていない変更ファイルを返す。完全なパスで照合し、末尾だけの一致
    （例 index.js）は、変更ファイルの中で候補がちょうど 1 つに決まるときだけ認める。"""
    files = [f.strip() for f in files if f.strip()]
    covered = set()
    for c in table_paths(text):
        if c in files:
            covered.add(c)
            continue
        cand = [f for f in files if f.endswith("/" + c) or c.endswith("/" + f)]
        if len(cand) == 1:
            covered.add(cand[0])
    return [f for f in files if f not in covered]


def cmd_table_check(a):
    files = [l for l in read(a.files).splitlines() if l.strip()]
    for f in missing_files(read(a.output), files):
        print(f)


# ---------------------------------------------------------------- 結論の読み取り

_TOK = re.compile(r"(?<![A-Z-])(BLOCK|MUST-ADDRESS|PASS)(?![A-Z-])")
# プロンプトが最後の行に書かせる機械用の行（「VERDICT: BLOCK」）
_VERDICT = re.compile(r"^\s*[*`]*VERDICT\s*[:：]\s*[*`]*(BLOCK|MUST-ADDRESS|PASS)[*`]*\s*$")
_HEADING = re.compile(r"^\s*#{1,6}\s")
# 結論の節の見出し: 中身が「結論」だけ（番号・括弧書き・コロンは可）。「### 1. 結論の読み取りが…」は含めない
_CONCLUSION_HEADING = re.compile(r"^\s*#{1,6}\s*(?:[\d.]+\s*)?[*`]*結論[*`]*\s*(?:[（(:：].*)?$")


def _heaviest(ts):
    return max(ts, key=lambda t: LEVEL[TOKEN_TO_VERDICT[t]])


def _split_fences(lines):
    """``` / ~~~ のフェンスの外の行と中の行を、1 つの規則で分ける（開いた種類の印でだけ閉じる。中にある別の種類の印は
    中の行）。閉じていないフェンスがあれば、全体を外とみなし、中は空にする（後ろの VERDICT や [P1] を落とさない）。
    外と中のどちらにも入らない行を作らない"""
    out, ins, fence = [], [], None
    for l in lines:
        m = re.match(r"^\s*(```|~~~)", l)
        if m:
            if fence is None:
                fence = m.group(1)
                continue
            if fence == m.group(1):
                fence = None
                continue
        (ins if fence else out).append(l)
    if fence is not None:
        return list(lines), []
    return out, ins


def _strip_fences(lines):
    """``` / ~~~ で囲まれた範囲を除く（引用したコードの中の「## 結論」や語を読まない）。
    閉じていないフェンスがあれば、除かずに全体を読む（止める側に倒す）"""
    return _split_fences(lines)[0]


def own_conclusion(text):
    """自前観点の結論を読む。読めなければ None。
    1. 最後の空でない行が「VERDICT: X」ならそれ。
    2. 無ければ、「結論」の見出し（4.4 結論 など）の節（次の見出しまで）にある語すべてで最も重いもの。
    3. 見出しも無ければ、「結論」を含む行の語で最も重いもの。
    2・3 は言い回し（否定文、基準の書き写し、表）を解釈しない。読み違えるなら止める側に倒す。"""
    lines = _strip_fences(list(text.splitlines()))
    # VERDICT 行は最後の空でない行だけを読む（本文の途中で引用された「VERDICT: PASS」を採らない）
    tail = [l for l in lines if l.strip()][-1:] 
    m = _VERDICT.match(tail[0]) if tail else None
    if m:
        return m.group(1)
    toks = []
    for i, l in enumerate(lines):
        if _CONCLUSION_HEADING.match(l):
            for x in lines[i + 1:]:
                if _HEADING.match(x):
                    break
                toks += _TOK.findall(x)
    if not toks:
        toks = [t for l in lines if "結論" in l for t in _TOK.findall(l)]
    return _heaviest(toks) if toks else None


# 行頭（箇条書き・番号・見出しの記号と装飾の後）の優先度。実測の形は「- [P1] …」だが、「- **[P1]**」「1. [P2]」
# 「- **P1** …」「- P1: …」も同じ優先度として数える（形がずれても軽い側に落とさない）
_CODEX_ITEM = re.compile(r"^\s*(?:[-*+]|\d+[.)]|#{1,6})?\s*[*_`]*[\[(]?P([0-3])\b")


def codex_levels(text):
    """行頭の優先度だけを数える（本文の途中・コードフェンスの中で引用された [P1] は数えない）。"""
    p = {k: 0 for k in range(4)}
    for l in _strip_fences(text.splitlines()):
        m = _CODEX_ITEM.match(l)
        if m:
            p[int(m.group(1))] += 1
    # P0 は Codex の最上位（P1 より重い）。BLOCK 相当に含める
    return {"P1": p[0] + p[1], "P2": p[2], "P3": p[3]}


# Devin には出力の形だけを指定している（行頭に [High] / [Medium] / [Low]、無ければ「No problems found.」の 1 行）。
# 形がずれても軽い側に落とさないよう、行頭（表の先頭のセル・引用の > ・箇条書き・番号・見出しの後ろを含む）の
# [High]、(High)、**High**、High:、Severity: High を数える。大文字小文字は問わない
_SEV = r"(?P<s>high|medium|low)"
_DEVIN_PREFIX = re.compile(r"^\s*(?:\|\s*)?(?:>\s*)*(?:(?:[-*+]|\d+[.)]|#{1,6})\s+)?")
_DEVIN_FORMS = [
    re.compile(r"^[*_`]*\[" + _SEV + r"\]", re.I),
    re.compile(r"^[*_`]*\(" + _SEV + r"\)", re.I),
    re.compile(r"^(?P<d>\*\*|__)" + _SEV + r"(?P=d)", re.I),
    re.compile(r"^[*_`]*" + _SEV + r"[*_`]*\s*[:：]", re.I),
    re.compile(r"^[*_`]*severity[*_`]*\s*[:：][\s*_`\[(]*" + _SEV + r"\b", re.I),
]
# 表の先頭のセルが段だけ（| High | path | … |）
_DEVIN_CELL = re.compile(r"^\s*\|\s*[*_`\[(]*" + _SEV + r"[*_`\])]*\s*\|", re.I)
# 段の付け方に見える語（行の途中でも）。これがあるのに上の形の行が 1 つも無ければ、読めない出力にする
_DEVIN_LOOSE = re.compile(r"\[(?P<a>high|medium|low)\]|\((?P<b>high|medium|low)\)|\*\*(?P<c>high|medium|low)\*\*|"
                          r"severity\s*[:：]\s*\W*(?P<d>high|medium|low)\b|"
                          r"\b(?P<e>high|medium|low)\s*[*_`]*\s*[:：](?!\s*[*_`]*\s*(?:0|none|n/?a)\b)|"
                          # 表の 2 列目以降のセルの段（| app.py:12 | High | … |）と、コロンの無い「severity High」
                          r"\|\s*[*_`\[(]*(?P<f>high|medium|low)[*_`\])]*\s*\||"
                          r"severity\s+[*_`\[(]*(?P<g>high|medium|low)\b|"
                          # High に寄せる語（Critical・Blocker・P0・P1）
                          r"(?P<h>\[(?:critical|blocker|p0|p1)\]|\((?:critical|blocker|p0|p1)\)|\*\*(?:critical|blocker|p0|p1)\*\*|"
                          r"\b(?:critical|blocker)\s*[*_`]*\s*[:：](?!\s*[*_`]*\s*(?:0|none|n/?a)\b))", re.I)


# 段の行の後ろ（理由の部分）で数える段の語。散文の「high:」や位置（config/high:12）は数えない。
# High に寄せる語（Critical・Blocker・P0・P1）の括弧・太字も数える（行頭が [Medium] でも、同じ行の [Critical] を落とさない）
_DEVIN_LOOSE_TAG = re.compile(r"\[(high|medium|low|critical|blocker|p0|p1)\]|\((high|medium|low|critical|blocker|p0|p1)\)|"
                              r"\*\*(high|medium|low|critical|blocker|p0|p1)\*\*", re.I)
_DEVIN_HIGH_WORDS = ("high", "critical", "blocker", "p0", "p1")


# インラインコード（`…`）。理由の中で段の語を引用しただけ（`[High]` というタグ…）は数えない
_DEVIN_CODE_SPAN = re.compile(r"(`+)(?!`).*?(?<!`)\1(?!`)")


def _devin_unquote(t):
    return _DEVIN_CODE_SPAN.sub(" ", t)


def _devin_loose_tag(tail):
    """段の行の後ろの部分から、先頭の位置（path:line）と引用を外して、括弧・太字の段の語を探す"""
    r = _devin_head_loc(tail)
    # 外した位置の部分に段の印があれば、外さずに全体を見る（理由の文を位置として飲み込んだとき）。ただし空白の無い
    # パス（app/[high]/page.tsx:12 のような確定した位置）は、括弧が段に見えても位置として外す
    if r and (not re.search(r"\s", r[0]) or not _DEVIN_LOOSE_TAG.search(_devin_unquote(tail[:r[2]]))):
        tail = tail[r[2]:]
    tail = _devin_unquote(tail)
    found = high = False
    for mm in _DEVIN_LOOSE_TAG.finditer(tail):
        found = True
        if (mm.group(1) or mm.group(2) or mm.group(3)).lower() in _DEVIN_HIGH_WORDS:
            high = True
    return found, high


# 見出しで段を分けた形（### High、### High Severity Issues）と、行頭の「High severity: …」。
# 読める段の行ではないが、段の付け方なので読めない形の段として数える（High なら BLOCK）
_DEVIN_HEADING = re.compile(r"^\s*#{1,6}\s+[*_`\[(]*(high|medium|low|critical|blocker|p0|p1)(?![-\w])", re.I)
# 見出しの行（段の語の有無を問わない。見出しの段は、次の見出しまでの位置付きの行に効かせる）
_DEVIN_ANY_HEADING = re.compile(r"^\s*#{1,6}\s")
# 段の無い位置付きの行の、High に寄せる単語（形を問わない。インラインコードと位置を外してから見る）。
# 形がずれても軽い側に落とさないための規則で、誤って High にする側に倒れるのはかまわない
_DEVIN_HIGH_WORD = re.compile(r"\b(?:high|critical|blocker|p0|p1)\b", re.I)


# 明示の重大度の書き方（Severity: High・Risk: High.・**Priority**: Critical・high-severity など）。段の行の形でなくても、
# 他の段の行や「No problems found.」と混ざっていても High として数える
_DEVIN_EXPLICIT_HIGH = re.compile(
    r"\b(?:severity|risk|priority)[*_`\s]*[:=：][*_`\s]*(?:high|critical|p0|p1)\b"
    r"|\bimpact[*_`\s]*[:=：][*_`\s]*(?:high|critical)\b(?![ \t]+[A-Za-z])"
    r"|\b(?:high|critical)[\s-]+(?:severity|risk|priority)\b", re.I)
# 段の行の後ろ（理由の文）では、ラベルの形（Risk: High・Severity: Critical）だけを明示の High にする。理由の文の
# 「this is a high-risk operation」を数えると、[Low] 1 件で BLOCK になる（30 周目の指摘）
_DEVIN_EXPLICIT_HIGH_LABEL = re.compile(
    r"\b(?:severity|risk|priority)[*_`\s]*[:=：][*_`\s]*(?:high|critical|p0|p1)\b"   # Priority: P1 も（48 周目の指摘）
    # Impact は、値の後ろに説明が続く（Impact: high CPU usage）なら段のラベルにしない（49 周目の指摘）
    r"|\bimpact[*_`\s]*[:=：][*_`\s]*(?:high|critical)\b(?![ \t]+[A-Za-z])", re.I)
# 打ち消しの言い方（no high-severity issues・not any high-risk changes）。否定の語が直前の数語にあれば明示の High にしない。
# 範囲の言い方は、High の直前に続けて書いたもの（focused on the high-risk areas）だけを打ち消しにする。any・on the のような
# 否定でない語は打ち消しにしない（any unauthenticated user, high severity を数える。2026-12-09 の 27 周目の指摘）
# 否定の語と High の間に置けるのは、限定の語（any・other など）だけ（No CSRF token on this form, high severity のように
# 名詞やカンマが挟まる文は打ち消しにしない。2026-12-09 の 28 周目の指摘）
_DEVIN_NEGATION = re.compile(r"\b(?:no|not|none|without|zero|nothing|never)\s+"
                             r"(?:(?:any|other|further|real|significant|major|obvious|remaining)\s+)?$"
                             r"|\bfocus(?:ed|ing)?\s+on(?:\s+the)?\s*$", re.I)


def _devin_explicit_high(l, label_only=False):
    """行（段の行なら段の後ろ）に、打ち消されていない明示の重大度の High があるか。インラインコード（`risk: high` など、
    設定や表示の引用）は数えない。label_only なら、ラベルの形（Risk: High）だけを数える（段の行の後ろ）"""
    # 位置（path:line）も外す（src/high-risk/policy.py:12 のディレクトリ名を重大度にしない。29 周目の指摘）
    l = _DEVIN_LOC_BARE.sub(" ", _DEVIN_LOC.sub(" ", _devin_unquote(l)))
    for m in (_DEVIN_EXPLICIT_HIGH_LABEL if label_only else _DEVIN_EXPLICIT_HIGH).finditer(l):
        if m.group(0)[:1].lower() in "hc" and _DEVIN_NEGATION.search(l[:m.start()]):
            continue
        return True
    return False


def _devin_high_word(l):
    """段の無い位置付きの行に、High に寄せる単語があるか"""
    return bool(_DEVIN_HIGH_WORD.search(_DEVIN_LOC_BARE.sub(" ", _DEVIN_LOC.sub(" ", _devin_unquote(l)))))
_DEVIN_SEV_WORD = re.compile(r"^[*_`\[(]*(high|medium|low)[*_`\])]*\s+severity\b", re.I)


def _devin_heading_sev(l):
    m = _DEVIN_HEADING.match(l)
    if not m:
        m = _DEVIN_SEV_WORD.match(l[_DEVIN_PREFIX.match(l).end():])
    if not m:
        return None
    w = m.group(1).lower()
    return "high" if w in _DEVIN_HIGH_WORDS else w


def _devin_loose(l):
    """行の中の段に見える語。(見つかったか, その中に high があるか)。
    引用（`…`）と位置（levels/high:12 のような path:line）は外してから見る"""
    found = high = False
    l = _DEVIN_LOC.sub(" ", _devin_unquote(l))
    for m in _DEVIN_LOOSE.finditer(l):
        found = True
        if m.group("h") or (m.group("a") or m.group("b") or m.group("c") or m.group("d") or m.group("e")
                            or m.group("f") or m.group("g") or "").lower() == "high":
            high = True
    return found, high
_DEVIN_NONE = re.compile(r"^\s*[*_`>]*\s*No problems found\.?\s*[*_`]*\s*$", re.I)
# 段の後ろが件数・none だけの行は集計の行で、指摘ではない（- High: 0、**Low:** none、| High | 0 |）
# （- High: 0 issues、- Medium: None found、- Low: 0 findings。「no input validation …」のような指摘は集計にしない）
_DEVIN_SUMMARY = re.compile(r"(?:\d+|none|n/?a|nothing|zero|no)"
                            r"(?:\s+(?:issues?|problems?|findings?|items?|found|identified|reported|detected))*\.?", re.I)
# High に寄せる段の語の集計の行（Critical: 1 finding、| P1 | 2 |）の頭。後ろが件数だけのときだけ集計の行にする
# （Critical: 0-length buffer … は指摘の行。32 周目の指摘）
_DEVIN_HIGH_COUNT_HEAD = re.compile(r"^[\s*_`|#>-]*(?:\d+[.)]\s+)?[\s*_`]*(critical|blocker|p0|p1)\b[*_`\])]*\s*[:：|]", re.I)
# 明示の重大度の集計の行（| Severity: High | 0 findings |・- Severity: High: 0 issues）の頭（32 周目の指摘）
_DEVIN_EXPLICIT_ROW = re.compile(r"^[\s*_`|#>-]*(?:severity|risk|priority|impact)[*_`\s]*[:=：][*_`\s]*(?:high|critical|p0|p1)\b"
                                 r"[*_`\])]*\s*[:：|—–-]", re.I)
_DEVIN_SUMMARY_STRIP = " \t*_`:：|-—–"
# 1 行の長さの上限（位置の正規表現が長い行で詰まらないように。指摘の行はこれより十分短い）
_DEVIN_MAX_LINE = 2000
_DEVIN_LOC = re.compile(r"([\w./@+-]+\.[\w]+|[\w./@+-]+/[\w.@+-]+):(\d+)")
# 拡張子もスラッシュも無いファイル名（Dockerfile:12、Makefile:3）。上で見つからないときだけ使う
# 箇条書き（字下げを含む）。段の見出しの下の、位置も段も無い指摘に使う（39 周目の指摘）。段の行の子（字下げの深い
# Suggestion など）は、呼び出し側が _devin_item_indent で外す（40 周目の指摘）
_DEVIN_TOP_ITEM = re.compile(r"^[ \t]*(?:[-*+]|\d+[.)])\s+\S")
# 「無し」だけの箇条書き（- None・- N/A・- No issues found.・- なし）。見出しの下でも指摘に数えない
_DEVIN_EMPTY_ITEM = re.compile(r"^[ \t]*(?:[-*+]|\d+[.)])\s+[*_`]*\s*(?:none|n/?a|nothing|no (?:issues|findings|problems)(?: found)?|なし)\.?\s*[*_`]*\s*$", re.I)
_DEVIN_LOC_BARE = re.compile(r"(?<![\w./@+-])([A-Za-z_][\w@+-]*):(\d+)\b")


def _devin_indent(l):
    """行頭の字下げの幅（タブは 4 文字に数える）"""
    w = 0
    for ch in l:
        if ch == " ":
            w += 1
        elif ch == "\t":
            w += 4
        else:
            break
    return w


def _devin_child_item(l, parent):
    """段の見出しの下の箇条書きが、直前の指摘（段の行か、数えた箇条書き。字下げの幅が parent）の子か"""
    return parent is not None and _devin_indent(l) > parent


def _devin_is_summary(tail):
    return bool(_DEVIN_SUMMARY.fullmatch(tail.strip(_DEVIN_SUMMARY_STRIP)))


def _devin_row_count(head, l, digits_only):
    """head（集計の行の頭の正規表現）に当たり、後ろが件数だけの行なら件数。そうでなければ None。
    digits_only なら、件数が数字のときだけ集計の行にする（none・no は 0 として数えない）"""
    m = head.match(l)
    if not m:
        return None
    tail = l[m.end():]
    if not _devin_is_summary(tail):
        return None
    d = re.match(r"\d+", tail.strip(_DEVIN_SUMMARY_STRIP))
    if d:
        return int(d.group())
    return None if digits_only else 0


def _devin_high_count(l):
    """Critical・Blocker・P0・P1 の集計の行（Critical: 1 finding・| P1 | 2 |・Critical: none）なら件数、そうでなければ None"""
    return _devin_row_count(_DEVIN_HIGH_COUNT_HEAD, l, False)


def _devin_high_label(l):
    """行頭が Critical・Blocker・P0・P1 のラベル（P1: The service stops …）で、集計の行でない指摘か（位置の有無を問わない。
    33 周目の指摘）"""
    return bool(_DEVIN_HIGH_COUNT_HEAD.match(l)) and _devin_high_count(l) is None


# 段の語だけの、まとまりの見出し（**High Issues**・🔴 High・High (2):・Critical findings —）。# の無い見出しも、
# 次の位置付きの行に段を効かせる（33 周目の指摘）
_DEVIN_GROUP_LABEL = re.compile(
    r"^\s*(?:>\s*)*(?:[-*+]\s+)?(?:[^\w\s*_`]+\s*)?[*_`]*\s*(high|medium|low|critical|blocker|p0|p1)"
    r"(?:\s+(?:issues?|findings?|severity|priority|problems?|risks?))*\s*(?:\(\d+\))?\s*[*_`]*\s*[:：—–-]?\s*[*_`]*\s*$", re.I)
# 「無し」だけの行（- None.・(none)・None found・No high-severity issues found.・なし）。段の見出しの下の中身に数えない
_DEVIN_EMPTY_LINE = re.compile(
    r"^[\s>*_`(\[-]*(?:(?:[-*+]|\d+[.)])\s+)?[*_`(\[]*\s*"
    r"(?:none|n/?a|nothing|なし|no(?:\s+[\w-]+){0,3}?\s+(?:issues?|findings?|problems?|vulnerabilities|risks?))"
    r"(?:\s+(?:were\s+)?(?:found|identified|reported|detected))?\s*[.!]?\s*[*_`)\]]*\s*\.?\s*$", re.I)


def _devin_empty_item(l):
    """「無し」だけの箇条書きか（- None.・- No high-severity issues found.・1. No issues were found.）。段の見出しの下でも
    指摘に数えない。見出しの中身の判定（_devin_high_section）と同じ広さで見る（42 周目の指摘）"""
    return bool(_DEVIN_EMPTY_ITEM.match(l) or _DEVIN_EMPTY_LINE.match(l))


# 区切りだけの行（---・***・| --- |）
_DEVIN_RULE_LINE = re.compile(r"^[\s\-*_=|:]+$")


def _devin_heading_level(l):
    """# の見出しの深さ（# の数）。# の見出しでなければ 0"""
    m = re.match(r"^\s*(#{1,6})\s", l)
    return len(m.group(1)) if m else 0


def _devin_sub_heading(l, level):
    """段の見出し（深さ level）の下の、段の無いより深い # の見出し（## High の下の ### 指摘の名前）か。
    親の段を引き継ぐ（44 周目の指摘）。level が 0（# の無いまとまりの見出し）なら引き継がない"""
    d = _devin_heading_level(l)
    # 「無し」だけの小見出し（### No issues found）は中身ではない（47 周目の指摘）
    return bool(level) and d > level and not _devin_heading_sev(l) and not _devin_group_label(l) \
        and not _devin_empty_item(re.sub(r"^\s*#{1,6}\s*", "", l))


# 段の語の無い、指摘の一覧の見出し（## Findings・## Issues Found）。Medium・Low と同じく、下の文章を指摘に数える（48 周目の指摘）
# 太字だけの見出し（**Findings**）も同じに扱う（49 周目の指摘）
_DEVIN_FINDINGS_HEAD = re.compile(r"^\s*(?:#{1,6}\s+)?[*_`]*\s*(?:findings?|issues?|problems?|bugs?)(?:\s+(?:found|identified))?"
                                  r"\s*[*_`]*\s*[:：]?\s*[*_`]*\s*$", re.I)


def _devin_high_section(lines, levels=("high",)):
    """段の語だけの High の見出し（levels で Medium・Low の見出しも見られる）（## High Severity Findings・**High Issues**。件数 0 は除く）の下に、中身があるか。
    中身に数えないもの: 空行・区切り・「無し」だけの行・集計の行・段の行（その段で数える）とその続き（字下げの深い子と、
    空行までの地の文）。見出しそのものは指摘に数えない（41 周目の指摘）"""
    pending = False
    plevel = 0       # High の見出しの深さ
    finding = None   # 直前の段の行の字下げの幅
    cont = False     # 段の行の直後の、空行までの続き
    # Medium・Low の見出しは、位置も段も無い文章だけを見る（箇条書き・位置の行・小見出しは本体の数え方がその段で数える。
    # 45 周目の指摘）
    prose_only = "high" not in levels
    sub = False      # Medium・Low の見出しの下の小見出しで、下にまだ中身（段の行・位置・箇条書き・「無し」）が無い
    for raw in lines:
        l = raw[:_DEVIN_MAX_LINE]
        if pending and _devin_sub_heading(l, plevel):
            if prose_only:
                # 小見出しだけで書いた指摘は、下に中身が無ければ読めない形の指摘に数える（小見出しの名前が「無し」なら
                # 数えない。46 周目の指摘）
                if sub:
                    return True
                sub = not _devin_empty_item(re.sub(r"^\s*#{1,6}\s*", "", l))
                finding, cont = None, False
                continue
            return True   # High の見出しの下の小見出し（### 指摘の名前）は、それ自体が High の中身（44 周目の指摘）
        if _DEVIN_ANY_HEADING.match(l) or _devin_group_label(l) or _DEVIN_FINDINGS_HEAD.match(l):
            if sub:
                return True
            g = _devin_group_label(l) or _devin_heading_sev(l) or ("findings" if _DEVIN_FINDINGS_HEAD.match(l) else None)
            pending = g in levels and _devin_label_count(l) != 0
            plevel = _devin_heading_level(l)
            finding, cont = None, False
            continue
        if not l.strip():
            cont = False
            continue
        if not pending:
            continue
        sev, summary, _ = devin_line_info(l)
        if sub and not _DEVIN_RULE_LINE.match(l):
            sub = False   # 小見出しの下の中身は、ほかの行と同じに見る
        if sev:
            finding, cont = _devin_indent(l), True
            continue
        if summary or _DEVIN_EMPTY_LINE.match(l) or _DEVIN_NONE.match(l) or _DEVIN_RULE_LINE.match(l):
            continue
        if finding is not None and _devin_indent(l) > finding:
            continue
        if cont and not _DEVIN_TOP_ITEM.match(l):
            continue
        if prose_only and (_DEVIN_TOP_ITEM.match(l) or _DEVIN_LOC.search(l) or _DEVIN_LOC_BARE.search(l)):
            continue
        return True
    return sub


# 見出しの末尾の件数（## High Severity Findings (0)・**High Issues (2)**・### Critical: 0）
_DEVIN_LABEL_COUNT = re.compile(r"(?:\(\s*(\d+)\s*\)|[:：]\s*(\d+))\s*[*_`]*\s*[:：]?\s*[*_`]*\s*$")


def _devin_label_count(l):
    """見出しの末尾に件数があればその数、無ければ None（件数 0 の見出しは段に数えない。34 周目の指摘）"""
    m = _DEVIN_LABEL_COUNT.search(l)
    if not m:
        return None
    return int(m.group(1) or m.group(2))


def _devin_group_label(l):
    """まとまりの見出しなら high / medium / low、そうでなければ None"""
    m = _DEVIN_GROUP_LABEL.match(l)
    if not m:
        return None
    w = m.group(1).lower()
    return "high" if w in _DEVIN_HIGH_WORDS else w


def _devin_explicit_count(l):
    """明示の重大度の集計の行（| Severity: High | 0 findings |）なら件数、そうでなければ None"""
    return _devin_row_count(_DEVIN_EXPLICIT_ROW, l, False)


def devin_line_info(l):
    """行頭の段を読む。(段 or None, 集計の行か, 段の後ろの残り) を返す。
    段の語だけの見出し（## High:・**High**・High:）は指摘ではなく、まとまりの見出しとして扱う（下の中身で数える。
    「- None.」だけの High の見出しを、具体的な High の指摘にしない。43 周目の指摘）"""
    if _devin_group_label(l):
        return None, False, l
    m = _DEVIN_CELL.match(l)
    if m:
        tail = l[m.end():]
        if _devin_is_summary(tail):
            return None, True, tail
        return m.group("s").capitalize(), False, tail
    rest = l[_DEVIN_PREFIX.match(l).end():]
    for r in _DEVIN_FORMS:
        m = r.match(rest)
        if m:
            tail = rest[m.end():]
            if _devin_is_summary(tail):
                return None, True, tail
            return m.group("s").capitalize(), False, tail
    return None, False, l


def devin_line_severity(l):
    """行頭が段の形なら High / Medium / Low、そうでなければ None（集計の行も None）"""
    return devin_line_info(l)[0]


# パスには括弧を含みうる（src/auth/[id]/page.tsx、app/(group)/page.tsx）。先頭の ( と [ は、位置を括った書き方として外す
# 行番号の後ろが「.js」や語の文字に続くなら、ファイル名の途中（foo:1.js:10）として、パスを先へ延ばす（48 周目の指摘）
_DEVIN_LOC_AT = re.compile(r"([^\s`*|]+?):(\d+)(?!\.?\w)")
# 段の直後の、空白を含むパス（src/auth/role checks.py:42）。スラッシュを含むときだけ使う
# （「SQL injection in app.py:11」のような理由の文をパスにしない）
_DEVIN_LOC_AT_SP = re.compile(r"([^`*|\n]{1,300}?):(\d+)(?!\.?\w)")   # 行番号の終わりは _DEVIN_LOC_AT と同じ（49 周目の指摘）
# 先頭の区切りと、段の閉じ側の装飾（**[Medium]** の後ろの ** など。空白か区切り（**[Medium]**: のコロン）が続くもの）を外す
_DEVIN_LOC_LEAD = re.compile(r"[\s|:—–-]*(?:[*_`]+(?=[\s|:：—–-]))?[\s|:：—–-]*")
# 位置を囲む装飾（開きと閉じ）。対になっているときだけ外す（_config.py の _ や [slug] の [ はファイル名の一部）
_DEVIN_LOC_WRAP = (("**", "**"), ("__", "__"), ("`", "`"), ("*", "*"), ("_", "_"), ("(", ")"), ("[", "]"))


_REPO_ROOT = []


def _repo_root():
    """今いる場所の git の作業ツリーの直下（取れなければ今いる場所）。空白を含むルート直下のパスが実在するかを見るのに使う"""
    if not _REPO_ROOT:
        import subprocess
        r = ""
        try:
            p = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, timeout=10)
            r = p.stdout.strip() if p.returncode == 0 else ""
        except (OSError, subprocess.SubprocessError):
            r = ""
        _REPO_ROOT.append(r or os.getcwd())
    return _REPO_ROOT[0]


def _devin_loc_at(t, i):
    """t[i:] の先頭の path:line。(path, line, 終わりの位置) か None。空白を含むパスはスラッシュを含むときか、
    ルート直下に実在するとき（Dockerfile production:12）だけ（「SQL injection in app.py:11」をパスにしない）"""
    m = _DEVIN_LOC_AT_SP.match(t, i)
    if m and re.search(r"\s", m.group(1).strip()):
        p = m.group(1).strip()
        # 段の印（[High]・(P1) など）を含む候補は、理由の文まで飲み込んでいるので採らない。最初の / より前に空白がある候補
        # （SQL injection in src/app.py）も、実在しなければ採らない
        if not _DEVIN_LOOSE_TAG.search(p) and (
                ("/" in p and not re.search(r"\s", p.split("/", 1)[0]))
                or os.path.isfile(os.path.join(_repo_root(), p))):
            return p, int(m.group(2)), m.end()
    m = _DEVIN_LOC_AT.match(t, i)
    return (m.group(1), int(m.group(2)), m.end()) if m else None


def _devin_head_loc(tail):
    """段の直後（tail の先頭）の path:line。(path, line, 終わりの位置) か None"""
    i = _DEVIN_LOC_LEAD.match(tail).end()
    for op, cl in _DEVIN_LOC_WRAP:
        if tail.startswith(op, i):
            r = _devin_loc_at(tail, i + len(op))
            if r and tail.startswith(cl, r[2]):
                return r[0], r[1], r[2] + len(cl)
            break
    return _devin_loc_at(tail, i)


def devin_loc(l, tail=None):
    """行の中の path:line。段の直後（tail の先頭）にあればそれを使う。見つからなければ ("", None)"""
    if tail is not None:
        r = _devin_head_loc(tail)
        if r:
            return r[0], r[1]
    m = _DEVIN_LOC.search(l) or _DEVIN_LOC_BARE.search(l)
    return (m.group(1), int(m.group(2))) if m else ("", None)


_DEVIN_FENCE = re.compile(r"^\s*(```|~~~)")


def _devin_lines(text):
    """数える行。コードフェンスの中（例のコード）は数えないが、フェンスの外に段の行も「No problems found.」も
    無い（回答全体をフェンスで囲んだ）ときは、フェンスの中も読む（High を見落とさない）"""
    raw = text.splitlines()
    out = [l[:_DEVIN_MAX_LINE] for l in _strip_fences(raw)]
    if any(devin_line_info(l)[0] or _DEVIN_NONE.match(l) for l in out):
        return out
    return [l[:_DEVIN_MAX_LINE] for l in raw if not _DEVIN_FENCE.match(l)]


def devin_findings(text):
    """段の形の行を (段, 行, file, line) で返す（コードフェンスの中は数えない）"""
    out = []
    for l in _devin_lines(text):
        sev, _, tail = devin_line_info(l)
        if sev:
            f, ln = devin_loc(l, tail)
            out.append((sev, l.strip(), f, ln))
    return out


def devin_findings_security(text):
    """devin_findings と同じ順で、それぞれの指摘（段の行と、次の段の行・見出しまでの続きの行）にセキュリティの語があるか"""
    out = []
    for l in _devin_lines(text):
        sev, _, _ = devin_line_info(l)
        if sev:
            out.append(security_words(l))
        elif out and _DEVIN_ANY_HEADING.match(l):
            out.append(None)   # 見出しで続きを切る（印の None は最後に外す）
        elif out and out[-1] is False and security_words(l):
            out[-1] = True
    return [x for x in out if x is not None]


def _devin_fenced_untagged(text):
    """言語を付けないフェンス（と markdown・text のフェンス）の中の行。言語を付けたフェンス（```yaml）はコードの例として、
    明示の重大度の判定から外す（設定値の severity: high を指摘の段に数えない。49 周目の指摘）"""
    lines = text.splitlines()
    if not _split_fences(lines)[1]:
        return []
    out, fence, tagged = [], None, False
    for l in lines:
        m = re.match(r"^\s*(```|~~~)\s*([\w+-]*)", l)
        if m:
            if fence is None:
                fence, tagged = m.group(1), m.group(2).lower() not in ("", "markdown", "md", "text", "txt", "plain")
                continue
            if fence == m.group(1):
                fence = None
                continue
        if fence and not tagged:
            out.append(l[:_DEVIN_MAX_LINE])
    return out


def _devin_fenced(text):
    """コードフェンスの中の行（_strip_fences と同じ規則で分ける）"""
    return [l[:_DEVIN_MAX_LINE] for l in _split_fences(text.splitlines())[1]]


def devin_levels(text):
    """段の形の行を数える。none は「No problems found.」の行があるか、loose は段に見える語が行の途中にあるか"""
    c = {"High": 0, "Medium": 0, "Low": 0}
    none = loose = loose_high = unlabeled = False
    plain = False  # 段の見出しの外の、段も位置も無い箇条書き（「No problems found.」と並べば読めない形の指摘。47 周目の指摘）
    # フェンスの外に指摘（段の行）か「No problems found.」があるときは、フェンスの中の path:line を伴う段の行も、
    # 読めない形の指摘として数える（指摘の一覧の一部をフェンスで囲んだ形）
    # 内外が混ざっているかは、実際にフェンスの外にある行だけで見る（回答全体がフェンスなら、中の行は下で 1 回だけ数える）
    # 外が「No problems found.」でも、中に位置付きの指摘があれば矛盾として数える（High なら重い側に倒す）。
    # 中の位置付きの行にも、明示の段と見出しの段（### Critical など）を当てる
    outside = _strip_fences(text.splitlines())
    # 言語を付けたフェンス（```yaml などのコードの例）の中は、段の判定に使わない（設定値の severity: high を指摘の段に
    # 数えない。49 周目の指摘）
    fenced = _devin_fenced_untagged(text)
    if fenced and any(devin_line_info(l[:_DEVIN_MAX_LINE])[0] or _DEVIN_NONE.match(l) for l in outside):
        fhead = None
        flevel = 0       # 段の見出しの深さ（その下の小見出しは段を引き継ぐ）
        fparent = None   # 直前の指摘の字下げの幅（その子の箇条書きは数えない。40 周目の指摘）
        for l in fenced:
            sev, summary, tail = devin_line_info(l)
            if fhead and _devin_sub_heading(l, flevel):
                # 段の見出しの下の小見出しは、親の段を引き継ぐ。小見出しそのものも、その段の読めない形の指摘にする（44 周目の指摘）
                fparent = None
                if fhead == "high":
                    loose = loose_high = True
                continue
            if _DEVIN_ANY_HEADING.match(l):
                fparent = None
                fhead = _devin_heading_sev(l)
                flevel = _devin_heading_level(l)
                if fhead and _devin_label_count(l) == 0:
                    fhead = None
                    continue
                if fhead and _devin_label_count(l):
                    # 件数が 1 以上の見出し（## High Issues (1)）。フェンスの中の指摘はどれも読めない形として数えるので、
                    # 件数だけで、その段の指摘があるとみなす（36 周目の指摘）
                    loose = True
                    loose_high = loose_high or fhead == "high"
            hc = _devin_high_count(l)
            if hc or _devin_high_label(l):
                # Critical・Blocker・P0・P1 の集計の行（Critical: 1 finding）と、そのラベルの指摘の行（P1: …）
                loose = loose_high = True
                continue
            if not sev and not summary and _devin_group_label(l):
                fparent = None   # まとまりの見出しでも字下げの基準を戻す（41 周目の指摘）
                fhead = _devin_group_label(l) if _devin_label_count(l) != 0 else None   # **High Issues** のような # の無い見出し（33・34 周目の指摘）
                if fhead and _devin_label_count(l):
                    loose = True   # 件数が 1 以上のまとまりの見出し（**High Issues (1)**。36 周目の指摘）
                    loose_high = loose_high or fhead == "high"
                continue
            if summary:
                # 集計の行（High: 1 finding）。外と同じく、件数が 1 以上なら読めない形の指摘として数える
                m = re.search(r"\d+", tail)
                if m and int(m.group()) > 0:
                    loose = True
                    loose_high = loose_high or bool(_DEVIN_HIGH_WORD.search(l))  # Critical・Blocker・P0・P1 も High（フェンスの内外で同じ）
                continue
            if sev:
                fparent = _devin_indent(l)
                # 段の行は、位置が無くても数える（フェンスの外では位置の無い [High] も BLOCK なので、フェンスの有無で
                # 重さを変えない。38 周目の指摘）
                loose = True
                loose_high = loose_high or sev == "High"
                f, h = _devin_loose_tag(tail)   # 段の行の後半の別の段も、外と同じく数える
                loose_high = loose_high or h
            elif not sev and (_DEVIN_LOC.search(l) or _DEVIN_LOC_BARE.search(l)):
                # 決めた形ではない段（[Critical]・[P1] など）を伴う path:line の行も、外と同じ重さで数える
                f, h = _devin_loose(l)
                if _devin_high_word(l):
                    f = h = True
                if fhead:
                    f, h = True, h or fhead == "high"
                loose, loose_high = loose or f, loose_high or h
                if not f:
                    unlabeled = True  # 段の無い path:line の行（外と同じく、段を付け忘れた指摘かもしれない）
            elif not sev and fhead and _DEVIN_TOP_ITEM.match(l) and not _devin_empty_item(l) \
                    and not _devin_child_item(l, fparent):
                # 外と同じく、段の見出しの下の位置の無い箇条書きも数える（39・40 周目の指摘）
                fparent = _devin_indent(l)
                loose = True
                loose_high = loose_high or fhead == "high"
    head = None  # 直前の見出しの段（high / medium / low。段の無い見出しなら None）
    ghead = None  # 直前のまとまりの見出し（# の無い **Medium Findings** など）の段。位置の無い箇条書きにだけ使う
    hlevel = 0    # 直前の # の見出しの深さ（その下の段の無い小見出しは、段を引き継ぐ）
    parent = None  # 直前の指摘（段の行か、数えた箇条書き）の字下げの幅。その子の箇条書きは数えない（40 周目の指摘）
    hcount = {"high": 0, "medium": 0, "low": 0}  # 件数付きの見出しが示す、段ごとの件数の和
    for l in _devin_lines(text):
        sev, summary, tail = devin_line_info(l)
        if (head or ghead) and _devin_sub_heading(l, hlevel):
            # 段の見出しの下の小見出し（## High の下の ### 指摘の名前）は、親の段を引き継ぐ。小見出しそのものも、その段の
            # 読めない形の指摘として数える（44 周目の指摘）
            # （Medium・Low の小見出しは、下の行をその段で数えるだけにする。重い側に倒すのは High だけ）
            parent = None
            if (head or ghead) == "high":
                loose = loose_high = True
            continue
        if _DEVIN_ANY_HEADING.match(l):
            parent = None
            head = _devin_heading_sev(l)
            ghead = None
            hlevel = _devin_heading_level(l)
            if head and _devin_label_count(l) == 0:
                head = None   # 件数 0 の見出し（## High Severity Findings (0)）は集計で、段に数えない（34 周目の指摘）
                continue
            if head in hcount and _devin_label_count(l):
                hcount[head] += _devin_label_count(l)   # 件数付きの見出し（## High Issues (2)）の件数（35 周目の指摘）
        hc = _devin_high_count(l)
        if hc is not None:
            # Critical・Blocker・P0・P1 の集計の行（| P1 | 2 |・Critical: 1 finding）。フェンスの中と同じく、件数が 1 以上なら
            # High、0 なら集計の行として数えない（31 周目の指摘）
            if hc > 0:
                loose = loose_high = True
            continue
        if _devin_high_label(l):
            # 行頭の Critical・Blocker・P0・P1 のラベルの指摘（P1: The service stops on startup.）。位置が無くても High
            # （33 周目の指摘）
            loose = loose_high = True
            continue
        if summary:
            # 集計の行。件数が 1 以上なら、その段の指摘がどこかにある（読めない形で書かれている）
            m = re.search(r"\d+", tail)
            if m and int(m.group()) > 0:
                loose = True
                loose_high = loose_high or bool(_DEVIN_HIGH_WORD.search(l))  # Critical・Blocker・P0・P1 も High（フェンスの内外で同じ）
            continue
        if sev:
            c[sev] += 1
            parent = _devin_indent(l)
            f, h = _devin_loose_tag(tail)  # 行頭の段の後ろに、別の段の語がある（1 行に複数の指摘をまとめた）
            loose, loose_high = loose or f, loose_high or h
        elif _DEVIN_NONE.match(l):
            none = True
        elif _devin_group_label(l):
            # **High Issues** のような # の無いまとまりの見出し。High なら次の位置付きの行を High にし、Medium・Low なら
            # High のまとまりを終える（33 周目の指摘）。字下げの基準も戻す（41 周目の指摘）。Medium・Low の下の、位置も段も
            # 無い箇条書きは、その段の読めない形の指摘として数える（ghead。43 周目の指摘）
            parent = None
            head = "high" if _devin_group_label(l) == "high" and _devin_label_count(l) != 0 else None
            ghead = _devin_group_label(l) if _devin_label_count(l) != 0 else None
            if _devin_group_label(l) in hcount and _devin_label_count(l) and not _DEVIN_ANY_HEADING.match(l):  # # の見出しは上で数えた
                hcount[_devin_group_label(l)] += _devin_label_count(l)   # **High Issues (1)** の件数（35 周目の指摘）
        else:
            f, h = _devin_loose(l)
            hs = _devin_heading_sev(l)
            if hs:
                f, h = True, h or hs == "high"
            if (_DEVIN_LOC.search(l) or _DEVIN_LOC_BARE.search(l)) and _devin_child_item(l, parent) \
                    and not head and not _devin_high_word(l):
                # 直前の指摘より深く字下げした、位置の参照（補足の「See also b.py:9」など）は、その指摘の続きで、別の指摘に
                # 数えない（44 周目の指摘）
                pass
            elif _DEVIN_LOC.search(l) or _DEVIN_LOC_BARE.search(l):
                unlabeled = True  # 段の無い path:line の行（段を付け忘れた指摘かもしれない）
                # 形を問わず High に寄せる単語があれば High（読めない形の段として数える）
                if _devin_high_word(l):
                    f = h = True
                # 見出し（### Critical など）の下の位置付きの行は、見出しの段で数える
                if head:
                    f, h = True, h or head == "high"
            elif (head or ghead) and _DEVIN_TOP_ITEM.match(l) and not _devin_empty_item(l) and not _devin_child_item(l, parent):
                # 段の見出しの下の、位置も段も無い箇条書き（字下げを含む）も、見出しの段の指摘として数える（読めない形。
                # 39・40 周目の指摘）。段の行の子（字下げの深い Suggestion など）は数えない
                parent = _devin_indent(l)
                f, h = True, h or head == "high"
            elif _DEVIN_TOP_ITEM.match(l) and not _devin_empty_item(l) and not _devin_child_item(l, parent):
                plain = True
            loose, loose_high = loose or f, loose_high or h
    if none and plain:
        loose = True
    # 件数付きの見出しの件数が、その段の行の数より多ければ、残りは読めない形で書かれている（**High Issues (1)** の下の
    # 位置の無い指摘を、ほかの [Low] の行があるからと MUST-ADDRESS に下げない。35 周目の指摘）
    for k, n in hcount.items():
        if n > c[k.capitalize()]:
            loose = True
            loose_high = loose_high or k == "high"
    # 読めない出力（段の行も読める「No problems found.」も無い）でも、フェンスの外のどこかに High に寄せる単語
    # （High・Critical・Blocker・P0・P1）があれば High として数える（「Severity: High」「Risk: High.」「high severity」の
    # ように段の行の形の外で書いた High を、軽い側に落とさない）。ここで数えるので、通常の結果・捨てた出力・DISCARDED の
    # 数え方のどれでも同じになる。行は他と同じく上限の長さで切る（長い行で正規表現が遅くならないように）
    if not (c["High"] or c["Medium"] or c["Low"] or loose or (none and not unlabeled)):
        # 集計の行（High: 0 issues・| P1 | 0 |）の段の語は数えない（31 周目の指摘）
        # 件数 0 の見出し（**High Issues (0)**・## High Issues (0)）も集計で、High の単語に数えない（35 周目の指摘）
        def _counted(l):
            return (devin_line_info(l)[1] or _devin_high_count(l) is not None or _devin_explicit_count(l) is not None
                    or ((_DEVIN_ANY_HEADING.match(l) or _devin_group_label(l)) and _devin_label_count(l) == 0)
                    # 段の語だけの見出しは、それ自体を High の語に数えない（中身は _devin_high_section で見る。41 周目の指摘）
                    or bool(_devin_group_label(l)))
        # 回答全体がフェンスのときは、本体の数え方と同じくフェンスの中の行も見る（33 周目の指摘）
        if any(_devin_high_word(l[:_DEVIN_MAX_LINE]) for l in _devin_lines(text) if not _counted(l[:_DEVIN_MAX_LINE])):
            loose = loose_high = True
    # 段の行でない行の明示の重大度（Risk: High. など）は、ほかの行の有無に関係なく High（2026-12-09 の 25 周目の指摘）
    # フェンスの中の行も同じに扱う（26 周目の指摘。フェンスの外の [Low] とフェンスの中の Risk: High. の混在）
    # 段の行も、段の後ろ（1 行にまとめた別の指摘の Risk: High など）を見る（28 周目の指摘）。段の後ろはラベルの形だけ（30 周目）
    def _explicit(l):
        sev, _, tail = devin_line_info(l)
        if sev:
            return _devin_explicit_high(tail, label_only=True)
        # 件数 0 の見出し（## High Severity Findings (0)）は集計で、明示の High にしない（34 周目の指摘）
        if (_DEVIN_ANY_HEADING.match(l) or _devin_group_label(l)) and _devin_label_count(l) == 0:
            return False
        # 段の語だけの見出し（## High Severity Findings）は、それ自体を指摘にしない。下に中身があるかは _devin_high_section で
        # 見る（「- None.」だけの High の見出しで BLOCK にしない。41 周目の指摘）
        if _devin_group_label(l):
            return False
        # 明示の重大度の集計の行（| Severity: High | 0 findings |）は、件数が 1 以上のときだけ High（32 周目の指摘）
        ec = _devin_explicit_count(l)
        if ec is not None:
            return ec > 0
        return _devin_explicit_high(l)
    if any(_explicit(l[:_DEVIN_MAX_LINE]) for l in outside + fenced) \
            or _devin_high_section(outside) or _devin_high_section(fenced):
        loose = loose_high = True
    # Medium・Low の見出しの下の、位置も段も無い文章の指摘も、読めない形の指摘として数える（後ろの節の「No problems found.」で
    # 出力全体を指摘なしにしない。指摘なしはその節だけに効く。45 周目の指摘）
    if _devin_high_section(outside, ("medium", "low", "findings")) or _devin_high_section(fenced, ("medium", "low", "findings")):
        loose = True
    c["none"] = none
    c["loose"] = loose
    c["loose_high"] = loose_high
    c["unlabeled"] = unlabeled
    return c


def devin_verdict(text):
    """Devin の出力の段。読めなければ None（呼び出し側が must-address と parse の自動項目にする）。
    High の行があれば block。段に見える語が行の途中にあれば、読める行や「No problems found.」があっても
    読めないものとする（[Medium] の行と、行の途中の [High] が混ざった出力を must-address だけで済ませない）"""
    lv = devin_levels(text)
    if lv["High"] or lv["loose_high"]:
        return "block", lv  # 読めない形でも High の語があれば BLOCK（呼び出し側が parse の自動項目も付ける）
    if lv["loose"]:
        return None, lv
    if lv["Medium"] or lv["Low"]:
        return "must-address", lv
    if lv["none"] and not lv["unlabeled"]:
        return "pass", lv
    # 段の行の形の外で書いた High は、devin_levels が loose_high に数える（上の block になる）
    return None, lv


def strip_json_comments(src):
    """JSON の文字列の外にある // と /* */ のコメントを外す（Devin の設定はコメントを書ける）"""
    out, i, n, in_str = [], 0, len(src), False
    while i < n:
        ch = src[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(src[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def cmd_devin_cfg(a):
    """Devin の設定をレビュアーごとに作る。本物の設定からは組織の ID（devin.org_id）だけを写す。
    読めなければ終了コード 1（run-reviews.sh は Codex に切り替える）"""
    org = None
    try:
        with open(a.src, encoding="utf-8") as f:
            org = json.loads(strip_json_comments(f.read()))["devin"]["org_id"]
    except (OSError, ValueError, KeyError, TypeError):
        org = None
    if not (isinstance(org, str) and org):
        if not a.dry:
            sys.exit(1)
        org = "dry-run"
    # シェルは許可した git の読み取りだけ（normal のモードでは、許可していないシェルは非対話で断られる）。
    # 書き出し・外部コマンドのオプションは拒む（拒否は許可より強い。門番の git でも拒む）
    allow = ["read", "grep", "glob"]
    for sub in DEVIN_GIT_SUBCOMMANDS:
        allow += ["Exec(git %s)" % sub, "Exec(git %s *)" % sub]
    deny = ["Exec(*--output*)", "Exec(*--ext-diff*)", "Exec(*--textconv*)", "Exec(*--no-index*)", "Exec(*--contents*)",
            "edit", "write", "notebook_edit", "web_search", "webfetch", "mcp__*",
            "mcp_list_servers", "mcp_list_tools", "mcp_call_tool", "mcp_read_resource", "browser_preview", "read_page_content",
            "Fetch(https://*)", "Fetch(http://*)", "Fetch(domain:*)"]
    # 出力先の Read(...) の拒否は置かない（Devin の読み取りの道具は Read(...) を守らず、置くと出力先のパスを教えるだけになる）
    cfg = {
        "version": 1,
        "devin": {"org_id": org},
        "shell": {"setup_complete": True},
        # cloud: Devin Cloud（組織）の設定も読ませない
        "read_config_from": {k: False for k in ("agents_standard", "cursor", "windsurf", "claude", "copilot", "codex", "kiro", "opencode", "zed", "cloud")},
        "permissions": {"allow": allow, "deny": deny},
        "mcpServers": {},
        "sandbox": {"allowed_domains": ["no-network.invalid"], "denied_domains": ["*"], "network_mode": "limited"},
        # サブエージェントは組織の設定のモデルで動きうる（export のモデルの確認に出てこない）ので止め、
        # 万一動くときも要求したモデルにする
        "subagents_enabled": False,
        "agent": {"subagent_model": a.model},
    }
    with open(a.dst, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=1)
    if a.record:
        # 出力先に残す控え。組織の ID は伏せる（レポートを共有しても漏れないように）
        rec = dict(cfg, devin={"org_id": "(masked)"})
        with open(a.record, "w", encoding="utf-8") as f:
            json.dump(rec, f, indent=1)


# Devin のシェルに許す git のサブコマンド（読み取りだけ）と、拒むオプション
DEVIN_GIT_SUBCOMMANDS = ("log", "show", "diff", "status", "rev-parse", "ls-files", "blame", "merge-base", "cat-file")
DEVIN_GIT_BAD_OPTS = ("--output", "--ext-diff", "--textconv", "--no-index", "--contents", "--exec", "--upload-pack",
                      "--git-dir", "--work-tree", "--open-files-in-pager", "--paginate",
                      # 全オブジェクト・全 ref の列挙（alternates の先の、レビューしないブランチや stash まで読める）
                      "--batch-all-objects", "--all", "--reflog", "--branches", "--tags", "--remotes", "--glob", "--unpacked",
                      "--stdin", "--alternate-refs",
                      # 先頭部分が一致する全オブジェクトの列挙（alternates の先も含む）
                      "--disambiguate",
                      # 署名の検証（gpg を呼ぶ）
                      "--show-signature")
_GITWRAP = """#!/bin/sh
# /ai-review が Devin のシェルに置く門番の git（読み取りのサブコマンドだけを通す。書き出し・外部コマンド・全 ref の列挙の
# オプションは、省略形（git の parse-options は一意な先頭部分を受け付ける）も含めて拒む）
case "$1" in
  %(subs)s) ;;
  *) echo "ai-review: git $1 is not allowed in this review" >&2; exit 2 ;;
esac
sub="$1"
for a in "$@"; do
  case "$a" in
    %(bad)s) echo "ai-review: git option $a is not allowed in this review" >&2; exit 2 ;;
    *%%G*) echo "ai-review: signature formats are not allowed in this review" >&2; exit 2 ;;
  esac
  # cat-file はオブジェクトを 1 つ読む形（-p・-t・-s・-e）だけ（--batch 系は全オブジェクトを読める）
  if [ "$sub" = cat-file ]; then
    case "$a" in cat-file|-p|-t|-s|-e) ;; -*) echo "ai-review: git cat-file $a is not allowed in this review" >&2; exit 2 ;; esac
  fi
done
# 作業コピーの外のパスを拒む（git diff <パス> <パス> は、片方が木の外なら --no-index なしでも木の外のファイルを読む。
# -O・--orderfile・--ignore-revs-file・blame -S などの値のファイルも）。引数・=の後ろ・短いオプションに続く値のうち、
# 実在する項目をリンクを解決した実パスにして、作業コピーの外なら止める
%(pathcheck)s
# 外部の diff と textconv は使わない（git の組み込みの差分にする。diff.external を空の値にすると、空のコマンドを
# 動かそうとして diff が失敗する）
shift
case "$sub" in
  diff|log|show) set -- "$sub" --no-ext-diff --no-textconv "$@" ;;
  blame) set -- "$sub" --no-textconv "$@" ;;
  *) set -- "$sub" "$@" ;;
esac
# 呼び出し元の環境（GIT_EXTERNAL_DIFF・GIT_DIR・GIT_CONFIG_COUNT など）は渡さない。git のディレクトリと作業ツリーは
# 作業コピーに固定する（作業コピーの中の、素のリポジトリの形のディレクトリを git のディレクトリとして見つけさせない）
exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="${HOME:-/nonexistent}" LANG=C GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_PAGER=cat %(gitenv)s\\
  %(git)s -c core.fsmonitor=false -c core.hooksPath=/dev/null -c safe.bareRepository=explicit \\
  -c gpg.program=false -c gpg.x509.program=false -c gpg.ssh.program=false -c log.showSignature=false "$@"
"""


def _sh_quote(x):
    return "'" + x.replace("'", "'\\''") + "'"


# 門番の git の、作業コピーの外のパスの検査。シェルの組み込みだけで書く（Devin のプロファイルで python の起動を許さない。
# 許すと、シェルの許可を抜けたときに python から拒否の一覧に無い mach サービスやプロセスグループの外へ出られる。31 周目の指摘）。
# 引数・=の後ろ・重ねた短いオプションの後ろの部分のうち、今いる場所からか作業ツリーの直下から見て実在する項目を、
# cd -P と pwd -P で実パスにして、作業コピーの外なら止める。リンクは辿らずに拒む（外のプログラム無しでは先を確かめられない）
# %(top)s は作業コピー（シェルの引用済み）
_GITWRAP_PATHCHECK = r"""_ai_top=$(cd -P -- %(top)s 2>/dev/null && pwd -P) || { echo "ai-review: cannot resolve the review copy" >&2; exit 2; }
_ai_bad() { echo "ai-review: path $1 is outside the review copy" >&2; exit 2; }
_ai_one() {
  [ -n "$1" ] || return 0
  for _ai_q in "$1" "$_ai_top/$1"; do
    [ -L "$_ai_q" ] && _ai_bad "$1"
    [ -e "$_ai_q" ] || continue
    if [ -d "$_ai_q" ]; then
      _ai_r=$(cd -P -- "$_ai_q" 2>/dev/null && pwd -P) || _ai_bad "$1"
    else
      case "$_ai_q" in */*) _ai_d=${_ai_q%%/*}; [ -n "$_ai_d" ] || _ai_d=/ ;; *) _ai_d=. ;; esac
      _ai_r=$(cd -P -- "$_ai_d" 2>/dev/null && pwd -P) || _ai_bad "$1"
      _ai_r="${_ai_r%%/}/${_ai_q##*/}"
    fi
    case "$_ai_r" in "$_ai_top"|"$_ai_top"/*) ;; *) _ai_bad "$1" ;; esac
  done
  return 0
}
_ai_first=1
for _ai_a in "$@"; do
  if [ $_ai_first = 1 ]; then _ai_first=0; continue; fi
  _ai_one "$_ai_a"
  case "$_ai_a" in
    --*=*) _ai_one "${_ai_a#*=}" ;;
    --*) ;;
    -??*) _ai_s=${_ai_a#??}; while [ -n "$_ai_s" ]; do _ai_one "$_ai_s"; _ai_s=${_ai_s#?}; done ;;
  esac
done"""


def devin_tmp_unsafe(path):
    """path（リンクを解決した実パス）とその祖先に、他人が書き込めるか、実行ユーザーでも root でもない人の持ち物の
    ディレクトリがあれば、その場所を返す（無ければ None。確かめられない場所もその場所を返す）"""
    import stat
    uid = os.getuid()
    p = os.path.realpath(path)
    while True:
        try:
            st = os.stat(p)
        except OSError:
            return p
        if st.st_uid not in (uid, 0) or st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
            return p
        if p == os.path.dirname(p):
            return None
        p = os.path.dirname(p)


# Codex は `exec review --ignore-user-config` で動かす（利用者の config.toml の MCP サーバー・notify を読ませない）。
# この指定では提供元の設定も無視され、既定の OpenAI に送られるので、利用者の config.toml で効いている設定（最上位に、
# profile で選んだ [profiles.<名前>] を重ねたもの）が OpenAI 以外へ送る形なら起動しない。提供元を
# [model_providers.x] で定義しているだけ（選んでいない）なら通す。読めない・tomllib が無いときは止める。
# --project（Codex の動く場所から / までのプロジェクトの .codex/config.toml）も同じ基準で見る。--ignore-user-config では
# 読まれない（信頼の記録が利用者の設定にあるので、どのプロジェクトも信頼されていない扱いになる。codex 0.171.0 で実測）が、
# 送り先を選んだつもりのリポジトリなので断る。
# 止めるときは理由を 1 行出して終了コード 1。設定のファイルが 1 つも無ければ通す（既定の OpenAI）。
# 通すときは、利用者の設定の最上位の cli_auth_credentials_store（file・keyring・auto・ephemeral）があれば 1 行で出す
# forced_login_method も --ignore-user-config で落ちる（利用者が決めたログインの方式を守れない）ので、同じく止める
CODEX_SEND_KEYS = ("openai_base_url", "chatgpt_base_url", "forced_chatgpt_workspace_id", "forced_login_method")
CODEX_STORES = ("file", "keyring", "auto", "ephemeral")


def cmd_codex_guard(a):
    files = [("Codex の設定（config.toml）", a.config)] + [("プロジェクトの Codex の設定（%s）" % x, x) for x in a.project]
    files = [(w, x) for w, x in files if os.path.exists(x)]
    if not files:
        sys.exit(0)
    try:
        import tomllib
    except ImportError:
        print("Codex の設定の送り先を確かめられない（python に tomllib が無い。3.11 以上が要る）")
        sys.exit(1)
    store = ""
    for where, path in files:
        try:
            with open(path, "rb") as f:
                cfg = tomllib.load(f)
        except Exception:
            print("%s を読めない" % where)
            sys.exit(1)
        eff = {k: v for k, v in cfg.items() if k != "profiles"}
        prof = cfg.get("profile")
        if prof is not None:
            profiles = cfg.get("profiles")
            if not isinstance(prof, str) or not isinstance(profiles, dict) or not isinstance(profiles.get(prof), dict):
                print("%s の profile で選んだプロファイルを確かめられない" % where)
                sys.exit(1)
            eff.update(profiles[prof])
        bad = []
        if eff.get("model_provider", "openai") != "openai":
            bad.append("model_provider")
        bad += [k for k in CODEX_SEND_KEYS if k in eff]
        if bad:
            print("%s で %s を指定している（--ignore-user-config では引き継げず、既定の OpenAI に送られる）" % (where, "・".join(bad)))
            sys.exit(1)
        # 認証の保存方式（cli_auth_credentials_store）は、利用者の設定の最上位から取る。--ignore-user-config ではこれも
        # 無視され、キーチェーンだけに認証を置いた利用者がログインできなくなるので、呼び出し側が -c で引き継ぐ
        # （codex 0.171.0 で、併せて渡せば効くこと・知らない値はエラーになることを確かめた）
        if path == a.config and "cli_auth_credentials_store" in cfg:
            v = cfg["cli_auth_credentials_store"]
            if v not in CODEX_STORES:
                print("%s の cli_auth_credentials_store が読めない値" % where)
                sys.exit(1)
            store = v
    if store:
        print(store)
    sys.exit(0)


# 利用者の config.toml の skills.config（スキルごとの有効・無効）を、-c skills.config=<値> に渡せる TOML の 1 行で出す。
# --ignore-user-config ではこの無効化も捨てられ、利用者が切ったスキルが読み込まれる（codex 0.171.0 で、-c で渡せば一覧からも
# $名前 の言及からも外れることを確かめた。2026-12-09）。無ければ何も出さない。読めない・形が違えば理由を出して 1
_TOML_BARE = re.compile(r"[A-Za-z0-9_-]+")


def _toml_inline(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, str):
        return json.dumps(v, ensure_ascii=False)   # JSON の文字列のエスケープは TOML の基本の文字列でも読める
    raise ValueError(type(v).__name__)


def cmd_codex_skills(a):
    if not os.path.exists(a.config):
        sys.exit(0)
    try:
        import tomllib
        with open(a.config, "rb") as f:
            cfg = tomllib.load(f)
    except Exception:
        print("Codex の設定（config.toml）の skills.config を読めない")
        sys.exit(1)
    sk = cfg.get("skills")
    if sk is None or (isinstance(sk, dict) and "config" not in sk):
        sys.exit(0)
    items = sk.get("config") if isinstance(sk, dict) else None
    if not isinstance(items, list):
        print("Codex の設定（config.toml）の skills.config を読めない（表の並びでない）")
        sys.exit(1)
    out = []
    try:
        for it in items:
            if not isinstance(it, dict) or ("enabled" in it and not isinstance(it["enabled"], bool)):
                raise ValueError("entry")
            kv = []
            for k, v in it.items():
                kk = k if _TOML_BARE.fullmatch(k) else json.dumps(k, ensure_ascii=False)
                kv.append("%s = %s" % (kk, _toml_inline(v)))
            out.append("{" + ", ".join(kv) + "}")
    except ValueError:
        print("Codex の設定（config.toml）の skills.config を読めない（項目の形が違う）")
        sys.exit(1)
    line = "[" + ", ".join(out) + "]"
    if "\n" in line or "\r" in line:
        print("Codex の設定（config.toml）の skills.config を読めない（改行を含む）")
        sys.exit(1)
    print(line)
    sys.exit(0)


# Devin を包む macOS の sandbox-exec のプロファイルを書く。許したプログラム（リンクとその実体）のほかは起動させない
# （フック・MCP サーバー・プラグインは、どれも別のプログラムの起動で動く）。--with-python は、この python
# （門番の git のパスの検査が使うもの）も許す。パスは JSON の文字列としてエスケープする
def _sbx_paths(xs):
    """リンクのままの形とその実体の両方（重ねない）"""
    out = []
    for x in xs:
        for y in (os.path.abspath(x), os.path.realpath(x)):
            if y not in out:
                out.append(y)
    return out


def _sbx_ok(p):
    """プロファイルに書けるパス（ASCII の印字可能文字だけで、" と \\ を含まない絶対パス）"""
    return p.startswith("/") and all(" " <= ch <= "~" and ch not in "\"\\" for ch in p)


def _sbx_under(p, top):
    return p == top or p.startswith(top.rstrip("/") + "/")


def cmd_devin_sandbox(a):
    progs = list(a.exe) + list(a.launch_exe)
    if not progs:
        sys.stderr.write("devin-sandbox: --exe か --launch-exe が要る\n")
        sys.exit(2)
    if a.with_python:
        progs.append(sys.executable)
    # --launch-exe（devin 本体）は、sandbox-exec と devin 自身からの起動だけに許す。許したシェルから、別の設定（XDG_CONFIG_HOME・
    # --config）で起動し直させない（process-exec の signing-identifier は、起動する側のプロセスの署名を見る。32 周目の指摘）
    launch = _sbx_paths(a.launch_exe)
    names = [x for x in _sbx_paths(progs) if x not in launch]
    deny_read = _sbx_paths(a.deny_read)
    allow_read = list(a.allow_read)
    if a.with_python:
        # 門番のパスの検査の python が、自分の標準ライブラリを読めるように（HOME の下に入れた python でも）
        allow_read += [sys.prefix, sys.base_prefix]
    allow_read = _sbx_paths(allow_read)
    allow_file = _sbx_paths(a.allow_read_file)
    signed_file = _sbx_paths(a.signed_read_file)
    deny_file = _sbx_paths(a.deny_read_file)
    if deny_read:
        # 許したプログラム・場所に至る道の途中のリンク（mise の python/3.14 → 3.14.5 など）は、リンクそのものを読めないと
        # たどれないので、リンクだけを literal で許す（リンクの先は、許した場所か HOME の外にある）
        for p in [os.path.abspath(x) for x in progs + list(a.allow_read) + list(a.allow_read_file) + list(a.signed_read_file)]:
            cur = ""
            for part in p.strip("/").split("/"):
                cur += "/" + part
                if os.path.islink(cur) and cur not in allow_file:
                    allow_file.append(cur)
    if a.signed_read_file and not a.signed_id:
        sys.stderr.write("devin-sandbox: --signed-read-file には --signed-id が要る\n")
        sys.exit(2)
    if a.signed_id and not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", a.signed_id):
        sys.stderr.write("devin-sandbox: 署名の ID に書けない文字がある\n")
        sys.exit(2)
    for p in names + launch + deny_read + allow_read + allow_file + signed_file + deny_file + list(a.write_dir) + _sbx_paths(a.write_dir) + \
            _sbx_paths(a.deny_write):
        if not _sbx_ok(p):
            sys.stderr.write("devin-sandbox: プロファイルに書けない文字を含むパス\n")
            sys.exit(2)
    for p in allow_read:
        if any(_sbx_under(h, p) for h in deny_read):
            sys.stderr.write("devin-sandbox: 読み取りを断る場所（HOME）そのものかその上を許し直そうとした\n")
            sys.exit(2)
    if a.proxy_port is not None and not (1 <= a.proxy_port <= 65535):
        sys.stderr.write("devin-sandbox: プロキシのポートが不正\n")
        sys.exit(2)
    lit = " ".join("(literal %s)" % json.dumps(x) for x in names)
    with open(a.dst, "x", encoding="utf-8") as f:
        f.write("(version 1)\n(allow default)\n(deny process-exec)\n")
        if names:
            f.write("(allow process-exec %s)\n" % lit)
        # devin 本体は、devin 自身が起動し直すことがある（3000.16.16 のレビューの経路で実測。sandbox-exec からだけに許すと
        # 非ゼロ終了になった）。--signed-id があれば、その署名の ID のプロセス（devin 本体）からの起動も許す。許したシェルからは
        # 起動させない
        callers = '(signing-identifier "com.apple.sandbox-exec")'
        if a.signed_id:
            callers = '(require-any %s (signing-identifier %s))' % (callers, json.dumps(a.signed_id))
        for x in launch:
            f.write('(allow process-exec (require-all (literal %s) %s))\n' % (json.dumps(x), callers))
        # シグナルは同じサンドボックスの中のプロセスにだけ送らせる（許したシェルの組み込みの kill で、同じ利用者のほかの
        # プロセスを止めさせない。34 周目の own-security の指摘。sandbox-exec で、中の子は止められ、外のプロセスへの
        # kill -0 は Operation not permitted になることを確かめた）
        f.write("(deny signal)\n(allow signal (target same-sandbox))\n")
        # LaunchServices・Apple Events でほかのプログラムに起動を頼ませない（launchd が起動するプロセスには process-exec の
        # 拒否が効かず、サンドボックスの外で動く。許した python から ctypes で LSOpen を呼ぶ経路。2026-12-09 の 28 周目の指摘）
        f.write('(deny lsopen)\n(deny appleevent-send)\n'
                '(deny mach-lookup (global-name "com.apple.coreservices.launchservicesd") (global-name-prefix "com.apple.lsd.")'
                ' (global-name "com.apple.coreservices.appleevents"))\n')
        # ペーストボードと、代わりに通信するデーモン（nsurlsessiond）にも頼ませない（29 周目の指摘。プロキシを通らない送信と、
        # 端末に貼られる文字列のすり替えの経路）
        # launchd へのジョブの登録（launch_msg・launchctl submit）も断る（launchd が起動するジョブはサンドボックスの外で動く）。
        # キーチェーン（securityd）にも頼ませない
        f.write('(deny job-creation)\n'
                '(deny mach-lookup (global-name "com.apple.pasteboard.1") (global-name-prefix "com.apple.nsurlsessiond")'
                ' (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd"))\n')
        if a.write_dir:
            # 書き込みは指定のフォルダ（Devin の一時フォルダ。HOME・TMPDIR・設定・export がある）と /dev の一部だけにする。
            # 通信は 443 の TCP と DNS（mDNSResponder）だけにする（Devin は Cognition の API に HTTPS で話す）。
            # 許したシェル・python の、プログラムを起動しない書き込み（リダイレクト）と通信（/dev/tcp）を狭める
            dirs = []
            for x in a.write_dir:
                for y in (x, os.path.realpath(x)):
                    if y not in dirs:
                        dirs.append(y)
            sub = " ".join("(subpath %s)" % json.dumps(x) for x in dirs)
            f.write('(deny file-write*)\n(allow file-write* %s (literal "/dev/null") (literal "/dev/tty") '
                    '(regex #"^/dev/fd/") (literal "/dev/dtracehelper"))\n' % sub)
            if a.deny_write:
                # 書き込みを許したフォルダの中でも、作業コピーなどは断る（chmod の読み取り専用は同じユーザーなら戻せる）
                f.write("(deny file-write* %s)\n" % " ".join("(subpath %s)" % json.dumps(x) for x in _sbx_paths(a.deny_write)))
            if a.proxy_port:
                # 手元のプロキシ（egress-proxy.py。許したホストの 443 番だけに中継する）のポートだけ。名前はプロキシが引くので
                # DNS も許さない（シェルの組み込みの /dev/tcp で、ほかのホストへ直接つながせない）
                # --signed-id があれば、その署名の ID のプロセス（devin 本体）だけに許す（許したシェル・python からプロキシを
                # 通して、利用者の認証で Cognition の API を直接呼ばせない）
                tgt = '(remote tcp "localhost:%d")' % a.proxy_port
                if a.signed_id:
                    tgt = '(require-all %s (signing-identifier %s))' % (tgt, json.dumps(a.signed_id))
                f.write('(deny network-outbound)\n(allow network-outbound %s)\n' % tgt)
                # 名前解決（mDNSResponder）は、上の network-outbound の拒否で UNIX ソケットを断っている（getaddrinfo は
                # 引けなくなることを sandbox-exec で確かめた）。DNS-SD の mach サービスにも頼ませない（名前に載せて外へ送る
                # 経路を、ソケット以外の入口でも断つ。40 周目の own-security の指摘）
                f.write('(deny mach-lookup (global-name "com.apple.dnssd.service") (global-name "com.apple.mDNSResponder")'
                        ' (global-name "com.apple.mDNSResponderHelper"))\n')
            else:
                f.write('(deny network-outbound)\n(allow network-outbound (remote tcp "*:443") '
                        '(remote unix-socket (path-literal "/private/var/run/mDNSResponder")))\n')
        if deny_read:
            # 本物の HOME（秘密情報や元の作業ツリーがある）の読み取りを断り、要るものだけを後ろで許し直す
            # （SBPL は最後に当たった規則が効く）。HOME の外（/etc など）は読める
            f.write("(deny file-read* %s)\n" % " ".join("(subpath %s)" % json.dumps(x) for x in deny_read))
            allow = ["(subpath %s)" % json.dumps(x) for x in allow_read] + ["(literal %s)" % json.dumps(x) for x in allow_file]
            if allow:
                f.write("(allow file-read* %s)\n" % " ".join(allow))
            # 認証のファイルは、署名の ID が合うプロセス（devin 本体）だけに読ませる（require-all で、パスと ID の両方を条件にする。
            # 1 つの規則に並べた条件は「どれか」になるので使わない）
            # 許した場所の祖先のディレクトリは、属性（stat）だけ読めるようにする（git が alternates のパスを正規化するときなどに
            # 祖先をたどる。中身の一覧や読み取り（file-read-data）は許さない）
            anc = []
            for x in allow_read + allow_file + signed_file:
                cur = ""
                for part in x.strip("/").split("/")[:-1]:
                    cur += "/" + part
                    if cur not in anc:
                        anc.append(cur)
            if anc:
                f.write("(allow file-read-metadata %s)\n" % " ".join("(literal %s)" % json.dumps(x) for x in anc))
        if deny_file:
            # 読み取りを断るファイル（本物の認証のファイル）。拒否の場所の外にあっても、許し直しの規則の後ろで断る（47 周目の指摘）
            f.write("(deny file-read* %s)\n" % " ".join("(literal %s)" % json.dumps(x) for x in deny_file))
        if signed_file:
            # 認証のファイルは、ほかの読み取りの規則の後で（SBPL は最後に当たった規則が効く）、まず明示して断ってから（拒否の範囲の外にあっても (allow default) で読めないように）、
            # 署名の ID が合うプロセス（devin 本体）だけに許す。require-all で、パスと ID の両方を条件にする
            # （1 つの規則に並べた条件は「どれか」になるので使わない）
            f.write("(deny file-read* %s)\n" % " ".join("(literal %s)" % json.dumps(x) for x in signed_file))
            for x in signed_file:
                f.write("(allow file-read* (require-all (literal %s) (signing-identifier %s)))\n" % (json.dumps(x), json.dumps(a.signed_id)))


def cmd_devin_tmp_check(a):
    """危ない祖先があれば、その場所を出して終了コード 1"""
    r = devin_tmp_unsafe(a.path)
    if r:
        print(r)
        sys.exit(1)


def cmd_devin_gitwrap(a):
    """門番の git を書く（読み取り専用にする）"""
    os.makedirs(os.path.dirname(a.dst) or ".", exist_ok=True)
    # 禁止するオプションの、3 文字目以降のすべての先頭部分（--b・--ba・…・--batch-all-objects）と、その =値 の形
    pats = []
    for o in DEVIN_GIT_BAD_OPTS:
        for k in range(3, len(o) + 1):
            for x in (o[:k], o[:k] + "=*"):
                if x not in pats:
                    pats.append(x)
    gitenv = ""
    if a.git_dir:
        gitenv += "GIT_DIR=%s " % _sh_quote(a.git_dir)
    if a.work_tree:
        gitenv += "GIT_WORK_TREE=%s " % _sh_quote(a.work_tree)
    pathcheck = ""
    if a.work_tree:
        pathcheck = _GITWRAP_PATHCHECK % {"top": _sh_quote(a.work_tree)}
    body = _GITWRAP % {"subs": "|".join(DEVIN_GIT_SUBCOMMANDS),
                       "bad": "|".join(pats),
                       "pathcheck": pathcheck,
                       "gitenv": gitenv,
                       "git": _sh_quote(a.git)}
    with open(a.dst, "w", encoding="utf-8") as f:
        f.write(body)
    os.chmod(a.dst, 0o555)


def _manifest(root):
    """root の下（.git を含む）の項目を {相対パス: [種類, 中身]} で返す。git は使わない（植えられた設定で動かない）。
    普通のファイルは sha256、リンクは指す先、ディレクトリはモード。それ以外（FIFO・ソケットなど）は unchecked"""
    import hashlib, stat
    out, unchecked = {}, []
    for dp, dns, fns in os.walk(root, followlinks=False):
        for n in dns + fns:
            p = os.path.join(dp, n)
            rel = os.path.relpath(p, root)
            st = os.lstat(p)
            if stat.S_ISLNK(st.st_mode):
                out[rel] = ["link", os.readlink(p)]
            elif stat.S_ISDIR(st.st_mode):
                out[rel] = ["dir", oct(st.st_mode & 0o7777)]
            elif stat.S_ISREG(st.st_mode):
                h = hashlib.sha256()
                with open(p, "rb") as f:
                    for b in iter(lambda: f.read(1 << 20), b""):
                        h.update(b)
                out[rel] = ["file", h.hexdigest(), oct(st.st_mode & 0o7777)]
            else:
                unchecked.append(rel)
    return out, unchecked


def cmd_devin_manifest(a):
    """--save: 起動前の一覧を書く。--compare: 起動前と比べ、match / changed / unchecked を出す（終了コード 0 / 1 / 2）"""
    cur, unchecked = _manifest(a.root)
    if a.save:
        if unchecked:
            print("unchecked")
            sys.exit(2)
        with open(a.save, "w", encoding="utf-8") as f:
            json.dump(cur, f)
        return
    try:
        with open(a.compare, encoding="utf-8") as f:
            before = json.load(f)
    except (OSError, ValueError):
        print("unchecked")
        sys.exit(2)
    if unchecked:
        print("unchecked")
        sys.exit(2)
    if cur != before:
        print("changed")
        sys.exit(1)
    print("match")


def _secret_values(path):
    """認証のファイルから、伏せる値を取る。読めなければ OSError を上げる（伏せたことを確かめられないので）。
    キーの名前に key・token・secret・password を含む 8 文字以上の値と、キーに関係なく 16 文字以上の値
    （URL（:// を含むもの）は除く。秘密でない値で切り替えない）"""
    with open(path, encoding="utf-8", errors="strict") as f:
        src = f.read()
    vals = set(m.group(2) for m in re.finditer(
        r"""^\s*([\w.-]*(?:key|token|secret|password)[\w.-]*)\s*=\s*["']([^"'\n]{8,})["']""", src, re.I | re.M))
    # キーに関係なく拾う長い値からは、秘密でない形（URL・メールアドレス・日時・UUID）を外す
    # （git log の作者などに同じ値が出て、毎回結果を捨てないように）
    plain = re.compile(r"[^@\s]+@[^@\s]+\.[^@\s]+|\d{4}-\d{2}-\d{2}([T ][\d:.]+(Z|[+-]\d{2}:?\d{2})?)?|"
                       r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
    vals |= {v for v in re.findall(r"""=\s*["']([^"'\n]{16,})["']""", src) if "://" not in v and not plain.fullmatch(v)}
    if src.strip() and not vals:
        # 中身があるのに伏せる値が 1 つも取れない（形式が変わった）。伏せたことを確かめられない
        raise OSError("no secret values in %s" % path)
    return sorted(vals, key=len, reverse=True)


def _secret_values_all(paths, allow_missing):
    """複数の認証のファイル（更新の前の写しと今のもの）から伏せる値を集める。読めなければ OSError"""
    vals = set()
    for p in paths:
        try:
            vals |= set(_secret_values(p))
        except (OSError, UnicodeDecodeError):
            if allow_missing and not os.path.lexists(p):
                continue
            raise OSError(p)
    return sorted(vals, key=len, reverse=True)


def cmd_devin_redact(a):
    """指定したファイルの中の、認証の値を [REDACTED] に置き換える。
    終了コード: 0 = 確かめて何も無い、3 = 見つけて伏せた、5 = 確かめられない（認証のファイルや対象を読み書きできない）。
    --allow-missing のときだけ、認証のファイルが無いことを「伏せる値が無い」とみなす（ダミー実行のテスト用）"""
    try:
        vals = _secret_values_all(a.secrets_from, a.allow_missing)
    except OSError:
        sys.exit(5)
    found = False
    for p in a.files:
        if not os.path.lexists(p):
            continue
        try:
            # リンクは辿らない（Devin が書ける場所のファイルをリンクに置き換えられると、リンクの先の認証のファイルなどを
            # 書き換えうる。2026-12-09 の 27 周目の指摘）。開いた同じ fd で読み、伏せた中身を書き戻す。
            # UTF-8 でないバイトは surrogateescape でそのまま書き戻す（U+FFFD に置き換えない）
            with os.fdopen(_open_regular_nofollow(p, os.O_RDWR), "r+", encoding="utf-8", errors="surrogateescape") as f:
                t = f.read()
                n = t
                for v in vals:
                    n = n.replace(v, "[REDACTED]")
                if n != t:
                    found = True
                    f.seek(0)
                    f.truncate()
                    f.write(n)
        except OSError:
            sys.exit(5)
    if found:
        sys.exit(3)


def _tool_args_mention(steps, names):
    """エージェントの手の道具の呼び出し（tool_calls[].arguments）の文字列に names のどれかがあるか。
    引数（arguments / args）を持たない呼び出しがあれば None（形が分からず、確かめられない）"""
    def strings(x):
        if isinstance(x, str):
            yield x
        elif isinstance(x, dict):
            for v in x.values():
                yield from strings(v)
        elif isinstance(x, list):
            for v in x:
                yield from strings(v)
    for st in steps:
        if not isinstance(st, dict):
            continue
        for tc in st.get("tool_calls") or []:
            if not isinstance(tc, dict) or not any(k in tc for k in ("arguments", "args")):
                return None
            args = tc.get("arguments", tc.get("args"))
            # 大文字小文字は問わない（macOS の標準のファイルシステムは区別しない）
            if any(n.lower() in v.lower() for v in strings(args) for n in names if n):
                return True
    return False


def cmd_devin_models(a):
    """export に残った、エージェントの手のモデル名（重複を除いて , でつなぐ）。読めなければ終了コード 1"""
    try:
        raw = _read_nofollow(a.export, errors="strict")   # export は Devin が書ける場所にある。リンクは辿らない
        d = json.loads(raw)
        steps = d.get("steps", [])
        names = {str(x.get("model_name")) for x in steps if isinstance(x, dict) and x.get("source") == "agent"}
    except (OSError, ValueError, AttributeError, TypeError):
        sys.exit(1)
    # status.txt に書く値なので、モデル名に使う文字だけに絞り、長さも切る（制御文字・空白・記号は ? にする）
    names = {re.sub(r"[^\w.-]", "?", n)[:100] for n in names}
    if a.creds_name and not any(isinstance(st, dict) and st.get("tool_calls") for st in steps):
        # 道具の呼び出しが 1 つも見つからない（export の形が変わったか、途中で切れた）。認証のファイルに触れたかを確かめられない
        sys.exit(1)
    touched = False
    if a.creds_name:
        # 道具の呼び出しの引数に、認証のファイルの名前かデータのディレクトリがある（道具で開こうとした）。結果を使わない
        # （名前は道具の出力・本文・指示では見ない。差分に名前が出てくるだけのリポジトリで毎回捨てないように）
        m = _tool_args_mention(steps, a.creds_name)
        if m is None:
            sys.exit(1)
        touched = m
    if a.secrets_from and not touched:
        # export のどこか（道具の出力を含む）に認証の値そのものがある（回答で形を変えても、道具の出力には生の値が残る）
        try:
            vals = _secret_values_all(a.secrets_from, a.allow_missing)
        except OSError:
            sys.exit(1)
        text = raw + "\n" + json.dumps(d, ensure_ascii=False)
        touched = any(v in text for v in vals)
    print(",".join(sorted(names)))
    if touched:
        sys.exit(4)


def cmd_devin_count(a):
    """捨てる出力の段の数だけを出す（本文は出さない）"""
    try:
        t = _read_nofollow(a.file, errors="replace")   # リンクは辿らない（読めなければ終了コード 1。呼び出し元は High とみなす）
    except (OSError, ValueError):
        sys.exit(1)
    v, lv = devin_verdict(t)
    # unreadable: 段も位置も読める「No problems found.」も無い（文章だけの）出力。本文は残さないので、読めなかったことだけを
    # 残す（明示の「指摘なし」と区別する。39 周目の指摘）
    # security: 本文にセキュリティの語があるか（本文は残さないので、捨てた項目を category=security にする手がかり。42 周目の指摘）
    print("high=%d medium=%d low=%d loose=%d loose_high=%d unlabeled=%d unreadable=%d security=%d"
          % (lv["High"], lv["Medium"], lv["Low"], lv["loose"], lv["loose_high"], lv["unlabeled"], int(v is None),
             int(security_words(t))))


def summarize(run):
    sources = {}
    floor = None  # None = レビュー結果なし
    auto_items = []

    def raise_to(v):
        nonlocal floor
        if floor is None or LEVEL[v] > LEVEL[floor]:
            floor = v

    for name in OWN_REVIEWERS:
        text = read(os.path.join(run, name + ".md"))
        # 判定表の欠けで回し直したときは、初回（attempt1）の結論も読み、重い方を採る。
        # 初回の BLOCK が再実行の PASS や空白だけの出力で消えないように
        first = read(os.path.join(run, name + ".attempt1.md"))
        if not text.strip() and not first.strip():
            continue
        tok = own_conclusion(text) if text.strip() else None
        tok1 = own_conclusion(first) if first.strip() else None
        # 読めない結論（None）は must-address とみなし、初回と再実行の重い方を採る。
        # 初回が読めないときも、再実行の PASS で消さない（読めない項目として残す）
        cur = LEVEL[TOKEN_TO_VERDICT[tok]] if tok is not None else LEVEL["must-address"]
        if tok1 is not None and LEVEL[TOKEN_TO_VERDICT[tok1]] > cur:
            tok = tok1
        elif first.strip() and tok1 is None and (tok is None or LEVEL[TOKEN_TO_VERDICT[tok]] < LEVEL["must-address"]):
            tok = None
        if tok is None:
            sources[name] = {"level": "must-address", "detail": "結論行を読み取れない"}
            raise_to("must-address")
            auto_items.append({
                "source": "parse:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS",
                "severity": "Medium",
                "summary": "%s の出力に結論行（BLOCK / MUST-ADDRESS / PASS）が無い。生出力を読んで確かめる" % name,
            })
        else:
            v = TOKEN_TO_VERDICT[tok]
            sources[name] = {"level": v, "detail": "結論 " + tok}
            raise_to(v)
    for name in CODEX_REVIEWERS:
        text = read(os.path.join(run, name + ".md"))
        if not text.strip():
            continue
        lv = codex_levels(text)
        v = "block" if lv["P1"] else ("must-address" if lv["P2"] or lv["P3"] else "pass")
        sources[name] = {"level": v, "detail": "P1=%d P2=%d P3=%d" % (lv["P1"], lv["P2"], lv["P3"])}
        raise_to(v)
    for name in DEVIN_REVIEWERS:
        text = read(os.path.join(run, name + ".md"))
        if not text.strip():
            continue
        v, lv = devin_verdict(text)
        if v is None:
            # concrete: 読める段の行がある（parse の自動項目だけで、その指摘を書き起こしたことにしない）
            sources[name] = {"level": "must-address", "detail": "決めた形ではない段の書き方がある（読める段の行 High=%d Medium=%d Low=%d）"
                             % (lv["High"], lv["Medium"], lv["Low"]),
                             "concrete": bool(lv["High"] or lv["Medium"] or lv["Low"]),
                             "concrete_level": "block" if lv["High"] else "must-address"}
            raise_to("must-address")
            auto_items.append({
                "source": "parse:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS",
                "severity": "Medium",
                "summary": "%s の出力を読み取れない（[High] / [Medium] / [Low] の行も「No problems found.」の行も無い）。生出力を読んで確かめる" % name,
            })
            continue
        sources[name] = {"level": v, "detail": "High=%d Medium=%d Low=%d" % (lv["High"], lv["Medium"], lv["Low"]),
                         "concrete": bool(lv["High"] or lv["Medium"] or lv["Low"]),
                         "concrete_level": "block" if lv["High"] else "must-address"}
        raise_to(v)
        if v in ("must-address", "block") and lv["unlabeled"] and not lv["loose"]:
            # 読める段の行の横に、段の無い path:line の行がある（段を付け忘れた指摘かもしれない）。読み残しを書き起こさせる
            auto_items.append({
                "source": "parse:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS", "severity": "Medium",
                "summary": "%s の出力に、段の無い path:line の行がある。生出力を読んで、指摘なら書き起こす" % name,
            })
        if lv["loose"]:
            # 段に見える語が読めない形で書かれている（High の語があれば BLOCK）。生出力を読んで書き起こす
            auto_items.append({
                "source": "parse:" + name, "file": "", "line": None,
                "tier": "BLOCK" if lv["loose_high"] else "MUST-ADDRESS",
                "severity": "High" if lv["loose_high"] else "Medium",
                "summary": "%s の出力に、決めた形ではない段の書き方がある。生出力を読んで指摘を書き起こす" % name,
            })

    # 起動した（または失敗・未導入と記録された）のに出力を読めないレビュアー。残った側だけで PASS にさせず、
    # 未取得の項目にする。出力を読めたレビュアーには、古い status の行から付けない
    # Devin から Codex に切り替えたレビュアー（FALLBACK の行）は、切り替え先の Codex で数える。
    # ただし切り替え先の Codex 自身の行（started / UNAVAILABLE / FAILED / ok など）があるときだけ（FALLBACK の行だけで消さない）
    why = {}
    replaced = {}
    seen = set()
    for st in ("status.txt", "status-security.txt"):
        for l in read(os.path.join(run, st)).splitlines():
            m = re.match(r"^FALLBACK (\S+) -> (\S+) \((.*)\)\s*$", l) or re.match(r"^FALLBACK (\S+) -> (\S+)()", l)
            if m and m.group(1) in DEVIN_REVIEWERS and m.group(2) in CODEX_REVIEWERS:
                replaced[m.group(1)] = (m.group(2), m.group(3))
                continue
            m = re.match(r"^(started|FAILED|TIMEOUT|EMPTY|UNAVAILABLE|ok) (\S+)", l)
            if m and m.group(2) in ALL_REVIEWERS:
                seen.add(m.group(2))
                if m.group(1) == "ok":
                    continue
                if m.group(1) != "started" or m.group(2) not in why:
                    why[m.group(2)] = "空の出力" if m.group(1) == "started" else m.group(1)
    for name, (fb, _) in replaced.items():
        # 切り替え先の行があり、かつ出力が空でないか、切り替え先自身が未取得の項目になるときだけ Devin の未取得を消す
        if fb in seen and (fb in why or read(os.path.join(run, fb + ".md")).strip()):
            why.pop(name, None)
    # 認証を確かめられないなどで本文ごと捨てた Devin の出力は、段の数だけが status に残る（DISCARDED の行）。
    # 本文は無いので位置は分からないが、High を見つけたことは落とさない
    for st in ("status.txt", "status-security.txt"):
        for l in read(os.path.join(run, st)).splitlines():
            m = re.match(r"^DISCARDED (\S+) high=(\d+) medium=(\d+) low=(\d+) loose=(\d+) loose_high=(\d+)(?: unlabeled=(\d+))?(?: unreadable=(\d+))?(?: security=(\d+))?", l)
            if not m or m.group(1) not in DEVIN_REVIEWERS:
                continue
            name = m.group(1)
            h, md, lo, ls, lh = (int(m.group(k)) for k in range(2, 7))
            unl = int(m.group(7) or 0)
            unr = int(m.group(8) or 0)
            # 本文にセキュリティの語があった（security= の無い古い行・数えられなかった行は、確かめられないのであるとみなす）
            dcat = "security" if m.group(9) is None or int(m.group(9)) else ""
            if not (h or md or lo or ls):
                if unr and not unl:
                    # 段も位置も「No problems found.」も無い、読めない出力（文章で書いた指摘かもしれない。39 周目の指摘）
                    raise_to("must-address")
                    reason = (replaced.get(name) or ("", ""))[1] or "理由は status.txt を参照"
                    auto_items.append({
                        "source": "discarded:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS", "severity": "Medium", "category": dcat,
                        "summary": "本文を残さずに捨てた %s の実行（%s）の出力は、段も位置も「No problems found.」も無く読めなかった。"
                                   "回し直すか、切り替え先の結果と突き合わせてコードで確かめる" % (name, reason),
                    })
                    continue
                if unl:
                    # 段の無い path:line の行だけ（段を付け忘れた指摘かもしれない）。本文は無いので、回し直すか切り替え先と突き合わせる
                    raise_to("must-address")
                    reason = (replaced.get(name) or ("", ""))[1] or "理由は status.txt を参照"
                    auto_items.append({
                        "source": "discarded:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS", "severity": "Medium", "category": dcat,
                        "summary": "本文を残さずに捨てた %s の実行（%s）は、段の無い path:line の行を出していた。"
                                   "回し直すか、切り替え先の結果と突き合わせてコードで確かめる" % (name, reason),
                    })
                continue
            tier = "BLOCK" if (h or lh) else "MUST-ADDRESS"
            raise_to("block" if tier == "BLOCK" else "must-address")
            reason = (replaced.get(name) or ("", ""))[1] or "理由は status.txt を参照"
            auto_items.append({
                "source": "discarded:" + name, "file": "", "line": None, "tier": tier,
                "severity": "High" if tier == "BLOCK" else "Medium", "category": dcat,
                "summary": "本文を残さずに捨てた %s の実行（%s）は、High=%d Medium=%d Low=%d の指摘を出していた%s。"
                           "切り替え先の結果と突き合わせ、コードで確かめる"
                           % (name, reason, h, md, lo, "（決めた形ではない段の書き方もあった）" if ls else ""),
            })
    # 捨てた Devin の出力（<名前>.failed.md）に段の行があれば、黙って消さずに自動の項目にする
    for name in DEVIN_REVIEWERS:
        text = read(os.path.join(run, name + ".failed.md"))
        if not text.strip():
            continue
        reason = (replaced.get(name) or ("", ""))[1] or "理由は status.txt を参照"
        found = devin_findings(text)
        # 指摘ごとに、段の行とその続きにセキュリティの語があれば category=security にする（高リスク・昇格の検査に掛ける。
        # 書き起こした項目が無くても、捨てた指摘だけで深掘りと人の承認を求める。42 周目の指摘）
        fsec = devin_findings_security(text)
        tcat = "security" if security_words(text) else ""   # 位置の無い項目（文章全体で見る）
        for (sev, line, f, ln), sec in zip(found, fsec + [True] * (len(found) - len(fsec))):
            tier = "BLOCK" if sev == "High" else "MUST-ADDRESS"
            raise_to("block" if tier == "BLOCK" else "must-address")
            auto_items.append({
                "source": "discarded:" + name, "file": f, "line": ln, "tier": tier, "severity": sev,
                "category": "security" if sec else "",
                "summary": "捨てた %s の実行（%s）の指摘: %s。切り替え先の結果と突き合わせ、コードで確かめる" % (name, reason, line[:300]),
            })
        lv = devin_levels(text)
        # 決めた形の High があっても、決めた形ではない段の指摘は別にあるかもしれないので、項目を残す
        if lv["loose"]:
            # 決めた形ではない段の書き方（行の途中の [High] など）。通常の結果と同じく High の語があれば BLOCK
            tier = "BLOCK" if lv["loose_high"] else "MUST-ADDRESS"
            raise_to("block" if tier == "BLOCK" else "must-address")
            auto_items.append({
                "source": "discarded:" + name, "file": "", "line": None, "tier": tier,
                "severity": "High" if lv["loose_high"] else "Medium", "category": tcat,
                "summary": "捨てた %s の実行（%s）の出力に、決めた形ではない段の書き方がある。生出力（%s.failed.md）を読んで書き起こす" % (name, reason, name),
            })
        elif lv["unlabeled"]:
            # 段の無い path:line の行（段を付け忘れた指摘かもしれない）。通常の結果と同じく、捨てた出力でも原文を確かめさせる
            raise_to("must-address")
            auto_items.append({
                "source": "discarded:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS", "severity": "Medium", "category": tcat,
                "summary": "捨てた %s の実行（%s）の出力に、段の無い path:line の行がある。生出力（%s.failed.md）を読んで、指摘なら書き起こす" % (name, reason, name),
            })
        elif not found and devin_verdict(text)[0] is None:
            # 段も位置も「No problems found.」も無い、読めない出力（文章で書いた指摘かもしれない）。DISCARDED の
            # unreadable と同じく、黙って消さずに原文を確かめさせる（40 周目の指摘）
            raise_to("must-address")
            auto_items.append({
                "source": "discarded:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS", "severity": "Medium", "category": tcat,
                "summary": "捨てた %s の実行（%s）の出力は、段も位置も「No problems found.」も無く読めなかった。"
                           "生出力（%s.failed.md）を読んで、指摘なら書き起こす" % (name, reason, name),
            })
    for name, w in why.items():
        if read(os.path.join(run, name + ".md")).strip():
            continue
        raise_to("must-address")
        auto_items.append({
            "source": "unavailable:" + name, "file": "", "line": None, "tier": "MUST-ADDRESS",
            "severity": "Medium",
            "summary": "%s の結果を取れなかった（%s）。回し直すか、二重化できていないことを理由に記録する" % (name, w),
        })

    missing = {}
    for name in OWN_REVIEWERS:
        mf = [l for l in read(os.path.join(run, name + ".missing.txt")).splitlines() if l.strip()]
        if not mf:
            continue
        missing[name] = mf
        raise_to("must-address")
        for f in mf:
            auto_items.append({
                "source": "table-check:" + name, "file": f, "line": None, "tier": "MUST-ADDRESS",
                "severity": "Medium",
                "summary": "判定なし（要確認）: %s の判定表にこのファイルが無い（再実行しても埋まらなかった）" % name,
            })

    reasons_block = floor == "block"
    # 読めたレビュー結果が 1 つも無ければ block（未取得の項目で must-address に下げない）
    if not any(not k.startswith("_") for k in sources):
        floor = "block"
        sources["_none"] = {"level": "block", "detail": "レビュー結果が 1 つも無い"}

    deep = os.path.exists(os.path.join(run, "deep.flag"))
    rec = []
    if not deep:
        esc = {}
        try:
            with open(os.path.join(run, "escalation.json"), encoding="utf-8") as f:
                esc = json.load(f)
        except (OSError, ValueError):
            esc = {}
        rs = esc.get("reasons") or []
        size = [r for r in rs if r.startswith("C:")]
        path_a = [r for r in rs if r.startswith("A:")]
        if size:
            rec.append("差分が大きい（" + ", ".join(size) + "）")
        if reasons_block:
            rec.append("BLOCK 相当の指摘がある")
        if path_a:
            rec.append("高リスクのパスに当たる（" + ", ".join(path_a[:3]) + "）")
    return {
        "floor": floor,
        "sources": sources,
        "missing": missing,
        "auto_items": auto_items,
        "deep": deep,
        "deep_recommended": bool(rec),
        "deep_recommend_reasons": rec,
    }


def cmd_summary(a):
    print(json.dumps(summarize(a.run), ensure_ascii=False, indent=2))


# ---------------------------------------------------------------- 高リスクの判定

def _ere_to_py(p):
    # escalation-rules.txt の path ルールは POSIX ERE。Python の re に無い文字クラスだけ置き換える
    for k, v in (("[:alnum:]", "A-Za-z0-9"), ("[:alpha:]", "A-Za-z"), ("[:digit:]", "0-9"),
                 ("[:space:]", " \\t\\r\\n\\f\\v"), ("[:upper:]", "A-Z"), ("[:lower:]", "a-z"),
                 ("[:xdigit:]", "0-9A-Fa-f"), ("[:blank:]", " \\t"), ("[:cntrl:]", "\\x00-\\x1f\\x7f"),
                 ("[:print:]", "\\x20-\\x7e"), ("[:graph:]", "\\x21-\\x7e"),
                 ("[:punct:]", "!-/:-@\\[-`{-~")):
        p = p.replace(k, v)
    return p


def path_rules(rule_files):
    pats = []
    for rf in rule_files:
        for line in read(rf).splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = line.split(None, 1)
            if len(parts) == 2 and parts[0] == "path":
                # 変換できないルールを黙って捨てると、そのパスの指摘が高リスクから外れる。記録ごと止める
                src = parts[1].strip()
                py = _ere_to_py(src)
                if "[:" in py:
                    die("%s の path ルール %r は変換できない文字クラスを含みます" % (rf, src))
                try:
                    pats.append(re.compile(py, re.I))
                except re.error as e:
                    die("%s の path ルール %r を読めません: %s" % (rf, src, e))
    return pats


def high_risk_of(item, pats):
    f = _repo_path(item.get("file"))
    if f and any(p.search(f) for p in pats):
        return True, "path-A"
    # セキュリティの指摘は語の照合に頼らず高リスクにする（「os.system に渡す」のような書き方で外れないように）
    if CATEGORY_ALIASES.get(str(item.get("category") or "").strip().lower()) == "security":
        return True, "security"
    summary = item.get("summary") or ""
    if INJECTION_RE.search(summary):
        return True, "injection"
    return False, ""


# ---------------------------------------------------------------- 記録

def load_items(path):
    if not path:
        return []
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        die("--items を JSON として読めません: %s" % e)
    if isinstance(data, dict):
        data = data.get("must_address", data.get("items"))
    if not isinstance(data, list):
        die("--items は項目の配列にしてください")
    seen = set()
    out = []
    for i, it in enumerate(data):
        if not isinstance(it, dict):
            die("--items[%d] がオブジェクトではありません" % i)
        iid = str(it.get("id") or "").strip()
        if not iid or iid in seen:
            die("--items[%d] の id が空か重複しています（%r）" % (i, iid))
        if iid.startswith(("auto-", "prev-", "carry-")):
            die("--items[%d] の id %r は予約されています（auto- / prev- / carry- は記録時に自動で付く）" % (i, iid))
        seen.add(iid)
        tier = it.get("tier")
        if tier not in TIER_LEVEL:
            die("--items[%s] の tier は BLOCK か MUST-ADDRESS（強化提案・安全は項目にしない）" % iid)
        sev = it.get("severity")
        if sev not in SEVERITIES:
            die("--items[%s] の severity は High / Medium / Low" % iid)
        src = str(it.get("source") or "").strip()
        if not src:
            die("--items[%s] の source が空です" % iid)
        if not isinstance(it.get("high_risk", False), bool):
            die("--items[%s] の high_risk は true / false" % iid)
        # category は必須。省いたり書き方を変えたりして、セキュリティの指摘を高リスクから外させない
        cat = CATEGORY_ALIASES.get(str(it.get("category") or "").strip().lower())
        if cat is None:
            die("--items[%s] の category は security / correctness / design のどれか（%r）" % (iid, it.get("category")))
        line = it.get("line")
        out.append({
            "id": iid,
            "source": src,
            "file": str(it.get("file") or ""),
            "line": line if isinstance(line, (int, str)) or line is None else str(line),
            "tier": tier,
            "severity": sev,
            "category": cat,
            "summary": str(it.get("summary") or ""),
            "high_risk": bool(it.get("high_risk", False)),
            "status": "open",  # 記録時は必ず open。処理は resolve-item.sh で 1 件ずつ行う
        })
    return out


# ---------------------------------------------------------------- 差分レビュー（DESIGN-v3.md §10）
# 大きいブランチでは、2 周目以降は前回レビューした SHA からの差分だけをレビューする。
# 1 周目（全体）から差分レビューが途切れずにつながっていること（チェーン）を記録で確かめ、
# push の前には全体のレビューを 2 回（最初と最後）経ていることを求める。

FULL_REVIEWS_BEFORE_PUSH = 2


def size_limits(rule_files):
    """escalation-rules の max_files / max_added（後のファイルが前を上書きする）"""
    lim = {}
    for rf in rule_files or []:
        try:
            with open(rf, encoding="utf-8") as f:
                lines = f.read().splitlines()
        except OSError:
            continue
        for line in lines:
            parts = line.split()
            if len(parts) >= 2 and parts[0] in ("max_files", "max_added") and parts[1].isdigit():
                lim[parts[0]] = int(parts[1])
    return lim


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            d = json.load(f)
    except (OSError, ValueError, TypeError):
        return {}
    return d if isinstance(d, dict) else {}


def write_json_atomic(path, data):
    """同じディレクトリの一時ファイルに書いてから置き換える。失敗したら一時ファイルを消す"""
    import pathlib
    import tempfile
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".")
    os.close(fd)
    try:
        pathlib.Path(tmp).write_text(json.dumps(data, ensure_ascii=False), encoding="utf-8")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def merge_secret_paths(esc, full):
    """escalation.json に、ブランチ全体の判定（full）の秘密情報のパスを足す。full が無ければ "?"（Codex を起動しない）"""
    # 読めなければ例外で落とす（黙って空にすると、秘密情報が無いことにされ Codex を起動してしまう）
    with open(esc, encoding="utf-8") as fh:
        d = json.load(fh)
    before = d.get("secret_paths") or []
    if full:
        with open(full, encoding="utf-8") as fh:
            f = json.load(fh)
        d["secret_paths"] = list(dict.fromkeys(before + (f.get("secret_paths") or [])))
        grown = any(x not in before for x in d["secret_paths"])
    else:
        d["secret_paths"] = "?"
        grown = True
    if grown:
        # 範囲の外の判定で秘密情報のファイルが増えた（か、確かめられない）。狭い範囲の判定は、そのファイルを普通のファイルとして
        # 本文のルールに当て、行を理由に書いている。本文の理由は、どのファイルの行かを持たないので、すべて伏せる（33 周目の指摘）
        rs = d.get("reasons") or []
        kept = [r for r in rs if not (isinstance(r, str) and r.startswith("B:content:"))]
        if len(kept) != len(rs):
            kept.append("B:content:（範囲の外の判定で秘密情報のファイルが見つかったので、本文の理由を伏せた）")
        d["reasons"] = kept
    write_json_atomic(esc, d)


def cmd_merge_secrets(a):
    merge_secret_paths(a.esc, a.full)


def force_escalation(scope, esc):
    """scope.json の force_escalation が真なら、escalation.json の escalate を真にして理由を足す"""
    with open(scope, encoding="utf-8") as fh:
        sc = json.load(fh)
    if sc.get("force_escalation") is not True:
        return
    with open(esc, encoding="utf-8") as fh:
        d = json.load(fh)
    d["escalate"] = True
    why = {"size": "F:size:ブランチ全体が規模の上限を超えたが、まだ規模による深掘りをしていない"}
    d["reasons"] = (d.get("reasons") or []) + [why.get(sc.get("force_reason"), "F:chain:1 周目で深掘りが加わったブランチの最後の全体レビュー")]
    write_json_atomic(esc, d)


def cmd_force_escalation(a):
    force_escalation(a.scope, a.esc)


def carried_over(it):
    """前回の記録の項目が、次の周の記録に持ち越されるか（再レビュー済みの fixed だけは持ち越さない）。
    cmd_record の引き継ぎと carries_block の両方がこれを使う（片方だけ変えると block が消える穴が戻る）"""
    return not (it.get("status") == "fixed" and it.get("re_reviewed_sha"))


def carries_block(prev):
    """前回の記録に、次の周へ BLOCK を持ち越す項目があるか。
    未再レビューの fixed の BLOCK も True にする。heavy_fixed（tier == BLOCK）が拾って次の周は全体レビューに
    なるので block は消えない（heavy_fixed の条件を緩めるときは、ここも見直す）"""
    return any(isinstance(it, dict) and it.get("tier") == "BLOCK" and carried_over(it)
               for it in prev.get("must_address") or [])


def block_not_carried(prev):
    """結論が block なのに、次の周へ BLOCK を持ち越す項目が無い記録か。差分レビューが引き継ぐのは項目だけなので、
    この記録の次を差分レビューにすると block が消え、差分で何も出なければ pass になる（ai-review#5 の 9）。
    チェーンは切らずに（深掘りの義務 chain_escalated や full_count を残すため）、次の周を全体にする"""
    return prev.get("verdict") == "block" and not carries_block(prev)


def chain_continues(prev, branch, merge_base, prev_ancestor, dry=False):
    """前回の記録が、今回のレビューと同じチェーン（同じブランチ・同じ起点・HEAD の祖先）にあるか"""
    return bool(
        prev.get("mode") == "branch"
        # ダミー実行の記録は、ダミー実行どうしでしかつなげない（実モデルのチェーンに混ぜない）
        and bool(prev.get("dry_run")) == dry
        and prev.get("branch") == branch
        and prev.get("chain_base")
        and prev.get("chain_base") == merge_base
        and isinstance(prev.get("full_count"), int) and prev["full_count"] >= 1
        # レビュアーが 1 本も結果を返さなかった記録（中身のない block）とはつながない
        and "_none" not in (prev.get("sources") or {})
        # 深掘りを求められたのに済ませていない記録とはつながない（つなぐと、次の差分の記録で深掘りの義務が消える）
        and not (prev.get("escalate") is True and prev.get("escalation_done") is not True
                 and prev.get("skipped_by_user") is not True)
        and isinstance(prev.get("head_sha"), str)
        and bool(re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", prev["head_sha"]))
        and prev_ancestor
    )


def is_ancestor(sha, head):
    """sha が head の祖先か（git で確かめる）。つなぎ先を差し替えたとき、シェルが確かめた値の代わりに使う"""
    if not (isinstance(sha, str) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", sha)):
        return False
    import subprocess
    try:
        return subprocess.run(["git", "merge-base", "--is-ancestor", sha, head], capture_output=True).returncode == 0
    except OSError:  # git が見つからないなど。確かめられなければ祖先とみなさない
        return False


def branch_record(prev):
    """--local の記録が持っている、直前の branch の記録（差分レビューのチェーンを --local で切らないため）"""
    if prev.get("mode") != "local" or not isinstance(prev.get("_branch_record"), str) or not prev["_branch_record"]:
        return None
    try:
        d = json.loads(prev["_branch_record"])
    except ValueError:
        return None
    return d if isinstance(d, dict) else None


def heavy_fixed(prev, pats=None):
    """前回の記録で fixed にしたが、まだ再レビューしていない項目のうち、差分レビューでは確かめきれないもの:
    重い項目（BLOCK・高リスク・セキュリティ）と、差分に入らず open に戻したことがある項目（reopened）"""
    return [it for it in prev.get("must_address") or []
            if isinstance(it, dict) and it.get("status") == "fixed" and not it.get("re_reviewed_sha")
            and (it.get("tier") == "BLOCK" or it.get("high_risk") is True or it.get("category") == "security"
                 or it.get("reopened") is True
                 # 今の高リスクの決まり（後から足した path ルールを含む）にも当てる
                 or (pats is not None and high_risk_of(it, pats)[0]))]


def cmd_plan(a):
    prev = read_json(a.latest)
    # 祖先の確認はシェルが sed で読んだ値で行っているので、JSON の値と同じときだけつなぐ
    anc = a.prev_ancestor == "true" and prev.get("head_sha") == a.prev_head
    if branch_record(prev) is not None:  # 直近が --local の記録なら、その前の branch の記録につなぐ
        prev = branch_record(prev)
        anc = is_ancestor(prev.get("head_sha"), a.head)
    chained = chain_continues(prev, a.branch, a.merge_base, anc, a.dry)
    lim = size_limits(a.rules)
    large = a.files > lim.get("max_files", 10 ** 9) or a.added > lim.get("max_added", 10 ** 9)
    clean = chained and not unresolved(prev, prev.get("head_sha")) and prev.get("verdict") in ("pass", "must-address")
    out = {"scope": "full", "since": "", "no_size": chained, "merge_base": a.merge_base}
    if a.full:
        out["why"] = "--full の指定"
    elif not chained:
        out["why"] = "前回の記録とつながらない（1 周目・別のブランチ・起点が変わった）"
    elif not large and not a.incremental:
        out["why"] = "差分が小さい（max_files / max_added 以下）ので毎回全体を見る"
    elif prev.get("head_sha") == a.head:
        out["why"] = "前回と同じ HEAD"
    elif heavy_fixed(prev, path_rules(a.rules or [])):
        # 差分レビューは「そのファイルが差分にあるか」までしか確かめられない。重い項目と、一度 open に戻した項目の
        # fixed は全体で確かめる（戻した項目は、差分レビューを続ける限り確かめられない）
        out["why"] = "BLOCK・高リスク・セキュリティ、または差分に入らなかった項目を fixed にしたので、全体で確かめる"
    elif block_not_carried(prev):
        out["why"] = "前回の結論は block だが、引き継げる BLOCK の項目が無い（差分レビューでは block を引き継げない）ので、全体を見る"
    elif large and prev.get("chain_size_escalated") is not True:
        # 規模による深掘りがまだのブランチは、深掘りが全体を見るように、この周を全体にする
        out["why"] = "ブランチ全体が規模の上限を超えたが、まだ規模による深掘りをしていないので、全体を深掘りする"
    elif prev.get("scope") == "incremental" and clean and prev["full_count"] < FULL_REVIEWS_BEFORE_PUSH:
        out["why"] = "差分レビューが片づいたので、最後に全体を見る"
    else:
        out.update({"scope": "incremental", "since": prev["head_sha"],
                    "why": "前回レビューした %s からの差分だけを見る" % prev["head_sha"][:7]})
    # 1 周目で深掘りが加わったブランチは、2 回目以降の全体レビュー（最後の全体）でも深掘りを加える。
    # 差分レビューの周は、その周の差分の昇格判定に任せる
    # 強制するのは「差分レビューの後の全体」（最後の全体）だけ。小さいブランチは毎周全体なので、毎周強制しない
    out["force_escalation"] = bool(chained and out["scope"] == "full" and prev.get("chain_escalated") is True
                                   and prev.get("scope") == "incremental")
    out["force_reason"] = "chain" if out["force_escalation"] else ""
    # 差分レビューの周は規模の判定を飛ばす（no_size）。ただし、今のブランチ全体が上限を超えているのに、
    # これまでの周で規模による深掘りを一度もしていなければ、深掘りを求める（1 周目が小さかったブランチ）
    if chained and large and prev.get("chain_size_escalated") is not True and out["scope"] == "full":
        out["force_escalation"] = True
        out["force_reason"] = "size"
    print(json.dumps(out, ensure_ascii=False))


def cmd_record(a):
    items = load_items(a.items)
    s = summarize(a.run) if a.run else None
    esc = None
    # 昇格はスクリプトの判定（escalation.json）を下限にする。エージェントの --escalate false で打ち消させない
    if a.run and not a.no_diff:
        try:
            with open(os.path.join(a.run, "escalation.json"), encoding="utf-8") as f:
                esc = json.load(f)
        except (OSError, ValueError):
            esc = None
        # 無い・壊れている escalation.json を「昇格不要」と読まない（run-reviews.sh が必ず作る）
        if not isinstance(esc, dict) or not isinstance(esc.get("escalate"), bool):
            die("run ディレクトリの escalation.json が無いか読めません。run-reviews.sh を回し直してください")
        if esc["escalate"] and a.escalate != "true":
            die("escalation.json は昇格を求めています（%s）が、--escalate false で記録しようとしました。"
                "own-security を回すか、ユーザーが明示した場合だけ --escalate true --skipped-by-user true で記録してください"
                % ", ".join(esc.get("reasons") or [])[:300])
    prev = read_json(a.previous) if a.previous else {}
    prev_anc = a.prev_ancestor == "true"
    local_prev = prev if prev.get("mode") == "local" else None
    if a.mode == "branch" and branch_record(prev) is not None:
        prev = branch_record(prev)
        prev_anc = is_ancestor(prev.get("head_sha"), a.head)
    # 同じ run か: run ディレクトリの名前（run-<時刻>）で比べる（--report が相対パスでも、どこから記録しても同じになる）
    run_name = os.path.basename(os.path.normpath(os.path.abspath(a.run))) if a.run else ""
    prev_run = prev.get("run") or os.path.basename(os.path.dirname(os.path.normpath(prev.get("report") or "")))
    same_run = bool(run_name) and prev_run == run_name
    if same_run:
        # 同じ出力先で run-reviews.sh を回し直したなら、記録し直しではない（レビュー済みの印が前の記録より新しい）
        try:
            ran = os.path.getmtime(os.path.join(a.run, "reviewed_sha.review"))
            rec_at = datetime.datetime.strptime(prev.get("recorded_at") or "", "%Y-%m-%dT%H:%M:%S%z").timestamp()
            same_run = ran < rec_at + 1  # recorded_at は秒で切り捨てているので 1 秒の余裕を見る
        except (OSError, ValueError):
            same_run = False
    replaced = {}
    prev_prev = prev.get("_previous")
    if isinstance(prev_prev, str):
        try:
            prev_prev = json.loads(prev_prev) if prev_prev else {}
        except ValueError:
            prev_prev = None
    if same_run and isinstance(prev_prev, dict) and prev.get("head_sha") == a.head:
        sc0 = read_json(os.path.join(a.run, "scope.json")) or {}
        if prev.get("scope") == sc0.get("scope", "full") and (prev.get("scope") != "incremental"
                                                             or prev.get("since_sha") == sc0.get("since")):
            # 同じ HEAD・同じ範囲の run を記録し直す（深掘りを後から済ませたときなど）。
            # 前回の記録は今回の結果なので、その前の記録をつなぎ先にする
            replaced = prev  # 記録し直す前の記録（その間に付けた項目の処理を引き継ぐ）
            prev = prev_prev
            prev_anc = is_ancestor(prev.get("head_sha"), a.head)  # 差し替えたつなぎ先は git で確かめ直す
    is_dry = bool(a.run) and os.path.exists(os.path.join(a.run, "dry-run.flag"))
    chained = chain_continues(prev, a.branch, a.merge_base, prev_anc, is_dry)
    scope = {"scope": "full"}
    # チェーン（差分レビュー・最後の全体）の検査は branch の記録だけ。--local は途中の確認で push の根拠にしない
    if a.run and not a.no_diff and a.mode == "branch":
        scope = read_json(os.path.join(a.run, "scope.json")) or {"scope": "full"}
        if scope.get("scope") not in ("full", "incremental"):
            die("run ディレクトリの scope.json が不正です（scope=%r）" % scope.get("scope"))
        if scope["scope"] == "incremental":
            if not chained or scope.get("since") != prev.get("head_sha") or prev.get("head_sha") == a.head:
                die("差分レビューの比較元（%s）が、同じブランチの前回の記録の head_sha（%s）とつながりません。"
                    "run-reviews.sh --full で全体をレビューしてください"
                    % (str(scope.get("since"))[:7], str(prev.get("head_sha"))[:7]))
        try:
            with open(os.path.join(a.run, "escalation.json"), encoding="utf-8") as f:
                size_skipped = json.load(f).get("size_skipped") is True
        except (OSError, ValueError, AttributeError):
            size_skipped = False
        heavy = heavy_fixed(prev, path_rules(a.rules or [])) if scope["scope"] == "incremental" else []  # 判定と表示で同じ結果を使う
        if heavy:
            die("前回の記録に、差分レビューでは確かめきれない fixed（%s）があります。"
                "run-reviews.sh --full で全体をレビューしてから記録してください"
                % ", ".join(str(it.get("id")) for it in heavy)[:200])
        if scope["scope"] == "incremental" and block_not_carried(prev):
            die("前回の記録の結論は block ですが、引き継げる BLOCK の項目がありません（差分レビューでは block を"
                "引き継げません）。run-reviews.sh --full で全体をレビューしてから記録してください")
        if size_skipped and not chained:
            die("規模による昇格を飛ばした run ですが、前回の記録とつながりません（規模の判定は 1 周目に要る）")
        if (scope["scope"] == "full" and chained and prev.get("chain_escalated") is True
                and prev.get("scope") == "incremental"
                and a.escalate != "true"):
            die("1 周目で深掘りが加わったブランチの全体レビューです。own-security を回し、--escalate true で記録してください"
                "（ユーザーが明示した場合だけ --skipped-by-user true）")
    given = a.verdict
    floor = s["floor"] if s else "pass"
    if a.no_diff:
        floor = "pass"
        s = None
        if items:
            die("--no-diff の記録に項目は付けられません")

    # 自動で足す項目（判定表の欠け・結論を読めない出力）
    if s:
        n = 0
        for ai in s["auto_items"]:
            # 捨てた Devin の指摘と同じ位置の項目（切り替え先の Codex などを書き起こしたもの）があれば、1 件にまとめる
            if str(ai.get("source", "")).startswith("discarded:") and ai.get("file") and ai.get("line") is not None:
                # 同じ問題かはコードでは決められないので、書き起こした項目が source に discarded:<名前> を挙げて
                # 「同じ問題」と示したときだけまとめる（同じ行の別の問題を黙って消さない）
                same = [it for it in items if not str(it.get("id", "")).startswith("auto-") and not it.get("_absorbed")
                        and ai["source"] in re.split(r"[+,\s]+", str(it.get("source", "")))
                        and _repo_path(it.get("file")) == _repo_path(ai["file"]) and str(it.get("line")) == str(ai["line"])]
                if same:
                    it = same[0]
                    it["_absorbed"] = True   # 1 項目がまとめるのは捨てた指摘 1 件まで（同じ行の別の指摘を一緒に消さない）
                    # 捨てた指摘の高リスク（人の承認）は引き継ぐ（書き起こした summary・category で下げさせない）
                    hr, why = high_risk_of(ai, path_rules(a.rules or []))
                    if hr:
                        it["high_risk"] = True
                        it["high_risk_reason"] = "discarded:" + why
                    if ai.get("category") == "security":
                        it["category"] = "security"   # 捨てた指摘のセキュリティも引き継ぐ（昇格の検査に掛ける。42 周目の指摘）
                    if TIER_LEVEL[ai["tier"]] > TIER_LEVEL[it["tier"]]:
                        it["tier"] = ai["tier"]
                    continue
            n += 1
            it = dict(ai)
            # 捨てた Devin の指摘のセキュリティ（category=security）は保つ（高リスク・昇格の検査に掛ける。42 周目の指摘）
            it.update({"id": "auto-%d" % n, "category": ai.get("category") or "", "high_risk": False, "status": "open"})
            items.append(it)
        for it in items:
            it.pop("_absorbed", None)

    # セキュリティの指摘があれば深掘り（own-security）を要求する（SKILL の昇格条件 D を機械で守る）。
    # 捨てた Devin の指摘の自動の項目も含めるので、自動の項目を取り込んだ後に確かめる（42 周目の指摘）
    if a.run and not a.no_diff and a.escalate != "true" and any(it.get("category") == "security" for it in items):
        die("セキュリティの指摘（category=security）があります。own-security を回し、--escalate true で記録してください")

    # レビュアーごとの下限を、項目が覆っているかを確かめる（突合で 1 人分の指摘を丸ごと落とさない）
    if s:
        for name, info in s["sources"].items():
            need = LEVEL[info["level"]]
            if info.get("concrete"):
                # 読める指摘のある Devin は、読めた段で具体的な項目を照合する（判定の下限は parse の自動項目が保つ）
                need = LEVEL[info.get("concrete_level", info["level"])]
            if name.startswith("_") or need == 0:
                continue
            # 読める指摘のある Devin は、parse の自動項目（読めない形の警告）では覆わない（具体的な指摘を書き起こさせる）
            skip = ("table-check:", "parse:") if info.get("concrete") else ("table-check:",)
            covered = any(
                TIER_LEVEL[it["tier"]] >= need
                and name in [x.split(":", 1)[-1] for x in re.split(r"[+,\s]+", it["source"])
                             if not x.startswith(skip)]
                for it in items
            )
            if not covered:
                die("%s の結論は %s（%s）ですが、source に %s を含む %s 以上の項目がありません。"
                    "指摘を items に書き起こしてください（直さない指摘も、落とさずに resolve-item.sh で処理する）"
                    % (name, info["level"], info["detail"], name,
                       "BLOCK" if need == 2 else "MUST-ADDRESS"))

    # 高リスク（人の承認が要る）を機械的に足す。エージェントの申告は下げられない
    pats = path_rules(a.rules or [])
    for it in items:
        hr, why = high_risk_of(it, pats)
        if hr and not it["high_risk"]:
            it["high_risk"] = True
            it["high_risk_reason"] = why
        elif it["high_risk"]:
            it.setdefault("high_risk_reason", why or "reviewer")

    level = max([LEVEL[given], LEVEL[floor]] + [TIER_LEVEL[it["tier"]] for it in items])
    verdict = [k for k, v in LEVEL.items() if v == level][0]
    if LEVEL[verdict] > LEVEL[given]:
        print("[ai-review] 結論を %s → %s に引き上げました（生出力・項目から機械的に決まる下限）"
              % (given, verdict), file=sys.stderr)

    # 前回の記録で fixed にした項目は、HEAD が進んだ新しいレビューで再レビュー済みとして残す
    prev_fixed = []
    carried = []
    incremental = scope.get("scope") == "incremental"
    changed = set()
    taken = {str(it["id"]) for it in items}

    def carry_id(iid):
        """引き継ぐ項目の ID。今回の項目・先に引き継いだ項目と重なれば番号を足す（resolve-item が最初の 1 件しか触れないため）"""
        iid = str(iid)
        base = iid if iid.startswith("carry-") else "carry-" + iid
        cid, n = base, 2
        while cid in taken:
            cid, n = "%s-%d" % (base, n), n + 1
        taken.add(cid)
        return cid
    if incremental and a.run:
        # 削除・名前変更の旧パスも含む一覧（changed-files-all.nul。NUL 区切り）を使う。判定表用の changed-files.txt は
        # 削除を除き、改行区切りなので使わない。git が出したパスはそのまま比べる（strip や _repo_path の整形をすると、
        # 改行・末尾の空白・:行番号 を含む名前のファイルで別のパスを「差分にある」と見せかけられる。ai-review#5 の 8）。
        # newline="" で読む（既定の改行変換は CR を LF に変え、CR と LF だけが違う別のパスを一致させる）
        try:
            with open(os.path.join(a.run, "changed-files-all.nul"), encoding="utf-8", errors="surrogateescape",
                      newline="") as f:
                changed = {p for p in f.read().split("\0") if p}
        except OSError:
            # 一覧が無ければ、差分にあると確かめられないので fixed は open に戻る
            if os.path.exists(os.path.join(a.run, "changed-files-all.txt")):
                print("[ai-review] 注意: run ディレクトリの変更ファイルの一覧が古い形式（changed-files-all.txt）です。"
                      "fixed はすべて open に戻ります。run-reviews.sh を回し直してください", file=sys.stderr)
    if prev.get("branch") == a.branch and prev.get("head_sha") and prev.get("head_sha") != a.head:
        for it in prev.get("must_address") or []:
            if not isinstance(it, dict):
                continue
            if (it.get("status") == "fixed" and not it.get("re_reviewed_sha") and incremental
                    and not _in_diff(it.get("file"), changed, it.get("item_head") or prev["head_sha"])):
                # 差分レビューは差分の中しか見ないので、差分にそのファイルが無い fixed は確かめられていない。
                # 再レビュー済みにせず、open に戻して引き継ぐ（偽の fixed で BLOCK・高リスクを抜けさせない）
                c = dict(it, status="open")
                c["id"] = carry_id(it.get("id"))
                c["carried_from"] = prev.get("head_sha")
                # 項目を最初に記録した HEAD は上書きせずに持ち回る（_in_diff は、項目が指すファイルをその木で決める。
                # 直前の記録の木で決めると、間の周に足した同名のファイルで指す先をすり替えられる）
                c["item_head"] = it.get("item_head") or prev.get("head_sha")
                c["note"] = "fixed だったが、差分レビューの差分にこのファイルが無いので確かめられていない"
                c["reopened"] = True  # また fixed にしたら、次の周は全体で確かめる（heavy_fixed）
                carried.append(c)
            elif it.get("status") == "fixed" and not it.get("re_reviewed_sha"):
                c = dict(it)
                c["id"] = "prev-" + str(it.get("id"))
                c["re_reviewed_sha"] = a.head
                c["previous_head_sha"] = prev.get("head_sha")
                prev_fixed.append(c)
            elif incremental and carried_over(it):
                # 差分レビューは前回より前のコードを見直さないので、同じ指摘は出直さない。
                # 片づいていない項目（と、片づいた accepted）を引き継いで落とさない
                c = dict(it)
                c["id"] = carry_id(it.get("id"))
                c["carried_from"] = prev.get("head_sha")
                # 項目を最初に記録した HEAD は上書きせずに持ち回る（_in_diff は、項目が指すファイルをその木で決める。
                # 直前の記録の木で決めると、間の周に足した同名のファイルで指す先をすり替えられる）
                c["item_head"] = it.get("item_head") or prev.get("head_sha")
                if c.get("status") == "accepted":
                    # 理由が差分のどこ（別のファイルの呼び出し元など）に依存するかは機械では分からない。
                    # HEAD が進んだので、検証と人の承認をやり直す（理由そのものは残す）
                    c["verifier"] = "pending"
                    c.pop("approved_by", None)
                    c.pop("approval_note", None)
                carried.append(c)
    # 引き継いだ項目にも、今の高リスクの決まりを当てる（後から足した path ルールを含む）
    for c in carried:
        hr, why = high_risk_of(c, pats)
        if hr and c.get("high_risk") is not True:
            c["high_risk"] = True
            c["high_risk_reason"] = why
            c.pop("approved_by", None)
    if carried:
        level = max([level] + [TIER_LEVEL.get(it.get("tier"), 1) for it in carried])
        verdict = [k for k, v in LEVEL.items() if v == level][0]
    # 記録し直しでは、同じ項目（新しい項目・自動の項目・引き継ぎ・再レビュー済み）に付けた処理
    # （fixed・accepted・検証・承認）を引き継ぐ。照合は ID・file・summary がすべて同じこと
    if replaced:
        done = {str(it.get("id")): it for it in replaced.get("must_address") or []
                if isinstance(it, dict) and it.get("status") in ("fixed", "accepted")}
        keep = ("status", "history", "reason", "verifier", "verifier_note", "approved_by", "approval_note",
                "fixed_at", "fixed_note")
        for it in items + carried + prev_fixed:
            old = done.get(str(it.get("id")))
            if old and old.get("file") == it.get("file") and old.get("summary") == it.get("summary"):
                it.update({k: old[k] for k in keep if k in old})
    if verdict == "must-address" and not items and not carried:
        die("結論が must-address ですが項目がありません")

    rec = {
        "version": 3,
        "head_sha": a.head,
        "branch": a.branch,
        "mode": a.mode,
        "verdict": verdict,
        "floor_verdict": floor,
        "deep": bool(s and s["deep"]),
        "deep_recommended": bool(s and s["deep_recommended"]),
        "deep_recommend_reasons": (s["deep_recommend_reasons"] if s else []),
        "escalate": a.escalate == "true",
        "escalation_done": a.escalation_done == "true",
        "skipped_by_user": a.skipped_by_user == "true",
        "reason": a.reason or "",
        "report": a.report or "",
        "run": os.path.basename(os.path.normpath(os.path.abspath(a.run))) if a.run else "",
        "recorded_at": now(),
        "sources": (s["sources"] if s else {}),
        "must_address": items + carried + prev_fixed,
    }
    if a.mode == "branch" and not a.no_diff:
        # チェーンの記録（次の周の plan と pre-push が読む）
        rec["scope"] = scope.get("scope", "full")
        rec["chain_base"] = a.merge_base
        base_count = prev["full_count"] if chained else 0
        # 数えるのは「1 周目の全体」と「差分の周の後の全体」だけ。同じ HEAD や全体どうしの回し直しでは増やさない
        # （増やすと、最後の全体レビューを経ずに pre-push の full_count >= 2 を満たせる）
        counts = rec["scope"] == "full" and (not chained or prev.get("scope") == "incremental")
        rec["full_count"] = base_count + (1 if counts else 0)
        # 規模による深掘りが済んだか: 規模の昇格（C:・F:size）で深掘りした、または全体レビューで深掘りした
        # （ブランチ全体を深掘りしたので、規模の懸念も見ている）。ダミー実行の判定は規模を見ないので済んだ扱いにする
        # （実際の判定は AI_REVIEW_DRY_ESCALATION=real で試す）
        size_esc = isinstance(esc, dict) and any(str(r).startswith(("C:", "F:size")) for r in esc.get("reasons") or [])
        # ユーザーが明示して深掘りを飛ばした全体レビューも「済んだ」扱いにする（求め続けると、毎周全体と深掘りの要求になる）
        # 飛ばした扱いにするのは、昇格を求められたうえでユーザーが飛ばしたときだけ
        full_deep = rec["scope"] == "full" and (a.escalation_done == "true"
                                                or (a.escalate == "true" and a.skipped_by_user == "true"))
        dry_esc = isinstance(esc, dict) and esc.get("dry_run") is True
        rec["chain_size_escalated"] = bool((prev.get("chain_size_escalated") is True and chained)
                                           or (size_esc and a.escalation_done == "true" and rec["scope"] == "full") or full_deep or dry_esc)
        rec["chain_escalated"] = (prev.get("chain_escalated") is True) if chained else (a.escalate == "true")
        if rec["scope"] == "incremental":
            rec["since_sha"] = scope.get("since")
    elif a.no_diff:
        rec["scope"] = "none"
    if a.run and os.path.exists(os.path.join(a.run, "dry-run.flag")):
        # ダミー実行（AI_REVIEW_DRY_RUN=1）の結果。pre-push は AI_REVIEW_ALLOW_DRY=1 が無ければ拒む
        rec["dry_run"] = True
        print("[ai-review] 注意: ダミー実行の結果です。push の根拠になりません", file=sys.stderr)
    if a.mode == "branch" and not a.no_diff:
        # 同じ HEAD の run を記録し直すときのつなぎ先（1 段だけ）。前の記録とつながったときだけ残す（つながらなければ空）。
        # JSON の文字列で持つ（pre-push はファイル全体を grep するので、入れ子の dry_run などのキーを拾わせない）
        # 同じブランチの前の記録なら残す（記録し直しのときに、祖先かを git で確かめ直してからつなぐ）
        rec["_previous"] = (json.dumps({k: v for k, v in prev.items() if k != "_previous"}, ensure_ascii=False)
                            if prev.get("branch") == a.branch and prev.get("mode") == "branch" else "")
    if a.mode == "local":
        # 直前の branch の記録を持っておく（次の branch のレビューが、--local を挟んでも差分レビューのチェーンにつながる）
        b = (local_prev and branch_record(local_prev)) or (prev if prev.get("mode") == "branch" else None)
        # 1 段前の記録（_previous）も含めて丸ごと持つ（--local の後に、同じ branch の run を記録し直せるように）
        rec["_branch_record"] = json.dumps(b, ensure_ascii=False) if b else ""
    print(json.dumps(rec, ensure_ascii=False, indent=2))
    if rec["deep_recommended"]:
        print(safe("[ai-review] --deep を推奨: " + " / ".join(rec["deep_recommend_reasons"])), file=sys.stderr)


# ---------------------------------------------------------------- 未処理の判定（pre-push と同じ基準）

def item_ok(it, head):
    st = it.get("status")
    if st == "fixed":
        # fixed は「直したので再レビューが要る」。HEAD が進んだ新しいレビューで引き継がれたものだけ通す
        return bool(it.get("re_reviewed_sha")) and it.get("re_reviewed_sha") == head
    if st == "accepted":
        if it.get("verifier") != "upheld":
            return False
        if it.get("high_risk") is True and it.get("approved_by") != "human":
            return False
        return True
    return False


def unresolved(rec, head):
    items = rec.get("must_address") if isinstance(rec, dict) else None
    return [it for it in (items or []) if not isinstance(it, dict) or not item_ok(it, head)]


def cmd_check(a):
    try:
        with open(a.latest, encoding="utf-8") as f:
            rec = json.load(f)
    except (OSError, ValueError) as e:
        die("latest.json を読めません: %s" % e, 2)
    bad = unresolved(rec, a.head)
    if rec.get("scope") == "incremental" and not (
            isinstance(rec.get("full_count"), int) and rec["full_count"] >= FULL_REVIEWS_BEFORE_PUSH):
        print("-\t-\t-\t差分レビューの記録です。push の前に最後の全体レビューが要る"
              "（未処理の項目があれば先に片づける。片づいていれば /ai-review の再実行で全体を見る）")
        need_full = True
    else:
        need_full = False
    if rec.get("verdict") == "must-address" and not (rec.get("must_address") or []):
        # pre-push と同じ基準: must-address なのに項目が無い記録は壊れている
        print("-\t-\t-\tverdict=must-address なのに項目が無い（記録が壊れている）")
        sys.exit(1)
    for it in bad:
        if not isinstance(it, dict):  # 項目の形が壊れている（表示で落ちない）
            print("-\t-\t-\t項目の形が不正（記録が壊れている）")
            continue
        why = {
            "open": "未処理",
            "fixed": "fixed と記録済み。commit して /ai-review を再実行する",
        }.get(it.get("status"), "")
        if it.get("status") == "accepted":
            if it.get("verifier") != "upheld":
                why = "理由の検証が済んでいない（verifier=%s）" % it.get("verifier")
            else:
                why = "高リスクのため人の承認が要る"
        print(safe("%s\t%s\t%s:%s\t%s" % (it.get("id"), it.get("tier"), it.get("file"), it.get("line"), why)))
    sys.exit(1 if bad or need_full else 0)  # 全体レビューの不足と未処理の項目は、両方出してから止める


# ---------------------------------------------------------------- 1 件の処理

def cmd_resolve(a):
    try:
        with open(a.latest, encoding="utf-8") as f:
            rec = json.load(f)
    except (OSError, ValueError) as e:
        die("latest.json を読めません: %s" % e)
    items = rec.get("must_address") or []
    if a.list:
        for it in items:
            print(safe("%s\t%s\t%s\t%s:%s\t%s\tstatus=%s verifier=%s high_risk=%s approved_by=%s" % (
                it.get("id"), it.get("tier"), it.get("severity"), it.get("file"), it.get("line"),
                it.get("source"), it.get("status"), it.get("verifier", "-"),
                it.get("high_risk"), it.get("approved_by", "-"))))
        return
    target = [it for it in items if str(it.get("id")) == a.id]
    if not target:
        die("id=%s の項目がありません（--list で確認）" % a.id)
    it = target[0]
    hist = it.setdefault("history", [])
    ts = now()

    if a.action != "fixed" and rec.get("head_sha") != a.head:
        die("latest.json の head_sha（%s）と HEAD（%s）が違います。理由・検証・承認はレビューした"
            "コードに対して記録するものです。/ai-review を再実行してください" % (str(rec.get("head_sha"))[:7], a.head[:7]))
    if it.get("status") == "fixed" and it.get("re_reviewed_sha"):
        die("id=%s は再レビュー済みの引き継ぎ項目です。変更できません" % a.id)

    if a.action == "fixed":
        it["status"] = "fixed"
        it["fixed_at"] = ts
        it["fixed_note"] = a.note or ""
        for k in ("verifier", "verifier_note", "approved_by", "approval_note"):
            it.pop(k, None)
        hist.append({"at": ts, "action": "fixed", "note": a.note or ""})
        print("[ai-review] %s を fixed と記録しました。commit して /ai-review を再実行するまで push は通りません" % a.id,
              file=sys.stderr)
    elif a.action == "accepted":
        if not (a.reason or "").strip():
            die("--accepted には --reason（直さない理由。コードで確かめられる形で）が要ります")
        it["status"] = "accepted"
        it["reason"] = a.reason.strip()
        it["verifier"] = "pending"
        for k in ("verifier_note", "approved_by", "approval_note"):
            it.pop(k, None)
        hist.append({"at": ts, "action": "accepted", "reason": it["reason"]})
        print("[ai-review] %s を accepted（検証待ち）と記録しました。作業の文脈を持たない別のサブエージェントに"
              "理由をコードで検証させ、--verifier upheld|rejected で記録してください" % a.id, file=sys.stderr)
    elif a.action == "verifier":
        if it.get("status") != "accepted" or it.get("verifier") != "pending":
            die("id=%s は検証待ちではありません（status=%s verifier=%s）" % (a.id, it.get("status"), it.get("verifier")))
        if not (a.note or "").strip():
            die("--verifier には --note（検証したサブエージェントの結論の要約）が要ります")
        it["verifier_note"] = a.note.strip()
        hist.append({"at": ts, "action": "verifier", "result": a.verdict, "note": it["verifier_note"]})
        if a.verdict == "upheld":
            it["verifier"] = "upheld"
            if it.get("high_risk"):
                print("[ai-review] %s は高リスクです。ユーザーにチャットで承認を求め、明示の承認があったときだけ"
                      " --approve-human を記録してください（自分で承認しない）" % a.id, file=sys.stderr)
        else:
            it["verifier"] = "rejected"
            it["status"] = "open"
            print("[ai-review] %s の理由は検証で退けられました。open に戻しました（直すか、別の理由で出し直す）" % a.id,
                  file=sys.stderr)
    elif a.action == "approve":
        if not it.get("high_risk"):
            die("id=%s は高リスクではないので人の承認は要りません" % a.id)
        if it.get("status") != "accepted" or it.get("verifier") != "upheld":
            die("人の承認は、accepted かつ検証 upheld の項目にだけ記録できます")
        if not (a.note or "").strip():
            die("--approve-human には --note（承認の理由）が要ります")
        # 端末（/dev/tty）で ID を打ち込んだときだけ記録する。resolve-item.sh を経ずに gate.py を直接呼んでも同じ。
        # AI の Bash には端末が無い（疑似端末を作れば通せるので、技術的な強制ではない。DESIGN-v3.md）
        try:
            # 読み書き両用（r+）はシークできず例外になるので、読みと書きを分けて開く
            tty_in = open("/dev/tty", "r", encoding="utf-8")
            tty_out = open("/dev/tty", "w", encoding="utf-8")
        except OSError:
            ri = os.path.join(os.path.dirname(os.path.abspath(__file__)), "resolve-item.sh")
            die("人の承認は、ユーザー自身が端末で実行してください（端末がありません）:\n"
                "  %s --id %s --approve-human --note \"<承認の理由>\"" % (shlex.quote(ri), shlex.quote(a.id)))
        with tty_in, tty_out:
            tty_out.write("[ai-review] 項目 %s を人として承認します。確認のため ID を入力してください: " % safe(a.id))
            tty_out.flush()
            typed = tty_in.readline().strip()
        if typed != a.id:
            die("入力が ID と一致しないため記録しません")
        it["approved_by"] = "human"
        it["approval_note"] = a.note.strip()
        it["approved_at"] = ts
        hist.append({"at": ts, "action": "approved_by_human", "note": it["approval_note"]})

    left = unresolved(rec, rec.get("head_sha"))
    print(json.dumps(rec, ensure_ascii=False, indent=2))
    print("[ai-review] 未処理 %d 件" % len(left), file=sys.stderr)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = p.add_subparsers(dest="cmd", required=True)
    pdc = sp.add_parser("devin-cfg")
    pdc.add_argument("--src", required=True)
    pdc.add_argument("--dst", required=True)
    pdc.add_argument("--model", required=True)
    pdc.add_argument("--dry", action="store_true")
    pdc.add_argument("--record", default="")
    pdc.set_defaults(fn=cmd_devin_cfg)
    psb = sp.add_parser("devin-sandbox")
    psb.add_argument("--dst", required=True)
    psb.add_argument("--exe", action="append", default=[])
    psb.add_argument("--launch-exe", action="append", default=[])
    psb.add_argument("--with-python", action="store_true")
    psb.add_argument("--write-dir", action="append", default=[])
    psb.add_argument("--deny-read", action="append", default=[])
    psb.add_argument("--allow-read", action="append", default=[])
    psb.add_argument("--allow-read-file", action="append", default=[])
    psb.add_argument("--proxy-port", type=int, default=None)
    psb.add_argument("--signed-id", default="")
    psb.add_argument("--deny-write", action="append", default=[])
    psb.add_argument("--signed-read-file", action="append", default=[])
    psb.add_argument("--deny-read-file", action="append", default=[])
    psb.set_defaults(fn=cmd_devin_sandbox)
    pcg = sp.add_parser("codex-guard")
    pcg.add_argument("--config", required=True)
    pcg.add_argument("--project", action="append", default=[])
    pcg.set_defaults(fn=cmd_codex_guard)
    pck = sp.add_parser("codex-skills")
    pck.add_argument("--config", required=True)
    pck.set_defaults(fn=cmd_codex_skills)
    ptc = sp.add_parser("devin-tmp-check")
    ptc.add_argument("--path", required=True)
    ptc.set_defaults(fn=cmd_devin_tmp_check)
    pgw = sp.add_parser("devin-gitwrap")
    pgw.add_argument("--dst", required=True)
    pgw.add_argument("--git", required=True)
    pgw.add_argument("--git-dir", default="")
    pgw.add_argument("--work-tree", default="")
    pgw.set_defaults(fn=cmd_devin_gitwrap)
    pmf = sp.add_parser("devin-manifest")
    pmf.add_argument("--root", required=True)
    pmf.add_argument("--save", default="")
    pmf.add_argument("--compare", default="")
    pmf.set_defaults(fn=cmd_devin_manifest)
    prd = sp.add_parser("devin-redact")
    prd.add_argument("--secrets-from", action="append", required=True)
    prd.add_argument("--allow-missing", action="store_true")
    prd.add_argument("files", nargs="*")
    prd.set_defaults(fn=cmd_devin_redact)
    pdm = sp.add_parser("devin-models")
    pdm.add_argument("--export", required=True)
    pdm.add_argument("--creds-name", action="append", default=[])
    pdm.add_argument("--secrets-from", action="append", default=[])
    pdm.add_argument("--allow-missing", action="store_true")
    pdm.set_defaults(fn=cmd_devin_models)
    pdn = sp.add_parser("devin-count")
    pdn.add_argument("--file", required=True)
    pdn.set_defaults(fn=cmd_devin_count)

    t = sp.add_parser("table-check")
    t.add_argument("--output", required=True)
    t.add_argument("--files", required=True)
    t.set_defaults(fn=cmd_table_check)

    s = sp.add_parser("summary")
    s.add_argument("--run", required=True)
    s.set_defaults(fn=cmd_summary)

    r = sp.add_parser("record")
    r.add_argument("--run", default="")
    r.add_argument("--verdict", required=True, choices=list(LEVEL))
    r.add_argument("--items", default="")
    r.add_argument("--head", required=True)
    r.add_argument("--branch", default="")
    r.add_argument("--mode", default="branch")
    r.add_argument("--escalate", default="false")
    r.add_argument("--escalation-done", default="false")
    r.add_argument("--skipped-by-user", default="false")
    r.add_argument("--reason", default="")
    r.add_argument("--report", default="")
    r.add_argument("--previous", default="")
    r.add_argument("--rules", action="append")
    r.add_argument("--no-diff", action="store_true")
    r.add_argument("--merge-base", default="")
    r.add_argument("--prev-ancestor", default="false")
    r.set_defaults(fn=cmd_record)

    pl = sp.add_parser("plan")
    pl.add_argument("--latest", required=True)
    pl.add_argument("--head", required=True)
    pl.add_argument("--branch", required=True)
    pl.add_argument("--merge-base", required=True)
    pl.add_argument("--prev-ancestor", default="false")
    pl.add_argument("--prev-head", default="")
    pl.add_argument("--files", type=int, required=True)
    pl.add_argument("--added", type=int, required=True)
    pl.add_argument("--rules", action="append")
    pl.add_argument("--full", action="store_true")
    pl.add_argument("--dry", action="store_true")
    pl.add_argument("--incremental", action="store_true", help="規模に関係なく、つながっていれば差分レビューにする（/ai-review-fix の 2 周目以降）")
    pl.set_defaults(fn=cmd_plan)

    ms = sp.add_parser("merge-secrets")
    ms.add_argument("--esc", required=True)
    ms.add_argument("--full", default="")
    ms.set_defaults(fn=cmd_merge_secrets)

    fe = sp.add_parser("force-escalation")
    fe.add_argument("--scope", required=True)
    fe.add_argument("--esc", required=True)
    fe.set_defaults(fn=cmd_force_escalation)

    c = sp.add_parser("check")
    c.add_argument("--latest", required=True)
    c.add_argument("--head", required=True)
    c.set_defaults(fn=cmd_check)

    v = sp.add_parser("resolve")
    v.add_argument("--latest", required=True)
    v.add_argument("--head", default="")
    v.add_argument("--list", action="store_true")
    v.add_argument("--id", default="")
    v.add_argument("--action", choices=["fixed", "accepted", "verifier", "approve"])
    v.add_argument("--reason", default="")
    v.add_argument("--verdict", choices=["upheld", "rejected"])
    v.add_argument("--note", default="")
    v.set_defaults(fn=cmd_resolve)

    a = p.parse_args()
    if a.cmd == "resolve" and not a.list:
        if not a.id or not a.action:
            die("--id と処理（--fixed / --accepted / --verifier / --approve-human）が要ります")
        if a.action == "verifier" and not a.verdict:
            die("--verifier には upheld か rejected を付けてください")
    a.fn(a)


if __name__ == "__main__":
    main()
