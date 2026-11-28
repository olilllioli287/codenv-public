#!/usr/bin/env python3
"""C525：Colab 額度搬進 F12 面板（從左下角移除、右欄保留 Colab (N) 按鈕、未登入顯示查不到且不跑 colab、可重排持久化）。

隔離安全規則（必守）：
  - 測試版 App 必帶 --state-dir <tmp>、--claude-home <tmp>、--background、--test-screen ipad、--test-hidden、
    --usage-fake、--agy-bin <fake>、-NSAppSleepDisabled YES；絕不改 HOME，絕不碰正式檔案與正式偏好。
  - 覆寫 CODENV_COMPACT_DIR、CODENV_POOL_USAGE_FILE、CODENV_DOCKER_PATH、CODENV_EXTRA_KEY_FAKE、
    CODENV_COLAB_DIR、TMPDIR，並清理外來干擾環境變數。
  - 收尾刪除測試實例對應的獨立 .test. UserDefaults suite 與暫存目錄（除非 EXAM_KEEP_TMP=1），
    並以 prod_state_guard 驗證正式 state.json 與正式偏好皆未受觸碰。
  - 內建純函式評分器（整行比對、正負守門雙實測、舊偏好升級路徑）與壞樣本變異對照組（19 種變異全須判 FAIL）。

用法：python3 scripts/exam/f12-colab-card-probe.py C525 <worktree 根目錄>
環境變數：EXAM_APP=<測試用 codenv.app>
"""

from __future__ import annotations

import concurrent.futures
import copy
import json
import math
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import traceback

sys.path.insert(0, str(Path(__file__).resolve().parent))
import prod_state_guard as psg  # noqa: E402

MARKER = psg.new_marker()
WORK_ROOT = Path("/private/tmp/codenv-test/f12-colab-card")
KEEP = os.environ.get("EXAM_KEEP_TMP") == "1"
BUDGET = float(os.environ.get("C525_BUDGET", "110"))
STEP_TIMEOUT = float(os.environ.get("C525_STEP_TIMEOUT", "22"))
DEADLINE = time.monotonic() + BUDGET

CARD_KEY_RE = re.compile(r"^(pool|extra):.+$")
COLAB_KEY = "extra:Colab"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
REAL_BALANCE_RE = re.compile(r"(?:剩餘\s+\d|消耗\s+\d)")
DEFAULT_ISO_DOUBLE_READ_GAP = 2.0
USAGE_FULL_PAGE_GAP = 12.0

EXPECTED_ACTIVE_LINES = ["剩餘 12.3 單位", "消耗 1.76/hr", "1 台開著", "Colab CLI"]
EXPECTED_UNAUTH_LINES = ["剩餘：查不到", "消耗：查不到", "沒有開著的機器", "Colab CLI"]
EXPECTED_AUTH_CTRL_LINES = ["剩餘 77.8 單位", "消耗 2.22/hr", "沒有開著的機器", "Colab CLI"]

# 模擬升級前已存好的 4 欄固定欄與舊一維排序（兩者皆不含 extra:Colab）
UPGRADE_SEED_4COL = [
    ["extra:OpenCode 免費模型", "pool:cc"],
    ["pool:codex", "extra:DeepSeek"],
    ["pool:copilot"],
    ["pool:gemini"],
]
UPGRADE_SEED_LEGACY_ORDER = [
    "extra:OpenCode 免費模型",
    "pool:codex",
    "pool:cc",
    "extra:DeepSeek",
    "pool:copilot",
    "pool:gemini",
]

SCREEN_4COL = [
    "--usage-panel-screen", "1512x945",
    "--usage-panel-parent-size", "1280x800",
    "--usage-panel-ui-scale", "1.0",
]

SIMPLE_FAKE_AGY = """#!/bin/sh
echo '{"event":"error","error":{"message":"c525 fake agy"}}'
exit 1
"""

SIMPLE_FAKE_DOCKER = """#!/bin/sh
exit 1
"""

FAKE_EXTRA_DATA = {
    "deepseek": {
        "status": 200,
        "body": {
            "is_available": True,
            "balance_infos": [
                {
                    "currency": "USD",
                    "total_balance": "9.53",
                    "granted_balance": "0.00",
                    "topped_up_balance": "9.53",
                }
            ],
        },
    },
    "qwen": {
        "exists": True,
        "content": json.dumps(
            {
                "cap_usd": 10.0,
                "spent_usd": 1.93,
                "calls": [{"note": f"c525-qwen-{MARKER}"}],
            },
            ensure_ascii=False,
        ),
    },
}

FAKE_SESSIONS_ONE_MACHINE = {
    "colab-c525-gpu": {
        "name": "colab-c525-gpu",
        "accelerator": "T4",
        "machine_shape": "STANDARD",
        "last_execution": ["2026-11-24T05:00:00Z"],
    }
}

ALL_ENVS: list[TestEnv] = []
ENV_LIST_LOCK = threading.Lock()


class Report:
    def __init__(self):
        self.total = 0
        self.failed = 0

    def check(self, label: str, ok: bool, detail=None):
        self.total += 1
        if ok:
            print(f"  斷言通過：{label}")
        else:
            self.failed += 1
            extra = f"（實際：{detail!r}）" if detail is not None else ""
            print(f"  斷言失敗：{label}{extra}")


def read_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def parse_json(text: str | None):
    if not text:
        return None
    try:
        return json.loads(text)
    except Exception:
        return None


def inspect_png_file(path: Path) -> dict:
    """純檔頭檢查 PNG（不依賴第三方影像庫）：驗存在、大小、8-byte signature、IHDR 寬高。"""
    info: dict = {
        "path": str(path),
        "exists": False,
        "size": 0,
        "is_valid_png": False,
        "width": 0,
        "height": 0,
    }
    if not path.is_file():
        return info
    try:
        data = path.read_bytes()
    except OSError:
        return info
    info["exists"] = True
    info["size"] = len(data)
    if len(data) >= 24 and data[:8] == PNG_SIGNATURE and data[12:16] == b"IHDR":
        w, h = struct.unpack(">II", data[16:24])
        info["is_valid_png"] = True
        info["width"] = int(w)
        info["height"] = int(h)
    return info


def find_cards(dump: dict | None, *, key: str | None = None) -> list[dict]:
    if not isinstance(dump, dict):
        return []
    cards = dump.get("cards")
    if not isinstance(cards, list):
        return []
    out: list[dict] = []
    for c in cards:
        if not isinstance(c, dict):
            continue
        if key is not None and c.get("key") != key:
            continue
        out.append(c)
    return out


def write_suite_plist(suite: str, payload: dict) -> None:
    """只允許寫入測試用獨立 .test. UserDefaults suite，絕不碰正式 domain。"""
    if ".test." not in suite or suite == psg.PROD_DEFAULTS_DOMAIN:
        raise ValueError(f"refuse to modify non-test UserDefaults suite: {suite!r}")
    raw = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    r = subprocess.run(
        ["/usr/bin/defaults", "import", suite, "-"],
        input=raw,
        capture_output=True,
        timeout=10,
    )
    if r.returncode != 0:
        raise RuntimeError(f"defaults import failed ({r.returncode}): {r.stderr.decode(errors='replace')}")


def inspect_colab_marker(path: Path) -> dict:
    """讀取假 --colab-bin 寫出的標記檔，供負向守門與正向對照共用同一套偵測器。"""
    exists = path.is_file()
    content = read_text(path) if exists else ""
    lines = [ln.strip() for ln in (content or "").splitlines() if ln.strip()]
    return {
        "path": str(path),
        "exists": exists,
        "invoked": exists and any("invoked" in ln for ln in lines),
        "has_usage_arg": exists and any("invoked usage" in ln for ln in lines),
        "lines": lines,
    }


def _is_finite_number(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v)


def _safe_height(raw) -> float:
    if _is_finite_number(raw) and float(raw) > 0:
        return float(raw)
    return 0.0


def _shortest_col_idx(bottoms: list[float]) -> int:
    best_i = 0
    best_v = bottoms[0]
    for i in range(1, len(bottoms)):
        if bottoms[i] < best_v:
            best_v = bottoms[i]
            best_i = i
    return best_i


def _card_heights_from_dump(dump: dict) -> dict[str, float]:
    frames = dump.get("cardFrames")
    if not isinstance(frames, dict):
        return {}
    out: dict[str, float] = {}
    for k, rect in frames.items():
        if isinstance(k, str) and isinstance(rect, dict) and _is_finite_number(rect.get("h")) and float(rect["h"]) > 0:
            out[k] = float(rect["h"])
    return out


def _panel_gap_from_dump(dump: dict) -> float:
    scale = dump.get("panelScale")
    if _is_finite_number(scale) and float(scale) > 0:
        return USAGE_FULL_PAGE_GAP * float(scale)
    return USAGE_FULL_PAGE_GAP


def _check_exact_colab_lines(card: dict, expected_lines: list[str], *, label: str) -> list[str]:
    """對 Colab 卡片四行做嚴格整行比對（拒絕小數位數錯、單位字樣錯、多餘後綴）。"""
    errs: list[str] = []
    lines = card.get("lines")
    if not isinstance(lines, list) or not all(isinstance(x, str) for x in lines):
        return [f"{label} lines 不是字串陣列：{lines!r}"]
    if len(lines) != len(expected_lines):
        errs.append(f"{label} 行數應為 {len(expected_lines)}，實際 {len(lines)}：{lines!r}")
    for idx, exp in enumerate(expected_lines):
        actual = lines[idx] if idx < len(lines) else None
        if actual != exp:
            errs.append(f"{label} 第 {idx + 1} 行應為 {exp!r}，實際 {actual!r}")
    return errs


def locate_in_columns(cols: list[list[str]] | None, key: str) -> tuple[int, int] | None:
    if not isinstance(cols, list):
        return None
    for ci, col in enumerate(cols):
        if isinstance(col, list) and key in col:
            return (ci, col.index(key))
    return None


def validate_panel_dump_basics(dump: dict | None) -> list[str]:
    errs: list[str] = []
    if not isinstance(dump, dict):
        return ["panel dump 不是 JSON 物件"]
    cards = dump.get("cards")
    order = dump.get("order")
    col_cards = dump.get("columnCards")
    if not isinstance(cards, list) or not cards:
        errs.append("cards 缺漏或為空")
        return errs
    if not isinstance(order, list):
        errs.append("order 不是陣列")
    if not isinstance(col_cards, list):
        errs.append("columnCards 不是陣列")
    seen: set[str] = set()
    card_keys: list[str] = []
    for idx, c in enumerate(cards):
        if not isinstance(c, dict):
            errs.append(f"cards[{idx}] 不是物件")
            continue
        k = c.get("key")
        t = c.get("title")
        lines = c.get("lines")
        if not isinstance(k, str) or not CARD_KEY_RE.match(k):
            errs.append(f"cards[{idx}].key 非法：{k!r}")
        elif k in seen:
            errs.append(f"cards[{idx}].key 重複：{k!r}")
        else:
            seen.add(k)
            card_keys.append(k)
        if not isinstance(t, str) or not t.strip():
            errs.append(f"cards[{idx}].title 非法：{t!r}")
        if not isinstance(lines, list) or not all(isinstance(x, str) for x in lines):
            errs.append(f"cards[{idx}].lines 非法：{lines!r}")
    if isinstance(order, list) and order != card_keys:
        errs.append(f"order ({order}) 與 cards keys ({card_keys}) 不一致")
    if dump.get("extraLoaded") is not True:
        errs.append(f"extraLoaded 應為 true，實際 {dump.get('extraLoaded')!r}")
    return errs


# ───────────────────────── 純函式評分器（正式驗證與壞樣本變異共用） ─────────────────────────

def evaluate_active_scenario(panel_dump: dict | None, ui_dump: dict | None) -> list[str]:
    """情境 (a) & (b)：假用量 12.34,1.76,1＋1 台開著機器 → F12 卡整行文字相符、左下角無 Colab、右欄有 Colab (1)。"""
    errs = validate_panel_dump_basics(panel_dump)
    if errs:
        return errs
    assert isinstance(panel_dump, dict)

    colab_cards = find_cards(panel_dump, key=COLAB_KEY)
    if len(colab_cards) != 1:
        errs.append(f"F12 應有恰好 1 張 {COLAB_KEY} 卡，實際 {len(colab_cards)}")
    else:
        card = colab_cards[0]
        if card.get("title") != "Colab":
            errs.append(f"Colab 卡標題應為 'Colab'，實際 {card.get('title')!r}")
        errs.extend(_check_exact_colab_lines(card, EXPECTED_ACTIVE_LINES, label="有假用量 Colab 卡"))
        if card.get("highlightMachinesOrange") is not True:
            errs.append(f"開著 1 台時 Colab 卡 highlightMachinesOrange 應為 true，實際 {card.get('highlightMachinesOrange')!r}")

    order = panel_dump.get("order") or []
    if not order or order[-1] != COLAB_KEY:
        errs.append(f"預設順序 {COLAB_KEY} 應排最後，實際 order={order!r}")

    purple_fields = panel_dump.get("purpleFields")
    if isinstance(purple_fields, list):
        if any(isinstance(p, dict) and p.get("cardKey") == COLAB_KEY for p in purple_fields):
            errs.append("Colab 卡不應列入 purpleFields")

    if not isinstance(ui_dump, dict):
        errs.append("colab-ui-dump 缺漏或非 JSON 物件")
        return errs

    footer_texts = ui_dump.get("sidebarFooterTexts")
    if not isinstance(footer_texts, list) or not footer_texts:
        errs.append(f"sidebarFooterTexts 應為非空陣列，實際 {footer_texts!r}")
    else:
        if any(isinstance(t, str) and "colab" in t.lower() for t in footer_texts):
            errs.append(f"左下角 SidebarFooter 仍含 Colab 字樣：{footer_texts!r}")
    if ui_dump.get("sidebarFooterHasColab") is not False:
        errs.append(f"sidebarFooterHasColab 應為 false，實際 {ui_dump.get('sidebarFooterHasColab')!r}")

    if ui_dump.get("rightPanelColabButtonVisible") is not True:
        errs.append(f"有機器開著時右欄應顯示 Colab 按鈕，實際 {ui_dump.get('rightPanelColabButtonVisible')!r}")
    btn_text = ui_dump.get("rightPanelColabButtonText")
    if not isinstance(btn_text, str) or "Colab (1)" not in btn_text:
        errs.append(f"右欄按鈕文字應含 'Colab (1)'，實際 {btn_text!r}")
    colab_info = ui_dump.get("colab")
    if not isinstance(colab_info, dict) or colab_info.get("machineCount") != 1:
        errs.append(f"colab.machineCount 應為 1，實際 {colab_info!r}")
    elif colab_info.get("highlightMachinesOrange") is not True:
        errs.append(f"開著 1 台時 ui_dump colab.highlightMachinesOrange 應為 true，實際 {colab_info!r}")

    return errs


def evaluate_unauth_scenario(
    panel_dump: dict | None,
    ui_dump: dict | None,
    neg_marker_obs: dict | None,
    pos_ctrl_panel: dict | None,
    pos_ctrl_marker_obs: dict | None,
) -> list[str]:
    """情境 (c)＋正向守門對照：
    - 負向組（空 CODENV_COLAB_DIR 無 token.json）：整行顯示「查不到」不含 0、標記檔不存在（未跑 colab）。
    - 正向對照組（CODENV_COLAB_DIR 含假 token.json）：同套 --colab-bin 標記檔確實出現且含 usage、卡片更新為假腳本輸出。
    """
    errs = validate_panel_dump_basics(panel_dump)
    if errs:
        return errs
    assert isinstance(panel_dump, dict)

    colab_cards = find_cards(panel_dump, key=COLAB_KEY)
    if len(colab_cards) != 1:
        errs.append(f"未登入時 F12 仍應有恰好 1 張 {COLAB_KEY} 卡，實際 {len(colab_cards)}")
    else:
        card = colab_cards[0]
        if card.get("title") != "Colab":
            errs.append(f"未登入時 Colab 卡標題應為 'Colab'，實際 {card.get('title')!r}")
        errs.extend(_check_exact_colab_lines(card, EXPECTED_UNAUTH_LINES, label="未登入 Colab 卡"))
        lines = card.get("lines") or []
        joined = "\n".join(x for x in lines if isinstance(x, str))
        if "0" in joined:
            errs.append(f"未登入時 Colab 卡絕不可顯示 0，實際 {lines!r}")
        if card.get("highlightMachinesOrange") is not False:
            errs.append(f"0 台時 highlightMachinesOrange 應為 false，實際 {card.get('highlightMachinesOrange')!r}")

    if not isinstance(neg_marker_obs, dict):
        errs.append(f"負向組缺少標記檔觀測結果：{neg_marker_obs!r}")
    elif neg_marker_obs.get("exists") is not False or neg_marker_obs.get("invoked") is not False:
        errs.append(f"無 token.json 時不應執行 colab 指令（標記檔不應存在）：{neg_marker_obs!r}")

    if not isinstance(pos_ctrl_marker_obs, dict):
        errs.append(f"正向對照組缺少標記檔觀測結果：{pos_ctrl_marker_obs!r}")
    elif (
        pos_ctrl_marker_obs.get("exists") is not True
        or pos_ctrl_marker_obs.get("invoked") is not True
        or pos_ctrl_marker_obs.get("has_usage_arg") is not True
    ):
        errs.append(f"正向對照（有假 token.json）應實際呼叫 colab usage 並寫出標記檔，否則守門偵測無效：{pos_ctrl_marker_obs!r}")

    pos_basic_errs = validate_panel_dump_basics(pos_ctrl_panel)
    if pos_basic_errs:
        errs.extend(f"[正向對照] {e}" for e in pos_basic_errs)
    else:
        assert isinstance(pos_ctrl_panel, dict)
        pos_cards = find_cards(pos_ctrl_panel, key=COLAB_KEY)
        if len(pos_cards) != 1:
            errs.append(f"[正向對照] F12 應有恰好 1 張 {COLAB_KEY} 卡，實際 {len(pos_cards)}")
        else:
            pos_card = pos_cards[0]
            if pos_card.get("title") != "Colab":
                errs.append(f"[正向對照] Colab 卡標題應為 'Colab'，實際 {pos_card.get('title')!r}")
            errs.extend(_check_exact_colab_lines(pos_card, EXPECTED_AUTH_CTRL_LINES, label="[正向對照] Colab 卡"))
            if pos_card.get("highlightMachinesOrange") is not False:
                errs.append(
                    f"[正向對照] 無 sessions.json 時 highlightMachinesOrange 應為 false，實際 {pos_card.get('highlightMachinesOrange')!r}"
                )

    if not isinstance(ui_dump, dict):
        errs.append("未登入情境缺少 colab-ui-dump")
        return errs

    if ui_dump.get("sidebarFooterHasColab") is not False:
        errs.append(f"未登入情境左下角仍含 Colab：{ui_dump.get('sidebarFooterHasColab')!r}")
    if ui_dump.get("rightPanelColabButtonVisible") is not False:
        errs.append(f"無機器時右欄不應顯示 Colab 按鈕：{ui_dump.get('rightPanelColabButtonVisible')!r}")
    colab_info = ui_dump.get("colab")
    if not isinstance(colab_info, dict):
        errs.append("未登入情境缺少 colab 狀態")
    else:
        if colab_info.get("balance") is not None or colab_info.get("ratePerHour") is not None:
            errs.append(f"未登入時 balance/ratePerHour 應為 null，實際 {colab_info!r}")
        if colab_info.get("machineCount") != 0:
            errs.append(f"無 sessions.json 時 machineCount 應為 0，實際 {colab_info!r}")
        if colab_info.get("highlightMachinesOrange") is not False:
            errs.append(f"無機器時 ui_dump colab.highlightMachinesOrange 應為 false，實際 {colab_info!r}")

    return errs


def evaluate_default_isolated_double_read(
    first_dump: dict | None,
    second_dump: dict | None,
    colab_marker_obs: dict | bool,
    gap_seconds: float | None,
) -> list[str]:
    """未設 CODENV_COLAB_DIR 且未設 FAKE 的隔離實例：間隔約 2 秒連讀兩份 dump，卡片內容相同、整行為「查不到」、不含真實餘額且不跑 colab。"""
    errs: list[str] = []
    for tag, d in (("首份", first_dump), ("次份", second_dump)):
        b_errs = validate_panel_dump_basics(d)
        if b_errs:
            errs.extend(f"[{tag}] {e}" for e in b_errs)
    if errs:
        return errs
    assert isinstance(first_dump, dict) and isinstance(second_dump, dict)

    if gap_seconds is None or gap_seconds < 1.85:
        errs.append(f"雙讀間隔應約 2 秒（>= 1.85s），實際 {gap_seconds!r}")

    first_cards = find_cards(first_dump, key=COLAB_KEY)
    second_cards = find_cards(second_dump, key=COLAB_KEY)
    if len(first_cards) != 1 or len(second_cards) != 1:
        errs.append(f"雙讀皆應有恰好 1 張 {COLAB_KEY} 卡，實際 first={len(first_cards)} second={len(second_cards)}")
        return errs

    c1, c2 = first_cards[0], second_cards[0]
    if c1 != c2:
        errs.append(f"兩份 dump 的 Colab 卡片內容不同：first={c1!r} second={c2!r}")
    if first_dump != second_dump:
        errs.append("兩份 dump 整體內容不同（隔離實例首份後不應異動）")

    for tag, card in (("首份", c1), ("次份", c2)):
        if card.get("title") != "Colab":
            errs.append(f"[{tag}] Colab 卡標題應為 'Colab'，實際 {card.get('title')!r}")
        errs.extend(_check_exact_colab_lines(card, EXPECTED_UNAUTH_LINES, label=f"[{tag}] 預設隔離 Colab 卡"))
        lines = card.get("lines") or []
        joined = "\n".join(x for x in lines if isinstance(x, str))
        if "0" in joined:
            errs.append(f"[{tag}] 未設 FAKE 隔離實例 Colab 卡不應含 0，實際 {lines!r}")
        if REAL_BALANCE_RE.search(joined):
            errs.append(f"[{tag}] 未設 FAKE 隔離實例不應出現真實餘額／消耗格式，實際 {lines!r}")
        if card.get("highlightMachinesOrange") is not False:
            errs.append(f"[{tag}] 未設 FAKE 隔離實例 highlightMachinesOrange 應為 false，實際 {card.get('highlightMachinesOrange')!r}")

    invoked = (
        bool(colab_marker_obs.get("exists") or colab_marker_obs.get("invoked"))
        if isinstance(colab_marker_obs, dict)
        else bool(colab_marker_obs)
    )
    if invoked:
        errs.append(f"未設 CODENV_COLAB_DIR 的隔離實例不應執行 colab 指令：{colab_marker_obs!r}")

    return errs


def evaluate_upgrade_scenario(
    panel_dump: dict | None,
    seed_cols: list[list[str]],
    seed_legacy_order: list[str] | None = None,
    prefs_after: dict | None = None,
) -> list[str]:
    """舊偏好升級路徑：種子不含 extra:Colab 的 usageCardColumns.v1 → columnCards 攤平含 extra:Colab 恰 1 次、
    舊卡全在且各欄內相對順序與所在欄完全不變、extra:Colab 落在最矮欄底部，且不破壞原偏好。
    """
    errs = validate_panel_dump_basics(panel_dump)
    if errs:
        return errs
    assert isinstance(panel_dump, dict)

    col_count = len(seed_cols)
    if panel_dump.get("columns") != col_count:
        errs.append(f"升級路徑欄數應為 {col_count}，實際 {panel_dump.get('columns')!r}")
    if panel_dump.get("hasSavedColumns") is not True:
        errs.append(f"升級路徑 hasSavedColumns 應為 true，實際 {panel_dump.get('hasSavedColumns')!r}")
    saved_cols = panel_dump.get("savedColumns")
    if not isinstance(saved_cols, dict) or saved_cols.get(str(col_count)) != seed_cols:
        errs.append(f"升級路徑 savedColumns[{str(col_count)!r}] 應維持原種子 {seed_cols!r}，實際 {saved_cols!r}")

    col_cards = panel_dump.get("columnCards")
    if not isinstance(col_cards, list) or len(col_cards) != col_count or not all(
        isinstance(c, list) and all(isinstance(k, str) for k in c) for c in col_cards
    ):
        errs.append(f"升級路徑 columnCards 應為 {col_count} 欄字串陣列，實際 {col_cards!r}")
        return errs

    flat = [k for col in col_cards for k in col]
    colab_count = flat.count(COLAB_KEY)
    if colab_count != 1:
        errs.append(f"升級路徑 columnCards 攤平後應含 {COLAB_KEY} 恰 1 次，實際 {colab_count} 次：{col_cards!r}")
    if len(flat) != len(set(flat)):
        errs.append(f"升級路徑 columnCards 出現重複卡片：{col_cards!r}")

    expected_old = [k for col in seed_cols for k in col]
    missing_old = [k for k in expected_old if k not in flat]
    if missing_old:
        errs.append(f"升級路徑有舊卡消失：{missing_old!r}（columnCards={col_cards!r}）")

    for ci, expected_col in enumerate(seed_cols):
        actual_old_in_col = [k for k in col_cards[ci] if k != COLAB_KEY]
        if actual_old_in_col != expected_col:
            errs.append(
                f"升級路徑第 {ci} 欄舊卡順序或歸屬被改動：期望 {expected_col!r}，實際 {actual_old_in_col!r}（完整={col_cards!r}）"
            )

    if colab_count == 1:
        colab_pos = locate_in_columns(col_cards, COLAB_KEY)
        assert colab_pos is not None
        colab_col, _ = colab_pos
        if col_cards[colab_col][-1] != COLAB_KEY:
            errs.append(f"升級路徑 {COLAB_KEY} 應落在所在欄最底部，實際位置 {colab_pos}：{col_cards[colab_col]!r}")
        heights = _card_heights_from_dump(panel_dump)
        if all(k in heights for k in expected_old):
            gap = _panel_gap_from_dump(panel_dump)
            bottoms = [
                sum(_safe_height(heights.get(k)) + gap for k in col)
                for col in seed_cols
            ]
            expected_col_idx = _shortest_col_idx(bottoms)
            if colab_col != expected_col_idx:
                errs.append(
                    f"升級路徑 {COLAB_KEY} 應落最矮欄 col {expected_col_idx}（bottoms={[round(b, 2) for b in bottoms]}），實際在 col {colab_col}"
                )

    colab_cards = find_cards(panel_dump, key=COLAB_KEY)
    if len(colab_cards) != 1:
        errs.append(f"升級路徑 cards 應有恰好 1 張 {COLAB_KEY}，實際 {len(colab_cards)}")
    else:
        card = colab_cards[0]
        if card.get("title") != "Colab":
            errs.append(f"升級路徑 Colab 卡標題應為 'Colab'，實際 {card.get('title')!r}")
        errs.extend(_check_exact_colab_lines(card, EXPECTED_ACTIVE_LINES, label="升級路徑 Colab 卡"))
        if card.get("highlightMachinesOrange") is not True:
            errs.append(f"升級路徑開著 1 台時 highlightMachinesOrange 應為 true，實際 {card.get('highlightMachinesOrange')!r}")

    if prefs_after is not None:
        saved_pref_cols = prefs_after.get("usageCardColumns.v1") if isinstance(prefs_after, dict) else None
        if not isinstance(saved_pref_cols, dict) or saved_pref_cols.get(str(col_count)) != seed_cols:
            errs.append(f"升級路徑不應改寫原有 usageCardColumns.v1：實際 {saved_pref_cols!r}")
        if seed_legacy_order is not None and prefs_after.get("usageCardOrder") != seed_legacy_order:
            errs.append(f"升級路徑不應改寫原有 usageCardOrder：實際 {prefs_after.get('usageCardOrder')!r}")

    return errs


def evaluate_panel_shot(shot_info: dict | None) -> list[str]:
    """驗證 --usage-panel-shot 產出檔案存在、為合法 PNG、且寬高均 > 200。"""
    errs: list[str] = []
    if not isinstance(shot_info, dict):
        return ["panel shot 資訊缺漏"]
    if shot_info.get("exists") is not True:
        errs.append(f"panel shot 檔案不存在：{shot_info.get('path')!r}")
        return errs
    if shot_info.get("is_valid_png") is not True:
        errs.append(f"panel shot 不是合法 PNG 檔頭：{shot_info!r}")
    w = shot_info.get("width")
    h = shot_info.get("height")
    if not isinstance(w, int) or isinstance(w, bool) or w <= 200:
        errs.append(f"panel shot 寬度應 > 200，實際 {w!r}")
    if not isinstance(h, int) or isinstance(h, bool) or h <= 200:
        errs.append(f"panel shot 高度應 > 200，實際 {h!r}")
    return errs


def evaluate_order_scenario(
    base_dump: dict | None,
    moved_dump: dict | None,
    relaunch_dump: dict | None,
) -> list[str]:
    """情境 (d)：基線排最後 → --usage-panel-move 移到 pool:cc 前 → 重開後順序與固定欄完全保留。"""
    errs: list[str] = []
    for tag, d in (("基線", base_dump), ("移動後", moved_dump), ("重開後", relaunch_dump)):
        b_errs = validate_panel_dump_basics(d)
        if b_errs:
            errs.extend(f"[{tag}] {e}" for e in b_errs)
    if errs:
        return errs
    assert isinstance(base_dump, dict) and isinstance(moved_dump, dict) and isinstance(relaunch_dump, dict)

    base_order = base_dump.get("order") or []
    if not base_order or base_order[-1] != COLAB_KEY:
        errs.append(f"基線 order 結尾應為 {COLAB_KEY}，實際 {base_order!r}")
    if base_dump.get("hasSavedColumns") is not False:
        errs.append(f"基線 hasSavedColumns 應為 false，實際 {base_dump.get('hasSavedColumns')!r}")

    moved_cols = moved_dump.get("columnCards")
    moved_order = moved_dump.get("order") or []
    if moved_dump.get("hasSavedColumns") is not True:
        errs.append("移動後 hasSavedColumns 應為 true")
    colab_pos = locate_in_columns(moved_cols, COLAB_KEY)
    cc_pos = locate_in_columns(moved_cols, "pool:cc")
    if colab_pos is None or cc_pos is None:
        errs.append(f"移動後缺少 {COLAB_KEY} 或 pool:cc：{moved_cols!r}")
    elif colab_pos != (cc_pos[0], cc_pos[1] - 1):
        errs.append(f"移動後 {COLAB_KEY} ({colab_pos}) 應緊接在 pool:cc ({cc_pos}) 之前：{moved_cols!r}")
    if COLAB_KEY not in moved_order or "pool:cc" not in moved_order or moved_order.index(COLAB_KEY) >= moved_order.index("pool:cc"):
        errs.append(f"移動後 order 中 {COLAB_KEY} 應在 pool:cc 之前：{moved_order!r}")

    relaunch_cols = relaunch_dump.get("columnCards")
    relaunch_order = relaunch_dump.get("order") or []
    if relaunch_dump.get("hasSavedColumns") is not True:
        errs.append("重開後 hasSavedColumns 應為 true")
    if relaunch_cols != moved_cols:
        errs.append(f"重開後 columnCards 未保留：moved={moved_cols!r} relaunch={relaunch_cols!r}")
    if relaunch_order != moved_order:
        errs.append(f"重開後 order 未保留：moved={moved_order!r} relaunch={relaunch_order!r}")

    return errs


# ───────────────────────── 壞樣本變異對照組（必全部判 FAIL） ─────────────────────────

def _with_colab_lines(panel: dict, new_lines: list[str]) -> dict:
    mutated = copy.deepcopy(panel)
    for c in mutated["cards"]:
        if c.get("key") == COLAB_KEY:
            c["lines"] = list(new_lines)
    return mutated


def run_mutation_controls(
    rep: Report,
    active_panel: dict,
    active_ui: dict,
    unauth_panel: dict,
    unauth_ui: dict,
    unauth_marker_obs: dict,
    auth_ctrl_panel: dict,
    auth_ctrl_marker_obs: dict,
    base_panel: dict,
    moved_panel: dict,
    relaunch_panel: dict,
    iso_first_panel: dict,
    iso_second_panel: dict,
    iso_marker_obs: dict,
    iso_gap_seconds: float,
    active_shot_info: dict,
    upgrade_panel: dict,
    upgrade_prefs: dict,
):
    """對真實產出的合法快照做 19 種壞樣本變異，驗證每一種都會被同一套評分器判 FAIL。"""
    # 正向控制組：未變異的合法快照必須 0 錯誤
    rep.check(
        "[對照組-正向] 合法快照通過 active / unauth(+auth-ctrl) / order / default-iso / shot / upgrade 六組評分器",
        not evaluate_active_scenario(active_panel, active_ui)
        and not evaluate_unauth_scenario(unauth_panel, unauth_ui, unauth_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs)
        and not evaluate_order_scenario(base_panel, moved_panel, relaunch_panel)
        and not evaluate_default_isolated_double_read(iso_first_panel, iso_second_panel, iso_marker_obs, iso_gap_seconds)
        and not evaluate_panel_shot(active_shot_info)
        and not evaluate_upgrade_scenario(upgrade_panel, UPGRADE_SEED_4COL, UPGRADE_SEED_LEGACY_ORDER, upgrade_prefs),
        {
            "active": evaluate_active_scenario(active_panel, active_ui),
            "unauth": evaluate_unauth_scenario(unauth_panel, unauth_ui, unauth_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs),
            "order": evaluate_order_scenario(base_panel, moved_panel, relaunch_panel),
            "default_iso": evaluate_default_isolated_double_read(iso_first_panel, iso_second_panel, iso_marker_obs, iso_gap_seconds),
            "shot": evaluate_panel_shot(active_shot_info),
            "upgrade": evaluate_upgrade_scenario(upgrade_panel, UPGRADE_SEED_4COL, UPGRADE_SEED_LEGACY_ORDER, upgrade_prefs),
        },
    )

    # 變異 1：缺少 extra:Colab 卡片
    m1 = copy.deepcopy(active_panel)
    m1["cards"] = [c for c in m1["cards"] if c.get("key") != COLAB_KEY]
    m1["order"] = [k for k in m1["order"] if k != COLAB_KEY]
    m1["columnCards"] = [[k for k in col if k != COLAB_KEY] for col in m1["columnCards"]]
    rep.check("[壞樣本 1] 卡片缺 extra:Colab → 評分器必判 FAIL", bool(evaluate_active_scenario(m1, active_ui)))

    # 變異 2：數字不一致（餘額與速率改錯）
    m2 = _with_colab_lines(active_panel, ["剩餘 99.9 單位", "消耗 9.99/hr", "1 台開著", "Colab CLI"])
    rep.check("[壞樣本 2] 數字與假資料不一致 → 評分器必判 FAIL", bool(evaluate_active_scenario(m2, active_ui)))

    # 變異 3：未登入卻顯示 0 取代「查不到」
    m3 = _with_colab_lines(unauth_panel, ["剩餘 0.0 單位", "消耗 0.00/hr", "沒有開著的機器", "Colab CLI"])
    rep.check(
        "[壞樣本 3] 未登入顯示 0 取代「查不到」→ 評分器必判 FAIL",
        bool(evaluate_unauth_scenario(m3, unauth_ui, unauth_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs)),
    )

    # 變異 4：未登入雖寫「查不到」但機器欄夾帶 0（例如「0 台開著」）
    m4 = _with_colab_lines(unauth_panel, ["剩餘：查不到", "消耗：查不到", "0 台開著", "Colab CLI"])
    rep.check(
        "[壞樣本 4] 未登入機器欄顯示「0 台」→ 評分器必判 FAIL",
        bool(evaluate_unauth_scenario(m4, unauth_ui, unauth_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs)),
    )

    # 變異 5：左下角 SidebarFooter 仍有 Colab 字樣
    m5 = copy.deepcopy(active_ui)
    m5["sidebarFooterTexts"] = list(m5.get("sidebarFooterTexts") or []) + ["Colab 12.3 單位 · 1.76/hr · 1 台開著"]
    m5["sidebarFooterHasColab"] = True
    rep.check("[壞樣本 5] SidebarFooter 仍有 Colab → 評分器必判 FAIL", bool(evaluate_active_scenario(active_panel, m5)))

    # 變異 6：有機器開著但右欄「Colab (1)」按鈕不見
    m6 = copy.deepcopy(active_ui)
    m6["rightPanelColabButtonVisible"] = False
    m6["rightPanelColabButtonText"] = None
    rep.check("[壞樣本 6] 右欄 Colab (1) 按鈕消失 → 評分器必判 FAIL", bool(evaluate_active_scenario(active_panel, m6)))

    # 變異 7a / 7b：直接吃真實正向／負向標記檔實測結果互換（不再只是傳布林）
    rep.check(
        "[壞樣本 7a] 負向組吃進正向實測標記檔（無 token.json 卻跑了 colab）→ 評分器必判 FAIL",
        bool(evaluate_unauth_scenario(unauth_panel, unauth_ui, auth_ctrl_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs)),
    )
    rep.check(
        "[壞樣本 7b] 正向對照吃進負向空標記檔（有假 token.json 卻偵測不到呼叫）→ 評分器必判 FAIL",
        bool(evaluate_unauth_scenario(unauth_panel, unauth_ui, unauth_marker_obs, auth_ctrl_panel, unauth_marker_obs)),
    )

    # 變異 8：重開後排序未保留（退回基線順序）
    m8 = copy.deepcopy(base_panel)
    m8["hasSavedColumns"] = True
    rep.check("[壞樣本 8] 重開後卡片順序未保留 → 評分器必判 FAIL", bool(evaluate_order_scenario(base_panel, moved_panel, m8)))

    # 變異 9：還原成讀真實 dir — 兩份 dump 不同（第 1 份查不到、第 2 份被非同步 colab usage 寫成真實餘額）
    m9_second = _with_colab_lines(iso_second_panel, ["剩餘 186.2 單位", "消耗 0.00/hr", "沒有開著的機器", "Colab CLI"])
    rep.check(
        "[壞樣本 9] 預設隔離實例讀真實 dir 造成雙讀不同 → 評分器必判 FAIL",
        bool(evaluate_default_isolated_double_read(iso_first_panel, m9_second, iso_marker_obs, iso_gap_seconds)),
    )

    # 變異 10：還原成讀真實 dir — 兩份 dump 雖相同但均含真實餘額格式
    m10_both = copy.deepcopy(m9_second)
    rep.check(
        "[壞樣本 10] 預設隔離實例兩份皆含真實餘額格式 → 評分器必判 FAIL",
        bool(evaluate_default_isolated_double_read(m10_both, copy.deepcopy(m10_both), iso_marker_obs, iso_gap_seconds)),
    )

    # 變異 11：--usage-panel-shot 檔案不存在
    m11 = copy.deepcopy(active_shot_info)
    m11["exists"] = False
    m11["size"] = 0
    m11["is_valid_png"] = False
    rep.check("[壞樣本 11] --usage-panel-shot 檔案不存在 → 評分器必判 FAIL", bool(evaluate_panel_shot(m11)))

    # 變異 12：--usage-panel-shot 圖片尺寸太小（≤ 200）或非合法 PNG
    m12_small = copy.deepcopy(active_shot_info)
    m12_small["width"] = 120
    m12_small["height"] = 120
    m12_bad_hdr = copy.deepcopy(active_shot_info)
    m12_bad_hdr["is_valid_png"] = False
    rep.check(
        "[壞樣本 12] --usage-panel-shot 尺寸過小或非合法 PNG → 評分器必判 FAIL",
        bool(evaluate_panel_shot(m12_small)) and bool(evaluate_panel_shot(m12_bad_hdr)),
    )

    # 變異 13：開著 1 台時橘色旗標誤為 false
    m13 = copy.deepcopy(active_panel)
    for c in m13["cards"]:
        if c.get("key") == COLAB_KEY:
            c["highlightMachinesOrange"] = False
    rep.check("[壞樣本 13] 開著 1 台時 highlightMachinesOrange 為 false → 評分器必判 FAIL", bool(evaluate_active_scenario(m13, active_ui)))

    # 變異 14：小數位數錯（三位小數 12.340／兩位小數 12.30／三位小數 1.760）
    m14_bal3 = _with_colab_lines(active_panel, ["剩餘 12.340 單位", "消耗 1.76/hr", "1 台開著", "Colab CLI"])
    m14_bal2 = _with_colab_lines(active_panel, ["剩餘 12.30 單位", "消耗 1.76/hr", "1 台開著", "Colab CLI"])
    m14_rate3 = _with_colab_lines(active_panel, ["剩餘 12.3 單位", "消耗 1.760/hr", "1 台開著", "Colab CLI"])
    rep.check(
        "[壞樣本 14] 小數位數錯（12.340／12.30／1.760）→ 評分器必判 FAIL",
        bool(evaluate_active_scenario(m14_bal3, active_ui))
        and bool(evaluate_active_scenario(m14_bal2, active_ui))
        and bool(evaluate_active_scenario(m14_rate3, active_ui)),
    )

    # 變異 15：單位字樣錯（點／/h／執行中／無開著的機器）
    m15_bal_unit = _with_colab_lines(active_panel, ["剩餘 12.3 點", "消耗 1.76/hr", "1 台開著", "Colab CLI"])
    m15_rate_unit = _with_colab_lines(active_panel, ["剩餘 12.3 單位", "消耗 1.76/h", "1 台開著", "Colab CLI"])
    m15_mach_unit = _with_colab_lines(active_panel, ["剩餘 12.3 單位", "消耗 1.76/hr", "1 台執行中", "Colab CLI"])
    m15_unauth_mach = _with_colab_lines(unauth_panel, ["剩餘：查不到", "消耗：查不到", "無開著的機器", "Colab CLI"])
    rep.check(
        "[壞樣本 15] 單位字樣錯（餘額單位／/hr／機器文案）→ 評分器必判 FAIL",
        bool(evaluate_active_scenario(m15_bal_unit, active_ui))
        and bool(evaluate_active_scenario(m15_rate_unit, active_ui))
        and bool(evaluate_active_scenario(m15_mach_unit, active_ui))
        and bool(evaluate_unauth_scenario(m15_unauth_mach, unauth_ui, unauth_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs)),
    )

    # 變異 16：合法子字串後方加多餘後綴
    m16_bal_sfx = _with_colab_lines(active_panel, ["剩餘 12.3 單位（估計）", "消耗 1.76/hr", "1 台開著", "Colab CLI"])
    m16_rate_sfx = _with_colab_lines(active_panel, ["剩餘 12.3 單位", "消耗 1.76/hr approx", "1 台開著", "Colab CLI"])
    m16_mach_sfx = _with_colab_lines(active_panel, ["剩餘 12.3 單位", "消耗 1.76/hr", "1 台開著！", "Colab CLI"])
    m16_unauth_sfx = _with_colab_lines(unauth_panel, ["剩餘：查不到", "消耗：查不到", "沒有開著的機器（idle）", "Colab CLI"])
    rep.check(
        "[壞樣本 16] 卡片文字加多餘後綴 → 評分器必判 FAIL",
        bool(evaluate_active_scenario(m16_bal_sfx, active_ui))
        and bool(evaluate_active_scenario(m16_rate_sfx, active_ui))
        and bool(evaluate_active_scenario(m16_mach_sfx, active_ui))
        and bool(evaluate_unauth_scenario(m16_unauth_sfx, unauth_ui, unauth_marker_obs, auth_ctrl_panel, auth_ctrl_marker_obs)),
    )

    # 變異 17：舊偏好升級路徑 Colab 重複出現（columnCards 出現 2 次，保留 cards/order 合法以專測升級檢查）
    m17 = copy.deepcopy(upgrade_panel)
    colab_loc = locate_in_columns(m17["columnCards"], COLAB_KEY)
    dup_target_col = ((colab_loc[0] + 1) % len(m17["columnCards"])) if colab_loc is not None else 0
    m17["columnCards"][dup_target_col].append(COLAB_KEY)
    rep.check(
        "[壞樣本 17] 升級路徑 extra:Colab 重複出現 → 評分器必判 FAIL",
        bool(evaluate_upgrade_scenario(m17, UPGRADE_SEED_4COL, UPGRADE_SEED_LEGACY_ORDER, upgrade_prefs)),
    )

    # 變異 18：舊偏好升級路徑舊卡消失（移除 pool:codex 並同步 order/cards/cardFrames）
    m18 = copy.deepcopy(upgrade_panel)
    dropped_key = "pool:codex"
    m18["columnCards"] = [[k for k in col if k != dropped_key] for col in m18["columnCards"]]
    m18["order"] = [k for k in m18["order"] if k != dropped_key]
    m18["cards"] = [c for c in m18["cards"] if c.get("key") != dropped_key]
    if isinstance(m18.get("cardFrames"), dict):
        m18["cardFrames"].pop(dropped_key, None)
    rep.check(
        "[壞樣本 18] 升級路徑舊卡消失 → 評分器必判 FAIL",
        bool(evaluate_upgrade_scenario(m18, UPGRADE_SEED_4COL, UPGRADE_SEED_LEGACY_ORDER, upgrade_prefs)),
    )

    # 變異 19：舊偏好升級路徑舊卡順序被洗（第 0 欄舊卡反轉並同步 order/cards）
    m19 = copy.deepcopy(upgrade_panel)
    col0 = m19["columnCards"][0]
    col0_old = [k for k in col0 if k != COLAB_KEY]
    col0_extra = [k for k in col0 if k == COLAB_KEY]
    m19["columnCards"][0] = list(reversed(col0_old)) + col0_extra
    new_order = [k for col in m19["columnCards"] for k in col]
    cards_by_key = {c["key"]: c for c in m19["cards"]}
    m19["order"] = new_order
    m19["cards"] = [cards_by_key[k] for k in new_order if k in cards_by_key]
    rep.check(
        "[壞樣本 19] 升級路徑舊卡順序被洗 → 評分器必判 FAIL",
        bool(evaluate_upgrade_scenario(m19, UPGRADE_SEED_4COL, UPGRADE_SEED_LEGACY_ORDER, upgrade_prefs)),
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
    """單一隔離 state-dir、colab-dir 與對應測試 UserDefaults suite；不改 HOME、不碰正式資料。"""

    def __init__(self, case: str, key: str, app: str):
        self.case = case
        self.key = key
        self.app = app

        WORK_ROOT.mkdir(parents=True, exist_ok=True)
        self.root = Path(tempfile.mkdtemp(prefix=f"{case}-{MARKER}-{key}-", dir=WORK_ROOT)).resolve()
        self.state = self.root / "state"
        self.fake = self.root / "fake"
        self.colab_dir = self.root / "colab-dir"
        self.claude = self.root / "claude-home"
        self.tmp = self.root / "tmp"
        self.bin = self.root / "bin"
        for d in (
            self.state / "compact-state",
            self.fake,
            self.colab_dir,
            self.claude,
            self.tmp,
            self.bin,
        ):
            d.mkdir(parents=True, exist_ok=True)

        self.suite_name = psg.compute_test_suite_name(app, self.state)

        self.agy_bin = self.bin / "fake-agy"
        self.docker_bin = self.bin / "fake-docker"
        self.colab_bin = self.bin / "fake-colab"
        self.colab_marker = self.root / "colab-bin-invoked.marker"

        self.agy_bin.write_text(SIMPLE_FAKE_AGY, encoding="utf-8")
        self.agy_bin.chmod(0o755)
        self.docker_bin.write_text(SIMPLE_FAKE_DOCKER, encoding="utf-8")
        self.docker_bin.chmod(0o755)

        fake_colab_script = (
            "#!/bin/sh\n"
            f'printf "invoked %s\\n" "$*" >> "{self.colab_marker}"\n'
            'echo "Current balance: 77.77 compute units"\n'
            'echo "Usage rate: 2.22/hr"\n'
            'echo "Active assignments: 1"\n'
            "exit 0\n"
        )
        self.colab_bin.write_text(fake_colab_script, encoding="utf-8")
        self.colab_bin.chmod(0o755)

        self._lock = threading.Lock()
        self._active_proc: subprocess.Popen | None = None
        self._active_log_fp = None

        with ENV_LIST_LOCK:
            ALL_ENVS.append(self)

    def write_sessions(self, payload: dict):
        (self.colab_dir / "sessions.json").write_text(
            json.dumps(payload, ensure_ascii=False, indent=2),
            encoding="utf-8",
        )

    def write_token(self, payload: dict | None = None):
        (self.colab_dir / "token.json").write_text(
            json.dumps(payload if payload is not None else {}, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )

    def seed_prefs(self, data: dict):
        write_suite_plist(self.suite_name, data)

    def read_prefs(self) -> dict:
        return psg.read_suite_plist(self.suite_name)

    def inspect_colab_marker(self) -> dict:
        return inspect_colab_marker(self.colab_marker)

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
            psg.delete_suite_plist(self.suite_name)
        except Exception:
            pass
        shutil.rmtree(self.root, ignore_errors=True)


class StepRun:
    """單次測試實例啟動並收集 usage-panel-dump（及可選 colab-ui-dump、usage-panel-shot、雙讀）。"""

    def __init__(
        self,
        env: TestEnv,
        step_name: str,
        *,
        fake_colab_usage: str | None = None,
        set_colab_dir: bool = True,
        collect_ui_dump: bool = False,
        collect_panel_shot: bool = False,
        double_read_gap: float | None = None,
        wait_for_colab_marker: bool = False,
        expected_colab_lines: list[str] | None = None,
        extra_flags: list[str] | None = None,
    ):
        self.env = env
        self.step_name = step_name
        self.fake_colab_usage = fake_colab_usage
        self.set_colab_dir = set_colab_dir
        self.collect_ui_dump = collect_ui_dump
        self.collect_panel_shot = collect_panel_shot
        self.double_read_gap = double_read_gap
        self.wait_for_colab_marker = wait_for_colab_marker
        self.expected_colab_lines = list(expected_colab_lines) if expected_colab_lines is not None else None
        self.extra_flags = list(extra_flags or [])

        self.panel_dump_path = env.state / f"usage-panel-dump-{step_name}.json"
        self.ui_dump_path = env.state / f"colab-ui-dump-{step_name}.json"
        self.shot_path = env.state / f"usage-panel-shot-{step_name}.png"
        self.fake_json_path = env.fake / f"extra-fake-{step_name}.json"
        self.app_log = env.root / f"app-{step_name}.log"

        self.panel_dump: dict | None = None
        self.ui_dump: dict | None = None
        self.shot_info: dict | None = None
        self.first_panel_dump_text: str | None = None
        self.first_panel_dump: dict | None = None
        self.second_panel_dump_text: str | None = None
        self.second_panel_dump: dict | None = None
        self.t_first_dump: float | None = None
        self.t_second_dump: float | None = None
        self.double_read_elapsed: float | None = None
        self.timed_out: bool = False
        self.skipped_budget: bool = False
        self.early_rc: int | None = None
        self.crash_err: str | None = None

    def _refresh_outputs(self):
        if self.panel_dump_path.exists():
            parsed = parse_json(read_text(self.panel_dump_path))
            if isinstance(parsed, dict):
                self.panel_dump = parsed
        if self.collect_ui_dump and self.ui_dump_path.exists():
            parsed_ui = parse_json(read_text(self.ui_dump_path))
            if isinstance(parsed_ui, dict):
                self.ui_dump = parsed_ui

    def _shot_ready(self) -> bool:
        if not self.collect_panel_shot:
            return True
        try:
            return self.shot_path.is_file() and self.shot_path.stat().st_size >= 24
        except OSError:
            return False

    def _ready(self) -> bool:
        if self.panel_dump is None:
            return False
        if self.collect_ui_dump and self.ui_dump is None:
            return False
        if not self._shot_ready():
            return False
        if self.wait_for_colab_marker:
            try:
                if not (self.env.colab_marker.is_file() and self.env.colab_marker.stat().st_size > 0):
                    return False
            except OSError:
                return False
        if self.expected_colab_lines is not None:
            cards = find_cards(self.panel_dump, key=COLAB_KEY)
            if len(cards) != 1 or cards[0].get("lines") != self.expected_colab_lines:
                return False
        return True

    def run(self, *, timeout: float = STEP_TIMEOUT, settle: float = 0.45) -> StepRun:
        rem = DEADLINE - time.monotonic()
        if rem <= 2.5:
            self.skipped_budget = True
            return self
        limit = min(timeout, max(2.0, rem - 1.5))

        try:
            for p in (self.panel_dump_path, self.ui_dump_path, self.shot_path):
                if p.exists():
                    p.unlink()
            self.fake_json_path.write_text(
                json.dumps(FAKE_EXTRA_DATA, ensure_ascii=False, indent=2),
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
                "--colab-bin", str(self.env.colab_bin),
                "--usage-panel-open",
                "--usage-panel-dump", str(self.panel_dump_path),
            ] + SCREEN_4COL
            if self.collect_panel_shot:
                cmd += ["--usage-panel-shot", str(self.shot_path)]
            if self.collect_ui_dump:
                cmd += ["--colab-ui-dump", str(self.ui_dump_path)]
            cmd += self.extra_flags + [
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
                "CODENV_COLAB_DIR",
                "CODENV_COLAB_FAKE_USAGE",
                "CODENV_COLAB_STOP_AT",
            ):
                env.pop(k, None)
            env["TMPDIR"] = str(self.env.tmp) + "/"
            env["CODENV_COMPACT_DIR"] = str(self.env.state / "compact-state")
            env["CODENV_POOL_USAGE_FILE"] = str(self.env.state / "pool-usage.json")
            env["CODENV_DOCKER_PATH"] = str(self.env.docker_bin)
            env["CODENV_USAGE_FAKE_AGY2"] = "ok"
            env["CODENV_EXTRA_KEY_FAKE"] = str(self.fake_json_path)
            if self.set_colab_dir:
                env["CODENV_COLAB_DIR"] = str(self.env.colab_dir)
            if self.fake_colab_usage is not None:
                env["CODENV_COLAB_FAKE_USAGE"] = self.fake_colab_usage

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

            if self.double_read_gap is not None:
                while time.monotonic() - t0 < limit:
                    if self.panel_dump_path.exists():
                        raw = read_text(self.panel_dump_path)
                        parsed = parse_json(raw)
                        if isinstance(parsed, dict):
                            self.first_panel_dump_text = raw
                            self.first_panel_dump = parsed
                            self.t_first_dump = time.monotonic()
                            break
                    if proc.poll() is not None:
                        if self.panel_dump_path.exists():
                            raw = read_text(self.panel_dump_path)
                            parsed = parse_json(raw)
                            if isinstance(parsed, dict):
                                self.first_panel_dump_text = raw
                                self.first_panel_dump = parsed
                                self.t_first_dump = time.monotonic()
                        break
                    time.sleep(0.05)

                if self.first_panel_dump is not None and self.t_first_dump is not None:
                    target_t = self.t_first_dump + self.double_read_gap
                    while time.monotonic() < target_t:
                        if time.monotonic() >= DEADLINE - 0.5:
                            break
                        time.sleep(min(0.05, max(0.0, target_t - time.monotonic())))
                    raw2 = read_text(self.panel_dump_path)
                    parsed2 = parse_json(raw2)
                    self.second_panel_dump_text = raw2
                    self.second_panel_dump = parsed2 if isinstance(parsed2, dict) else None
                    self.t_second_dump = time.monotonic()
                    self.double_read_elapsed = self.t_second_dump - self.t_first_dump
                    self.panel_dump = self.second_panel_dump or self.first_panel_dump
                else:
                    self.timed_out = True
                    self.early_rc = proc.poll()
                self.env.stop_active()
            else:
                ready_at: float | None = None
                while time.monotonic() - t0 < limit:
                    self._refresh_outputs()
                    if self._ready():
                        if ready_at is None:
                            ready_at = time.monotonic()
                        if time.monotonic() - ready_at >= settle:
                            break
                    if proc.poll() is not None:
                        self._refresh_outputs()
                        break
                    time.sleep(0.12)

                if not self._ready():
                    self.timed_out = True
                    self.early_rc = proc.poll()
                self.env.stop_active()
                self._refresh_outputs()
                if self.collect_panel_shot:
                    self.shot_info = inspect_png_file(self.shot_path)
        except Exception as exc:
            self.crash_err = f"{type(exc).__name__}: {exc}"
            self.env.stop_active()
        return self


def check_step_outputs(
    rep: Report,
    tag: str,
    st: StepRun | None,
    *,
    need_ui: bool = False,
    need_shot: bool = False,
) -> bool:
    if st is None:
        rep.check(f"{tag} 步驟物件存在", False, "None")
        return False
    if st.skipped_budget:
        rep.check(f"{tag} 預算內完成", False, "skipped due to budget")
        return False
    if st.crash_err:
        rep.check(f"{tag} 測試實例未發生例外", False, st.crash_err)
        return False
    if st.timed_out or st.panel_dump is None:
        log_tail = (read_text(st.app_log) or "")[-600:]
        marker_detail = f", marker={st.env.inspect_colab_marker()!r}" if st.wait_for_colab_marker else ""
        rep.check(
            f"{tag} 在時限內寫出有效 dump",
            False,
            f"timed_out={st.timed_out}, rc={st.early_rc}, panel={st.panel_dump is not None}, ui={st.ui_dump is not None}, shot={st.shot_info}{marker_detail}, log={log_tail!r}",
        )
        return False
    if need_ui and st.ui_dump is None:
        rep.check(f"{tag} 寫出 colab-ui-dump", False, "ui_dump is None")
        return False
    if need_shot and not (isinstance(st.shot_info, dict) and st.shot_info.get("exists") is True):
        log_tail = (read_text(st.app_log) or "")[-600:]
        rep.check(f"{tag} 寫出 usage-panel-shot PNG", False, f"shot_info={st.shot_info!r}, log={log_tail!r}")
        return False
    return True


def c525(rep: Report, app: str, repo: Path):
    # 平行執行六個獨立隔離組：active（a+b+shot）、unauth（c 負向）、auth_ctrl（c 正向守門對照）、
    # default_iso（未設 COLAB_DIR/FAKE 2 秒雙讀）、order（d）、upgrade（舊偏好不含 extra:Colab 升級路徑）
    env_active = TestEnv("C525", "active", app)
    env_active.write_sessions(FAKE_SESSIONS_ONE_MACHINE)

    env_unauth = TestEnv("C525", "unauth", app)
    # 刻意不建立 token.json 也不建立 sessions.json

    env_auth_ctrl = TestEnv("C525", "auth-ctrl", app)
    # 正向對照：在 /private/tmp/codenv-test 底下自己的隔離 colab_dir 放假 token.json（空 JSON），不設假用量，不碰真實 ~/.config/colab-cli
    env_auth_ctrl.write_token({})

    env_default_iso = TestEnv("C525", "default-iso", app)
    # 刻意不設 CODENV_COLAB_DIR 也不設 CODENV_COLAB_FAKE_USAGE，驗證隔離預設不讀真實 ~/.config/colab-cli

    env_order = TestEnv("C525", "order", app)
    env_order.write_sessions(FAKE_SESSIONS_ONE_MACHINE)

    env_upgrade = TestEnv("C525", "upgrade", app)
    env_upgrade.write_sessions(FAKE_SESSIONS_ONE_MACHINE)
    env_upgrade.seed_prefs({
        "usageCardColumns.v1": {"4": UPGRADE_SEED_4COL},
        "usageCardOrder": UPGRADE_SEED_LEGACY_ORDER,
    })

    def run_active():
        return StepRun(
            env_active,
            "active",
            fake_colab_usage="12.34,1.76,1",
            collect_ui_dump=True,
            collect_panel_shot=True,
        ).run()

    def run_unauth():
        return StepRun(
            env_unauth,
            "unauth",
            fake_colab_usage=None,
            collect_ui_dump=True,
        ).run()

    def run_auth_ctrl():
        return StepRun(
            env_auth_ctrl,
            "auth-ctrl",
            fake_colab_usage=None,
            wait_for_colab_marker=True,
            expected_colab_lines=EXPECTED_AUTH_CTRL_LINES,
        ).run()

    def run_default_iso():
        return StepRun(
            env_default_iso,
            "default-iso",
            fake_colab_usage=None,
            set_colab_dir=False,
            double_read_gap=DEFAULT_ISO_DOUBLE_READ_GAP,
        ).run()

    def run_order():
        s_base = StepRun(
            env_order,
            "order-base",
            fake_colab_usage="12.34,1.76,1",
        ).run()
        s_move = StepRun(
            env_order,
            "order-move",
            fake_colab_usage="12.34,1.76,1",
            extra_flags=["--usage-panel-move", f"{COLAB_KEY}:before:pool:cc"],
        ).run()
        s_relaunch = StepRun(
            env_order,
            "order-relaunch",
            fake_colab_usage="12.34,1.76,1",
        ).run()
        return (s_base, s_move, s_relaunch)

    def run_upgrade():
        return StepRun(
            env_upgrade,
            "upgrade",
            fake_colab_usage="12.34,1.76,1",
        ).run()

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        f_active = ex.submit(run_active)
        f_unauth = ex.submit(run_unauth)
        f_auth_ctrl = ex.submit(run_auth_ctrl)
        f_default_iso = ex.submit(run_default_iso)
        f_order = ex.submit(run_order)
        f_upgrade = ex.submit(run_upgrade)
        st_active = f_active.result()
        st_unauth = f_unauth.result()
        st_auth_ctrl = f_auth_ctrl.result()
        st_default_iso = f_default_iso.result()
        st_base, st_move, st_relaunch = f_order.result()
        st_upgrade = f_upgrade.result()

    # ── (a) & (b) 有假用量與開著機器＋F12 面板截圖 ──
    active_ok = check_step_outputs(rep, "[a+b 有假用量與開著機器]", st_active, need_ui=True, need_shot=True)
    if active_ok:
        active_errs = evaluate_active_scenario(st_active.panel_dump, st_active.ui_dump)
        rep.check(
            "[a] F12 含 extra:Colab（整行「剩餘 12.3 單位」／「消耗 1.76/hr」／「1 台開著」／「Colab CLI」）、預設排最後、左下角無 Colab",
            not active_errs,
            active_errs,
        )
        active_colab_cards = find_cards(st_active.panel_dump, key=COLAB_KEY)
        active_colab_card = active_colab_cards[0] if len(active_colab_cards) == 1 else None
        active_colab_lines = active_colab_card.get("lines") if isinstance(active_colab_card, dict) else None
        rep.check(
            "[a] 開著 1 台時 Colab 卡機器行整行為「1 台開著」且橘色旗標 highlightMachinesOrange 為 true",
            isinstance(active_colab_card, dict)
            and active_colab_lines == EXPECTED_ACTIVE_LINES
            and active_colab_card.get("highlightMachinesOrange") is True
            and isinstance(st_active.ui_dump, dict)
            and isinstance(st_active.ui_dump.get("colab"), dict)
            and st_active.ui_dump["colab"].get("highlightMachinesOrange") is True,
            {"card": active_colab_card, "ui_colab": (st_active.ui_dump or {}).get("colab")},
        )
        rep.check(
            "[a] 設 CODENV_COLAB_FAKE_USAGE 時不執行外部 colab 指令",
            not env_active.colab_marker.exists(),
            str(env_active.colab_marker),
        )
        rep.check(
            "[b] 有機器開著時右欄「Colab (1)」按鈕仍在",
            isinstance(st_active.ui_dump, dict)
            and st_active.ui_dump.get("rightPanelColabButtonVisible") is True
            and "Colab (1)" in str(st_active.ui_dump.get("rightPanelColabButtonText") or ""),
            st_active.ui_dump,
        )
        shot_errs = evaluate_panel_shot(st_active.shot_info)
        rep.check(
            "[shot] --usage-panel-shot 寫出合法 PNG 且寬高均 > 200",
            not shot_errs,
            shot_errs or st_active.shot_info,
        )

    # ── (c) 未登入／讀不到（負向守門）＋有假 token.json（正向對照，證明偵測有效） ──
    unauth_ok = check_step_outputs(rep, "[c 未登入讀不到]", st_unauth, need_ui=True)
    auth_ctrl_ok = check_step_outputs(rep, "[c-正向對照 有假 token.json]", st_auth_ctrl)
    unauth_marker_obs = env_unauth.inspect_colab_marker()
    auth_ctrl_marker_obs = env_auth_ctrl.inspect_colab_marker()
    rep.check(
        "[c-正向對照] 暫存 CODENV_COLAB_DIR 含假 token.json 時確實執行 --colab-bin usage 並產生標記檔（證明守門偵測器有效）",
        auth_ctrl_marker_obs["exists"]
        and auth_ctrl_marker_obs["invoked"]
        and auth_ctrl_marker_obs["has_usage_arg"],
        auth_ctrl_marker_obs,
    )
    if unauth_ok and auth_ctrl_ok:
        unauth_errs = evaluate_unauth_scenario(
            st_unauth.panel_dump,
            st_unauth.ui_dump,
            unauth_marker_obs,
            st_auth_ctrl.panel_dump,
            auth_ctrl_marker_obs,
        )
        rep.check(
            "[c] 負向組（無 token.json）整行顯示「查不到」不含 0 且不跑 colab；正向對照（有假 token.json）確實觸發 colab usage 並更新卡片",
            not unauth_errs,
            unauth_errs,
        )
        rep.check(
            "[c] 負向組假 --colab-bin 標記檔不存在（對照正向組有標記檔，證明未觸發互動登入）",
            not unauth_marker_obs["exists"] and not unauth_marker_obs["invoked"],
            unauth_marker_obs,
        )

    # ── (iso) 未設 CODENV_COLAB_DIR 與假用量的隔離實例：2 秒雙讀穩定為「查不到」 ──
    default_iso_ok = check_step_outputs(rep, "[iso 預設隔離雙讀]", st_default_iso)
    iso_marker_obs = env_default_iso.inspect_colab_marker()
    if default_iso_ok:
        iso_errs = evaluate_default_isolated_double_read(
            st_default_iso.first_panel_dump,
            st_default_iso.second_panel_dump,
            iso_marker_obs,
            st_default_iso.double_read_elapsed,
        )
        rep.check(
            "[iso] 未設 CODENV_COLAB_DIR／FAKE 的隔離實例間隔約 2 秒雙讀一致、整行顯示「查不到」且不讀真實帳號",
            not iso_errs,
            iso_errs or {"gap_s": round(st_default_iso.double_read_elapsed or 0.0, 2)},
        )

    # ── (d) 卡片排序持久化 ──
    order_steps_ok = (
        check_step_outputs(rep, "[d 基線]", st_base)
        and check_step_outputs(rep, "[d 移動 extra:Colab 到 pool:cc 前]", st_move)
        and check_step_outputs(rep, "[d 重開驗證持久化]", st_relaunch)
    )
    order_prefs = env_order.read_prefs()
    active_prefs = env_active.read_prefs()
    unauth_prefs = env_unauth.read_prefs()
    auth_ctrl_prefs = env_auth_ctrl.read_prefs()
    default_iso_prefs = env_default_iso.read_prefs()
    upgrade_prefs = env_upgrade.read_prefs()
    if order_steps_ok:
        order_errs = evaluate_order_scenario(st_base.panel_dump, st_move.panel_dump, st_relaunch.panel_dump)
        rep.check(
            "[d] extra:Colab 預設排最後，--usage-panel-move 移到 pool:cc 前並跨重開保留",
            not order_errs,
            order_errs,
        )

    # ── (upgrade) 舊偏好升級路徑（已存固定欄與舊排序不含 extra:Colab） ──
    upgrade_ok = check_step_outputs(rep, "[upgrade 舊偏好不含 extra:Colab]", st_upgrade)
    if upgrade_ok:
        upgrade_errs = evaluate_upgrade_scenario(
            st_upgrade.panel_dump,
            UPGRADE_SEED_4COL,
            UPGRADE_SEED_LEGACY_ORDER,
            upgrade_prefs,
        )
        rep.check(
            "[upgrade] 舊固定欄不含 extra:Colab → 攤平含 extra:Colab 恰 1 次、舊卡全在且各欄相對順序不變、新卡落最矮欄底部",
            not upgrade_errs,
            upgrade_errs or (st_upgrade.panel_dump or {}).get("columnCards"),
        )

    # ── 靜態守門（左下角移除 Colab、右欄保留 Colab (N) 按鈕、ColabMonitor 隔離預設） ──
    footer_src = read_text(repo / "Sources/Workbench/SidebarFooter.swift") or ""
    right_src = read_text(repo / "Sources/Workbench/RightPanelView.swift") or ""
    colab_mon_src = read_text(repo / "Sources/Workbench/ColabMonitor.swift") or ""
    rep.check(
        "[靜態守門] Sources/Workbench/SidebarFooter.swift 不含 Colab（不分大小寫）",
        bool(footer_src) and ("colab" not in footer_src.lower()),
    )
    rep.check(
        "[靜態守門] Sources/Workbench/RightPanelView.swift 仍保留右欄 Colab (N) 按鈕與 ColabPopover()",
        'Text("Colab (\\(colab.machines.count))")' in right_src and "ColabPopover()" in right_src,
    )
    rep.check(
        "[靜態守門] Sources/Workbench/ColabMonitor.swift 隔離實例預設不讀真實 ~/.config/colab-cli",
        "static func resolvedConfigDir(" in colab_mon_src and "codenv-colab-isolated-" in colab_mon_src,
    )

    # ── 壞樣本變異對照組 ──
    if (
        active_ok
        and unauth_ok
        and auth_ctrl_ok
        and default_iso_ok
        and order_steps_ok
        and upgrade_ok
        and st_default_iso.first_panel_dump is not None
        and st_default_iso.second_panel_dump is not None
        and st_default_iso.double_read_elapsed is not None
        and st_active.shot_info is not None
    ):
        assert st_active.panel_dump is not None and st_active.ui_dump is not None
        assert st_unauth.panel_dump is not None and st_unauth.ui_dump is not None
        assert st_auth_ctrl.panel_dump is not None
        assert st_base.panel_dump is not None and st_move.panel_dump is not None and st_relaunch.panel_dump is not None
        assert st_upgrade.panel_dump is not None
        run_mutation_controls(
            rep,
            st_active.panel_dump,
            st_active.ui_dump,
            st_unauth.panel_dump,
            st_unauth.ui_dump,
            unauth_marker_obs,
            st_auth_ctrl.panel_dump,
            auth_ctrl_marker_obs,
            st_base.panel_dump,
            st_move.panel_dump,
            st_relaunch.panel_dump,
            st_default_iso.first_panel_dump,
            st_default_iso.second_panel_dump,
            iso_marker_obs,
            st_default_iso.double_read_elapsed,
            st_active.shot_info,
            st_upgrade.panel_dump,
            upgrade_prefs,
        )
    else:
        rep.check("[對照組] 前置場景成功後執行 19 種壞樣本變異", False, "前置步驟失敗，無法產生真實基線快照")

    # ── 隔離與正式狀態守門 ──
    state_dirs = [
        env_active.state,
        env_unauth.state,
        env_auth_ctrl.state,
        env_default_iso.state,
        env_order.state,
        env_upgrade.state,
    ]
    psg.check_prod_state_untouched(rep.check, MARKER, state_dirs, label="C525")

    expected_saved_cols = (
        st_relaunch.panel_dump.get("savedColumns")
        if isinstance(st_relaunch.panel_dump, dict)
        else None
    )
    written_checks: list[tuple[str, dict, str, object]] = [
        (env_upgrade.suite_name, upgrade_prefs, "usageCardColumns.v1", {"4": UPGRADE_SEED_4COL}),
    ]
    if expected_saved_cols:
        written_checks.insert(0, (env_order.suite_name, order_prefs, "usageCardColumns.v1", expected_saved_cols))
    psg.check_isolated_defaults_suite(
        rep.check,
        "C525",
        app,
        state_dirs,
        written_checks=written_checks,
        clean_checks=[
            (env_active.suite_name, active_prefs, "usageCardColumns.v1"),
            (env_unauth.suite_name, unauth_prefs, "usageCardColumns.v1"),
            (env_auth_ctrl.suite_name, auth_ctrl_prefs, "usageCardColumns.v1"),
            (env_default_iso.suite_name, default_iso_prefs, "usageCardColumns.v1"),
        ],
        marker=MARKER,
    )


CASES = {"C525": c525}


def _on_term(_signum, _frame):
    raise SystemExit(143)


def main() -> int:
    signal.signal(signal.SIGTERM, _on_term)
    if len(sys.argv) != 3 or sys.argv[1] not in CASES:
        print("用法：f12-colab-card-probe.py C525 <worktree 根目錄>", file=sys.stderr)
        return 2

    case = sys.argv[1]
    repo = Path(sys.argv[2]).resolve()
    rep = Report()
    app_value = os.environ.get("EXAM_APP", "")
    t_start = time.monotonic()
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
        for env in ALL_ENVS:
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
