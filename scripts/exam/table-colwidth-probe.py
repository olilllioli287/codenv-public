#!/usr/bin/env python3
"""C634：聊天室 Markdown 表格第一欄被擠成多行（「12/2（三）」被拆成三行、旁邊長欄留白）。

成因：chat.css 的 body 有 overflow-wrap:anywhere，表格儲存格會繼承，最小寬度趨近一個字，
自動排版時第一欄就被壓到最窄。
修法（方案 D，門檻 16）：
  ① chat.css：刪除 .md td／.md th 的 overflow-wrap:break-word，只保留 .md td.nw／.md th.nw 的 nowrap。
  ② chat.js tablecell：16 字以內的格子加 class nw。門檻 16 的理由：800px 下 13–16 字的第一欄
     （例如「2025/12/02（星期三上）」）也要單行；窄視窗下 nowrap 的格子寬於欄位時，表格在 .tbl 內橫向捲動。
  ③ .tbl 保留 overflow-x:auto。
  ④ body 不動，表格以外照舊（anywhere：長網址仍在欄內換行）。

只用既有測試參數：--chat-claude（假引擎 scripts/exam/rc0701-fake-claude.py，[[OK:文字]] 原樣回答，
文字可含多行 Markdown 表格）、--chat-send、--chat-js、--chat-log。
用法：table-colwidth-probe.py <C634> <codenv-test.app> <暫存根目錄>

量測：--chat-js 的結果寫進 --chat-log，每行只保留前 300 字，所以每筆取樣的 JSON 都要很短。
  800px（#wb-root 設 800px，對應截圖寬度）：
    (a)  第一欄「12/2（三）」行數＝1。行數用 Range.getClientRects 數，不看儲存格高度（列高會被同列其他欄撐高）。
    (a2) 第一欄「2025/12/02（星期三上）」16 字，行數＝1。
    (b)  第一欄 80 字無空白網址：行數>1（規格原文）；整頁 scrollWidth<=clientWidth。
  360px（窄視窗：#wb-root 設 360px、padding 14px＝chat.css 的 max-width:560px 規則，內容寬 332）：
    (c)  元素級判定（容許 1px）：不在 .tbl 內且右緣超出內容區的元素＝0；.tbl 本身超出內容區的數量＝0。
         另一列「第一欄 16 個全形字」：該表在自己的 .tbl 內橫向捲動（.tbl 溢出 >1px），且元素級溢出仍＝0。
    (d)  同一則回覆的 80 字無空白段落、程式碼區塊長字串：行數>1；computed overflow-wrap 仍是 anywhere（④）。
  文件級 scrollWidth 只列為資訊：測試視窗寬 872，文件級值永遠是 872 對 872，看不出窄欄撐破，所以 (c) 不用它判定。

修前失敗（舊 App，即未套用本次修改的 build：probe-apps/codenv-main2.app，實測）：
  (a)  失敗：第一欄「12/2（三）」3 行、欄寬 59px（overflow-wrap:anywhere 把最小寬度壓到趨近一個字）
  (a2) 失敗：第一欄「2025/12/02（星期三上）」3 行、欄寬 105px（white-space:normal）
  (c 16 字表) 失敗：.tbl 溢出只有 1px（邊框誤差），表格沒有在 .tbl 內捲動，而是把第一欄擠窄；同一 360px 下 12 個全形字第一欄為 6 行。
  (b)、(c 元素級)、(d) 通過。
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import signal
import subprocess
import sys
import time
import psread  # 同目錄的 ps 讀取工具（與 bg-typing-0700u-probe.py 共用）

ROOT = pathlib.Path(__file__).resolve().parents[2]
FAKE_CLAUDE = ROOT / "scripts" / "exam" / "rc0701-fake-claude.py"
FAKE_AGY_REPO = str(pathlib.Path(__file__).resolve().parent / "fake-agy-noop")   # 放在 repo 裡的假 agy（不放 /private/tmp）
FAKE_AGY = pathlib.Path(os.environ.get("CODENV_TEST_AGY_BIN") or FAKE_AGY_REPO)

URL80 = "https://example.com/" + "a" * 60   # 80 字、無空白的網址
LONG80 = "abcdefghij" * 8                   # 80 字、無空白、無斷點的字串
A_FIRST = "12/2（三）"
A2_FIRST = "2025/12/02（星期三上）"            # 16 字
C12 = "一二三四五六七八九十甲乙"               # 12 個全形字
C16 = "一二三四五六七八九十甲乙丙丁戊己"        # 16 個全形字
assert len(URL80) == 80 and len(LONG80) == 80
assert len(A2_FIRST) == 16 and len(C16) == 16 and len(C12) == 12

PROSE_A = "這是一段大約四十個字的長句子用來測試第二欄的寬度與換行行為是否正常運作以及表格的排版"
PROSE_B = "第三欄也放一段長句子同樣大約四十個字左右讓表格需要分配寬度給各欄位"
PROSE_URL = "這一欄是較長的中文句子用來讓表格在寬度不足時需要分配空間，檢查網址欄會不會換行"
PROSE_C = "這一欄是較長的中文句子用來讓表格在窄視窗下需要分配寬度並檢查整頁有沒有橫向捲軸"

# 回覆內容：五張表（下方 JS 用的索引 0～4）＋段落＋程式碼區塊。
#   0 (a)  12/2（三）第一欄            1 (b)  80 字網址第一欄
#   2 (c)  12 個全形字第一欄＋網址欄    3 (a2) 2025/12/02（星期三上）第一欄
#   4 (c)  16 個全形字第一欄（須在自己的 .tbl 內捲動）
# 假引擎的 [[OK:…]] 用非貪婪比對到第一個 ]]，內文不含 ]]。
REPLY = "\n".join([
    "| 日期 | 說明 | 備註 |", "|---|---|---|",
    f"| {A_FIRST} | {PROSE_A} | {PROSE_B} |", "",
    "| 網址 | 說明 |", "|---|---|",
    f"| {URL80} | {PROSE_URL} |", "",
    "| 日期 | 說明 | 網址 |", "|---|---|---|",
    f"| {C12} | {PROSE_C} | {URL80} |", "",
    "| 日期 | 說明 | 備註 |", "|---|---|---|",
    f"| {A2_FIRST} | {PROSE_A} | {PROSE_B} |", "",
    "| 代號 | 說明 | 備註 |", "|---|---|---|",
    f"| {C16} | {PROSE_A} | {PROSE_B} |", "",
    "段落：" + LONG80, "",
    "```", "code " + LONG80, "```",
])
MSG = "[[OK:" + REPLY + "]]"

# 共用：數一個元素的文字行數（每個不同的 top 算一行）與文字區塊高度。
LN = ("function ln(e){var r=document.createRange();r.selectNodeContents(e);var s={},t=1e9,b=-1e9,q=r.getClientRects();"
      "for(var i=0;i<q.length;i++){if(q[i].height>0){s[Math.round(q[i].top)]=1;t=Math.min(t,q[i].top);b=Math.max(b,q[i].bottom);}}"
      "return [Object.keys(s).length,Math.round(b-t)];}")

JS_800 = ("(function(){" + LN + "var R=document.getElementById('wb-root');var o=R.style.width;"
          "try{R.style.width='800px';var T=document.querySelectorAll('.turn.assistant .md .tbl table');"
          "var a=T[0].querySelector('tbody td');var u=T[1].querySelector('tbody td');"
          "var v=T[1].querySelectorAll('tbody td')[1];var a2=T[3].querySelector('tbody td');"
          "var la=ln(a);var lu=ln(u);var tw=[];"
          "for(var i=0;i<T.length;i++){tw.push([Math.round(T[i].getBoundingClientRect().width),Math.round(T[i].parentNode.getBoundingClientRect().width)]);}"
          "var res={n:T.length,a:[la[0],la[1],Math.round(a.getBoundingClientRect().width),getComputedStyle(a).overflowWrap],"
          "u:[lu[0],Math.round(u.getBoundingClientRect().width),getComputedStyle(u).overflowWrap],"
          "v:[ln(v)[0],Math.round(v.getBoundingClientRect().width)],"
          "a2:[ln(a2)[0],Math.round(a2.getBoundingClientRect().width),getComputedStyle(a2).whiteSpace],"
          "tw:tw,sw:document.documentElement.scrollWidth,cw:document.documentElement.clientWidth};"
          "return JSON.stringify(res);"
          "}catch(e){return JSON.stringify({err:String(e).slice(0,80)});}finally{R.style.width=o;}})()")

JS_360 = ("(function(){" + LN + "var R=document.getElementById('wb-root');var o=R.style.width;"
          "var pl=R.style.paddingLeft;var pr0=R.style.paddingRight;"
          "try{R.style.width='360px';R.style.paddingLeft='14px';R.style.paddingRight='14px';"
          "var T=document.querySelectorAll('.turn.assistant .md .tbl table');"
          "var c=T[2].querySelector('tbody td');var u=T[2].querySelectorAll('tbody td')[2];var tb16=T[4].parentNode;"
          "var P=null,C=null;var ps=document.querySelectorAll('.turn.assistant .md p');"
          "for(var i=0;i<ps.length;i++){if(ps[i].textContent.indexOf('abcdefghijabcdefghij')>=0)P=ps[i];}"
          "var cs=document.querySelectorAll('.turn.assistant .md pre code');"
          "for(var k=0;k<cs.length;k++){if(cs[k].textContent.indexOf('abcdefghijabcdefghij')>=0)C=cs[k];}"
          "var lim=R.getBoundingClientRect().right-parseFloat(getComputedStyle(R).paddingRight);"
          "var els=R.querySelectorAll('*');var out=0;"
          "for(var j=0;j<els.length;j++){if(els[j].closest('.tbl'))continue;if(els[j].getBoundingClientRect().right>lim+1)out++;}"
          "var tbo=0;for(var q=0;q<T.length;q++){if(T[q].parentNode.getBoundingClientRect().right>lim+1)tbo++;}"
          "var res={n:T.length,c:[ln(c)[0],getComputedStyle(c).whiteSpace],u:ln(u)[0],"
          "c16:tb16.scrollWidth-tb16.clientWidth,out:out,tbo:tbo,"
          "p:P?[ln(P)[0],getComputedStyle(P).overflowWrap]:null,pre:C?[ln(C)[0],getComputedStyle(C).overflowWrap]:null,"
          "sw:document.documentElement.scrollWidth,cw:document.documentElement.clientWidth};"
          "return JSON.stringify(res);"
          "}catch(e){return JSON.stringify({err:String(e).slice(0,80)});}"
          "finally{R.style.width=o;R.style.paddingLeft=pl;R.style.paddingRight=pr0;}})()")

# 取樣時間從 App 啟動起算；送出在 2 秒。五張表要到 9 秒左右才全部畫出來（前一輪在 5 秒量測時儲存格還沒出現），
# 所以量測放在 10 秒之後。
SAMPLES = [(10.0, JS_800), (10.5, JS_360)]


def check(label: str, passed: bool, detail: str = "") -> bool:
    print(f"{'通過' if passed else '失敗'}：{label}" + (f"；{detail}" if detail else ""), flush=True)
    return passed


def ps_rows() -> list[tuple[int, int, str]]:
    return psread.pid_ppid_command()


def app_pids(state: pathlib.Path) -> list[int]:
    return [pid for pid, _pp, cmd in ps_rows()
            if str(state) in cmd and "--state-dir" in cmd and "/Contents/MacOS/Workbench" in cmd]


def kill_tree(state: pathlib.Path) -> bool:
    rows = ps_rows()
    roots = app_pids(state)
    seen: set[int] = set()
    frontier = list(roots)
    while frontier:
        parent = frontier.pop()
        for pid, ppid, _c in rows:
            if ppid == parent and pid not in seen:
                seen.add(pid)
                frontier.append(pid)
    for pid in list(roots) + sorted(seen):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and app_pids(state):
        time.sleep(0.2)
    for pid in app_pids(state):
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    # 假 Claude 的記錄資料夾在暫存根目錄（base/rec），不在 state 底下，所以用 base 比對
    leftover = [pid for pid, _pp, cmd in ps_rows() if "rc0701-fake-claude.py" in cmd and str(state.parent) in cmd]
    return not app_pids(state) and not leftover


def parse_samples(log: pathlib.Path) -> list[dict]:
    """chat.log 裡 `JS ... => {…}` 的行；依出現順序回傳解析後的 JSON。"""
    samples = []
    if not log.is_file():
        return samples
    for line in log.read_text(encoding="utf-8", errors="replace").splitlines():
        if not line.startswith("JS"):
            continue
        m = re.search(r"=>\s*(\{.*\})\s*$", line)
        if not m:
            continue
        try:
            samples.append(json.loads(m.group(1)))
        except json.JSONDecodeError:
            continue
    return samples


def launch(app: pathlib.Path, base: pathlib.Path) -> tuple[list[dict], bool]:
    state = base / "state"
    project = base / "proj"
    rec = base / "rec"
    for d in (state / "compact-state", state / ".claude", project, rec):
        d.mkdir(parents=True, exist_ok=True)
    log = base / "chat.log"
    if log.exists():
        log.unlink()
    # 假 Claude 要一個記錄資料夾當第一個參數，所以包一層 wrapper（放在暫存根目錄裡）
    wrap = base / "fake-claude.sh"
    wrap.write_text(f"#!/bin/sh\nexec /usr/bin/python3 {FAKE_CLAUDE} {rec}\n", encoding="utf-8")
    wrap.chmod(0o755)
    env = os.environ.copy()
    env["CODENV_COMPACT_DIR"] = str(state / "compact-state")
    env["CODENV_POOL_USAGE_FILE"] = str(state / "pool-usage.json")
    cmd = [
        "/usr/bin/open", "-g", "-n", str(app), "--args",
        "--state-dir", str(state), "--claude-home", str(state / ".claude"),
        "--background", "--test-screen", "ipad", "--test-hidden", "--usage-fake",
        "--agy-bin", str(FAKE_AGY), "--chat-claude", str(wrap), "--chat-log", str(log),
        "--new-conv-at", f"1:{project}", "--chat-send", f"2:{MSG}",
    ]
    for t, js in SAMPLES:
        cmd += ["--chat-js", f"{t}:{js}"]
    cmd += ["-NSAppSleepDisabled", "YES", "-ApplePersistenceIgnoreState", "YES"]
    opened = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    if not check("open -g 啟動測試實例", opened.returncode == 0, f"exit={opened.returncode}"):
        return [], False
    deadline = time.monotonic() + SAMPLES[-1][0] + 60
    samples: list[dict] = []
    while time.monotonic() < deadline:
        samples = parse_samples(log)
        if len(samples) >= len(SAMPLES):
            break
        time.sleep(0.5)
    rows = ps_rows()
    roots = set(app_pids(state))
    agy_child = [c for _p, pp, c in rows if pp in roots and "agy -p=" in c]
    check("未啟動真 agy 子程序", not agy_child, f"數量={len(agy_child)}")
    stopped = kill_tree(state)
    check("測試 App 與假引擎已停止", stopped)
    print("原始取樣：" + json.dumps(samples, ensure_ascii=False), flush=True)
    return samples, stopped and not agy_child


def evaluate(samples: list[dict]) -> bool:
    s8, s3 = samples
    for name, s in (("800px", s8), ("360px", s3)):
        if "err" in s:
            return check(f"[{name}] 量測 JS 執行成功", False, str(s["err"]))
    ok = True
    a, u, v, a2 = s8["a"], s8["u"], s8["v"], s8["a2"]
    ok &= check("(a) [800px] 第一欄「12/2（三）」行數＝1（不被擠成多行）",
                a[0] == 1, f"行數={a[0]} 文字區塊高={a[1]} 欄寬={a[2]} overflow-wrap={a[3]}")
    ok &= check("(a2) [800px] 第一欄「2025/12/02（星期三上）」16 字行數＝1",
                a2[0] == 1, f"行數={a2[0]} 欄寬={a2[1]} white-space={a2[2]}")
    ok &= check("(b) [800px] 第一欄 80 字無空白網址行數>1（規格原文）",
                u[0] > 1, f"行數={u[0]} 網址欄寬={u[1]} overflow-wrap={u[2]}；說明欄行數={v[0]} 寬={v[1]}")
    ok &= check("(b) [800px] 整頁沒有橫向捲軸（文件級 scrollWidth<=clientWidth）",
                s8["sw"] <= s8["cw"], f"sw={s8['sw']} cw={s8['cw']}")
    print(f"資訊：[800px] 各表（表寬, .tbl 寬）={s8['tw']}；相等表示表格填滿、沒有右側留白", flush=True)
    ok &= check("(c) [360px] 不在 .tbl 內、且右緣超出內容區的元素＝0（容許 1px）",
                s3["out"] == 0, f"數量={s3['out']}")
    ok &= check("(c) [360px] .tbl 本身超出內容區的數量＝0（容許 1px）",
                s3["tbo"] == 0, f"數量={s3['tbo']}")
    ok &= check("(c) [360px] 第一欄 16 個全形字：該表在自己的 .tbl 內橫向捲動（.tbl 溢出 >1px）且元素級溢出＝0",
                s3["c16"] > 1 and s3["out"] == 0, f".tbl 溢出={s3['c16']}px（1px 以內為邊框誤差）")
    print(f"資訊：[360px] 12 個全形字第一欄行數={s3['c'][0]} white-space={s3['c'][1]}；網址欄行數={s3['u']}；"
          f"文件級 sw/cw={s3['sw']}/{s3['cw']}（視窗寬 872，文件級判斷力弱，僅供參考）", flush=True)
    p, pre = s3["p"], s3["pre"]
    ok &= check("(d) [360px] 80 字無空白段落仍換行（行數>1）",
                p is not None and p[0] > 1, f"行數={None if p is None else p[0]}")
    ok &= check("(d) [360px] 程式碼區塊長字串仍換行（行數>1）",
                pre is not None and pre[0] > 1, f"行數={None if pre is None else pre[0]}")
    ok &= check("(d) 段落與程式碼的 overflow-wrap 仍是 anywhere（④ body 照舊）",
                p is not None and pre is not None and p[1] == "anywhere" and pre[1] == "anywhere",
                f"段落={None if p is None else p[1]} 程式碼={None if pre is None else pre[1]}")
    ok &= check("回覆裡五張表都渲染出來", s8["n"] == 5 and s3["n"] == 5, f"表數={s8['n']}/{s3['n']}")
    if a[0] != 1 or a2[0] != 1:
        print("修前失敗說明：第一欄被擠成多行，是 overflow-wrap:anywhere 把儲存格最小寬度壓到趨近一個字造成的，"
              "就是這次要修的症狀。修後 16 字以內的格子有 nw、整格不換行，應為 1 行。", flush=True)
    if s3["c16"] <= 1:
        print("修前失敗說明：第一欄 16 個全形字那張表沒有在 .tbl 內捲動，而是被擠成很多行；"
              "修後應保持單行，由 .tbl 橫向捲動。", flush=True)
    return ok


def main() -> int:
    if len(sys.argv) != 4 or sys.argv[1] != "C634":
        print("用法：table-colwidth-probe.py <C634> <codenv-test.app> <暫存根目錄>", file=sys.stderr)
        return 2
    app, root = pathlib.Path(sys.argv[2]).resolve(), pathlib.Path(sys.argv[3]).resolve()
    if not (app / "Contents" / "MacOS" / "Workbench").is_file():
        print(f"找不到測試 App：{app}", file=sys.stderr)
        return 2
    if not FAKE_CLAUDE.is_file() or not FAKE_AGY.is_file() or not os.access(FAKE_AGY, os.X_OK):
        print("缺假 Claude 或假 agy", file=sys.stderr)
        return 2
    base = root / "c634-table"
    base.mkdir(parents=True, exist_ok=True)
    samples, clean = launch(app, base)
    ok = clean
    ok &= check("取得全部量測取樣", len(samples) == len(SAMPLES), f"取得 {len(samples)}/{len(SAMPLES)}")
    if len(samples) == len(SAMPLES):
        ok &= evaluate(samples)
    check("C634 全部驗收項目", ok)
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
