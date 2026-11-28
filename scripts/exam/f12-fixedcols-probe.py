#!/usr/bin/env python3
"""F12 額度面板固定欄、隱藏卡保留、欄數推導、壞資料粒度與共用移動入口原生考卷探針（C510）。

用法：python3 scripts/exam/f12-fixedcols-probe.py C510 <worktree 根目錄>
需要環境變數 EXAM_APP（測試版 App 路徑）。
每個情境各自建暫存 state-dir（放 /private/tmp/codenv-test/f12-fixedcols 底下，用完清掉並清除
隔離 UserDefaults suite；F12_EXAM_KEEP=1 時保留）。
嚴格隔離：不改 HOME、不碰正式 com.local.aiworkbench 的 usageCardColumns.v1／usageCardOrder、
不碰 ~/Library/Application Support/codenv、~/.claude、正式容器與網路。
任何缺檔、JSON 無效、逾時、0 項斷言、非 0 結束碼一律 FAIL。

註：依 _task/hooks.md，本探針涵蓋所有具 CLI／dump／隔離 UserDefaults 掛鉤的完成標準
（1a、1b、1c 移動語意、1d、1e 欄底移動、1f、1g、1h、1i、1j、5 共用入口、6 重開實例仍在、
以及 live cardFrames 欄幾何不重疊檢查）。
「落點游標幾何命中與左右半對照組（1c 左下角、1e 跨欄不誤吸、完成標準 4）」、「橫向插入線
frame（完成標準 3）」與「拖曳中途取消／按 Esc（完成標準 2）」目前 _task/hooks.md 僅列
Swift 純函式入口，尚無執行中 App 的 CLI 掛鉤，列於 _task/exam-report.md 待施工補掛鉤。
"""

from __future__ import annotations

import concurrent.futures
import hashlib
import json
import math
import os
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from pathlib import Path

WORK_ROOT = Path("/private/tmp/codenv-test/f12-fixedcols")

sys.path.insert(0, str(Path(__file__).resolve().parent))
import prod_state_guard as psg  # noqa: E402

# 本次執行的隨機標記：放進每個暫存 state-dir 的資料夾名，結束後確認正式 state.json 找不到它
MARKER = psg.new_marker()
BUDGET = 105.0                      # 單張總預算（秒），低於 110 秒上限與 120 秒 runner timeout
DEADLINE = time.monotonic() + BUDGET
STEP_TIMEOUT = 15.0
POLL_INTERVAL = 0.08
KEEP = os.environ.get("F12_EXAM_KEEP") == "1"

CARD_KEY_RE = re.compile(r"^(pool|extra):.+$")
USAGE_FULL_PAGE_GAP = 12.0

SIMPLE_FAKE_AGY = "#!/bin/sh\necho OK\nexit 0\n"
SIMPLE_FAKE_DOCKER = "#!/bin/sh\nexit 0\n"

# 4 欄與 3 欄幾何參數（沿用 C500 實證值）
SCREEN_4COL = [
    "--usage-panel-screen", "1512x945",
    "--usage-panel-parent-size", "1512x982",
    "--usage-panel-ui-scale", "1.0",
]
SCREEN_3COL = [
    "--usage-panel-screen", "1280x800",
    "--usage-panel-parent-size", "1280x800",
    "--usage-panel-ui-scale", "1.15",
]

FAKE_DEEPSEEK_ONLY = {
    "deepseek": {
        "key": "value",
        "response": {
            "is_available": True,
            "balance_infos": [
                {
                    "currency": "USD",
                    "total_balance": "9.53",
                    "topped_up_balance": "9.53",
                    "granted_balance": "0.00",
                }
            ],
        },
    },
    "qwen": {
        "ledger": "missing",
    },
}

FAKE_BOTH = {
    "deepseek": FAKE_DEEPSEEK_ONLY["deepseek"],
    "qwen": {
        "ledger": {
            "spent_usd": 1.93,
            "cap_usd": 10.0,
            "calls": [{}, {}, {}],
        }
    },
}

ALL_ENVS: list[TestEnv] = []
ENV_LIST_LOCK = threading.Lock()


# ───────────────────────── 純邏輯與格式化輔助 ─────────────────────────

def short(v, n: int = 260) -> str:
    s = repr(v)
    return s if len(s) <= n else s[:n] + "…"


class Report:
    def __init__(self):
        self.total = 0
        self.failed = 0

    def check(self, name: str, ok: bool, actual=None) -> bool:
        ok = bool(ok)
        self.total += 1
        if not ok:
            self.failed += 1
        actual_str = "ok" if actual is None else short(actual)
        print(f"  {'PASS' if ok else 'FAIL'}：{name}｜{actual_str}")
        return ok


def read_text(p: Path) -> str | None:
    try:
        return p.read_text(encoding="utf-8")
    except OSError:
        return None


def parse_json(t: str | None):
    if t is None:
        return None
    try:
        return json.loads(t)
    except ValueError:
        return None


def is_finite_number(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def is_valid_rect(v) -> bool:
    return (
        isinstance(v, dict)
        and all(k in v and is_finite_number(v[k]) for k in ("x", "y", "w", "h"))
        and float(v["w"]) > 0
        and float(v["h"]) > 0
    )


def safe_height(raw) -> float:
    if is_finite_number(raw) and float(raw) > 0:
        return float(raw)
    return 0.0


def effective_gap(gap: float) -> float:
    return float(gap) if (is_finite_number(gap) and float(gap) > 0) else 0.001


def shortest_col_idx(bottoms: list[float]) -> int:
    best_i = 0
    best_v = bottoms[0]
    for i in range(1, len(bottoms)):
        if bottoms[i] < best_v:
            best_v = bottoms[i]
            best_i = i
    return best_i


def expected_masonry_columns(
    col_count: int,
    ordered_visible_keys: list[str],
    card_heights: dict[str, float],
    gap: float,
) -> list[list[str]]:
    """對應 UsageCardOrder.masonryColumns：逐張放進當下最矮欄（平手取最左）。"""
    eg = effective_gap(gap)
    cols: list[list[str]] = [[] for _ in range(col_count)]
    bottoms = [0.0] * col_count
    for key in ordered_visible_keys:
        c = shortest_col_idx(bottoms)
        cols[c].append(key)
        bottoms[c] += safe_height(card_heights.get(key)) + eg
    return cols


def expected_derive_4_to_3(
    saved4: list[list[str]],
    visible_keys: list[str],
    card_heights: dict[str, float],
    gap: float,
) -> list[list[str]]:
    """對應 UsageCardOrder.snapshotFullColumns（4→3 推導：第 4 欄整欄接到前 3 欄中最矮欄底）。"""
    eg = effective_gap(gap)
    vis = set(visible_keys)
    full = [list(c) for c in saved4[:3]]

    def col_bottom(keys: list[str]) -> float:
        return sum(safe_height(card_heights.get(k)) + eg for k in keys if k in vis)

    bottoms = [col_bottom(c) for c in full]
    extra_col = list(saved4[3])
    dst = shortest_col_idx(bottoms)
    full[dst].extend(extra_col)
    # 補上未在 saved4 裡的新可見卡
    existing = {k for c in full for k in c}
    bottoms = [col_bottom(c) for c in full]
    for k in visible_keys:
        if k not in existing:
            existing.add(k)
            c = shortest_col_idx(bottoms)
            full[c].append(k)
            bottoms[c] += safe_height(card_heights.get(k)) + eg
    return [[k for k in c if k in vis] for c in full]


def expected_derive_3_to_4(
    saved3: list[list[str]],
    visible_keys: list[str],
    card_heights: dict[str, float],
    gap: float,
) -> list[list[str]]:
    """對應 UsageCardOrder.snapshotFullColumns（3→4 推導：逐欄由上到下攤平後走瀑布流）。"""
    flattened = [k for c in saved3 for k in c]
    vis_set = set(visible_keys)
    ordered: list[str] = []
    emitted: set[str] = set()
    for k in flattened:
        if k in vis_set and k not in emitted:
            emitted.add(k)
            ordered.append(k)
    for k in visible_keys:
        if k not in emitted:
            emitted.add(k)
            ordered.append(k)
    return expected_masonry_columns(4, ordered, card_heights, gap)


def card_heights_from_dump(dump: dict | None) -> dict[str, float]:
    if not isinstance(dump, dict):
        return {}
    frames = dump.get("cardFrames")
    if not isinstance(frames, dict):
        return {}
    out: dict[str, float] = {}
    for k, rect in frames.items():
        if isinstance(k, str) and is_valid_rect(rect):
            out[k] = float(rect["h"])
    return out


def panel_gap_from_dump(dump: dict | None) -> float:
    scale = dump.get("panelScale") if isinstance(dump, dict) else None
    if is_finite_number(scale) and float(scale) > 0:
        return USAGE_FULL_PAGE_GAP * float(scale)
    return USAGE_FULL_PAGE_GAP


def locate_in_columns(cols: list[list[str]] | None, key: str) -> tuple[int, int] | None:
    if not isinstance(cols, list):
        return None
    for ci, col in enumerate(cols):
        if isinstance(col, list) and key in col:
            return (ci, col.index(key))
    return None


# ───────────────────────── 隔離 UserDefaults 與正式環境快照 ─────────────────────────

def read_app_bundle_id(app_path: str) -> str:
    plist_path = Path(app_path) / "Contents/Info.plist"
    try:
        with plist_path.open("rb") as f:
            info = plistlib.load(f)
        bid = info.get("CFBundleIdentifier")
        if isinstance(bid, str) and bid.strip():
            return bid.strip()
    except Exception:
        pass
    return "com.local.aiworkbench"


def compute_test_suite_name(app_path: str, state_dir: Path) -> str:
    """對應 AppDefaults.testSuiteName：<bundleID>.test.<sha256(resolved_state_dir)[:32]>。"""
    resolved = str(state_dir.resolve())
    # Swift 的 URL.resolvingSymlinksInPath() 會把 /private/tmp、/private/var、/private/etc 開頭的真實路徑
    # 改回 /tmp、/var、/etc（Foundation 的已知行為）；App 用那個字串算雜湊，這裡必須一樣，否則預先寫入的偏好會落在 App 讀不到的 suite
    for top in ("tmp", "var", "etc"):
        if resolved == f"/private/{top}" or resolved.startswith(f"/private/{top}/"):
            resolved = resolved[len("/private"):]
            break
    digest = hashlib.sha256(resolved.encode("utf-8")).hexdigest()[:32]
    return f"{read_app_bundle_id(app_path)}.test.{digest}"


def _assert_test_suite(suite: str):
    if ".test." not in suite or suite == "com.local.aiworkbench":
        raise ValueError(f"refuse to modify non-test UserDefaults suite: {suite!r}")


def read_suite_plist(suite: str) -> dict:
    r = subprocess.run(
        ["/usr/bin/defaults", "export", suite, "-"],
        capture_output=True,
        timeout=10,
    )
    if r.returncode != 0 or not r.stdout:
        return {}
    try:
        parsed = plistlib.loads(r.stdout)
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def write_suite_plist(suite: str, payload: dict):
    _assert_test_suite(suite)
    raw = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    r = subprocess.run(
        ["/usr/bin/defaults", "import", suite, "-"],
        input=raw,
        capture_output=True,
        timeout=10,
    )
    if r.returncode != 0:
        raise RuntimeError(f"defaults import failed ({r.returncode}): {r.stderr.decode(errors='replace')}")


def delete_suite_plist(suite: str):
    _assert_test_suite(suite)
    subprocess.run(
        ["/usr/bin/defaults", "delete", suite],
        capture_output=True,
        timeout=10,
    )


# ───────────────────────── 隔離環境與步驟執行器 ─────────────────────────

def _terminate_proc(p: subprocess.Popen | None) -> int | None:
    if p is None:
        return None
    pgid = p.pid
    if p.poll() is None:
        try:
            p.terminate()
        except OSError:
            pass
        try:
            p.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            try:
                p.kill()
            except OSError:
                pass
            try:
                p.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                pass
    rc = p.returncode
    if pgid and pgid > 0 and pgid != os.getpgrp():
        try:
            os.killpg(pgid, signal.SIGKILL)
        except OSError:
            pass
    return rc


class TestEnv:
    """單一隔離 state-dir 與對應測試 UserDefaults suite；不改 HOME、不碰正式資料。"""

    def __init__(self, case: str, key: str, app: str):
        self.case = case
        self.key = key
        self.app = app

        WORK_ROOT.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix=f"{case}-{MARKER}-{key}-", dir=WORK_ROOT)).resolve()
        self.state = self.root / "state"
        self.fake = self.root / "fake"
        self.claude = self.root / "claude-home"
        self.tmp = self.root / "tmp"
        self.bin = self.root / "bin"
        for d in (
            self.state / "compact-state",
            self.fake,
            self.claude,
            self.tmp,
            self.bin,
        ):
            d.mkdir(parents=True, exist_ok=True)

        self.suite_name = compute_test_suite_name(app, self.state)

        self.agy_bin = self.bin / "fake-agy"
        self.docker_bin = self.bin / "fake-docker"
        self.agy_bin.write_text(SIMPLE_FAKE_AGY, encoding="utf-8")
        self.agy_bin.chmod(0o755)
        self.docker_bin.write_text(SIMPLE_FAKE_DOCKER, encoding="utf-8")
        self.docker_bin.chmod(0o755)

        self._lock = threading.Lock()
        self._active_proc: subprocess.Popen | None = None
        self._active_log_fp = None

        with ENV_LIST_LOCK:
            ALL_ENVS.append(self)

    def seed_prefs(self, data: dict):
        write_suite_plist(self.suite_name, data)

    def read_prefs(self) -> dict:
        return read_suite_plist(self.suite_name)

    def set_active(self, proc: subprocess.Popen | None, log_fp):
        with self._lock:
            self._active_proc = proc
            self._active_log_fp = log_fp

    def stop_active(self) -> int | None:
        with self._lock:
            proc = self._active_proc
            log_fp = self._active_log_fp
            self._active_proc = None
            self._active_log_fp = None
        rc = _terminate_proc(proc)
        if log_fp is not None:
            try:
                log_fp.close()
            except OSError:
                pass
        return rc

    def cleanup(self):
        self.stop_active()
        if KEEP:
            print(f"  （保留暫存目錄 {self.root} 與 suite {self.suite_name}）")
            return
        try:
            delete_suite_plist(self.suite_name)
        except Exception:
            pass
        shutil.rmtree(self.root, ignore_errors=True)


class StepRun:
    """單次測試實例啟動並收集 usage-panel-dump。"""

    def __init__(
        self,
        env: TestEnv,
        step_name: str,
        *,
        screen_flags: list[str] | None = None,
        extra_flags: list[str] | None = None,
        fake_data: dict | None = None,
    ):
        self.env = env
        self.step_name = step_name
        self.screen_flags = list(screen_flags if screen_flags is not None else SCREEN_4COL)
        self.extra_flags = list(extra_flags or [])
        self.fake_data = fake_data if fake_data is not None else FAKE_BOTH

        self.panel_dump_path = env.state / f"usage-panel-dump-{step_name}.json"
        self.fake_json_path = env.fake / f"extra-fake-{step_name}.json"
        self.app_log = env.root / f"app-{step_name}.log"

        self.panel_dump: dict | None = None
        self.timed_out: bool = False
        self.skipped_budget: bool = False
        self.early_rc: int | None = None
        self.crash_err: str | None = None

    def _refresh_output(self):
        if self.panel_dump_path.exists():
            parsed = parse_json(read_text(self.panel_dump_path))
            if isinstance(parsed, dict):
                self.panel_dump = parsed

    def run(self, *, timeout: float = STEP_TIMEOUT, settle: float = 0.45) -> StepRun:
        rem = DEADLINE - time.monotonic()
        if rem <= 2.5:
            self.skipped_budget = True
            return self
        limit = min(timeout, max(2.0, rem - 1.5))

        try:
            if self.panel_dump_path.exists():
                self.panel_dump_path.unlink()
            self.fake_json_path.write_text(
                json.dumps(self.fake_data, ensure_ascii=False, indent=2),
                encoding="utf-8",
            )

            binary = Path(self.env.app) / "Contents/MacOS/Workbench"
            quit_sec = max(20, int(timeout) + 12)
            cmd = [
                str(binary),
                "--state-dir", str(self.env.state),
                "--claude-home", str(self.env.claude),
                "--background",
                "--test-screen", "ipad",
                "--test-hidden",
                "--usage-fake",
                "--agy-bin", str(self.env.agy_bin),
                "--usage-panel-open",
                "--usage-panel-dump", str(self.panel_dump_path),
            ] + self.screen_flags + self.extra_flags + [
                "--quit", str(quit_sec),
                "-NSAppSleepDisabled", "YES",
            ]

            env = dict(os.environ)
            for k in (
                "CODENV_EXTRA_KEY_FAKE",
                "CODENV_USAGE_FAKE_DELAY",
                "CODENV_TEST_AGY_BIN",
                "CODENV_TEST_CODEX_BIN",
                "CODENV_TEST_CLAUDE_BIN",
                "CODENV_SYRTIS_HISTORY_FILE",
                "CODENV_SYRTIS_MATCH_STATE_FILE",
            ):
                env.pop(k, None)
            env["TMPDIR"] = str(self.env.tmp) + "/"
            env["CODENV_COMPACT_DIR"] = str(self.env.state / "compact-state")
            env["CODENV_POOL_USAGE_FILE"] = str(self.env.state / "pool-usage.json")
            env["CODENV_DOCKER_PATH"] = str(self.env.docker_bin)
            env["CODENV_USAGE_FAKE_AGY2"] = "ok"
            env["CODENV_EXTRA_KEY_FAKE"] = str(self.fake_json_path)

            log_fp = self.app_log.open("wb")
            t0 = time.monotonic()
            proc = subprocess.Popen(
                cmd,
                cwd=self.env.root,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=log_fp,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            self.env.set_active(proc, log_fp)

            ready_at: float | None = None
            while time.monotonic() - t0 < limit:
                self._refresh_output()
                if self.panel_dump is not None:
                    if ready_at is None:
                        ready_at = time.monotonic()
                    if time.monotonic() - ready_at >= settle:
                        break
                if proc.poll() is not None:
                    self._refresh_output()
                    break
                time.sleep(POLL_INTERVAL)

            self._refresh_output()
            if self.panel_dump is None:
                self.timed_out = True
            self.early_rc = proc.poll()
        except Exception as exc:  # noqa: BLE001
            self.crash_err = f"{type(exc).__name__}: {exc}"
            traceback.print_exc()
        finally:
            self.env.stop_active()
        return self


def check_step_panel(rep: Report, tag: str, step: StepRun | None) -> dict | None:
    if step is None:
        rep.check(f"{tag} 步驟已執行並產出 usage-panel-dump", False, "未執行")
        return None
    rc_ok = step.early_rc is None or step.early_rc == 0
    ok = (
        isinstance(step.panel_dump, dict)
        and not step.timed_out
        and not step.skipped_budget
        and rc_ok
        and step.crash_err is None
    )
    rep.check(
        f"{tag} 測試實例正常完成並寫出合法 usage-panel-dump",
        ok,
        {
            "has_dump": isinstance(step.panel_dump, dict),
            "timed_out": step.timed_out,
            "skipped_budget": step.skipped_budget,
            "early_rc": step.early_rc,
            "crash": step.crash_err,
        },
    )
    return step.panel_dump if isinstance(step.panel_dump, dict) else None


def verify_card_frames_layout(dump: dict) -> tuple[bool, dict]:
    """驗證 live dump 的 cardFrames 與 columnCards 一致：同欄同 x 且 y 嚴格遞增，不同欄 x 不重疊。"""
    col_cards = dump.get("columnCards")
    frames = dump.get("cardFrames")
    if not isinstance(col_cards, list) or not isinstance(frames, dict):
        return False, {"reason": "missing columnCards or cardFrames"}
    non_empty_x: list[tuple[int, float, float]] = []
    for ci, col in enumerate(col_cards):
        if not isinstance(col, list):
            return False, {"reason": f"col {ci} not list"}
        if not col:
            continue
        xs: list[float] = []
        ws: list[float] = []
        prev_bottom = -1e9
        for key in col:
            rect = frames.get(key)
            if not is_valid_rect(rect):
                return False, {"reason": f"missing/invalid frame for {key}", "rect": rect}
            x, y, w, h = float(rect["x"]), float(rect["y"]), float(rect["w"]), float(rect["h"])
            xs.append(x)
            ws.append(w)
            if y < prev_bottom - 0.5:
                return False, {"reason": f"col {ci} y overlap at {key}", "y": y, "prev_bottom": prev_bottom}
            prev_bottom = y + h
        if max(xs) - min(xs) > 1.5:
            return False, {"reason": f"col {ci} x misaligned", "xs": xs}
        non_empty_x.append((ci, min(xs), min(xs) + max(ws)))
    for i in range(len(non_empty_x) - 1):
        c1, _x1, max_x1 = non_empty_x[i]
        c2, x2, _max_x2 = non_empty_x[i + 1]
        if x2 < max_x1 - 0.5:
            return False, {"reason": f"col {c1} and col {c2} overlap horizontally", "max_x1": max_x1, "x2": x2}
    return True, {"cols_checked": len(non_empty_x), "frames": len(frames)}


# ───────────────────────── C510 主測試 ─────────────────────────

def c510(rep: Report, app: str, repo: Path):
    results: dict[str, dict] = {}
    lock = threading.Lock()

    def save_res(key: str, data: dict):
        with lock:
            results[key] = data

    # Worker 1（1a 拍照基線 + 1c 跨欄移動到 Gemini 下 + 6 重開實例仍在 + 1e 欄底 :col:0）
    def worker_main():
        env = TestEnv("C510", "w1-main", app)
        s0 = StepRun(env, "baseline-4col", screen_flags=SCREEN_4COL, fake_data=FAKE_BOTH).run()
        s1 = StepRun(
            env,
            "move-after-gemini",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "extra:DeepSeek:after:pool:gemini"],
            fake_data=FAKE_BOTH,
        ).run()
        prefs_after_s1 = env.read_prefs()
        s2 = StepRun(env, "relaunch-persist", screen_flags=SCREEN_4COL, fake_data=FAKE_BOTH).run()
        s3 = StepRun(
            env,
            "move-col-end",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "extra:DeepSeek:col:0"],
            fake_data=FAKE_BOTH,
        ).run()
        save_res("w1", {"s0": s0, "s1": s1, "s2": s2, "s3": s3, "suite": env.suite_name, "prefs_after_s1": prefs_after_s1})

    # Worker 2（1b 拍照含隱藏卡 + 舊 usageCardOrder 不變 + 隱藏卡重現回原欄原位）
    def worker_hidden():
        env = TestEnv("C510", "w2-hidden", app)
        legacy_order = [
            "pool:cc",
            "extra:Qwen",
            "pool:gemini",
            "pool:codex",
            "pool:copilot",
            "extra:DeepSeek",
        ]
        env.seed_prefs({"usageCardOrder": legacy_order})
        s1 = StepRun(
            env,
            "hidden-first-move",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "extra:DeepSeek:after:pool:gemini"],
            fake_data=FAKE_DEEPSEEK_ONLY,
        ).run()
        prefs_after_s1 = env.read_prefs()
        s2 = StepRun(
            env,
            "hidden-reappear",
            screen_flags=SCREEN_4COL,
            fake_data=FAKE_BOTH,
        ).run()
        save_res(
            "w2",
            {
                "legacy_order": legacy_order,
                "s1": s1,
                "prefs_after_s1": prefs_after_s1,
                "s2": s2,
            },
        )

    # Worker 3（1d 同欄由上往下與由下往上 + 1f 清空欄重讀再拖入 + 1g 位置不變不存檔）
    def worker_samecol_empty_noop():
        # 3a：同欄移動與空欄
        env_se = TestEnv("C510", "w3-samecol-empty", app)
        # 注意：假資料下可見卡共 8 張（含 extra:OpenCode 免費模型、extra:Colab），種子必須全部列出，
        # 否則沒列的那張會被當成「新卡」放進最矮欄，改變後面情境的起始狀態
        seed4 = [
            ["pool:cc", "pool:gemini", "pool:codex"],
            ["pool:copilot", "extra:OpenCode 免費模型"],
            ["extra:Qwen", "extra:Colab"],
            ["extra:DeepSeek"],
        ]
        env_se.seed_prefs({"usageCardColumns.v1": {"4": seed4}})
        s_down = StepRun(
            env_se,
            "samecol-down",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "pool:cc:after:pool:codex"],
            fake_data=FAKE_BOTH,
        ).run()
        s_up = StepRun(
            env_se,
            "samecol-up",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "pool:cc:before:pool:gemini"],
            fake_data=FAKE_BOTH,
        ).run()
        s_empty = StepRun(
            env_se,
            "empty-col",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "extra:DeepSeek:col:1"],
            fake_data=FAKE_BOTH,
        ).run()
        s_empty_re = StepRun(
            env_se,
            "empty-relaunch",
            screen_flags=SCREEN_4COL,
            fake_data=FAKE_BOTH,
        ).run()
        s_drop_empty = StepRun(
            env_se,
            "drop-into-empty",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "extra:DeepSeek:col:3"],
            fake_data=FAKE_BOTH,
        ).run()

        # 3b：無固定欄時無效落點（拖到自己前後）→ 不建固定欄、不寫新 key
        env_nu = TestEnv("C510", "w3-noop-unsaved", app)
        s_nu = StepRun(
            env_nu,
            "noop-unsaved",
            screen_flags=SCREEN_4COL,
            extra_flags=["--usage-panel-move", "pool:cc:before:pool:cc,pool:cc:after:pool:cc"],
            fake_data=FAKE_BOTH,
        ).run()
        prefs_nu = env_nu.read_prefs()

        # 3c：已有固定欄時無效落點（拖到自己、正上方縫隙、正下方縫隙、已在欄底拖到同欄底）→ 存檔內容完全不變
        env_ns = TestEnv("C510", "w3-noop-saved", app)
        seed_ns = [
            ["pool:cc", "pool:gemini"],
            ["pool:codex", "extra:OpenCode 免費模型"],
            ["pool:copilot", "extra:Colab"],
            ["extra:DeepSeek", "extra:Qwen"],
        ]
        env_ns.seed_prefs({"usageCardColumns.v1": {"4": seed_ns}})
        prefs_ns_before = env_ns.read_prefs().get("usageCardColumns.v1")
        s_ns = StepRun(
            env_ns,
            "noop-saved",
            screen_flags=SCREEN_4COL,
            extra_flags=[
                "--usage-panel-move",
                "pool:cc:before:pool:cc,pool:cc:before:pool:gemini,pool:gemini:after:pool:cc,pool:gemini:col:0",
            ],
            fake_data=FAKE_BOTH,
        ).run()
        prefs_ns_after = env_ns.read_prefs().get("usageCardColumns.v1")

        save_res(
            "w3",
            {
                "seed4": seed4,
                "s_down": s_down,
                "s_up": s_up,
                "s_empty": s_empty,
                "s_empty_re": s_empty_re,
                "s_drop_empty": s_drop_empty,
                "s_nu": s_nu,
                "prefs_nu": prefs_nu,
                "seed_ns": seed_ns,
                "s_ns": s_ns,
                "prefs_ns_before": prefs_ns_before,
                "prefs_ns_after": prefs_ns_after,
            },
        )

    # Worker 4（1i 沒存過的欄數推導 4→3 與 3→4 + 1j 新卡放最矮欄最底、平手最左）
    def worker_derive_and_newcard():
        # 4a：只存過 4 欄 → 在 3 欄下推導（不存檔）
        env_4to3 = TestEnv("C510", "w4-derive-4to3", app)
        saved4_only = [
            ["pool:cc", "pool:codex"],
            ["pool:gemini"],
            ["pool:copilot", "extra:Colab"],
            ["extra:DeepSeek", "extra:Qwen"],
        ]
        env_4to3.seed_prefs({"usageCardColumns.v1": {"4": saved4_only}})
        s_4to3 = StepRun(env_4to3, "derive-4to3", screen_flags=SCREEN_3COL, fake_data=FAKE_BOTH).run()
        prefs_4to3 = env_4to3.read_prefs().get("usageCardColumns.v1")

        # 4b：只存過 3 欄 → 在 4 欄下推導（不存檔）
        env_3to4 = TestEnv("C510", "w4-derive-3to4", app)
        saved3_only = [
            ["extra:Qwen", "pool:copilot"],
            ["extra:DeepSeek", "pool:codex"],
            ["pool:gemini", "pool:cc", "extra:Colab"],
        ]
        env_3to4.seed_prefs({"usageCardColumns.v1": {"3": saved3_only}})
        s_3to4 = StepRun(env_3to4, "derive-3to4", screen_flags=SCREEN_4COL, fake_data=FAKE_BOTH).run()
        prefs_3to4 = env_3to4.read_prefs().get("usageCardColumns.v1")

        # 4c：新卡放最矮欄最底、平手取最左（col 2 與 col 3 皆空，高度同為 0 → 新卡 extra:Qwen 落 col 2）
        env_new = TestEnv("C510", "w4-newcard", app)
        saved4_missing_qwen = [
            ["pool:cc", "pool:gemini", "pool:codex"],
            ["pool:copilot", "extra:DeepSeek", "extra:OpenCode 免費模型", "extra:Colab"],
            [],
            [],
        ]
        env_new.seed_prefs({"usageCardColumns.v1": {"4": saved4_missing_qwen}})
        s_new = StepRun(env_new, "newcard-tie-left", screen_flags=SCREEN_4COL, fake_data=FAKE_BOTH).run()

        save_res(
            "w4",
            {
                "saved4_only": saved4_only,
                "s_4to3": s_4to3,
                "prefs_4to3": prefs_4to3,
                "saved3_only": saved3_only,
                "s_3to4": s_3to4,
                "prefs_3to4": prefs_3to4,
                "s_new": s_new,
            },
        )

    # Worker 5（1h 壞資料粒度：5 種壞 "4" 皆只忽略 "4"，合法 "3" 與舊 usageCardOrder 不變）
    def worker_corrupt():
        valid3 = [
            ["pool:cc", "pool:copilot"],
            ["pool:gemini", "extra:DeepSeek"],
            ["pool:codex", "extra:Qwen"],
        ]
        legacy_order = [
            "pool:cc",
            "pool:gemini",
            "pool:codex",
            "pool:copilot",
            "extra:DeepSeek",
            "extra:Qwen",
        ]
        corrupt_cases = [
            ("string", "not-an-array"),
            ("int-elem", [[1]]),
            ("dup-same-col", [["pool:cc", "pool:cc"], ["pool:gemini"], ["pool:codex"], ["pool:copilot"]]),
            ("dup-cross-col", [["pool:cc"], ["pool:cc"], [], []]),
            ("five-cols", [["pool:cc"], ["pool:gemini"], ["pool:codex"], ["pool:copilot"], []]),
        ]
        out = []
        env_c = TestEnv("C510", "w5-corrupt", app)
        for label, bad4 in corrupt_cases:
            env_c.seed_prefs({
                "usageCardOrder": legacy_order,
                "usageCardColumns.v1": {
                    "3": valid3,
                    "4": bad4,
                },
            })
            st = StepRun(env_c, f"corrupt-{label}", screen_flags=SCREEN_4COL, fake_data=FAKE_BOTH).run()
            prefs_after = env_c.read_prefs()
            out.append((label, st, prefs_after))
        save_res("w5", {"valid3": valid3, "legacy_order": legacy_order, "cases": out})

    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as ex:
        futs = [
            ex.submit(worker_main),
            ex.submit(worker_hidden),
            ex.submit(worker_samecol_empty_noop),
            ex.submit(worker_derive_and_newcard),
            ex.submit(worker_corrupt),
        ]
        for f in futs:
            f.result()

    # ───────────────────────── W1 判定：1a 基線拍照、1c 跨欄移動、6 重開保留、1e 欄底 :col:0 ─────────────────────────

    w1 = results.get("w1", {})
    d0 = check_step_panel(rep, "[1a/1i 4 欄無固定欄基線]", w1.get("s0"))
    if d0 is not None:
        order0 = d0.get("order") if isinstance(d0.get("order"), list) else []
        cols0 = d0.get("columnCards") if isinstance(d0.get("columnCards"), list) else []
        heights0 = card_heights_from_dump(d0)
        gap0 = panel_gap_from_dump(d0)
        exp_masonry0 = expected_masonry_columns(4, order0, heights0, gap0)
        rep.check(
            "[1a/1i 4 欄無固定欄基線] columns=4、hasSavedColumns=false、savedColumns={} 且擺法等於瀑布流",
            d0.get("columns") == 4
            and d0.get("hasSavedColumns") is False
            and d0.get("savedColumns") == {}
            and cols0 == exp_masonry0
            and len(order0) >= 6,
            {"columns": d0.get("columns"), "hasSaved": d0.get("hasSavedColumns"), "actual": cols0, "expected": exp_masonry0},
        )
        geo_ok, geo_info = verify_card_frames_layout(d0)
        rep.check(
            "[1a 幾何] cardFrames 涵蓋全部可見卡、同欄同 x 且 y 遞增、各欄水平不重疊",
            geo_ok,
            geo_info,
        )
    else:
        rep.check("[1a/1i 4 欄無固定欄基線] columns=4、hasSavedColumns=false 且擺法等於瀑布流", False, "無有效 dump")
        rep.check("[1a 幾何] cardFrames 結構合法", False, "無有效 dump")

    d1 = check_step_panel(rep, "[1c/5 移到 Gemini 下方]", w1.get("s1"))
    if d0 is not None and d1 is not None:
        cols0 = d0.get("columnCards") or []
        cols1 = d1.get("columnCards") or []
        saved1 = (d1.get("savedColumns") or {}).get("4")
        src_before = locate_in_columns(cols0, "extra:DeepSeek")
        gem_after = locate_in_columns(cols1, "pool:gemini")
        ds_after = locate_in_columns(cols1, "extra:DeepSeek")
        untouched_ok = True
        if src_before is not None and gem_after is not None and len(cols0) == 4 and len(cols1) == 4:
            for ci in range(4):
                if ci not in (src_before[0], gem_after[0]):
                    if cols0[ci] != cols1[ci]:
                        untouched_ok = False
        rep.check(
            "[1c/5 移到 Gemini 下方] extra:DeepSeek 緊接 pool:gemini 下方、其他欄不變、寫入 savedColumns[\"4\"]",
            d1.get("hasSavedColumns") is True
            and gem_after is not None
            and ds_after == (gem_after[0], gem_after[1] + 1)
            and untouched_ok
            and saved1 == cols1,
            {"cols0": cols0, "cols1": cols1, "saved4": saved1},
        )
    else:
        rep.check("[1c/5 移到 Gemini 下方] 移動結果正確", False, "缺基線或移動後 dump")

    d2 = check_step_panel(rep, "[6 重開實例仍在]", w1.get("s2"))
    rep.check(
        "[6 重開實例仍在] 同 state-dir 重開不帶 move 後 hasSavedColumns=true 且 columnCards／savedColumns 與重開前相同",
        d1 is not None
        and d2 is not None
        and d2.get("hasSavedColumns") is True
        and d2.get("columnCards") == d1.get("columnCards")
        and d2.get("savedColumns") == d1.get("savedColumns"),
        {
            "before": d1.get("columnCards") if d1 else None,
            "after": d2.get("columnCards") if d2 else None,
        },
    )

    d3 = check_step_panel(rep, "[1e/5 欄底 :col:0]", w1.get("s3"))
    cols3 = d3.get("columnCards") if isinstance(d3, dict) else None
    saved3_4 = (d3.get("savedColumns") or {}).get("4") if isinstance(d3, dict) else None
    rep.check(
        "[1e/5 欄底 :col:0] --usage-panel-move extra:DeepSeek:col:0 放到第 0 欄最底且寫入存檔",
        isinstance(cols3, list)
        and len(cols3) == 4
        and bool(cols3[0])
        and cols3[0][-1] == "extra:DeepSeek"
        and saved3_4 == cols3,
        {"cols3": cols3, "saved4": saved3_4},
    )

    # ───────────────────────── W2 判定：1b 拍照含隱藏卡＋重現回原位 ─────────────────────────

    w2 = results.get("w2", {})
    dw2_1 = check_step_panel(rep, "[1b 隱藏 Qwen 首次移動]", w2.get("s1"))
    saved_w2_4 = (dw2_1.get("savedColumns") or {}).get("4") if isinstance(dw2_1, dict) else None
    vis_w2_1 = dw2_1.get("columnCards") if isinstance(dw2_1, dict) else None
    cc_saved = locate_in_columns(saved_w2_4, "pool:cc")
    qwen_saved = locate_in_columns(saved_w2_4, "extra:Qwen")
    prefs_w2_after = w2.get("prefs_after_s1") or {}
    rep.check(
        "[1b 隱藏卡保留] 隱藏 extra:Qwen 時首次移動，savedColumns[\"4\"] 仍含 extra:Qwen（緊接 pool:cc 後）、可見清單不含、舊 usageCardOrder 不變",
        isinstance(dw2_1, dict)
        and dw2_1.get("hasSavedColumns") is True
        and locate_in_columns(vis_w2_1, "extra:Qwen") is None
        and cc_saved is not None
        and qwen_saved == (cc_saved[0], cc_saved[1] + 1)
        and prefs_w2_after.get("usageCardOrder") == w2.get("legacy_order"),
        {"saved4": saved_w2_4, "vis": vis_w2_1, "legacyOrder": prefs_w2_after.get("usageCardOrder")},
    )

    dw2_2 = check_step_panel(rep, "[1b Qwen 重新顯示]", w2.get("s2"))
    vis_w2_2 = dw2_2.get("columnCards") if isinstance(dw2_2, dict) else None
    cc_vis2 = locate_in_columns(vis_w2_2, "pool:cc")
    qwen_vis2 = locate_in_columns(vis_w2_2, "extra:Qwen")
    rep.check(
        "[1b 隱藏卡重現] extra:Qwen 重新顯示後回到 pool:cc 所在欄、緊接其後",
        cc_vis2 is not None and qwen_vis2 == (cc_vis2[0], cc_vis2[1] + 1),
        {"vis_reappear": vis_w2_2},
    )

    # ───────────────────────── W3 判定：1d 同欄上下、1f 空欄、1g 無效落點不存檔 ─────────────────────────

    w3 = results.get("w3", {})
    d_down = check_step_panel(rep, "[1d 同欄由上往下]", w3.get("s_down"))
    exp_down = [
        ["pool:gemini", "pool:codex", "pool:cc"],
        ["pool:copilot", "extra:OpenCode 免費模型"],
        ["extra:Qwen", "extra:Colab"],
        ["extra:DeepSeek"],
    ]
    rep.check(
        "[1d 同欄由上往下] [cc,gemini,codex] 移 cc 到 codex 後 → [gemini,codex,cc]，其餘欄不變",
        isinstance(d_down, dict)
        and d_down.get("columnCards") == exp_down
        and (d_down.get("savedColumns") or {}).get("4") == exp_down,
        {"actual": d_down.get("columnCards") if d_down else None, "expected": exp_down},
    )

    d_up = check_step_panel(rep, "[1d 同欄由下往上]", w3.get("s_up"))
    rep.check(
        "[1d 同欄由下往上] 移 cc 到 gemini 前 → 回到 [cc,gemini,codex]，其餘欄不變",
        isinstance(d_up, dict)
        and d_up.get("columnCards") == w3.get("seed4")
        and (d_up.get("savedColumns") or {}).get("4") == w3.get("seed4"),
        {"actual": d_up.get("columnCards") if d_up else None, "expected": w3.get("seed4")},
    )

    d_emp = check_step_panel(rep, "[1f 清空第 3 欄]", w3.get("s_empty"))
    exp_empty = [
        ["pool:cc", "pool:gemini", "pool:codex"],
        ["pool:copilot", "extra:OpenCode 免費模型", "extra:DeepSeek"],
        ["extra:Qwen", "extra:Colab"],
        [],
    ]
    rep.check(
        "[1f 清空第 3 欄] 可見卡全移走後該欄存成 []、欄數仍為 4",
        isinstance(d_emp, dict)
        and d_emp.get("columnCards") == exp_empty
        and (d_emp.get("savedColumns") or {}).get("4") == exp_empty,
        {"actual": d_emp.get("columnCards") if d_emp else None, "saved4": (d_emp.get("savedColumns") or {}).get("4") if d_emp else None},
    )

    d_emp_re = check_step_panel(rep, "[1f 空欄重讀]", w3.get("s_empty_re"))
    rep.check(
        "[1f 空欄重讀] 重開實例後欄數仍為 4 且第 3 欄維持 []",
        isinstance(d_emp_re, dict)
        and d_emp_re.get("columns") == 4
        and d_emp_re.get("columnCards") == exp_empty
        and (d_emp_re.get("savedColumns") or {}).get("4") == exp_empty,
        d_emp_re.get("columnCards") if d_emp_re else None,
    )

    d_drop_emp = check_step_panel(rep, "[1f 移回空欄]", w3.get("s_drop_empty"))
    exp_repop = [
        ["pool:cc", "pool:gemini", "pool:codex"],
        ["pool:copilot", "extra:OpenCode 免費模型"],
        ["extra:Qwen", "extra:Colab"],
        ["extra:DeepSeek"],
    ]
    rep.check(
        "[1f 移回空欄] extra:DeepSeek:col:3 放回空欄成功",
        isinstance(d_drop_emp, dict)
        and d_drop_emp.get("columnCards") == exp_repop
        and (d_drop_emp.get("savedColumns") or {}).get("4") == exp_repop,
        d_drop_emp.get("columnCards") if d_drop_emp else None,
    )

    d_nu = check_step_panel(rep, "[1g 無固定欄無效落點]", w3.get("s_nu"))
    prefs_nu = w3.get("prefs_nu") or {}
    rep.check(
        "[1g 無固定欄無效落點] 拖到自己前後不建固定欄（hasSavedColumns=false、defaults 不含 usageCardColumns.v1）",
        isinstance(d_nu, dict)
        and d_nu.get("hasSavedColumns") is False
        and d_nu.get("savedColumns") == {}
        and "usageCardColumns.v1" not in prefs_nu,
        {"hasSaved": d_nu.get("hasSavedColumns") if d_nu else None, "hasKey": "usageCardColumns.v1" in prefs_nu},
    )

    d_ns = check_step_panel(rep, "[1g 已有固定欄無效落點]", w3.get("s_ns"))
    rep.check(
        "[1g 已有固定欄無效落點] 拖到自己／正上下縫隙／已在欄底同欄底 → 存檔內容與顯示欄完全不變",
        isinstance(d_ns, dict)
        and d_ns.get("columnCards") == w3.get("seed_ns")
        and w3.get("prefs_ns_before") == w3.get("prefs_ns_after"),
        {"before": w3.get("prefs_ns_before"), "after": w3.get("prefs_ns_after")},
    )

    # ───────────────────────── W4 判定：1i 沒存過的欄數推導 & 1j 新卡最矮欄平手最左 ─────────────────────────

    w4 = results.get("w4", {})
    d_4to3 = check_step_panel(rep, "[1i 只存 4 欄→3 欄推導]", w4.get("s_4to3"))
    if d_4to3 is not None:
        vis_4to3 = [k for c in (d_4to3.get("columnCards") or []) for k in c]
        exp_4to3 = expected_derive_4_to_3(
            w4["saved4_only"],
            vis_4to3,
            card_heights_from_dump(d_4to3),
            panel_gap_from_dump(d_4to3),
        )
        rep.check(
            "[1i 只存 4 欄→3 欄推導] columns=3、hasSavedColumns=false、不自動存 \"3\"、第 4 欄整欄接到前 3 欄最矮欄底",
            d_4to3.get("columns") == 3
            and d_4to3.get("hasSavedColumns") is False
            and list((d_4to3.get("savedColumns") or {}).keys()) == ["4"]
            and list((w4.get("prefs_4to3") or {}).keys()) == ["4"]
            and d_4to3.get("columnCards") == exp_4to3,
            {"actual": d_4to3.get("columnCards"), "expected": exp_4to3, "prefsKeys": list((w4.get("prefs_4to3") or {}).keys())},
        )
    else:
        rep.check("[1i 只存 4 欄→3 欄推導] 推導結果正確且不存檔", False, "無有效 dump")

    d_3to4 = check_step_panel(rep, "[1i 只存 3 欄→4 欄推導]", w4.get("s_3to4"))
    if d_3to4 is not None:
        vis_3to4 = [k for c in (d_3to4.get("columnCards") or []) for k in c]
        exp_3to4 = expected_derive_3_to_4(
            w4["saved3_only"],
            vis_3to4,
            card_heights_from_dump(d_3to4),
            panel_gap_from_dump(d_3to4),
        )
        rep.check(
            "[1i 只存 3 欄→4 欄推導] columns=4、hasSavedColumns=false、不自動存 \"4\"、逐欄攤平後瀑布流",
            d_3to4.get("columns") == 4
            and d_3to4.get("hasSavedColumns") is False
            and list((d_3to4.get("savedColumns") or {}).keys()) == ["3"]
            and list((w4.get("prefs_3to4") or {}).keys()) == ["3"]
            and d_3to4.get("columnCards") == exp_3to4,
            {"actual": d_3to4.get("columnCards"), "expected": exp_3to4, "prefsKeys": list((w4.get("prefs_3to4") or {}).keys())},
        )
    else:
        rep.check("[1i 只存 3 欄→4 欄推導] 推導結果正確且不存檔", False, "無有效 dump")

    d_new = check_step_panel(rep, "[1j 新卡放最矮欄平手最左]", w4.get("s_new"))
    cols_new = d_new.get("columnCards") if isinstance(d_new, dict) else None
    rep.check(
        "[1j 新卡放最矮欄平手最左] 未在存檔中的 extra:Qwen 落入兩空欄（col 2／3 平手）最左的 col 2",
        isinstance(cols_new, list)
        and len(cols_new) == 4
        and cols_new[2] == ["extra:Qwen"]
        and cols_new[3] == [],
        cols_new,
    )

    # ───────────────────────── W5 判定：1h 壞資料粒度 ─────────────────────────

    w5 = results.get("w5", {})
    valid3 = w5.get("valid3")
    legacy_w5 = w5.get("legacy_order")
    for label, st, prefs_after in w5.get("cases", []):
        dc = check_step_panel(rep, f"[1h 壞資料 {label}]", st)
        saved_c = dc.get("savedColumns") if isinstance(dc, dict) else None
        rep.check(
            f"[1h 壞資料 {label}] 只忽略損壞的 \"4\"（hasSavedColumns=false）、保留合法 \"3\"、舊 usageCardOrder 不變",
            isinstance(dc, dict)
            and dc.get("hasSavedColumns") is False
            and isinstance(saved_c, dict)
            and "4" not in saved_c
            and saved_c.get("3") == valid3
            and (prefs_after or {}).get("usageCardOrder") == legacy_w5,
            {"hasSaved": dc.get("hasSavedColumns") if dc else None, "savedKeys": list(saved_c.keys()) if isinstance(saved_c, dict) else saved_c},
        )

    # ───────────────────────── 靜態檢查：完成標準 5 拖曳與 --usage-panel-move 共用入口 ─────────────────────────

    usage_swift = read_text(repo / "Sources/Workbench/Usage.swift") or ""
    move_calls = usage_swift.count("moveCardInColumns(")
    rep.check(
        "[5 共用入口靜態檢查] Usage.swift 中拖曳手勢與 UsageSheet.moveCard（--usage-panel-move）皆呼叫 moveCardInColumns",
        move_calls >= 2
        and "orderStore.moveCardInColumns(" in usage_swift
        and "UsageSheet.moveCard(" not in ""
        and "runPendingTestMovesIfReady" in usage_swift,
        {"moveCardInColumns_call_sites": move_calls},
    )

    # ───────────────────────── 全程正式環境隔離判定 ─────────────────────────
    # 不比對正式 com.local.aiworkbench 的 usageCardColumns.v1／usageCardOrder 前後值：
    # 改正面驗證測試實例使用獨立 .test. suite 並實際寫入固定欄排序，且唯讀正式 domain 找不到隨機標記（附對照組）。
    with ENV_LIST_LOCK:
        used_state_dirs = [e.state for e in ALL_ENVS]
    d1_saved = d1.get("savedColumns") if isinstance(d1, dict) else None
    psg.check_isolated_defaults_suite(
        rep.check,
        "[C510 defaults]",
        app,
        used_state_dirs,
        written_checks=[
            (w1.get("suite", ""), w1.get("prefs_after_s1") or {}, "usageCardColumns.v1", d1_saved),
        ],
        marker=MARKER,
    )
    psg.check_prod_state_untouched(rep.check, MARKER, used_state_dirs)


CASES = {"C510": c510}


def _on_term(_signum, _frame):
    raise SystemExit(143)


def main() -> int:
    global DEADLINE
    signal.signal(signal.SIGTERM, _on_term)
    if len(sys.argv) != 3 or sys.argv[1] not in CASES:
        print("用法：f12-fixedcols-probe.py C510 <worktree 根目錄>", file=sys.stderr)
        return 2

    case = sys.argv[1]
    repo = Path(sys.argv[2]).resolve()
    rep = Report()
    app_value = os.environ.get("EXAM_APP", "")
    t_start = time.monotonic()
    DEADLINE = t_start + BUDGET
    print(f"{case} 開始（總預算 {BUDGET:g} 秒）")
    code = 1
    try:
        if not repo.is_dir():
            rep.check("worktree 根目錄存在", False, str(repo))
        elif not app_value:
            rep.check("EXAM_APP 測試版 App 已指定", False, "未設定")
        else:
            try:
                app = Path(app_value).expanduser().resolve(strict=True)
            except OSError as exc:
                app = None
                rep.check("EXAM_APP 路徑有效", False, str(exc))
            if app is not None:
                binary = app / "Contents/MacOS/Workbench"
                if not (binary.is_file() and os.access(binary, os.X_OK)):
                    rep.check("測試 App 的 Workbench 執行檔可執行", False, str(binary))
                else:
                    print(f"{case} 測試 App：{app}")
                    CASES[case](rep, str(app), repo)
        elapsed = time.monotonic() - t_start
        rep.check(f"{case} 總耗時 ≤ 110 秒", elapsed <= 110.0, f"{elapsed:.2f}s")
    except SystemExit:
        raise
    except Exception:
        traceback.print_exc()
        rep.check("探針執行無未預期例外", False, "見上方 traceback")
    finally:
        with ENV_LIST_LOCK:
            envs_list = list(ALL_ENVS)
        for env in envs_list:
            try:
                env.cleanup()
            except Exception:
                pass
        try:
            WORK_ROOT.rmdir()
        except OSError:
            pass

    if rep.total == 0:
        print(f"FAIL：{case} 0 項斷言")
    elif rep.failed:
        print(f"FAIL：{case} {rep.failed}/{rep.total} 項失敗")
    else:
        print(f"PASS：{case} 全部 {rep.total} 項通過")
        code = 0
    return code


if __name__ == "__main__":
    raise SystemExit(main())
