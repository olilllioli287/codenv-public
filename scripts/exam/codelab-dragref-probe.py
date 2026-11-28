#!/usr/bin/env python3
"""C524 原生考卷探針：CodeLab ②c 檔案欄拖曳設範例。

對應規格（_task/規格.md 第 1、2、3 版：②c 拖曳設範例／查證回答 3／完成標準 C1~C4＋C1′）：
  - 純邏輯與靜態層：
      A. scripts/swift-test.sh --filter CodeLabDragRefTests（Executed N >= 18，0 failures，含執行期 CodeLabView 拖放型別、反白還原、主動結束回焦與被動收起不搶焦點、隱藏覆蓋層阻斷 drop、4 Mode 覆蓋層幾何）
      B. 靜態檢查 CodeLab.swift 完整 handleDragRefTestAction（寫入分支皆在 isDragRefWriteAction + Self.layoutBHookAllowed 守門之後、dragref-drop 走覆蓋層 performDragRefDropViaOverlay、dragref-dropoff 走 handleOutlineDragEnded），且未在 web 上呼叫 registerForDraggedTypes
      C. 靜態檢查 Resources/codelab/editor.html 不含 com.codenv.codelab.fileref
      D. 靜態檢查 CodeLabFileBar.swift 的 CodeLabDragRef.makePasteboardItem 僅寫入自訂型別（不寫 .fileURL／.string），且 evaluatePrepareForDrag／evaluatePerformDrag 皆具 !isHidden 守門
  - 原生 App 隔離層（/private/tmp/codenv-test/codelab-dragref-<MARKER>，--state-dir，--background -NSAppSleepDisabled YES，
    覆寫 CODENV_COMPACT_DIR 與 CODENV_POOL_USAGE_FILE，不改 HOME、不碰正式 state.json／defaults／.general 剪貼簿）：
      S1：拖曳開始前覆蓋層隱藏 → dragref-begin 後顯示（不與 fileBar 重疊且在 split 內）→ dragref-end 後隱藏、焦點回編輯器（firstResponderInWeb==true 且 edFocus==true）且 web hitTest 正常 → 覆蓋層未顯示時 dragref-drop 拒絕（dropAccepted==false）且狀態不變；同時斷言執行期 webRegisteredDraggedTypes／hostRegisteredDraggedTypes 不含自訂型別
      S2：放置區 drop 成功設為對照範例（dropAccepted==true／refActive／domActive／savedRefKey／lastRefKey／diffDecorations==diffDecorationCount>0）、編輯器文字／editorToken／dirty／altVersionId 不變、焦點回編輯器
      S3：同一檔放置被 A3 擋下（dropAccepted==false）、對照與 altVersionId／dirty／diffDecorationCount 不變、狀態列有說明
      S4：取消／resign／leave／swap(mode=2) showingRun／空資料夾 file==nil 後覆蓋層皆隱藏，且狀態（含 altVersionId／dirty／diffDecorationCount）與拖曳前逐項相同；其中主動取消（end）焦點回編輯器，被動收起（resign／leave）焦點不變、不搶焦點
      S5（必有，最重要）：落點偏出（dragref-dropoff，走真實 endedAt 共用函式）不動編輯器未存字、editorToken、isDirty／dirty、altVersionId、undo 堆疊與 appDefaults，且焦點回編輯器（firstResponderInWeb==true、edFocus==true）；另驗 drop 成功時未存字、editorToken、dirty、altVersionId、焦點回編輯器與 undo 堆疊亦正常
      反白還原：mouseDown（prepareSimulatedClick）選到 B 列（ref.cpp）→ begin → end／dropoff／drop 三種結束後，selectedFile／selectedRow 皆回到目前編輯檔（main.cpp）
      S6：拖曳進行中 web 區域 hitTest 不被覆蓋層吃掉；below(1)／swap(2)／popup(3)／noAI(4) 四種版面覆蓋層皆落在 split 內且不與 fileBar 重疊
  - 對照組：好樣本通過、各項壞樣本變異皆被驗證函式判 FAIL
  - 守門：prod_state_guard 隨機 UUID 標記＋假正式檔對照組、.general 剪貼簿 changeCount 未變、刪除所有 .test. suite
"""
from __future__ import annotations

import copy
import ctypes
import ctypes.util
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import time
import uuid
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from prod_state_guard import (
    TEMP_ROOT,
    check_prod_state_untouched,
    compute_test_suite_name,
    delete_suite_plist,
    new_marker,
)

PROD_APP_PATH = pathlib.Path.home() / "Applications" / "codenv.app"
STOP_TIMEOUT_SEC = 6.0

MAIN_CPP_ANCHOR = "MAIN_DRAGREF_ANCHOR"
MAIN_CPP_TEXT = (
    "#include <iostream>\n"
    "using namespace std;\n"
    f"// {MAIN_CPP_ANCHOR}\n"
    "int main() {\n"
    "    cout << \"hi\" << endl;\n"
    "    return 0;\n"
    "}\n"
)

REF_CPP_TEXT = (
    "#include <iostream>\n"
    "using namespace std;\n"
    "// REF_TEMPLATE_SOURCE\n"
    "int main() {\n"
    "    cout << \"hello reference world\" << endl;\n"
    "    return 42;\n"
    "}\n"
)

SLEEP_PY_TEXT = (
    "import time\n"
    "time.sleep(15)\n"
)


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


# ── ObjC / AppKit NSPasteboard 唯讀偵測（只讀 .general changeCount，絕不寫入） ──
class PasteboardObserver:
    def __init__(self) -> None:
        self._objc = ctypes.cdll.LoadLibrary(ctypes.util.find_library("objc") or "/usr/lib/libobjc.A.dylib")
        ctypes.cdll.LoadLibrary("/System/Library/Frameworks/AppKit.framework/AppKit")
        self._objc.objc_getClass.argtypes = [ctypes.c_char_p]
        self._objc.objc_getClass.restype = ctypes.c_void_p
        self._objc.sel_registerName.argtypes = [ctypes.c_char_p]
        self._objc.sel_registerName.restype = ctypes.c_void_p

    def _msg(self, restype: Any, argtypes: list[Any]):
        return ctypes.CFUNCTYPE(restype, ctypes.c_void_p, ctypes.c_void_p, *argtypes)(
            ("objc_msgSend", self._objc)
        )

    def general_change_count(self) -> int:
        cls = self._objc.objc_getClass(b"NSPasteboard")
        pb = self._msg(ctypes.c_void_p, [])(cls, self._objc.sel_registerName(b"generalPasteboard"))
        return int(self._msg(ctypes.c_long, [])(pb, self._objc.sel_registerName(b"changeCount")))


def find_pids_for_state_dir(state_dir: str) -> list[int]:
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


def write_codelab_state(state_dir: pathlib.Path, proj_dir: pathlib.Path, title: str = "拖曳設範例測試") -> str:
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
                "title": title,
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
    return conv_id


def prepare_project_files(proj_dir: pathlib.Path) -> None:
    proj_dir.mkdir(parents=True, exist_ok=True)
    (proj_dir / "ref.cpp").write_text(REF_CPP_TEXT, encoding="utf-8")
    (proj_dir / "main.cpp").write_text(MAIN_CPP_TEXT, encoding="utf-8")
    # CodeLab 預設開最新修改的檔：確保 main.cpp 比 ref.cpp 新
    ref_m = (proj_dir / "ref.cpp").stat().st_mtime
    os.utime(proj_dir / "main.cpp", (ref_m + 5, ref_m + 5))


def prepare_sleep_project_files(proj_dir: pathlib.Path) -> None:
    proj_dir.mkdir(parents=True, exist_ok=True)
    (proj_dir / "ref.cpp").write_text(REF_CPP_TEXT, encoding="utf-8")
    (proj_dir / "sleep_main.py").write_text(SLEEP_PY_TEXT, encoding="utf-8")
    ref_m = (proj_dir / "ref.cpp").stat().st_mtime
    os.utime(proj_dir / "sleep_main.py", (ref_m + 5, ref_m + 5))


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


def run_seq_app(
    exam_app: pathlib.Path,
    state_dir: pathlib.Path,
    seq_steps: list[str],
    out_file: pathlib.Path,
    *,
    delay_sec: str = "5.5",
    timeout_sec: float = 55.0,
    allow_raw_lines: bool = False,
    pb_runs: list[tuple[str, Any, Any]] | None = None,
) -> tuple[bool, list[dict[str, Any]], str]:
    binary = exam_app / "Contents" / "MacOS" / "Workbench"
    if not binary.is_file():
        if pb_runs is not None:
            pb_runs.append((out_file.stem, None, None))
        return False, [], f"找不到測試二進位：{binary}"

    if out_file.exists():
        out_file.unlink()

    compact_dir = state_dir / "compact"
    compact_dir.mkdir(parents=True, exist_ok=True)
    pool_usage = state_dir / "pool-usage.json"

    wrapped_steps = ["pasteboard-write-count", *seq_steps, "pasteboard-write-count"]

    env = os.environ.copy()
    env["CODENV_TEST_CODELAB_SEQ"] = "|".join(wrapped_steps)
    env["CODENV_COMPACT_DIR"] = str(compact_dir)
    env["CODENV_POOL_USAGE_FILE"] = str(pool_usage)

    cmd = [
        str(binary),
        "--state-dir",
        str(state_dir),
        "--background",
        "-NSAppSleepDisabled",
        "YES",
        "--usage-fake",
        "--codelab",
        f"{delay_sec}:seq:{out_file}",
    ]

    proc = subprocess.Popen(
        cmd,
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    deadline = time.monotonic() + timeout_sec + 2.0
    rows: list[dict[str, Any]] = []
    err = ""
    try:
        while time.monotonic() < deadline:
            if out_file.exists() and out_file.stat().st_size > 0:
                time.sleep(0.25)
                raw = out_file.read_text(encoding="utf-8", errors="replace").strip()
                lines = [ln for ln in raw.splitlines() if ln.strip()]
                if len(lines) >= len(wrapped_steps):
                    parsed_rows: list[dict[str, Any]] = []
                    err = ""
                    for ln in lines[: len(wrapped_steps)]:
                        try:
                            obj = json.loads(ln)
                        except json.JSONDecodeError as exc:
                            if allow_raw_lines:
                                parsed_rows.append({"_raw": ln})
                                continue
                            err = f"JSON 解析失敗：{exc}｜{ln[:160]}"
                            break
                        if not isinstance(obj, dict):
                            if allow_raw_lines:
                                parsed_rows.append({"_raw": ln})
                                continue
                            err = f"非 JSON object：{ln[:160]}"
                            break
                        parsed_rows.append(obj)
                    if not err and len(parsed_rows) == len(wrapped_steps):
                        if pb_runs is not None:
                            pb_runs.append((out_file.stem, parsed_rows[0], parsed_rows[-1]))
                        rows = parsed_rows[1:-1]
                        return True, rows, ""
            if proc.poll() is not None:
                break
            time.sleep(0.2)
        if not err:
            if out_file.exists():
                raw = out_file.read_text(encoding="utf-8", errors="replace")
                err = f"步驟數不足（預期 {len(wrapped_steps)}，實際 {len(raw.splitlines())}）：{raw[:240]}"
            else:
                stderr_text = ""
                if proc.poll() is not None and proc.stderr:
                    stderr_text = proc.stderr.read()[:240]
                err = f"逾時未產出 {out_file.name}（rc={proc.poll()}）{stderr_text}"
        if pb_runs is not None:
            pb_runs.append((out_file.stem, None, err))
        return False, rows, err
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2.0)
        stop_state_dir_processes(str(state_dir))


# ── 靜態檢查函式（實測與壞樣本對照組共用） ──

CUSTOM_DRAG_TYPE = "com.codenv.codelab.fileref"

DRAGREF_WRITE_ACTION_LITERALS = (
    "dragref-begin=",
    "dragref-drop=",
    "dragref-dropoff=",
    "dragref-end",
    "dragref-resign",
    "dragref-leave",
)

_SWIFT_METHOD_DECL_RE = re.compile(
    r"^(?P<indent>[ \t]*)(?:@(?:objc|discardableResult|MainActor)\s+)*"
    r"(?:(?:private|fileprivate|internal|public|open|override|static|class|final)\s+)*"
    r"func\s+"
)


def extract_swift_method(swift_src: str, header_pattern: str) -> str | None:
    lines = swift_src.splitlines(keepends=True)
    header_re = re.compile(
        r"^(?P<indent>[ \t]*)(?:@(?:objc|discardableResult|MainActor)\s+)*" + header_pattern
    )
    start_idx: int | None = None
    start_indent = 0
    for idx, line in enumerate(lines):
        m = header_re.match(line)
        if m:
            start_idx = idx
            start_indent = len(m.group("indent").expandtabs(4))
            break
    if start_idx is None:
        return None
    end_idx = len(lines)
    for idx in range(start_idx + 1, len(lines)):
        line = lines[idx]
        stripped = line.lstrip(" \t")
        if not stripped or stripped.startswith("//"):
            continue
        cur_indent = len(line[: len(line) - len(stripped)].expandtabs(4))
        if cur_indent <= start_indent and _SWIFT_METHOD_DECL_RE.match(line):
            end_idx = idx
            break
        if cur_indent < start_indent and stripped.startswith("}"):
            end_idx = idx
            break
    return "".join(lines[start_idx:end_idx])


def verify_dragref_hook_guard(swift_src: str) -> tuple[bool, str]:
    body = extract_swift_method(swift_src, r"private\s+func\s+handleDragRefTestAction\b")
    if not body:
        return False, "找不到 handleDragRefTestAction"
    guard_m = re.search(
        r"(?m)^[ \t]*if\s+(?:Self\.)?isDragRefWriteAction\s*\(\s*act\s*\)\s*&&\s*!\s*(?:Self\.)?layoutBHookAllowed\b[\s\S]*?return\s+true\b",
        body,
    )
    if not guard_m:
        return False, "缺少 isDragRefWriteAction(act) && !layoutBHookAllowed ... return true 守門"
    guard_end = guard_m.end()
    missing: list[str] = []
    before_guard: list[str] = []
    for lit in DRAGREF_WRITE_ACTION_LITERALS:
        matches = list(re.finditer(r'"' + re.escape(lit) + r'"', body))
        if not matches:
            missing.append(lit)
            continue
        if any(m.start() < guard_end for m in matches):
            before_guard.append(lit)
    if missing or before_guard:
        return False, f"missing={missing} beforeGuard={before_guard}"
    if "web.registerForDraggedTypes" in swift_src:
        return False, "禁止在 WKWebView (web) 上呼叫 registerForDraggedTypes"
    if "dragRefController.handleDrop(" in body:
        return False, "dragref-drop 不可直接呼叫 dragRefController.handleDrop 繞過覆蓋層守門"
    if "performDragRefDropViaOverlay(" not in body:
        return False, "dragref-drop 必須透過 performDragRefDropViaOverlay 走覆蓋層守門"
    if "handleOutlineDragEnded(" not in body:
        return False, "dragref-dropoff 必須呼叫與 outlineView endedAt 共用的 handleOutlineDragEnded"
    return True, f"len={len(body)} guardEnd={guard_end} actions={len(DRAGREF_WRITE_ACTION_LITERALS)}"


def verify_dragref_overlay_drop_hook(swift_src: str) -> tuple[bool, str]:
    body = extract_swift_method(swift_src, r"private\s+func\s+performDragRefDropViaOverlay\b")
    if not body:
        return False, "找不到 performDragRefDropViaOverlay"
    required = ("NSPasteboard(", "makePasteboardItem", "releaseGlobally", "evaluatePrepareForDrag", "evaluatePerformDrag")
    missing = [tok for tok in required if tok not in body]
    if missing:
        return False, f"performDragRefDropViaOverlay 缺少：{missing}"
    return True, "performDragRefDropViaOverlay 使用獨立命名 NSPasteboard 並呼叫 evaluatePrepareForDrag + evaluatePerformDrag"


def verify_overlay_perform_drag_guard(filebar_src: str) -> tuple[bool, str]:
    prep_body = extract_swift_method(filebar_src, r"func\s+evaluatePrepareForDrag\b")
    perf_body = extract_swift_method(filebar_src, r"func\s+evaluatePerformDrag\b")
    if not prep_body or not perf_body:
        return False, f"找不到 evaluatePrepareForDrag/evaluatePerformDrag (prep={bool(prep_body)} perf={bool(perf_body)})"
    if "!isHidden" not in prep_body:
        return False, "evaluatePrepareForDrag 缺少 !isHidden 守門"
    hidden_idx = perf_body.find("!isHidden")
    drop_idx = perf_body.find("onDropRelativePath")
    if hidden_idx < 0 or drop_idx < 0 or hidden_idx > drop_idx:
        return False, f"evaluatePerformDrag 缺少位於 onDropRelativePath 之前的 !isHidden 守門 (hidden={hidden_idx}, drop={drop_idx})"
    return True, "evaluatePrepareForDrag 與 evaluatePerformDrag 皆具 !isHidden 守門"


def verify_pasteboard_source_isolation(filebar_src: str) -> tuple[bool, str]:
    body = extract_swift_method(filebar_src, r"static\s+func\s+makePasteboardItem\b")
    if not body:
        return False, "找不到 CodeLabDragRef.makePasteboardItem"
    has_custom = "pasteboardType" in body
    bad_tokens = [tok for tok in (".fileURL", ".string", "public.file-url", "public.utf8-plain-text") if tok in body]
    if not has_custom or bad_tokens:
        return False, f"hasCustom={has_custom} forbidden={bad_tokens}"
    return True, "makePasteboardItem 僅寫入自訂 pasteboardType"


def verify_editor_html_untouched(html_src: str) -> tuple[bool, str]:
    if CUSTOM_DRAG_TYPE in html_src:
        return False, "editor.html 不得包含 com.codenv.codelab.fileref"
    return True, "editor.html 未加入拖曳設範例型別"


# ── 純驗證函式（實測與壞樣本對照組共用） ──

EDITOR_STATE_KEYS = (
    "editorToken",
    "editorText",
    "isDirty",
    "dirty",
    "altVersionId",
)

FULL_STATE_KEYS = EDITOR_STATE_KEYS + (
    "refActive",
    "refFile",
    "savedRefKey",
    "lastRefKey",
    "diffDecorations",
    "diffDecorationCount",
)


def _path_ends_with(val: Any, suffix: str) -> bool:
    return isinstance(val, str) and val.endswith(suffix)


def _is_real_int(val: Any) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


def _snapshot_fields_equal(
    a: dict[str, Any],
    b: dict[str, Any],
    *,
    keys: tuple[str, ...] = FULL_STATE_KEYS,
) -> tuple[bool, str]:
    diffs: list[str] = []
    for k in keys:
        va, vb = a.get(k), b.get(k)
        if k == "altVersionId":
            if not _is_real_int(va) or not _is_real_int(vb):
                diffs.append(f"altVersionId 非整數: {va!r} vs {vb!r}")
                continue
        if va != vb:
            diffs.append(f"{k}: {va!r} != {vb!r}")
    return len(diffs) == 0, "; ".join(diffs)


def _runtime_dragged_types_clean(row: dict[str, Any]) -> tuple[bool, str]:
    web_types = row.get("webRegisteredDraggedTypes")
    host_types = row.get("hostRegisteredDraggedTypes")
    ov_types = row.get("overlayRegisteredDraggedTypes")
    if not isinstance(web_types, list) or not all(isinstance(x, str) for x in web_types):
        return False, f"webRegisteredDraggedTypes 異常: {web_types!r}"
    if not isinstance(host_types, list) or not all(isinstance(x, str) for x in host_types):
        return False, f"hostRegisteredDraggedTypes 異常: {host_types!r}"
    if CUSTOM_DRAG_TYPE in web_types:
        return False, f"webRegisteredDraggedTypes 含禁止型別 {CUSTOM_DRAG_TYPE}"
    if CUSTOM_DRAG_TYPE in host_types:
        return False, f"hostRegisteredDraggedTypes 含禁止型別 {CUSTOM_DRAG_TYPE}"
    if ov_types is not None and ov_types != [CUSTOM_DRAG_TYPE]:
        return False, f"overlayRegisteredDraggedTypes 異常: {ov_types!r}"
    return True, f"webCount={len(web_types)} hostCount={len(host_types)}"


def verify_s1_overlay_lifecycle_and_hittest(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S1：seq = [reftogglefocusweb, dragref-state, dragref-begin=ref.cpp, dragref-end, dragref-drop=ref.cpp]"""
    if len(rows) != 5:
        return [("S1 步驟數等於 5", False, f"len={len(rows)}")]
    _, before, during, after, drop_hidden = rows
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S1-1 拖曳開始前覆蓋層隱藏、不在拖曳中、不吃覆蓋層與 web 中心點擊",
        bool(
            before.get("overlayHidden") is True
            and before.get("overlayVisible") is False
            and before.get("dragInProgress") is False
            and before.get("overlayCenterHitIsOverlay") is False
            and before.get("webCenterHitIsOverlay") is False
            and before.get("webCenterHitIsWeb") is True
        ),
        f"hidden={before.get('overlayHidden')} ovHit={before.get('overlayCenterHitClass')} webHit={before.get('webCenterHitClass')}",
    ))

    checks.append((
        "S1-2 dragref-begin 後覆蓋層顯示、不與 fileBar 重疊、落在 split 內、中心點命中覆蓋層",
        bool(
            during.get("overlayHidden") is False
            and during.get("overlayVisible") is True
            and during.get("dragInProgress") is True
            and during.get("overlayOverlapsFileBar") is False
            and during.get("overlayWithinSplit") is True
            and during.get("overlayCenterHitIsOverlay") is True
        ),
        f"visible={during.get('overlayVisible')} overlap={during.get('overlayOverlapsFileBar')} inSplit={during.get('overlayWithinSplit')} ovHit={during.get('overlayCenterHitClass')}",
    ))

    checks.append((
        "S1-3 dragref-end 後覆蓋層隱藏、焦點回編輯器（firstResponderInWeb=true、edFocus=true），覆蓋層中心與 web 中心 hitTest 皆回到 web（不吃滑鼠）",
        bool(
            during.get("firstResponderInWeb") is False
            and during.get("firstResponderKind") == "files"
            and after.get("overlayHidden") is True
            and after.get("overlayVisible") is False
            and after.get("dragInProgress") is False
            and after.get("overlayCenterHitIsOverlay") is False
            and after.get("overlayCenterHitIsWeb") is True
            and after.get("webCenterHitIsOverlay") is False
            and after.get("webCenterHitIsWeb") is True
            and after.get("firstResponderInWeb") is True
            and after.get("firstResponderKind") == "editor"
            and after.get("edFocus") is True
        ),
        f"hidden={after.get('overlayHidden')} ovHit={after.get('overlayCenterHitClass')} webHit={after.get('webCenterHitClass')} inWeb={during.get('firstResponderInWeb')}->{after.get('firstResponderInWeb')} frKind={during.get('firstResponderKind')}->{after.get('firstResponderKind')} edFocus={after.get('edFocus')}",
    ))

    drop_before = drop_hidden.get("before") if isinstance(drop_hidden.get("before"), dict) else {}
    same_after_drop, diff_after_drop = _snapshot_fields_equal(after, drop_hidden)
    same_before_drop, diff_before_drop = _snapshot_fields_equal(drop_before, drop_hidden)
    checks.append((
        "S1-4 覆蓋層未顯示時 dragref-drop 被 evaluatePerformDrag 守門拒絕（dropAccepted=false），不設範例且全部狀態不變",
        bool(
            drop_hidden.get("dropAccepted") is False
            and drop_hidden.get("dropPrepared") is False
            and drop_hidden.get("dropped") is False
            and drop_hidden.get("overlayHidden") is True
            and drop_hidden.get("refActive") is False
            and drop_hidden.get("domActive") is False
            and drop_hidden.get("refFile") is None
            and drop_hidden.get("savedRefKey") is None
            and drop_hidden.get("lastRefKey") is None
            and drop_hidden.get("diffDecorations") == 0
            and drop_hidden.get("diffDecorationCount") == 0
            and same_after_drop
            and same_before_drop
            and drop_hidden.get("selectedFile") == before.get("selectedFile")
            and drop_hidden.get("selectedRow") == before.get("selectedRow")
        ),
        f"dropAccepted={drop_hidden.get('dropAccepted')} refActive={drop_hidden.get('refActive')} diff={diff_after_drop or diff_before_drop or 'none'}",
    ))

    rt_details: list[str] = []
    rt_ok = True
    for tag, snap in (("before", before), ("during", during), ("after", after)):
        ok_t, det_t = _runtime_dragged_types_clean(snap)
        if not ok_t:
            rt_ok = False
        rt_details.append(f"{tag}:{det_t}")
    checks.append((
        "S1-5 執行期快照 webRegisteredDraggedTypes 與 hostRegisteredDraggedTypes 皆不含自訂拖曳型別",
        rt_ok,
        "; ".join(rt_details),
    ))
    return checks


def verify_s2_drop_sets_ref(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S2：seq = [reftogglefocusweb, dragref-begin=ref.cpp, dragref-drop=ref.cpp]"""
    if len(rows) != 3:
        return [("S2 步驟數等於 3", False, f"len={len(rows)}")]
    _, during, dropped = rows
    before = dropped.get("before") if isinstance(dropped.get("before"), dict) else {}
    ed_same, ed_diff = _snapshot_fields_equal(before, dropped, keys=EDITOR_STATE_KEYS)
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S2-1 放置前覆蓋層已顯示且尚未開啟對照",
        bool(
            during.get("overlayVisible") is True
            and before.get("refActive") is False
            and isinstance(before.get("editorText"), str)
            and MAIN_CPP_ANCHOR in before["editorText"]
        ),
        f"duringVis={during.get('overlayVisible')} beforeRef={before.get('refActive')}",
    ))

    diff_count = dropped.get("diffDecorations")
    diff_count_alias = dropped.get("diffDecorationCount")
    checks.append((
        "S2-2 放開於放置區：dropAccepted=true、對照設好（refActive／domActive／refFile／appDefaults／diffDecorations==diffDecorationCount>0）、覆蓋層隱藏",
        bool(
            dropped.get("dropped") is True
            and dropped.get("dropAccepted") is True
            and dropped.get("dropPrepared") is True
            and dropped.get("overlayHidden") is True
            and dropped.get("overlayVisible") is False
            and dropped.get("dragInProgress") is False
            and dropped.get("refActive") is True
            and dropped.get("domActive") is True
            and _path_ends_with(dropped.get("refFile"), "/ref.cpp")
            and _path_ends_with(dropped.get("savedRefKey"), "/ref.cpp")
            and _path_ends_with(dropped.get("lastRefKey"), "/ref.cpp")
            and _is_real_int(diff_count) and diff_count > 0
            and _is_real_int(diff_count_alias) and diff_count_alias == diff_count
            and dropped.get("refText") == REF_CPP_TEXT
        ),
        f"dropAccepted={dropped.get('dropAccepted')} refActive={dropped.get('refActive')} diff={diff_count}/{diff_count_alias} refFile={dropped.get('refFile')}",
    ))

    checks.append((
        "S2-3 放開成功後編輯器文字、editorToken、dirty 與 altVersionId 完全不變，且焦點回到編輯器",
        bool(
            isinstance(dropped.get("editorToken"), str)
            and len(dropped["editorToken"]) > 0
            and ed_same
            and MAIN_CPP_ANCHOR in str(dropped.get("editorText") or "")
            and during.get("firstResponderInWeb") is False
            and during.get("firstResponderKind") == "files"
            and dropped.get("firstResponderInWeb") is True
            and dropped.get("firstResponderKind") == "editor"
            and dropped.get("edFocus") is True
        ),
        f"edDiff={ed_diff or 'none'} inWeb={during.get('firstResponderInWeb')}->{dropped.get('firstResponderInWeb')} frKind={during.get('firstResponderKind')}->{dropped.get('firstResponderKind')} edFocus={dropped.get('edFocus')}",
    ))
    return checks


def verify_s3_a3_same_file_guard(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S3：seq = [reftogglefocusweb, dragref-begin=main.cpp, dragref-drop=main.cpp]"""
    if len(rows) != 3:
        return [("S3 步驟數等於 3", False, f"len={len(rows)}")]
    _, _, dropped = rows
    before = dropped.get("before") if isinstance(dropped.get("before"), dict) else {}
    same_fields, diff_msg = _snapshot_fields_equal(before, dropped)
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S3-1 拖曳目前編輯檔（main.cpp）到放置區：被 A3 防呆擋下（dropAccepted=false）、對照不開、覆蓋層隱藏、狀態列有說明",
        bool(
            dropped.get("dropped") is False
            and dropped.get("dropAccepted") is False
            and dropped.get("overlayHidden") is True
            and dropped.get("refActive") is False
            and dropped.get("domActive") is False
            and dropped.get("refFile") is None
            and dropped.get("savedRefKey") is None
            and dropped.get("diffDecorations") == 0
            and dropped.get("diffDecorationCount") == 0
            and isinstance(dropped.get("status"), str)
            and "不能拿目前正在編輯的檔案當對照範本" in dropped["status"]
        ),
        f"dropAccepted={dropped.get('dropAccepted')} refActive={dropped.get('refActive')} status={dropped.get('status')}",
    ))

    checks.append((
        "S3-2 A3 擋下前後編輯器文字、editorToken、dirty、altVersionId 與對照狀態逐項完全相同",
        bool(same_fields and MAIN_CPP_ANCHOR in str(dropped.get("editorText") or "")),
        diff_msg or "全部欄位一致",
    ))
    return checks


def verify_s4_hide_paths(
    s4a_rows: list[dict[str, Any]],
    s4b_rows: list[dict[str, Any]],
    s4c_rows: list[dict[str, Any]],
) -> list[tuple[str, bool, str]]:
    """S4：
    s4a = [reftogglefocusweb, dragref-state, dragref-begin=ref.cpp, dragref-end,
           dragref-begin=ref.cpp, dragref-resign, dragref-begin=ref.cpp, dragref-leave]
    s4b = [mode=2, dragref-begin=ref.cpp, runstart, dragref-state, dragref-begin=ref.cpp, dragref-drop=ref.cpp, stop]
    s4c = [dragref-state, dragref-begin=ref.cpp, dragref-drop=ref.cpp]
    """
    checks: list[tuple[str, bool, str]] = []
    if len(s4a_rows) != 8:
        checks.append(("S4a 步驟數等於 8", False, f"len={len(s4a_rows)}"))
    else:
        base = s4a_rows[1]
        for label, b_idx, e_idx, expect_focus_editor in (
            ("S4a-1 取消（dragref-end）", 2, 3, True),
            ("S4a-2 ⌘Tab 失焦（dragref-resign）", 4, 5, False),
            ("S4a-3 離開視窗（dragref-leave）", 6, 7, False),
        ):
            beg, end = s4a_rows[b_idx], s4a_rows[e_idx]
            same, diff_msg = _snapshot_fields_equal(base, end)
            if expect_focus_editor:
                focus_ok = (
                    beg.get("firstResponderInWeb") is False
                    and beg.get("firstResponderKind") == "files"
                    and end.get("firstResponderInWeb") is True
                    and end.get("firstResponderKind") == "editor"
                    and end.get("edFocus") is True
                )
                focus_desc = "焦點回編輯器"
            else:
                focus_ok = (
                    beg.get("firstResponderInWeb") is False
                    and beg.get("firstResponderKind") == "files"
                    and end.get("firstResponderInWeb") == beg.get("firstResponderInWeb")
                    and end.get("firstResponderKind") == beg.get("firstResponderKind")
                )
                focus_desc = "焦點不變（不搶焦點）"
            checks.append((
                f"{label} 後覆蓋層隱藏、反白還原、{focus_desc}且全部狀態（含 altVersionId／dirty）與拖曳前逐項相同",
                bool(
                    beg.get("overlayVisible") is True
                    and end.get("overlayHidden") is True
                    and end.get("overlayVisible") is False
                    and end.get("dragInProgress") is False
                    and end.get("selectedFile") == base.get("selectedFile")
                    and end.get("selectedRow") == base.get("selectedRow")
                    and focus_ok
                    and same
                    and MAIN_CPP_ANCHOR in str(end.get("editorText") or "")
                ),
                f"begVis={beg.get('overlayVisible')} endHid={end.get('overlayHidden')} sel={end.get('selectedFile')} inWeb={beg.get('firstResponderInWeb')}->{end.get('firstResponderInWeb')} frKind={beg.get('firstResponderKind')}->{end.get('firstResponderKind')} edFocus={end.get('edFocus')} diff={diff_msg or 'none'}",
            ))

    if len(s4b_rows) != 7:
        checks.append(("S4b 步驟數等於 7", False, f"len={len(s4b_rows)}"))
    else:
        beg_before_run = s4b_rows[1]
        state_running = s4b_rows[3]
        beg_running = s4b_rows[4]
        drop_running = s4b_rows[5]
        checks.append((
            "S4b swap (mode=2) + runstart 顯示執行畫面（showingRun）自動隱藏覆蓋層，且期間 begin 不亮、drop 被拒（dropAccepted=false）",
            bool(
                beg_before_run.get("mode") == 2
                and beg_before_run.get("overlayVisible") is True
                and state_running.get("mode") == 2
                and state_running.get("showingRun") is True
                and state_running.get("overlayHidden") is True
                and beg_running.get("showingRun") is True
                and beg_running.get("overlayHidden") is True
                and beg_running.get("dragInProgress") is False
                and drop_running.get("dropped") is False
                and drop_running.get("dropAccepted") is False
                and drop_running.get("refActive") is False
                and drop_running.get("diffDecorationCount") == 0
                and drop_running.get("overlayHidden") is True
            ),
            f"preRunVis={beg_before_run.get('overlayVisible')} runHid={state_running.get('overlayHidden')} begRunHid={beg_running.get('overlayHidden')} dropAcc={drop_running.get('dropAccepted')}",
        ))

    if len(s4c_rows) != 3:
        checks.append(("S4c 步驟數等於 3", False, f"len={len(s4c_rows)}"))
    else:
        st_nil, beg_nil, drop_nil = s4c_rows
        checks.append((
            "S4c 空資料夾（file==nil）時 begin 不顯示覆蓋層、drop 被拒（dropAccepted=false）且對照維持關閉",
            bool(
                st_nil.get("file") is None
                and st_nil.get("overlayHidden") is True
                and beg_nil.get("file") is None
                and beg_nil.get("overlayHidden") is True
                and beg_nil.get("dragInProgress") is False
                and drop_nil.get("dropped") is False
                and drop_nil.get("dropAccepted") is False
                and drop_nil.get("refActive") is False
                and drop_nil.get("diffDecorationCount") == 0
                and drop_nil.get("overlayHidden") is True
            ),
            f"file={st_nil.get('file')} begHid={beg_nil.get('overlayHidden')} dropAcc={drop_nil.get('dropAccepted')}",
        ))
    return checks


def verify_s5_dropoff_and_drop_preserve_editor(
    s5a_rows: list[dict[str, Any]],
    s5b_rows: list[dict[str, Any]],
) -> list[tuple[str, bool, str]]:
    """S5（最重要）：
    s5a = [reftogglefocusweb, typetext=// DRAGREF_UNSAVED_S5A, dragref-state, dragref-begin=ref.cpp, dragref-dropoff=ref.cpp, undo, dragref-state]
    s5b = [reftogglefocusweb, typetext=// DRAGREF_UNSAVED_S5B, dragref-state, dragref-begin=ref.cpp, dragref-drop=ref.cpp, undo, dragref-state]
    """
    checks: list[tuple[str, bool, str]] = []
    if len(s5a_rows) != 7:
        checks.append(("S5a 步驟數等於 7", False, f"len={len(s5a_rows)}"))
    else:
        base = s5a_rows[2]
        during = s5a_rows[3]
        dropoff = s5a_rows[4]
        after_undo = s5a_rows[6]
        same, diff_msg = _snapshot_fields_equal(base, dropoff)
        checks.append((
            "S5a-1 前置確認：已打入未存字 DRAGREF_UNSAVED_S5A 且 isDirty/dirty=true、altVersionId 為整數、覆蓋層拖曳開始有顯示",
            bool(
                isinstance(base.get("editorText"), str)
                and "DRAGREF_UNSAVED_S5A" in base["editorText"]
                and MAIN_CPP_ANCHOR in base["editorText"]
                and base.get("isDirty") is True
                and base.get("dirty") is True
                and _is_real_int(base.get("altVersionId"))
                and base.get("diffDecorationCount") == 0
                and base.get("refActive") is False
                and base.get("savedRefKey") is None
                and base.get("lastRefKey") is None
                and during.get("overlayVisible") is True
            ),
            f"hasUnsaved={'DRAGREF_UNSAVED_S5A' in str(base.get('editorText'))} dirty={base.get('dirty')} altV={base.get('altVersionId')} duringVis={during.get('overlayVisible')}",
        ))
        checks.append((
            "S5a-2 落點偏出（dragref-dropoff）：覆蓋層隱藏、焦點回編輯器（firstResponderInWeb=true、edFocus=true），未存字／editorToken／isDirty／dirty／altVersionId／diffDecorationCount／對照／appDefaults 逐項完全不變",
            bool(
                dropoff.get("dropped") is False
                and dropoff.get("dropAccepted") is False
                and dropoff.get("overlayHidden") is True
                and dropoff.get("dragInProgress") is False
                and during.get("firstResponderInWeb") is False
                and during.get("firstResponderKind") == "files"
                and dropoff.get("firstResponderInWeb") is True
                and dropoff.get("firstResponderKind") == "editor"
                and dropoff.get("edFocus") is True
                and same
                and "DRAGREF_UNSAVED_S5A" in str(dropoff.get("editorText") or "")
                and MAIN_CPP_ANCHOR in str(dropoff.get("editorText") or "")
                and dropoff.get("isDirty") is True
                and dropoff.get("dirty") is True
                and dropoff.get("refActive") is False
                and dropoff.get("refFile") is None
                and dropoff.get("savedRefKey") is None
                and dropoff.get("lastRefKey") is None
                and dropoff.get("diffDecorationCount") == 0
            ),
            diff_msg or f"落點偏出前後逐項一致 (altVersionId={dropoff.get('altVersionId')} inWeb={during.get('firstResponderInWeb')}->{dropoff.get('firstResponderInWeb')} edFocus={dropoff.get('edFocus')})",
        ))
        checks.append((
            "S5a-3 落點偏出後按 undo 仍能撤銷剛打的 DRAGREF_UNSAVED_S5A（altVersionId 隨 undo 變動、原碼還在、editorToken 不變）",
            bool(
                after_undo.get("editorToken") == base.get("editorToken")
                and _is_real_int(after_undo.get("altVersionId"))
                and after_undo.get("altVersionId") != base.get("altVersionId")
                and isinstance(after_undo.get("editorText"), str)
                and "DRAGREF_UNSAVED_S5A" not in after_undo["editorText"]
                and MAIN_CPP_ANCHOR in after_undo["editorText"]
                and after_undo.get("refActive") is False
            ),
            f"tokenSame={after_undo.get('editorToken') == base.get('editorToken')} altV={base.get('altVersionId')}->{after_undo.get('altVersionId')} undone={'DRAGREF_UNSAVED_S5A' not in str(after_undo.get('editorText'))}",
        ))

    if len(s5b_rows) != 7:
        checks.append(("S5b 步驟數等於 7", False, f"len={len(s5b_rows)}"))
    else:
        base = s5b_rows[2]
        during = s5b_rows[3]
        dropped = s5b_rows[4]
        after_undo = s5b_rows[6]
        ed_same, ed_diff = _snapshot_fields_equal(base, dropped, keys=EDITOR_STATE_KEYS)
        diff_c = dropped.get("diffDecorations")
        diff_c_alias = dropped.get("diffDecorationCount")
        checks.append((
            "S5b-1 放開設範例成功時：dropAccepted=true、對照已開且 diffDecorations==diffDecorationCount>0、焦點回編輯器（firstResponderInWeb=true、edFocus=true），同時未存字／editorToken／isDirty／dirty／altVersionId 完全不變",
            bool(
                "DRAGREF_UNSAVED_S5B" in str(base.get("editorText") or "")
                and dropped.get("dropped") is True
                and dropped.get("dropAccepted") is True
                and dropped.get("overlayHidden") is True
                and during.get("firstResponderInWeb") is False
                and during.get("firstResponderKind") == "files"
                and dropped.get("firstResponderInWeb") is True
                and dropped.get("firstResponderKind") == "editor"
                and dropped.get("edFocus") is True
                and dropped.get("refActive") is True
                and dropped.get("domActive") is True
                and _is_real_int(diff_c) and diff_c > 0
                and _is_real_int(diff_c_alias) and diff_c_alias == diff_c
                and ed_same
                and "DRAGREF_UNSAVED_S5B" in str(dropped.get("editorText") or "")
                and MAIN_CPP_ANCHOR in str(dropped.get("editorText") or "")
                and dropped.get("isDirty") is True
                and dropped.get("dirty") is True
            ),
            f"dropAccepted={dropped.get('dropAccepted')} diff={diff_c}/{diff_c_alias} inWeb={during.get('firstResponderInWeb')}->{dropped.get('firstResponderInWeb')} edFocus={dropped.get('edFocus')} edDiff={ed_diff or 'none'} altV={dropped.get('altVersionId')}",
        ))
        checks.append((
            "S5b-2 設範例成功後 undo 仍能撤銷 DRAGREF_UNSAVED_S5B（altVersionId 隨 undo 變動、undo 堆疊未受影響、editorToken 不變）",
            bool(
                after_undo.get("editorToken") == base.get("editorToken")
                and _is_real_int(after_undo.get("altVersionId"))
                and after_undo.get("altVersionId") != base.get("altVersionId")
                and isinstance(after_undo.get("editorText"), str)
                and "DRAGREF_UNSAVED_S5B" not in after_undo["editorText"]
                and MAIN_CPP_ANCHOR in after_undo["editorText"]
                and after_undo.get("refActive") is True
            ),
            f"tokenSame={after_undo.get('editorToken') == base.get('editorToken')} altV={base.get('altVersionId')}->{after_undo.get('altVersionId')} undone={'DRAGREF_UNSAVED_S5B' not in str(after_undo.get('editorText'))}",
        ))
    return checks


def verify_selection_restore_all_end_paths(
    s1_rows: list[dict[str, Any]],
    s5a_rows: list[dict[str, Any]],
    s5b_rows: list[dict[str, Any]],
) -> list[tuple[str, bool, str]]:
    """檔案欄反白還原：模擬 mouseDown (prepareSimulatedClick) 選到 B 列 (ref.cpp) 後，
    經 end (S1)、dropoff (S5a)、drop (S5b) 三種結束，selectedFile 與 selectedRow 皆回到目前編輯檔 (main.cpp)。"""
    if len(s1_rows) < 4 or len(s5a_rows) < 5 or len(s5b_rows) < 5:
        return [("檔案欄拖曳結束反白還原：前置快照列數完整", False, f"lens={len(s1_rows)}/{len(s5a_rows)}/{len(s5b_rows)}")]
    triples = (
        ("end", s1_rows[1], s1_rows[2], s1_rows[3]),
        ("dropoff", s5a_rows[2], s5a_rows[3], s5a_rows[4]),
        ("drop", s5b_rows[2], s5b_rows[3], s5b_rows[4]),
    )
    problems: list[str] = []
    details: list[str] = []
    for kind, pre, during, post in triples:
        pre_f, pre_r = pre.get("selectedFile"), pre.get("selectedRow")
        dur_f, dur_r = during.get("selectedFile"), during.get("selectedRow")
        post_f, post_r = post.get("selectedFile"), post.get("selectedRow")
        ok_one = (
            pre_f == "main.cpp"
            and _is_real_int(pre_r) and pre_r >= 0
            and dur_f == "ref.cpp"
            and _is_real_int(dur_r) and dur_r >= 0 and dur_r != pre_r
            and post_f == "main.cpp"
            and post_r == pre_r
        )
        details.append(f"{kind}:{pre_f}({pre_r})->{dur_f}({dur_r})->{post_f}({post_r})")
        if not ok_one:
            problems.append(f"{kind} 反白未還原({pre_f}/{pre_r} -> {dur_f}/{dur_r} -> {post_f}/{post_r})")
    return [(
        "檔案欄拖曳結束反白還原：mouseDown 選到 ref.cpp 後，end／dropoff／drop 三種結束皆回到 main.cpp（selectedFile 與 selectedRow）",
        len(problems) == 0,
        "; ".join(problems) if problems else "; ".join(details),
    )]


def verify_s6_hittest_and_modes(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S6：seq = [mode=1, begin, end, mode=2, begin, end, mode=3, begin, end, mode=4, begin, end]"""
    if len(rows) != 12:
        return [("S6 步驟數等於 12", False, f"len={len(rows)}")]
    checks: list[tuple[str, bool, str]] = []

    for label, mode_num, beg_i, end_i, check_web_center_during in (
        ("S6-1 below (mode=1)", 1, 1, 2, True),
        ("S6-2 swap (mode=2)", 2, 4, 5, True),
        ("S6-3 popup (mode=3)", 3, 7, 8, True),
        ("S6-4 noAI (mode=4)", 4, 10, 11, False),
    ):
        beg, end = rows[beg_i], rows[end_i]
        during_ok = (
            beg.get("mode") == mode_num
            and beg.get("overlayVisible") is True
            and beg.get("overlayOverlapsFileBar") is False
            and beg.get("overlayWithinSplit") is True
            and beg.get("overlayCenterHitIsOverlay") is True
        )
        if mode_num == 2:
            during_ok = during_ok and beg.get("showingRun") is False
        if check_web_center_during:
            during_ok = (
                during_ok
                and beg.get("webCenterHitIsOverlay") is False
                and beg.get("webCenterHitIsWeb") is True
            )
        end_ok = (
            end.get("overlayHidden") is True
            and end.get("overlayCenterHitIsOverlay") is False
            and end.get("webCenterHitIsOverlay") is False
            and end.get("webCenterHitIsWeb") is True
        )
        checks.append((
            f"{label} 拖曳中覆蓋層不蓋 fileBar、不超 split、不吃 web 區點擊；結束後隱藏恢復",
            bool(during_ok and end_ok),
            f"mode={beg.get('mode')} inSplit={beg.get('overlayWithinSplit')} overlap={beg.get('overlayOverlapsFileBar')} webHitDuring={beg.get('webCenterHitClass')} endHid={end.get('overlayHidden')}",
        ))
    return checks


# ── 對照組（好樣本＋壞樣本變異） ──

def run_control_group(rec: Recorder) -> None:
    def base_row(**kw: Any) -> dict[str, Any]:
        r: dict[str, Any] = {
            "overlayHidden": True,
            "overlayVisible": False,
            "dragInProgress": False,
            "dragSourceRelativePath": None,
            "overlayFrame": {"x": 185.0, "y": 0.0, "w": 240.0, "h": 500.0},
            "fileBarFrame": {"x": 0.0, "y": 0.0, "w": 180.0, "h": 500.0},
            "splitFrame": {"x": 185.0, "y": 0.0, "w": 600.0, "h": 500.0},
            "overlayOverlapsFileBar": False,
            "overlayWithinSplit": True,
            "overlayCenterHitClass": "WKWebView",
            "overlayCenterHitIsOverlay": False,
            "overlayCenterHitIsWeb": True,
            "webCenterHitClass": "WKWebView",
            "webCenterHitIsOverlay": False,
            "webCenterHitIsWeb": True,
            "file": "/tmp/p/main.cpp",
            "currentRelativePath": "main.cpp",
            "selectedFile": "main.cpp",
            "selectedRow": 0,
            "showingRun": False,
            "mode": 1,
            "editorToken": "tok-drag-1",
            "editorText": MAIN_CPP_TEXT,
            "isDirty": False,
            "dirty": False,
            "altVersionId": 1,
            "refActive": False,
            "domActive": False,
            "refFile": None,
            "refFromClipboard": False,
            "savedRefKey": None,
            "lastRefKey": None,
            "refText": "",
            "diffDecorations": 0,
            "diffDecorationCount": 0,
            "status": "main.cpp",
            "firstResponderInWeb": True,
            "firstResponderKind": "editor",
            "edFocus": True,
            "webRegisteredDraggedTypes": ["public.file-url", "public.utf8-plain-text"],
            "hostRegisteredDraggedTypes": [],
            "overlayRegisteredDraggedTypes": [CUSTOM_DRAG_TYPE],
        }
        r.update(kw)
        return r

    vis_kw: dict[str, Any] = {
        "overlayHidden": False,
        "overlayVisible": True,
        "dragInProgress": True,
        "dragSourceRelativePath": "ref.cpp",
        "selectedFile": "ref.cpp",
        "selectedRow": 1,
        "firstResponderInWeb": False,
        "firstResponderKind": "files",
        "edFocus": False,
        "overlayCenterHitClass": "CodeLabDragRefOverlayView",
        "overlayCenterHitIsOverlay": True,
        "overlayCenterHitIsWeb": False,
    }

    good_s1 = [
        base_row(),
        base_row(),
        base_row(**vis_kw),
        base_row(),
        base_row(dropped=False, dropAccepted=False, dropPrepared=False, before=base_row()),
    ]
    good_s2 = [
        base_row(),
        base_row(**vis_kw),
        base_row(
            dropped=True,
            dropAccepted=True,
            dropPrepared=True,
            refActive=True,
            domActive=True,
            refFile="/tmp/p/ref.cpp",
            savedRefKey="/tmp/p/ref.cpp",
            lastRefKey="/tmp/p/ref.cpp",
            refText=REF_CPP_TEXT,
            diffDecorations=3,
            diffDecorationCount=3,
            before=base_row(**vis_kw),
        ),
    ]
    good_s3 = [
        base_row(),
        base_row(**{**vis_kw, "dragSourceRelativePath": "main.cpp", "selectedFile": "main.cpp", "selectedRow": 0}),
        base_row(
            dropped=False,
            dropAccepted=False,
            dropPrepared=True,
            status="不能拿目前正在編輯的檔案當對照範本",
            before=base_row(),
        ),
    ]
    good_s4a = [
        base_row(),
        base_row(),
        base_row(**vis_kw),
        base_row(),
        base_row(**vis_kw),
        base_row(firstResponderInWeb=False, firstResponderKind="files", edFocus=False),
        base_row(**vis_kw),
        base_row(firstResponderInWeb=False, firstResponderKind="files", edFocus=False),
    ]
    good_s4b = [
        base_row(mode=2),
        base_row(mode=2, **vis_kw),
        {"_raw": "running=true showingRun=true"},
        base_row(mode=2, showingRun=True),
        base_row(mode=2, showingRun=True),
        base_row(mode=2, showingRun=True, dropped=False, dropAccepted=False, dropPrepared=False),
        {"_raw": "已按停止 running=false"},
    ]
    good_s4c = [
        base_row(file=None),
        base_row(file=None),
        base_row(file=None, dropped=False, dropAccepted=False, dropPrepared=False),
    ]
    s5a_text = MAIN_CPP_TEXT + "// DRAGREF_UNSAVED_S5A"
    s5a_base = base_row(editorText=s5a_text, isDirty=True, dirty=True, altVersionId=2)
    good_s5a = [
        base_row(),
        s5a_base,
        s5a_base,
        base_row(editorText=s5a_text, isDirty=True, dirty=True, altVersionId=2, **vis_kw),
        base_row(editorText=s5a_text, isDirty=True, dirty=True, altVersionId=2, dropped=False, dropAccepted=False, before=s5a_base),
        base_row(editorText=MAIN_CPP_TEXT, altVersionId=1),
        base_row(editorText=MAIN_CPP_TEXT, altVersionId=1),
    ]
    s5b_text = MAIN_CPP_TEXT + "// DRAGREF_UNSAVED_S5B"
    s5b_base = base_row(editorText=s5b_text, isDirty=True, dirty=True, altVersionId=2)
    good_s5b = [
        base_row(),
        s5b_base,
        s5b_base,
        base_row(editorText=s5b_text, isDirty=True, dirty=True, altVersionId=2, **vis_kw),
        base_row(
            editorText=s5b_text,
            isDirty=True,
            dirty=True,
            altVersionId=2,
            dropped=True,
            dropAccepted=True,
            dropPrepared=True,
            refActive=True,
            domActive=True,
            refFile="/tmp/p/ref.cpp",
            savedRefKey="/tmp/p/ref.cpp",
            lastRefKey="/tmp/p/ref.cpp",
            diffDecorations=3,
            diffDecorationCount=3,
            before=s5b_base,
        ),
        base_row(editorText=MAIN_CPP_TEXT, altVersionId=1, refActive=True),
        base_row(editorText=MAIN_CPP_TEXT, altVersionId=1, refActive=True),
    ]
    good_s6 = [
        base_row(mode=1),
        base_row(mode=1, **vis_kw),
        base_row(mode=1),
        base_row(mode=2),
        base_row(mode=2, **vis_kw),
        base_row(mode=2),
        base_row(mode=3),
        base_row(mode=3, **vis_kw),
        base_row(mode=3),
        base_row(mode=4),
        base_row(mode=4, **vis_kw),
        base_row(mode=4),
    ]
    good_swift = (
        "    private func performDragRefDropViaOverlay(relativePath: String) -> (prepared: Bool, accepted: Bool) {\n"
        '        let pb = NSPasteboard(name: .init("codenv-test-dragref-drop-1"))\n'
        "        pb.clearContents()\n"
        "        defer { pb.releaseGlobally() }\n"
        "        _ = pb.writeObjects([CodeLabDragRef.makePasteboardItem(relativePath: relativePath)])\n"
        "        let prepared = dragRefOverlay.evaluatePrepareForDrag(pasteboard: pb)\n"
        "        let accepted = dragRefOverlay.evaluatePerformDrag(pasteboard: pb)\n"
        "        return (prepared, accepted)\n"
        "    }\n"
        "    private func handleDragRefTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {\n"
        "        guard Self.isDragRefTestAction(act) else { return false }\n"
        "        if Self.isDragRefWriteAction(act) && !Self.layoutBHookAllowed(args: ProcessInfo.processInfo.arguments) {\n"
        "            return true\n"
        "        }\n"
        '        if act.hasPrefix("dragref-begin=") { return true }\n'
        '        if act.hasPrefix("dragref-drop=") { _ = performDragRefDropViaOverlay(relativePath: "ref.cpp"); return true }\n'
        '        if act.hasPrefix("dragref-dropoff=") { fileBar.handleOutlineDragEnded(operation: []); return true }\n'
        '        switch act { case "dragref-end", "dragref-resign", "dragref-leave": return true default: return false }\n'
        "    }\n"
    )
    good_overlay_src = (
        "    func evaluatePrepareForDrag(pasteboard: NSPasteboard) -> Bool {\n"
        "        !isHidden && CodeLabDragRef.extractRelativePath(from: pasteboard) != nil\n"
        "    }\n"
        "    @discardableResult\n"
        "    func evaluatePerformDrag(pasteboard: NSPasteboard) -> Bool {\n"
        "        setDragHovered(false)\n"
        "        guard !isHidden, let rel = CodeLabDragRef.extractRelativePath(from: pasteboard) else {\n"
        "            return false\n"
        "        }\n"
        "        return onDropRelativePath?(rel) ?? false\n"
        "    }\n"
    )
    good_pb_src = (
        "    static func makePasteboardItem(relativePath: String) -> NSPasteboardItem {\n"
        "        let item = NSPasteboardItem()\n"
        "        _ = item.setString(relativePath, forType: pasteboardType)\n"
        "        return item\n"
        "    }\n"
    )

    all_good = (
        all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(good_s1))
        and all(ok for _, ok, _ in verify_s2_drop_sets_ref(good_s2))
        and all(ok for _, ok, _ in verify_s3_a3_same_file_guard(good_s3))
        and all(ok for _, ok, _ in verify_s4_hide_paths(good_s4a, good_s4b, good_s4c))
        and all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(good_s5a, good_s5b))
        and all(ok for _, ok, _ in verify_selection_restore_all_end_paths(good_s1, good_s5a, good_s5b))
        and all(ok for _, ok, _ in verify_s6_hittest_and_modes(good_s6))
        and verify_dragref_hook_guard(good_swift)[0]
        and verify_dragref_overlay_drop_hook(good_swift)[0]
        and verify_overlay_perform_drag_guard(good_overlay_src)[0]
        and verify_pasteboard_source_isolation(good_pb_src)[0]
        and verify_editor_html_untouched("<html></html>")[0]
        and verify_pasteboard_write_count_runs([("s1", {"ok": True, "count": 0}, {"ok": True, "count": 0})])[0]
    )
    rec.check("[對照組] 完整好樣本通過全部 S1–S6、反白還原與靜態驗證", all_good)

    def mut(src: Any, fn) -> Any:
        c = copy.deepcopy(src)
        fn(c)
        return c

    bad_cases: list[tuple[str, bool]] = [
        ("S1 覆蓋層不在 end 後隱藏", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[3].update({"overlayHidden": False, "overlayVisible": True}))))),
        ("S1 覆蓋層初始未隱藏", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[1].update({"overlayHidden": False, "overlayVisible": True}))))),
        ("S1 覆蓋層與 fileBar 重疊", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[2].update({"overlayOverlapsFileBar": True}))))),
        ("S1 覆蓋層吃滑鼠（end 後 hitTest 仍為覆蓋層）", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[3].update({"overlayCenterHitIsOverlay": True, "overlayCenterHitIsWeb": False}))))),
        ("S1 覆蓋層未顯示時 dragref-drop 仍設範例（模擬移除 evaluatePerformDrag 的 !isHidden）", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[4].update({"dropAccepted": True, "dropped": True, "refActive": True, "domActive": True, "refFile": "/tmp/p/ref.cpp", "savedRefKey": "/tmp/p/ref.cpp", "lastRefKey": "/tmp/p/ref.cpp", "diffDecorations": 3, "diffDecorationCount": 3}))))),
        ("S1 覆蓋層未顯示時 dropAccepted 誤回 True", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[4].update({"dropAccepted": True}))))),
        ("S1 執行期 web 註冊了自訂拖曳型別 com.codenv.codelab.fileref", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[1].update({"webRegisteredDraggedTypes": ["public.file-url", CUSTOM_DRAG_TYPE]}))))),
        ("S1 執行期宿主 CodeLabView 註冊了自訂拖曳型別", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[1].update({"hostRegisteredDraggedTypes": [CUSTOM_DRAG_TYPE]}))))),
        ("S2 drop 成功但 diffDecorations==0", all(ok for _, ok, _ in verify_s2_drop_sets_ref(mut(good_s2, lambda r: r[2].update({"diffDecorations": 0}))))),
        ("S2 drop 成功但 diffDecorationCount==0", all(ok for _, ok, _ in verify_s2_drop_sets_ref(mut(good_s2, lambda r: r[2].update({"diffDecorationCount": 0}))))),
        ("S2 drop 成功改變了 editorToken", all(ok for _, ok, _ in verify_s2_drop_sets_ref(mut(good_s2, lambda r: r[2].update({"editorToken": "tok-changed"}))))),
        ("S2 drop 成功改變了 altVersionId", all(ok for _, ok, _ in verify_s2_drop_sets_ref(mut(good_s2, lambda r: r[2].update({"altVersionId": 2}))))),
        ("S2 drop 成功焦點沒回編輯器", all(ok for _, ok, _ in verify_s2_drop_sets_ref(mut(good_s2, lambda r: r[2].update({"edFocus": False}))))),
        ("S3 A3 防呆移除（同檔卻開啟對照）", all(ok for _, ok, _ in verify_s3_a3_same_file_guard(mut(good_s3, lambda r: r[2].update({"dropped": True, "dropAccepted": True, "refActive": True}))))),
        ("S3 A3 擋下但狀態列沒說明", all(ok for _, ok, _ in verify_s3_a3_same_file_guard(mut(good_s3, lambda r: r[2].update({"status": ""}))))),
        ("S4 resign 後覆蓋層沒隱藏", all(ok for _, ok, _ in verify_s4_hide_paths(mut(good_s4a, lambda r: r[5].update({"overlayHidden": False})), good_s4b, good_s4c))),
        ("S4 leave 後覆蓋層沒隱藏", all(ok for _, ok, _ in verify_s4_hide_paths(mut(good_s4a, lambda r: r[7].update({"overlayHidden": False})), good_s4b, good_s4c))),
        ("S4 showingRun 時仍顯示覆蓋層", all(ok for _, ok, _ in verify_s4_hide_paths(good_s4a, mut(good_s4b, lambda r: r[4].update({"overlayHidden": False, "overlayVisible": True})), good_s4c))),
        ("S4 showingRun 時 drop 仍設對照", all(ok for _, ok, _ in verify_s4_hide_paths(good_s4a, mut(good_s4b, lambda r: r[5].update({"dropped": True, "dropAccepted": True, "refActive": True})), good_s4c))),
        ("S4 file==nil 時仍顯示覆蓋層", all(ok for _, ok, _ in verify_s4_hide_paths(good_s4a, good_s4b, mut(good_s4c, lambda r: r[1].update({"overlayHidden": False}))))),
        ("S5 drop 偏出誤改編輯器未存字", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[4].update({"editorText": MAIN_CPP_TEXT})), good_s5b))),
        ("S5 drop 偏出誤改 editorToken", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[4].update({"editorToken": "tok-new"})), good_s5b))),
        ("S5 drop 偏出誤改 altVersionId", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[4].update({"altVersionId": 3})), good_s5b))),
        ("S5a altVersionId 皆為 null（未實際讀到 Monaco 版本號）", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: (r[2].update({"altVersionId": None}), r[4].update({"altVersionId": None}))), good_s5b))),
        ("S5a drop 偏出誤改 dirty", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[4].update({"dirty": False})), good_s5b))),
        ("S5 drop 偏出誤開對照或寫 savedRefKey", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[4].update({"savedRefKey": "/tmp/p/ref.cpp"})), good_s5b))),
        ("S5 drop 偏出洗掉 undo 堆疊（undo 後未存字還在）", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[6].update({"editorText": s5a_text})), good_s5b))),
        ("S5 drop 成功丟掉未存字", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(good_s5a, mut(good_s5b, lambda r: r[4].update({"editorText": MAIN_CPP_TEXT}))))),
        ("S5b drop 成功誤改 altVersionId", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(good_s5a, mut(good_s5b, lambda r: r[4].update({"altVersionId": 3}))))),
        ("S5b drop 成功誤改 dirty", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(good_s5a, mut(good_s5b, lambda r: r[4].update({"dirty": False}))))),
        ("S5b drop 成功但 diffDecorationCount==0", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(good_s5a, mut(good_s5b, lambda r: r[4].update({"diffDecorationCount": 0}))))),
        ("反白還原：drag end 後仍停在被拖列 ref.cpp", all(ok for _, ok, _ in verify_selection_restore_all_end_paths(mut(good_s1, lambda r: r[3].update({"selectedFile": "ref.cpp", "selectedRow": 1})), good_s5a, good_s5b))),
        ("反白還原：drag dropoff 後仍停在被拖列 ref.cpp", all(ok for _, ok, _ in verify_selection_restore_all_end_paths(good_s1, mut(good_s5a, lambda r: r[4].update({"selectedFile": "ref.cpp", "selectedRow": 1})), good_s5b))),
        ("反白還原：drag drop 成功後仍停在被拖列 ref.cpp", all(ok for _, ok, _ in verify_selection_restore_all_end_paths(good_s1, good_s5a, mut(good_s5b, lambda r: r[4].update({"selectedFile": "ref.cpp", "selectedRow": 1}))))),
        ("S6 拖曳中 web 中心點擊被覆蓋層吃掉", all(ok for _, ok, _ in verify_s6_hittest_and_modes(mut(good_s6, lambda r: r[1].update({"webCenterHitIsOverlay": True, "webCenterHitIsWeb": False}))))),
        ("S6 swap (mode=2) 版面覆蓋層與 fileBar 重疊", all(ok for _, ok, _ in verify_s6_hittest_and_modes(mut(good_s6, lambda r: r[4].update({"overlayOverlapsFileBar": True}))))),
        ("S6 popup 版面覆蓋層超出 split", all(ok for _, ok, _ in verify_s6_hittest_and_modes(mut(good_s6, lambda r: r[7].update({"overlayWithinSplit": False}))))),
        ("靜態：寫入掛鉤分支寫在 layoutBHookAllowed 守門之前", verify_dragref_hook_guard(good_swift.replace('        if Self.isDragRefWriteAction', '        if act.hasPrefix("dragref-drop=") { return true }\n        if Self.isDragRefWriteAction'))[0]),
        ("靜態：CodeLab.swift 對 web 呼叫 registerForDraggedTypes", verify_dragref_hook_guard(good_swift + "\nweb.registerForDraggedTypes([.fileURL])\n")[0]),
        ("靜態：dragref-drop 繞過覆蓋層直接呼叫 dragRefController.handleDrop", verify_dragref_hook_guard(good_swift.replace('performDragRefDropViaOverlay(relativePath: "ref.cpp")', 'dragRefController.handleDrop(relativePath: "ref.cpp")'))[0]),
        ("靜態：dragref-dropoff 繞過 handleOutlineDragEnded 只呼叫 endDragRef", verify_dragref_hook_guard(good_swift.replace("fileBar.handleOutlineDragEnded(operation: [])", "endDragRef()"))[0]),
        ("靜態：performDragRefDropViaOverlay 漏呼 releaseGlobally", verify_dragref_overlay_drop_hook(good_swift.replace("        defer { pb.releaseGlobally() }\n", ""))[0]),
        ("靜態：evaluatePerformDrag 移除 !isHidden 守門", verify_overlay_perform_drag_guard(good_overlay_src.replace("guard !isHidden, let rel", "guard let rel"))[0]),
        ("靜態：makePasteboardItem 偷寫 .fileURL", verify_pasteboard_source_isolation(good_pb_src.replace("return item", "item.setString(relativePath, forType: .fileURL)\n        return item"))[0]),
        ("靜態：editor.html 被塞入自訂拖曳型別", verify_editor_html_untouched("<script>const t='com.codenv.codelab.fileref';</script>")[0]),
        ("S1 dragref-end 結束後焦點仍在檔案欄（firstResponderInWeb=false）", all(ok for _, ok, _ in verify_s1_overlay_lifecycle_and_hittest(mut(good_s1, lambda r: r[3].update({"firstResponderInWeb": False}))))),
        ("S5a dragref-dropoff 落點偏出後焦點仍在檔案欄（firstResponderInWeb=false）", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(mut(good_s5a, lambda r: r[4].update({"firstResponderInWeb": False})), good_s5b))),
        ("S5b dragref-drop 成功後焦點仍在檔案欄（firstResponderInWeb=false）", all(ok for _, ok, _ in verify_s5_dropoff_and_drop_preserve_editor(good_s5a, mut(good_s5b, lambda r: r[4].update({"firstResponderInWeb": False}))))),
        ("S4 dragref-resign 被動收起誤搶焦點回編輯器（firstResponderInWeb=true）", all(ok for _, ok, _ in verify_s4_hide_paths(mut(good_s4a, lambda r: r[5].update({"firstResponderInWeb": True})), good_s4b, good_s4c))),
        ("S4 dragref-leave 被動收起誤搶焦點回編輯器（firstResponderInWeb=true）", all(ok for _, ok, _ in verify_s4_hide_paths(mut(good_s4a, lambda r: r[7].update({"firstResponderInWeb": True})), good_s4b, good_s4c))),
        ("剪貼簿掛鉤：寫入次數差值不為 0（after-before=1）", verify_pasteboard_write_count_runs([("s1", {"ok": True, "count": 0}, {"ok": True, "count": 1, "lastSource": "Test.swift:1"})])[0]),
        ("剪貼簿掛鉤：無 --state-dir 回傳 ok=false 拒絕", verify_pasteboard_write_count_runs([("s1", {"ok": False, "error": "需要 --state-dir"}, {"ok": True, "count": 0})])[0]),
        ("剪貼簿掛鉤：缺 count 欄位不得 fallback 成 0", verify_pasteboard_write_count_runs([("s1", {"ok": True}, {"ok": True, "count": 0})])[0]),
        ("剪貼簿掛鉤：逾時／空字串／None 不得 fallback 成 0", verify_pasteboard_write_count_runs([("s1", "", None)])[0]),
        ("剪貼簿掛鉤：非合法 JSON 回應", verify_pasteboard_write_count_runs([("s1", "{bad-json", {"ok": True, "count": 0})])[0]),
        ("剪貼簿掛鉤：count 為布林值（False）而非整數", verify_pasteboard_write_count_runs([("s1", {"ok": True, "count": False}, {"ok": True, "count": 0})])[0]),
    ]
    leaked = [name for name, passed in bad_cases if passed]
    rec.check(
        f"[對照組] {len(bad_cases)} 種壞樣本變異全數被判 FAIL",
        len(leaked) == 0,
        f"caught={len(bad_cases) - len(leaked)}/{len(bad_cases)}" + (f" leaked={leaked}" if leaked else ""),
    )


def run_swift_unit_tests(repo: pathlib.Path, rec: Recorder) -> None:
    script = repo / "scripts" / "swift-test.sh"
    if not script.is_file():
        rec.check("[單測] scripts/swift-test.sh 存在", False, str(script))
        return
    proc = subprocess.run(
        ["/bin/bash", str(script), "--filter", "CodeLabDragRefTests"],
        cwd=str(repo),
        capture_output=True,
        text=True,
        timeout=240,
        check=False,
    )
    out = (proc.stdout or "") + "\n" + (proc.stderr or "")
    m = re.search(r"Executed\s+(\d+)\s+tests?,\s+with\s+(\d+)\s+failures?", out)
    executed = int(m.group(1)) if m else 0
    failures = int(m.group(2)) if m else -1
    rec.check(
        "[單測] CodeLabDragRefTests 通過（Executed >= 18 且 0 failures）",
        proc.returncode == 0 and executed >= 18 and failures == 0,
        f"rc={proc.returncode} executed={executed} failures={failures}",
    )


def run_static_checks(repo: pathlib.Path, rec: Recorder) -> None:
    codelab_src = (repo / "Sources" / "Workbench" / "CodeLab.swift").read_text(encoding="utf-8")
    filebar_src = (repo / "Sources" / "Workbench" / "CodeLabFileBar.swift").read_text(encoding="utf-8")
    html_src = (repo / "Resources" / "codelab" / "editor.html").read_text(encoding="utf-8")

    ok_guard, det_guard = verify_dragref_hook_guard(codelab_src)
    rec.check("[靜態] handleDragRefTestAction 寫入掛鉤全受 layoutBHookAllowed 把關、走覆蓋層與 endedAt 且未在 web 註冊拖放", ok_guard, det_guard)

    ok_ovdrop, det_ovdrop = verify_dragref_overlay_drop_hook(codelab_src)
    rec.check("[靜態] performDragRefDropViaOverlay 使用獨立命名 NSPasteboard 並走 evaluatePrepareForDrag + evaluatePerformDrag", ok_ovdrop, det_ovdrop)

    ok_ovguard, det_ovguard = verify_overlay_perform_drag_guard(filebar_src)
    rec.check("[靜態] CodeLabDragRefOverlayView.evaluatePrepareForDrag／evaluatePerformDrag 具 !isHidden 守門", ok_ovguard, det_ovguard)

    ok_pb, det_pb = verify_pasteboard_source_isolation(filebar_src)
    rec.check("[靜態] CodeLabDragRef.makePasteboardItem 僅寫入自訂內部型別（不含 .fileURL／.string）", ok_pb, det_pb)

    ok_html, det_html = verify_editor_html_untouched(html_src)
    rec.check("[靜態] Resources/codelab/editor.html 未加入拖曳設範例型別", ok_html, det_html)


def main() -> int:
    if len(sys.argv) < 3:
        print("用法：codelab-dragref-probe.py <CASE_ID> <REPO_ROOT>", file=sys.stderr)
        return 2
    case_id = sys.argv[1]
    repo = pathlib.Path(sys.argv[2]).resolve()
    exam_app_env = os.environ.get("EXAM_APP", "").strip()
    if not exam_app_env:
        print("FAIL：缺少 EXAM_APP 環境變數（請透過 scripts/exam/native.sh 或設定隔離測試 App 路徑執行）")
        return 1
    exam_app = pathlib.Path(exam_app_env).resolve()
    if exam_app == PROD_APP_PATH.resolve():
        print(f"FAIL：EXAM_APP 不可指向正式 App：{exam_app}")
        return 1

    rec = Recorder()
    marker = new_marker()
    base_tmp = TEMP_ROOT / f"codelab-dragref-{marker}"
    base_tmp.mkdir(parents=True, exist_ok=True)

    pb_obs = PasteboardObserver()
    general_pb_before = pb_obs.general_change_count()

    used_state_dirs: list[pathlib.Path] = []
    used_suites: set[str] = set()
    pb_runs: list[tuple[str, Any, Any]] = []
    scenarios_ok = 0

    def prep(tag: str, kind: str = "cpp") -> tuple[pathlib.Path, pathlib.Path]:
        sd = base_tmp / f"{tag}-state"
        proj = base_tmp / f"{tag}-proj"
        if kind == "cpp":
            prepare_project_files(proj)
        elif kind == "sleep":
            prepare_sleep_project_files(proj)
        else:
            proj.mkdir(parents=True, exist_ok=True)
        write_codelab_state(sd, proj, title=f"拖曳範例-{tag}")
        used_state_dirs.append(sd)
        used_suites.add(compute_test_suite_name(exam_app, sd))
        return sd, proj

    try:
        print(f"=== {case_id} CodeLab ②c 檔案欄拖曳設範例（marker={marker}）===", flush=True)

        run_swift_unit_tests(repo, rec)
        run_static_checks(repo, rec)
        run_control_group(rec)

        # ── S1（含覆蓋層未顯示時 dragref-drop 拒絕與執行期拖放型別斷言）──
        s1_sd, _ = prep("s1")
        ok1, rows1, err1 = run_seq_app(
            exam_app,
            s1_sd,
            ["reftogglefocusweb", "dragref-state", "dragref-begin=ref.cpp", "dragref-end", "dragref-drop=ref.cpp"],
            base_tmp / "s1.ndjson",
            pb_runs=pb_runs,
        )
        if not ok1:
            rec.check("S1 實機探針執行完成", False, err1)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s1_overlay_lifecycle_and_hittest(rows1):
                rec.check(label, passed, detail)

        # ── S2 ──
        s2_sd, _ = prep("s2")
        ok2, rows2, err2 = run_seq_app(
            exam_app,
            s2_sd,
            ["reftogglefocusweb", "dragref-begin=ref.cpp", "dragref-drop=ref.cpp"],
            base_tmp / "s2.ndjson",
            pb_runs=pb_runs,
        )
        if not ok2:
            rec.check("S2 實機探針執行完成", False, err2)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s2_drop_sets_ref(rows2):
                rec.check(label, passed, detail)

        # ── S3 ──
        s3_sd, _ = prep("s3")
        ok3, rows3, err3 = run_seq_app(
            exam_app,
            s3_sd,
            ["reftogglefocusweb", "dragref-begin=main.cpp", "dragref-drop=main.cpp"],
            base_tmp / "s3.ndjson",
            pb_runs=pb_runs,
        )
        if not ok3:
            rec.check("S3 實機探針執行完成", False, err3)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s3_a3_same_file_guard(rows3):
                rec.check(label, passed, detail)

        # ── S4（cancel / resign / leave + showingRun + file==nil）──
        s4a_sd, _ = prep("s4a")
        ok4a, rows4a, err4a = run_seq_app(
            exam_app,
            s4a_sd,
            [
                "reftogglefocusweb",
                "dragref-state",
                "dragref-begin=ref.cpp",
                "dragref-end",
                "dragref-begin=ref.cpp",
                "dragref-resign",
                "dragref-begin=ref.cpp",
                "dragref-leave",
            ],
            base_tmp / "s4a.ndjson",
            pb_runs=pb_runs,
        )
        s4b_sd, _ = prep("s4b", kind="sleep")
        ok4b, rows4b, err4b = run_seq_app(
            exam_app,
            s4b_sd,
            [
                "mode=2",
                "dragref-begin=ref.cpp",
                "runstart",
                "dragref-state",
                "dragref-begin=ref.cpp",
                "dragref-drop=ref.cpp",
                "stop",
            ],
            base_tmp / "s4b.ndjson",
            timeout_sec=65.0,
            allow_raw_lines=True,
            pb_runs=pb_runs,
        )
        s4c_sd, _ = prep("s4c", kind="empty")
        ok4c, rows4c, err4c = run_seq_app(
            exam_app,
            s4c_sd,
            ["dragref-state", "dragref-begin=ref.cpp", "dragref-drop=ref.cpp"],
            base_tmp / "s4c.ndjson",
            pb_runs=pb_runs,
        )
        if not (ok4a and ok4b and ok4c):
            rec.check("S4 實機探針執行完成", False, f"4a={err4a} 4b={err4b} 4c={err4c}")
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s4_hide_paths(rows4a, rows4b, rows4c):
                rec.check(label, passed, detail)

        # ── S5（最重要：落點偏出不動編輯器＋未存字＋undo；drop 成功亦不動未存字＋undo）──
        s5a_sd, _ = prep("s5a")
        ok5a, rows5a, err5a = run_seq_app(
            exam_app,
            s5a_sd,
            [
                "reftogglefocusweb",
                "typetext=// DRAGREF_UNSAVED_S5A",
                "dragref-state",
                "dragref-begin=ref.cpp",
                "dragref-dropoff=ref.cpp",
                "undo",
                "dragref-state",
            ],
            base_tmp / "s5a.ndjson",
            pb_runs=pb_runs,
        )
        s5b_sd, _ = prep("s5b")
        ok5b, rows5b, err5b = run_seq_app(
            exam_app,
            s5b_sd,
            [
                "reftogglefocusweb",
                "typetext=// DRAGREF_UNSAVED_S5B",
                "dragref-state",
                "dragref-begin=ref.cpp",
                "dragref-drop=ref.cpp",
                "undo",
                "dragref-state",
            ],
            base_tmp / "s5b.ndjson",
            pb_runs=pb_runs,
        )
        if not (ok5a and ok5b):
            rec.check("S5 實機探針執行完成", False, f"5a={err5a} 5b={err5b}")
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s5_dropoff_and_drop_preserve_editor(rows5a, rows5b):
                rec.check(label, passed, detail)

        # ── 檔案欄拖曳結束反白還原（end / dropoff / drop 三種結束皆回到目前編輯檔）──
        if ok1 and ok5a and ok5b:
            for label, passed, detail in verify_selection_restore_all_end_paths(rows1, rows5a, rows5b):
                rec.check(label, passed, detail)
        else:
            rec.check(
                "檔案欄拖曳結束反白還原：前置場景（S1／S5a／S5b）皆須完成",
                False,
                f"ok1={ok1} ok5a={ok5a} ok5b={ok5b}",
            )

        # ── S6（拖曳中 web 不被覆蓋層吃點擊＋below / swap / popup / noAI 四種版面覆蓋層範圍）──
        s6_sd, _ = prep("s6")
        ok6, rows6, err6 = run_seq_app(
            exam_app,
            s6_sd,
            [
                "mode=1",
                "dragref-begin=ref.cpp",
                "dragref-end",
                "mode=2",
                "dragref-begin=ref.cpp",
                "dragref-end",
                "mode=3",
                "dragref-begin=ref.cpp",
                "dragref-end",
                "mode=4",
                "dragref-begin=ref.cpp",
                "dragref-end",
            ],
            base_tmp / "s6.ndjson",
            timeout_sec=75.0,
            pb_runs=pb_runs,
        )
        if not ok6:
            rec.check("S6 實機探針執行完成", False, err6)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s6_hittest_and_modes(rows6):
                rec.check(label, passed, detail)

        rec.check("實機場景完成全部 6 組（0 個場景跑成功判 FAIL）", scenarios_ok == 6, f"{scenarios_ok}/6")

        # 隔離守門
        general_pb_after = pb_obs.general_change_count()
        pb_ok, pb_detail = verify_pasteboard_write_count_runs(pb_runs)
        rec.check(
            "[隔離] App 對 .general 剪貼簿寫入次數為 0（pasteboard-write-count）",
            pb_ok,
            pb_detail,
        )
        print(
            f"INFO：[參考] 系統 .general 剪貼簿 changeCount（不計入通過／失敗）｜"
            f"systemChangeCountBefore={general_pb_before} systemChangeCountAfter={general_pb_after} "
            f"delta={general_pb_after - general_pb_before}",
            flush=True,
        )
        check_prod_state_untouched(rec.check, marker, used_state_dirs, label=case_id)
    finally:
        for sd in used_state_dirs:
            stop_state_dir_processes(str(sd))
        for suite in used_suites:
            try:
                delete_suite_plist(suite)
            except Exception:
                pass
        shutil.rmtree(base_tmp, ignore_errors=True)

    print(f"=== {case_id} 結果：通過 {rec.total - rec.failed}/{rec.total}，失敗 {rec.failed} ===", flush=True)
    return 0 if rec.failed == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
