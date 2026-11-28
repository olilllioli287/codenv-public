#!/usr/bin/env python3
"""C512 原生考卷探針：CodeLab 對照打字＋標出差異（第 2 版）。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/codelab-ref-probe.py C512 <worktree 根目錄>

環境變數：
  EXAM_APP              必填，測試版 codenv.app 路徑（禁止指向正式 ~/Applications/codenv.app）
  CODELAB_REF_KEEP      設為 "1" 時保留暫存資料夾（預設收尾自動清除）

隔離保證：
  - 全程僅用 /private/tmp/codenv-test/codelab-ref-<pid>-<ts> 專屬暫存 --state-dir 與暫存練習資料夾
  - 不換 HOME、不碰正式偏好、不碰正式資料、不啟動正式 ~/Applications/codenv.app
  - 隨機 UUID 標記放進暫存資料夾名，結束後只讀一次正式 state.json 確認找不到標記（含對照組；見 prod_state_guard.py；不比 mtime）
  - 剪貼簿測試全程用具名 NSPasteboard(name:)（--codelab-pasteboard / refpaste=<name>），
    探針前後讀取系統剪貼簿 .general 的 changeCount 驗證完全未受影響
  - 以 open -g -n ... --background -NSAppSleepDisabled YES 啟動，不送真鍵盤、不 activate 視窗、不搶焦點
  - 收尾只對自己啟動且命令列吻合本次專屬 --state-dir 的 PID 送 SIGTERM/SIGKILL（不用 pkill）

涵蓋項目：
  - Phase 0：Node 純邏輯與效能（codelab-ref-logic.mjs：1a、對照組 dropTrailingDeletes=false、1b、1c、CRLF、全空、效能 10 萬字元 < 100 ms）
  - Phase 1：原生對照基本流程、防呆 1（同檔／symlink）、防呆 3（> 2 MB／二進位／Big5）、未存字與 token 與 undo 保護、
             左邊 refkeys（⌘S／F9／F10 不改兩檔）、右邊存檔隔離（範本 bytes/mtime 不變、recovery 無範本檔）、
             焦點只有一個游標（refalttab 後 edFocus=true、refFocus=false、visibleCursors=1）、
             contextLine 不含範本內容、四種版面切換與窄視窗收合（moreHasRef）、右邊開到範本同檔自動關對照
  - Phase 2：資料夾範本重開實例記憶保留；防呆 5（執行中刪範本檔 refcheck 關對照＋重開實例刪檔自動關對照）
  - Phase 3：剪貼簿隔離（有文字開啟、空剪貼簿拒絕、> 2 MB 拒絕、重開實例不保留）
  - Phase 4：防呆 4（空資料夾 file==nil 不開對照）；防呆 2（復原詢問中 pendingRecovery 開關對照不改 edReadOnly、還原成功）
"""

from __future__ import annotations

import ctypes
import ctypes.util
import hashlib
import json
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import time
import uuid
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

STOP_TIMEOUT_SEC = 6.0


class Recorder:
    def __init__(self) -> None:
        self.total = 0
        self.failed = 0

    def check(self, label: str, passed: bool, detail: str = "") -> bool:
        self.total += 1
        if not passed:
            self.failed += 1
        prefix = "PASS" if passed else "FAIL"
        print(f"{prefix}：{label}{'｜' + detail if detail else ''}", flush=True)
        return passed


def stat_sig(path: pathlib.Path) -> tuple[bool, int, int]:
    try:
        st = os.stat(path)
        return (True, st.st_mtime_ns, st.st_size)
    except FileNotFoundError:
        return (False, 0, 0)


# ── ObjC / AppKit NSPasteboard 隔離輔助（絕不寫入 .general） ──
class _PasteboardHelper:
    def __init__(self) -> None:
        self._objc = ctypes.cdll.LoadLibrary(ctypes.util.find_library("objc") or "/usr/lib/libobjc.A.dylib")
        # 確保 AppKit 已載入
        ctypes.cdll.LoadLibrary("/System/Library/Frameworks/AppKit.framework/AppKit")
        self._objc.objc_getClass.argtypes = [ctypes.c_char_p]
        self._objc.objc_getClass.restype = ctypes.c_void_p
        self._objc.sel_registerName.argtypes = [ctypes.c_char_p]
        self._objc.sel_registerName.restype = ctypes.c_void_p

    def _msg(self, restype: Any, argtypes: list[Any]):
        fn = ctypes.CFUNCTYPE(restype, ctypes.c_void_p, ctypes.c_void_p, *argtypes)(
            ("objc_msgSend", self._objc)
        )
        return fn

    def _nsstring(self, text: str) -> ctypes.c_void_p:
        cls = self._objc.objc_getClass(b"NSString")
        sel = self._objc.sel_registerName(b"stringWithUTF8String:")
        return self._msg(ctypes.c_void_p, [ctypes.c_char_p])(cls, sel, text.encode("utf-8"))

    def general_change_count(self) -> int:
        cls = self._objc.objc_getClass(b"NSPasteboard")
        pb = self._msg(ctypes.c_void_p, [])(cls, self._objc.sel_registerName(b"generalPasteboard"))
        return int(self._msg(ctypes.c_long, [])(pb, self._objc.sel_registerName(b"changeCount")))

    def set_named_string(self, name: str, text: str | None) -> None:
        cls = self._objc.objc_getClass(b"NSPasteboard")
        pb = self._msg(ctypes.c_void_p, [ctypes.c_void_p])(
            cls, self._objc.sel_registerName(b"pasteboardWithName:"), self._nsstring(name)
        )
        self._msg(ctypes.c_long, [])(pb, self._objc.sel_registerName(b"clearContents"))
        if text is not None:
            pb_type = self._nsstring("public.utf8-plain-text")
            self._msg(ctypes.c_bool, [ctypes.c_void_p, ctypes.c_void_p])(
                pb, self._objc.sel_registerName(b"setString:forType:"), self._nsstring(text), pb_type
            )


def parse_pasteboard_write_count_response(raw: Any) -> tuple[bool, int | None, str | None, str]:
    """嚴格解析 pasteboard-write-count 測試掛鉤輸出；逾時、空字串、非 JSON、拒絕或缺 count 一律判失敗，不 fallback 成 0。"""
    if isinstance(raw, str):
        text = raw.strip()
        if not text:
            return False, None, None, "掛鉤回應為空（可能逾時或斷線）"
        try:
            obj = json.loads(text)
        except json.JSONDecodeError as exc:
            return False, None, None, f"掛鉤回應非合法 JSON：{exc}｜{text[:120]}"
    elif isinstance(raw, dict):
        obj = raw
    else:
        return False, None, None, f"掛鉤回應型別無效：{type(raw).__name__}"

    if not isinstance(obj, dict):
        return False, None, None, f"掛鉤回應非 JSON object：{str(obj)[:120]}"
    if obj.get("ok") is not True:
        return False, None, None, f"掛鉤拒絕或失敗：ok={obj.get('ok')!r} error={obj.get('error')!r}"
    if "count" not in obj:
        return False, None, None, f"掛鉤回應缺少 count 欄位：{obj}"
    count = obj["count"]
    if isinstance(count, bool) or not isinstance(count, int) or count < 0:
        return False, None, None, f"掛鉤回應 count 無效：{count!r}"
    last_source = obj.get("lastSource")
    if last_source is not None and not isinstance(last_source, str):
        last_source = str(last_source)
    return True, count, last_source, f"count={count}" + (f" lastSource={last_source}" if last_source else "")


def verify_pasteboard_write_count_runs(runs: list[tuple[str, Any, Any]]) -> tuple[bool, str]:
    """驗證每趟隔離實例的 pasteboard-write-count before/after 差值皆為 0 且掛鉤回應合法。"""
    if not runs:
        return False, "未收集到任何 pasteboard-write-count 量測趟次"
    total_before = 0
    total_after = 0
    total_delta = 0
    errors: list[str] = []
    sources: list[str] = []
    per_run: list[str] = []
    for tag, raw_before, raw_after in runs:
        ok_b, cnt_b, src_b, det_b = parse_pasteboard_write_count_response(raw_before)
        ok_a, cnt_a, src_a, det_a = parse_pasteboard_write_count_response(raw_after)
        if not ok_b or cnt_b is None:
            errors.append(f"{tag}.before:{det_b}")
            continue
        if not ok_a or cnt_a is None:
            errors.append(f"{tag}.after:{det_a}")
            continue
        delta = cnt_a - cnt_b
        total_before += cnt_b
        total_after += cnt_a
        total_delta += delta
        per_run.append(f"{tag}:{cnt_b}->{cnt_a}(Δ{delta})")
        if src_a:
            sources.append(f"{tag}:{src_a}")
        elif src_b:
            sources.append(f"{tag}:{src_b}")
        if delta != 0:
            errors.append(f"{tag}:appWriteCount(after-before)={delta} (before={cnt_b}, after={cnt_a})")
    ok = len(errors) == 0 and total_delta == 0
    detail = (
        f"appWriteCount(after-before)={total_delta} "
        f"before={total_before} after={total_after} runs={len(runs)} "
        f"[{', '.join(per_run)}]"
    )
    if sources:
        detail += f" lastSource={sources}"
    if errors:
        detail += f" errors={errors}"
    return ok, detail


def find_pids_for_state_dir(state_dir: str) -> list[int]:
    if psread is not None and hasattr(psread, "list_processes"):
        rows = psread.list_processes()
        return [int(pid) for pid, cmd in rows if state_dir in cmd and "Workbench" in cmd]
    proc = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True, check=False)
    pids: list[int] = []
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            if state_dir in parts[1] and "Workbench" in parts[1]:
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


def write_codelab_state(state_dir: pathlib.Path, proj_dir: pathlib.Path) -> tuple[str, str]:
    """預建隔離 state.json，讓啟動時直接把暫存 proj_dir 掛成程式碼學習專區並附掛 CodeLabView。"""
    group_id = str(uuid.uuid4()).upper()
    proj_id = str(uuid.uuid4()).upper()
    conv_id = str(uuid.uuid4()).upper()
    state = {
        "projects": [
            {
                "id": proj_id,
                "name": proj_dir.name,
                "path": str(proj_dir),
                "expanded": True,
                "groupID": group_id,
            }
        ],
        "groups": [
            {
                "id": group_id,
                "name": "程式碼學習專區",
                "expanded": True,
                "archiveOpen": False,
            }
        ],
        "conversations": [
            {
                "id": conv_id,
                "projectID": proj_id,
                "groupID": group_id,
                "title": "對照測試",
                "claudeSession": conv_id,
                "createdAt": 1000,
                "lastOpened": 1000,
                "renamed": True,
            }
        ],
        "selected": conv_id,
    }
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
    return conv_id, proj_id


def parse_kv(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def parse_js_field(kv: dict[str, str]) -> dict[str, Any]:
    raw = kv.get("js", "")
    if not raw or raw == "nil":
        return {}
    try:
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else {}
    except json.JSONDecodeError:
        return {}


def launch_and_wait(
    exam_app: pathlib.Path,
    state_dir: pathlib.Path,
    extra_args: list[str],
    wait_files: list[pathlib.Path],
    timeout_sec: float = 45.0,
    env_override: dict[str, str] | None = None,
) -> tuple[bool, str]:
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
        *extra_args,
    ]
    env = os.environ.copy()
    if env_override:
        env.update(env_override)
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False, env=env)
    if proc.returncode != 0:
        return False, f"open rc={proc.returncode} stderr={proc.stderr.strip()}"

    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        if all(f.exists() and f.stat().st_size > 0 for f in wait_files):
            time.sleep(0.3)
            return True, "ok"
        time.sleep(0.25)

    missing = [f.name for f in wait_files if not (f.exists() and f.stat().st_size > 0)]
    return False, f"逾時 {timeout_sec}s，缺少輸出：{missing}"


def read_text_safe(p: pathlib.Path) -> str:
    try:
        return p.read_text(encoding="utf-8")
    except OSError:
        return ""


def recovery_hash(file_path: pathlib.Path) -> str:
    canonical = os.path.normpath(str(file_path))
    # Swift 的 standardizedFileURL.path 會把 /private/tmp、/private/var、/private/etc 去掉 /private；
    # 少了這步算出的雜湊對不上 App 的復原檔檔名（防呆 2 與「存檔隔離」兩處都會變成空測）
    for top in ("tmp", "var", "etc"):
        if canonical.startswith(f"/private/{top}/") or canonical == f"/private/{top}":
            canonical = canonical[len("/private"):]
            break
    return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def run_phase0_logic(rec: Recorder, worktree: pathlib.Path) -> None:
    logic_script = worktree / "scripts" / "exam" / "codelab-ref-logic.mjs"
    proc = subprocess.run(["node", str(logic_script), str(worktree)], capture_output=True, text=True, check=False)
    for line in proc.stdout.splitlines():
        if line.strip():
            print(f"  [logic] {line}", flush=True)
    if proc.stderr.strip():
        print(f"  [logic stderr] {proc.stderr.strip()}", flush=True)
    rec.check("Phase 0：Node 純邏輯與 10 萬字元效能全通過", proc.returncode == 0, f"rc={proc.returncode}")

    # pasteboard-write-count 解析與驗證對照組（不碰 App）
    pb_good_ok, pb_good_det = verify_pasteboard_write_count_runs([
        ("p1", '{"ok":true,"count":0}', '{"ok":true,"count":0}'),
    ])
    pb_bad_cases = [
        ("寫入差值非 0", verify_pasteboard_write_count_runs([("p1", '{"ok":true,"count":0}', '{"ok":true,"count":1,"lastSource":"Test.swift:1"}')])[0]),
        ("掛鉤拒絕 ok=false", verify_pasteboard_write_count_runs([("p1", '{"ok":false,"error":"需要 --state-dir"}', '{"ok":true,"count":0}')])[0]),
        ("缺 count 欄位", verify_pasteboard_write_count_runs([("p1", '{"ok":true}', '{"ok":true,"count":0}')])[0]),
        ("空字串／逾時", verify_pasteboard_write_count_runs([("p1", "", '{"ok":true,"count":0}')])[0]),
        ("非 JSON", verify_pasteboard_write_count_runs([("p1", "not-json", '{"ok":true,"count":0}')])[0]),
        ("count 為布林值", verify_pasteboard_write_count_runs([("p1", {"ok": True, "count": False}, {"ok": True, "count": 0})])[0]),
    ]
    pb_leaked = [name for name, passed in pb_bad_cases if passed]
    rec.check(
        "Phase 0：pasteboard-write-count 驗證對照組（好樣本通過、6 種壞樣本全拒）",
        pb_good_ok and len(pb_leaked) == 0,
        f"good={pb_good_det} leaked={pb_leaked}",
    )


def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] != "C512":
        print("用法：codelab-ref-probe.py C512 <worktree 根目錄>", flush=True)
        return 2

    worktree = pathlib.Path(argv[2]).resolve()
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
    base_dir = TEMP_ROOT / f"codelab-ref-{marker}"
    base_dir.mkdir(parents=True, exist_ok=True)

    rec = Recorder()
    pb = _PasteboardHelper()
    prod_before = stat_sig(PROD_STATE_JSON)
    pb_before = pb.general_change_count()

    # 先跑 Phase 0 純邏輯與效能
    run_phase0_logic(rec, worktree)

    state1 = base_dir / "state1"
    state_empty = base_dir / "state-empty"
    state_rec = base_dir / "state-recovery"
    proj1 = base_dir / "proj1"
    proj_empty = base_dir / "proj-empty"
    out_dir = base_dir / "out"
    for d in (state1, state_empty, state_rec, proj1, proj_empty, out_dir):
        d.mkdir(parents=True, exist_ok=True)

    # 準備 Phase 1 測試檔案
    right_file = proj1 / "right.cpp"
    ref1_file = proj1 / "ref1.cpp"
    ref2_file = proj1 / "ref2.cpp"
    ref_big5_file = proj1 / "ref_big5.cpp"
    ref_huge_file = proj1 / "ref_huge.cpp"
    ref_bin_file = proj1 / "ref_bin.cpp"
    right_link = proj1 / "right_link.cpp"
    ref1_link = proj1 / "ref1_link.cpp"

    ref1_content = (
        "#include <iostream>\n"
        "// REF1_UNIQUE_TOKEN_98765\n"
        "int main() {\n"
        "    int x = 10;\n"
        "    return 0;\n"
        "}\n"
    )
    ref2_content = "// REF2_TEMPLATE\nint foo() { return 42; }\n"
    right_init = "#include <iostream>\nint main() {\n    int x = 1\n"
    right_link_target_content = right_init

    right_file.write_text(right_link_target_content, encoding="utf-8")
    ref1_file.write_text(ref1_content, encoding="utf-8")
    ref2_file.write_text(ref2_content, encoding="utf-8")
    ref_big5_file.write_bytes("// 測試中文Big5範本\nint big5_ok = 1;\n".encode("big5"))
    ref_huge_file.write_bytes(b"a" * (2 * 1024 * 1024 + 128))
    ref_bin_file.write_bytes(b"\x00\x01\x02\xff\xfe\x00\x89PNG\r\n\x1a\n" * 64)
    os.symlink(right_file, right_link)
    os.symlink(ref1_file, ref1_link)

    write_codelab_state(state1, proj1)
    pb_runs: list[tuple[str, Any, Any]] = []

    try:
        # ══════════════════ Phase 1：基本對照、防呆 1/3、未存字/token/undo、存檔隔離、左鍵無效、焦點、contextLine、四版面 ══════════════════
        p1_outs = {
            "pb_before": out_dir / "p1_00_pb_before.json",
            "init": out_dir / "p1_01_init.txt",
            "same_direct": out_dir / "p1_02_same_direct.txt",
            "same_link": out_dir / "p1_03_same_link.txt",
            "huge": out_dir / "p1_04_huge.txt",
            "bin": out_dir / "p1_05_bin.txt",
            "big5": out_dir / "p1_06_big5.txt",
            "edit_unsaved": out_dir / "p1_07_edit.txt",
            "open_ref1": out_dir / "p1_08_ref1.txt",
            "state_ref1": out_dir / "p1_09_state1.txt",
            "open_ref2": out_dir / "p1_10_ref2.txt",
            "state_ref2": out_dir / "p1_11_state2.txt",
            "close_ref": out_dir / "p1_12_close.txt",
            "state_closed": out_dir / "p1_13_state_closed.txt",
            "reopen_ref1": out_dir / "p1_14_reopen_ref1.txt",
            "undo_check": out_dir / "p1_15_undo.txt",
            "web1": out_dir / "p1_15a_webfocus.txt",
            "left_focus": out_dir / "p1_15b_left_focus.txt",
            "refkeys": out_dir / "p1_16_refkeys.txt",
            "webblur": out_dir / "p1_16a_webblur.txt",
            "web2": out_dir / "p1_16b_webfocus2.txt",
            "alttab": out_dir / "p1_17_alttab.txt",
            "context": out_dir / "p1_18_context.txt",
            "save_right": out_dir / "p1_19_save_right.txt",
            "modes": out_dir / "p1_20_modes.txt",
            "narrow_snap": out_dir / "p1_21_narrow.txt",
            "open_same_link": out_dir / "p1_22_open_same_link.txt",
            "state_after_same": out_dir / "p1_23_state_after_same.txt",
            "restore_right": out_dir / "p1_24_restore_right.txt",
            "persist_ref1": out_dir / "p1_25_persist_ref1.txt",
            "pb_after": out_dir / "p1_26_pb_after.json",
        }
        narrow_png = out_dir / "p1_narrow.png"

        # 記錄 ref1 與 right 初始簽章（在啟動前）
        ref1_sig_before = stat_sig(ref1_file)
        ref1_bytes_before = ref1_file.read_bytes()

        p1_args = [
            "--codelab", f"1.8:pasteboard-write-count:{p1_outs['pb_before']}",
            "--codelab", f"3.0:open={right_file}:{p1_outs['init']}",
            "--codelab", f"4.5:refopen={right_file}:{p1_outs['same_direct']}",
            "--codelab", f"5.2:refopen={right_link}:{p1_outs['same_link']}",
            "--codelab", f"5.9:refopen={ref_huge_file}:{p1_outs['huge']}",
            "--codelab", f"6.6:refopen={ref_bin_file}:{p1_outs['bin']}",
            "--codelab", f"7.3:refopen={ref_big5_file}:{p1_outs['big5']}",
            # 用 executeEdits 寫入未存字以便後續測試 undo
            "--codelab", (
                "8.2:js="
                "(() => { const e = monaco.editor.getEditors()[0]; const m = e.getModel();"
                " e.executeEdits('exam', [Object.fromEntries([['range', m.getFullModelRange()], ['text', '#include <iostream>\\nint main() {\\n    int x = 10\\n']])]);"
                " return JSON.stringify(cl.text()); })()"
                f":{p1_outs['edit_unsaved']}"
            ),
            "--codelab", f"9.2:refopen={ref1_file}:{p1_outs['open_ref1']}",
            "--codelab", f"10.0:refstate:{p1_outs['state_ref1']}",
            "--codelab", f"10.8:refopen={ref2_file}:{p1_outs['open_ref2']}",
            "--codelab", f"11.6:refstate:{p1_outs['state_ref2']}",
            "--codelab", f"12.4:refclose:{p1_outs['close_ref']}",
            "--codelab", f"13.2:refstate:{p1_outs['state_closed']}",
            "--codelab", f"14.0:refopen={ref1_file}:{p1_outs['reopen_ref1']}",
            # 測試 undo 後再 redo 回來，確認開關對照未清 undo stack
            "--codelab", (
                "14.8:js="
                "(() => { const e = monaco.editor.getEditors()[0]; const before = cl.text().text;"
                " e.trigger('keyboard', 'undo', null); const afterUndo = cl.text().text;"
                " e.trigger('keyboard', 'redo', null); const afterRedo = cl.text().text;"
                " return JSON.stringify(Object.fromEntries([['before', before], ['afterUndo', afterUndo], ['afterRedo', afterRedo]])); })()"
                f":{p1_outs['undo_check']}"
            ),
            # 焦點移左邊按 ⌘S/F9/F10。順序很重要：先把原生第一回應者交給網頁並等網頁的 window focus 處理完（≥1.2 秒），
            # 再讓左邊範本編輯器拿到 DOM 焦點，最後才送按鍵；否則網頁隨後的 window focus 會把焦點導回右邊，按鍵就打到右邊（舊版探針的誤測）
            "--codelab", f"15.4:webfocus:{p1_outs['web1']}",
            "--codelab", f"17.0:js=cl.focusRef(); JSON.stringify(cl.refState()):{p1_outs['left_focus']}",
            "--codelab", f"17.8:refkeys:{p1_outs['refkeys']}",
            # 模擬切去別的 App 再切回：原生放開焦點（網頁失焦）→ 原生焦點交回網頁（網頁收到 window focus）→ Swift 端 didBecomeActive 路徑
            "--codelab", f"18.8:webblur:{p1_outs['webblur']}",
            "--codelab", f"19.4:webfocus:{p1_outs['web2']}",
            "--codelab", f"21.0:refalttab:{p1_outs['alttab']}",
            # contextLine 不含範本內容
            "--codelab", f"21.8:context:{p1_outs['context']}",
            # 右邊存檔（走真實 post save 路徑）
            "--codelab", (
                "22.6:js="
                "(() => { const t = cl.text(); window.webkit.messageHandlers.codelab.postMessage(Object.fromEntries([['type', 'save'], ['text', t.text], ['path', t.path], ['token', t.token]])); return 'sent'; })()"
                f":{p1_outs['save_right']}"
            ),
            # 切換 mode4 再切回 mode1 驗證對照仍在
            "--codelab", f"23.6:mode4:{p1_outs['modes']}",
            # 窄視窗收合驗證
            "--codelab", f"24.6:snap=340|{narrow_png}:{p1_outs['narrow_snap']}",
            # 右邊經 open= 開到範本 symlink（防呆 1）→ 應自動關對照
            "--codelab", f"26.0:open={ref1_link}:{p1_outs['open_same_link']}",
            "--codelab", f"27.0:refstate:{p1_outs['state_after_same']}",
            # 切回 right.cpp 並重新開啟 ref1.cpp 給 Phase 2 測記憶
            "--codelab", f"27.8:open={right_file}:{p1_outs['restore_right']}",
            "--codelab", f"28.8:refopen={ref1_file}:{p1_outs['persist_ref1']}",
            "--codelab", f"29.6:pasteboard-write-count:{p1_outs['pb_after']}",
        ]

        ok, msg = launch_and_wait(exam_app, state1, p1_args, list(p1_outs.values()), timeout_sec=65.0)
        stop_state_dir_processes(str(state1))
        pb_runs.append(("Phase1", read_text_safe(p1_outs["pb_before"]), read_text_safe(p1_outs["pb_after"])))
        rec.check("Phase 1：隔離背景實例完成所有探針動作", ok, msg)

        if ok:
            # 防呆 1（同檔與 symlink）
            s_direct = read_text_safe(p1_outs["same_direct"])
            s_link = read_text_safe(p1_outs["same_link"])
            rec.check("[防呆 1] 直接選右邊同一檔當範本被拒絕", "refActive=false" in s_direct, s_direct.strip())
            rec.check("[防呆 1] 選指向右邊檔案的 symlink 當範本被拒絕", "refActive=false" in s_link, s_link.strip())

            # 防呆 3（> 2 MB、二進位、Big5）
            s_huge = read_text_safe(p1_outs["huge"])
            s_bin = read_text_safe(p1_outs["bin"])
            s_big5 = read_text_safe(p1_outs["big5"])
            rec.check("[防呆 3] 超過 2 MB 範本檔不開對照並顯示上限提示", "refActive=false" in s_huge and "2 MB" in s_huge, s_huge.strip())
            rec.check("[防呆 3] 二進位／壞編碼範本檔不開對照", "refActive=false" in s_bin, s_bin.strip())
            rec.check("[防呆 3] Big5 編碼範本檔可正常開啟對照", "refActive=true" in s_big5, s_big5.strip())

            # 未存字、token 不變、undo 保留
            edit_raw = read_text_safe(p1_outs["edit_unsaved"]).replace("js→ ", "", 1).strip()
            try:
                edit_obj = json.loads(edit_raw)
            except json.JSONDecodeError:
                edit_obj = {}
            unsaved_text = edit_obj.get("text", "")
            orig_token = edit_obj.get("token", "")

            kv1 = parse_kv(read_text_safe(p1_outs["state_ref1"]))
            js1 = parse_js_field(kv1)
            kv2 = parse_kv(read_text_safe(p1_outs["state_ref2"]))
            js2 = parse_js_field(kv2)
            kv_closed = parse_kv(read_text_safe(p1_outs["state_closed"]))
            js_closed = parse_js_field(kv_closed)

            rec.check("[未存字] 開 ref1 後 refActive=true、editorCount=2、refReadOnly=true",
                      kv1.get("refActive") == "true" and js1.get("editorCount") == 2 and js1.get("refReadOnly") is True,
                      f"refActive={kv1.get('refActive')}, editorCount={js1.get('editorCount')}, refReadOnly={js1.get('refReadOnly')}")
            rec.check("[未存字] 開對照／換範本／關對照全程 token 不變",
                      bool(orig_token) and js1.get("token") == orig_token and js2.get("token") == orig_token and js_closed.get("token") == orig_token,
                      f"orig={orig_token}, s1={js1.get('token')}, s2={js2.get('token')}, closed={js_closed.get('token')}")
            rec.check("[未存字] 範本文字與差異標記正確載入（第 3 行缺分號）",
                      js1.get("refText") == ref1_content and len(js1.get("diffLineMarks") or []) > 0,
                      f"refMatch={js1.get('refText') == ref1_content}, marks={js1.get('diffLineMarks')}")

            undo_raw = read_text_safe(p1_outs["undo_check"]).replace("js→ ", "", 1).strip()
            try:
                undo_obj = json.loads(undo_raw)
            except json.JSONDecodeError:
                undo_obj = {}
            rec.check("[未存字] 開關對照＋換範本後文字一字不差且 ⌘Z undo 仍可復原",
                      undo_obj.get("before") == unsaved_text and undo_obj.get("afterUndo") == right_init and undo_obj.get("afterRedo") == unsaved_text,
                      f"beforeMatch={undo_obj.get('before') == unsaved_text}, undoMatch={undo_obj.get('afterUndo') == right_init}")

            # 存檔隔離與左邊按鍵無效
            ref1_sig_after = stat_sig(ref1_file)
            ref1_bytes_after = ref1_file.read_bytes()
            right_bytes_after = right_file.read_bytes()
            rec.check("[存檔隔離] 右邊存檔後 right.cpp bytes 更新為新內容",
                      right_bytes_after == unsaved_text.encode("utf-8"),
                      f"len={len(right_bytes_after)}")
            rec.check("[存檔隔離] 範本檔 ref1.cpp bytes 與 mtime 全程不變",
                      ref1_bytes_before == ref1_bytes_after and ref1_sig_before == ref1_sig_after,
                      f"before={ref1_sig_before}, after={ref1_sig_after}")
            ref1_recovery = state1 / "codelab" / "recovery" / f"{recovery_hash(ref1_file)}.json"
            rec.check("[存檔隔離] recovery 資料夾不存在範本路徑對應的復原檔", not ref1_recovery.exists(), str(ref1_recovery))

            # 左邊按鍵：按鍵前左邊真的有焦點（refFocus=true、edFocus=false），按 ⌘S／F9／F10 後不檢查、不執行、不存檔
            kv_lf = parse_kv(read_text_safe(p1_outs["left_focus"]).replace("js→ ", "js=", 1))
            lf_raw = read_text_safe(p1_outs["left_focus"]).replace("js→ ", "", 1).strip()
            try:
                lf = json.loads(lf_raw)
            except json.JSONDecodeError:
                lf = {}
            rec.check("[左邊按鍵] 按鍵前左邊範本確實有焦點（refFocus=true、edFocus=false）",
                      lf.get("refFocus") is True and lf.get("edFocus") is False,
                      f"refFocus={lf.get('refFocus')}, edFocus={lf.get('edFocus')}")
            keys_txt = read_text_safe(p1_outs["refkeys"])
            kv_keys = parse_kv(keys_txt)
            rec.check("[左邊按鍵] 左邊按 ⌘S／F9／F10 不觸發檢查或執行，且未存字仍未存（dirty=true）",
                      "檢查完" not in keys_txt and "執行中" not in keys_txt and "dirty=true" in keys_txt,
                      keys_txt.strip()[:200])

            # 焦點與單一游標
            kv_at = parse_kv(read_text_safe(p1_outs["alttab"]))
            js_at = parse_js_field(kv_at)
            rec.check("[焦點] 左邊聚焦後 Alt-Tab 回來：edFocus=true、refFocus=false",
                      js_at.get("edFocus") is True and js_at.get("refFocus") is False,
                      f"edFocus={js_at.get('edFocus')}, refFocus={js_at.get('refFocus')}")
            rec.check("[焦點] DOM 可見打字游標只有一個（visibleCursors === 1）",
                      js_at.get("visibleCursors") == 1,
                      f"visibleCursors={js_at.get('visibleCursors')}")

            # contextLine 隔離
            ctx_text = read_text_safe(p1_outs["context"])
            rec.check("[contextLine] 只含右邊檔名、不含範本專屬內容",
                      "right.cpp" in ctx_text and "REF1_UNIQUE_TOKEN_98765" not in ctx_text and "ref1.cpp" not in ctx_text,
                      ctx_text.strip()[:160])

            # 窄視窗收合
            rec.check("[窄視窗] snap 產生截圖", narrow_png.exists() and narrow_png.stat().st_size > 0, str(narrow_png))

            # 防呆 1：右邊開到範本 symlink 自動關對照
            kv_same = parse_kv(read_text_safe(p1_outs["state_after_same"]))
            rec.check("[防呆 1] 右邊開到與範本相同檔案（symlink）→ 自動關對照＋灰字",
                      kv_same.get("refActive") == "false" and "相同" in kv_same.get("status", ""),
                      f"refActive={kv_same.get('refActive')}, status={kv_same.get('status')}")

        # ══════════════════ Phase 2：記憶重開＋防呆 5（執行中刪檔與重開刪檔） ══════════════════
        p2a_pb_before = out_dir / "p2a_00_pb_before.json"
        p2_state = out_dir / "p2_01_relaunch_state.txt"
        p2_after_del = out_dir / "p2_02_after_del.txt"
        p2_open_del2 = out_dir / "p2_03_open_del2.txt"
        p2a_pb_after = out_dir / "p2a_04_pb_after.json"
        ref_del2 = proj1 / "ref_del2.cpp"
        ref_del2.write_text("// will be deleted before relaunch\n", encoding="utf-8")

        # 啟動 Phase 2a：檢查記憶恢復，接著刪除 ref1.cpp 並觸發 refcheck，再設 ref_del2.cpp
        ok2a, msg2a = launch_and_wait(
            exam_app,
            state1,
            [
                "--codelab", f"1.8:pasteboard-write-count:{p2a_pb_before}",
                "--codelab", f"3.0:refstate:{p2_state}",
                "--codelab", f"6.5:refcheck:{p2_after_del}",
                "--codelab", f"7.5:refopen={ref_del2}:{p2_open_del2}",
                "--codelab", f"8.3:pasteboard-write-count:{p2a_pb_after}",
            ],
            [p2a_pb_before, p2_state],
            timeout_sec=25.0,
        )
        # 在 p2_state 產出後、refcheck 執行前刪掉 ref1.cpp
        if ok2a and ref1_file.exists():
            ref1_file.unlink()
        # 等 p2_after_del、p2_open_del2 與 p2a_pb_after
        deadline2 = time.monotonic() + 20.0
        while time.monotonic() < deadline2:
            if p2_after_del.exists() and p2_open_del2.exists() and p2a_pb_after.exists() and p2a_pb_after.stat().st_size > 0:
                time.sleep(0.3)
                break
            time.sleep(0.2)
        stop_state_dir_processes(str(state1))
        pb_runs.append(("Phase2a", read_text_safe(p2a_pb_before), read_text_safe(p2a_pb_after)))

        kv_p2 = parse_kv(read_text_safe(p2_state))
        js_p2 = parse_js_field(kv_p2)
        rec.check("[記憶] 重開測試實例後資料夾範本仍在且左邊內容相符",
                  kv_p2.get("refActive") == "true" and js_p2.get("refText") == ref1_content,
                  f"refActive={kv_p2.get('refActive')}, refMatch={js_p2.get('refText') == ref1_content}")

        s_p2_del = read_text_safe(p2_after_del)
        rec.check("[防呆 5] 執行中刪範本檔後 refcheck → 自動關對照＋灰字",
                  "refActive=false" in s_p2_del and "不存在" in s_p2_del,
                  s_p2_del.strip())

        # Phase 2b：刪掉 ref_del2.cpp 再重開實例 → 啟動自動關對照
        if ref_del2.exists():
            ref_del2.unlink()
        p2b_pb_before = out_dir / "p2b_00_pb_before.json"
        p2b_state = out_dir / "p2_04_relaunch_deleted.txt"
        p2b_pb_after = out_dir / "p2b_05_pb_after.json"
        ok2b, msg2b = launch_and_wait(
            exam_app,
            state1,
            [
                "--codelab", f"1.8:pasteboard-write-count:{p2b_pb_before}",
                "--codelab", f"3.0:refstate:{p2b_state}",
                "--codelab", f"3.8:pasteboard-write-count:{p2b_pb_after}",
            ],
            [p2b_pb_before, p2b_state, p2b_pb_after],
            timeout_sec=25.0,
        )
        stop_state_dir_processes(str(state1))
        pb_runs.append(("Phase2b", read_text_safe(p2b_pb_before), read_text_safe(p2b_pb_after)))
        kv_p2b = parse_kv(read_text_safe(p2b_state))
        rec.check("[防呆 5] 範本檔被刪後重開實例 → 自動關對照且無例外",
                  ok2b and kv_p2b.get("refActive") == "false",
                  f"ok={ok2b}, refActive={kv_p2b.get('refActive')}, status={kv_p2b.get('status')}")

        # ══════════════════ Phase 3：剪貼簿隔離（有文字、空、> 2 MB、重開不保留） ══════════════════
        pb_valid = f"codenv-test-ref-valid-{os.getpid()}"
        pb_empty = f"codenv-test-ref-empty-{os.getpid()}"
        pb_huge = f"codenv-test-ref-huge-{os.getpid()}"
        clip_text = "// CLIPBOARD_TEMPLATE_OK\nint clip_val = 99;\n"
        pb.set_named_string(pb_valid, clip_text)
        pb.set_named_string(pb_empty, None)
        pb.set_named_string(pb_huge, "x" * (2 * 1024 * 1024 + 64))

        p3a_pb_before = out_dir / "p3a_00_pb_before.json"
        p3_empty = out_dir / "p3_01_empty.txt"
        p3_huge = out_dir / "p3_02_huge.txt"
        p3_valid = out_dir / "p3_03_valid.txt"
        p3_state = out_dir / "p3_04_state.txt"
        p3a_pb_after = out_dir / "p3a_05_pb_after.json"
        ok3a, msg3a = launch_and_wait(
            exam_app,
            state1,
            [
                "--codelab-pasteboard", pb_empty,
                "--codelab", f"1.8:pasteboard-write-count:{p3a_pb_before}",
                "--codelab", f"3.0:refpaste={pb_empty}:{p3_empty}",
                "--codelab", f"4.0:refpaste={pb_huge}:{p3_huge}",
                "--codelab", f"5.0:refpaste={pb_valid}:{p3_valid}",
                "--codelab", f"5.8:refstate:{p3_state}",
                "--codelab", f"6.6:pasteboard-write-count:{p3a_pb_after}",
            ],
            [p3a_pb_before, p3_empty, p3_huge, p3_valid, p3_state, p3a_pb_after],
            timeout_sec=30.0,
        )
        stop_state_dir_processes(str(state1))
        pb_runs.append(("Phase3a", read_text_safe(p3a_pb_before), read_text_safe(p3a_pb_after)))

        s3_empty = read_text_safe(p3_empty)
        s3_huge = read_text_safe(p3_huge)
        kv3 = parse_kv(read_text_safe(p3_state))
        js3 = parse_js_field(kv3)
        rec.check("[剪貼簿] 空剪貼簿不開對照並提示「剪貼簿沒有文字」",
                  ok3a and "refActive=false" in s3_empty and "剪貼簿沒有文字" in s3_empty, s3_empty.strip())
        rec.check("[剪貼簿] 超過 2 MB 剪貼簿不開對照",
                  ok3a and "refActive=false" in s3_huge and "2 MB" in s3_huge, s3_huge.strip())
        rec.check("[剪貼簿] 有文字剪貼簿開啟對照且左邊文字相符",
                  ok3a and kv3.get("refActive") == "true" and kv3.get("refFromClipboard") == "true" and js3.get("refText") == clip_text,
                  f"refActive={kv3.get('refActive')}, fromClip={kv3.get('refFromClipboard')}, match={js3.get('refText') == clip_text}")

        # 重開實例驗證剪貼簿範本不保留
        p3b_pb_before = out_dir / "p3b_00_pb_before.json"
        p3_relaunch = out_dir / "p3_05_relaunch.txt"
        p3b_pb_after = out_dir / "p3b_06_pb_after.json"
        ok3b, _ = launch_and_wait(
            exam_app,
            state1,
            [
                "--codelab", f"1.8:pasteboard-write-count:{p3b_pb_before}",
                "--codelab", f"3.0:refstate:{p3_relaunch}",
                "--codelab", f"3.8:pasteboard-write-count:{p3b_pb_after}",
            ],
            [p3b_pb_before, p3_relaunch, p3b_pb_after],
            timeout_sec=25.0,
        )
        stop_state_dir_processes(str(state1))
        pb_runs.append(("Phase3b", read_text_safe(p3b_pb_before), read_text_safe(p3b_pb_after)))
        kv3b = parse_kv(read_text_safe(p3_relaunch))
        rec.check("[剪貼簿] 重開測試實例後剪貼簿範本不保留",
                  ok3b and kv3b.get("refActive") == "false",
                  f"refActive={kv3b.get('refActive')}")

        # ══════════════════ Phase 4：防呆 4（file==nil）與防呆 2（pendingRecovery） ══════════════════
        write_codelab_state(state_empty, proj_empty)
        p4a_pb_before = out_dir / "p4a_00_pb_before.json"
        p4_nofile_open = out_dir / "p4_01_nofile_open.txt"
        p4_nofile_paste = out_dir / "p4_02_nofile_paste.txt"
        p4a_pb_after = out_dir / "p4a_03_pb_after.json"
        ok4a, _ = launch_and_wait(
            exam_app,
            state_empty,
            [
                "--codelab", f"1.8:pasteboard-write-count:{p4a_pb_before}",
                "--codelab", f"3.0:refopen={ref2_file}:{p4_nofile_open}",
                "--codelab", f"4.0:refpaste={pb_valid}:{p4_nofile_paste}",
                "--codelab", f"4.8:pasteboard-write-count:{p4a_pb_after}",
            ],
            [p4a_pb_before, p4_nofile_open, p4_nofile_paste, p4a_pb_after],
            timeout_sec=25.0,
        )
        stop_state_dir_processes(str(state_empty))
        pb_runs.append(("Phase4a", read_text_safe(p4a_pb_before), read_text_safe(p4a_pb_after)))
        s4_open = read_text_safe(p4_nofile_open)
        s4_paste = read_text_safe(p4_nofile_paste)
        rec.check("[防呆 4] 右邊未開任何檔（file==nil）→ refopen 拒絕並提示「先開一個檔」",
                  ok4a and "refActive=false" in s4_open and "先開一個檔" in s4_open, s4_open.strip())
        rec.check("[防呆 4] 右邊未開任何檔（file==nil）→ refpaste 拒絕並提示「先開一個檔」",
                  ok4a and "refActive=false" in s4_paste and "先開一個檔" in s4_paste, s4_paste.strip())

        # 防呆 2：復原詢問中開關對照不改 ed 的 readOnly，還原後內容＝復原檔
        proj_rec = base_dir / "proj-rec"
        proj_rec.mkdir(parents=True, exist_ok=True)
        rec_right = proj_rec / "main.cpp"
        rec_ref = proj_rec / "tpl.cpp"
        rec_disk_text = "int main() { return 0; }\n"
        rec_saved_text = "int main() { return 777; }\n"
        rec_right.write_text(rec_disk_text, encoding="utf-8")
        rec_ref.write_text("int main() { return 1; }\n", encoding="utf-8")
        write_codelab_state(state_rec, proj_rec)
        rec_dir = state_rec / "codelab" / "recovery"
        rec_dir.mkdir(parents=True, exist_ok=True)
        rec_payload = {
            "path": str(rec_right),
            "text": rec_saved_text,
            "savedAt": int(time.time() * 1000) + 60000,
            "baseline": rec_disk_text,
        }
        (rec_dir / f"{recovery_hash(rec_right)}.json").write_text(json.dumps(rec_payload), encoding="utf-8")

        p4b_pb_before = out_dir / "p4b_00_pb_before.json"
        p4_rec_open_file = out_dir / "p4_02b_rec_open_file.txt"
        p4_rec_before = out_dir / "p4_03_rec_before.txt"
        p4_rec_open = out_dir / "p4_04_rec_openref.txt"
        p4_rec_state_open = out_dir / "p4_05_rec_state_open.txt"
        p4_rec_close = out_dir / "p4_06_rec_closeref.txt"
        p4_rec_state_close = out_dir / "p4_07_rec_state_close.txt"
        p4_rec_restore = out_dir / "p4_08_rec_restore.txt"
        p4_rec_after = out_dir / "p4_09_rec_after.txt"
        p4b_pb_after = out_dir / "p4b_10_pb_after.json"

        ok4b, _ = launch_and_wait(
            exam_app,
            state_rec,
            [
                # 先明確開有復原檔的 main.cpp：App 啟動預設開的不一定是它（舊版探針沒開，結果開到 tpl.cpp，根本沒進到 pendingRecovery）
                "--codelab", f"1.8:pasteboard-write-count:{p4b_pb_before}",
                "--codelab", f"3.0:open={rec_right}:{p4_rec_open_file}",
                "--codelab", f"4.0:refstate:{p4_rec_before}",
                "--codelab", f"4.8:refopen={rec_ref}:{p4_rec_open}",
                "--codelab", f"5.6:refstate:{p4_rec_state_open}",
                "--codelab", f"6.4:refclose:{p4_rec_close}",
                "--codelab", f"7.2:refstate:{p4_rec_state_close}",
                "--codelab", f"8.0:js=document.querySelector('#recovery button').click():{p4_rec_restore}",
                "--codelab", f"9.0:js=JSON.stringify(cl.text()):{p4_rec_after}",
                "--codelab", f"9.8:pasteboard-write-count:{p4b_pb_after}",
            ],
            [p4b_pb_before, p4_rec_open_file, p4_rec_before, p4_rec_state_open, p4_rec_state_close, p4_rec_after, p4b_pb_after],
            timeout_sec=30.0,
        )
        stop_state_dir_processes(str(state_rec))
        pb_runs.append(("Phase4b", read_text_safe(p4b_pb_before), read_text_safe(p4b_pb_after)))

        kv_rb = parse_kv(read_text_safe(p4_rec_before))
        js_rb = parse_js_field(kv_rb)
        kv_ro = parse_kv(read_text_safe(p4_rec_state_open))
        js_ro = parse_js_field(kv_ro)
        kv_rc = parse_kv(read_text_safe(p4_rec_state_close))
        js_rc = parse_js_field(kv_rc)
        rec_after_raw = read_text_safe(p4_rec_after).replace("js→ ", "", 1).strip()
        try:
            rec_after_obj = json.loads(rec_after_raw)
        except json.JSONDecodeError:
            rec_after_obj = {}

        rec.check("[防呆 2] 復原詢問中（pendingRecovery=true）開關對照全程不解除 edReadOnly",
                  ok4b
                  and kv_rb.get("pendingRecovery") == "true"
                  and js_rb.get("edReadOnly") is True
                  and kv_ro.get("refActive") == "true"
                  and js_ro.get("edReadOnly") is True
                  and kv_rc.get("refActive") == "false"
                  and js_rc.get("edReadOnly") is True,
                  f"before={js_rb.get('edReadOnly')}, open={js_ro.get('edReadOnly')}, close={js_rc.get('edReadOnly')}")
        rec.check("[防呆 2] 復原詢問中按「還原」後內容等於復原檔",
                  rec_after_obj.get("text") == rec_saved_text,
                  f"text={rec_after_obj.get('text')!r}")

    finally:
        for sd in (state1, state_empty, state_rec):
            stop_state_dir_processes(str(sd))
        prod_after = stat_sig(PROD_STATE_JSON)
        pb_after = pb.general_change_count()
        psg.check_prod_state_untouched(rec.check, marker, [state1, state_empty, state_rec])
        pb_ok, pb_detail = verify_pasteboard_write_count_runs(pb_runs)
        rec.check("[隔離] App 對 .general 剪貼簿寫入次數為 0（pasteboard-write-count）", pb_ok, pb_detail)
        print(
            f"INFO：[參考] 系統 .general 剪貼簿 changeCount（不計入通過／失敗）｜"
            f"systemChangeCountBefore={pb_before} systemChangeCountAfter={pb_after} "
            f"delta={pb_after - pb_before}",
            flush=True,
        )
        if os.environ.get("CODELAB_REF_KEEP") != "1":
            shutil.rmtree(base_dir, ignore_errors=True)

    print(f"摘要：C512 共 {rec.total} 項斷言，通過 {rec.total - rec.failed} 項，失敗 {rec.failed} 項", flush=True)
    return 1 if rec.failed else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
