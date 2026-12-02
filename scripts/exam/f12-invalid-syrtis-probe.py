#!/usr/bin/env python3
"""C631 原生考卷探針：F12 agy（Gemini）多帳號失效改讀 Syrtis 與 Syrtis 新鮮度不整批丟掉。

用法：python3 scripts/exam/f12-invalid-syrtis-probe.py C631 <worktree 根目錄>
需要環境變數 EXAM_APP（測試版 codenv.app 路徑，禁止指向正式 ~/Applications/codenv.app）。

驗證項目（每個情境皆同時斷言「顯示的數字／狀態」與「三行灰字已移除」）：
  (1) invalid 帳號 + Syrtis 歷史檔新鮮（mtime 現在）→ 顯示 Syrtis 數字（絕不混舊快取）、算進合計、
      合計灰字不再把它列為「登入失效」排除、不出現「不能自動切換…」灰字、
      底部沒有「Syrtis 沒在更新」也沒有「Syrtis 讀不到」。
  (2) 歷史檔 mtime 設成 4 小時前（os.utime），視窗 resetAt 在未來 → 照常顯示數字並算進合計、
      沒有清空、且不出現「Syrtis 資料 4 小時前」。
  (3) resetAt 已過（resetAt <= now）→ 該視窗顯示 100%、算進合計、且不出現「已過重置時間，推定已重置（Syrtis 尚未更新）」。
  (4) 壞檔（非合法 JSON）→ 數字清空、底部「Syrtis 讀不到」、不出現三行灰字；
      檔案不存在 → 同樣「Syrtis 讀不到」。
  (5) 資料 30 分鐘內邊界：29 分鐘與 31 分鐘均顯示數字且不出現「Syrtis 資料…前」那行。
  (6) invalid 且 Syrtis 沒有它的資料（配不上）→ 維持只顯示登入失效、合計排除並標登入失效、不混舊快取。
"""

from __future__ import annotations

import concurrent.futures
from datetime import datetime, timedelta, timezone
import importlib.util
import json
import os
from pathlib import Path
import signal
import sys
import threading
import time
import traceback

_SCRIPT_DIR = Path(__file__).resolve().parent
if str(_SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(_SCRIPT_DIR))
import prod_state_guard as psg  # noqa: E402

_spec = importlib.util.spec_from_file_location("c515probe", _SCRIPT_DIR / "f12-syrtis-total-probe.py")
base = importlib.util.module_from_spec(_spec)
sys.modules["c515probe"] = base
_spec.loader.exec_module(base)

MARKER = base.MARKER
base.WORK_ROOT = Path("/private/tmp/codenv-test/f12-invalid-syrtis")
WORK_ROOT = base.WORK_ROOT
PROD_APP_PATH = base.PROD_APP_PATH
BUDGET = 150.0
KEEP = os.environ.get("F12_EXAM_KEEP") == "1"

SCOPE_ALPHA = "scope-c631-alpha"
SCOPE_BETA = "scope-c631-beta"
SCOPE_GAMMA = "scope-c631-gamma"

CANNOT_AUTO_SWITCH_HINT = "不能自動切換（agy-swap 登入失效，要重新登入存檔）"
PAST_RESET_NOTE = "已過重置時間，推定已重置（Syrtis 尚未更新）"
UNREADABLE_HINT = "Syrtis 讀不到"
OLD_STALE_HINT = "Syrtis 沒在更新"


def c631(rep: base.Report, app: str) -> None:
    home = Path(os.path.expanduser("~"))
    real_syrtis_dir = home / "Library/Application Support/com.nyanako.tokenbar"
    real_agyswap_dir = home / ".local/state/agy-swap"
    real_match_state = home / "Library/Application Support/codenv/syrtis-scope-matches.json"

    now = base.utcnow()
    now_epoch = int(now.timestamp())

    resets_alpha = base.make_reset_map(now, h5=3, gw=40, cw=64)
    resets_beta = base.make_reset_map(now, h5=4, gw=80, cw=104)
    resets_gamma = base.make_reset_map(now, h5=5, gw=120, cw=144)

    results: dict[str, dict] = {}
    lock = threading.Lock()

    def save(k: str, v: dict):
        with lock:
            results[k] = v

    # Worker 1: (1) invalid + 新鮮 Syrtis + 不混舊快取; (6) invalid 且配不上 Syrtis
    def worker_s1_s6():
        # (1) alpha 正常即時 (90/80/60)；beta invalid（舊快取 11/12/13、Syrtis 70/60/40）；gamma invalid（Syrtis 50/40/20）
        env1 = base.TestEnv("C631", "s1-invalid-with-syrtis", app)
        env1.configure_agy_swap(
            active="alpha",
            accounts=[
                base.acct_obj("alpha"),
                base.acct_obj("beta", invalid=True),
                base.acct_obj("gamma", invalid=True),
            ],
            mac_pct={"Gemini 5 小時": 90, "Gemini 每週": 80, "Claude 每週": 60},
            mac_resets=resets_alpha,
        )
        env1.write_disk_cache("beta", {"Gemini 5 小時": 11, "Gemini 每週": 12, "Claude 每週": 13}, resets_beta, now - timedelta(minutes=10))
        env1.write_match_state({SCOPE_ALPHA: "alpha", SCOPE_BETA: "beta", SCOPE_GAMMA: "gamma"})
        series1 = (
            base.make_scope_series(SCOPE_ALPHA, sampled_at=now_epoch - 60, resets=resets_alpha, used_5h=10.0, used_gw=20.0, used_cw=40.0)
            + base.make_scope_series(SCOPE_BETA, sampled_at=now_epoch - 60, resets=resets_beta, used_5h=30.0, used_gw=40.0, used_cw=60.0)
            + base.make_scope_series(SCOPE_GAMMA, sampled_at=now_epoch - 60, resets=resets_gamma, used_5h=50.0, used_gw=60.0, used_cw=80.0)
        )
        env1.write_syrtis_history(series1)
        st1 = base.StepRun(env1, "s1-invalid-with-syrtis", lang="zh").run()

        # (6) alpha 正常即時 (80/70/50)；beta invalid（有舊快取 15/16/17，但 Syrtis 沒有 beta 的資料）
        env6 = base.TestEnv("C631", "s6-invalid-unmatched", app)
        env6.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta", invalid=True)],
            mac_pct={"Gemini 5 小時": 80, "Gemini 每週": 70, "Claude 每週": 50},
            mac_resets=resets_alpha,
        )
        env6.write_disk_cache("beta", {"Gemini 5 小時": 15, "Gemini 每週": 16, "Claude 每週": 17}, resets_beta, now - timedelta(minutes=10))
        env6.write_match_state({SCOPE_ALPHA: "alpha"})
        series6 = base.make_scope_series(SCOPE_ALPHA, sampled_at=now_epoch - 60, resets=resets_alpha, used_5h=20.0, used_gw=30.0, used_cw=50.0)
        env6.write_syrtis_history(series6)
        st6 = base.StepRun(env6, "s6-invalid-unmatched", lang="zh").run()

        save("w1", {"s1": st1, "s6": st6})

    # Worker 2: (2) 4 小時前 mtime 不清空且無「Syrtis 資料…」灰字; (3) resetAt 已過 → 100% 且無推定已重置灰字
    def worker_s2_s3():
        # (2) 4 小時前
        env2 = base.TestEnv("C631", "s2-stale-4h", app)
        env2.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta")],
            mac_pct={"Gemini 5 小時": 80, "Gemini 每週": 70, "Claude 每週": 50},
            mac_resets=resets_alpha,
        )
        env2.write_match_state({SCOPE_ALPHA: "alpha", SCOPE_BETA: "beta"})
        four_h = now_epoch - 4 * 3600
        series2 = (
            base.make_scope_series(SCOPE_ALPHA, sampled_at=four_h, resets=resets_alpha, used_5h=20.0, used_gw=30.0, used_cw=50.0)
            + base.make_scope_series(SCOPE_BETA, sampled_at=four_h, resets=resets_beta, used_5h=40.0, used_gw=50.0, used_cw=70.0)
        )
        env2.write_syrtis_history(series2, mtime_offset_sec=-4 * 3600)
        st2 = base.StepRun(env2, "s2-stale-4h", lang="zh").run()

        # (3) beta Gemini 5 小時 resetAt 設在 15 分鐘前（used=85），其餘在未來；mtime 設成 2 小時前
        env3 = base.TestEnv("C631", "s3-past-reset", app)
        env3.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta")],
            mac_pct={"Gemini 5 小時": 60, "Gemini 每週": 80, "Claude 每週": 40},
            mac_resets=resets_alpha,
        )
        env3.write_match_state({SCOPE_ALPHA: "alpha", SCOPE_BETA: "beta"})
        two_h = now_epoch - 2 * 3600
        resets_beta_past = dict(resets_beta)
        resets_beta_past["Gemini 5 小時"] = now - timedelta(minutes=15)
        series3 = (
            base.make_scope_series(SCOPE_ALPHA, sampled_at=two_h, resets=resets_alpha, used_5h=40.0, used_gw=20.0, used_cw=60.0)
            + base.make_scope_series(SCOPE_BETA, sampled_at=two_h, resets=resets_beta_past, used_5h=85.0, used_gw=40.0, used_cw=60.0)
        )
        env3.write_syrtis_history(series3, mtime_offset_sec=-2 * 3600)
        st3 = base.StepRun(env3, "s3-past-reset", lang="zh").run()

        save("w2", {"s2": st2, "s3": st3})

    # Worker 3: (4) 壞檔 + 缺檔 → 「Syrtis 讀不到」
    def worker_s4():
        # (4a) 壞檔
        env4a = base.TestEnv("C631", "s4a-corrupt", app)
        env4a.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta")],
            mac_pct={"Gemini 5 小時": 86, "Gemini 每週": 77, "Claude 每週": 48},
            mac_resets=resets_alpha,
        )
        env4a.write_disk_cache("beta", {"Gemini 5 小時": 15, "Gemini 每週": 16, "Claude 每週": 17}, resets_beta, now - timedelta(minutes=10))
        env4a.syrtis_history_path.write_bytes(b"{not valid json [[[")
        st4a = base.StepRun(env4a, "s4a-corrupt", lang="zh").run()

        # (4b) 檔案不存在（enable_syrtis=True 指向不存在的檔案）
        env4b = base.TestEnv("C631", "s4b-missing", app)
        env4b.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta")],
            mac_pct={"Gemini 5 小時": 86, "Gemini 每週": 77, "Claude 每週": 48},
            mac_resets=resets_alpha,
        )
        if env4b.syrtis_history_path.exists():
            env4b.syrtis_history_path.unlink()
        st4b = base.StepRun(env4b, "s4b-missing", lang="zh").run()

        save("w3", {"s4a": st4a, "s4b": st4b})

    # Worker 4: (5) 30 分鐘邊界：29 分鐘與 31 分鐘皆不顯示「Syrtis 資料…前」
    def worker_s5():
        # (5a) 29 分鐘前
        env5a = base.TestEnv("C631", "s5a-29min", app)
        env5a.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta")],
            mac_pct={"Gemini 5 小時": 80, "Gemini 每週": 70, "Claude 每週": 50},
            mac_resets=resets_alpha,
        )
        env5a.write_match_state({SCOPE_ALPHA: "alpha", SCOPE_BETA: "beta"})
        t29 = now_epoch - 29 * 60
        series5a = (
            base.make_scope_series(SCOPE_ALPHA, sampled_at=t29, resets=resets_alpha, used_5h=20.0, used_gw=30.0, used_cw=50.0)
            + base.make_scope_series(SCOPE_BETA, sampled_at=t29, resets=resets_beta, used_5h=40.0, used_gw=50.0, used_cw=70.0)
        )
        env5a.write_syrtis_history(series5a, mtime_offset_sec=-29 * 60)
        st5a = base.StepRun(env5a, "s5a-29min", lang="zh").run()

        # (5b) 31 分鐘前
        env5b = base.TestEnv("C631", "s5b-31min", app)
        env5b.configure_agy_swap(
            active="alpha",
            accounts=[base.acct_obj("alpha"), base.acct_obj("beta")],
            mac_pct={"Gemini 5 小時": 80, "Gemini 每週": 70, "Claude 每週": 50},
            mac_resets=resets_alpha,
        )
        env5b.write_match_state({SCOPE_ALPHA: "alpha", SCOPE_BETA: "beta"})
        t31 = now_epoch - 31 * 60
        series5b = (
            base.make_scope_series(SCOPE_ALPHA, sampled_at=t31, resets=resets_alpha, used_5h=20.0, used_gw=30.0, used_cw=50.0)
            + base.make_scope_series(SCOPE_BETA, sampled_at=t31, resets=resets_beta, used_5h=40.0, used_gw=50.0, used_cw=70.0)
        )
        env5b.write_syrtis_history(series5b, mtime_offset_sec=-31 * 60)
        st5b = base.StepRun(env5b, "s5b-31min", lang="zh").run()

        save("w4", {"s5a": st5a, "s5b": st5b})

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
        futs = [
            ex.submit(worker_s1_s6),
            ex.submit(worker_s2_s3),
            ex.submit(worker_s4),
            ex.submit(worker_s5),
        ]
        for f in futs:
            f.result()

    # ───────────────────────── 1. 驗證 (1) invalid + 新鮮 Syrtis ─────────────────────────
    w1 = results.get("w1", {})
    cd1, pd1 = base.check_step_dumps(rep, "[(1) invalid+新鮮Syrtis]", w1.get("s1"))
    tot1 = base.check_summary_consistency(rep, "[(1)]", cd1, pd1)
    if isinstance(cd1, dict) and isinstance(tot1, dict):
        b1 = base.find_account(cd1, "beta") or {}
        g1 = base.find_account(cd1, "gamma") or {}
        rows1 = {r["label"]: r for r in (tot1.get("rows") or []) if isinstance(r, dict)}
        lines1 = base.card_lines(pd1, "pool:gemini")
        rep.check(
            "[(1) 數字與狀態] invalid 的 beta(70/60/40) 與 gamma(50/40/20) 顯示 Syrtis 數字且不混舊快取",
            b1.get("state") == "live"
            and b1.get("source") == "syrtis"
            and b1.get("loginInvalid") is True
            and base.rows_to_map(b1) == {"Gemini 5 小時": 70, "Gemini 每週": 60, "Claude 每週": 40}
            and g1.get("state") == "live"
            and g1.get("source") == "syrtis"
            and g1.get("loginInvalid") is True
            and base.rows_to_map(g1) == {"Gemini 5 小時": 50, "Gemini 每週": 40, "Claude 每週": 20},
            {"beta": b1, "gamma": g1},
        )
        rep.check(
            "[(1) 合計納入] 3 帳號都進合計（70/60/40）、covered=3、無「登入失效」排除灰字",
            {k: v.get("percent") for k, v in rows1.items()} == {"Gemini 5 小時": 70, "Gemini 每週": 60, "Claude 每週": 40}
            and all(v.get("covered") == 3 and v.get("excludedAccounts") == [] and v.get("footnote") is None for v in rows1.values()),
            rows1,
        )
        rep.check(
            "[(1) 灰字移除] 帳號旁無「不能自動切換…」等三行灰字，底部無「Syrtis 沒在更新」也無「Syrtis 讀不到」",
            b1.get("cannotAutoSwitchHint") is None
            and g1.get("cannotAutoSwitchHint") is None
            and all("登入失效" not in ln for ln in lines1)
            and all("不能自動切換" not in ln and "Syrtis 資料" not in ln and "推定已重置" not in ln for ln in lines1)
            and OLD_STALE_HINT not in lines1
            and UNREADABLE_HINT not in lines1,
            {"lines": lines1, "beta_hint": b1.get("cannotAutoSwitchHint")},
        )

    # ───────────────────────── 2. 驗證 (2) mtime 4 小時前不整批丟掉 ─────────────────────────
    w2 = results.get("w2", {})
    cd2, pd2 = base.check_step_dumps(rep, "[(2) 4小時前mtime]", w2.get("s2"))
    tot2 = base.check_summary_consistency(rep, "[(2)]", cd2, pd2)
    if isinstance(cd2, dict) and isinstance(tot2, dict):
        syr2 = cd2.get("syrtis") or {}
        b2 = base.find_account(cd2, "beta") or {}
        rows2 = {r["label"]: r for r in (tot2.get("rows") or []) if isinstance(r, dict)}
        lines2 = base.card_lines(pd2, "pool:gemini")
        rep.check(
            "[(2) 數字保留] 4 小時前歷史檔 historyStatus=stale、beta 顯示 60/50/30 且算進合計 70/60/40（covered=2）",
            syr2.get("historyStatus") == "stale"
            and syr2.get("stale") is True
            and syr2.get("unreadable") is False
            and b2.get("state") == "live"
            and b2.get("source") == "syrtis"
            and base.rows_to_map(b2) == {"Gemini 5 小時": 60, "Gemini 每週": 50, "Claude 每週": 30}
            and {k: v.get("percent") for k, v in rows2.items()} == {"Gemini 5 小時": 70, "Gemini 每週": 60, "Claude 每週": 40}
            and all(v.get("covered") == 2 and v.get("footnote") is None for v in rows2.values()),
            {"syrtis": syr2, "beta": b2, "rows": rows2},
        )
        rep.check(
            "[(2) 灰字移除] beta 旁無「Syrtis 資料…」等三行灰字，底部無「Syrtis 沒在更新」也無「Syrtis 讀不到」",
            b2.get("syrtisAgeHint") is None
            and all("Syrtis 資料" not in ln and "不能自動切換" not in ln and "推定已重置" not in ln for ln in lines2)
            and OLD_STALE_HINT not in lines2
            and UNREADABLE_HINT not in lines2,
            {"syrtisAgeHint": b2.get("syrtisAgeHint"), "lines": lines2},
        )

    # ───────────────────────── 3. 驗證 (3) resetAt 已過 → 100% 且無推定已重置灰字 ─────────────────────────
    cd3, pd3 = base.check_step_dumps(rep, "[(3) resetAt已過]", w2.get("s3"))
    tot3 = base.check_summary_consistency(rep, "[(3)]", cd3, pd3)
    if isinstance(cd3, dict) and isinstance(tot3, dict):
        b3 = base.find_account(cd3, "beta") or {}
        b3_rows = {r["label"]: r for r in (b3.get("rows") or []) if isinstance(r, dict)}
        rows3 = {r["label"]: r for r in (tot3.get("rows") or []) if isinstance(r, dict)}
        lines3 = base.card_lines(pd3, "pool:gemini")
        rep.check(
            "[(3) 數字與合計] resetAt 已過視窗顯示 100%、算進合計（(60+100)/2 = 80, covered=2）",
            (b3_rows.get("Gemini 5 小時") or {}).get("remainingPercent") == 100
            and (b3_rows.get("Gemini 每週") or {}).get("remainingPercent") == 60
            and (rows3.get("Gemini 5 小時") or {}).get("percent") == 80
            and (rows3.get("Gemini 5 小時") or {}).get("covered") == 2,
            {"b3_rows": b3_rows, "total_rows": rows3},
        )
        rep.check(
            "[(3) 灰字移除] 顯示 100% 且不出現「推定已重置」「Syrtis 資料」「不能自動切換」",
            (b3_rows.get("Gemini 5 小時") or {}).get("resetNote") is None
            and (b3_rows.get("Gemini 每週") or {}).get("resetNote") is None
            and b3.get("syrtisAgeHint") is None
            and all("推定已重置" not in ln and "Syrtis 資料" not in ln and "不能自動切換" not in ln for ln in lines3)
            and any("100%" in ln for ln in lines3),
            {"b3_rows": b3_rows, "lines": lines3},
        )

    # ───────────────────────── 4. 驗證 (4) 壞檔 / 缺檔 → 「Syrtis 讀不到」 ─────────────────────────
    w3 = results.get("w3", {})
    for sub_tag, key, exp_status in (
        ("[(4a) 壞檔]", "s4a", "corrupt"),
        ("[(4b) 缺檔]", "s4b", "missing"),
    ):
        cd4, pd4 = base.check_step_dumps(rep, sub_tag, w3.get(key))
        tot4 = base.check_summary_consistency(rep, sub_tag, cd4, pd4)
        if isinstance(cd4, dict) and isinstance(tot4, dict):
            syr4 = cd4.get("syrtis") or {}
            b4 = base.find_account(cd4, "beta") or {}
            rows4 = {r["label"]: r for r in (tot4.get("rows") or []) if isinstance(r, dict)}
            lines4 = base.card_lines(pd4, "pool:gemini")
            rep.check(
                f"{sub_tag} 數字清空：historyStatus={exp_status}、unreadable=True、beta state=never 無 rows、合計 covered=1",
                syr4.get("historyStatus") == exp_status
                and syr4.get("unreadable") is True
                and b4.get("state") == "never"
                and (b4.get("rows") or []) == []
                and (rows4.get("Gemini 5 小時") or {}).get("covered") == 1,
                {"syrtis": syr4, "beta": b4, "rows4": rows4},
            )
            rep.check(
                f"{sub_tag} 灰字：底部顯示「Syrtis 讀不到」、沒有數字的 beta 列一行「beta —」、合計下無說明灰字、無三行灰字與「Syrtis 沒在更新」",
                syr4.get("unreadableHint") == UNREADABLE_HINT
                and UNREADABLE_HINT in lines4
                and "這個合計只含 1 個帳號（沒有數字：beta；原因：Syrtis 讀不到）" not in lines4
                and any(ln.startswith("beta") and ln.endswith("—") for ln in lines4)
                and OLD_STALE_HINT not in lines4
                and all("Syrtis 資料" not in ln and "不能自動切換" not in ln and "推定已重置" not in ln for ln in lines4),
                {"syrtis": syr4, "lines": lines4},
            )

    # ───────────────────────── 5. 驗證 (5) 29 分鐘 / 31 分鐘邊界 ─────────────────────────
    w4 = results.get("w4", {})
    cd5a, pd5a = base.check_step_dumps(rep, "[(5a) 29分鐘邊界]", w4.get("s5a"))
    if isinstance(cd5a, dict) and isinstance(pd5a, dict):
        syr5a = cd5a.get("syrtis") or {}
        b5a = base.find_account(cd5a, "beta") or {}
        lines5a = base.card_lines(pd5a, "pool:gemini")
        rep.check(
            "[(5a) 29分鐘邊界] 顯示數字（60/50/30）、無三行灰字、無「Syrtis 讀不到」與「Syrtis 沒在更新」",
            syr5a.get("historyStatus") == "ok"
            and syr5a.get("stale") is False
            and b5a.get("state") == "live"
            and base.rows_to_map(b5a) == {"Gemini 5 小時": 60, "Gemini 每週": 50, "Claude 每週": 30}
            and b5a.get("syrtisAgeHint") is None
            and all("Syrtis 資料" not in ln and "不能自動切換" not in ln and "推定已重置" not in ln for ln in lines5a)
            and OLD_STALE_HINT not in lines5a
            and UNREADABLE_HINT not in lines5a,
            {"syrtis": syr5a, "beta": b5a, "lines": lines5a},
        )

    cd5b, pd5b = base.check_step_dumps(rep, "[(5b) 31分鐘邊界]", w4.get("s5b"))
    tot5b = base.check_summary_consistency(rep, "[(5b)]", cd5b, pd5b)
    if isinstance(cd5b, dict) and isinstance(tot5b, dict):
        syr5b = cd5b.get("syrtis") or {}
        b5b = base.find_account(cd5b, "beta") or {}
        lines5b = base.card_lines(pd5b, "pool:gemini")
        rep.check(
            "[(5b) 31分鐘邊界] 照常顯示數字並進合計、且不出現三行灰字",
            syr5b.get("historyStatus") == "stale"
            and syr5b.get("stale") is True
            and syr5b.get("unreadable") is False
            and b5b.get("state") == "live"
            and base.rows_to_map(b5b) == {"Gemini 5 小時": 60, "Gemini 每週": 50, "Claude 每週": 30}
            and b5b.get("syrtisAgeHint") is None
            and all("Syrtis 資料" not in ln and "不能自動切換" not in ln and "推定已重置" not in ln for ln in lines5b)
            and OLD_STALE_HINT not in lines5b
            and UNREADABLE_HINT not in lines5b,
            {"syrtis": syr5b, "beta": b5b, "lines": lines5b},
        )

    # ───────────────────────── 6. 驗證 (6) invalid 且 Syrtis 配不上 ─────────────────────────
    cd6, pd6 = base.check_step_dumps(rep, "[(6) invalid且配不上Syrtis]", w1.get("s6"))
    tot6 = base.check_summary_consistency(rep, "[(6)]", cd6, pd6)
    if isinstance(cd6, dict) and isinstance(tot6, dict):
        b6 = base.find_account(cd6, "beta") or {}
        rows6 = {r["label"]: r for r in (tot6.get("rows") or []) if isinstance(r, dict)}
        lines6 = base.card_lines(pd6, "pool:gemini")
        rep.check(
            "[(6) 狀態與數字] invalid 且無 Syrtis：維持 state=invalid、rows=[]、不混舊快取 15/16/17、合計排除並只含 alpha",
            b6.get("state") == "invalid"
            and b6.get("displayed") is True
            and (b6.get("rows") or []) == []
            and b6.get("cannotAutoSwitchHint") is None
            and (rows6.get("Gemini 5 小時") or {}).get("percent") == 80
            and (rows6.get("Gemini 5 小時") or {}).get("covered") == 1
            and (rows6.get("Gemini 5 小時") or {}).get("excludedAccounts") == [{"name": "beta", "reason": "invalid"}],
            {"beta": b6, "rows6": rows6},
        )
        rep.check(
            "[(6) 灰字] 顯示「beta 登入失效」、合計下無說明灰字，不出現「不能自動切換」與舊快取數字",
            b6.get("invalidHint") == "beta 登入失效"
            and "beta 登入失效" in lines6
            and "這個合計只含 1 個帳號（沒有數字：beta；原因：登入失效）" not in lines6
            and CANNOT_AUTO_SWITCH_HINT not in lines6
            and all("15%" not in ln and "16%" not in ln and "17%" not in ln for ln in lines6),
            {"beta": b6, "lines": lines6},
        )

    # ───────────────────────── 7. 隔離與零污染守門 ─────────────────────────
    used_state_dirs = [e.state for e in base.ALL_ENVS]
    psg.check_prod_state_untouched(rep.check, MARKER, used_state_dirs, "[C631]")
    psg.check_real_paths_marker_free(
        rep.check,
        "[C631]",
        [
            (real_syrtis_dir, "content"),
            (real_agyswap_dir, "content"),
            (real_match_state, "content"),
        ],
        MARKER,
    )


WORKTREE_ROOT = Path(".")
CASES = {"C631": c631}


def _on_term(_signum, _frame):
    raise SystemExit(143)


def main() -> int:
    global WORKTREE_ROOT
    signal.signal(signal.SIGTERM, _on_term)
    if len(sys.argv) != 3 or sys.argv[1] not in CASES:
        print("用法：f12-invalid-syrtis-probe.py C631 <worktree 根目錄>", file=sys.stderr)
        return 2

    case = sys.argv[1]
    WORKTREE_ROOT = Path(sys.argv[2]).resolve()
    rep = base.Report()
    app_value = os.environ.get("EXAM_APP", "")
    t_start = time.monotonic()
    base.DEADLINE = t_start + BUDGET
    print(f"{case} 開始（總預算 {BUDGET:g} 秒）", flush=True)
    code = 1
    try:
        if not WORKTREE_ROOT.is_dir():
            rep.check("worktree 根目錄存在", False, str(WORKTREE_ROOT))
        elif not app_value:
            rep.check("EXAM_APP 測試版 App 已指定", False, "未設定")
        else:
            try:
                app = Path(app_value).expanduser().resolve(strict=True)
            except OSError as exc:
                app = None
                rep.check("EXAM_APP 路徑有效", False, str(exc))
            if app is not None:
                if app == PROD_APP_PATH.resolve():
                    rep.check("禁止將 EXAM_APP 指向正式 ~/Applications/codenv.app", False, str(app))
                else:
                    binary = app / "Contents/MacOS/Workbench"
                    if not (binary.is_file() and os.access(binary, os.X_OK)):
                        rep.check("測試 App 的 Workbench 執行檔可執行", False, str(binary))
                    else:
                        print(f"{case} 測試 App：{app}", flush=True)
                        CASES[case](rep, str(app))
        elapsed = time.monotonic() - t_start
        rep.check(f"{case} 總耗時 ≤ 165 秒", elapsed <= 165.0, f"{elapsed:.2f}s")
    except SystemExit:
        raise
    except Exception:
        traceback.print_exc()
        rep.check("探針執行無未預期例外", False, "見上方 traceback")
    finally:
        with base.ENV_LIST_LOCK:
            envs_list = list(base.ALL_ENVS)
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
