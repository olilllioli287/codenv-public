#!/usr/bin/env python3
"""C516 原生考卷探針：聊天輸入框游標殘影修復與診斷（狀態斷言＋純邏輯，不做像素實證）。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/c516-chat-caret-ghost-probe.py C516 <worktree 根目錄>

環境變數：
  EXAM_APP              必填，測試版 codenv.app 路徑（禁止指向正式 ~/Applications/codenv.app）
  CODENV_TEST_AGY_BIN   選用，外部 no-op 假 agy（內容須僅為 #!/bin/sh + exit 0）；未設時於暫存目錄自建
  C516_EXAM_KEEP        設為 "1" 時保留暫存資料夾與隔離 suite
  C516_SKIP_SWIFT       僅供出題員自測判題邏輯用；考卷正式跑一律不設（設了結果會標註並判 FAIL）

像素層面未實證：背景測試視窗不是 key window，AppKit 不會畫游標，且不准為了測試把 App 叫到前景；
info_pixel_* 只當資訊記錄（cacheDisplay 重繪全部，無法偵測增量殘影，不作為通過依據）。
本題不涉及版面，故不帶 --usage-panel-screen；只帶 --test-screen ipad 固定視窗大小。

隔離保證：
  - 全程僅用 /private/tmp/codenv-test/c516-caret-<MARKER> 底下的專屬 --state-dir（共 3 次獨立實例，各一個）
  - 聊天室標題 caret-<MARKER>、state-dir 名稱都含隨機 UUID 標記；結束後只讀一次正式 state.json 找不到標記（含對照組，見 prod_state_guard.py）
  - 不更換 HOME、不碰正式偏好／state.json、不啟動正式 codenv.app；以 open -g -n … --background --test-hidden 啟動，不搶焦點
  - 收尾只對命令列含本次專屬 --state-dir 的 PID 送 SIGTERM/SIGKILL

各斷言失敗條件（修前基線預期）：
  - 舊版（8ad336e）無 --caret-ghost-probe 掛鉤 → 不輸出檔，逾時 FAIL；
    且無 ChatTextView.expandedCaretDirtyRect／ChatCaretGhostTests → swift test 找不到測試（Executed 0 tests 或編譯失敗）FAIL。
  - 失焦後仍殘留 lastDrawnCaretRect／lastCaretPaintRect、chat_blinking、chat_uncleaned → FAIL。
  - s1 清空後輸入框高度沒縮回（after_clear >= multiline）→ FAIL。
  - pre_blur_caret_rect_nil=true（游標根本沒畫過，題目空轉）→ FAIL，不是 PASS。
  - 輸出含探針輸入的中文內容 → FAIL（隱私：不記文字）。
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
PROD_PREF_DOMAIN = "com.local.aiworkbench"

WAIT_TIMEOUT_SEC = 40.0
STOP_TIMEOUT_SEC = 6.0
SWIFT_TIMEOUT_SEC = 1500
RUNS = 3  # 規範第 3 條的精神：探針連跑 3 次全過（正式 codenv 開著另由跑考卷的人負責）

# 探針（TestHarness.swift --caret-ghost-probe）寫進輸入框的內容；輸出絕不能含這些。
PROBE_INPUT_STRINGS = ("第一行測試文字", "第二行測試文字", "第三行測試文字", "你好測試")
PROBE_INPUT_CHARS = set("".join(PROBE_INPUT_STRINGS))

SCENARIOS = ("s1_", "s2_")
REQUIRED_KEYS = (
    "pre_blur_caret_rect_nil", "caret_drawn_via", "last_drawn_caret_rect_nil", "last_caret_paint_rect_nil",
    "chat_blinking", "chat_uncleaned", "indicator_visible", "first_responder_kind",
)
GHOST_CLASS = "ChatCaretGhostTests"
MIN_CLASS_TESTS = 11
# 單測方法名稱（C、D 項指名檢查）
DIRTY_RECT_TESTS = (
    "testExpandedCaretDirtyRectUnionsOriginalShiftedAndLastDrawn",
    "testExpandedCaretDirtyRectWithoutLastDrawn",
    "testExpandedCaretDirtyRectWidthBoundary",
    "testCaretPaintClearedByDirtyRect",
)
DIAG_TESTS = (
    "testEvaluateSnapshotSuspiciousAndStateString",
    "testDedupHealStateRetriesUpToCapThenStopsUntilStateChanges",
    "testParseSnapshotJSResult",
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


# ───────────────────────── 程序、假 agy、suite 輔助（同 C514） ─────────────────────────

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


def normalize_path_like_swift(path: pathlib.Path) -> str:
    resolved = str(path.resolve())
    for top in ("tmp", "var", "etc"):
        if resolved == f"/private/{top}" or resolved.startswith(f"/private/{top}/"):
            return resolved[len("/private"):]
    return resolved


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


def judge_probe(kv: dict[str, str], raw_text: str) -> list[tuple[str, bool, str]]:
    """回傳 [(斷言名稱, 是否通過, 細節)]。不通過的斷言絕不放寬。"""
    res: list[tuple[str, bool, str]] = []
    if "error" in kv:
        return [("探針無 error 輸出", False, kv["error"])]
    missing = [f"{p}{k}" for p in SCENARIOS for k in REQUIRED_KEYS if f"{p}{k}" not in kv]
    res.append(("輸出含兩情境全部必要 key", not missing, f"缺：{missing}" if missing else "完整"))
    if missing:
        return res
    for p in SCENARIOS:
        # 游標真的畫過：否則題目空轉，判 FAIL
        res.append((f"{p}失焦前游標確實畫過（pre_blur_caret_rect_nil=false，否則空轉判 FAIL）",
                    kv[f"{p}pre_blur_caret_rect_nil"] == "false",
                    f"{kv[f'{p}pre_blur_caret_rect_nil']}／via={kv[f'{p}caret_drawn_via']}"))
        res.append((f"{p}失焦後 last_drawn_caret_rect_nil=true", kv[f"{p}last_drawn_caret_rect_nil"] == "true", kv[f"{p}last_drawn_caret_rect_nil"]))
        res.append((f"{p}失焦後 last_caret_paint_rect_nil=true", kv[f"{p}last_caret_paint_rect_nil"] == "true", kv[f"{p}last_caret_paint_rect_nil"]))
        res.append((f"{p}失焦後 chat_blinking=false", kv[f"{p}chat_blinking"] == "false", kv[f"{p}chat_blinking"]))
        res.append((f"{p}失焦後 chat_uncleaned=false", kv[f"{p}chat_uncleaned"] == "false", kv[f"{p}chat_uncleaned"]))
    try:
        mh, ah = int(kv["s1_multiline_height"]), int(kv["s1_after_clear_height"])
        res.append(("s1 送出清空後高度縮回（after_clear < multiline）", ah < mh, f"multiline={mh} after_clear={ah}"))
    except (KeyError, ValueError):
        res.append(("s1 送出清空後高度縮回（after_clear < multiline）", False, "缺少或非整數高度"))
    leaked = [s for s in PROBE_INPUT_STRINGS if s in raw_text]
    leaked_chars = sorted(PROBE_INPUT_CHARS.intersection(raw_text))
    res.append(("輸出不含探針輸入的中文內容（隱私：不記文字）", not leaked and not leaked_chars, f"字串洩漏={leaked} 字元洩漏={leaked_chars}"))
    return res


def good_sample() -> tuple[dict[str, str], str]:
    lines = ["window_is_key=false", "blur_target_kind=chat_web", "s1_multiline_height=81", "s1_multiline_caret_drawn=true", "s1_after_clear_height=29"]
    for p in SCENARIOS:
        lines += [
            f"{p}pre_blur_caret_rect_nil=false", f"{p}caret_drawn_via=synthetic_offscreen",
            f"{p}last_drawn_caret_rect_nil=true", f"{p}last_caret_paint_rect_nil=true",
            f"{p}chat_blinking=false", f"{p}chat_uncleaned=false", f"{p}indicator_visible=false",
            f"{p}first_responder_kind=chat_web", f"{p}info_pixel_clean=true",
        ]
    lines += ["focus_diag_present=false", "focus_diag_heal_failures=-1"]
    text = "\n".join(lines) + "\n"
    return parse_probe_output(text), text


def judge_all_pass(kv: dict[str, str], raw: str) -> bool:
    r = judge_probe(kv, raw)
    return bool(r) and all(ok for _, ok, _ in r)


def control_group(rec: Recorder) -> None:
    """判題邏輯對照組：好樣本必過；每種壞法（修前症狀）必被拒。"""
    kv, raw = good_sample()
    rec.check("[對照組] 正常輸出（修後預期）被判 PASS", judge_all_pass(kv, raw), "good sample")
    bads: list[tuple[str, dict[str, str], str]] = []

    def mutate(name: str, key: str, val: str) -> None:
        k2 = dict(kv)
        k2[key] = val
        bads.append((name, k2, raw.replace(f"{key}={kv[key]}", f"{key}={val}")))

    mutate("s1 殘留 lastDrawnCaretRect", "s1_last_drawn_caret_rect_nil", "false")
    mutate("s2 殘留 lastCaretPaintRect", "s2_last_caret_paint_rect_nil", "false")
    mutate("s1 失焦後仍閃爍", "s1_chat_blinking", "true")
    mutate("s2 未擦除殘影", "s2_chat_uncleaned", "true")
    mutate("s1 游標沒畫過（空轉）", "s1_pre_blur_caret_rect_nil", "true")
    mutate("s2 游標沒畫過（空轉）", "s2_pre_blur_caret_rect_nil", "true")
    mutate("s1 高度沒縮回", "s1_after_clear_height", "81")
    k3 = dict(kv)
    bads.append(("缺 s2 key（舊版掛鉤不完整）", {k: v for k, v in k3.items() if not k.startswith("s2_")}, raw))
    bads.append(("探針 error 輸出", {"error": "找不到聊天格或主視窗"}, "error=找不到聊天格或主視窗\n"))
    bads.append(("輸出含輸入中文", dict(kv), raw + "debug=你好測試\n"))
    bads.append(("輸出含單一輸入字元", dict(kv), raw + "x=測\n"))
    escaped = [name for name, k, r in bads if judge_all_pass(k, r)]
    rec.check(f"[對照組] {len(bads)} 種壞法（殘影／閃爍／空轉／高度未縮／缺 key／error／洩漏文字）全被判 FAIL", not escaped, f"漏網：{escaped}" if escaped else "全部拒收")
    # 像素欄位僅作資訊記錄（cacheDisplay 重繪全部，無法偵測增量殘影）：值為 false 或完全缺少都不應改變判定
    k4 = dict(kv)
    k4["s1_info_pixel_clean"] = "false"
    k5 = {k: v for k, v in kv.items() if "info_pixel_" not in k}
    raw_no_pixel = "\n".join(line for line in raw.splitlines() if "info_pixel_" not in line) + "\n"
    rec.check(
        "[對照組] info_pixel_* 只當資訊：值為 false 或缺少時其他斷言仍通過（不當判定依據）",
        judge_all_pass(k4, raw.replace("s1_info_pixel_clean=true", "s1_info_pixel_clean=false"))
        and judge_all_pass(k5, raw_no_pixel),
        "ok",
    )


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
        "--caret-ghost-probe", f"3.0:{out_file}",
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
              "逾時無輸出（舊版缺 --caret-ghost-probe 掛鉤會在此失敗）" if text is None else f"{len(text)} bytes")
    return text


# ───────────────────────── 純邏輯：swift test ─────────────────────────

SUMMARY_RE = re.compile(r"Executed (\d+) tests?, with (\d+) failures?")
CASE_RE = re.compile(r"Test Case '-\[\S*" + GHOST_CLASS + r" (\w+)\]' (passed|failed)")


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
    ok = rc == 0 and n >= min_n and fails == 0 and not failed and not missing
    return ok, f"rc={rc} N={n} failures={fails} failedCases={sorted(failed)} 指名缺漏或未過={missing}"


def swift_control_group(rec: Recorder) -> None:
    good = "Test Case '-[WorkbenchTests.ChatCaretGhostTests testA]' passed (0.1 seconds).\nExecuted 11 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n"
    zero = "Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds\n"
    few = good.replace("11", "10")
    bad = "Test Case '-[WorkbenchTests.ChatCaretGhostTests testA]' failed (0.1 seconds).\nExecuted 11 tests, with 1 failures (0 unexpected) in 0.5 (0.6) seconds\n"
    ok_good, _ = evaluate_swift(good, 0, ("testA",), 11)
    ok_zero, _ = evaluate_swift(zero, 0, (), 1)
    ok_few, _ = evaluate_swift(few, 0, ("testA",), 11)
    ok_bad, _ = evaluate_swift(bad, 1, ("testA",), 11)
    ok_none, _ = evaluate_swift("error: no tests found", 1, (), 1)
    ok_miss, _ = evaluate_swift(good, 0, ("testMissing",), 11)
    rec.check("[對照組] swift test 解析：11 題 0 失敗過；0 題／10 題／有失敗／無摘要／指名方法缺漏全判 FAIL",
              ok_good and not (ok_zero or ok_few or ok_bad or ok_none or ok_miss),
              f"good={ok_good} zero={ok_zero} few={ok_few} bad={ok_bad} none={ok_none} miss={ok_miss}")


def run_logic_part(rec: Recorder, root: pathlib.Path) -> None:
    test_file = root / "Tests" / "WorkbenchTests" / f"{GHOST_CLASS}.swift"
    src = (root / "Sources" / "Workbench" / "ChatInputBar.swift")
    try:
        test_text = test_file.read_text(encoding="utf-8")
    except OSError:
        test_text = ""
    try:
        src_text = src.read_text(encoding="utf-8")
    except OSError:
        src_text = ""
    names = DIRTY_RECT_TESTS + DIAG_TESTS
    absent = [n for n in names if f"func {n}(" not in test_text]
    rec.check("[純邏輯] ChatCaretGhostTests.swift 存在且含 C／D 項指名的測試方法", not absent and bool(test_text), f"缺：{absent}" if absent else f"{len(names)} 個方法都在")
    rec.check("[純邏輯] 產品碼有 static expandedCaretDirtyRect 且 drawInsertionPoint 路徑使用它（舊版沒有）",
              "static func expandedCaretDirtyRect" in src_text and "Self.expandedCaretDirtyRect(" in src_text, "ChatInputBar.swift")
    if os.environ.get("C516_SKIP_SWIFT"):
        rec.check("[純邏輯] 未跑 swift test（C516_SKIP_SWIFT 僅供自測，正式考卷不得設）", False, "跳過即判 FAIL")
        return
    rec.info("跑 swift test（整個 ChatCaretGhostTests 類別，要求 Executed N≥11、0 failures）")
    rc, out = run_swift(root, [GHOST_CLASS])
    ok, detail = evaluate_swift(out, rc, DIRTY_RECT_TESTS + DIAG_TESTS + ("testParseSnapshotJSResult",), MIN_CLASS_TESTS)
    rec.check(f"[純邏輯 C] --filter {GHOST_CLASS}：Executed N≥{MIN_CLASS_TESTS} 且 0 failures", ok, detail)
    rec.info("跑 swift test（C 項指名：setNeedsDisplay 聯集／偏移後游標 rect／擦除判定）")
    rc, out = run_swift(root, [f"{GHOST_CLASS}/testExpandedCaretDirtyRect", f"{GHOST_CLASS}/testCaretPaintClearedByDirtyRect"])
    ok, detail = evaluate_swift(out, rc, DIRTY_RECT_TESTS, len(DIRTY_RECT_TESTS))
    rec.check("[純邏輯 C 指名] 聯集蓋到偏移後游標 rect＋lastDrawn、寬度 ≤6 邊界、擦除判定共 4 個測試單獨跑全過", ok, detail)
    rec.info("跑 swift test（D 項指名：診斷判讀與 blur 重試上限）")
    rc, out = run_swift(root, [f"{GHOST_CLASS}/testEvaluateSnapshotSuspiciousAndStateString",
                               f"{GHOST_CLASS}/testDedupHealStateRetriesUpToCapThenStopsUntilStateChanges",
                               f"{GHOST_CLASS}/testParseSnapshotJSResult"])
    ok, detail = evaluate_swift(out, rc, DIAG_TESTS, len(DIAG_TESTS))
    rec.check("[純邏輯 D 指名] evaluateSnapshot 異常組合、blur 失敗重試至上限 3 次、恢復歸零共 3 個測試單獨跑全過", ok, detail)


# ───────────────────────── 主流程 ─────────────────────────

def run_c516(exam_app: pathlib.Path, root: pathlib.Path, rec: Recorder) -> None:
    marker = psg.new_marker()
    work_root = TEMP_ROOT / f"c516-caret-{marker}"
    work_root.mkdir(parents=True, exist_ok=True)
    used_dirs: list[pathlib.Path] = []
    suites: list[str] = []
    try:
        control_group(rec)
        swift_control_group(rec)

        fake_agy, ok = prepare_fake_agy(work_root)
        rec.check("[規範7] 假 agy 可執行且去掉空白後等於 #!/bin/shexit0", ok, str(fake_agy))
        if not ok:
            return
        title = f"caret-{marker}"
        results: list[bool] = []
        for run in range(1, RUNS + 1):
            tag = f"探針第{run}次"
            sd = work_root / f"run{run}-{marker}"
            used_dirs.append(sd)
            suite = psg.compute_test_suite_name(exam_app, sd)
            suites.append(suite)
            psg.delete_suite_plist(suite)
            out_file = sd / "caret-probe.txt"
            text = launch_probe(rec, tag, exam_app, sd, fake_agy, out_file, title)
            if text is None:
                results.append(False)
                continue
            kv = parse_probe_output(text)
            passed_all = True
            for name, ok2, detail in judge_probe(kv, text):
                passed_all &= rec.check(f"[{tag}] {name}", ok2, detail)
            results.append(passed_all)
            rec.info(f"{tag} 結果（像素層面未實證，背景視窗不畫游標；info_pixel_* 係 cacheDisplay 重繪全部，無法偵測增量殘影）：window_is_key={kv.get('window_is_key')} "
                     f"s1_info_pixel_clean={kv.get('s1_info_pixel_clean')} s2_info_pixel_clean={kv.get('s2_info_pixel_clean')} "
                     f"s1_via={kv.get('s1_caret_drawn_via')} s2_via={kv.get('s2_caret_drawn_via')} "
                     f"s1_indicator_visible={kv.get('s1_indicator_visible')} s2_indicator_visible={kv.get('s2_indicator_visible')} "
                     f"s1_first_responder={kv.get('s1_first_responder_kind')} s2_first_responder={kv.get('s2_first_responder_kind')} "
                     f"focus_diag_present={kv.get('focus_diag_present')} focus_diag_heal_failures={kv.get('focus_diag_heal_failures')}"
                     "（以上僅供參考，不當判定依據）")
        rec.check(f"[連跑] 探針連跑 {RUNS} 次（各自獨立 state-dir）全部通過", len(results) == RUNS and all(results), results)

        run_logic_part(rec, root)

        psg.check_prod_state_untouched(rec.check, marker, used_dirs)
    finally:
        for d in used_dirs:
            stop_state_dir_processes(str(d))
        if os.environ.get("C516_EXAM_KEEP") == "1":
            print(f"（保留暫存目錄 {work_root}）", flush=True)
        else:
            for s in suites:
                try:
                    psg.delete_suite_plist(s)
                except ValueError:
                    pass
            shutil.rmtree(work_root, ignore_errors=True)


def main(argv: list[str]) -> int:
    case_id = argv[1] if len(argv) >= 2 else "C516"
    if case_id != "C516":
        print(f"失敗：不支援的案例 ID：{case_id}（僅支援 C516）", flush=True)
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
    run_c516(exam_app, root, rec)
    print("備註：像素層面未實證，背景視窗不畫游標；info_pixel_* 係 cacheDisplay 重繪全部，無法偵測增量殘影，僅作資訊記錄、不作為通過依據。", flush=True)
    print(f"總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 0 if (rec.total > 0 and rec.failed == 0) else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
