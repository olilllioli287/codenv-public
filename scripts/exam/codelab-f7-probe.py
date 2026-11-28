#!/usr/bin/env python3
"""C523 原生考卷探針：CodeLab ②b F7 開關範例與範例欄 ×。

對應規格（_task/規格.md 第 1、2、3 版）與冷審（_task/冷審.md）：
  - 純邏輯層：
      A. scripts/swift-test.sh --filter CodeLabRefToggleTests（Executed N >= 12，0 failures）
      B. Node 驗 Resources/codelab/editor.html 的 shouldInterceptF7Key 純邏輯、真實 capture keydown handler（含 ev.repeat===true 不重複 toggleRef）與完整區塊 DOM／事件結構
      C. 靜態檢查 CodeLab.swift 的完整 handleRefToggleTestAction 函式（所有寫入掛鉤分支皆在 isRefToggleWriteAction + Self.layoutBHookAllowed 守門之後），以及被動關閉（checkRefStillExists／handleRightFileOpened）明確傳 focusEditor: false
      D. B5：檢查 Resources/help/*.md（與 App bundle Contents/Resources/help/*.md）含 F7 的同一行必須同時出現「範例」
  - 原生 App 隔離層（/private/tmp/codenv-test/codelab-f7-<MARKER>，--state-dir，--background -NSAppSleepDisabled YES，
    覆寫 CODENV_COMPACT_DIR 與 CODENV_POOL_USAGE_FILE，不改 HOME、不碰正式 state.json／defaults／.general 剪貼簿）：
      S1 (B1')：F7 收合 → 叫回，對照文字與實際 diffDecorationCount 一致，且 Swift refFile／refPopup 邊框與勾選和 DOM 同步
      S2 (B2')：組字中（compositionstart 與 isComposing/keyCode=229）F7 不攔；auto-repeat（ev.repeat===true）吞掉不重複 toggle；
                refEd 有焦點按 F7 仍收合並回焦 ed；Monaco 原 F7 不觸發＋反向驗證撤攔截確實到達 Monaco（並回報 Monaco 實際 F7 綁定）
      S3 (B3) ：點範例欄右上 × 走同一關閉路徑；不動右邊編輯器文字、editorToken、undo 堆疊；焦點回 ed
      S4a(B4')：資料夾範本關閉後重開同隔離實例，啟動維持關閉（refActive==false、refKey==nil），按 F7 叫回原檔
      S4b(B4')：剪貼簿範本（獨立命名 NSPasteboard）同行程 F7 收合後可叫回；重開後維持關閉且按 F7 顯示「沒有範例可叫回」
      S5      ：關閉資料夾範本後，刪除隔離暫存專案夾內的 ref.cpp 再按 F7 → 顯示「找不到範本檔，無法開啟對照」、清 lastRefKey 且 refActive=false；再按 F7 → 顯示「沒有範例可叫回」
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

MAIN_CPP_TEXT = (
    "#include <iostream>\n"
    "using namespace std;\n"
    "int main() {\n"
    "    cout << \"hi\" << endl;\n"
    "    return 0;\n"
    "}\n"
)

REF_CPP_TEXT = (
    "#include <iostream>\n"
    "using namespace std;\n"
    "int main() {\n"
    "    cout << \"hello world\" << endl;\n"
    "    return 0;\n"
    "}\n"
)

CLIP_REF_TEXT = (
    "// clipboard template\n"
    "int solve(int n) {\n"
    "    return n * 2;\n"
    "}\n"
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


# ── ObjC / AppKit NSPasteboard 隔離輔助（絕不寫入 .general） ──
class PasteboardHelper:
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


def write_codelab_state(state_dir: pathlib.Path, proj_dir: pathlib.Path) -> str:
    """預建固定 Conversation UUID 的隔離 state.json，讓跨重開共用同一個 refKey／lastRefKey。"""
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
                "title": "F7對照測試",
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
    # CodeLab 預設開最近修改的檔；main.cpp 必須比 ref.cpp 新，否則編輯檔＝範例檔、對照打不開
    ref_m = (proj_dir / "ref.cpp").stat().st_mtime
    os.utime(proj_dir / "main.cpp", (ref_m + 5, ref_m + 5))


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
    timeout_sec: float = 45.0,
    extra_args: list[str] | None = None,
    extra_env: dict[str, str] | None = None,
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
    if extra_env:
        env.update(extra_env)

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
    if extra_args:
        cmd.extend(extra_args)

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
                            err = f"JSON 解析失敗：{exc}｜{ln[:160]}"
                            break
                        if not isinstance(obj, dict):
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


# ── 純邏輯與靜態驗證函式（供實測與壞樣本對照組共用） ──

REF_TOGGLE_WRITE_ACTION_LITERALS = (
    "reftoggleopen=",
    "reftogglepaste",
    "reftoggleopenright=",
    "reftoggleclose",
    "reftogglefocusweb",
    "reftogglefocusref",
    "f7key",
    "f7composing",
    "f7repeat",
    "f7reverse",
    "refclosebtn",
)

_SWIFT_METHOD_DECL_RE = re.compile(
    r"^(?P<indent>[ \t]*)(?:@(?:objc|discardableResult|MainActor)\s+)*"
    r"(?:(?:private|fileprivate|internal|public|open|override|static|class|final)\s+)*"
    r"func\s+"
)


def help_text_documents_f7_example(text: str) -> bool:
    """B5：含 F7 的同一行必須同時出現「範例」二字（避免舊版「F7：目前未分配」假通過）。"""
    for line in text.splitlines():
        if re.search(r"\bF7\b", line) and "範例" in line:
            return True
    return False


def extract_balanced_call(src: str, open_paren_idx: int) -> str | None:
    """從 open_paren_idx（必須是 '('）掃到對應的 ')'，跳過字串與單／多行註解。"""
    if open_paren_idx < 0 or open_paren_idx >= len(src) or src[open_paren_idx] != "(":
        return None
    depth = 0
    i = open_paren_idx
    n = len(src)
    while i < n:
        ch = src[i]
        nxt = src[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            nl = src.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
            continue
        if ch == "/" and nxt == "*":
            end = src.find("*/", i + 2)
            if end < 0:
                return None
            i = end + 2
            continue
        if ch in ("'", '"', "`"):
            quote = ch
            i += 1
            while i < n:
                c = src[i]
                if c == "\\":
                    i += 2
                    continue
                if c == quote:
                    i += 1
                    break
                i += 1
            continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return src[open_paren_idx : i + 1]
        i += 1
    return None


def split_top_level_args(paren_part: str) -> list[str]:
    """將 '(a, b, c)' 依最外層逗號切成引數清單。"""
    if not (paren_part.startswith("(") and paren_part.endswith(")")):
        return []
    inner = paren_part[1:-1]
    args: list[str] = []
    start = 0
    depth_p = depth_b = depth_k = 0
    i = 0
    n = len(inner)
    while i < n:
        ch = inner[i]
        nxt = inner[i + 1] if i + 1 < n else ""
        if ch == "/" and nxt == "/":
            nl = inner.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
            continue
        if ch == "/" and nxt == "*":
            end = inner.find("*/", i + 2)
            i = n if end < 0 else end + 2
            continue
        if ch in ("'", '"', "`"):
            quote = ch
            i += 1
            while i < n:
                if inner[i] == "\\":
                    i += 2
                    continue
                if inner[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if ch == "(":
            depth_p += 1
        elif ch == ")":
            depth_p -= 1
        elif ch == "{":
            depth_b += 1
        elif ch == "}":
            depth_b -= 1
        elif ch == "[":
            depth_k += 1
        elif ch == "]":
            depth_k -= 1
        elif ch == "," and depth_p == 0 and depth_b == 0 and depth_k == 0:
            args.append(inner[start:i].strip())
            start = i + 1
        i += 1
    tail = inner[start:].strip()
    if tail:
        args.append(tail)
    return args


def find_event_listener_calls(src: str, target_expr: str) -> list[tuple[str, list[str]]]:
    """找出所有 `<target_expr>.addEventListener(...)` 的完整呼叫字串與最外層引數。"""
    out: list[tuple[str, list[str]]] = []
    pattern = re.compile(r"\b" + re.escape(target_expr) + r"\.addEventListener\s*\(")
    for m in pattern.finditer(src):
        open_idx = m.end() - 1
        paren_part = extract_balanced_call(src, open_idx)
        if paren_part is not None:
            out.append((f"{target_expr}.addEventListener{paren_part}", split_top_level_args(paren_part)))
    return out


def extract_f7_keydown_call(html: str) -> tuple[str | None, list[str]]:
    """從 editor.html 擷取完整的 F7 capture keydown addEventListener 呼叫區塊。"""
    for call_text, args in find_event_listener_calls(html, "window"):
        if len(args) < 3:
            continue
        if args[0] not in ("'keydown'", '"keydown"'):
            continue
        is_capture = args[2] == "true" or bool(re.search(r"\bcapture\s*:\s*true\b", args[2]))
        if not is_capture:
            continue
        if "shouldInterceptF7Key" in args[1] and re.search(r"post\(\s*\{\s*type:\s*'toggleRef'\s*\}\s*\)", args[1]):
            return call_text, args
    return None, []


def verify_editor_html_structure(html: str) -> tuple[bool, str]:
    """以完整區塊解析檢查 editor.html 的 #ref-close、capture keydown（含 ev.repeat）、組字監聽與 closeRef post。"""
    has_ref_close_in_header = bool(
        re.search(
            r'<div\s+id="ref-header"[^>]*>(?:(?!</div>)[\s\S])*?'
            r'<button\s+id="ref-close"[^>]*>(?:(?!</button>)[\s\S])*?×(?:(?!</button>)[\s\S])*?</button>'
            r'(?:(?!</div>)[\s\S])*?</div>',
            html,
        )
    )
    f7_call, f7_args = extract_f7_keydown_call(html)
    has_capture_keydown = f7_call is not None
    has_repeat_guard = False
    if f7_call is not None and len(f7_args) >= 2:
        handler = f7_args[1]
        prev_m = re.search(r"ev\.preventDefault\s*\(\s*\)", handler)
        stop_m = re.search(r"ev\.stopPropagation\s*\(\s*\)", handler)
        rep_m = re.search(r"\bif\s*\(\s*ev\.repeat(?:\s*===\s*true)?\s*\)\s*return\b", handler)
        post_m = re.search(r"post\(\s*\{\s*type:\s*'toggleRef'\s*\}\s*\)", handler)
        has_repeat_guard = bool(
            prev_m and stop_m and rep_m and post_m
            and prev_m.end() <= rep_m.start()
            and stop_m.end() <= rep_m.start()
            and rep_m.end() <= post_m.start()
        )
    win_events = {args[0] for _, args in find_event_listener_calls(html, "window") if args}
    has_composition_listeners = (
        ("'compositionstart'" in win_events or '"compositionstart"' in win_events)
        and ("'compositionend'" in win_events or '"compositionend"' in win_events)
    )
    has_close_ref_post = any(
        len(args) >= 2
        and args[0] in ("'click'", '"click"')
        and bool(re.search(r"post\(\s*\{\s*type:\s*'closeRef'\s*\}\s*\)", args[1]))
        for _, args in find_event_listener_calls(html, "refCloseBtn")
    )
    ok = (
        has_ref_close_in_header
        and has_capture_keydown
        and has_repeat_guard
        and has_composition_listeners
        and has_close_ref_post
    )
    detail = (
        f"btn={has_ref_close_in_header} capture={has_capture_keydown} "
        f"repeatGuard={has_repeat_guard} comp={has_composition_listeners} closePost={has_close_ref_post}"
    )
    return ok, detail


def extract_swift_method(swift_src: str, header_pattern: str) -> str | None:
    """擷取 Swift 完整函式：從 header_pattern 該行起，到下一個同層／更外層 func 宣告（或結束外層型別的 `}`）或檔尾。"""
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


def verify_ref_toggle_hook_guard(swift_src: str) -> tuple[bool, str]:
    """完整函式範圍檢查 handleRefToggleTestAction：守門引用 isRefToggleWriteAction + layoutBHookAllowed 且早於 switch 與所有寫入動作分支。"""
    body = extract_swift_method(swift_src, r"private\s+func\s+handleRefToggleTestAction\b")
    if not body:
        return False, "找不到 handleRefToggleTestAction"
    guard_m = re.search(
        r"(?m)^[ \t]*if\s+(?:Self\.)?isRefToggleWriteAction\s*\(\s*act\s*\)\s*&&\s*!\s*(?:Self\.)?layoutBHookAllowed\b[\s\S]*?return\s+true\b",
        body,
    )
    if not guard_m:
        return False, "缺少 isRefToggleWriteAction(act) && !layoutBHookAllowed ... return true 守門"
    guard_end = guard_m.end()
    switch_m = re.search(r"\bswitch\s+act\b", body)
    if not switch_m:
        return False, "完整函式內找不到 switch act"
    if switch_m.start() < guard_end:
        return False, f"switch act 出現在守門之前（switch={switch_m.start()} < guard_end={guard_end}）"
    missing: list[str] = []
    before_guard: list[str] = []
    for lit in REF_TOGGLE_WRITE_ACTION_LITERALS:
        matches = list(re.finditer(r'"' + re.escape(lit) + r'"', body))
        if not matches:
            missing.append(lit)
            continue
        if any(m.start() < guard_end for m in matches):
            before_guard.append(lit)
    if missing or before_guard:
        return False, f"missing={missing} beforeGuard={before_guard}"
    return True, f"len={len(body)} guardEnd={guard_end} switchAt={switch_m.start()} actions={len(REF_TOGGLE_WRITE_ACTION_LITERALS)}"


def verify_passive_close_ref_no_focus(swift_src: str) -> tuple[bool, str]:
    """靜態檢查：checkRefStillExists() 與 handleRightFileOpened() 呼叫 closeRef 時必須明確傳 focusEditor: false。"""
    targets = [
        ("handleRightFileOpened", r"(?:private\s+|fileprivate\s+|internal\s+|public\s+)?func\s+handleRightFileOpened\b"),
        ("checkRefStillExists", r"(?:private\s+|fileprivate\s+|internal\s+|public\s+)?func\s+checkRefStillExists\b"),
    ]
    issues: list[str] = []
    for name, pat in targets:
        body = extract_swift_method(swift_src, pat)
        if not body:
            issues.append(f"找不到 {name}")
            continue
        calls: list[str] = []
        for m in re.finditer(r"\bcloseRef\s*\(", body):
            paren = extract_balanced_call(body, m.end() - 1)
            if paren is not None:
                calls.append(f"closeRef{paren}")
        if not calls:
            issues.append(f"{name} 找不到 closeRef 呼叫")
            continue
        for call in calls:
            if not re.search(r"\bfocusEditor\s*:\s*false\b", call):
                issues.append(f"{name} 未明確傳 focusEditor: false（{call[:80]}）")
    return len(issues) == 0, "; ".join(issues) if issues else "handleRightFileOpened & checkRefStillExists 皆傳 focusEditor: false"


def _path_ends_with(val: Any, suffix: str) -> bool:
    return isinstance(val, str) and val.endswith(suffix)


def _checked_has(row: dict[str, Any], needle: str) -> bool:
    items = row.get("refPopupCheckedItems")
    return isinstance(items, list) and any(isinstance(x, str) and needle in x for x in items)


def verify_s1_b1(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S1 (B1')：seq = [reftogglefocusweb, reftoggleopen=ref.cpp, f7key, f7key]"""
    if len(rows) != 4:
        return [("S1 步驟數等於 4", False, f"len={len(rows)}")]
    _, opened, closed, recalled = rows
    checks: list[tuple[str, bool, str]] = []

    open_diff = opened.get("diffDecorationCount")
    open_text = opened.get("refText")
    checks.append((
        "S1-1 開啟 ref.cpp 後 Swift 與 DOM 皆 active、refPopup 邊框＋勾選同步、diffDecorationCount > 0 且有 × 鈕",
        bool(
            opened.get("refActive") is True
            and opened.get("domActive") is True
            and opened.get("refPaneHidden") is False
            and opened.get("hasCloseButton") is True
            and _path_ends_with(opened.get("refFile"), "/ref.cpp")
            and _path_ends_with(opened.get("savedRefKey"), "/ref.cpp")
            and _path_ends_with(opened.get("lastRefKey"), "/ref.cpp")
            and opened.get("refPopupBorderActive") is True
            and opened.get("refPopupCloseEnabled") is True
            and _checked_has(opened, "ref.cpp")
            and isinstance(open_diff, int) and open_diff > 0
            and open_text == REF_CPP_TEXT
        ),
        f"refActive={opened.get('refActive')} domActive={opened.get('domActive')} border={opened.get('refPopupBorderActive')} checked={opened.get('refPopupCheckedItems')} diff={open_diff}",
    ))

    checks.append((
        "S1-2 第一次 F7 收合：Swift refActive=false／refFile=null／refKey=null、refPopup 邊框與勾選同步清空、DOM 隱藏且 diffDecorationCount=0（CSS 藏起必 FAIL）",
        bool(
            closed.get("refActive") is False
            and closed.get("domActive") is False
            and closed.get("refPaneHidden") is True
            and closed.get("refFile") is None
            and closed.get("savedRefKey") is None
            and _path_ends_with(closed.get("lastRefKey"), "/ref.cpp")
            and closed.get("refPopupBorderActive") is False
            and closed.get("refPopupCloseEnabled") is False
            and not _checked_has(closed, "ref.cpp")
            and _checked_has(closed, "關閉對照")
            and closed.get("diffDecorationCount") == 0
            and closed.get("monacoReceivedF7") == 0
        ),
        f"refActive={closed.get('refActive')} refFile={closed.get('refFile')} border={closed.get('refPopupBorderActive')} diff={closed.get('diffDecorationCount')} monacoF7={closed.get('monacoReceivedF7')}",
    ))

    checks.append((
        "S1-3 第二次 F7 叫回：對照文字與 diffDecorationCount 與收合前完全一致，且 Swift／refPopup／DOM 全部同步恢復",
        bool(
            recalled.get("refActive") is True
            and recalled.get("domActive") is True
            and recalled.get("refPaneHidden") is False
            and _path_ends_with(recalled.get("refFile"), "/ref.cpp")
            and _path_ends_with(recalled.get("savedRefKey"), "/ref.cpp")
            and recalled.get("refPopupBorderActive") is True
            and recalled.get("refPopupCloseEnabled") is True
            and _checked_has(recalled, "ref.cpp")
            and recalled.get("refText") == open_text
            and recalled.get("diffDecorationCount") == open_diff
            and recalled.get("monacoReceivedF7") == 0
        ),
        f"refTextMatch={recalled.get('refText') == open_text} diff={recalled.get('diffDecorationCount')} vs {open_diff} border={recalled.get('refPopupBorderActive')}",
    ))
    return checks


def verify_s2_b2(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S2 (B2')：seq = [reftogglefocusweb, reftoggleopen=ref.cpp, f7composing, f7repeat, reftogglefocusref, f7key, f7reverse]"""
    if len(rows) != 7:
        return [("S2 步驟數等於 7", False, f"len={len(rows)}")]
    _, _, comp, rep, focused_ref, f7_from_ref, rev = rows
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S2-1 組字中（compositionstart 追蹤＋isComposing/keyCode=229）按 F7 不攔截、範例欄維持開啟",
        bool(
            comp.get("composingDuring") is True
            and comp.get("composingAfter") is False
            and comp.get("ev1Prevented") is False
            and comp.get("ev2Prevented") is False
            and comp.get("refActive") is True
            and comp.get("domActive") is True
        ),
        f"during={comp.get('composingDuring')} after={comp.get('composingAfter')} ev1Prev={comp.get('ev1Prevented')} ev2Prev={comp.get('ev2Prevented')} refActive={comp.get('refActive')}",
    ))

    checks.append((
        "S2-2 F7 按住不放（ev.repeat===true）：事件被吞掉（defaultPrevented=true、Monaco 收不到 F7）且不觸發第二次 toggle（範例欄維持開啟）",
        bool(
            rep.get("evRepeat") is True
            and rep.get("defaultPrevented") is True
            and rep.get("monacoReceivedF7") == 0
            and rep.get("refActive") is True
            and rep.get("domActive") is True
        ),
        f"repeat={rep.get('evRepeat')} prevented={rep.get('defaultPrevented')} monacoF7={rep.get('monacoReceivedF7')} refActive={rep.get('refActive')}",
    ))

    checks.append((
        "S2-3 前置確認焦點確實在左邊 refEd（避免空轉）",
        bool(focused_ref.get("refFocus") is True and focused_ref.get("refActive") is True),
        f"refFocus={focused_ref.get('refFocus')} edFocus={focused_ref.get('edFocus')}",
    ))

    checks.append((
        "S2-4 refEd 有焦點時按 F7：Monaco 不收到 F7、範例欄收合且焦點回到右邊 ed（edFocus==true）",
        bool(
            f7_from_ref.get("dispatchedTarget") == "refEd"
            and f7_from_ref.get("monacoReceivedF7") == 0
            and f7_from_ref.get("refActive") is False
            and f7_from_ref.get("domActive") is False
            and f7_from_ref.get("refFocus") is False
            and f7_from_ref.get("edFocus") is True
        ),
        f"target={f7_from_ref.get('dispatchedTarget')} monacoF7={f7_from_ref.get('monacoReceivedF7')} refActive={f7_from_ref.get('refActive')} edFocus={f7_from_ref.get('edFocus')} refFocus={f7_from_ref.get('refFocus')}",
    ))

    checks.append((
        "S2-5 反向驗證：撤掉 capture 攔截後同一個 F7 事件確實到達 Monaco（reversedEdKeyDownF7Count >= 1）且未觸發 Swift 開關",
        bool(
            isinstance(rev.get("reversedEdKeyDownF7Count"), int)
            and rev["reversedEdKeyDownF7Count"] >= 1
            and rev.get("interceptRestored") is True
            and rev.get("refActive") is False
        ),
        f"reversedCount={rev.get('reversedEdKeyDownF7Count')} bindings={rev.get('monacoF7Bindings')} refActive={rev.get('refActive')}",
    ))
    return checks


def verify_s3_b3(rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S3 (B3)：seq = [reftogglefocusweb, reftoggleopen=ref.cpp, typetext=XYZ未存, reftogglestate, reftogglefocusref, refclosebtn, undo, reftogglestate]"""
    if len(rows) != 8:
        return [("S3 步驟數等於 8", False, f"len={len(rows)}")]
    before = rows[3]
    focused_ref = rows[4]
    after_x = rows[5]
    after_undo = rows[7]
    checks: list[tuple[str, bool, str]] = []

    text_before = before.get("editorText", "")
    token_before = before.get("editorToken", "")
    checks.append((
        "S3-1 前置確認：已開對照、右邊已輸入未存字 XYZ未存、焦點可切至左欄",
        bool(
            before.get("refActive") is True
            and isinstance(text_before, str) and "XYZ未存" in text_before
            and isinstance(token_before, str) and len(token_before) > 0
            and focused_ref.get("refFocus") is True
        ),
        f"hasTyped={'XYZ未存' in str(text_before)} token={token_before} refFocus={focused_ref.get('refFocus')}",
    ))

    checks.append((
        "S3-2 點範例欄右上 × 走同一關閉路徑：Swift／refPopup／DOM 同步關閉、lastRefKey 保留、右邊文字與 editorToken 不變、焦點回 ed",
        bool(
            after_x.get("buttonFound") is True
            and after_x.get("refActive") is False
            and after_x.get("domActive") is False
            and after_x.get("refPaneHidden") is True
            and after_x.get("savedRefKey") is None
            and _path_ends_with(after_x.get("lastRefKey"), "/ref.cpp")
            and after_x.get("refPopupBorderActive") is False
            and after_x.get("diffDecorationCount") == 0
            and after_x.get("editorText") == text_before
            and after_x.get("editorToken") == token_before
            and after_x.get("edFocus") is True
            and after_x.get("refFocus") is False
        ),
        f"btn={after_x.get('buttonFound')} refActive={after_x.get('refActive')} textSame={after_x.get('editorText') == text_before} tokenSame={after_x.get('editorToken') == token_before} edFocus={after_x.get('edFocus')}",
    ))

    text_after_undo = after_undo.get("editorText", "")
    checks.append((
        "S3-3 點 × 關閉後按 undo 仍能還原剛打的 XYZ未存（undo 堆疊未受影響且 editorToken 不變）",
        bool(
            after_undo.get("editorToken") == token_before
            and isinstance(text_after_undo, str)
            and "XYZ未存" not in text_after_undo
            and after_undo.get("refActive") is False
        ),
        f"tokenSame={after_undo.get('editorToken') == token_before} undoClearedTyped={'XYZ未存' not in str(text_after_undo)}",
    ))
    return checks


def verify_s4a_b4_folder(run1_rows: list[dict[str, Any]], run2_rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S4a (B4' 資料夾檔)：
    run1 = [reftogglefocusweb, reftoggleopen=ref.cpp, f7key]
    run2 = [reftogglestate, f7key]
    """
    if len(run1_rows) != 3 or len(run2_rows) != 2:
        return [("S4a 步驟數等於 3 + 2", False, f"run1={len(run1_rows)} run2={len(run2_rows)}")]
    r1_closed = run1_rows[2]
    r2_boot, r2_f7 = run2_rows
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S4a-1 第一次實例關閉 ref.cpp 後：refKey 已清、lastRefKey 保留 ref.cpp",
        bool(
            r1_closed.get("refActive") is False
            and r1_closed.get("savedRefKey") is None
            and _path_ends_with(r1_closed.get("lastRefKey"), "/ref.cpp")
        ),
        f"refActive={r1_closed.get('refActive')} saved={r1_closed.get('savedRefKey')} last={r1_closed.get('lastRefKey')}",
    ))

    checks.append((
        "S4a-2 重開隔離實例後：範例欄維持關閉（refActive==false、domActive==false、savedRefKey==null）",
        bool(
            r2_boot.get("refActive") is False
            and r2_boot.get("domActive") is False
            and r2_boot.get("refPaneHidden") is True
            and r2_boot.get("savedRefKey") is None
            and _path_ends_with(r2_boot.get("lastRefKey"), "/ref.cpp")
        ),
        f"refActive={r2_boot.get('refActive')} domActive={r2_boot.get('domActive')} saved={r2_boot.get('savedRefKey')} last={r2_boot.get('lastRefKey')}",
    ))

    checks.append((
        "S4a-3 重開後按 F7 成功叫回上次資料夾範例檔 ref.cpp",
        bool(
            r2_f7.get("refActive") is True
            and r2_f7.get("domActive") is True
            and _path_ends_with(r2_f7.get("refFile"), "/ref.cpp")
            and r2_f7.get("refText") == REF_CPP_TEXT
            and r2_f7.get("refPopupBorderActive") is True
        ),
        f"refActive={r2_f7.get('refActive')} refFile={r2_f7.get('refFile')} textMatch={r2_f7.get('refText') == REF_CPP_TEXT}",
    ))
    return checks


def verify_s4b_b4_clipboard(run1_rows: list[dict[str, Any]], run2_rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S4b (B4' 剪貼簿範本)：
    run1 = [reftogglefocusweb, reftogglepaste=<pb>, f7key, f7key, f7key]
    run2 = [reftogglestate, f7key]
    """
    if len(run1_rows) != 5 or len(run2_rows) != 2:
        return [("S4b 步驟數等於 5 + 2", False, f"run1={len(run1_rows)} run2={len(run2_rows)}")]
    _, pasted, closed1, recalled_same, closed2 = run1_rows
    r2_boot, r2_f7 = run2_rows
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S4b-1 同行程貼上剪貼簿範本 → F7 關閉 → F7 叫回成功，且不寫入 refKey／lastRefKey",
        bool(
            pasted.get("refActive") is True
            and pasted.get("refFromClipboard") is True
            and pasted.get("refText") == CLIP_REF_TEXT
            and pasted.get("savedRefKey") is None
            and pasted.get("lastRefKey") is None
            and closed1.get("refActive") is False
            and closed1.get("hasLastClipboard") is True
            and recalled_same.get("refActive") is True
            and recalled_same.get("refFromClipboard") is True
            and recalled_same.get("refText") == CLIP_REF_TEXT
            and closed2.get("refActive") is False
        ),
        f"pasted={pasted.get('refFromClipboard')} recalled={recalled_same.get('refActive')} textMatch={recalled_same.get('refText') == CLIP_REF_TEXT}",
    ))

    checks.append((
        "S4b-2 重開隔離實例後：範例欄維持關閉，按 F7 叫不回且狀態列顯示「沒有範例可叫回」",
        bool(
            r2_boot.get("refActive") is False
            and r2_boot.get("hasLastClipboard") is False
            and r2_boot.get("lastRefKey") is None
            and r2_f7.get("refActive") is False
            and r2_f7.get("domActive") is False
            and isinstance(r2_f7.get("status"), str)
            and "沒有範例可叫回" in r2_f7["status"]
        ),
        f"bootActive={r2_boot.get('refActive')} f7Active={r2_f7.get('refActive')} status={r2_f7.get('status')}",
    ))
    return checks


def verify_s5_deleted_ref_recall(run1_rows: list[dict[str, Any]], run2_rows: list[dict[str, Any]]) -> list[tuple[str, bool, str]]:
    """S5（關閉後刪資料夾範本檔，再按 F7 叫回）：
    run1 = [reftogglefocusweb, reftoggleopen=ref.cpp, f7key]
    （中間由 Python 刪除隔離暫存專案資料夾內的 ref.cpp）
    run2 = [reftogglestate, f7key, f7key]
    """
    if len(run1_rows) != 3 or len(run2_rows) != 3:
        return [("S5 步驟數等於 3 + 3", False, f"run1={len(run1_rows)} run2={len(run2_rows)}")]
    r1_closed = run1_rows[2]
    r2_boot, r2_f7_missing, r2_f7_empty = run2_rows
    checks: list[tuple[str, bool, str]] = []

    checks.append((
        "S5-1 第一次實例關閉 ref.cpp 後：refActive=false、savedRefKey=null、lastRefKey 保留 ref.cpp",
        bool(
            r1_closed.get("refActive") is False
            and r1_closed.get("savedRefKey") is None
            and _path_ends_with(r1_closed.get("lastRefKey"), "/ref.cpp")
        ),
        f"refActive={r1_closed.get('refActive')} saved={r1_closed.get('savedRefKey')} last={r1_closed.get('lastRefKey')}",
    ))

    checks.append((
        "S5-2 刪除暫存 ref.cpp 後重開：啟動維持關閉、lastRefKey 尚未被叫回前仍保留 ref.cpp",
        bool(
            r2_boot.get("refActive") is False
            and r2_boot.get("domActive") is False
            and r2_boot.get("savedRefKey") is None
            and _path_ends_with(r2_boot.get("lastRefKey"), "/ref.cpp")
        ),
        f"refActive={r2_boot.get('refActive')} last={r2_boot.get('lastRefKey')}",
    ))

    checks.append((
        "S5-3 刪檔後第一次按 F7：狀態列顯示「找不到範本檔，無法開啟對照」、lastRefKey 被清且 refActive 仍 false",
        bool(
            r2_f7_missing.get("refActive") is False
            and r2_f7_missing.get("domActive") is False
            and r2_f7_missing.get("refPaneHidden") is True
            and r2_f7_missing.get("savedRefKey") is None
            and r2_f7_missing.get("lastRefKey") is None
            and r2_f7_missing.get("refPopupBorderActive") is False
            and isinstance(r2_f7_missing.get("status"), str)
            and "找不到範本檔，無法開啟對照" in r2_f7_missing["status"]
        ),
        f"refActive={r2_f7_missing.get('refActive')} last={r2_f7_missing.get('lastRefKey')} status={r2_f7_missing.get('status')}",
    ))

    checks.append((
        "S5-4 緊接著再按 F7：因 lastRefKey 已清，狀態列顯示「沒有範例可叫回」且 refActive 仍 false",
        bool(
            r2_f7_empty.get("refActive") is False
            and r2_f7_empty.get("domActive") is False
            and r2_f7_empty.get("lastRefKey") is None
            and isinstance(r2_f7_empty.get("status"), str)
            and "沒有範例可叫回" in r2_f7_empty["status"]
        ),
        f"refActive={r2_f7_empty.get('refActive')} last={r2_f7_empty.get('lastRefKey')} status={r2_f7_empty.get('status')}",
    ))
    return checks


def run_control_group(rec: Recorder) -> None:
    """對照組：好樣本全通過，所有壞樣本變異皆須被對應驗證函式判 FAIL。"""
    def base_row(**kw: Any) -> dict[str, Any]:
        r: dict[str, Any] = {
            "refActive": True,
            "domActive": True,
            "refPaneHidden": False,
            "hasCloseButton": True,
            "refFile": "/tmp/p/ref.cpp",
            "refFromClipboard": False,
            "savedRefKey": "/tmp/p/ref.cpp",
            "lastRefKey": "/tmp/p/ref.cpp",
            "hasLastClipboard": False,
            "refPopupBorderActive": True,
            "refPopupCloseEnabled": True,
            "refPopupCheckedItems": ["ref.cpp"],
            "refText": REF_CPP_TEXT,
            "diffDecorationCount": 3,
            "monacoReceivedF7": 0,
            "edFocus": True,
            "refFocus": False,
            "editorText": MAIN_CPP_TEXT,
            "editorToken": "tok-1",
            "status": "已開啟對照：ref.cpp",
        }
        r.update(kw)
        return r

    # 好樣本
    good_s1 = [
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey=None, refPopupBorderActive=False, refPopupCloseEnabled=False, refPopupCheckedItems=["關閉對照"], refText="", diffDecorationCount=0),
        base_row(),
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, refPopupBorderActive=False, refPopupCloseEnabled=False, refPopupCheckedItems=["關閉對照"], refText="", diffDecorationCount=0, monacoReceivedF7=0),
        base_row(monacoReceivedF7=0),
    ]
    good_s2 = [
        base_row(refActive=False),
        base_row(),
        base_row(composingDuring=True, composingAfter=False, ev1Prevented=False, ev2Prevented=False, refActive=True, domActive=True),
        base_row(evRepeat=True, defaultPrevented=True, monacoReceivedF7=0, refActive=True, domActive=True),
        base_row(refFocus=True, edFocus=False),
        base_row(dispatchedTarget="refEd", monacoReceivedF7=0, refActive=False, domActive=False, refPaneHidden=True, refFocus=False, edFocus=True),
        base_row(reversedEdKeyDownF7Count=1, monacoF7Bindings=["editor.action.accessibleDiffViewer.next"], interceptRestored=True, refActive=False),
    ]
    typed_text = MAIN_CPP_TEXT + "XYZ未存"
    good_s3 = [
        base_row(refActive=False),
        base_row(),
        base_row(editorText=typed_text),
        base_row(editorText=typed_text, editorToken="tok-1"),
        base_row(editorText=typed_text, editorToken="tok-1", refFocus=True, edFocus=False),
        base_row(buttonFound=True, refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, refPopupBorderActive=False, refPopupCloseEnabled=False, refPopupCheckedItems=["關閉對照"], diffDecorationCount=0, editorText=typed_text, editorToken="tok-1", edFocus=True, refFocus=False),
        base_row(refActive=False, editorText=MAIN_CPP_TEXT, editorToken="tok-1"),
        base_row(refActive=False, editorText=MAIN_CPP_TEXT, editorToken="tok-1"),
    ]
    good_s4a_1 = [
        base_row(refActive=False),
        base_row(),
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey="/tmp/p/ref.cpp"),
    ]
    good_s4a_2 = [
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey="/tmp/p/ref.cpp"),
        base_row(refActive=True, domActive=True, refFile="/tmp/p/ref.cpp", refText=REF_CPP_TEXT, refPopupBorderActive=True),
    ]
    good_s4b_1 = [
        base_row(refActive=False),
        base_row(refActive=True, refFromClipboard=True, refFile=None, savedRefKey=None, lastRefKey=None, hasLastClipboard=True, refText=CLIP_REF_TEXT),
        base_row(refActive=False, refFromClipboard=False, refFile=None, savedRefKey=None, lastRefKey=None, hasLastClipboard=True),
        base_row(refActive=True, refFromClipboard=True, refFile=None, savedRefKey=None, lastRefKey=None, hasLastClipboard=True, refText=CLIP_REF_TEXT),
        base_row(refActive=False, refFromClipboard=False, refFile=None, savedRefKey=None, lastRefKey=None, hasLastClipboard=True),
    ]
    good_s4b_2 = [
        base_row(refActive=False, domActive=False, refFile=None, savedRefKey=None, lastRefKey=None, hasLastClipboard=False),
        base_row(refActive=False, domActive=False, refFile=None, savedRefKey=None, lastRefKey=None, hasLastClipboard=False, status="沒有範例可叫回"),
    ]
    good_s5_1 = [
        base_row(refActive=False),
        base_row(),
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey="/tmp/p/ref.cpp"),
    ]
    good_s5_2 = [
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey="/tmp/p/ref.cpp"),
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey=None, refPopupBorderActive=False, status="找不到範本檔，無法開啟對照"),
        base_row(refActive=False, domActive=False, refPaneHidden=True, refFile=None, savedRefKey=None, lastRefKey=None, refPopupBorderActive=False, status="沒有範例可叫回"),
    ]

    good_b5_text = "- **F7**：程式碼區的範例欄開關；關掉後再按一次叫回上一份範例（右上角 × 也能關）\n"
    good_html_sample = (
        '<div id="ref-header"><span id="ref-title"></span><button id="ref-close" type="button">×</button></div>\n'
        "window.addEventListener('compositionstart', () => {}, true);\n"
        "window.addEventListener('compositionend', () => {}, true);\n"
        "window.addEventListener('keydown', (ev) => {\n"
        + ("  // padding\n" * 60)
        + "  if (!logic.shouldInterceptF7Key(ev, imeComposing)) return;\n"
        "  ev.preventDefault();\n"
        "  ev.stopPropagation();\n"
        "  if (ev.repeat) return;\n"
        "  post({ type: 'toggleRef' });\n"
        "}, true);\n"
        "refCloseBtn.addEventListener('click', (ev) => { post({ type: 'closeRef' }); });\n"
    )
    good_swift_guard_sample = (
        "    private func handleRefToggleTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {\n"
        "        guard Self.isRefToggleTestAction(act) else { return false }\n"
        "        if Self.isRefToggleWriteAction(act) && !Self.layoutBHookAllowed(args: ProcessInfo.processInfo.arguments) {\n"
        "            return true\n"
        "        }\n"
        + ("        // padding\n" * 80)
        + '        if act.hasPrefix("reftoggleopen=") { return true }\n'
        '        if act == "reftogglepaste" { return true }\n'
        '        if act.hasPrefix("reftoggleopenright=") { return true }\n'
        "        switch act {\n"
        '        case "reftoggleclose", "reftogglefocusweb", "reftogglefocusref", "f7key", "f7composing", "f7repeat", "f7reverse", "refclosebtn":\n'
        "            return true\n"
        "        default: return false\n"
        "        }\n"
        "    }\n"
        "    private func nextFunc() {}\n"
    )
    good_swift_passive_sample = (
        "    private func handleRightFileOpened(_ path: String) {\n"
        '        closeRef(clearSaved: true, statusMessage: "x", focusEditor: false)\n'
        "    }\n"
        "    func checkRefStillExists() {\n"
        '        closeRef(clearSaved: true, statusMessage: "y", focusEditor: false, clearLastMemory: true)\n'
        "    }\n"
        "    private func throttledCheckRefExists() {}\n"
    )

    all_good = (
        all(ok for _, ok, _ in verify_s1_b1(good_s1))
        and all(ok for _, ok, _ in verify_s2_b2(good_s2))
        and all(ok for _, ok, _ in verify_s3_b3(good_s3))
        and all(ok for _, ok, _ in verify_s4a_b4_folder(good_s4a_1, good_s4a_2))
        and all(ok for _, ok, _ in verify_s4b_b4_clipboard(good_s4b_1, good_s4b_2))
        and all(ok for _, ok, _ in verify_s5_deleted_ref_recall(good_s5_1, good_s5_2))
        and help_text_documents_f7_example(good_b5_text)
        and verify_editor_html_structure(good_html_sample)[0]
        and verify_ref_toggle_hook_guard(good_swift_guard_sample)[0]
        and verify_passive_close_ref_no_focus(good_swift_passive_sample)[0]
        and verify_pasteboard_write_count_runs([("s1", {"ok": True, "count": 0}, {"ok": True, "count": 0})])[0]
    )
    rec.check("[對照組] 完整好樣本通過全部 S1–S5、B5 與靜態驗證", all_good)

    def mut(src: Any, fn) -> Any:
        c = copy.deepcopy(src)
        fn(c)
        return c

    bad_swift_before_guard = (
        "    private func handleRefToggleTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {\n"
        '        if act.hasPrefix("reftoggleopen=") { return true }\n'
        "        if Self.isRefToggleWriteAction(act) && !Self.layoutBHookAllowed(args: []) { return true }\n"
        '        if act == "reftogglepaste" { return true }\n'
        '        if act.hasPrefix("reftoggleopenright=") { return true }\n'
        "        switch act {\n"
        '        case "reftoggleclose", "reftogglefocusweb", "reftogglefocusref", "f7key", "f7composing", "f7repeat", "f7reverse", "refclosebtn": return true\n'
        "        default: return false\n"
        "        }\n"
        "    }\n"
    )
    bad_swift_no_write_pred = good_swift_guard_sample.replace("Self.isRefToggleWriteAction(act) && ", "")
    bad_swift_guard_after_switch = (
        "    private func handleRefToggleTestAction(_ act: String, _ done: @escaping (String) -> Void) -> Bool {\n"
        "        switch act {\n"
        '        case "f7key": return true\n'
        "        default: break\n"
        "        }\n"
        "        if Self.isRefToggleWriteAction(act) && !Self.layoutBHookAllowed(args: []) { return true }\n"
        "        return false\n"
        "    }\n"
    )
    bad_swift_passive_focus = good_swift_passive_sample.replace("focusEditor: false, clearLastMemory: true", "focusEditor: isFocusInsideCodeLabView(), clearLastMemory: true")
    bad_swift_passive_omitted = good_swift_passive_sample.replace(', focusEditor: false)', ')')
    bad_html_no_repeat = good_html_sample.replace("  if (ev.repeat) return;\n", "")
    bad_html_no_capture = good_html_sample.replace("}, true);\nrefCloseBtn", "}, false);\nrefCloseBtn")

    bad_cases: list[tuple[str, bool]] = [
        ("S1 假實作只用 CSS 藏起（Swift refActive 仍 true）", all(ok for _, ok, _ in verify_s1_b1(mut(good_s1, lambda r: r[2].update({"refActive": True}))))),
        ("S1 收合後 refPopup 邊框沒同步消掉", all(ok for _, ok, _ in verify_s1_b1(mut(good_s1, lambda r: r[2].update({"refPopupBorderActive": True}))))),
        ("S1 收合後 diffDecorationCount 沒歸零", all(ok for _, ok, _ in verify_s1_b1(mut(good_s1, lambda r: r[2].update({"diffDecorationCount": 3}))))),
        ("S1 叫回後 diffDecorationCount 不符", all(ok for _, ok, _ in verify_s1_b1(mut(good_s1, lambda r: r[3].update({"diffDecorationCount": 1}))))),
        ("S2 組字中 F7 被誤攔", all(ok for _, ok, _ in verify_s2_b2(mut(good_s2, lambda r: r[2].update({"refActive": False, "ev1Prevented": True}))))),
        ("S2 auto-repeat 觸發第二次 toggle（refActive 變 false）", all(ok for _, ok, _ in verify_s2_b2(mut(good_s2, lambda r: r[3].update({"refActive": False}))))),
        ("S2 auto-repeat 事件沒吞掉（defaultPrevented=false）", all(ok for _, ok, _ in verify_s2_b2(mut(good_s2, lambda r: r[3].update({"defaultPrevented": False}))))),
        ("S2 refEd 按 F7 焦點沒回 ed", all(ok for _, ok, _ in verify_s2_b2(mut(good_s2, lambda r: r[5].update({"edFocus": False}))))),
        ("S2 有攔截時 Monaco 仍收到 F7", all(ok for _, ok, _ in verify_s2_b2(mut(good_s2, lambda r: r[5].update({"monacoReceivedF7": 1}))))),
        ("S2 反向驗證撤攔截仍未到達 Monaco", all(ok for _, ok, _ in verify_s2_b2(mut(good_s2, lambda r: r[6].update({"reversedEdKeyDownF7Count": 0}))))),
        ("S3 點 × 改變 editorToken", all(ok for _, ok, _ in verify_s3_b3(mut(good_s3, lambda r: r[5].update({"editorToken": "tok-2"}))))),
        ("S3 點 × 沒把焦點回 ed", all(ok for _, ok, _ in verify_s3_b3(mut(good_s3, lambda r: r[5].update({"edFocus": False}))))),
        ("S3 點 × 後 undo 沒還原未存字", all(ok for _, ok, _ in verify_s3_b3(mut(good_s3, lambda r: r[7].update({"editorText": typed_text}))))),
        ("S4a 重開後範例欄被自動打開", all(ok for _, ok, _ in verify_s4a_b4_folder(good_s4a_1, mut(good_s4a_2, lambda r: r[0].update({"refActive": True}))))),
        ("S4a 重開後按 F7 沒叫回 ref.cpp", all(ok for _, ok, _ in verify_s4a_b4_folder(good_s4a_1, mut(good_s4a_2, lambda r: r[1].update({"refActive": False}))))),
        ("S4b 同行程剪貼簿 F7 叫不回", all(ok for _, ok, _ in verify_s4b_b4_clipboard(mut(good_s4b_1, lambda r: r[3].update({"refActive": False})), good_s4b_2))),
        ("S4b 重開後剪貼簿沒顯示「沒有範例可叫回」", all(ok for _, ok, _ in verify_s4b_b4_clipboard(good_s4b_1, mut(good_s4b_2, lambda r: r[1].update({"status": ""}))))),
        ("S5 刪檔後第一次 F7 沒有清掉 lastRefKey", all(ok for _, ok, _ in verify_s5_deleted_ref_recall(good_s5_1, mut(good_s5_2, lambda r: r[1].update({"lastRefKey": "/tmp/p/ref.cpp"}))))),
        ("S5 刪檔後第一次 F7 沒顯示「找不到範本檔，無法開啟對照」", all(ok for _, ok, _ in verify_s5_deleted_ref_recall(good_s5_1, mut(good_s5_2, lambda r: r[1].update({"status": ""}))))),
        ("S5 刪檔後第一次 F7 refActive 錯誤為 true", all(ok for _, ok, _ in verify_s5_deleted_ref_recall(good_s5_1, mut(good_s5_2, lambda r: r[1].update({"refActive": True}))))),
        ("S5 刪檔後第二次 F7 沒顯示「沒有範例可叫回」", all(ok for _, ok, _ in verify_s5_deleted_ref_recall(good_s5_1, mut(good_s5_2, lambda r: r[2].update({"status": "找不到範本檔，無法開啟對照"}))))),
        ("B5 舊版說明 F7 行是「目前未分配」", help_text_documents_f7_example("- **F7**：目前未分配\n- **F8**：目前未分配\n")),
        ("B5 F7 與「範例」不在同一行", help_text_documents_f7_example("- **F7**：目前未分配\n其他行提到範例二字\n")),
        ("靜態：寫入掛鉤分支寫在 layoutBHookAllowed 守門之前", verify_ref_toggle_hook_guard(bad_swift_before_guard)[0]),
        ("靜態：守門未引用 isRefToggleWriteAction", verify_ref_toggle_hook_guard(bad_swift_no_write_pred)[0]),
        ("靜態：守門寫在 switch act 之後", verify_ref_toggle_hook_guard(bad_swift_guard_after_switch)[0]),
        ("靜態：checkRefStillExists 傳 isFocusInsideCodeLabView() 而非 false", verify_passive_close_ref_no_focus(bad_swift_passive_focus)[0]),
        ("靜態：handleRightFileOpened 省略 focusEditor: false", verify_passive_close_ref_no_focus(bad_swift_passive_omitted)[0]),
        ("靜態：editor.html capture keydown 缺 ev.repeat 保護", verify_editor_html_structure(bad_html_no_repeat)[0]),
        ("靜態：editor.html keydown 監聽非 capture 階段", verify_editor_html_structure(bad_html_no_capture)[0]),
        ("剪貼簿掛鉤：寫入次數差值不為 0（after-before=1）", verify_pasteboard_write_count_runs([("s1", {"ok": True, "count": 0}, {"ok": True, "count": 1, "lastSource": "Test.swift:1"})])[0]),
        ("剪貼簿掛鉤：無 --state-dir 回傳 ok=false 拒絕", verify_pasteboard_write_count_runs([("s1", {"ok": False, "error": "需要 --state-dir"}, {"ok": True, "count": 0})])[0]),
        ("剪貼簿掛鉤：缺 count 欄位不得 fallback 成 0", verify_pasteboard_write_count_runs([("s1", {"ok": True}, {"ok": True, "count": 0})])[0]),
        ("剪貼簿掛鉤：逾時／空字串／None 不得 fallback 成 0", verify_pasteboard_write_count_runs([("s1", "", None)])[0]),
        ("剪貼簿掛鉤：非合法 JSON 回應", verify_pasteboard_write_count_runs([("s1", "{bad-json", {"ok": True, "count": 0})])[0]),
        ("剪貼簿掛鉤：count 為布林值（False）而非整數", verify_pasteboard_write_count_runs([("s1", {"ok": True, "count": False}, {"ok": True, "count": 0})])[0]),
    ]
    caught = [name for name, passed in bad_cases if not passed]
    leaked = [name for name, passed in bad_cases if passed]
    rec.check(
        f"[對照組] {len(bad_cases)} 種壞樣本變異全數被判 FAIL",
        len(leaked) == 0,
        f"caught={len(caught)}/{len(bad_cases)}" + (f" leaked={leaked}" if leaked else ""),
    )


def run_swift_unit_tests(repo: pathlib.Path, rec: Recorder) -> None:
    script = repo / "scripts" / "swift-test.sh"
    if not script.is_file():
        rec.check("[單測] scripts/swift-test.sh 存在", False, str(script))
        return
    proc = subprocess.run(
        ["/bin/bash", str(script), "--filter", "CodeLabRefToggleTests"],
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
        "[單測] CodeLabRefToggleTests 通過（Executed >= 12 且 0 failures）",
        proc.returncode == 0 and executed >= 12 and failures == 0,
        f"rc={proc.returncode} executed={executed} failures={failures}",
    )


def run_js_logic_and_static_checks(repo: pathlib.Path, exam_app: pathlib.Path, rec: Recorder) -> None:
    html_path = repo / "Resources" / "codelab" / "editor.html"
    swift_path = repo / "Sources" / "Workbench" / "CodeLab.swift"
    html = html_path.read_text(encoding="utf-8")
    swift_src = swift_path.read_text(encoding="utf-8")

    # 1. Node 跑 editor.html 內的純邏輯 shouldInterceptF7Key 與真實 capture keydown handler（含 ev.repeat）
    f7_call_src, _ = extract_f7_keydown_call(html)
    node_code = r"""
const fs = require('fs');
const vm = require('vm');
const html = fs.readFileSync(process.argv[1], 'utf8');
const keydownCall = process.argv[2] || '';
const m = html.match(/<script id="codelab-logic">([\s\S]*?)<\/script>/);
if (!m) { console.error('missing codelab-logic'); process.exit(2); }
const ctx = { globalThis: {} };
ctx.window = ctx.globalThis;
vm.createContext(ctx);
vm.runInContext(m[1], ctx);
const logic = ctx.globalThis.__codenvCodelabLogic;
if (!logic || typeof logic.shouldInterceptF7Key !== 'function') {
  console.error('missing shouldInterceptF7Key');
  process.exit(3);
}
const cases = [
  ['bare F7 by key', { key: 'F7', keyCode: 118 }, false, true],
  ['bare F7 by keyCode only', { key: 'Unidentified', keyCode: 118 }, false, true],
  ['repeat F7 still intercepted by predicate', { key: 'F7', keyCode: 118, repeat: true }, false, true],
  ['composing flag true', { key: 'F7', keyCode: 118 }, true, false],
  ['ev.isComposing true', { key: 'F7', keyCode: 118, isComposing: true }, false, false],
  ['IME keyCode 229', { key: 'F7', keyCode: 229 }, false, false],
  ['Escape untouched', { key: 'Escape', keyCode: 27 }, false, false],
  ['Cmd+F7 untouched', { key: 'F7', keyCode: 118, metaKey: true }, false, false],
  ['Ctrl+F7 untouched', { key: 'F7', keyCode: 118, ctrlKey: true }, false, false],
  ['Alt+F7 untouched', { key: 'F7', keyCode: 118, altKey: true }, false, false],
  ['Shift+F7 untouched', { key: 'F7', keyCode: 118, shiftKey: true }, false, false],
];
const bad = [];
for (const [name, ev, comp, want] of cases) {
  const got = logic.shouldInterceptF7Key(ev, comp);
  if (got !== want) bad.push(`${name}: got=${got} want=${want}`);
}
if (!keydownCall) {
  bad.push('missing extracted capture keydown handler');
} else {
  const registered = [];
  const posts = [];
  ctx.logic = logic;
  ctx.f7InterceptDisabledForTest = false;
  ctx.imeComposing = false;
  ctx.post = (o) => posts.push(o);
  ctx.window.addEventListener = (type, fn, capture) => registered.push({ type, fn, capture });
  vm.runInContext(keydownCall, ctx);
  if (registered.length !== 1 || registered[0].type !== 'keydown' || registered[0].capture !== true) {
    bad.push(`unexpected listener registration: ${registered.length}`);
  } else {
    const handler = registered[0].fn;
    const mkEv = (extra) => {
      const e = Object.assign({
        key: 'F7', code: 'F7', keyCode: 118, repeat: false,
        prevented: false, stopped: false, immediateStopped: false,
        preventDefault() { this.prevented = true; },
        stopPropagation() { this.stopped = true; },
        stopImmediatePropagation() { this.immediateStopped = true; },
      }, extra);
      return e;
    };
    const e1 = mkEv({ repeat: false });
    handler(e1);
    if (!e1.prevented || !e1.stopped || !e1.immediateStopped || posts.length !== 1 || posts[0].type !== 'toggleRef') {
      bad.push(`first F7 failed: prev=${e1.prevented} stop=${e1.stopped} imm=${e1.immediateStopped} posts=${posts.length}`);
    }
    const e2 = mkEv({ repeat: true });
    handler(e2);
    if (!e2.prevented || !e2.stopped || !e2.immediateStopped || posts.length !== 1) {
      bad.push(`repeat F7 should swallow without second toggle: prev=${e2.prevented} stop=${e2.stopped} imm=${e2.immediateStopped} posts=${posts.length}`);
    }
    const e3 = mkEv({ repeat: true });
    handler(e3);
    if (posts.length !== 1) {
      bad.push(`second repeat F7 toggled again: posts=${posts.length}`);
    }
    ctx.imeComposing = true;
    const e4 = mkEv({ repeat: false });
    handler(e4);
    if (e4.prevented || posts.length !== 1) {
      bad.push(`composing F7 should pass through: prev=${e4.prevented} posts=${posts.length}`);
    }
  }
}
if (bad.length) { console.error(bad.join('; ')); process.exit(4); }
console.log('OK ' + cases.length + '+repeatHandler');
"""
    node_proc = subprocess.run(
        ["node", "-e", node_code, str(html_path), f7_call_src or ""],
        capture_output=True,
        text=True,
        timeout=20,
        check=False,
    )
    rec.check(
        "[JS純邏輯] editor.html shouldInterceptF7Key 與 capture keydown handler（裸 F7／repeat 吞掉不重觸／組字／Esc／修飾鍵）",
        node_proc.returncode == 0,
        (node_proc.stdout or node_proc.stderr).strip(),
    )

    # 2. editor.html 結構檢查（完整區塊解析，無固定字元窗口）
    html_ok, html_detail = verify_editor_html_structure(html)
    rec.check(
        "[靜態] editor.html 具 #ref-close 鈕、完整 capture F7 攔截（含 ev.repeat 保護）、組字監聽與 closeRef post",
        html_ok,
        html_detail,
    )

    # 3. CodeLab.swift 寫入掛鉤保護檢查（完整 handleRefToggleTestAction 函式範圍）
    guard_ok, guard_detail = verify_ref_toggle_hook_guard(swift_src)
    rec.check(
        "[靜態] CodeLab.swift 完整 handleRefToggleTestAction 寫入掛鉤皆在 isRefToggleWriteAction + Self.layoutBHookAllowed 守門之後",
        guard_ok,
        guard_detail,
    )

    # 4. CodeLab.swift 被動關閉不搶焦點檢查
    passive_ok, passive_detail = verify_passive_close_ref_no_focus(swift_src)
    rec.check(
        "[靜態] CodeLab.swift handleRightFileOpened 與 checkRefStillExists 被動關閉明確傳 focusEditor: false",
        passive_ok,
        passive_detail,
    )

    # 5. B5：F1 說明文字含 F7 且同一行有「範例」（Help.swift 從 Resources/help/*.md 載入）
    help_dirs = [repo / "Resources" / "help"]
    bundle_help = exam_app / "Contents" / "Resources" / "help"
    if bundle_help.is_dir():
        help_dirs.append(bundle_help)
    b5_hits: list[str] = []
    b5_checked: list[str] = []
    for hdir in help_dirs:
        if not hdir.is_dir():
            continue
        for md in sorted(hdir.glob("*.md")):
            b5_checked.append(str(md.name))
            text = md.read_text(encoding="utf-8", errors="replace")
            if help_text_documents_f7_example(text):
                b5_hits.append(str(md))
    rec.check(
        "[B5] F1 說明文件（Resources/help/*.md）含 F7 且同一行出現「範例」說明",
        len(b5_hits) > 0,
        f"checked={len(b5_checked)} hits={b5_hits[:3]}",
    )


def main() -> int:
    if len(sys.argv) < 3:
        print("用法：codelab-f7-probe.py <CASE_ID> <REPO_ROOT>", file=sys.stderr)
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
    base_tmp = TEMP_ROOT / f"codelab-f7-{marker}"
    base_tmp.mkdir(parents=True, exist_ok=True)

    pb = PasteboardHelper()
    general_pb_before = pb.general_change_count()
    pb_name = f"codenv-test-f7-{marker}"

    used_state_dirs: list[pathlib.Path] = []
    used_suites: set[str] = set()
    pb_runs: list[tuple[str, Any, Any]] = []
    scenarios_ok = 0

    try:
        print(f"=== {case_id} CodeLab ②b F7 開關範例與範例欄 ×（marker={marker}）===", flush=True)

        # A/B/C/D：單測、JS 純邏輯、靜態與 B5
        run_swift_unit_tests(repo, rec)
        run_js_logic_and_static_checks(repo, exam_app, rec)
        run_control_group(rec)

        # ── S1 (B1') ──
        s1_state = base_tmp / "s1-state"
        s1_proj = base_tmp / "s1-proj"
        prepare_project_files(s1_proj)
        write_codelab_state(s1_state, s1_proj)
        used_state_dirs.append(s1_state)
        used_suites.add(compute_test_suite_name(exam_app, s1_state))
        ok1, rows1, err1 = run_seq_app(
            exam_app,
            s1_state,
            ["reftogglefocusweb", "reftoggleopen=ref.cpp", "f7key", "f7key"],
            base_tmp / "s1-out.ndjson",
            pb_runs=pb_runs,
        )
        if not ok1:
            rec.check("S1 (B1') 實機探針執行完成", False, err1)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s1_b1(rows1):
                rec.check(label, passed, detail)

        # ── S2 (B2') ──
        s2_state = base_tmp / "s2-state"
        s2_proj = base_tmp / "s2-proj"
        prepare_project_files(s2_proj)
        write_codelab_state(s2_state, s2_proj)
        used_state_dirs.append(s2_state)
        used_suites.add(compute_test_suite_name(exam_app, s2_state))
        ok2, rows2, err2 = run_seq_app(
            exam_app,
            s2_state,
            ["reftogglefocusweb", "reftoggleopen=ref.cpp", "f7composing", "f7repeat", "reftogglefocusref", "f7key", "f7reverse"],
            base_tmp / "s2-out.ndjson",
            pb_runs=pb_runs,
        )
        if not ok2:
            rec.check("S2 (B2') 實機探針執行完成", False, err2)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s2_b2(rows2):
                rec.check(label, passed, detail)

        # ── S3 (B3) ──
        s3_state = base_tmp / "s3-state"
        s3_proj = base_tmp / "s3-proj"
        prepare_project_files(s3_proj)
        write_codelab_state(s3_state, s3_proj)
        used_state_dirs.append(s3_state)
        used_suites.add(compute_test_suite_name(exam_app, s3_state))
        ok3, rows3, err3 = run_seq_app(
            exam_app,
            s3_state,
            [
                "reftogglefocusweb",
                "reftoggleopen=ref.cpp",
                "typetext=XYZ未存",
                "reftogglestate",
                "reftogglefocusref",
                "refclosebtn",
                "undo",
                "reftogglestate",
            ],
            base_tmp / "s3-out.ndjson",
            pb_runs=pb_runs,
        )
        if not ok3:
            rec.check("S3 (B3) 實機探針執行完成", False, err3)
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s3_b3(rows3):
                rec.check(label, passed, detail)

        # ── S4a (B4' 資料夾檔跨重開) ──
        s4a_state = base_tmp / "s4a-state"
        s4a_proj = base_tmp / "s4a-proj"
        prepare_project_files(s4a_proj)
        write_codelab_state(s4a_state, s4a_proj)
        used_state_dirs.append(s4a_state)
        used_suites.add(compute_test_suite_name(exam_app, s4a_state))
        ok4a_1, rows4a_1, err4a_1 = run_seq_app(
            exam_app,
            s4a_state,
            ["reftogglefocusweb", "reftoggleopen=ref.cpp", "f7key"],
            base_tmp / "s4a-run1.ndjson",
            pb_runs=pb_runs,
        )
        ok4a_2, rows4a_2, err4a_2 = (False, [], "run1 失敗跳過")
        if ok4a_1:
            ok4a_2, rows4a_2, err4a_2 = run_seq_app(
                exam_app,
                s4a_state,
                ["reftogglestate", "f7key"],
                base_tmp / "s4a-run2.ndjson",
                pb_runs=pb_runs,
            )
        if not (ok4a_1 and ok4a_2):
            rec.check("S4a (B4' 資料夾跨重開) 實機探針執行完成", False, f"run1={err4a_1} run2={err4a_2}")
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s4a_b4_folder(rows4a_1, rows4a_2):
                rec.check(label, passed, detail)

        # ── S4b (B4' 剪貼簿範本同行程 vs 跨重開) ──
        s4b_state = base_tmp / "s4b-state"
        s4b_proj = base_tmp / "s4b-proj"
        prepare_project_files(s4b_proj)
        write_codelab_state(s4b_state, s4b_proj)
        used_state_dirs.append(s4b_state)
        used_suites.add(compute_test_suite_name(exam_app, s4b_state))
        pb.set_named_string(pb_name, CLIP_REF_TEXT)
        ok4b_1, rows4b_1, err4b_1 = run_seq_app(
            exam_app,
            s4b_state,
            ["reftogglefocusweb", f"reftogglepaste={pb_name}", "f7key", "f7key", "f7key"],
            base_tmp / "s4b-run1.ndjson",
            extra_args=["--codelab-pasteboard", pb_name],
            pb_runs=pb_runs,
        )
        ok4b_2, rows4b_2, err4b_2 = (False, [], "run1 失敗跳過")
        if ok4b_1:
            ok4b_2, rows4b_2, err4b_2 = run_seq_app(
                exam_app,
                s4b_state,
                ["reftogglestate", "f7key"],
                base_tmp / "s4b-run2.ndjson",
                extra_args=["--codelab-pasteboard", pb_name],
                pb_runs=pb_runs,
            )
        if not (ok4b_1 and ok4b_2):
            rec.check("S4b (B4' 剪貼簿跨重開) 實機探針執行完成", False, f"run1={err4b_1} run2={err4b_2}")
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s4b_b4_clipboard(rows4b_1, rows4b_2):
                rec.check(label, passed, detail)

        # ── S5（關閉後資料夾範例檔被刪，再按 F7 叫回） ──
        s5_state = base_tmp / "s5-state"
        s5_proj = base_tmp / "s5-proj"
        prepare_project_files(s5_proj)
        write_codelab_state(s5_state, s5_proj)
        used_state_dirs.append(s5_state)
        used_suites.add(compute_test_suite_name(exam_app, s5_state))
        ok5_1, rows5_1, err5_1 = run_seq_app(
            exam_app,
            s5_state,
            ["reftogglefocusweb", "reftoggleopen=ref.cpp", "f7key"],
            base_tmp / "s5-run1.ndjson",
            pb_runs=pb_runs,
        )
        ok5_2, rows5_2, err5_2 = (False, [], "run1 失敗跳過")
        if ok5_1:
            ref_target = (s5_proj / "ref.cpp").resolve()
            base_resolved = base_tmp.resolve()
            proj_resolved = s5_proj.resolve()
            if (
                str(ref_target).startswith(str(base_resolved) + os.sep)
                and ref_target.parent == proj_resolved
                and ref_target.is_file()
            ):
                ref_target.unlink()
            if ref_target.exists():
                err5_2 = f"刪除隔離暫存 ref.cpp 失敗：{ref_target}"
            else:
                ok5_2, rows5_2, err5_2 = run_seq_app(
                    exam_app,
                    s5_state,
                    ["reftogglestate", "f7key", "f7key"],
                    base_tmp / "s5-run2.ndjson",
                    pb_runs=pb_runs,
                )
        if not (ok5_1 and ok5_2):
            rec.check("S5（關閉後刪檔再按 F7）實機探針執行完成", False, f"run1={err5_1} run2={err5_2}")
        else:
            scenarios_ok += 1
            for label, passed, detail in verify_s5_deleted_ref_recall(rows5_1, rows5_2):
                rec.check(label, passed, detail)

        rec.check("實機場景至少完成全部 6 組（0 個場景跑成功判 FAIL）", scenarios_ok == 6, f"{scenarios_ok}/6")

        # 隔離守門
        general_pb_after = pb.general_change_count()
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
        try:
            pb.set_named_string(pb_name, None)
        except Exception:
            pass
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
