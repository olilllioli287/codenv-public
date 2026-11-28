#!/usr/bin/env python3
"""C624 純邏輯隔離考卷：額度面板移除 Argon 與 11/28 兩個額度面板 Bug 回歸把關。

驗證內容：
  1. 靜態把關：AgyTotalSummary / SyrtisQuotaReader / Usage / UsageSnapshotWriter 無 Argon 顯示、
     保留有效重置時間驗證與移除帳號縮表邏輯。
  2. 單元測試把關：隔離暫存 state-dir 執行 UsagePanelRegressionTests（含 4 帳號→3 帳號假 agy-swap 重現、
     2 帳號→1 帳號退出多帳號模式、epoch 0／負數／缺值重置時間不顯示 1/1 08:00、舊 Argon 輸入靜默忽略）。

用法：
  usage-panel-regression-probe.py C624 <REPO_ROOT>
"""
from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile


REQUIRED_TESTS = (
    "testAccountsErrorSingleJitterDoesNotShrinkAndPreservesBaseline",
    "testUserScenarioTwoConsecutiveAccountsErrorRoundsShrinkFourToThree",
    "testMidRunPostStatusAccountsErrorDebouncesAcrossRoundsAndResistsResurrection",
    "testInterveningFullListResetsAccountsErrorDebounceCount",
    "testTwoToOneAndTwoToZeroShrinkDebounceBeforeExitingSwapMode",
    "testAccountsErrorDebouncerSameRoundAndEdgeCases",
    "testNormalSuccessPathsReflectAccountChangesImmediately",
    "testTombstonePreventsRemovedAccountResurrectionFromDiskCacheAndUntrustedStatus",
    "testDegradedLegacyAndDisabledSwapPreserveBucketsWhileAuthoritativeChangesClear",
    "testCorruptedAccountRowsInAccountsErrorResetDebouncerAndNeverShrink",
    "testInvalidResetAtSuppressedAcrossParsersCachePanelsGlanceAndSnapshot",
    "testArgonInputsSilentlyIgnoredAcrossParseAgyMagpiePanelAndSnapshot",
)


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def make_tmp(prefix: str) -> pathlib.Path:
    preferred = pathlib.Path(f"/private/tmp/claude-{os.getuid()}")
    try:
        preferred.mkdir(parents=True, exist_ok=True)
        return pathlib.Path(tempfile.mkdtemp(prefix=prefix, dir=str(preferred)))
    except OSError:
        return pathlib.Path(tempfile.mkdtemp(prefix=prefix, dir=tempfile.gettempdir()))


def check_static_invariants(root: pathlib.Path) -> None:
    summary_src = (root / "Sources/Workbench/AgyTotalSummary.swift").read_text(encoding="utf-8")
    syrtis_src = (root / "Sources/Workbench/SyrtisQuotaReader.swift").read_text(encoding="utf-8")
    usage_src = (root / "Sources/Workbench/Usage.swift").read_text(encoding="utf-8")
    snapshot_src = (root / "Sources/Workbench/UsageSnapshotWriter.swift").read_text(encoding="utf-8")

    m_order = re.search(r"static\s+(?:var|let)\s+fixedOrderLabels\s*:\s*\[String\]\s*(?:\{(.*?)\}|=\s*\[(.*?)\])", summary_src, re.S)
    assert_true(m_order is not None, "找不到 AgyTotalSummary.fixedOrderLabels")
    order_body = m_order.group(1) if m_order.group(1) is not None else m_order.group(2)
    assert_true("Argon" not in order_body, "AgyTotalSummary.fixedOrderLabels 不得再包含 Argon")

    m_supported = re.search(r"static\s+let\s+supportedDisplayKeys\s*:\s*Set<String>\s*=\s*\[(.*?)\]", syrtis_src, re.S)
    assert_true(m_supported is not None, "找不到 SyrtisQuotaReader.supportedDisplayKeys")
    assert_true(
        "agy.gemini-argon-wtu-weekly.v1" not in m_supported.group(1),
        "SyrtisQuotaReader.supportedDisplayKeys 不得再包含 agy.gemini-argon-wtu-weekly.v1",
    )
    assert_true(
        "var argonWeekly" not in syrtis_src and "let argonWeekly" not in syrtis_src,
        "WeeklyResetFingerprint 不得再保留 argonWeekly 欄位",
    )

    assert_true("static let minimumValidResetEpoch" in usage_src, "Usage.swift 缺少 minimumValidResetEpoch 守門")
    assert_true("static func validResetDate(" in usage_src, "Usage.swift 缺少 validResetDate 驗證函式")
    assert_true("static func displayResetText(" in usage_src, "Usage.swift 缺少 displayResetText 格式化守門")
    assert_true("final class AgySwapAccountsErrorDebouncer" in usage_src, "Usage.swift 缺少 AgySwapAccountsErrorDebouncer 去彈跳器")
    assert_true("observeAccountsError(" in usage_src, "Usage.swift 缺少 accounts_error 去彈跳呼叫")
    assert_true(
        "CODENV_USAGE_FAKE_ARGON_LOW" not in usage_src,
        "Usage.swift 不得再殘留 CODENV_USAGE_FAKE_ARGON_LOW",
    )
    assert_true(
        "UsageMonitor.validResetDate" in snapshot_src,
        "UsageSnapshotWriter.swift 必須經 UsageMonitor.validResetDate 過濾無效 resetAt",
    )


def run_c623(root: pathlib.Path) -> None:
    check_static_invariants(root)

    iso = make_tmp("c623-usage-reg-")
    try:
        state_dir = iso / "state"
        tmp_dir = iso / "tmp"
        cache_dir = iso / "clang-cache"
        for d in (state_dir, tmp_dir, cache_dir):
            d.mkdir(parents=True, exist_ok=True)

        env = dict(os.environ)
        env["CODENV_STATE_DIR"] = str(state_dir)
        env["CODENV_COMPACT_DIR"] = str(state_dir / "compact-state")
        env["CODENV_POOL_USAGE_FILE"] = str(state_dir / "pool-usage.json")
        env["TMPDIR"] = str(tmp_dir)
        env["CLANG_MODULE_CACHE_PATH"] = str(cache_dir)
        env["SWIFTPM_MODULECACHE_OVERRIDE"] = str(cache_dir)

        p = subprocess.run(
            ["swift", "test", "--disable-sandbox", "--filter", "UsagePanelRegressionTests"],
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=240,
        )
        combined = (p.stdout or "") + "\n" + (p.stderr or "")
        assert_true(
            p.returncode == 0,
            f"UsagePanelRegressionTests 失敗（rc={p.returncode}）：\n{combined[-3000:]}",
        )
        m_exec = re.search(r"Executed\s+(\d+)\s+tests?,\s+with\s+0\s+failures", combined)
        assert_true(
            m_exec is not None and int(m_exec.group(1)) >= len(REQUIRED_TESTS),
            f"未偵測到至少 {len(REQUIRED_TESTS)} 條測試 0 失敗摘要：\n{combined[-1500:]}",
        )
        missing = [
            name for name in REQUIRED_TESTS
            if f"{name}]' passed" not in combined
        ]
        assert_true(not missing, f"缺少必要回歸測試通過紀錄：{missing}")
    finally:
        shutil.rmtree(iso, ignore_errors=True)

    print(
        f"斷言通過 C624（靜態移除 Argon／resetAt 驗證把關＋UsagePanelRegressionTests 全 {len(REQUIRED_TESTS)} 項回歸通過）"
    )


def main() -> None:
    if len(sys.argv) != 3 or sys.argv[1] != "C624":
        print("用法：usage-panel-regression-probe.py C624 <REPO_ROOT>", file=sys.stderr)
        sys.exit(2)
    run_c623(pathlib.Path(sys.argv[2]).resolve())


if __name__ == "__main__":
    main()
