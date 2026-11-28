#!/usr/bin/env python3
"""C508 原生考卷探針：NSAlert＋文字欄位（取名／改名／回報說明）打到一半切 App 再切回，游標回到欄位、文字不變、插入點在結尾。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/alert-field-focus-probe.py C508 <worktree 根目錄>

環境變數：
  EXAM_APP              必填，測試版 codenv.app 路徑（禁止指向正式 ~/Applications/codenv.app）
  ALERTFOCUS_EXAM_KEEP  設為 "1" 時保留暫存資料夾（預設收尾自動清除）

隔離保證：
  - 全程僅用 /private/tmp/codenv-test/alert-field-focus-<pid>-<ts> 專屬暫存 --state-dir
  - 不換 HOME、不碰正式偏好、不碰正式資料、不啟動正式 ~/Applications/codenv.app
  - 隨機 UUID 標記放進暫存 state-dir 名，結束後只讀一次正式 state.json 確認找不到標記（含對照組；見 prod_state_guard.py；不比 mtime）
  - 以 open -g -n ... --background -NSAppSleepDisabled YES 啟動，不送真鍵盤、不 activate 視窗、不搶焦點
  - 收尾只對自己啟動且命令列吻合本次專屬 --state-dir 的 PID 送 SIGTERM/SIGKILL（不用 pkill）

修前基線預期（main 5c99efd）：缺 --alert-focus-probe 掛鉤而無輸出檔（逾時 FAIL，exit 1）；
  對照組情境 control-no-keeper 永遠示範「沒有共用函式時游標掉了就一直掉」（after.editing=false）。
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import time
from typing import Any

try:
    _SCRIPT_DIR = str(pathlib.Path(__file__).resolve().parent)
    if _SCRIPT_DIR not in sys.path:
        sys.path.insert(0, _SCRIPT_DIR)
    import psread  # type: ignore
except ImportError:
    psread = None  # type: ignore

import sys as _sys_psg, pathlib as _pl_psg
_sys_psg.path.insert(0, str(_pl_psg.Path(__file__).resolve().parent))
import prod_state_guard as psg  # noqa: E402

TEMP_ROOT = pathlib.Path("/private/tmp/codenv-test")
PROD_STATE_JSON = pathlib.Path.home() / "Library" / "Application Support" / "AI 工作台" / "state.json"
PROD_APP_PATH = pathlib.Path.home() / "Applications" / "codenv.app"

WAIT_TIMEOUT_SEC = 45.0
STOP_TIMEOUT_SEC = 6.0


class Recorder:
    def __init__(self) -> None:
        self.total = 0
        self.failed = 0

    def check(self, label: str, passed: bool, detail: str) -> bool:
        self.total += 1
        if not passed:
            self.failed += 1
        prefix = "PASS" if passed else "FAIL"
        print(f"{prefix}：{label}｜{detail}", flush=True)
        return passed


def stat_sig(path: pathlib.Path) -> tuple[bool, int, int]:
    try:
        st = os.stat(path)
        return (True, st.st_mtime_ns, st.st_size)
    except FileNotFoundError:
        return (False, 0, 0)


def find_pids_for_state_dir(state_dir: str) -> list[int]:
    if psread is not None and hasattr(psread, "list_processes"):
        rows = psread.list_processes()
        return [int(pid) for pid, cmd in rows if state_dir in cmd and "Workbench" in cmd]
    proc = subprocess.run(
        ["/bin/ps", "-axo", "pid=,command="],
        capture_output=True,
        text=True,
        check=False,
    )
    pids: list[int] = []
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        try:
            pid = int(parts[0])
        except ValueError:
            continue
        cmd = parts[1]
        if state_dir in cmd and "Workbench" in cmd:
            pids.append(pid)
    return pids


def stop_state_dir_processes(state_dir: str) -> None:
    pids = find_pids_for_state_dir(state_dir)
    for pid in pids:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + STOP_TIMEOUT_SEC
    while time.monotonic() < deadline:
        alive = find_pids_for_state_dir(state_dir)
        if not alive:
            return
        time.sleep(0.2)
    for pid in find_pids_for_state_dir(state_dir):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


SITES = {
    "CodeLab.swift": "AlertFieldFocus.runModal",
    "ChatGraph.swift": "AlertFieldFocus.runModal",
    "Feedback.swift": "AlertFieldFocus.runModal",
    "KeyGuard.swift": "AlertFieldFocus.runModal",
    "MainWindow.swift": "AlertFieldFocus.beginSheet",
    "BugReport.swift": "AlertFieldFocus.runModal",
}


def verify_sites(rec: Recorder, root: pathlib.Path) -> None:
    """逐處證據：每個「NSAlert＋文字欄位」呼叫處都走共用函式；SprintWiring 的 accessoryView 是下拉選單、不是文字欄位。"""
    src = root / "Sources" / "Workbench"
    for name, needle in SITES.items():
        try:
            text = (src / name).read_text(encoding="utf-8")
        except OSError as exc:
            rec.check(f"站點 {name} 走共用函式", False, str(exc))
            continue
        rec.check(f"站點 {name} 走 {needle}", needle in text, f"檔案含 {needle}={needle in text}")
    sw = (src / "SprintWiring.swift").read_text(encoding="utf-8") if (src / "SprintWiring.swift").exists() else ""
    rec.check("SprintWiring 的 accessoryView 是 NSPopUpButton（非文字欄位，不需接線）", "let pop = NSPopUpButton" in sw and "a.accessoryView = pop" in sw, "")
    # 不准漏網：accessoryView 設為文字欄位的檔必須都在 SITES 內
    leaks = []
    for f in sorted(src.glob("*.swift")):
        if f.name in SITES or f.name in ("AlertFieldFocus.swift", "SprintWiring.swift", "TestHarness.swift"):
            continue
        t = f.read_text(encoding="utf-8", errors="ignore")
        if "NSAlert()" in t and ".accessoryView" in t:
            leaks.append(f.name)
    rec.check("沒有其他檔案用 NSAlert＋accessoryView 而未接線", not leaks, f"漏網={leaks}")


def verify_payload(rec: Recorder, data: Any) -> None:
    if not isinstance(data, dict):
        rec.check("輸出 JSON 頂層為 object", False, f"型別={type(data).__name__}")
        return
    if "error" in data:
        rec.check("探針未回報錯誤", False, f"error={data.get('error')!r}")
        return
    rec.check("schemaVersion 為 1", data.get("schemaVersion") == 1, f"actual={data.get('schemaVersion')!r}")
    rows = data.get("scenarios")
    if not isinstance(rows, list):
        rec.check("scenarios 為陣列", False, "")
        return
    by = {r.get("scenario"): r for r in rows if isinstance(r, dict)}
    need = {"textfield", "textfield-prefilled", "textview-feedback", "hidden-field-untouched", "not-editing-untouched", "control-no-keeper"}
    rec.check("包含六個必測情境", set(by) >= need, f"scenarios={sorted(by)}")

    def d(r: dict, k: str) -> dict:
        return r.get(k) if isinstance(r.get(k), dict) else {}

    for name, text in (("textfield", "hw1"), ("textfield-prefilled", "原標題"), ("textview-feedback", "說明文字")):
        r = by.get(name, {})
        b, lost, a = d(r, "before"), d(r, "lost"), d(r, "after")
        rec.check(f"{name} 切走前游標在欄位", b.get("editing") is True, f"before={b}")
        rec.check(f"{name} 模擬游標掉了", lost.get("editing") is False, f"lost={lost}")
        rec.check(f"{name} 切回後游標回到欄位", a.get("editing") is True, f"after={a}")
        rec.check(f"{name} 文字不變", a.get("string") == b.get("string") and a.get("string") not in (None, ""), f"before={b.get('string')!r} after={a.get('string')!r}")
        rec.check(f"{name} 插入點在結尾", a.get("selLoc") == a.get("length") and a.get("selLen") == 0, f"after={a}")
    for name in ("hidden-field-untouched", "not-editing-untouched"):
        r = by.get(name, {})
        rec.check(f"{name} 沒搶焦點", r.get("acted") is False and d(r, "after").get("editing") is False, f"row={r}")
    c = by.get("control-no-keeper", {})
    rec.check("control 對照組（修前行為）游標掉了不會自己回來", d(c, "lost").get("editing") is False and d(c, "after").get("editing") is False, f"row={c}")


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "--verify-json":
        if len(argv) != 3:
            print("用法：alert-field-focus-probe.py --verify-json <output.json>")
            return 2
        rec = Recorder()
        try:
            data = json.loads(pathlib.Path(argv[2]).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            rec.check("讀取探針 JSON", False, str(exc))
            return 1
        verify_payload(rec, data)
        print(f"總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
        return 1 if rec.failed else 0

    exam_app_raw = os.environ.get("EXAM_APP", "").strip()
    if not exam_app_raw:
        print("失敗：必須提供 EXAM_APP 環境變數指向測試版 codenv.app", flush=True)
        return 1

    exam_app = pathlib.Path(exam_app_raw).resolve()
    if exam_app == PROD_APP_PATH.resolve():
        print("失敗：禁止將 EXAM_APP 指向正式 ~/Applications/codenv.app", flush=True)
        return 1
    if not exam_app.exists():
        print(f"失敗：找不到 EXAM_APP：{exam_app}", flush=True)
        return 1

    marker = psg.new_marker()
    state_dir = TEMP_ROOT / f"alert-field-focus-{marker}"
    state_dir.mkdir(parents=True, exist_ok=True)
    out_file = state_dir / "alert-focus-probe.json"

    rec = Recorder()
    prod_before = stat_sig(PROD_STATE_JSON)

    try:
        cmd = [
            "/usr/bin/open",
            "-g",
            "-n",
            str(exam_app),
            "--args",
            "--state-dir",
            str(state_dir),
            "--background",
            "-NSAppSleepDisabled",
            "YES",
            "--alert-focus-probe",
            str(out_file),
        ]
        launch = subprocess.run(cmd, capture_output=True, text=True, check=False)
        rec.check("啟動背景隔離測試實例", launch.returncode == 0, f"rc={launch.returncode} stderr={launch.stderr.strip()}")
        if launch.returncode != 0:
            return 1

        deadline = time.monotonic() + WAIT_TIMEOUT_SEC
        while time.monotonic() < deadline:
            if out_file.exists() and out_file.stat().st_size > 0:
                break
            time.sleep(0.25)

        stop_state_dir_processes(str(state_dir))

        if not out_file.exists() or out_file.stat().st_size == 0:
            rec.check("產出 alert-focus-probe.json", False, f"逾時 {WAIT_TIMEOUT_SEC}s 未產出（舊版 main 無此掛鉤會在此失敗；站點檢查仍會在 finally 前跳過）")
            return 1

        rec.check("產出 alert-focus-probe.json", True, str(out_file))
        try:
            data = json.loads(out_file.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            rec.check("解析 alert-focus-probe.json", False, str(exc))
            return 1
        verify_payload(rec, data)
        verify_sites(rec, pathlib.Path(argv[2]).resolve() if len(argv) > 2 else pathlib.Path.cwd())
    finally:
        stop_state_dir_processes(str(state_dir))
        prod_after = stat_sig(PROD_STATE_JSON)
        psg.check_prod_state_untouched(rec.check, marker, [state_dir])
        if os.environ.get("ALERTFOCUS_EXAM_KEEP") != "1":
            shutil.rmtree(state_dir, ignore_errors=True)

    print(f"總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 1 if rec.failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
