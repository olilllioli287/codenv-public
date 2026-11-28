#!/usr/bin/env python3
"""C509 原生考卷探針：CodeLab 聊天輸入框與 Monaco 編輯器不會同時顯示游標（原生 firstResponder 與編輯器網頁文字焦點一致）。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/focus-dual-cursor-probe.py C509 <worktree 根目錄>

環境變數：
  EXAM_APP              必填，測試版 codenv.app 路徑（禁止指向正式 ~/Applications/codenv.app）
  DUALCURSOR_EXAM_KEEP  設為 "1" 時保留暫存資料夾（預設收尾自動清除）

隔離保證：
  - 全程僅用 /private/tmp/codenv-test/focus-dual-cursor-<pid>-<ts> 專屬暫存 --state-dir
  - 不換 HOME、不碰正式偏好、不碰正式資料、不啟動正式 ~/Applications/codenv.app
  - 隨機 UUID 標記放進暫存 state-dir 名，結束後只讀一次正式 state.json 確認找不到標記（含對照組；見 prod_state_guard.py；不比 mtime）
  - 以 open -g -n ... --background -NSAppSleepDisabled YES 啟動，不送真鍵盤、不 activate 視窗、不搶焦點
  - 收尾只對自己啟動且命令列吻合本次專屬 --state-dir 的 PID 送 SIGTERM/SIGKILL（不用 pkill）

修前對照：同一個測試版加 --no-focus-heal（關掉放手）跑同一探針，原生在聊天輸入框、編輯器網頁自己 focus 的兩步會維持 dualCursor=true；
  舊版 main（無 --focus-dual-probe 掛鉤）則逾時 FAIL。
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


ALWAYS_OK = ["editor-baseline", "editor-to-chat-focusInput", "chat-to-editor-focusEditor", "editor-app-reactivate",
             "chat-app-reactivate", "chat-mode-switch", "editor-slashFocus"]
DOM_ONLY = ["chat-then-dom-only-focus", "dom-only-then-reactivate"]


def by_name(data: dict) -> dict:
    return {r.get("scenario"): r for r in data.get("scenarios", []) if isinstance(r, dict)}


def verify_payload(rec: Recorder, data: Any, heal: bool) -> None:
    tag = "放手開啟" if heal else "對照（--no-focus-heal）"
    if not isinstance(data, dict) or "error" in data:
        rec.check(f"[{tag}] 探針未回報錯誤", False, f"data={data!r}"[:300])
        return
    by = by_name(data)
    rec.check(f"[{tag}] 包含全部矩陣情境", set(by) >= set(ALWAYS_OK + DOM_ONLY + ["heal-keeps-editor-usable"]), f"scenarios={sorted(by)}")
    for n in ALWAYS_OK:
        r = by.get(n, {})
        rec.check(f"[{tag}] {n} 沒有雙游標", r.get("dualCursor") is False, f"native={r.get('native')} dom={r.get('dom')}")
    # 原生在編輯器 ↔ 編輯器有文字焦點；原生在聊天框 ↔ 編輯器無文字焦點（日常操作兩邊一致）
    for n in ("editor-baseline", "chat-to-editor-focusEditor", "editor-app-reactivate", "chat-mode-switch", "editor-slashFocus"):
        r = by.get(n, {})
        rec.check(f"[{tag}] {n} 原生在編輯器且編輯器有文字焦點", r.get("native", {}).get("inEditorWeb") is True and r.get("dom", {}).get("text") is True, f"row={r}"[:300])
    for n in ("editor-to-chat-focusInput", "chat-app-reactivate"):
        r = by.get(n, {})
        rec.check(f"[{tag}] {n} 原生在聊天輸入框且編輯器無文字焦點", r.get("native", {}).get("isChatInput") is True and r.get("dom", {}).get("text") is False, f"row={r}"[:300])
    log = data.get("diagLog") or []
    suspicious = [x for x in log if "⚠疑似雙游標" in x]
    healed = [x for x in log if "已讓編輯器網頁放掉文字焦點" in x]
    for n in DOM_ONLY:
        r = by.get(n, {})
        if heal:
            rec.check(f"[{tag}] {n} 巡檢放手後沒有雙游標", r.get("dualCursor") is False, f"row={r}"[:300])
        else:
            rec.check(f"[{tag}] {n} 重現雙游標狀態（原生在聊天框、編輯器有文字焦點）", r.get("dualCursor") is True, f"row={r}"[:300])
    rec.check(f"[{tag}] 診斷紀錄有「⚠疑似雙游標」", len(suspicious) >= 1, f"count={len(suspicious)}")
    if heal:
        rec.check(f"[{tag}] 診斷紀錄有放手那筆", len(healed) >= 1, f"count={len(healed)}")
    else:
        rec.check(f"[{tag}] 對照組沒有放手", len(healed) == 0, f"count={len(healed)}")
    # 診斷不記內容：紀錄只含固定欄位
    leak = [x for x in log if any(k in x for k in ("hw1", "main.cpp", "int main"))]
    rec.check(f"[{tag}] 診斷紀錄不含文字內容", not leak, f"leak={leak}")


def run_once(rec: Recorder, exam_app: pathlib.Path, heal: bool, marker: str, used_dirs: list) -> None:
    state_dir = TEMP_ROOT / f"focus-dual-cursor-{marker}-{'h' if heal else 'n'}"
    used_dirs.append(state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    out_file = state_dir / "focus-dual-probe.json"
    tag = "放手開啟" if heal else "對照"
    try:
        cmd = ["/usr/bin/open", "-g", "-n", str(exam_app), "--args", "--state-dir", str(state_dir), "--background",
               "-NSAppSleepDisabled", "YES", "--focus-dual-probe", str(out_file)]
        if not heal:
            cmd.append("--no-focus-heal")
        launch = subprocess.run(cmd, capture_output=True, text=True, check=False)
        rec.check(f"[{tag}] 啟動背景隔離測試實例", launch.returncode == 0, f"rc={launch.returncode} stderr={launch.stderr.strip()}")
        if launch.returncode != 0:
            return
        deadline = time.monotonic() + 60.0
        while time.monotonic() < deadline:
            if out_file.exists() and out_file.stat().st_size > 0:
                break
            time.sleep(0.25)
        stop_state_dir_processes(str(state_dir))
        if not out_file.exists() or out_file.stat().st_size == 0:
            rec.check(f"[{tag}] 產出 focus-dual-probe.json", False, "逾時 60s 未產出（舊版 main 無此掛鉤會在此失敗）")
            return
        try:
            data = json.loads(out_file.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            rec.check(f"[{tag}] 解析 JSON", False, str(exc))
            return
        verify_payload(rec, data, heal)
        keep = os.environ.get("DUALCURSOR_EXAM_OUT")
        if keep:
            pathlib.Path(keep).mkdir(parents=True, exist_ok=True)
            shutil.copy(out_file, pathlib.Path(keep) / f"matrix-{'heal' if heal else 'noheal'}.json")
    finally:
        stop_state_dir_processes(str(state_dir))
        if os.environ.get("DUALCURSOR_EXAM_KEEP") != "1":
            shutil.rmtree(state_dir, ignore_errors=True)


def main(argv: list[str]) -> int:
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
    rec = Recorder()
    prod_before = stat_sig(PROD_STATE_JSON)
    marker = psg.new_marker()
    used_dirs: list = []
    run_once(rec, exam_app, heal=True, marker=marker, used_dirs=used_dirs)
    run_once(rec, exam_app, heal=False, marker=marker, used_dirs=used_dirs)
    prod_after = stat_sig(PROD_STATE_JSON)
    psg.check_prod_state_untouched(rec.check, marker, used_dirs)
    print(f"總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 1 if rec.failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
