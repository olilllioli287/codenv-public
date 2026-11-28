#!/usr/bin/env python3
"""C594 純邏輯考卷：派工自動掛監看（方案 A＋待決 #1 折衷③＋預設開）靜態契約、Swift 單元測試與 CLI 參數互斥。"""

import os
import re
import subprocess
import sys
from pathlib import Path


def assert_true(cond, msg):
    if not cond:
        raise AssertionError(msg)


def read_text(root: Path, rel: str) -> str:
    return (root / rel).read_text(encoding="utf-8")


def run_static_contract_checks(root: Path):
    bs = read_text(root, "Sources/Workbench/BrowserServer.swift")
    ce = read_text(root, "Sources/Workbench/CommanderEngine.swift")
    rc = read_text(root, "Sources/Workbench/Reconnect.swift")
    cs = read_text(root, "Sources/Workbench/CommanderStuck.swift")
    cli = read_text(root, "scripts/codenv-todo")

    # 1. BrowserServer：WatchTokenStore、appInstanceID、4 新指令白名單與 scopedGate 阻擋
    for token in [
        "final class WatchTokenStore",
        "var appInstanceID",
        '"watch_notify", "watch_revoke", "watch_ls", "watch_cancel"',
        '"watch_notify":',
        '"watch_revoke":',
        '"watch_ls":',
        '"watch_cancel":',
        '"send":',
        "沙盒聊天室不能建立或操作派工監看",
    ]:
        assert_true(token in bs, f"BrowserServer.swift 缺少：{token}")

    # wake --commander 嚴格維持 4 鍵不放寬
    assert_true(
        re.search(r'allowedWakeCommanderKeys:\s*Set<String>\s*=\s*\[\s*"token",\s*"cmd",\s*"conv",\s*"commander"\s*\]', bs),
        "allowedWakeCommanderKeys 必須嚴格維持 4 鍵",
    )
    # 確保 watch_* 不在 scopedGate 的 allowed 清單內
    m_scoped = re.search(r'func scopedGate\([^\n]+\n([\s\S]*?)switch cmd', bs)
    assert_true(m_scoped is not None, "找不到 scopedGate")
    m_allowed = re.search(r'let allowed:\s*Set<String>\s*=\s*\[([^\]]+)\]', m_scoped.group(1))
    assert_true(m_allowed is not None, "找不到 scopedGate allowed")
    for wcmd in ("watch_notify", "watch_revoke", "watch_ls", "watch_cancel"):
        assert_true(wcmd not in m_allowed.group(1), f"{wcmd} 不得加入 scopedGate allowed")

    # 2. CommanderEngine：禁止複用 ProgressPathPolicy.roots、使用 canonicalAllowedURL、安全讀檔、清洗管線、Edition.supportDir
    assert_true("ProgressPathPolicy.roots(" not in ce, "絕不可複用含 ~/.claude 的 ProgressPathPolicy.roots")
    for token in [
        "ProgressPathPolicy.canonicalAllowedURL(",
        "O_RDONLY | O_NONBLOCK | O_NOFOLLOW",
        "F_GETPATH",
        "Edition.supportDir",
        "KeyScan.redact(",
        "CommanderStuck.redactFailureNotice(",
        "QuoteText.neutralize(",
        "resolveWakeCommanderSession(of:",
        "final class AutoWatchRateLimiter",
        "func deliverAutoWatchNotice(",
        "func commanderWatchNotify(",
        "func commanderWatchRevoke(",
        "func commanderWatchList(",
        "func commanderWatchCancel(",
    ]:
        assert_true(token in ce, f"CommanderEngine.swift 缺少：{token}")

    # 3. Reconnect：三態 watchMode、同組授權、不碰 sendText
    assert_true("resolveAutoWatchAssigner(" in rc, "Reconnect.swift 缺少 resolveAutoWatchAssigner 驗權")
    assert_true("sendText(" not in rc, "Reconnect.swift 不得送訊息")

    # 4. CommanderStuck：Option ③ 折衷，只對有掛監看跳過第 2 階段並保留 case .retried
    assert_true("hasActiveAutoWatch(c.id)" in cs, "CommanderStuck.swift 缺少 hasActiveAutoWatch 判斷")
    assert_true("case .retried where elapsed >= base:" in cs, "CommanderStuck.swift 必須保留 case .retried 給未掛監看派工")
    assert_true("已掛自動監看，未自動中斷或重送" in cs, "CommanderStuck.swift 缺少自動監看跳過第 2 階段提示文案")

    # 5. scripts/codenv-todo：原子 flock、watch_revoke、安全讀檔與清理輔助
    for token in [
        "def _extract_watch_flags(",
        "def _spawn_auto_watch(",
        "def cmd_watch(",
        "def cmd_watch_notify(",
        "def cmd_watch_check_file(",
        "def cmd_watch_cleanup_pid(",
        "CODENV_WATCH_TOKEN",
        "O_NOFOLLOW",
        "O_NONBLOCK",
    ]:
        assert_true(token in cli, f"scripts/codenv-todo 缺少：{token}")


def run_cli_flag_rejection_checks(root: Path):
    cli = str(root / "scripts/codenv-todo")
    env = dict(os.environ)
    env["CODENV_BROWSER_DIR"] = "/nonexistent/browser/dir"
    cases = [
        (["send", "W1", "hi", "--watch", "--no-watch"], "--watch 與 --no-watch 不能同時使用"),
        (["send", "W1", "hi", "--no-watch", "--watch-grace", "30s"], "--no-watch 不能與 --watch-*"),
        (["send", "W1", "hi", "--wait", "--watch"], "send --wait 不能同時使用 --watch"),
        (["send", "W1", "hi", "--wait", "--watch-grace", "30s"], "send --wait 不能同時使用 --watch"),
        (["wake", "--commander", "--watch"], "wake --commander 不接受"),
        (["wake", "--commander", "--no-watch"], "wake --commander 不接受"),
        (["wake", "W1", "--watch", "--no-watch"], "--watch 與 --no-watch 不能同時使用"),
    ]
    for args, expect in cases:
        p = subprocess.run([sys.executable, cli] + args, env=env, capture_output=True, text=True, timeout=10)
        assert_true(p.returncode != 0, f"參數互斥應拒絕：{args}，卻回 0")
        combined = p.stdout + "\n" + p.stderr
        assert_true(expect in combined, f"錯誤訊息應含「{expect}」，實際：{combined!r}")


def run_swift_unit_tests(root: Path):
    import shutil
    import tempfile
    test_src = (root / "Tests/WorkbenchTests/AutoWatchTokenTests.swift").read_text(encoding="utf-8")
    assert_true("Prefs.shared" not in test_src, "AutoWatchTokenTests 不得讀取 Prefs.shared（避免在無 --state-dir 下觸碰正式偏好或 agy 標記檔）")
    base_tmp = Path(f"/private/tmp/claude-{os.getuid()}")
    base_tmp.mkdir(parents=True, exist_ok=True)
    iso_dir = Path(tempfile.mkdtemp(prefix="c594-swift-test-", dir=str(base_tmp)))
    try:
        env = dict(os.environ)
        env["CODENV_STATE_DIR"] = str(iso_dir)
        env["CODENV_COLLAB_FILE"] = str(iso_dir / "collab.json")
        p = subprocess.run(
            ["swift", "test", "--filter", "AutoWatchTokenTests"],
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if p.returncode != 0:
            raise AssertionError(f"AutoWatchTokenTests 失敗（rc={p.returncode}）：\n{p.stdout}\n{p.stderr}")
    finally:
        shutil.rmtree(iso_dir, ignore_errors=True)


def main():
    if len(sys.argv) < 3:
        print("用法：auto-watch-logic.py <CASE_ID> <REPO_ROOT>", file=sys.stderr)
        sys.exit(2)
    case_id = sys.argv[1]
    root = Path(sys.argv[2]).resolve()
    assert_true(case_id == "C594", f"未知案例：{case_id}")
    run_static_contract_checks(root)
    run_cli_flag_rejection_checks(root)
    run_swift_unit_tests(root)
    print("斷言通過 C594（方案 A 靜態契約＋CLI 互斥＋AutoWatchTokenTests 全部通過）")


if __name__ == "__main__":
    main()
