#!/usr/bin/env python3
"""C586 純邏輯考卷：C494 高負載 agy-swap 競態防護、探針快速路徑與加壓工具安全契約。

用法：python3 scripts/exam/c494-stress-logic.py C586 <worktree 根目錄>
不開原生 App、不碰正式 ~/.local/state/agy-swap 或正式資料夾；所有子程序測試全在暫存資料夾執行並清場。
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path


class Report:
    def __init__(self):
        self.total = 0
        self.failed = 0

    def check(self, name: str, ok: bool, actual=None):
        ok = bool(ok)
        self.total += 1
        if not ok:
            self.failed += 1
        shown = "" if actual is None else f"，實際 {actual!r}"
        print(f"  {'PASS' if ok else 'FAIL'}：{name}{shown}")
        return ok


def load_module(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def check_swift_contracts(rep: Report, root: Path):
    client_src = (root / "Sources/Workbench/AgySwapClient.swift").read_text(encoding="utf-8")
    harness_src = (root / "Sources/Workbench/TestHarness.swift").read_text(encoding="utf-8")
    tests_src = (root / "Tests/WorkbenchTests/AgySwapUsageTests.swift").read_text(encoding="utf-8")

    rep.check("AgySwapClient 定義可注入 WaitOps 與鎖前鉤子 onWaitidReturnedBeforeLock",
              "struct WaitOps" in client_src and "onWaitidReturnedBeforeLock" in client_src)

    # 驗證 onWaitidReturnedBeforeLock 放在 self.lock.lock() 之前（避免與 triggerTimeoutForTest 互鎖）
    m_waiter = re.search(
        r"if waitidRC == 0 \{(?P<body>[\s\S]*?)self\.exited = true",
        client_src,
    )
    body = m_waiter.group("body") if m_waiter else ""
    hook_pos = body.find("onWaitidReturnedBeforeLock?()")
    lock_pos = body.find("self.lock.lock()")
    rep.check("WaitOps.onWaitidReturnedBeforeLock 位於 self.lock.lock() 之前",
              hook_pos != -1 and lock_pos != -1 and hook_pos < lock_pos,
              (hook_pos, lock_pos))

    # 驗證 requestTerminate(fromTimeout:) 做 WNOHANG 非阻塞確認、EINTR 重試、檢 si_pid == pid
    m_req = re.search(
        r"private func requestTerminate\(fromTimeout: Bool\) \{(?P<body>[\s\S]*?)private func forceKillGroupIfNeeded",
        client_src,
    )
    req_body = m_req.group("body") if m_req else ""
    rep.check("requestTerminate(fromTimeout: true) 呼叫 waitOps.waitid(WEXITED | WNOHANG | WNOWAIT)",
              "if fromTimeout" in req_body
              and "waitOps.waitid(P_PID, id_t(pid), &siginfo, WEXITED | WNOHANG | WNOWAIT)" in req_body)
    rep.check("requestTerminate 檢查 siginfo.si_pid == pid 並遇 EINTR 重試、不誤判 ECHILD",
              "siginfo.si_pid == pid" in req_body and "EINTR" in req_body and "ECHILD" in req_body)

    # 驗證 waiter 與 startReader 升為 .userInitiated，drainTimeout 非終止路徑改為 5.0
    rep.check("AgySwapProcessHandle waiter 與 startReader 使用 .userInitiated QoS",
              client_src.count("DispatchQueue.global(qos: .userInitiated).async") >= 2
              and "DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout" in client_src)
    rep.check("finalizeResult 非 terminatedByUs 的 drainTimeout 調至 5.0 秒",
              "let drainTimeout: TimeInterval = terminatedByUs ? 0.5 : 5.0" in client_src)

    # 驗證 TestHarness.swift 的事件同步旗標、路徑隔離守門與 ready-timeout 防假通過
    rep.check("TestHarness 支援 --agy-background-probe-ready 並受 isTestProbeOutput 隔離保護",
              '"--agy-background-probe-ready"' in harness_src
              and "isTestProbeOutput(candidate, inside: stateRoot)" in harness_src
              and "waitForReadyFile" in harness_src)
    m_wait_ready = re.search(
        r"func waitForReadyFile\([^\n]*\{(?P<body>[\s\S]*?)switch action \{",
        harness_src,
    )
    wr_body = m_wait_ready.group("body") if m_wait_ready else ""
    guard_pos = wr_body.find("guard FileManager.default.fileExists(atPath: url.path) else")
    marker_call_pos = wr_body.find("writeReadyTimeoutMarker(")
    action_call_pos = wr_body.find("action()")
    rep.check("TestHarness waitForReadyFile 逾時不執行取消，寫出 ready-timeout 標記並記 readyTimedOut",
              guard_pos != -1 and marker_call_pos != -1 and action_call_pos != -1
              and guard_pos < marker_call_pos < action_call_pos
              and '"ready-timeout"' in harness_src
              and 'payload["readyTimedOut"] = true' in harness_src
              and "isTestProbeOutput(markerURL, inside: stateRoot)" in harness_src,
              (guard_pos, marker_call_pos, action_call_pos))

    # 驗證兩個確定性單元測試存在於 AgySwapUsageTests.swift
    rep.check("AgySwapUsageTests 含確定性單測 testTimeoutTimerDoesNotMisclassifyAlreadyExitedChild",
              "func testTimeoutTimerDoesNotMisclassifyAlreadyExitedChild()" in tests_src)
    rep.check("AgySwapUsageTests 含真逾時單測 testRealHangingStatusStillTimesOutAndKillsGroup",
              "func testRealHangingStatusStillTimesOutAndKillsGroup()" in tests_src)

    # C527 靜態紅線：動到的 Sources 檔不可含禁用快照檔名字串
    forbidden = "usage-" + "snapshot"
    rep.check("C527 紅線：AgySwapClient.swift 與 TestHarness.swift 皆不含禁用字串",
              forbidden not in client_src and forbidden not in harness_src)


def check_probe_flags_and_brothers(rep: Report, root: Path):
    probe_src = (root / "scripts/exam/agyswap-codenv-probe.py").read_text(encoding="utf-8")
    syrtis_src = (root / "scripts/exam/f12-syrtis-probe.py").read_text(encoding="utf-8")
    total_src = (root / "scripts/exam/f12-agy-total-probe.py").read_text(encoding="utf-8")
    adjust_src = (root / "scripts/exam/f12-adjust-probe.py").read_text(encoding="utf-8")

    mod = load_module(root / "scripts/exam/agyswap-codenv-probe.py", "agyswap_codenv_probe")
    rep.check("agyswap-codenv-probe BASE_TIMEOUT_FLAGS 不含 --agy-swap-status-timeout",
              "--agy-swap-status-timeout" not in mod.BASE_TIMEOUT_FLAGS, mod.BASE_TIMEOUT_FLAGS)
    rep.check("agyswap-codenv-probe STATUS_TIMEOUT_FLAGS 保留 --agy-swap-status-timeout 3",
              mod.STATUS_TIMEOUT_FLAGS == ["--agy-swap-status-timeout", "3"], mod.STATUS_TIMEOUT_FLAGS)
    rep.check("C494 run_parallel 設為 workers=4",
              "run_parallel(jobs, workers=4)" in probe_src)
    rep.check("C495 st-timeout 保留 status_timeout=True（3 秒逾時）",
              re.search(r'mk\("st-timeout"[^\n]*status_timeout=True', probe_src) is not None)

    rep.check("兄弟探針 f12-syrtis-probe.py 已移除 --agy-swap-status-timeout",
              "--agy-swap-status-timeout" not in syrtis_src)
    rep.check("兄弟探針 f12-adjust-probe.py 已移除 --agy-swap-status-timeout",
              "--agy-swap-status-timeout" not in adjust_src)

    total_mod = load_module(root / "scripts/exam/f12-agy-total-probe.py", "f12_agy_total_probe")
    rep.check("兄弟探針 f12-agy-total-probe.py BASE_TIMEOUT_FLAGS 不含 --agy-swap-status-timeout",
              "--agy-swap-status-timeout" not in total_mod.BASE_TIMEOUT_FLAGS, total_mod.BASE_TIMEOUT_FLAGS)
    rep.check("兄弟探針 f12-agy-total-probe.py g-timeout 保留 STATUS_TIMEOUT_FLAGS",
              total_mod.STATUS_TIMEOUT_FLAGS == ["--agy-swap-status-timeout", "3"]
              and 'mk_three("g-timeout"' in total_src
              and "extra=STATUS_TIMEOUT_FLAGS" in total_src)
    rep.check("f12-agy-total-probe.py 隔離檢查完全不讀正式檔／不碰真 HOME（移除 prod_state_guard 內容掃描與 real_agyswap_state_snapshot）",
              "prod_state_guard" not in total_src
              and "check_real_paths_marker_free" not in total_src
              and "real_agyswap_state_snapshot" not in total_src
              and 'expanduser("~")' not in total_src
              and "Path.home()" not in total_src
              and "syrtis-scope-matches.json" not in total_src
              and "snapshot_outside_state" in total_src
              and "AGY_SWAP_DIR" in total_src
              and "XDG_STATE_HOME" in total_src)
    with tempfile.TemporaryDirectory(prefix="c586-f12-iso-") as td_iso:
        old_total_root = total_mod.WORK_ROOT
        total_mod.WORK_ROOT = Path(td_iso)
        try:
            resets = total_mod.make_account_resets(total_mod.utcnow())
            scn = total_mod.Scn("C501", "iso-selfcheck", "/tmp/unused.app", resets)
            scn.write_all()
            before_out = total_mod.snapshot_outside_state(scn)
            (scn.state / "agy-swap" / "state").mkdir(parents=True, exist_ok=True)
            (scn.state / "agy-swap" / "state" / "usage-alpha.json").write_text("{}", encoding="utf-8")
            after_state_only = total_mod.snapshot_outside_state(scn)
            (scn.home / ".local" / "state" / "agy-swap").mkdir(parents=True, exist_ok=True)
            (scn.home / ".local" / "state" / "agy-swap" / "usage-alpha.json").write_text("{}", encoding="utf-8")
            (scn.iso_swap_state / "leak.json").write_text("{}", encoding="utf-8")
            (scn.tmp / "codenv-syrtis-scope-matches.json").write_text("{}", encoding="utf-8")
            after_leaked = total_mod.snapshot_outside_state(scn)
            diff_leaked = total_mod.diff_keys(before_out, after_leaked)
            tmp_leaks = total_mod.find_tmp_product_leaks(scn.tmp)
            rep.check("f12-agy-total-probe.py 暫存／假 HOME 隔離掃描放行 --state-dir 寫入、攔截假 HOME／iso 環境／TMPDIR 外洩",
                      before_out == after_state_only
                      and "home/.local/state/agy-swap/usage-alpha.json" in diff_leaked
                      and "iso-agy-swap/state/leak.json" in diff_leaked
                      and "codenv-syrtis-scope-matches.json" in tmp_leaks,
                      (before_out == after_state_only, diff_leaked, tmp_leaks))
        finally:
            total_mod.WORK_ROOT = old_total_root
            if "scn" in locals() and scn in total_mod.ALL_SCN:
                total_mod.ALL_SCN.remove(scn)
    rep.check("C494 next-cancel-early 與 next-cancel 皆斷言就緒檔來源與沒有發生 ready-timeout",
              "就緒檔確實由假 status 寫出" in probe_src
              and "就緒檔確實由假 run 寫出" in probe_src
              and probe_src.count("沒有發生 ready-timeout") >= 2
              and 'bg.get("readyTimedOut") is not True' in probe_src)

    return mod


def check_fast_wrapper_behavior(rep: Report, mod):
    with tempfile.TemporaryDirectory(prefix="c584-probe-test-") as td:
        old_root = mod.WORK_ROOT
        mod.WORK_ROOT = Path(td)
        created = []
        try:
            # 1) 常規 status 快速路徑（零 Python 啟動）＋ JSONL 欄位完整＋最小環境無雜質＋抓得到外洩變數
            s = mod.Scn("C586", "fast", "/tmp/unused.app")
            created.append(s)
            mod.setup_swap(s, "alpha", 2)
            s.write_all()

            rep.check("常規 status 產生 status-fast.json", (s.fake / "status-fast.json").is_file())
            rep.check("常規假 agy 產生 agy-fast-usage.txt 與 agy-fast-other.txt",
                      (s.fake / "agy-fast-usage.txt").is_file() and (s.fake / "agy-fast-other.txt").is_file())

            clean_env = {"HOME": str(s.home), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"}
            tricky_dir = str(s.state / 'agy swap "q"\\b')
            r1 = subprocess.run(
                [str(s.swap_bin), "status", "--json", "--test-dir", tricky_dir],
                env=clean_env, capture_output=True, text=True, timeout=10,
            )
            rep.check("status 快速路徑回傳 0 且輸出合法 JSON",
                      r1.returncode == 0 and json.loads(r1.stdout).get("active") == "alpha",
                      (r1.returncode, r1.stdout[:120]))

            leaked_env = dict(clean_env, LEAKED_SENTINEL_VAR="boom")
            r2 = subprocess.run(
                [str(s.swap_bin), "status", "--json", "--test-dir", str(s.state / "agy-swap")],
                env=leaked_env, capture_output=True, text=True, timeout=10,
            )
            rep.check("status 快速路徑（帶外洩變數）回傳 0", r2.returncode == 0, r2.returncode)

            events = mod.read_jsonl(s.fake / "swap-calls.log")
            starts = [e for e in events if e.get("ev") == "start" and e.get("sub") == "status"]
            exits = [e for e in events if e.get("ev") == "exit" and e.get("sub") == "status"]
            rep.check("status 快速路徑寫入 start／exit JSONL 且含完整欄位",
                      len(starts) == 2 and len(exits) == 2
                      and all(isinstance(e.get("pid"), int) and isinstance(e.get("ppid"), int)
                              and isinstance(e.get("pgid"), int) for e in starts + exits)
                      and exits[0].get("code") == 0,
                      (len(starts), len(exits)))
            rep.check("status 快速路徑正確轉義含空白／引號／反斜線的 argv",
                      bool(starts) and starts[0].get("argv") == ["status", "--json", "--test-dir", tricky_dir],
                      starts[0].get("argv") if starts else None)
            allowed = {"HOME", "PATH", "LANG", "LC_CTYPE", "__CF_USER_TEXT_ENCODING"}
            env1 = set(starts[0].get("env", [])) if starts else set()
            env2 = set(starts[1].get("env", [])) if len(starts) > 1 else set()
            rep.check("status 快速路徑不污染最小環境（無 PWD／SHLVL／_）",
                      {"HOME", "PATH", "LANG"} <= env1 and not (env1 - allowed), sorted(env1))
            rep.check("status 快速路徑仍能抓出真實外洩的環境變數",
                      "LEAKED_SENTINEL_VAR" in env2, sorted(env2))

            # 2) 假 agy 快速路徑（usage 與 other）＋ 假 docker 純 sh 路徑
            ra1 = subprocess.run(
                [str(s.agy_bin), "-p=/usage", "--print-timeout", "60s"],
                env=clean_env, capture_output=True, text=True, timeout=10,
            )
            ra2 = subprocess.run(
                [str(s.agy_bin), "--model", "gemini-4-hydrogen-low", "-p=hi"],
                env=clean_env, capture_output=True, text=True, timeout=10,
            )
            rep.check("假 agy usage 快速路徑回傳 0 並含 71%/72%/73%",
                      ra1.returncode == 0 and all(f"{x}%" in ra1.stdout for x in (71, 72, 73)),
                      (ra1.returncode, ra1.stdout[:120]))
            rep.check("假 agy other 快速路徑回傳 0 並輸出 OK",
                      ra2.returncode == 0 and ra2.stdout == "OK\n",
                      (ra2.returncode, ra2.stdout))
            agy_evs = mod.read_jsonl(s.fake / "agy-calls.log")
            agy_st = [e for e in agy_evs if e.get("ev") == "start"]
            rep.check("假 agy 快速路徑寫入 usage=true / usage=false 與 argv",
                      len(agy_st) == 2 and agy_st[0].get("usage") is True and agy_st[1].get("usage") is False
                      and agy_st[0].get("argv") == ["-p=/usage", "--print-timeout", "60s"],
                      agy_st)

            rd = subprocess.run(
                [str(s.docker_bin), "ps", "--format", "json"],
                env=clean_env, capture_output=True, text=True, timeout=10,
            )
            dk_evs = mod.read_jsonl(s.fake / "docker-calls.log")
            rep.check("假 docker 純 sh 路徑輸出 docker-text 並寫入 docker-calls.log",
                      rd.returncode == 0 and "11%" in rd.stdout
                      and len(dk_evs) == 1 and dk_evs[0].get("argv") == ["ps", "--format", "json"],
                      (rd.returncode, dk_evs))

            # 3) run 呼叫走 Python fallback：環境不污染、建立 ready_file、讀到 0600 an-file
            an_file = s.tmp / "12345678-1234-1234-1234-123456789abc.an"
            an_file.write_text("", encoding="utf-8")
            os.chmod(an_file, 0o600)
            ready_file = s.state / "run-ready.flag"
            s.swap_cfg["run"] = {"an": "alpha 3", "ready_file": str(ready_file)}
            s.write_all()
            rr = subprocess.run(
                [str(s.swap_bin), "run", "--an-file", str(an_file), "--test-dir", str(s.state / "agy-swap"),
                 "--agy-bin", str(s.agy_bin), "--", "--model", "gemini-4-hydrogen-low"],
                env=clean_env, capture_output=True, text=True, timeout=15,
            )
            run_evs = mod.read_jsonl(s.fake / "swap-calls.log")
            run_starts = [e for e in run_evs if e.get("ev") == "start" and e.get("sub") == "run"]
            run_ready_evs = [e for e in run_evs if e.get("ev") == "ready" and e.get("sub") == "run"]
            run_ready_json = json.loads(ready_file.read_text(encoding="utf-8")) if ready_file.is_file() else None
            run_env = set(run_starts[-1].get("env", [])) if run_starts else set()
            rep.check("run 經 /bin/sh 包裝後仍回傳 0、寫出含 sub/pid 的 ready_file 與 ready 事件、an-file 與不污染最小環境",
                      rr.returncode == 0 and ready_file.is_file()
                      and isinstance(run_ready_json, dict)
                      and run_ready_json.get("sub") == "run"
                      and bool(run_starts) and run_ready_json.get("pid") == run_starts[-1].get("pid")
                      and len(run_ready_evs) == 1 and run_ready_evs[0].get("pid") == run_starts[-1].get("pid")
                      and an_file.read_text(encoding="utf-8").strip() == "alpha 3"
                      and run_starts[-1].get("an_mode") == 0o600
                      and {"HOME", "PATH", "LANG"} <= run_env and not (run_env - allowed),
                      (rr.returncode, run_ready_json, run_ready_evs, sorted(run_env)))

            # 4) 帶注入參數（status_overrides / _ready_file / _exit / _garbage）必轉交 Python，不走快速路徑
            s2 = mod.Scn("C586", "fallback", "/tmp/unused.app")
            created.append(s2)
            mod.setup_swap(s2, "alpha", 2)
            st_ready = s2.state / "status-ready.flag"
            s2.swap_cfg["status"]["_ready_file"] = str(st_ready)
            s2.swap_cfg["status_overrides"] = {"1": {"gen": 99}, "2": {"_exit": 7}, "3": {"_garbage": True}}
            s2.agy_cfg["other"] = {"mode": "hang", "sleep": 10, "term": "die"}
            s2.write_all()
            rep.check("帶注入參數／status_overrides 時不產生 status-fast.json 與 hang 模式的 agy-fast-other.txt",
                      not (s2.fake / "status-fast.json").exists()
                      and not (s2.fake / "agy-fast-other.txt").exists())

            f1 = subprocess.run([str(s2.swap_bin), "status", "--json"], env=clean_env, capture_output=True, text=True, timeout=15)
            st_ready_json = json.loads(st_ready.read_text(encoding="utf-8")) if st_ready.is_file() else None
            f2 = subprocess.run([str(s2.swap_bin), "status", "--json"], env=clean_env, capture_output=True, text=True, timeout=15)
            f3 = subprocess.run([str(s2.swap_bin), "status", "--json"], env=clean_env, capture_output=True, text=True, timeout=15)
            s2_evs = mod.read_jsonl(s2.fake / "swap-calls.log")
            s2_sts = [e for e in s2_evs if e.get("ev") == "start" and e.get("sub") == "status"]
            s2_rdy = [e for e in s2_evs if e.get("ev") == "ready" and e.get("sub") == "status"]
            rep.check("status fallback：第 1 次套用 status_overrides(gen=99) 並寫出含 sub/pid 的 _ready_file 與 ready 事件",
                      f1.returncode == 0 and st_ready.is_file() and json.loads(f1.stdout).get("gen") == 99
                      and isinstance(st_ready_json, dict) and st_ready_json.get("sub") == "status"
                      and len(s2_sts) == 3 and st_ready_json.get("pid") == s2_sts[0].get("pid")
                      and [e.get("pid") for e in s2_rdy] == [e.get("pid") for e in s2_sts],
                      (f1.returncode, st_ready_json, [e.get("pid") for e in s2_sts], [e.get("pid") for e in s2_rdy]))
            rep.check("status fallback：第 2 次套用 _exit=7", f2.returncode == 7, f2.returncode)
            rep.check("status fallback：第 3 次套用 _garbage 輸出非 JSON",
                      f3.returncode == 0 and "this is not json" in f3.stdout, (f3.returncode, f3.stdout[:80]))
        finally:
            mod.WORK_ROOT = old_root
            for s in created:
                if s in mod.ALL_SCN:
                    mod.ALL_SCN.remove(s)


def check_stress_script(rep: Report, root: Path):
    script = root / "scripts/exam/cpu-stress-run.sh"
    rep.check("cpu-stress-run.sh 存在且可執行", script.is_file() and os.access(script, os.X_OK))
    src = script.read_text(encoding="utf-8")
    rep.check("cpu-stress-run.sh 內建 trap 清理、180 秒硬上限、signal.alarm 自殺與 ps 殘留檢查",
              "trap cleanup EXIT" in src
              and "HARD_CAP_SEC=180" in src
              and "signal.alarm(" in src
              and "ps -o pid=" in src)
    rep.check("cpu-stress-run.sh 預設 --min-cpu 依核心數（sysctl -n hw.ncpu）60% 計算且不寫死 1100",
              "MIN_CPU=1100" not in src
              and "1100" not in src
              and "sysctl -n hw.ncpu" in src
              and "* 60" in src)
    rep.check("cpu-stress-run.sh 核心數探測失敗改為 fail-closed（無 || echo 1 與 NCPU=1 降級）",
              "|| echo 1" not in src and "NCPU=1" not in src)

    # 核心數探測失敗實測：未指定 --min-cpu 必須非 0 報錯且不執行被包指令；明確傳 --min-cpu 照舊通過
    with tempfile.TemporaryDirectory(prefix="c586-ncpu-fail-") as td_ncpu:
        fake_bin = Path(td_ncpu) / "bin"
        fake_bin.mkdir()
        for tool_name in ("sysctl", "getconf"):
            stub = fake_bin / tool_name
            stub.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
            stub.chmod(0o755)
        bad_env = dict(os.environ)
        bad_env["PATH"] = f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        sentinel_file = Path(td_ncpu) / "should-not-run.txt"

        r_probe_fail = subprocess.run(
            [str(script), "--workers", "2", "--max-sec", "10", "--warmup", "0", "--",
             "/usr/bin/touch", str(sentinel_file)],
            env=bad_env, capture_output=True, text=True, timeout=15,
        )
        rep.check("cpu-stress-run.sh 核心數探測失敗（exit 1）時報錯結束非 0、印明確訊息且不執行被包指令",
                  r_probe_fail.returncode != 0
                  and "核心數" in r_probe_fail.stderr
                  and "min_cpu=60%" not in r_probe_fail.stdout
                  and not sentinel_file.exists(),
                  (r_probe_fail.returncode, r_probe_fail.stdout.strip(), r_probe_fail.stderr.strip(), sentinel_file.exists()))

        # 探測回傳 0／非數字同樣必須 fail-closed
        (fake_bin / "sysctl").write_text("#!/bin/sh\necho 0\n", encoding="utf-8")
        (fake_bin / "getconf").write_text("#!/bin/sh\necho invalid\n", encoding="utf-8")
        r_probe_zero = subprocess.run(
            [str(script), "--workers", "2", "--max-sec", "10", "--warmup", "0", "--",
             "/usr/bin/touch", str(sentinel_file)],
            env=bad_env, capture_output=True, text=True, timeout=15,
        )
        rep.check("cpu-stress-run.sh 核心數探測回傳 0／非數字時同樣 fail-closed 不降回 1 核",
                  r_probe_zero.returncode != 0
                  and "核心數" in r_probe_zero.stderr
                  and not sentinel_file.exists(),
                  (r_probe_zero.returncode, r_probe_zero.stderr.strip(), sentinel_file.exists()))

        # 明確傳 --min-cpu 的路徑即使核心數探測失效仍正常運作
        (fake_bin / "sysctl").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        (fake_bin / "getconf").write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        r_explicit_min = subprocess.run(
            [str(script), "--workers", "1", "--max-sec", "10", "--warmup", "0", "--min-cpu", "0", "--", "/usr/bin/true"],
            env=bad_env, capture_output=True, text=True, timeout=15,
        )
        rep.check("cpu-stress-run.sh 核心數探測失敗但明確指定 --min-cpu 時路徑照舊通過",
                  r_explicit_min.returncode == 0 and "min_cpu=0%" in r_explicit_min.stdout and "殘留" not in r_explicit_min.stderr,
                  (r_explicit_min.returncode, r_explicit_min.stdout.strip(), r_explicit_min.stderr.strip()))

    ncpu_proc = subprocess.run(["sysctl", "-n", "hw.ncpu"], capture_output=True, text=True, timeout=5)
    ncpu = int(ncpu_proc.stdout.strip()) if ncpu_proc.returncode == 0 and ncpu_proc.stdout.strip().isdigit() else 1
    expected_12 = min(12, ncpu) * 60
    r_def12 = subprocess.run(
        [str(script), "--workers", "12", "--max-sec", "10", "--warmup", "0", "--", "/usr/bin/true"],
        capture_output=True, text=True, timeout=15,
    )
    rep.check(f"cpu-stress-run.sh 預設 12 worker 依核心數計算 min_cpu={expected_12}%（且無殘留警告）",
              f"min_cpu={expected_12}%" in r_def12.stdout and "殘留" not in r_def12.stderr,
              (r_def12.stdout.strip(), r_def12.stderr.strip()))
    expected_2 = min(2, ncpu) * 60
    r_def2 = subprocess.run(
        [str(script), "--workers", "2", "--max-sec", "10", "--warmup", "0", "--", "/usr/bin/true"],
        capture_output=True, text=True, timeout=15,
    )
    rep.check(f"cpu-stress-run.sh 指定 2 worker 時預設 min_cpu={expected_2}%（且無殘留警告）",
              f"min_cpu={expected_2}%" in r_def2.stdout and "殘留" not in r_def2.stderr,
              (r_def2.stdout.strip(), r_def2.stderr.strip()))

    r_over = subprocess.run([str(script), "--max-sec", "181", "--", "/usr/bin/true"],
                            capture_output=True, text=True, timeout=10)
    rep.check("cpu-stress-run.sh 拒絕超過 180 秒的 --max-sec（181）", r_over.returncode == 2, r_over.returncode)

    r_zero = subprocess.run([str(script), "--max-sec", "0", "--", "/usr/bin/true"],
                            capture_output=True, text=True, timeout=10)
    rep.check("cpu-stress-run.sh 拒絕 0 秒 --max-sec", r_zero.returncode == 2, r_zero.returncode)

    r_ok = subprocess.run(
        [str(script), "--workers", "2", "--max-sec", "10", "--warmup", "0", "--min-cpu", "0", "--", "/usr/bin/true"],
        capture_output=True, text=True, timeout=15,
    )
    rep.check("cpu-stress-run.sh 實跑輕量加壓指令（/usr/bin/true）回傳 0 且無殘留警告",
              r_ok.returncode == 0 and "殘留" not in r_ok.stderr, (r_ok.returncode, r_ok.stdout.strip(), r_ok.stderr.strip()))

    r_fail = subprocess.run(
        [str(script), "--workers", "1", "--max-sec", "10", "--warmup", "0", "--min-cpu", "0", "--", "/usr/bin/false"],
        capture_output=True, text=True, timeout=15,
    )
    rep.check("cpu-stress-run.sh 原樣回傳被包指令的非 0 結束碼（/usr/bin/false → 1）",
              r_fail.returncode == 1 and "殘留" not in r_fail.stderr, r_fail.returncode)

    # 新增時間窗整台忙碌度＋每 worker cputime 遞增＋執行後複驗與 exam.sh 正常優先權契約
    rep.check("cpu-stress-run.sh 採用 Mach HOST_CPU_LOAD_INFO、排除 Z/T 狀態、驗每 worker cputime 遞增與執行期間複驗",
              "HOST_CPU_LOAD_INFO" in src
              and 'state[0] not in ("Z", "T", "X")' in src
              and "active_count < workers" in src
              and "during_active < workers" in src
              and "during_total_cpu < float(min_cpu)" in src)
    rep.check("cpu-stress-run.sh 輸出同時包含 worker_cpu／other_cpu／total_cpu／active／pri／ni",
              all(k in r_def12.stdout for k in ("worker_cpu=", "other_cpu=", "total_cpu=", "active=", "pri=", "ni=")),
              r_def12.stdout.strip())

    r_win0 = subprocess.run([str(script), "--window", "0", "--", "/usr/bin/true"],
                            capture_output=True, text=True, timeout=10)
    r_win31 = subprocess.run([str(script), "--window", "31", "--", "/usr/bin/true"],
                             capture_output=True, text=True, timeout=10)
    r_win_over = subprocess.run([str(script), "--max-sec", "10", "--warmup", "5", "--window", "5", "--", "/usr/bin/true"],
                                capture_output=True, text=True, timeout=10)
    rep.check("cpu-stress-run.sh 拒絕不合法 --window（0、31）與 warmup+window>=max_sec",
              r_win0.returncode == 2 and r_win31.returncode == 2 and r_win_over.returncode == 2,
              (r_win0.returncode, r_win31.returncode, r_win_over.returncode))

    with tempfile.TemporaryDirectory(prefix="c586-gate-fail-") as td_gate:
        gate_sentinel = Path(td_gate) / "must-not-run.txt"
        r_gate_fail = subprocess.run(
            [str(script), "--workers", "2", "--max-sec", "10", "--warmup", "0", "--window", "1",
             "--min-cpu", "99999", "--", "/usr/bin/touch", str(gate_sentinel)],
            capture_output=True, text=True, timeout=15,
        )
        rep.check("cpu-stress-run.sh 整台忙碌度低於門檻時判失敗、不執行被包指令且印出三組數字",
                  r_gate_fail.returncode != 0
                  and not gate_sentinel.exists()
                  and all(k in r_gate_fail.stdout for k in ("worker_cpu=", "other_cpu=", "total_cpu="))
                  and "殘留" not in r_gate_fail.stderr,
                  (r_gate_fail.returncode, r_gate_fail.stdout.strip(), r_gate_fail.stderr.strip(), gate_sentinel.exists()))

    r_during = subprocess.run(
        [str(script), "--workers", "2", "--max-sec", "10", "--warmup", "0", "--window", "1",
         "--min-cpu", "100", "--", "/bin/sleep", "1.5"],
        capture_output=True, text=True, timeout=15,
    )
    rep.check("cpu-stress-run.sh 執行滿 1 秒指令後以跨行程單調時鐘複驗並輸出 during_cmd 三組數字",
              r_during.returncode == 0
              and "[cpu-stress-run] during_cmd " in r_during.stdout
              and "alive=2 active=2" in r_during.stdout
              and "殘留" not in r_during.stderr,
              (r_during.returncode, r_during.stdout.strip(), r_during.stderr.strip()))

    # 驗證 scripts/exam.sh 兩階段優先權拆分、釋放鎖順序、合併統計與清單快照防 TOCTOU
    exam_sh = root / "scripts/exam.sh"
    run_mjs = root / "scripts/exam/run.mjs"
    with tempfile.TemporaryDirectory(prefix="c586-exam-prio-") as td_prio:
        td_p = Path(td_prio)
        fake_bin = td_p / "bin"
        fake_bin.mkdir()
        hl_log = td_p / "hl-calls.log"
        lock_guard = td_p / "active.lock"
        fake_hl = fake_bin / "heavy-lock"
        fake_hl.write_text(
            "#!/bin/bash\n"
            "set -euo pipefail\n"
            "# 若上一階段鎖尚未釋放就重入，mkdir 會失敗，藉此證明第一階段一定先釋放鎖\n"
            "mkdir \"$FAKE_HL_LOCK_GUARD\"\n"
            "trap 'rmdir \"$FAKE_HL_LOCK_GUARD\" 2>/dev/null || true' EXIT\n"
            "while [ \"$#\" -gt 0 ]; do\n"
            "  if [ \"$1\" = \"--\" ]; then shift; break; fi\n"
            "  shift\n"
            "done\n"
            "role=\"<none>\"\n"
            "out=\"\"\n"
            "for tok in \"$@\"; do\n"
            "  case \"$tok\" in\n"
            "    CODENV_EXAM_SPLIT_ROLE=*) role=\"${tok#*=}\" ;;\n"
            "    CODENV_EXAM_SPLIT_OUT=*) out=\"${tok#*=}\" ;;\n"
            "  esac\n"
            "done\n"
            "printf 'PRIO=%s|ROLE=%s\\n' \"${HEAVY_LOCK_PRIORITY:-<unset>}\" \"$role\" >> \"$FAKE_HL_LOG\"\n"
            "if [ -n \"${FAKE_HL_FAIL_C587_RC:-}\" ] && [ \"$role\" = \"c587\" ]; then\n"
            "  exit \"$FAKE_HL_FAIL_C587_RC\"\n"
            "fi\n"
            "if [ \"${FAKE_HL_EXEC_RUN_MJS:-0}\" = \"1\" ]; then\n"
            "  # 直接將 env 轉交給 node run.mjs（避免在單測內掃描真機 Preferences）\n"
            "  args=()\n"
            "  in_env=0\n"
            "  saw_script=0\n"
            "  env_kv=()\n"
            "  for tok in \"$@\"; do\n"
            "    if [ \"$in_env\" -eq 0 ] && [ \"$tok\" = \"env\" ]; then in_env=1; continue; fi\n"
            "    if [ \"$saw_script\" -eq 0 ]; then\n"
            "      case \"$tok\" in\n"
            "        *=*) env_kv+=(\"$tok\") ;;\n"
            "        *) saw_script=1 ;;\n"
            "      esac\n"
            "      continue\n"
            "    fi\n"
            "    args+=(\"$tok\")\n"
            "  done\n"
            "  env \"${env_kv[@]}\" node \"$FAKE_HL_RUN_MJS\" \"${args[@]}\"\n"
            "  exit $?\n"
            "fi\n"
            "if [ -n \"$out\" ]; then\n"
            "  printf '{\"role\":\"%s\",\"passed\":1,\"failed\":0,\"skippedCount\":0,\"reusedCount\":0,\"runnableSelectedCount\":1,\"selectedCount\":2,\"summaryLabel\":\"dev\",\"hasResume\":false,\"resumePlanOut\":\"\",\"historyFile\":null}\\n' \"$role\" > \"$out\"\n"
            "fi\n"
            "exit 0\n",
            encoding="utf-8",
        )
        fake_hl.chmod(0o755)
        ids_only_c587 = td_p / "ids-only-c587.txt"
        ids_only_c587.write_text("# comment\nC587 # stress\n", encoding="utf-8")
        ids_mixed = td_p / "ids-mixed.txt"
        ids_mixed.write_text("R01\nR02\nC587\n", encoding="utf-8")
        ids_without = td_p / "ids-without.txt"
        ids_without.write_text("# C587\nC586\n", encoding="utf-8")

        base_prio_env = dict(os.environ)
        for _k in ("CODENV_HEAVY_HELD", "HEAVY_LOCK_PRIORITY", "EXAM_APP",
                   "CODENV_EXAM_SPLIT_ROLE", "CODENV_EXAM_SPLIT_OUT",
                   "CODENV_EXAM_SPLIT_STARTED_AT", "CODENV_EXAM_SPLIT_RUN_ID"):
            base_prio_env.pop(_k, None)
        base_prio_env["PATH"] = f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        base_prio_env["FAKE_HL_LOG"] = str(hl_log)
        base_prio_env["FAKE_HL_LOCK_GUARD"] = str(lock_guard)
        base_prio_env["FAKE_HL_RUN_MJS"] = str(run_mjs)
        base_prio_env["EXAM_HISTORY_FILE"] = str(td_p / "exam-history.jsonl")

        def run_exam_calls(*args, extra_env=None):
            hl_log.unlink(missing_ok=True)
            env_c = dict(base_prio_env)
            if extra_env:
                env_c.update(extra_env)
            res = subprocess.run([str(exam_sh), *args], env=env_c, capture_output=True, text=True, timeout=20)
            calls = hl_log.read_text(encoding="utf-8").splitlines() if hl_log.exists() else []
            return res.returncode, calls, res.stdout, res.stderr

        two_phase = ["PRIO=<unset>|ROLE=batch", "PRIO=normal|ROLE=c587"]
        prio_cases = [
            ("dev", ("dev",), two_phase),
            ("all", ("all",), two_phase),
            ("dev --ids mixed", ("dev", "--ids", str(ids_mixed)), two_phase),
            ("--ids mixed (default mode)", ("--ids", str(ids_mixed)), two_phase),
            ("holdout --require only C587", ("holdout", "--require", str(ids_only_c587)), two_phase),
            ("holdout --require all", ("holdout", "--require", "all"), two_phase),
            ("dev --ids only C587", ("dev", "--ids", str(ids_only_c587)), ["PRIO=normal|ROLE=<none>"]),
            ("--ids only C587 (default mode)", ("--ids", str(ids_only_c587)), ["PRIO=normal|ROLE=<none>"]),
            ("holdout", ("holdout",), ["PRIO=<unset>|ROLE=<none>"]),
            ("dev --ids without C587", ("dev", "--ids", str(ids_without)), ["PRIO=<unset>|ROLE=<none>"]),
            ("--ids without C587 (default mode)", ("--ids", str(ids_without)), ["PRIO=<unset>|ROLE=<none>"]),
        ]
        prio_results = {}
        for lbl, argv, _ in prio_cases:
            rc_c, calls_c, _, err_c = run_exam_calls(*argv)
            prio_results[lbl] = (rc_c, calls_c, err_c.strip())
        rep.check("scripts/exam.sh 含一般題＋C587 時先低優先權跑一般題並釋放鎖、再獨立正常優先權只跑 C587（僅 C587 走單次正常優先權、無 C587 維持預設低優先權）",
                  all(prio_results[lbl][:2] == (0, exp) for lbl, _, exp in prio_cases),
                  prio_results)

        # 端到端合併總結驗證：實跑 R01＋R02＋C587（略過、必跑失敗、第二階段鎖逾時 fail-closed、以及 release.sh CODENV_HEAVY_HELD=1 單趟）
        hist_e2e = td_p / "hist-e2e.jsonl"
        rc_skip, calls_skip, out_skip, _ = run_exam_calls(
            "dev", "--ids", str(ids_mixed),
            extra_env={"FAKE_HL_EXEC_RUN_MJS": "1", "EXAM_HISTORY_FILE": str(hist_e2e)},
        )
        hist_rows = [json.loads(ln) for ln in hist_e2e.read_text(encoding="utf-8").splitlines() if ln.strip()] if hist_e2e.exists() else []
        run_ids_seen = {r["runId"] for r in hist_rows}
        rep.check("scripts/exam.sh 兩階段實跑 R01+R02+C587（未設 EXAM_APP）：合併單一總結（通過 2、失敗 0、略過 1、應跑 2）且共用同一 runId",
                  rc_skip == 0
                  and calls_skip == two_phase
                  and out_skip.count("總結：") == 1
                  and "總結：通過 2、失敗 0、略過 1（dev）" in out_skip
                  and "應跑：2" in out_skip
                  and "略過 C587 " in out_skip
                  and len(hist_rows) == 3
                  and len(run_ids_seen) == 1,
                  (rc_skip, calls_skip, out_skip.strip(), len(hist_rows), run_ids_seen))

        rc_req_fail, calls_rf, out_rf, _ = run_exam_calls(
            "dev", "--ids", str(ids_mixed), "--require", str(ids_only_c587),
            extra_env={"FAKE_HL_EXEC_RUN_MJS": "1", "EXAM_HISTORY_FILE": str(td_p / "hist-rf.jsonl")},
        )
        rep.check("scripts/exam.sh 兩階段必跑 C587 被略過時合併總結計入失敗（通過 2、失敗 1、略過 0、應跑 3）並回傳非 0",
                  rc_req_fail != 0
                  and calls_rf == two_phase
                  and out_rf.count("總結：") == 1
                  and "總結：通過 2、失敗 1、略過 0（dev；必跑 1 題）" in out_rf
                  and "應跑：3" in out_rf,
                  (rc_req_fail, out_rf.strip()))

        rc_hl75, calls_75, out_75, _ = run_exam_calls(
            "dev", "--ids", str(ids_mixed),
            extra_env={"FAKE_HL_EXEC_RUN_MJS": "1", "FAKE_HL_FAIL_C587_RC": "75", "EXAM_HISTORY_FILE": str(td_p / "hist-75.jsonl")},
        )
        rep.check("scripts/exam.sh 第二階段 heavy-lock 失敗（exit 75）時 fail-closed：不漏算 C587，計入失敗 1 並回傳非 0",
                  rc_hl75 != 0
                  and calls_75 == two_phase
                  and "失敗 C587（獨立正常優先權階段未完成，結束碼 75）" in out_75
                  and "總結：通過 2、失敗 1、略過 0（dev）" in out_75
                  and "應跑：3" in out_75,
                  (rc_hl75, out_75.strip()))

        # 驗證 (a) 呼叫端預設帶 HEAVY_LOCK_PRIORITY=normal 時，一般題階段與無 C587 路徑仍強制清除為低優先權；
        #      (b) 第一階段 heavy-lock 異常回傳 0 但未產出 batch.json 時必須回傳非 0（不可誤回 0）；
        #      (c) --ids／--require 指向無寫入端 FIFO 時立即拒絕（exit 2）不阻塞。
        rc_caller_norm_mix, calls_cnm, _, _ = run_exam_calls(
            "dev", "--ids", str(ids_mixed),
            extra_env={"HEAVY_LOCK_PRIORITY": "normal"},
        )
        rc_caller_norm_no, calls_cnn, _, _ = run_exam_calls(
            "dev", "--ids", str(ids_without),
            extra_env={"HEAVY_LOCK_PRIORITY": "normal"},
        )
        rep.check("scripts/exam.sh 即使外層帶 HEAVY_LOCK_PRIORITY=normal，一般題階段與無 C587 批次仍強制低優先權",
                  rc_caller_norm_mix == 0 and calls_cnm == two_phase
                  and rc_caller_norm_no == 0 and calls_cnn == ["PRIO=<unset>|ROLE=<none>"],
                  (rc_caller_norm_mix, calls_cnm, rc_caller_norm_no, calls_cnn))

        fifo_path = td_p / "unopened.fifo"
        os.mkfifo(fifo_path)
        rc_fifo_ids, _, _, err_fifo_ids = run_exam_calls("dev", "--ids", str(fifo_path))
        rc_fifo_req, _, _, err_fifo_req = run_exam_calls("dev", "--require", str(fifo_path))
        rep.check("scripts/exam.sh 拒絕非一般檔案（無寫入端 FIFO）之 --ids／--require，立即 exit 2 不阻塞",
                  rc_fifo_ids == 2 and "一般檔案" in err_fifo_ids
                  and rc_fifo_req == 2 and "一般檔案" in err_fifo_req,
                  (rc_fifo_ids, err_fifo_ids.strip(), rc_fifo_req, err_fifo_req.strip()))

        no_batch_hl = fake_bin / "heavy-lock-nobatch"
        no_batch_hl.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        no_batch_hl.chmod(0o755)
        nb_bin = td_p / "bin-nb"
        nb_bin.mkdir()
        (nb_bin / "heavy-lock").symlink_to(no_batch_hl)
        nb_env = dict(base_prio_env)
        nb_env["PATH"] = f"{nb_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}"
        r_nobatch = subprocess.run([str(exam_sh), "dev", "--ids", str(ids_mixed)],
                                   env=nb_env, capture_output=True, text=True, timeout=10)
        rep.check("scripts/exam.sh 第一階段未產出結果檔即使 heavy-lock 回傳 0 仍 fail-closed 回傳 1",
                  r_nobatch.returncode == 1 and "第一階段一般題考卷未產出結果" in r_nobatch.stderr,
                  (r_nobatch.returncode, r_nobatch.stderr.strip()))

        # 驗證出版路徑（CODENV_HEAVY_HELD=1）：不拆兩階段，單趟執行仍涵蓋 C587 並算進總結
        held_env = dict(base_prio_env)
        held_env["CODENV_HEAVY_HELD"] = "1"
        held_env["EXAM_HISTORY_FILE"] = str(td_p / "hist-held.jsonl")
        r_held = subprocess.run([os.sys.executable if False else "node", str(run_mjs), "dev", "--ids", str(ids_mixed)],
                                env=held_env, capture_output=True, text=True, timeout=20)
        hl_log.unlink(missing_ok=True)
        # 用假重入環境確認 exam.sh 在 CODENV_HEAVY_HELD=1 時完全不呼叫 heavy-lock
        held_check_sh = subprocess.run(
            ["bash", "-c", 'grep -q "z.*CODENV_HEAVY_HELD" "$1"', "_", str(exam_sh)],
            capture_output=True, text=True, timeout=5,
        )
        rep.check("出版路徑（CODENV_HEAVY_HELD=1）維持單趟執行且 C587 結果完整計入總結",
                  r_held.returncode == 0
                  and held_check_sh.returncode == 0
                  and "略過 C587 " in r_held.stdout
                  and "總結：通過 2、失敗 0、略過 1（dev）" in r_held.stdout,
                  (r_held.returncode, r_held.stdout.strip()))

        # 驗證清單快照防 TOCTOU：排隊期間原 --ids／--require 被加入 C587，鎖內收到的快照內容不變且結束後自動清理快照目錄
        snap_check_hl = fake_bin / "heavy-lock"
        snap_check_hl.write_text(
            "#!/bin/sh\n"
            "set -eu\n"
            "printf 'C587\\n' >> \"$MUTATE_TARGET\"\n"
            "while [ \"$#\" -gt 0 ]; do\n"
            "  if [ \"$1\" = \"--ids\" ] || [ \"$1\" = \"--require\" ]; then\n"
            "    shift\n"
            "    printf 'SNAP_PATH=%s\\n' \"$1\"\n"
            "    printf 'SNAP_BODY=%s\\n' \"$(tr '\\n' ',' < \"$1\")\"\n"
            "    exit 0\n"
            "  fi\n"
            "  shift\n"
            "done\n"
            "exit 2\n",
            encoding="utf-8",
        )
        snap_check_hl.chmod(0o755)
        toctou_ok = True
        toctou_details = {}
        for flag in ("--ids", "--require"):
            mut_file = td_p / f"mut-{flag.lstrip('-')}.txt"
            mut_file.write_text("C586\n", encoding="utf-8")
            env_t = dict(base_prio_env)
            env_t["MUTATE_TARGET"] = str(mut_file)
            r_t = subprocess.run([str(exam_sh), "holdout", flag, str(mut_file)], env=env_t, capture_output=True, text=True, timeout=10)
            kv = dict(line.split("=", 1) for line in r_t.stdout.splitlines() if "=" in line)
            snap_path = Path(kv.get("SNAP_PATH", "")) if kv.get("SNAP_PATH") else None
            snap_cleaned = (snap_path is not None) and (not snap_path.exists()) and (not snap_path.parent.exists())
            ok_one = (
                r_t.returncode == 0
                and snap_path is not None
                and snap_path != mut_file
                and kv.get("SNAP_BODY") == "C586,"
                and "C587" in mut_file.read_text(encoding="utf-8")
                and snap_cleaned
            )
            toctou_details[flag] = (r_t.returncode, kv, snap_cleaned)
            if not ok_one:
                toctou_ok = False
        rep.check("scripts/exam.sh 排鎖前快照 --ids／--require 清單防 TOCTOU，鎖內讀不可變快照且結束後清理暫存",
                  toctou_ok, toctou_details)


def check_c587_and_release_policy(rep: Report, root: Path):
    native_src = (root / "scripts/exam/native.sh").read_text(encoding="utf-8")
    m_c587 = re.search(r"(?m)^C587\)(?P<body>[\s\S]*?)^\s*;;\s*$", native_src)
    c587_body = m_c587.group("body") if m_c587 else ""
    rep.check("native.sh 含 C587 案例且完全不存取／不列檔／不 stat 正式 usage 快取",
              bool(c587_body)
              and "expanduser" not in c587_body
              and ".stat()" not in c587_body
              and "REAL_BEFORE" not in c587_body
              and "REAL_AFTER" not in c587_body
              and "usage-*.json" not in c587_body)
    rep.check("native.sh C587 以 AGY_SWAP_*／XDG_STATE_HOME 暫存隔離目錄驗產品只寫 --state-dir 暫存",
              "AGY_SWAP_DIR=" in c587_body
              and "AGY_SWAP_STATE_DIR=" in c587_body
              and "XDG_STATE_HOME=" in c587_body
              and "ISO_STRAY" in c587_body)
    rep.check("native.sh C587 門檻改依 EFF=min(12, NCPU) × 60% 計算且不寫死 1100 或 12 核（核心數 >20 不超過 12 worker 上限）",
              "sysctl -n hw.ncpu" in c587_body
              and 'EFF="$NCPU"' in c587_body
              and '[ "$EFF" -gt 12 ]' in c587_body
              and "EFF=12" in c587_body
              and "EFF * 60" in c587_body
              and "NCPU * 60" not in c587_body
              and '--min-cpu "$MIN_CPU"' in c587_body
              and "1100" not in c587_body
              and "12 核" not in c587_body)
    # 實測 C587 門檻計算邏輯於 10／12／24 核之輸出（24 核須上限 720% 而非 1440%）
    formula_check = subprocess.run(
        ["bash", "-c", 'for NCPU in 10 12 24; do EFF="$NCPU"; if [ "$EFF" -gt 12 ]; then EFF=12; fi; echo "$NCPU:$(( EFF * 60 ))"; done'],
        capture_output=True, text=True, timeout=5,
    )
    rep.check("native.sh C587 EFF=min(12, NCPU)*60 於 10／12／24 核分別得 600／720／720",
              formula_check.returncode == 0 and formula_check.stdout.strip().splitlines() == ["10:600", "12:720", "24:720"],
              formula_check.stdout.strip())

    # 驗證 C587 計時不再用兩個獨立 python3 monotonic 行程相減、耗時 <= 0 判失敗，並實測 sleep 2 與 total_cpu log 保留
    def extract_bash_fn(src: str, fn_name: str) -> str:
        m = re.search(rf"(?m)^[ \t]*{re.escape(fn_name)}\(\)\s*\{{[\s\S]*?^[ \t]*\}}\s*$", src)
        return m.group(0) if m else ""

    fn_run_timed = extract_bash_fn(c587_body, "c587_run_timed")
    fn_elapsed_ok = extract_bash_fn(c587_body, "c587_elapsed_ok")
    fn_emit_log = extract_bash_fn(c587_body, "c587_emit_round_log")
    body_without_run_timed = c587_body.replace(fn_run_timed, "") if fn_run_timed else c587_body
    body_without_helpers = body_without_run_timed.replace(fn_elapsed_ok, "").replace(fn_emit_log, "")

    rep.check("native.sh C587 不再用兩個獨立 monotonic 行程相減，改由單一行程 c587_run_timed 包住加壓指令計時",
              bool(fn_run_timed)
              and bool(fn_elapsed_ok)
              and bool(fn_emit_log)
              and len(re.findall(r"\bpython3\b", fn_run_timed)) == 1
              and re.search(r"python3\s+-c[^\n]*monotonic", c587_body) is None
              and "monotonic" not in body_without_run_timed
              and "c587_run_timed " in body_without_helpers
              and "c587_elapsed_ok " in body_without_helpers
              and "c587_emit_round_log " in body_without_helpers
              and 'tail -n 5 "$LOG_R"' not in body_without_helpers)

    if fn_run_timed and fn_elapsed_ok and fn_emit_log:
        helpers_sh = "\n".join([fn_run_timed, fn_elapsed_ok, fn_emit_log])
        with tempfile.TemporaryDirectory(prefix="c586-c587-timer-") as td_timer:
            td_path = Path(td_timer)
            helper_file = td_path / "c587-helpers.sh"
            helper_file.write_text(helpers_sh + "\n", encoding="utf-8")

            # 1) 實測 sleep 2 假指令：計時落在 2～5 秒、回傳碼 0 且 c587_elapsed_ok 通過
            sleep_log = td_path / "sleep2.log"
            sleep_elapsed = td_path / "sleep2.elapsed"
            r_sleep = subprocess.run(
                ["bash", "-euo", "pipefail", "-c",
                 'source "$1"; c587_run_timed "$2" "$3" /bin/sleep 2; rc=$?; el=$(cat "$3"); ok=$(c587_elapsed_ok "$el"); printf "%s|%s|%s\\n" "$rc" "$el" "$ok"',
                 "_", str(helper_file), str(sleep_log), str(sleep_elapsed)],
                capture_output=True, text=True, timeout=15,
            )
            parts = r_sleep.stdout.strip().split("|")
            try:
                sleep_rc = int(parts[0])
                sleep_sec = float(parts[1])
                sleep_ok = parts[2]
            except (IndexError, ValueError):
                sleep_rc, sleep_sec, sleep_ok = -1, -1.0, ""
            rep.check("native.sh C587 c587_run_timed 實測 sleep 2 假指令計時落在 2～5 秒且判定通過",
                      r_sleep.returncode == 0 and sleep_rc == 0 and 2.0 <= sleep_sec <= 5.0 and sleep_ok == "yes",
                      (r_sleep.returncode, r_sleep.stdout.strip(), r_sleep.stderr.strip()))

            # 2) 非 0 結束碼與 stderr 合併至 log 保留
            fail_log = td_path / "fail.log"
            fail_elapsed = td_path / "fail.elapsed"
            r_fail_cmd = subprocess.run(
                ["bash", "-euo", "pipefail", "-c",
                 'source "$1"; set +e; c587_run_timed "$2" "$3" /bin/bash -c "echo boom-err >&2; sleep 0.2; exit 7"; rc=$?; set -e; printf "%s|%s\\n" "$rc" "$(cat "$3")"',
                 "_", str(helper_file), str(fail_log), str(fail_elapsed)],
                capture_output=True, text=True, timeout=10,
            )
            f_parts = r_fail_cmd.stdout.strip().split("|")
            try:
                fail_rc = int(f_parts[0])
                fail_sec = float(f_parts[1])
            except (IndexError, ValueError):
                fail_rc, fail_sec = -1, -1.0
            rep.check("native.sh C587 c587_run_timed 原樣保留非 0 結束碼、捕捉 stderr 且耗時 > 0",
                      r_fail_cmd.returncode == 0 and fail_rc == 7 and fail_sec > 0.0
                      and "boom-err" in fail_log.read_text(encoding="utf-8", errors="replace"),
                      (r_fail_cmd.returncode, r_fail_cmd.stdout.strip(), fail_log.read_text(encoding="utf-8", errors="replace") if fail_log.exists() else ""))

            # 3) 耗時為 0、負數、非數字、NaN/Inf、>= 90 皆視為失敗；(0, 90) 內合法值通過
            bad_samples = ["0", "0.0", "0.00", "-0.0", "-0.01", "-1", "-42.5", "90", "90.00", "90.01", "120", "", "abc", "nan", "inf", "-inf"]
            good_samples = ["0.01", "2.05", "89.99"]
            check_script = 'source "$1"; shift; for v in "$@"; do printf "%s=%s\\n" "$v" "$(c587_elapsed_ok "$v")"; done'
            r_bad = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", check_script, "_", str(helper_file), *bad_samples],
                capture_output=True, text=True, timeout=15,
            )
            r_good = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", check_script, "_", str(helper_file), *good_samples],
                capture_output=True, text=True, timeout=15,
            )
            bad_out = r_bad.stdout.splitlines()
            good_out = r_good.stdout.splitlines()
            rep.check("native.sh C587 耗時為 0／負數／無效值／>= 90 秒一律判失敗，(0, 90) 內合法值判通過",
                      r_bad.returncode == 0
                      and bad_out == [f"{v}=no" for v in bad_samples]
                      and r_good.returncode == 0
                      and good_out == [f"{v}=yes" for v in good_samples],
                      (bad_out, good_out, r_bad.stderr.strip(), r_good.stderr.strip()))

            # 4) c587_emit_round_log 完整保留 cpu-stress-run.sh 的 total_cpu 行（不被 tail -n 5 切掉）且短 log 不重複
            cpu_line = "[cpu-stress-run] workers=12 alive=12 max_sec=150 total_cpu=732.4% min_cpu=600%"
            long_log = td_path / "long-round.log"
            long_log.write_text(
                "\n".join([cpu_line] + [f"PASS：item {i}" for i in range(1, 16)]) + "\n",
                encoding="utf-8",
            )
            short_log = td_path / "short-round.log"
            short_log.write_text(
                "\n".join([cpu_line, "PASS：item 1", "PASS：C494 全部 137 項通過"]) + "\n",
                encoding="utf-8",
            )
            empty_cpu_log = td_path / "no-cpu.log"
            empty_cpu_log.write_text("line1\nline2\n", encoding="utf-8")

            r_log_long = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", 'source "$1"; c587_emit_round_log "$2"', "_", str(helper_file), str(long_log)],
                capture_output=True, text=True, timeout=10,
            )
            r_log_short = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", 'source "$1"; c587_emit_round_log "$2"', "_", str(helper_file), str(short_log)],
                capture_output=True, text=True, timeout=10,
            )
            r_log_nocpu = subprocess.run(
                ["bash", "-euo", "pipefail", "-c", 'source "$1"; c587_emit_round_log "$2"', "_", str(helper_file), str(empty_cpu_log)],
                capture_output=True, text=True, timeout=10,
            )
            long_lines = r_log_long.stdout.splitlines()
            short_lines = r_log_short.stdout.splitlines()
            rep.check("native.sh C587 每輪 log 完整保留 cpu-stress-run.sh 的 total_cpu 行與最後 5 行（短 log 不重複、無該行不報錯）",
                      r_log_long.returncode == 0
                      and long_lines == [cpu_line, "PASS：item 11", "PASS：item 12", "PASS：item 13", "PASS：item 14", "PASS：item 15"]
                      and r_log_short.returncode == 0
                      and short_lines.count(cpu_line) == 1
                      and r_log_nocpu.returncode == 0
                      and r_log_nocpu.stdout.splitlines() == ["line1", "line2"],
                      (long_lines, short_lines, r_log_nocpu.returncode))

    req_lines = [
        ln.strip()
        for ln in (root / "scripts/exam/release-required.txt").read_text(encoding="utf-8").splitlines()
        if ln.strip() and not ln.strip().startswith("#")
    ]
    rep.check("release-required.txt 保留 C586 且不包含 C587",
              "C586" in req_lines and "C587" not in req_lines, req_lines)

    cases = json.loads((root / "scripts/exam/dev/cases.json").read_text(encoding="utf-8"))
    c587_case = next((c for c in cases if c.get("id") == "C587"), None)
    desc = (c587_case or {}).get("description", "")
    name = (c587_case or {}).get("name", "")
    rep.check("dev/cases.json 的 C587 描述含「不在 release-required，需要時手動／夜間批次跑」且不含正式 stat 檢查",
              "不在 release-required，需要時手動／夜間批次跑" in desc
              and "前後 stat 未變動" not in desc,
              desc)
    rep.check("dev/cases.json 的 C587 名稱與描述改為 12 個加壓 worker、門檻依核心數 60% 且不含 1100／12 核",
              "12 個加壓 worker" in name
              and "12 個加壓 worker，門檻依核心數 60%" in desc
              and "1100" not in desc
              and "12 核" not in name
              and "12 核" not in desc,
              (name, desc))


def check_prod_state_guard_fail_closed(rep: Report, root: Path):
    guard_path = root / "scripts/exam/prod_state_guard.py"
    guard_src = guard_path.read_text(encoding="utf-8")
    m_scan = re.search(r"(?m)^def _scan\([\s\S]*?^def check_real_paths_marker_free\(", guard_src)
    scan_body = m_scan.group(0) if m_scan else ""
    rep.check("prod_state_guard._scan 不再以 except OSError: pass 吞錯誤，且 os.walk 具 onerror 回報",
              bool(scan_body)
              and re.search(r"except\s+OSError\s*:\s*\n\s*pass\b", scan_body) is None
              and "onerror=" in scan_body)

    psg = load_module(guard_path, "prod_state_guard_c586")
    marker = psg.new_marker()
    rep.check("C586 執行身分為非 root（chmod 000 權限測試有效）", os.geteuid() != 0, os.geteuid())

    with tempfile.TemporaryDirectory(prefix="c586-psg-") as td:
        base = Path(td)
        clean_dir = base / "clean"
        clean_dir.mkdir()
        (clean_dir / "ok.json").write_text('{"k": "v"}', encoding="utf-8")

        hit_dir = base / "hit"
        hit_dir.mkdir()
        (hit_dir / "hit.json").write_text(f'{{"k": "{marker}"}}', encoding="utf-8")

        unreadable_top_file = base / "secret.json"
        unreadable_top_file.write_text('{"k": "v"}', encoding="utf-8")

        dir_with_unreadable_file = base / "dir-bad-file"
        dir_with_unreadable_file.mkdir()
        nested_bad_file = dir_with_unreadable_file / "locked.json"
        nested_bad_file.write_text('{"k": "v"}', encoding="utf-8")

        unreadable_dir = base / "locked-dir"
        unreadable_dir.mkdir()
        (unreadable_dir / "inside.json").write_text('{"k": "v"}', encoding="utf-8")

        parent_with_locked_sub = base / "parent-walk"
        locked_sub = parent_with_locked_sub / "sub"
        locked_sub.mkdir(parents=True)
        (locked_sub / "deep.json").write_text('{"k": "v"}', encoding="utf-8")

        locked_parent = base / "locked-parent"
        locked_parent.mkdir()
        hidden_child = locked_parent / "child.json"
        hidden_child.write_text('{"k": "v"}', encoding="utf-8")

        unreadable_state = base / "fake-prod-state.json"
        unreadable_state.write_text('{"chats": []}', encoding="utf-8")

        missing_path = base / "does-not-exist.json"

        chmod_restore = [
            (unreadable_top_file, 0o600),
            (nested_bad_file, 0o600),
            (unreadable_dir, 0o700),
            (locked_sub, 0o700),
            (locked_parent, 0o700),
            (unreadable_state, 0o600),
        ]

        def run_guard_check(items):
            recorded = []
            psg.check_real_paths_marker_free(
                lambda lbl, ok, det="": recorded.append((lbl, bool(ok), str(det))),
                "[unit]",
                items,
                marker,
            )
            return recorded

        old_prod_state = psg.PROD_STATE_JSON
        old_temp_root = psg.TEMP_ROOT
        control_temp_root = base / "psg-temp-root"
        control_temp_root.mkdir()
        psg.TEMP_ROOT = control_temp_root
        try:
            for p, _ in chmod_restore:
                os.chmod(p, 0o000)

            # 1) 乾淨目錄＋不存在路徑：通過且對照組通過
            r_clean = run_guard_check([(clean_dir, "content"), (missing_path, "content")])
            rep.check("prod_state_guard 乾淨目錄與不存在路徑皆通過（含內建對照組）",
                      len(r_clean) == 2 and all(ok for _, ok, _ in r_clean), r_clean)

            # 2) 命中標記：主檢查判失敗、對照組通過
            r_hit = run_guard_check([(hit_dir, "content")])
            rep.check("prod_state_guard 命中標記時判失敗",
                      len(r_hit) == 2 and (not r_hit[0][1]) and r_hit[1][1], r_hit)

            # 3) 目錄內有不可讀檔案（mode='content'）：fail-closed 判失敗
            h_f, e_f = psg._scan(dir_with_unreadable_file, marker, "content")
            r_bad_file = run_guard_check([(dir_with_unreadable_file, "content")])
            rep.check("prod_state_guard 目錄內檔案讀不了（chmod 000）時 fail-closed 判失敗",
                      not h_f and bool(e_f) and len(r_bad_file) == 2 and (not r_bad_file[0][1]) and r_bad_file[1][1],
                      (e_f, r_bad_file))

            # 4) 頂層檔案不可讀（mode='content'）：fail-closed 判失敗
            h_tf, e_tf = psg._scan(unreadable_top_file, marker, "content")
            r_top_file = run_guard_check([(unreadable_top_file, "content")])
            rep.check("prod_state_guard 頂層檔案讀不了（chmod 000）時 fail-closed 判失敗",
                      not h_tf and bool(e_tf) and len(r_top_file) == 2 and (not r_top_file[0][1]) and r_top_file[1][1],
                      (e_tf, r_top_file))

            # 5) 目錄本身不可讀（content 與 names）及 os.walk 子目錄不可讀：全數 fail-closed
            _, e_dc = psg._scan(unreadable_dir, marker, "content")
            _, e_dn = psg._scan(unreadable_dir, marker, "names")
            _, e_sub = psg._scan(parent_with_locked_sub, marker, "content")
            _, e_par = psg._scan(hidden_child, marker, "content")
            _, e_mode = psg._scan(clean_dir, marker, "invalid-mode")
            r_sub = run_guard_check([(parent_with_locked_sub, "content")])
            rep.check("prod_state_guard 不可讀目錄（content／names）、不可讀子目錄、不可穿越父目錄與未知模式全數 fail-closed",
                      bool(e_dc) and bool(e_dn) and bool(e_sub) and bool(e_par) and bool(e_mode)
                      and len(r_sub) == 2 and (not r_sub[0][1]) and r_sub[1][1],
                      (e_dc, e_dn, e_sub, e_par, e_mode, r_sub))

            # 6) check_prod_state_untouched 讀不了目標檔時也 fail-closed（以暫存檔替換 PROD_STATE_JSON，不碰正式檔）
            psg.PROD_STATE_JSON = unreadable_state
            st_dir = psg.TEMP_ROOT / f"c586-psg-{marker}"
            rec_state = []
            psg.check_prod_state_untouched(
                lambda lbl, ok, det="": rec_state.append((lbl, bool(ok), str(det))),
                marker,
                [st_dir],
                "[unit-state]",
            )
            rep.check("prod_state_guard check_prod_state_untouched 讀不了目標檔時 fail-closed 判失敗",
                      len(rec_state) == 3 and (not rec_state[0][1]) and "fail-closed" in rec_state[0][2]
                      and rec_state[1][1] and rec_state[2][1],
                      rec_state)
        finally:
            psg.PROD_STATE_JSON = old_prod_state
            psg.TEMP_ROOT = old_temp_root
            for p, mode in chmod_restore:
                try:
                    os.chmod(p, mode)
                except OSError:
                    pass


def main():
    if len(sys.argv) != 3 or sys.argv[1] != "C586":
        print("用法：c494-stress-logic.py C586 <worktree 根目錄>", file=sys.stderr)
        return 2
    root = Path(sys.argv[2]).resolve()
    rep = Report()
    print("C586 開始（純邏輯契約與探針快速路徑實測）")
    check_swift_contracts(rep, root)
    mod = check_probe_flags_and_brothers(rep, root)
    check_fast_wrapper_behavior(rep, mod)
    check_stress_script(rep, root)
    check_c587_and_release_policy(rep, root)
    check_prod_state_guard_fail_closed(rep, root)
    if rep.total == 0:
        print("FAIL：C586 0 項斷言")
        return 1
    if rep.failed:
        print(f"FAIL：C586 {rep.failed}/{rep.total} 項失敗")
        return 1
    print(f"PASS：C586 全部 {rep.total} 項通過")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
