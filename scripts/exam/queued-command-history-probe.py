#!/usr/bin/env python3
"""C513 純邏輯 CLI 探針：Claude 工作中送出的 queued_command 訊息還原、過濾與跨頁去重。

依 _task/規格.md 與 _task/hooks.md 撰寫。

用法：
  python3 scripts/exam/queued-command-history-probe.py C513 <worktree 根目錄>

執行檔解析順序：
  1. 若環境變數 EXAM_APP 已設，使用 $EXAM_APP/Contents/MacOS/Workbench（禁止指向正式 ~/Applications/codenv.app）
  2. 否則使用 <worktree 根目錄>/.build/debug/Workbench

環境變數：
  EXAM_APP       選填，測試版 codenv.app 路徑（不可指向正式 ~/Applications/codenv.app）
  QCH_EXAM_KEEP  設為 "1" 時保留暫存資料夾（預設收尾自動清除）

隔離保證：
  - 全程僅用專屬暫存 --state-dir，不碰正式資料、不換 HOME、不開 GUI、不啟動模型
  - 覆寫 CODENV_COMPACT_DIR 與 CODENV_POOL_USAGE_FILE 指向暫存目錄
  - 探針前後僅對正式 ~/Library/Application Support/codenv（與 state.json）及 ~/.claude/projects 做 os.stat（不讀內容）
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

import sys as _sys_psg
import pathlib as _pl_psg
_sys_psg.path.insert(0, str(_pl_psg.Path(__file__).resolve().parent))
import prod_state_guard as psg  # noqa: E402

TEMP_ROOT = pathlib.Path(f"/private/tmp/claude-{os.getuid()}/queued-command-history")
PROD_APP_SUPPORT_DIR = pathlib.Path.home() / "Library" / "Application Support" / "AI 工作台"
PROD_STATE_JSON = PROD_APP_SUPPORT_DIR / "state.json"
PROD_CLAUDE_PROJECTS_DIR = pathlib.Path.home() / ".claude" / "projects"
PROD_APP_PATH = pathlib.Path.home() / "Applications" / "codenv.app"

PROBE_TIMEOUT_SEC = 30.0

PNG_1X1_B64 = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)


class Recorder:
    def __init__(self) -> None:
        self.total = 0
        self.failed = 0
        self.records: list[tuple[bool, str, str]] = []

    def check(self, label: str, passed: bool, actual: Any) -> bool:
        self.total += 1
        if not passed:
            self.failed += 1
        actual_str = _format_actual(actual)
        self.records.append((passed, label, actual_str))
        prefix = "PASS" if passed else "FAIL"
        print(f"{prefix}：{label}｜{actual_str}", flush=True)
        return passed


def _format_actual(value: Any, max_len: int = 320) -> str:
    if isinstance(value, str):
        text = value
    else:
        try:
            text = json.dumps(value, ensure_ascii=False)
        except TypeError:
            text = repr(value)
    text = text.replace("\r", "\\r").replace("\n", "\\n")
    if len(text) > max_len:
        text = text[: max_len - 3] + "..."
    return text


def stat_snapshot(path: pathlib.Path) -> tuple[str, int | None, int | None]:
    """只做 os.stat，絕不開啟或讀取檔案內容。沙盒下若無權限則回報 denied。"""
    try:
        st = os.stat(path)
        return ("exists", st.st_mtime_ns, st.st_size)
    except FileNotFoundError:
        return ("missing", None, None)
    except PermissionError:
        return ("denied", None, None)


RUN_MARKER = psg.new_marker()


def make_run_dir() -> pathlib.Path:
    run_id = f"r-{RUN_MARKER}"
    try:
        TEMP_ROOT.mkdir(parents=True, exist_ok=True)
        run_dir = TEMP_ROOT / run_id
        run_dir.mkdir(parents=True, exist_ok=True)
        return run_dir
    except OSError:
        return pathlib.Path(tempfile.mkdtemp(prefix=f"qch-exam-{run_id}-"))


def write_jsonl(path: pathlib.Path, objs: list[dict[str, Any]]) -> None:
    lines = [json.dumps(obj, ensure_ascii=False, separators=(",", ":")) for obj in objs]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def resolve_binary(root: pathlib.Path, rec: Recorder) -> pathlib.Path | None:
    exam_app_raw = os.environ.get("EXAM_APP", "").strip()
    if exam_app_raw:
        exam_app = pathlib.Path(exam_app_raw).expanduser().resolve()
        app_valid = exam_app.is_dir() and (exam_app / "Contents" / "MacOS").is_dir()
        if not rec.check("EXAM_APP 指向有效的 .app 目錄", app_valid, str(exam_app)):
            return None
        not_prod = exam_app != PROD_APP_PATH.resolve()
        if not rec.check("EXAM_APP 不是正式 ~/Applications/codenv.app", not_prod, str(exam_app)):
            return None
        binary = exam_app / "Contents" / "MacOS" / "Workbench"
    else:
        binary = (root / ".build" / "debug" / "Workbench").resolve()
        not_prod = not str(binary).startswith(str(PROD_APP_PATH.resolve()))
        if not rec.check("探針執行檔不是正式 ~/Applications/codenv.app", not_prod, str(binary)):
            return None

    bin_ok = binary.is_file() and os.access(binary, os.X_OK)
    if not rec.check("探針執行檔 Workbench 可執行", bin_ok, str(binary)):
        return None
    return binary


def run_dump_probe(
    binary: pathlib.Path,
    state_dir: pathlib.Path,
    jsonl_path: pathlib.Path,
    history_limit: int | None = None,
    paged: bool = False,
) -> tuple[int, dict[str, Any] | None, str, str, bool]:
    compact_dir = state_dir / "compact-state"
    compact_dir.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["CODENV_COMPACT_DIR"] = str(compact_dir)
    env["CODENV_POOL_USAGE_FILE"] = str(state_dir / "pool-usage.json")

    cmd = [
        str(binary),
        "--state-dir",
        str(state_dir),
        "--dump-history-records",
        str(jsonl_path),
    ]
    if history_limit is not None:
        cmd += ["--history-limit", str(history_limit)]
    if paged:
        cmd.append("--paged")

    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    try:
        stdout, stderr = proc.communicate(timeout=PROBE_TIMEOUT_SEC)
    except subprocess.TimeoutExpired:
        proc.terminate()
        try:
            stdout, stderr = proc.communicate(timeout=5.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            stdout, stderr = proc.communicate(timeout=5.0)
        return 124, None, stdout or "", stderr or "", True

    parsed: dict[str, Any] | None = None
    out_text = (stdout or "").strip()
    if out_text:
        try:
            obj = json.loads(out_text)
            if isinstance(obj, dict):
                parsed = obj
        except ValueError:
            parsed = None
    return proc.returncode, parsed, stdout or "", stderr or "", False


def build_main_fixture() -> list[dict[str, Any]]:
    return [
        {
            "type": "user",
            "uuid": "u-normal-1",
            "timestamp": "2026-11-23T02:50:00.000Z",
            "message": {"role": "user", "content": [{"type": "text", "text": "一般問題"}]},
        },
        {
            "type": "assistant",
            "uuid": "a-1",
            "timestamp": "2026-11-23T02:50:05.000Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "一般回覆"}]},
        },
        {
            "type": "queue-operation",
            "operation": "dequeue",
            "reason": "absorbed_mid_turn",
            "timestamp": "2026-11-23T02:54:00.000Z",
        },
        {
            "type": "attachment",
            "uuid": "att-user-1",
            "timestamp": "2026-11-23T02:54:00.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "u-queued-img-1",
                "prompt": [
                    {
                        "type": "image",
                        "source": {
                            "type": "base64",
                            "media_type": "image/png",
                            "data": PNG_1X1_B64,
                        },
                    },
                    {"type": "text", "text": "比如說總指揮的調整順位，這樣"},
                ],
            },
        },
        {
            "type": "attachment",
            "uuid": "att-task-1",
            "timestamp": "2026-11-23T02:54:10.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "task-notification",
                "prompt": "<task-notification><summary>done</summary></task-notification>",
            },
        },
        {
            "type": "attachment",
            "uuid": "att-peer-1",
            "timestamp": "2026-11-23T02:54:20.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "prompt",
                "origin": {"kind": "peer", "from": "other"},
                "prompt": "<cross-session-message>hi</cross-session-message>",
            },
        },
        {
            "type": "attachment",
            "uuid": "att-dup-1",
            "timestamp": "2026-11-23T02:54:30.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "U-DUP-1",
                "prompt": "有回送的訊息",
            },
        },
        {
            "type": "user",
            "uuid": "u-dup-1",
            "timestamp": "2026-11-23T02:54:31.000Z",
            "message": {"role": "user", "content": [{"type": "text", "text": "有回送的訊息"}]},
        },
        {
            "type": "attachment",
            "uuid": "att-str-1",
            "timestamp": "2026-11-23T02:54:40.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "prompt",
                "prompt": "純文字排隊訊息",
            },
        },
        {
            "type": "assistant",
            "uuid": "a-2",
            "timestamp": "2026-11-23T02:55:00.000Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "收到了"}]},
        },
    ]


def build_paged_fixture() -> list[dict[str, Any]]:
    return [
        {
            "type": "user",
            "uuid": "u-p1",
            "timestamp": "2026-11-23T02:40:00.000Z",
            "message": {"role": "user", "content": [{"type": "text", "text": "最早問題"}]},
        },
        {
            "type": "assistant",
            "uuid": "a-p1",
            "timestamp": "2026-11-23T02:40:05.000Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "最早回覆"}]},
        },
        {
            "type": "attachment",
            "uuid": "att-p-only",
            "timestamp": "2026-11-23T02:41:00.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "u-p-only-queued",
                "prompt": "舊頁純排隊訊息",
            },
        },
        {
            "type": "attachment",
            "uuid": "att-p-cross-dup",
            "timestamp": "2026-11-23T02:41:10.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "prompt",
                "source_uuid": "U-P-CROSS-DUP",
                "prompt": "跨頁重複訊息",
            },
        },
        {
            "type": "attachment",
            "uuid": "att-p-task-noise",
            "timestamp": "2026-11-23T02:41:15.000Z",
            "attachment": {
                "type": "queued_command",
                "commandMode": "task-notification",
                "prompt": "<task-notification>noise</task-notification>",
            },
        },
        {
            "type": "assistant",
            "uuid": "a-p2",
            "timestamp": "2026-11-23T02:42:00.000Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "中間回覆"}]},
        },
        {
            "type": "user",
            "uuid": "u-p-cross-dup",
            "timestamp": "2026-11-23T02:42:10.000Z",
            "message": {"role": "user", "content": [{"type": "text", "text": "跨頁重複訊息"}]},
        },
        {
            "type": "assistant",
            "uuid": "a-p3",
            "timestamp": "2026-11-23T02:42:15.000Z",
            "message": {"role": "assistant", "content": [{"type": "text", "text": "最新回覆"}]},
        },
    ]


def run_c513(root: pathlib.Path) -> int:
    rec = Recorder()

    binary = resolve_binary(root, rec)
    if binary is None:
        return 1

    # 探針前 stat 正式路徑（只 stat，不讀內容）
    prod_state_before = stat_snapshot(PROD_STATE_JSON)
    prod_dir_before = stat_snapshot(PROD_APP_SUPPORT_DIR)
    prod_claude_before = stat_snapshot(PROD_CLAUDE_PROJECTS_DIR)

    run_dir = make_run_dir()
    state_dir = run_dir / "state"
    state_dir.mkdir(parents=True, exist_ok=True)
    keep_tmp = os.environ.get("QCH_EXAM_KEEP", "").strip() == "1"

    try:
        # 情境 1：三種 queued_command + 一般 user/assistant + queue-operation + 同批回送去重
        main_jsonl = state_dir / "fake-main.jsonl"
        write_jsonl(main_jsonl, build_main_fixture())

        rc1, data1, out1, err1, to1 = run_dump_probe(binary, state_dir, main_jsonl)
        rec.check(
            "情境1：--dump-history-records 正常結束且輸出合法 JSON（exit 0）",
            (not to1) and rc1 == 0 and isinstance(data1, dict),
            f"exit={rc1} timeout={to1} stderr={err1[:120]!r} stdout={out1[:120]!r}",
        )

        if isinstance(data1, dict):
            records1 = data1.get("records")
            rec.check(
                "情境1：頂層欄位齊全且 count 與 records 長度一致（6 筆、hasMore=false）",
                isinstance(records1, list)
                and data1.get("count") == 6
                and len(records1) == 6
                and data1.get("hasMore") is False
                and isinstance(data1.get("seenUserUUIDs"), list)
                and isinstance(data1.get("seenQueuedUUIDs"), list),
                {
                    "count": data1.get("count"),
                    "recordsLen": len(records1) if isinstance(records1, list) else None,
                    "hasMore": data1.get("hasMore"),
                },
            )

            if isinstance(records1, list):
                uuids1 = [r.get("uuid") for r in records1 if isinstance(r, dict)]
                timestamps1 = [r.get("timestamp", "") for r in records1 if isinstance(r, dict)]
                expected_uuids1 = [
                    "u-normal-1",
                    "a-1",
                    "u-queued-img-1",
                    "u-dup-1",
                    "att-str-1",
                    "a-2",
                ]
                rec.check(
                    "情境1：紀錄順序依 timestamp 排列且筆數與 UUID 清單完全正確",
                    uuids1 == expected_uuids1 and timestamps1 == sorted(timestamps1),
                    {"uuids": uuids1, "timestamps": timestamps1},
                )

                queued_img = next((r for r in records1 if r.get("uuid") == "u-queued-img-1"), None)
                raw_img = queued_img.get("raw") if isinstance(queued_img, dict) else None
                raw_content = (
                    raw_img.get("message", {}).get("content")
                    if isinstance(raw_img, dict) and isinstance(raw_img.get("message"), dict)
                    else None
                )
                raw_has_img_and_text = (
                    isinstance(raw_content, list)
                    and any(isinstance(b, dict) and b.get("type") == "image" for b in raw_content)
                    and any(
                        isinstance(b, dict)
                        and b.get("type") == "text"
                        and b.get("text") == "比如說總指揮的調整順位，這樣"
                        for b in raw_content
                    )
                )
                rec.check(
                    "情境1：使用者 queued_command（圖＋文字）還原為 user 泡泡且文字／圖片／時間皆正確",
                    isinstance(queued_img, dict)
                    and queued_img.get("type") == "user"
                    and queued_img.get("fromQueuedCommand") is True
                    and queued_img.get("timestamp") == "2026-11-23T02:54:00.000Z"
                    and queued_img.get("text") == "比如說總指揮的調整順位，這樣"
                    and queued_img.get("imageCount") == 1
                    and queued_img.get("imageMediaTypes") == ["image/png"]
                    and isinstance(raw_img, dict)
                    and raw_img.get("type") == "user"
                    and raw_has_img_and_text,
                    queued_img,
                )

                queued_str = next((r for r in records1 if r.get("uuid") == "att-str-1"), None)
                rec.check(
                    "情境1：純字串 prompt 且無 source_uuid 的使用者 queued_command 正常還原",
                    isinstance(queued_str, dict)
                    and queued_str.get("type") == "user"
                    and queued_str.get("fromQueuedCommand") is True
                    and queued_str.get("text") == "純文字排隊訊息"
                    and queued_str.get("imageCount") == 0
                    and queued_str.get("timestamp") == "2026-11-23T02:54:40.000Z",
                    queued_str,
                )

                all_texts1 = "\n".join(str(r.get("text", "")) for r in records1 if isinstance(r, dict))
                rec.check(
                    "情境1：task-notification 不變成使用者泡泡",
                    ("att-task-1" not in uuids1) and ("<task-notification>" not in all_texts1),
                    {"uuids": uuids1},
                )
                rec.check(
                    "情境1：origin.kind=peer 不變成使用者泡泡",
                    ("att-peer-1" not in uuids1) and ("<cross-session-message>" not in all_texts1),
                    {"uuids": uuids1},
                )
                rec.check(
                    "情境1：queue-operation 被忽略不混入 records",
                    all(r.get("type") in ("user", "assistant") for r in records1 if isinstance(r, dict)),
                    [r.get("type") for r in records1 if isinstance(r, dict)],
                )

                dup_hits = [r for r in records1 if r.get("uuid") == "u-dup-1"]
                rec.check(
                    "情境1：同批已有 type:user 回送（source_uuid 不分大小寫對得上）不重複且保留 user 原筆",
                    len(dup_hits) == 1
                    and dup_hits[0].get("type") == "user"
                    and dup_hits[0].get("fromQueuedCommand") is False
                    and "att-dup-1" not in uuids1,
                    dup_hits,
                )

                seen_user1 = set(data1.get("seenUserUUIDs") or [])
                seen_queued1 = set(data1.get("seenQueuedUUIDs") or [])
                rec.check(
                    "情境1：seenUserUUIDs 與 seenQueuedUUIDs 記錄正確（小寫）",
                    {"u-normal-1", "u-dup-1"}.issubset(seen_user1)
                    and {"u-queued-img-1", "att-str-1"}.issubset(seen_queued1),
                    {"seenUserUUIDs": sorted(seen_user1), "seenQueuedUUIDs": sorted(seen_queued1)},
                )

        # 情境 2：--history-limit 與 --paged 跨頁去重
        paged_jsonl = state_dir / "fake-paged.jsonl"
        write_jsonl(paged_jsonl, build_paged_fixture())

        rc2a, data2a, out2a, err2a, to2a = run_dump_probe(
            binary, state_dir, paged_jsonl, history_limit=2, paged=False
        )
        rec.check(
            "情境2a：單頁 --history-limit 2 正常結束且回傳最新 2 筆（hasMore=true、無 pages）",
            (not to2a)
            and rc2a == 0
            and isinstance(data2a, dict)
            and data2a.get("count") == 2
            and data2a.get("hasMore") is True
            and "pages" not in data2a
            and [r.get("uuid") for r in (data2a.get("records") or [])] == ["u-p-cross-dup", "a-p3"],
            data2a if isinstance(data2a, dict) else f"exit={rc2a} err={err2a[:120]!r} out={out2a[:120]!r}",
        )

        rc2b, data2b, out2b, err2b, to2b = run_dump_probe(
            binary, state_dir, paged_jsonl, history_limit=2, paged=True
        )
        rec.check(
            "情境2b：--history-limit 2 --paged 正常結束且輸出合法 JSON（exit 0）",
            (not to2b) and rc2b == 0 and isinstance(data2b, dict),
            f"exit={rc2b} timeout={to2b} stderr={err2b[:120]!r} stdout={out2b[:120]!r}",
        )

        if isinstance(data2b, dict):
            records2 = data2b.get("records") or []
            pages2 = data2b.get("pages")
            uuids2 = [r.get("uuid") for r in records2 if isinstance(r, dict)]
            timestamps2 = [r.get("timestamp", "") for r in records2 if isinstance(r, dict)]
            expected_uuids2 = ["u-p1", "a-p1", "u-p-only-queued", "a-p2", "u-p-cross-dup", "a-p3"]

            rec.check(
                "情境2b：--paged 含多頁摘要（pages>=3、pageIndex 從 0 起算）且最終 hasMore=false",
                isinstance(pages2, list)
                and len(pages2) >= 3
                and pages2[0].get("pageIndex") == 0
                and data2b.get("hasMore") is False,
                {"pageCount": len(pages2) if isinstance(pages2, list) else None, "hasMore": data2b.get("hasMore"), "pages": pages2},
            )
            rec.check(
                "情境2b：跨頁去重成功且最終紀錄順序與筆數完全正確（6 筆、時間遞增）",
                data2b.get("count") == 6
                and uuids2 == expected_uuids2
                and timestamps2 == sorted(timestamps2),
                {"count": data2b.get("count"), "uuids": uuids2, "timestamps": timestamps2},
            )

            cross_hits = [r for r in records2 if r.get("uuid") == "u-p-cross-dup"]
            rec.check(
                "情境2b：跨頁重複者（新頁 user、舊頁 queued_command）只保留 1 筆且為 user 原筆",
                len(cross_hits) == 1
                and cross_hits[0].get("fromQueuedCommand") is False
                and "att-p-cross-dup" not in uuids2,
                cross_hits,
            )

            older_queued = [r for r in records2 if r.get("uuid") == "u-p-only-queued"]
            rec.check(
                "情境2b：舊頁無重複的使用者 queued_command 正常保留（fromQueuedCommand=true）",
                len(older_queued) == 1
                and older_queued[0].get("fromQueuedCommand") is True
                and older_queued[0].get("text") == "舊頁純排隊訊息",
                older_queued,
            )

            all_texts2 = "\n".join(str(r.get("text", "")) for r in records2 if isinstance(r, dict))
            rec.check(
                "情境2b：分頁模式同樣過濾 task-notification",
                ("att-p-task-noise" not in uuids2) and ("<task-notification>" not in all_texts2),
                {"uuids": uuids2},
            )

        # 情境 3：路徑邊界檢查（假紀錄檔位在 --state-dir 外部須回傳退出碼 2）
        outside_jsonl = run_dir / "outside.jsonl"
        write_jsonl(outside_jsonl, build_main_fixture()[:1])
        rc3, _data3, _out3, err3, to3 = run_dump_probe(binary, state_dir, outside_jsonl)
        rec.check(
            "情境3：--dump-history-records 路徑超出 --state-dir 拒絕執行（exit 2）",
            (not to3) and rc3 == 2,
            f"exit={rc3} timeout={to3} stderr={err3[:120]!r}",
        )

        # 情境 4：隔離性驗證（正式目錄與檔案前後 stat 不變）
        prod_state_after = stat_snapshot(PROD_STATE_JSON)
        prod_dir_after = stat_snapshot(PROD_APP_SUPPORT_DIR)
        prod_claude_after = stat_snapshot(PROD_CLAUDE_PROJECTS_DIR)
        # 不比 mtime：正式 codenv 自己會存檔。改驗隨機標記沒進正式檔＋state 路徑在暫存區＋對照組
        psg.check_prod_state_untouched(rec.check, RUN_MARKER, [state_dir])
        # 不比目錄 mtime：正式 codenv／Claude 新增檔案時目錄 mtime 就會變。改驗隨機標記沒出現在這兩個目錄的第一層名稱並附對照組
        psg.check_real_paths_marker_free(
            rec.check, "[隔離性]",
            [(PROD_APP_SUPPORT_DIR, "names"), (PROD_CLAUDE_PROJECTS_DIR, "names")],
            RUN_MARKER,
        )
    finally:
        if keep_tmp:
            print(f"暫存目錄保留：{run_dir}", flush=True)
        else:
            shutil.rmtree(run_dir, ignore_errors=True)

    print(
        f"摘要：總計 {rec.total} 項斷言、通過 {rec.total - rec.failed}、失敗 {rec.failed}",
        flush=True,
    )
    return 0 if (rec.total > 0 and rec.failed == 0) else 1


def main(argv: list[str] | None = None) -> int:
    args = argv if argv is not None else sys.argv[1:]
    if len(args) >= 2:
        root = pathlib.Path(args[1]).resolve()
    else:
        root = pathlib.Path(__file__).resolve().parents[2]
    return run_c513(root)


if __name__ == "__main__":
    sys.exit(main())
