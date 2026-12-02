#!/usr/bin/env python3
"""B1 實機整合探針：背景聊天室的閒置回收，與 cross-session 往來的保留期。

場景（隔離 --state-dir 測試實例；假 Claude 為 rc0701-fake-claude.py）：
  總指揮 CrossChief 不回收。工作聊天室 CrossA、CrossB 送 [[CROSS]]（這輪吐一個 SendMessage tool_use，算 cross-session 往來），
  CrossC 送 [[OK:…]]（沒有往來）。三個都是 codenv-todo new 建的、沒擺進版面的聊天室（背景、不在畫面上）。
  App 帶 --bg-idle-seconds 8 --cross-keep-seconds 40。
判定（只看程序 pid 與 ps 狀態，不看畫面）：
  (a) CrossC 送出後被收掉，且不早於 8 秒（閒置門檻）、不晚於 45 秒。
  (b) CrossC 被收的那一刻 CrossA、CrossB 仍活著；送出後 38 秒內 CrossA、CrossB 全程活著（保留期內）。
  (c) 保留期過期後 CrossA、CrossB 也被收掉，且不早於送出後 38 秒（不是永遠保留）。
  (d) 總指揮程序全程活著。
回收時機（讀程式確認）：
  Workspace.swift releaseBackgroundIdle：候選＝ woken 且沒擺進版面的聊天室（commanderNewChat 與 send 都會 woken.insert），
  加上 commander 模式下背景 Session 的格子；扣掉總指揮；近 crossSessionKeepSeconds 內有 lastCrossSessionAt 的扣掉；
  閒置計時從候選第一次出現時起算，滿 idleReleaseSeconds 才收。MainWindow.swift 的 Timer.publish(every: 15) 才會呼叫它，
  所以 (a) 實際落在送出後約 14～35 秒，不是 8～15 秒（建好就閒置的聊天室，第一次計時器看到閒置可能發生在送出之前）。
用法：
  cross-keep-live-probe.py [--app <測試 .app>] [--root <暫存資料夾>]
  cross-keep-live-probe.py --expect-prefix-fail [--app <舊版 .app>]
      修前對照：只印 CrossA、CrossB、CrossC 被收與否的事實，不判 pass／fail。舊版也可用環境變數 PRE_FIX_APP 指定。
每次執行都在暫存資料夾下建新的 run-時間-pid 子資料夾，不刪舊紀錄。正式 state.json 只讀：內容不含本次測試的名稱與路徑才算隔離成功
（mtime 只列為事實，正式 App 執行中本來就會自己存檔）。
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import signal
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parent.parent
TODO = HERE.parent / "codenv-todo"
FAKE_CLAUDE_PY = HERE / "rc0701-fake-claude.py"
FAKE_CODEX_PY = HERE / "rc0702-fake-codex.py"
FAKE_AGY = HERE / "fake-agy-noop"
PROBE_APPS = pathlib.Path(os.environ.get("CODENV_PROBE_APPS") or f"/private/tmp/claude-{os.getuid()}/probe-apps")
DEFAULT_APP = PROBE_APPS / "codenv-main2.app"
PRE_FIX_APP = PROBE_APPS / "codenv-v0903.app"
DEFAULT_ROOT = pathlib.Path(f"/private/tmp/claude-{os.getuid()}/cross-keep-live-probe")
FORMAL_STATE = pathlib.Path.home() / "Library/Application Support/codenv/state.json"

BG_IDLE = 8          # --bg-idle-seconds
CROSS_KEEP = 40      # --cross-keep-seconds
TICK = 15            # MainWindow.swift Timer.publish(every: 15) 觸發 releaseBackgroundIdle
KEEP_SAFE = 38       # 保留期內的安全下限（實際至少保留 40 秒，留 2 秒給取樣與送出時間誤差）
DEATH_MAX = 45       # (a) 上限：閒置 8 秒＋最壞兩個計時週期 30 秒＋啟動與結束餘裕
POLL = 0.5
WORKERS = ("CrossA", "CrossB", "CrossC")
CROSS_WORKERS = ("CrossA", "CrossB")
SENDS = (
    ("CrossA", "[[CROSS]] 跨聊天室往來測試（A）"),
    ("CrossB", "[[CROSS]] 跨聊天室往來測試（B）"),
    ("CrossC", "[[OK:C 沒有跨聊天室往來]]"),
)
NEEDLE = {"CrossA": "[[CROSS]]", "CrossB": "[[CROSS]]", "CrossC": "[[OK:"}
FAILED = False

# 假 Claude 的 runner：寫 sessions 登錄（給 codenv-todo wake 找得到），再執行 rc0701-fake-claude.py 並記錄到本次的 log 資料夾
RUNNER_TEMPLATE = '''#!/usr/bin/env python3
import atexit, json, os, pathlib, runpy, signal, sys

sessions_dir = pathlib.Path(__SESSIONS__)
sessions_dir.mkdir(parents=True, exist_ok=True)
sid = ""
name = ""
argv = sys.argv[1:]
for i, a in enumerate(argv):
    if a in ("--session-id", "--resume") and i + 1 < len(argv):
        sid = argv[i + 1]
    elif a == "--name" and i + 1 < len(argv):
        name = argv[i + 1]

reg_file = sessions_dir / f"{os.getpid()}.json"
if sid:
    reg_file.write_text(json.dumps({"pid": os.getpid(), "sessionId": sid, "name": name}, ensure_ascii=False), encoding="utf-8")


def cleanup(*_args):
    try:
        reg_file.unlink(missing_ok=True)
    except Exception:
        pass


atexit.register(cleanup)
signal.signal(signal.SIGTERM, lambda *_a: (cleanup(), sys.exit(0)))
sys.argv = [__FAKE__, __LOG__]
runpy.run_path(__FAKE__, run_name="__main__")
'''


def check(label: str, passed: bool, detail: str = "") -> bool:
    global FAILED
    if not passed:
        FAILED = True
    print(f"{'通過' if passed else '失敗'}：{label}" + (f"；{detail}" if detail else ""), flush=True)
    return passed


def fact(label: str, detail: str = "") -> None:
    print(f"事實：{label}" + (f"；{detail}" if detail else ""), flush=True)


def fmt(x: float | None) -> str:
    return "—" if x is None else f"{x:.1f} 秒"


def stat_sig(p: pathlib.Path) -> tuple[int, int] | None:
    try:
        st = p.stat()
    except FileNotFoundError:
        return None
    return (st.st_mtime_ns, st.st_size)


def wait_for(fn, seconds: float):
    end = time.monotonic() + seconds
    while True:
        value = fn()
        if value or time.monotonic() >= end:
            return value
        time.sleep(0.4)


def ps_table() -> dict[int, tuple[str, str]]:
    """一次讀出全部程序：pid → (狀態, 完整命令列)。-ww 避免命令列被截斷。"""
    r = subprocess.run(
        ["/bin/ps", "-axww", "-o", "pid=,stat=,command="],
        capture_output=True, text=True, timeout=15, check=False, env=dict(os.environ, LC_ALL="C"),
    )
    table: dict[int, tuple[str, str]] = {}
    for line in r.stdout.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) == 3 and parts[0].isdigit():
            table[int(parts[0])] = (parts[1], parts[2])
    return table


def is_alive(pid: int, marker: str, table: dict[int, tuple[str, str]]) -> bool:
    """活著 = os.kill(pid, 0) 能送達、ps 看得到、狀態不是殭屍（Z），而且命令列含本次 runner 路徑（防 PID 重用）。"""
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    row = table.get(pid)
    if row is None:
        return False
    stat, cmd = row
    return (not stat.startswith("Z")) and marker in cmd


def stop_pid(pid: int, marker: str) -> None:
    """逐一 pid 停：先確認身分（命令列含 marker）才送 SIGTERM，5 秒內沒走再 SIGKILL。不用 pkill 全名。"""
    if not is_alive(pid, marker, ps_table()):
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    end = time.monotonic() + 5
    while time.monotonic() < end:
        time.sleep(0.2)
        if not is_alive(pid, marker, ps_table()):
            return
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def resolve_watch_task_bin() -> pathlib.Path:
    env_bin = os.environ.get("CODENV_WATCH_TASK_BIN")
    if env_bin and pathlib.Path(env_bin).is_file():
        return pathlib.Path(env_bin)
    cand_prod = pathlib.Path.home() / ".local/bin/watch-task"
    cand_new = REPO_ROOT / "_task/watch-task.new"
    if cand_prod.is_file() and "--target-id" in cand_prod.read_text(encoding="utf-8", errors="ignore"):
        return cand_prod
    if cand_new.is_file():
        return cand_new
    return cand_prod


class ProbeEnv:
    def __init__(self, app: pathlib.Path, run_dir: pathlib.Path, prefix_mode: bool) -> None:
        self.app = app
        self.dir = run_dir
        self.state = run_dir / "state"
        self.log = run_dir / "log"
        self.proj = run_dir / "proj"
        self.claude_home = self.state / ".claude"
        self.probe_file = self.state / "agy-test-probe.jsonl"
        self.prefix_mode = prefix_mode
        self.chief_id = ""
        self.workers: dict[str, str] = {}
        self.watch_bin = resolve_watch_task_bin()
        for p in (self.state / "compact-state", self.claude_home / "sessions", self.log, self.proj):
            p.mkdir(parents=True, exist_ok=True)
        self.probe_file.write_text("", encoding="utf-8")

        runner = self.dir / "fake-claude-reg.py"
        runner.write_text(
            RUNNER_TEMPLATE.replace("__SESSIONS__", repr(str(self.claude_home / "sessions")))
            .replace("__FAKE__", repr(str(FAKE_CLAUDE_PY)))
            .replace("__LOG__", repr(str(self.log))),
            encoding="utf-8",
        )
        runner.chmod(0o755)
        self.marker = str(runner)  # 程序身分：命令列含這個路徑才算本次的假 Claude
        self.claude_wrapper = self.dir / "fake-claude"
        self.claude_wrapper.write_text(f"#!/bin/sh\nexec python3 {runner} \"$@\"\n", encoding="utf-8")
        self.claude_wrapper.chmod(0o755)
        self.codex_log = self.dir / "codex.log"
        self.codex_log.write_text("", encoding="utf-8")
        self.codex_wrapper = self.dir / "fake-codex"
        self.codex_wrapper.write_text(f"#!/bin/sh\nexec python3 {FAKE_CODEX_PY} {self.codex_log} 1\n", encoding="utf-8")
        self.codex_wrapper.chmod(0o755)

    def start(self) -> bool:
        env = dict(os.environ)
        env["CODENV_COMPACT_DIR"] = str(self.state / "compact-state")
        env["CODENV_POOL_USAGE_FILE"] = str(self.state / "pool-usage.json")
        app_args = [
            "--state-dir", str(self.state), "--background",
            "--test-screen", "ipad", "--test-hidden",
            "-NSAppSleepDisabled", "YES", "-ApplePersistenceIgnoreState", "YES",
            "-interfaceFont", "",
            "--claude-home", str(self.claude_home),
            "--usage-fake",
            "--agy-bin", str(FAKE_AGY),
            "--agy-test-probe", str(self.probe_file),
            "--chat-claude", str(self.claude_wrapper),
            "--codex-bin", str(self.codex_wrapper),
            "--pref", "sidebarMode=commander",
            "--commander-op", f"0.5:new:CrossChief:CrossGroup:{self.proj}:single",
            "--dump-commanders", f"3:{self.dir / 'cmd.json'}",
            "--bg-idle-seconds", str(BG_IDLE),
        ]
        if not self.prefix_mode:
            app_args += ["--cross-keep-seconds", str(CROSS_KEEP)]
        r = subprocess.run(["open", "-g", "-n", str(self.app), "--args", *app_args],
                           env=env, capture_output=True, text=True, timeout=60, check=False)
        if r.returncode != 0:
            print(f"open 回傳 {r.returncode}：{r.stderr.strip()}", file=sys.stderr)
        cmd_json = self.dir / "cmd.json"
        end = time.monotonic() + 45
        while time.monotonic() < end:
            if cmd_json.is_file() and (self.state / "browser" / "socket").exists():
                try:
                    data = json.loads(cmd_json.read_text(encoding="utf-8"))
                except (OSError, json.JSONDecodeError):
                    data = {}
                for s in data.get("sessions", []):
                    if s.get("name") == "CrossChief" and s.get("chiefID"):
                        self.chief_id = str(s["chiefID"])
                        return True
            time.sleep(0.5)
        return False

    def app_pids(self) -> list[int]:
        return [pid for pid, (_stat, cmd) in ps_table().items()
                if str(self.state) in cmd and "/Contents/MacOS/Workbench" in cmd]

    def stop(self) -> list[int]:
        """收尾：先結束測試 App，再逐一 pid 停本次的假 Claude；回傳仍殘留的 pid（應為空）。"""
        for pid in self.app_pids():
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        end = time.monotonic() + 8
        while time.monotonic() < end and self.app_pids():
            time.sleep(0.2)
        for pid in self.app_pids():
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        for pid, (stat, cmd) in ps_table().items():
            if self.marker in cmd and not stat.startswith("Z"):
                stop_pid(pid, self.marker)
        table = ps_table()
        leftovers = {pid for pid, (stat, cmd) in table.items() if self.marker in cmd and not stat.startswith("Z")}
        leftovers.update(self.app_pids())
        return sorted(leftovers)

    def todo(self, *args: str, timeout: int = 60) -> tuple[int, str]:
        env = dict(os.environ)
        env["CODENV_BROWSER_DIR"] = str(self.state / "browser")
        env["CODENV_STATE_DIR"] = str(self.state)
        env["CODENV_CONVERSATION"] = self.chief_id
        env["CODENV_WATCH_TASK_BIN"] = str(self.watch_bin)
        r = subprocess.run([sys.executable, str(TODO), *args], env=env, capture_output=True, text=True,
                           timeout=timeout, check=False)
        return r.returncode, r.stdout + r.stderr

    def new_worker(self, name: str) -> str:
        rc, out = self.todo("new", name, "--engine", "claude")
        m = re.search(r"id ([0-9a-f]{8})", out)
        return m.group(1) if rc == 0 and m else ""

    def send(self, target: str, text: str) -> tuple[int, str]:
        # Claude 聊天室的一般 send 會被拒（CommanderEngine.swift 的 commanderEngineTarget：「這是 Claude 聊天室，請用 SendMessage 傳訊息」），
        # 要帶 --steer 才放行；閒置時 --steer 不改投遞（steerNow 只對 codex／local 生效）。--no-watch：不掛自動監看。
        return self.todo("send", target, text, "--steer", "--no-watch")

    def conv_pid(self, short: str) -> int:
        """讀 <log>/<CONV>.log 裡 rc0701 寫的 '#pid=N start'（第一行，rc0701 的 main() 寫入）；同一聊天室重啟時取最後一筆。"""
        pid = 0
        for p in sorted(self.log.glob("*.log")):
            if not p.name.lower().startswith(short.lower()):
                continue
            for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
                m = re.match(r"#pid=(\d+) start", line)
                if m:
                    pid = int(m.group(1))
        return pid

    def log_has(self, short: str, needle: str) -> bool:
        for p in self.log.glob("*.log"):
            if p.name.lower().startswith(short.lower()) and needle in p.read_text(encoding="utf-8", errors="replace"):
                return True
        return False

    def wait_chief_pid(self) -> tuple[int, str]:
        """總指揮程序：先等 App 自己起來；沒有就送一則 self 訊息叫它起來（同 auto-watch 探針：send self --steer --no-watch）。回傳 (pid, 診斷)。"""
        short = self.chief_id[:8]
        pid = wait_for(lambda: self.conv_pid(short), 10)
        if pid:
            return pid, "App 自行啟動"
        rc, out = self.todo("send", "self", "[[OK:總指揮就緒]]", "--steer", "--no-watch")
        pid = wait_for(lambda: self.conv_pid(short), 25)
        return pid, f"send self rc={rc}：{out.strip()[-160:]}"


def monitor(env: ProbeEnv, pids: dict[str, int], chief_pid: int, send_at: dict[str, float], end_after: float):
    """每 0.5 秒看一次各程序是否還活著；三個工作聊天室都收掉、或到上限就停。回傳 (取樣列, 首次看見死亡的時間, t0)。"""
    t0 = min(send_at.values())
    t_end = max(send_at.values()) + end_after
    watch = dict(pids)
    watch["CrossChief"] = chief_pid
    rows: list[dict] = []
    dead_at: dict[str, float] = {}
    while True:
        now = time.monotonic()
        table = ps_table()
        row: dict = {"t": round(now - t0, 2), "wall": time.strftime("%H:%M:%S")}
        for name, pid in watch.items():
            row[name] = is_alive(pid, env.marker, table)
        rows.append(row)
        for name in WORKERS:
            if not row[name] and name not in dead_at:
                dead_at[name] = row["t"]
        if all(n in dead_at for n in WORKERS) or now >= t_end:
            break
        time.sleep(POLL)
    return rows, dead_at, t0


def evaluate(rows: list[dict], dead_at: dict[str, float], rel: dict[str, float], pids: dict[str, int], chief_pid: int) -> None:
    def since(name: str) -> float | None:
        return dead_at[name] - rel[name] if name in dead_at else None

    c = since("CrossC")
    check("(a) CrossC 送出後被收掉（閒置回收）", c is not None and c <= DEATH_MAX,
          f"送出後 {fmt(c)}；pid={pids['CrossC']}；上限 {DEATH_MAX} 秒（預期約 14～35 秒）")
    check(f"(a) CrossC 被收不早於閒置門檻 {BG_IDLE} 秒", c is not None and c >= BG_IDLE, f"送出後 {fmt(c)}")
    c_row = next((r for r in rows if not r["CrossC"]), None)
    if c_row is None:
        check("(b) CrossC 被收的那一刻 CrossA、CrossB 仍活著", False, "CrossC 取樣到上限仍活著，無從比對")
    else:
        check("(b) CrossC 被收的那一刻 CrossA、CrossB 仍活著", bool(c_row["CrossA"] and c_row["CrossB"]),
              f"t={c_row['t']:.1f}（{c_row['wall']}）；pid A={pids['CrossA']} B={pids['CrossB']}")
    for name in CROSS_WORKERS:
        window = [r for r in rows if r["t"] < rel[name] + KEEP_SAFE]
        check(f"(b) 送出後 {KEEP_SAFE} 秒內 {name} 全程活著（保留期內）",
              bool(window) and all(r[name] for r in window), f"取樣 {len(window)} 次；pid={pids[name]}")
    for name in CROSS_WORKERS:
        s = since(name)
        check(f"(c) {name} 保留期過期後被收掉（不是永遠保留）", s is not None,
              f"送出後 {fmt(s)}；pid={pids[name]}")
        check(f"(c) {name} 不早於保留期（送出後 ≥ {KEEP_SAFE} 秒才收）", s is not None and s >= KEEP_SAFE,
              f"送出後 {fmt(s)}")
    chief_alive = [r["CrossChief"] for r in rows]
    check("(d) 總指揮 CrossChief 程序全程活著", chief_pid > 0 and bool(chief_alive) and all(chief_alive),
          f"pid={chief_pid}；取樣 {len(chief_alive)} 次，活著 {sum(chief_alive)} 次")


def report_facts(rows: list[dict], dead_at: dict[str, float], rel: dict[str, float], pids: dict[str, int]) -> None:
    last_t = rows[-1]["t"] if rows else 0.0
    for name in WORKERS:
        if name in dead_at:
            fact(f"{name} 被收", f"送出後 {dead_at[name] - rel[name]:.1f} 秒；pid={pids[name]}")
        else:
            fact(f"{name} 取樣到上限仍活著", f"取樣至送出後 {last_t - rel[name]:.1f} 秒；pid={pids[name]}")
    fact("總指揮 CrossChief", "全程活著" if rows and all(r["CrossChief"] for r in rows) else "中途不見或未取得")


def scenario(env: ProbeEnv, prefix_mode: bool) -> bool:
    """回傳 False 表示基礎流程（啟動、建聊天室、送出、起程序）就壞了，屬基礎設施失敗。"""
    if not env.start():
        check("測試 App 啟動並出現總指揮 CrossChief（讀 cmd.json）", False, f"cmd.json={env.dir / 'cmd.json'}")
        return False
    check("測試 App 啟動並出現總指揮 CrossChief（讀 cmd.json）", True, f"chief={env.chief_id}")
    chief_pid, diag = env.wait_chief_pid()
    check("總指揮 CrossChief 程序已啟動（pid 取自 log 第一行 #pid）", chief_pid > 0, f"pid={chief_pid}；{diag}")
    if chief_pid <= 0:
        return False
    # 工作聊天室建好後立刻送訊息：codenv-todo new 出來的程序若閒置超過 bg-idle 又遇到計時器，就會被收（實測建立後約 25 秒被收）
    ids = {name: env.new_worker(name) for name in WORKERS}
    check("codenv-todo new 建出 CrossA、CrossB、CrossC（未擺進版面）", all(ids.values()), str(ids))
    if not all(ids.values()):
        return False
    env.workers = ids
    send_at: dict[str, float] = {}
    sent: list[str] = []
    for name, text in SENDS:
        send_at[name] = time.monotonic()
        rc, out = env.send(name, text)
        sent.append(f"{name} rc={rc} {time.strftime('%H:%M:%S')}" + ("" if rc == 0 else f"（{out.strip()[-160:]}）"))
    check("送出（--no-watch）：CrossA、CrossB 含 [[CROSS]]，CrossC 含 [[OK:…]]",
          all("rc=0" in s for s in sent), "；".join(sent))
    pids = {name: wait_for(lambda n=name: env.conv_pid(env.workers[n]), 30) for name in WORKERS}
    check("三個工作聊天室都起了程序（pid 取自 log）", all(pids.values()),
          "，".join(f"{n} pid={p}" for n, p in pids.items()))
    if not all(pids.values()):
        return False
    got = {name: wait_for(lambda n=name: env.log_has(env.workers[n], NEEDLE[n]), 15) for name in WORKERS}
    check("假 Claude 實收訊息（記錄檔內有對應文字）", all(got.values()), str(got))

    end_after = 50.0 if prefix_mode else float(CROSS_KEEP + BG_IDLE + 2 * TICK + 10)
    rows, dead_at, t0 = monitor(env, pids, chief_pid, send_at, end_after)
    evidence = env.dir / "evidence"
    evidence.mkdir(parents=True, exist_ok=True)
    (evidence / "timeline.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows),
                                             encoding="utf-8")
    rel = {name: send_at[name] - t0 for name in WORKERS}
    if prefix_mode:
        report_facts(rows, dead_at, rel, pids)
    else:
        evaluate(rows, dead_at, rel, pids, chief_pid)
    return True


def formal_markers_hit(run_dir: pathlib.Path) -> list[str]:
    """只讀正式 state.json（不寫）：內容有沒有出現本次測試的聊天室名稱或暫存路徑。"""
    try:
        text = FORMAL_STATE.read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return []
    return [m for m in ("CrossChief", "CrossA", "CrossB", "CrossC", str(run_dir)) if m in text]


def run(app: pathlib.Path, run_dir: pathlib.Path, prefix_mode: bool) -> int:
    env = ProbeEnv(app, run_dir, prefix_mode)
    formal_before = stat_sig(FORMAL_STATE)
    infra_ok = False
    try:
        infra_ok = scenario(env, prefix_mode)
    except Exception as exc:  # 探針自己出錯也要收尾
        check("探針執行中斷", False, repr(exc))
    finally:
        leftovers = env.stop()
        check("收尾：測試 App 與假 Claude 程序全數結束（ps 查證，逐一 pid 停）", not leftovers, f"殘留 pid={leftovers}")
        formal_after = stat_sig(FORMAL_STATE)
        hits = formal_markers_hit(run_dir)
        isolation_ok = not hits
        check("正式 state.json 內沒有本次測試的聊天室名稱或暫存路徑", isolation_ok, f"命中={hits}")
        fact("正式 state.json 前後 mtime 與大小（只供參考，正式 App 執行中本來就會自己存檔）",
             f"前={formal_before} 後={formal_after}")
    if prefix_mode:
        if not infra_ok:
            return 2
        return 0 if isolation_ok else 1
    return 1 if FAILED else 0


def main() -> int:
    ap = argparse.ArgumentParser(description="B1 cross-keep 實機探針（隔離測試實例，只看程序 pid）")
    ap.add_argument("--app", help="測試用 codenv .app；預設 $CODENV_PROBE_APPS（沒設就用暫存資料夾的 probe-apps）底下的 codenv-main2.app")
    ap.add_argument("--root", default=str(DEFAULT_ROOT), help="暫存資料夾（每次建 run-時間-pid 子資料夾）")
    ap.add_argument("--expect-prefix-fail", action="store_true",
                    help="修前對照：舊版 App 只印事實，不判 pass／fail（舊版預設用 PRE_FIX_APP 或 codenv-v0903.app）")
    args = ap.parse_args()
    if args.expect_prefix_fail:
        app_arg = args.app or os.environ.get("PRE_FIX_APP") or str(PRE_FIX_APP)
    else:
        app_arg = args.app or str(DEFAULT_APP)
    app = pathlib.Path(app_arg)
    if not (app / "Contents" / "MacOS" / "Workbench").is_file():
        print(f"找不到測試 App：{app}（還沒編好；本探針不會自己編譯）", file=sys.stderr)
        return 2
    run_dir = pathlib.Path(os.path.abspath(args.root)) / (time.strftime("run-%Y%m%d-%H%M%S") + f"-{os.getpid()}")
    run_dir.mkdir(parents=True, exist_ok=True)
    mode = "修前對照（只印事實）" if args.expect_prefix_fail else "B1 實機驗收"
    print(f"模式：{mode}\nApp：{app}\n暫存資料夾：{run_dir}", flush=True)
    return run(app, run_dir, args.expect_prefix_fail)


if __name__ == "__main__":
    sys.exit(main())
