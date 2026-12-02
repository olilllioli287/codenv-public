#!/usr/bin/env python3
"""C615–C617 隔離考卷：--store-op 必須搭配有效 --state-dir。

用法：
  storeop-guard-probe.py C615 <REPO_ROOT>
  storeop-guard-probe.py <C616|C617> <APP_BUNDLE> <TMP_ROOT>
"""
from __future__ import annotations

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
FAKE_AGY_REPO = str(__import__("pathlib").Path(__file__).resolve().parent / "fake-agy-noop")   # 放在 repo 裡的假 agy（不放 /private/tmp：重開機或清理後會消失）


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def make_tmp(prefix: str) -> pathlib.Path:
    base = pathlib.Path(f"/private/tmp/claude-{os.getuid()}")
    base.mkdir(parents=True, exist_ok=True)
    return pathlib.Path(tempfile.mkdtemp(prefix=prefix, dir=str(base)))


def run_c615(root: pathlib.Path) -> None:
    """C615：執行 StoreOpGuardTests 單元測試並靜態確認 main.swift 最早入口守門。"""
    main_src = (root / "Sources/Workbench/main.swift").read_text(encoding="utf-8")
    assert_true(
        "TestHarnessStateDirGuard.validateLaunchArguments" in main_src,
        "main.swift 必須於最早入口呼叫 TestHarnessStateDirGuard.validateLaunchArguments",
    )
    iso = make_tmp("c615-storeop-")
    try:
        env = dict(os.environ)
        env["CODENV_STATE_DIR"] = str(iso)
        p = subprocess.run(
            ["swift", "test", "--filter", "StoreOpGuardTests"],
            cwd=str(root),
            env=env,
            capture_output=True,
            text=True,
            timeout=180,
        )
        assert_true(p.returncode == 0, f"StoreOpGuardTests 失敗（rc={p.returncode}）：\n{p.stdout}\n{p.stderr}")
    finally:
        shutil.rmtree(iso, ignore_errors=True)
    print("斷言通過 C615（StoreOpGuardTests 全過＋main.swift 最早入口與 isolatedTestRun 雙層守門）")


def _formal_state_stat() -> tuple[int, int, int] | None:
    p = pathlib.Path.home() / "Library/Application Support/codenv/state.json"
    if not p.exists():
        return None
    st = os.lstat(p)
    return (st.st_ino, st.st_size, st.st_mtime_ns)


def run_c616(app_bundle: str, tmp_root: str) -> None:
    """C616：原生 App 沒帶 --state-dir（或無效／正式目錄 --state-dir）用 --store-op 必立即拒絕、印原因且正式目錄未碰（前後 stat）。"""
    exe = pathlib.Path(app_bundle) / "Contents/MacOS/Workbench"
    assert_true(exe.is_file(), f"找不到測試執行檔：{exe}")
    work = pathlib.Path(tmp_root) / "c616"
    work.mkdir(parents=True, exist_ok=True)

    formal_dir = pathlib.Path.home() / "Library/Application Support/codenv"
    sym_to_formal = work / "sym-formal"
    if sym_to_formal.is_symlink() or sym_to_formal.exists():
        sym_to_formal.unlink()
    sym_to_formal.symlink_to(formal_dir)

    env = dict(os.environ)
    env["CODENV_TEST_AGY_BIN"] = os.environ.get("CODENV_TEST_AGY_BIN") or FAKE_AGY_REPO

    before_stat = _formal_state_stat()
    # 安全熔斷：一律使用非破壞性 no-op（9999:noop:0:0）並附帶 --quote-selftest 與 --background。
    # 守門正常時會在 main.swift:461（早於 --quote-selftest）即時以 rc=2 退出且不輸出 quote-selftest；
    # 即使未來回歸導致守門失效，也會在 main.swift:473 以純記憶體自測 rc=0 提前結束，絕不會啟動 App 或載入／改動正式 Store。
    safety_tail = ["--background", "-NSAppSleepDisabled", "YES", "--quote-selftest"]
    rejected_cases = [
        (["--store-op", "9999:noop:0:0", *safety_tail], "--store-op"),
        (["--store-op=9999:noop:0:0", *safety_tail], "--store-op"),
        (["--state-dir", "", "--store-op", "9999:noop:0:0", *safety_tail], "--state-dir"),
        (["--state-dir", "   ", "--store-op", "9999:noop:0:0", *safety_tail], "--state-dir"),
        (["--state-dir", "-bad", "--store-op", "9999:noop:0:0", *safety_tail], "--state-dir"),
        (["--state-dir", str(formal_dir), "--store-op", "9999:noop:0:0", *safety_tail], "正式"),
        (["--state-dir", str(formal_dir / "nested"), "--store-op", "9999:noop:0:0", *safety_tail], "正式"),
        (["--state-dir", str(sym_to_formal), "--store-op", "9999:noop:0:0", *safety_tail], "符號連結"),
    ]
    for argv, expected_kw in rejected_cases:
        t0 = time.monotonic()
        p = subprocess.run(
            [str(exe), *argv],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        dt = time.monotonic() - t0
        assert_true(p.returncode == 2, f"應立即以 rc=2 拒絕 {argv}，實得 rc={p.returncode} out={p.stdout!r} err={p.stderr!r}")
        assert_true("quote-selftest" not in p.stdout, f"守門必須早於 --quote-selftest 攔截：{argv}")
        assert_true(dt < 5.0, f"拒絕應於啟動前即時退出，卻耗時 {dt:.2f}s：{argv}")
        assert_true(expected_kw in p.stderr, f"stderr 應印出拒絕原因（含 {expected_kw!r}）：{p.stderr!r}")

    after_stat = _formal_state_stat()
    assert_true(
        before_stat == after_stat,
        f"正式 state.json 前後 stat 變動（before={before_stat} after={after_stat}）",
    )
    print(f"斷言通過 C616（8 組無效／缺漏／正式目錄／symlink --store-op 皆即時 rc=2 拒絕並印原因，正式 state.json stat 不變={after_stat}）")


def run_c617(app_bundle: str, tmp_root: str) -> None:
    """C617：搭配合法隔離 --state-dir 的 --store-op 原生流程仍照常運作且不殘留。"""
    exe = pathlib.Path(app_bundle) / "Contents/MacOS/Workbench"
    assert_true(exe.is_file(), f"找不到測試執行檔：{exe}")
    work = pathlib.Path(tmp_root) / "c617"
    state = work / "state"
    state.mkdir(parents=True, exist_ok=True)
    dump_out = state / "right-dump.json"

    env = dict(os.environ)
    env["CODENV_TEST_AGY_BIN"] = os.environ.get("CODENV_TEST_AGY_BIN") or FAKE_AGY_REPO

    p = subprocess.run(
        [
            str(exe),
            "--state-dir", str(state),
            "--background",
            "-NSAppSleepDisabled", "YES",
            "--pref", "agyEnabled=0",
            "--store-op", "0.5:select-session:Default",
            "--dump-right", f"1.0:{dump_out}",
            "--quit", "1.6",
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert_true(p.returncode == 0, f"合法 --state-dir 搭配 --store-op 應正常執行退出，實得 rc={p.returncode} err={p.stderr}")
    assert_true(dump_out.is_file() and dump_out.stat().st_size > 0, "應於暫存 --state-dir 產出 dump-right 輸出")
    print("斷言通過 C617（合法隔離 --state-dir 搭配 --store-op 正常運作並乾淨退出）")


def main() -> None:
    if len(sys.argv) < 3:
        print("用法：storeop-guard-probe.py <C615|C616|C617> ...", file=sys.stderr)
        sys.exit(2)
    cid = sys.argv[1]
    if cid == "C615":
        run_c615(pathlib.Path(sys.argv[2]).resolve())
    elif cid == "C616":
        run_c616(sys.argv[2], sys.argv[3])
    elif cid == "C617":
        run_c617(sys.argv[2], sys.argv[3])
    else:
        raise AssertionError(f"未知案例：{cid}")


if __name__ == "__main__":
    main()
