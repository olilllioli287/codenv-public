#!/usr/bin/env python3
"""C518 原生考卷探針：點引用「加入」後自動聚焦輸入框（狀態斷言＋純邏輯，不模擬真滑鼠、不搶焦點）。

「我現在點這個引用就是沒辦法自動啟用文字框，我還需要滑鼠點擊一次文字對話框」。
規格：按引用「加入」一則訊息後（引用數增加）焦點回到輸入框（走 focusInput()）；
取消引用、chip 的 ×、syncWeb／還原草稿造成的引用變動、輸入框鎖住時，焦點都不變。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/c518-quote-focus-probe.py C518 <worktree 根目錄>

環境變數：
  EXAM_APP              必填，測試版 codenv.app 路徑（禁止指向正式 ~/Applications/codenv.app）
  CODENV_TEST_AGY_BIN   選用，外部 no-op 假 agy（內容須僅為 #!/bin/sh + exit 0）；未設時於暫存目錄自建
  C518_EXAM_KEEP        設為 "1" 時保留暫存資料夾與隔離 suite
  C518_SKIP_SWIFT       僅供出題員自測判題邏輯；正式跑不設（設了判 FAIL）

驗法限制：不搶焦點、不叫 App 到前景、不模擬真滑鼠；以 open -g -n … --background --test-hidden 啟動。
探針（--quote-focus-probe）走與網頁 quotes 訊息等價的 Swift 路徑（testApplyQuoteMessage）。
本題不涉及版面，不帶 --usage-panel-screen；只帶 --test-screen ipad 固定視窗大小。

隔離保證：
  - 僅用 /private/tmp/codenv-test/c518-quotefocus-<MARKER> 底下專屬 --state-dir（3 次獨立實例各一個）
  - 聊天室標題 qf-<MARKER>、state-dir 名稱含隨機 UUID 標記；結束後只讀一次正式 state.json 找不到標記（含對照組，見 prod_state_guard.py；不比 mtime）
  - 不更換 HOME、不碰正式偏好／state.json／正式 codenv.app
  - 收尾只對命令列含本次專屬 --state-dir 的 PID 送 SIGTERM/SIGKILL

各斷言失敗條件（修前基線預期，舊版 8ad336e；本題不實跑舊版，施工節點另用舊 App 副本實測，見 exam-report）：
  - 舊版無 --quote-focus-probe 旗標 → 不輸出檔，逾時 FAIL。
  - 舊版無 QuoteFocusTests／shouldFocusInputAfterQuoteChange → swift test 編譯失敗或找不到摘要／N<4 → FAIL；靜態檢查也 FAIL。
  - 加入後焦點仍在網頁、取消後被改成輸入框、鎖住時仍聚焦、缺 key、added_count≠1 → FAIL。
  - 加入前焦點不是網頁（after_remove 不像網頁焦點、或 after_add 與 after_remove 相同）→ 題目空轉，判 FAIL。
  - 輸出含探針內部字串（引用 qid、鎖住原因文字、標記）→ FAIL（隱私：不記輸入文字）。
"""

from __future__ import annotations

import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import time
from typing import Any

_SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(_SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPT_DIR))

import prod_state_guard as psg  # noqa: E402

try:
    import psread  # type: ignore
except ImportError:
    psread = None  # type: ignore

TEMP_ROOT = pathlib.Path("/private/tmp/codenv-test")
PROD_APP_PATH = pathlib.Path.home() / "Applications" / "codenv.app"

WAIT_TIMEOUT_SEC = 40.0
STOP_TIMEOUT_SEC = 6.0
SWIFT_TIMEOUT_SEC = 1500
RUNS = 3

INPUT_LABEL = "聊天輸入框"
REQUIRED_KEYS = ("first_responder_after_add", "after_remove", "after_add_locked", "added_count")
PROBE_INTERNAL_STRINGS = ("quote-focus-probe", "測試鎖住")  # 探針內部寫進引用／鎖住的字串，輸出不得含
QUOTE_CLASS = "QuoteFocusTests"
MIN_TESTS = 4
NAMED_TESTS = (
    "testAddingQuoteShouldFocusInput",
    "testRemovingQuoteShouldNotFocusInput",
    "testLockedInputShouldNotFocusInput",
    "testSyncAndNonUserSourcesShouldNotFocusInput",
)


class Recorder:
    def __init__(self) -> None:
        self.total = 0
        self.failed = 0

    def check(self, label: str, passed: bool, detail: Any = "") -> bool:
        ok = bool(passed)
        self.total += 1
        if not ok:
            self.failed += 1
        detail_str = detail if isinstance(detail, str) else repr(detail)
        if len(detail_str) > 300:
            detail_str = detail_str[:300] + "…"
        print(f"{'PASS' if ok else 'FAIL'}：{label}" + (f"｜{detail_str}" if detail_str else ""), flush=True)
        return ok

    def info(self, text: str) -> None:
        print(f"資訊：{text}", flush=True)


# ───────────────────────── 程序與假 agy ─────────────────────────

def find_pids_for_state_dir(state_dir: str) -> list[int]:
    if psread is not None and hasattr(psread, "list_processes"):
        return [int(pid) for pid, cmd in psread.list_processes() if state_dir in cmd and "Workbench" in cmd]
    proc = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True, check=False)
    pids: list[int] = []
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit() and state_dir in parts[1] and "Workbench" in parts[1]:
            pids.append(int(parts[0]))
    return pids


def stop_state_dir_processes(state_dir: str) -> None:
    for pid in find_pids_for_state_dir(state_dir):
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + STOP_TIMEOUT_SEC
    while time.monotonic() < deadline:
        if not find_pids_for_state_dir(state_dir):
            return
        time.sleep(0.2)
    for pid in find_pids_for_state_dir(state_dir):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def prepare_fake_agy(work_root: pathlib.Path) -> tuple[pathlib.Path, bool]:
    env_raw = os.environ.get("CODENV_TEST_AGY_BIN", "").strip()
    if env_raw:
        p = pathlib.Path(env_raw)
    else:
        p = work_root / "fake-agy-noop"
        p.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        p.chmod(0o755)
    try:
        compact = re.sub(r"\s+", "", p.read_text(encoding="utf-8", errors="replace"))
        ok = p.is_file() and os.access(p, os.X_OK) and compact == "#!/bin/shexit0"
    except OSError:
        ok = False
    return p, ok


# ───────────────────────── 探針輸出解析與判題（純函式，附對照組） ─────────────────────────

def parse_probe_output(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def is_web_focus(v: str) -> bool:
    """網頁焦點：非輸入框、非 nil／空，且型別名稱像 WebKit 的視圖（WKWebView／WKContentView…）。"""
    return bool(v) and v != INPUT_LABEL and v != "nil" and ("WK" in v or "Web" in v)


def judge_probe(kv: dict[str, str], raw_text: str, marker: str = "") -> list[tuple[str, bool, str]]:
    """回傳 [(斷言名稱, 是否通過, 細節)]。不通過的斷言絕不放寬。"""
    if "error" in kv:
        return [("探針無 error 輸出", False, kv["error"])]
    missing = [k for k in REQUIRED_KEYS if k not in kv]
    res: list[tuple[str, bool, str]] = [("輸出含全部必要 key", not missing, f"缺：{missing}" if missing else "完整")]
    if missing:
        return res
    add, rem, lock = kv["first_responder_after_add"], kv["after_remove"], kv["after_add_locked"]
    # 空轉守門：探針每步前都把焦點設回網頁，after_remove／after_add_locked 即「加入前焦點」的代表；必須是網頁
    res.append(("加入前焦點確實是網頁（after_remove 為網頁焦點，否則空轉判 FAIL）", is_web_focus(rem), f"after_remove={rem}"))
    res.append(("加入後焦點在輸入框（first_responder_after_add=聊天輸入框）", add == INPUT_LABEL, add))
    res.append(("取消引用後焦點不變、仍是網頁（after_remove 與加入前網頁焦點相同、不是輸入框）",
                is_web_focus(rem) and rem != INPUT_LABEL, rem))
    res.append(("加入確實改變了焦點（after_add ≠ after_remove，否則空轉）", add != rem, f"add={add} remove={rem}"))
    res.append(("輸入框鎖住時加入不聚焦（after_add_locked 不是輸入框、與網頁焦點相同）",
                lock != INPUT_LABEL and lock == rem, f"locked={lock} web={rem}"))
    res.append(("added_count=1", kv["added_count"] == "1", kv["added_count"]))
    leaked = [s for s in PROBE_INTERNAL_STRINGS + ((marker,) if marker else ()) if s in raw_text]
    res.append(("輸出不含任何輸入文字／探針內部字串（隱私）", not leaked, f"洩漏={leaked}"))
    return res


def good_sample() -> tuple[dict[str, str], str]:
    text = (f"first_responder_after_add={INPUT_LABEL}\nafter_remove=WKWebView\n"
            "after_add_locked=WKWebView\nadded_count=1\n")
    return parse_probe_output(text), text


def judge_all_pass(kv: dict[str, str], raw: str, marker: str = "") -> bool:
    r = judge_probe(kv, raw, marker)
    return bool(r) and all(ok for _, ok, _ in r)


def control_group(rec: Recorder) -> None:
    """判題邏輯對照組：好樣本必過；每種壞法必被拒。"""
    kv, raw = good_sample()
    rec.check("[對照組] 正常輸出（修後預期）被判 PASS", judge_all_pass(kv, raw), "good sample")
    # WKContentView 這類 WebKit 內部視圖也算網頁焦點
    k_wk = dict(kv, after_remove="WKContentView", after_add_locked="WKContentView")
    rec.check("[對照組] 網頁焦點為 WKContentView 仍判 PASS",
              judge_all_pass(k_wk, raw.replace("WKWebView", "WKContentView")), "ok")
    bads: list[tuple[str, dict[str, str], str]] = []

    def mutate(name: str, key: str, val: str) -> None:
        k2 = dict(kv)
        k2[key] = val
        lines = [f"{k}={k2[k]}" for k in REQUIRED_KEYS]
        bads.append((name, k2, "\n".join(lines) + "\n"))

    mutate("加入後焦點仍在網頁", "first_responder_after_add", "WKWebView")
    mutate("取消後被改成輸入框", "after_remove", INPUT_LABEL)
    mutate("鎖住時仍聚焦輸入框", "after_add_locked", INPUT_LABEL)
    mutate("加入前焦點不是網頁（nil，空轉）", "after_remove", "nil")
    mutate("加入前焦點不是網頁（其他 AppKit 視圖，空轉）", "after_remove", "NSView")
    mutate("鎖住時焦點跑到別處（與網頁焦點不同）", "after_add_locked", "NSScrollView")
    mutate("added_count 不是 1", "added_count", "0")
    for k in REQUIRED_KEYS:
        bads.append((f"缺 key {k}", {a: b for a, b in kv.items() if a != k}, raw))
    bads.append(("探針 error 輸出", {"error": "找不到聊天格或主視窗"}, "error=找不到聊天格或主視窗\n"))
    bads.append(("輸出含引用 qid", dict(kv), raw + "debug=quote-focus-probe\n"))
    bads.append(("輸出含鎖住原因文字", dict(kv), raw + "lock=測試鎖住\n"))
    bads.append(("空輸出", {}, ""))
    escaped = [n for n, k, r in bads if judge_all_pass(k, r)]
    rec.check(f"[對照組] {len(bads)} 種壞法（加入沒聚焦／取消被聚焦／鎖住仍聚焦／空轉／缺 key／error／洩漏）全被判 FAIL",
              not escaped, f"漏網：{escaped}" if escaped else "全部拒收")
    # 標記洩漏
    rec.check("[對照組] 輸出含隨機標記被判 FAIL",
              not judge_all_pass(kv, raw + "t=abc123marker\n", "abc123marker"), "ok")


# ───────────────────────── 啟動探針 ─────────────────────────

def launch_probe(rec: Recorder, tag: str, exam_app: pathlib.Path, state_dir: pathlib.Path,
                 fake_agy: pathlib.Path, out_file: pathlib.Path, title: str) -> str | None:
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "compact-state").mkdir(parents=True, exist_ok=True)
    (state_dir / ".claude").mkdir(parents=True, exist_ok=True)
    if out_file.exists():
        out_file.unlink()
    cmd = [
        "/usr/bin/open", "-g", "-n", str(exam_app), "--args",
        "--state-dir", str(state_dir),
        "--claude-home", str(state_dir / ".claude"),
        "--background", "--test-hidden",
        "-NSAppSleepDisabled", "YES", "-ApplePersistenceIgnoreState", "YES",
        "--test-screen", "ipad",
        "--usage-fake",
        "--agy-bin", str(fake_agy),
        "--lang", "zh",
        "--new-chat", f"0.5:{title}",
        "--quote-focus-probe", f"3.0:{out_file}",
        "--quit", "25",
    ]
    env = os.environ.copy()
    env["CODENV_COMPACT_DIR"] = str(state_dir / "compact-state")
    env["CODENV_POOL_USAGE_FILE"] = str(state_dir / "pool-usage.json")
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    if not rec.check(f"[{tag}] 啟動隔離背景測試實例", proc.returncode == 0, f"rc={proc.returncode} {proc.stderr.strip()}"):
        return None
    text: str | None = None
    deadline = time.monotonic() + WAIT_TIMEOUT_SEC
    try:
        while time.monotonic() < deadline:
            if out_file.exists() and out_file.stat().st_size > 0:
                time.sleep(0.3)
                try:
                    text = out_file.read_text(encoding="utf-8")
                except OSError:
                    text = None
                if text and text.endswith("\n"):
                    break
            time.sleep(0.2)
    finally:
        stop_state_dir_processes(str(state_dir))
    rec.check(f"[{tag}] 探針有輸出檔（未逾時）", text is not None,
              "逾時無輸出（舊版缺 --quote-focus-probe 掛鉤會在此失敗）" if text is None else f"{len(text)} bytes")
    return text


# ───────────────────────── 純邏輯：swift test 與靜態檢查 ─────────────────────────

SUMMARY_RE = re.compile(r"Executed (\d+) tests?, with (\d+) failures?")
CASE_RE = re.compile(r"Test Case '-\[\S*" + QUOTE_CLASS + r" (\w+)\]' (passed|failed)")


def run_swift(root: pathlib.Path, filters: list[str]) -> tuple[int, str]:
    cmd = [str(root / "scripts" / "swift-test.sh")]
    for f in filters:
        cmd += ["--filter", f]
    try:
        r = subprocess.run(cmd, cwd=str(root), capture_output=True, text=True, timeout=SWIFT_TIMEOUT_SEC, check=False)
        return r.returncode, (r.stdout or "") + "\n" + (r.stderr or "")
    except subprocess.TimeoutExpired as e:
        return 124, f"timeout {e}"


def evaluate_swift(output: str, rc: int, expected_names: tuple[str, ...], min_n: int) -> tuple[bool, str]:
    """要求：Executed N tests（N ≥ min_n）、0 failures、結束碼 0、指名方法都 passed 且無 failed。0 題算失敗。"""
    sums = SUMMARY_RE.findall(output)
    if not sums:
        return False, f"rc={rc} 找不到 Executed N tests 摘要（舊版無測試或編譯失敗）"
    n, fails = int(sums[-1][0]), int(sums[-1][1])
    cases = CASE_RE.findall(output)
    passed = {name for name, st in cases if st == "passed"}
    failed = {name for name, st in cases if st == "failed"}
    missing = [t for t in expected_names if t not in passed]
    ok = rc == 0 and n >= max(min_n, 1) and fails == 0 and not failed and not missing
    return ok, f"rc={rc} N={n} failures={fails} failedCases={sorted(failed)} 指名缺漏或未過={missing}"


def swift_control_group(rec: Recorder) -> None:
    good = ("Test Case '-[WorkbenchTests.QuoteFocusTests testA]' passed (0.1 seconds).\n"
            "Executed 4 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n")
    zero = "Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
    few = good.replace("Executed 4", "Executed 3")
    bad = good.replace("passed", "failed").replace("with 0 failures", "with 1 failures")
    ok_good, _ = evaluate_swift(good, 0, ("testA",), 4)
    ok_zero, _ = evaluate_swift(zero, 0, (), 4)
    ok_few, _ = evaluate_swift(few, 0, ("testA",), 4)
    ok_bad, _ = evaluate_swift(bad, 1, ("testA",), 4)
    ok_none, _ = evaluate_swift("error: cannot find 'shouldFocusInputAfterQuoteChange'", 1, (), 4)
    ok_miss, _ = evaluate_swift(good, 0, ("testMissing",), 4)
    rec.check("[對照組] swift test 解析：4 題 0 失敗過；0 題／3 題／有失敗／無摘要（編譯失敗）／指名方法缺漏全判 FAIL",
              ok_good and not (ok_zero or ok_few or ok_bad or ok_none or ok_miss),
              f"good={ok_good} zero={ok_zero} few={ok_few} bad={ok_bad} none={ok_none} miss={ok_miss}")


def strip_comments(text: str, lang: str) -> str:
    """去註解（簡易）：先去 /* */ 區塊，再去整行或行尾 // 註解（跳過字串內的 //，如 https://）。"""
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    out_lines = []
    for line in text.split("\n"):
        res, i, quote = [], 0, ""
        while i < len(line):
            c = line[i]
            if quote:
                res.append(c)
                if c == "\\" and i + 1 < len(line):
                    res.append(line[i + 1])
                    i += 1
                elif c == quote:
                    quote = ""
            elif c in "\"'`" and not (lang == "swift" and c in "'`"):
                quote = c
                res.append(c)
            elif line.startswith("//", i):
                break
            else:
                res.append(c)
            i += 1
        out_lines.append("".join(res))
    return "\n".join(out_lines)


def static_checks(js: str, swift: str) -> list[tuple[str, bool, str]]:
    """對去註解後的字串比對，回傳 [(名稱, 通過, 細節)]。"""
    res: list[tuple[str, bool, str]] = []
    res.append(("ChatPane.swift 有 shouldFocusInputAfterQuoteChange 定義", "func shouldFocusInputAfterQuoteChange(" in swift, ""))
    res.append(("ChatPane.swift 有 focusInputAfterQuoteAdd 定義", "func focusInputAfterQuoteAdd(" in swift, ""))
    # 呼叫處至少兩處：網頁 quotes 訊息路徑與測試入口；且 focusInputAfterQuoteAdd 內走 focusInput()
    calls = len(re.findall(r"\bshouldFocusInputAfterQuoteChange\(", swift)) - 1
    res.append(("shouldFocusInputAfterQuoteChange 被呼叫 ≥2 處（網頁訊息路徑＋測試入口）", calls >= 2, f"呼叫 {calls} 處"))
    m = re.search(r"func focusInputAfterQuoteAdd\(\)[^{]*\{(.*?)\n    \}", swift, flags=re.S)
    res.append(("focusInputAfterQuoteAdd 內呼叫既有 focusInput()", bool(m) and "focusInput()" in m.group(1), ""))
    res.append(("quotes 訊息帶 source（post({ type: 'quotes', source, items…）",
                re.search(r"type:\s*'quotes'\s*,\s*source\b", js) is not None, ""))
    mt = re.search(r"b\.addEventListener\('click',\s*\(\)\s*=>\s*\{(.*?)\n    \}\);", js, flags=re.S)
    body = mt.group(1) if mt else ""
    res.append(("引用按鈕 click：加入與取消兩個分支（delete／set）都經過 renderQuotes(true, 'user-click')",
                bool(mt) and "selectedQuotes.delete(qid)" in body and "selectedQuotes.set(" in body
                and re.search(r"renderQuotes\(\s*true\s*,\s*'user-click'\s*\)", body) is not None, ""))
    res.append(("chip × click 傳 'chip-remove'",
                re.search(r"selectedQuotes\.delete\(q\.qid\)\s*;\s*renderQuotes\(\s*true\s*,\s*'chip-remove'\s*\)", js) is not None, ""))
    res.append(("renderQuotes 預設來源為 'sync'（syncWeb／還原草稿不聚焦）",
                re.search(r"function renderQuotes\(\s*notify\s*=\s*true\s*,\s*source\s*=\s*'sync'\s*\)", js) is not None, ""))
    res.append(("chip 以外沒有其他傳 'user-click' 的錯誤路徑（'user-click' 僅出現 1 次）",
                js.count("'user-click'") == 1, "出現 " + str(js.count("'user-click'")) + " 次"))
    return res


def static_control_group(rec: Recorder) -> None:
    js_ok = ("function renderQuotes(notify = true, source = 'sync') {\n"
             "  chip.addEventListener('click', () => { selectedQuotes.delete(q.qid); renderQuotes(true, 'chip-remove'); });\n"
             "  if (notify) post({ type: 'quotes', source, items: [] });\n"
             "  function addQuoteButton() {\n"
             "    b.addEventListener('click', () => {\n"
             "      const qid = 1;\n"
             "      if (selectedQuotes.has(qid)) selectedQuotes.delete(qid);\n"
             "      else { selectedQuotes.set(qid, {}); }\n"
             "      renderQuotes(true, 'user-click');\n"
             "    });\n"
             "  }\n")
    sw_ok = ("    static func shouldFocusInputAfterQuoteChange(a: Int) -> Bool { true }\n"
             "    func f() { if Self.shouldFocusInputAfterQuoteChange(a: 1) {} }\n"
             "    func g() { if Self.shouldFocusInputAfterQuoteChange(a: 1) {} }\n"
             "    func focusInputAfterQuoteAdd() -> Bool {\n        focusInput()\n    }\n")
    ok_all = all(ok for _, ok, _ in static_checks(js_ok, sw_ok))
    # 去註解：被註解掉的標記不算數
    commented = "// " + sw_ok.replace("\n", "\n// ")
    ok_comment = all(ok for _, ok, _ in static_checks(js_ok, strip_comments(commented, "swift")))
    bad_js = js_ok.replace("'chip-remove'", "'user-click'")
    bad_js2 = js_ok.replace("type: 'quotes', source,", "type: 'quotes',")
    bad_js3 = js_ok.replace("renderQuotes(true, 'user-click');\n    });", "renderQuotes(true);\n    });")
    rejects = [not all(ok for _, ok, _ in static_checks(j, sw_ok)) for j in (bad_js, bad_js2, bad_js3)]
    rec.check("[對照組] 靜態檢查：好樣本過；註解掉的標記不算、chip 誤傳 user-click／缺 source／按鈕缺 user-click 全判 FAIL",
              ok_all and not ok_comment and all(rejects), f"good={ok_all} commented_pass={ok_comment} rejects={rejects}")


def run_logic_part(rec: Recorder, root: pathlib.Path) -> None:
    def read(rel: str) -> str:
        try:
            return (root / rel).read_text(encoding="utf-8")
        except OSError:
            return ""
    test_text = read(f"Tests/WorkbenchTests/{QUOTE_CLASS}.swift")
    absent = [n for n in NAMED_TESTS if f"func {n}(" not in test_text]
    rec.check(f"[純邏輯] {QUOTE_CLASS}.swift 存在且含指名的 4 個測試方法", bool(test_text) and not absent,
              f"缺：{absent}" if absent else "4 個方法都在")
    js = strip_comments(read("Resources/chat/chat.js"), "js")
    swift = strip_comments(read("Sources/Workbench/ChatPane.swift"), "swift")
    for name, ok, detail in static_checks(js, swift):
        rec.check(f"[靜態] {name}", ok, detail)
    if os.environ.get("C518_SKIP_SWIFT"):
        rec.check("[純邏輯] 未跑 swift test（C518_SKIP_SWIFT 僅供自測，正式考卷不得設）", False, "跳過即判 FAIL")
        return
    rec.info(f"跑 swift test（--filter {QUOTE_CLASS}，要求 Executed N≥{MIN_TESTS}、0 failures、4 個指名方法 passed）")
    rc, out = run_swift(root, [QUOTE_CLASS])
    ok, detail = evaluate_swift(out, rc, NAMED_TESTS, MIN_TESTS)
    rec.check(f"[純邏輯 A] --filter {QUOTE_CLASS}：N≥{MIN_TESTS}、0 failures、指名方法全過", ok, detail)


# ───────────────────────── 主流程 ─────────────────────────

def run_c518(exam_app: pathlib.Path, root: pathlib.Path, rec: Recorder) -> None:
    marker = psg.new_marker()
    work_root = TEMP_ROOT / f"c518-quotefocus-{marker}"
    work_root.mkdir(parents=True, exist_ok=True)
    used_dirs: list[pathlib.Path] = []
    suites: list[str] = []
    try:
        control_group(rec)
        swift_control_group(rec)
        static_control_group(rec)

        fake_agy, ok = prepare_fake_agy(work_root)
        rec.check("[規範7] 假 agy 可執行且去掉空白後等於 #!/bin/shexit0", ok, str(fake_agy))
        if not ok:
            return
        title = f"qf-{marker}"
        results: list[bool] = []
        for run in range(1, RUNS + 1):
            tag = f"探針第{run}次"
            sd = work_root / f"run{run}-{marker}"
            used_dirs.append(sd)
            suite = psg.compute_test_suite_name(exam_app, sd)
            suites.append(suite)
            psg.delete_suite_plist(suite)
            out_file = sd / "quote-focus-probe.txt"
            text = launch_probe(rec, tag, exam_app, sd, fake_agy, out_file, title)
            if text is None:
                results.append(False)
                continue
            kv = parse_probe_output(text)
            passed_all = True
            for name, ok2, detail in judge_probe(kv, text, marker):
                passed_all &= rec.check(f"[{tag}] {name}", ok2, detail)
            results.append(passed_all)
        rec.check(f"[連跑] 探針連跑 {RUNS} 次（各自獨立 state-dir）全部通過", len(results) == RUNS and all(results), results)

        run_logic_part(rec, root)

        psg.check_prod_state_untouched(rec.check, marker, used_dirs)
    finally:
        for d in used_dirs:
            stop_state_dir_processes(str(d))
        if os.environ.get("C518_EXAM_KEEP") == "1":
            print(f"（保留暫存目錄 {work_root}）", flush=True)
        else:
            for s in suites:
                try:
                    psg.delete_suite_plist(s)
                except ValueError:
                    pass
            shutil.rmtree(work_root, ignore_errors=True)


def main(argv: list[str]) -> int:
    case_id = argv[1] if len(argv) >= 2 else "C518"
    if case_id != "C518":
        print(f"失敗：不支援的案例 ID：{case_id}（僅支援 C518）", flush=True)
        return 1
    root = pathlib.Path(argv[2] if len(argv) >= 3 else ".").resolve()
    exam_app_raw = os.environ.get("EXAM_APP", "").strip()
    if not exam_app_raw:
        print("失敗：必須提供 EXAM_APP 環境變數指向測試版 codenv.app", flush=True)
        return 1
    exam_app = pathlib.Path(exam_app_raw).resolve()
    if exam_app == PROD_APP_PATH.resolve():
        print("失敗：禁止將 EXAM_APP 指向正式 ~/Applications/codenv.app", flush=True)
        return 1
    if not (exam_app / "Contents/MacOS/Workbench").is_file():
        print(f"失敗：找不到測試版執行檔：{exam_app / 'Contents/MacOS/Workbench'}", flush=True)
        return 1
    if not (root / "scripts" / "swift-test.sh").is_file():
        print(f"失敗：{root} 不是 worktree 根目錄（找不到 scripts/swift-test.sh）", flush=True)
        return 1
    rec = Recorder()
    run_c518(exam_app, root, rec)
    print("備註：未覆蓋真實滑鼠點擊 .quote-toggle 的 DOM 事件鏈與 clickedInside 0.05 秒排程競態，需使用者實機驗。", flush=True)
    print(f"總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 0 if (rec.total > 0 and rec.failed == 0) else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
