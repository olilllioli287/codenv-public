#!/usr/bin/env python3
"""C629 純邏輯考卷：助理回覆底列引用鈕靠左（共用間距常數）與回覆完成時間格式化／各引擎串接。"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def assert_true(cond, msg):
    if not cond:
        raise AssertionError(msg)


def read_text(root: Path, rel: str) -> str:
    return (root / rel).read_text(encoding="utf-8")


def run_static_contract_checks(root: Path):
    fmt = read_text(root, "Sources/Workbench/ReplyTimeFormat.swift")
    session = read_text(root, "Sources/Workbench/ChatSession.swift")
    pane = read_text(root, "Sources/Workbench/ChatPane.swift")
    css = read_text(root, "Resources/chat/chat.css")
    js = read_text(root, "Resources/chat/chat.js")
    en_json = json.loads(read_text(root, "Resources/i18n/en.json"))

    for token in [
        "enum ReplyTimeFormat",
        "static func parseTimestamp(",
        "static func label(",
        "static func annotateRecord(",
        "static func stampLiveResult(",
    ]:
        assert_true(token in fmt, f"ReplyTimeFormat.swift 缺少：{token}")

    assert_true(
        session.count("ReplyTimeFormat.stampLiveResult(") >= 2,
        "ChatSession.swift 須於 Claude 直接輸出與各引擎 emit() 兩處統一呼叫 ReplyTimeFormat.stampLiveResult",
    )

    assert_true(
        pane.count("annotateReplyTime: true") >= 3,
        "ChatPane.swift 須於 loadHistory、loadOlder、pullNewLines 三處啟用 annotateReplyTime: true",
    )
    assert_true(
        "ReplyTimeFormat.annotateRecord(" in pane,
        "ChatPane.swift safeHistoryLine 須呼叫 ReplyTimeFormat.annotateRecord",
    )

    for token in [
        "--turn-foot-btn: 32px;",
        "--turn-foot-icon: 15px;",
        "--turn-foot-pad:",
        "--turn-foot-outer:",
        "--turn-foot-gap:",
        ".turn-foot .quote-toggle",
        ".turn-foot-meta",
    ]:
        assert_true(token in css, f"chat.css 缺少：{token}")

    for token in [
        "function formatReplyTime(",
        "function resolveReplyTime(",
        "this.replyTime = null;",
        "addTurnCopy(this.turn, this.replyTime)",
        "turn-foot-meta",
    ]:
        assert_true(token in js, f"chat.js 缺少：{token}")

    for key in ["凌晨 %@", "早上 %@", "中午 %@", "下午 %@", "晚上 %@"]:
        assert_true(key in en_json and en_json[key], f"en.json 缺少或空白翻譯：{key}")


def run_swift_unit_tests(root: Path):
    test_src = read_text(root, "Tests/WorkbenchTests/ReplyTimeFormatTests.swift")
    assert_true("Prefs.shared" not in test_src, "ReplyTimeFormatTests 不得讀取 Prefs.shared")
    base_tmp = Path(f"/private/tmp/claude-{os.getuid()}")
    base_tmp.mkdir(parents=True, exist_ok=True)
    iso_dir = Path(tempfile.mkdtemp(prefix="c629-swift-test-", dir=str(base_tmp)))
    try:
        env = dict(os.environ)
        env["CODENV_STATE_DIR"] = str(iso_dir)
        env["CODENV_COLLAB_FILE"] = str(iso_dir / "collab.json")
        p = subprocess.run(
            ["swift", "test", "--filter", "ReplyTimeFormatTests"],
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        if p.returncode != 0:
            raise AssertionError(f"ReplyTimeFormatTests 失敗（rc={p.returncode}）：\n{p.stdout}\n{p.stderr}")
    finally:
        shutil.rmtree(iso_dir, ignore_errors=True)


def main():
    if len(sys.argv) < 3:
        print("用法：reply-time-logic.py <CASE_ID> <REPO_ROOT>", file=sys.stderr)
        sys.exit(2)
    case_id = sys.argv[1]
    root = Path(sys.argv[2]).resolve()
    assert_true(case_id == "C629", f"未知案例：{case_id}")
    run_static_contract_checks(root)
    run_swift_unit_tests(root)
    print("斷言通過 C629（靜態契約＋ReplyTimeFormatTests 全部通過）")


if __name__ == "__main__":
    main()
