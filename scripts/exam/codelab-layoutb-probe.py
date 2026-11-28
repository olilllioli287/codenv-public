#!/usr/bin/env python3
"""C520 原生考卷探針：CodeLab 版面 B（AI 在右／左切換、預設 below、未存字＋token＋undo、分隔條雙向拖曳與持久化、⌃A focusmove、桌寵讓位、swap 不重疊／noAI 聊天隱藏且程式碼區佔滿）。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/codelab-layoutb-probe.py C520 <worktree 根目錄>

隔離（沿用 C519 骨架）：
  - 專屬 /private/tmp/codenv-test/codelab-layoutb-<MARKER> 暫存 --state-dir 與暫存練習資料夾；不碰正式資料、不啟動正式 ~/Applications/codenv.app
  - 偏好寫入只碰「測試專用 suite」（com.local.aiworkbench.test.<hash>），收尾刪掉；不碰正式偏好；defaults write 失敗必報錯
  - open -g -n --env CODENV_TEST_CODELAB_SEQ=... … --background -NSAppSleepDisabled YES，覆寫 CODENV_COMPACT_DIR 與 CODENV_POOL_USAGE_FILE，不送真鍵盤、不 activate 視窗、不搶焦點
  - 結束後確認正式 state.json 找不到本次隨機標記（含對照組，見 prod_state_guard.py；不比 mtime）
  - 只對命令列吻合本次 --state-dir 的 PID 送 SIGTERM／SIGKILL

場景：
  S1. 預設（全新 state-dir）：mode==1(below)、aiOnRight==true、labFrame.x < chatWebFrame.x、不重疊、inputFrame 在 chatWebFrame x 範圍內（完成標準 1、10 前半）
  S2. 預存 codeLabLayout=3(popup) 的 suite：mode 仍為 3（完成標準 10 後半）
  S3. 2′：序列 typetext=XYZ未存|layoutb|aipos=left|aipos=right|layoutb|undo：切換兩次前後 text 與 editorToken 相同；aipos=left 符合 8ad336e 公式；undo 後不含 XYZ未存
  S4. 7 & 3：分隔條雙向拖曳、clamp 在 0.25–0.75、寫進 prefs 且同 state-dir 重開後 codeShare 相同
  S5. 8：focusmove 在 AI 在右與 AI 在左兩種設定下以 firstResponderKind 斷言雙向切換
  S6. 9：pet=360 與右欄最窄（0.75）：inputFrame.w >= 0、不超出 ChatPane bounds、不與 labFrame 重疊
  S7. 11：mode=2(swap，含執行畫面顯示時 hasToolbar==true 且 runPanel 不蓋工具列) 不與聊天重疊；mode=4(noAI)，AI 在右：chatHidden、聊天網頁與輸入框寬高為 0、labFrame 佔滿 paneWidth
對照組：每個場景的所有斷言皆有壞樣本變異，改壞後必須被判 FAIL。0 個場景跑成功＝FAIL。
"""

from __future__ import annotations

import copy
import json
import math
import os
import pathlib
import shutil
import signal
import subprocess
import sys
import time
import uuid
from typing import Any, Callable

_SCRIPT_DIR = str(pathlib.Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
import prod_state_guard as psg  # noqa: E402

TEMP_ROOT = pathlib.Path("/private/tmp/codenv-test")
PROD_APP_PATH = pathlib.Path.home() / "Applications" / "codenv.app"
DEFAULT_SHARE = 0.55
MIN_SHARE = 0.25
MAX_SHARE = 0.75


class Recorder:
    def __init__(self) -> None:
        self.total = 0
        self.failed = 0

    def check(self, label: str, passed: bool, detail: str = "") -> bool:
        self.total += 1
        if not passed:
            self.failed += 1
        print(f"  {'PASS' if passed else 'FAIL'}：{label}" + (f"｜{detail}" if detail else ""), flush=True)
        return passed


# ---------- 幾何與判題純函式（對照組與實測共用） ----------

def swift_round(val: float) -> float:
    """對齊 Swift CGFloat.rounded()（toNearestOrAwayFromZero）。"""
    return float(math.floor(val + 0.5)) if val >= 0 else float(math.ceil(val - 0.5))


def rect_valid(r: Any) -> bool:
    return (
        isinstance(r, dict)
        and all(k in r and isinstance(r[k], (int, float)) and math.isfinite(float(r[k])) for k in ("x", "y", "w", "h"))
    )


def rects_overlap(a: Any, b: Any, eps: float = 0.5) -> bool:
    """兩矩形寬高皆 > eps 且交集寬高皆 > eps 才算重疊。"""
    if not (rect_valid(a) and rect_valid(b)):
        return False
    if float(a["w"]) <= eps or float(a["h"]) <= eps or float(b["w"]) <= eps or float(b["h"]) <= eps:
        return False
    return (
        float(a["x"]) < float(b["x"]) + float(b["w"]) - eps
        and float(b["x"]) < float(a["x"]) + float(a["w"]) - eps
        and float(a["y"]) < float(b["y"]) + float(b["h"]) - eps
        and float(b["y"]) < float(a["y"]) + float(a["h"]) - eps
    )


def _check_base_layout_fields(rep: Any) -> list[str]:
    if not isinstance(rep, dict) or not rep:
        return ["輸出不是合法 JSON 物件"]
    if rep.get("error"):
        return [f"掛鉤回報錯誤：{rep.get('error')}"]
    bad: list[str] = []
    for k in ("aiOnRight", "mode", "codeShare", "paneWidth", "petReserveW", "editorToken", "dirty", "hasToolbar", "isRunShown"):
        if k not in rep:
            bad.append(f"缺少欄位 {k}")
    for rk in ("labFrame", "chatWebFrame", "inputFrame", "dividerFrame", "runPanelFrame", "webFrame"):
        if not rect_valid(rep.get(rk)):
            bad.append(f"欄位 {rk} 不是合法矩形：{rep.get(rk)!r}")
    return bad


def judge_s1_default(rep: dict[str, Any]) -> list[str]:
    bad = _check_base_layout_fields(rep)
    if bad:
        return bad
    if rep["mode"] != 1:
        bad.append(f"預設 mode 應為 1(below)，實際 {rep['mode']!r}")
    if rep["aiOnRight"] is not True:
        bad.append(f"預設 aiOnRight 應為 True，實際 {rep['aiOnRight']!r}")
    if float(rep["paneWidth"]) <= 100:
        bad.append(f"paneWidth 異常：{rep['paneWidth']}")
    lab = rep["labFrame"]
    chat = rep["chatWebFrame"]
    inp = rep["inputFrame"]
    if float(lab["w"]) <= 0 or float(chat["w"]) <= 0 or float(inp["w"]) <= 0:
        bad.append(f"寬度應 > 0：lab={lab['w']}, chat={chat['w']}, input={inp['w']}")
    if not (float(lab["x"]) < float(chat["x"])):
        bad.append(f"AI 在右時應滿足 labFrame.x < chatWebFrame.x（lab.x={lab['x']}, chat.x={chat['x']}）")
    if rects_overlap(lab, chat):
        bad.append(f"labFrame 與 chatWebFrame 重疊：lab={lab}, chat={chat}")
    if rects_overlap(lab, inp):
        bad.append(f"labFrame 與 inputFrame 重疊：lab={lab}, input={inp}")
    if float(inp["x"]) < float(chat["x"]) - 1.0 or float(inp["x"]) + float(inp["w"]) > float(chat["x"]) + float(chat["w"]) + 1.0:
        bad.append(f"inputFrame 超出 chatWebFrame 的 x 範圍：input={inp}, chat={chat}")
    return bad


def judge_s2_preset_popup(rep: dict[str, Any]) -> list[str]:
    bad = _check_base_layout_fields(rep)
    if bad:
        return bad
    if rep["mode"] != 3:
        bad.append(f"預存 codeLabLayout=3(popup) 應維持 3，實際 {rep['mode']!r}")
    if rep["aiOnRight"] is not True:
        bad.append(f"未設 codeLabAIOnRight 時應為 True，實際 {rep['aiOnRight']!r}")
    return bad


def judge_s3_toggle_preserve_and_undo(steps: list[dict[str, Any]]) -> list[str]:
    if len(steps) != 6:
        return [f"步驟數應為 6，實際 {len(steps)}"]
    for idx, st in enumerate(steps):
        base_err = _check_base_layout_fields(st)
        if base_err:
            return [f"step[{idx}]：" + "；".join(base_err)]

    s_type, s_before, s_left, s_right, s_after, s_undo = steps
    bad: list[str] = []
    marker_text = "XYZ未存"

    tok0 = s_type.get("editorToken")
    if not isinstance(tok0, str) or not tok0:
        bad.append(f"editorToken 不可為空：{tok0!r}")
    for name, st in (("before", s_before), ("left", s_left), ("right", s_right), ("after", s_after), ("undo", s_undo)):
        if st.get("editorToken") != tok0:
            bad.append(f"{name} 的 editorToken 改變（{tok0!r} -> {st.get('editorToken')!r}，疑似重建編輯器）")

    text0 = s_type.get("text")
    text_after = s_after.get("text")
    text_undo = s_undo.get("text")
    if not isinstance(text0, str) or marker_text not in text0:
        bad.append(f"typetext 後編輯器文字未包含 {marker_text!r}：{text0!r}")
    if text_after != text0:
        bad.append(f"切換兩次後 text 改變：before={text0!r}, after={text_after!r}")
    if not isinstance(text_undo, str) or marker_text in text_undo:
        bad.append(f"undo 後仍殘留 {marker_text!r}：{text_undo!r}")

    # aipos=left：labFrame.x > chatWebFrame.x 且符合 8ad336e 公式
    if s_left["aiOnRight"] is not False:
        bad.append(f"aipos=left 後 aiOnRight 應為 False，實際 {s_left['aiOnRight']!r}")
    lab_l = s_left["labFrame"]
    chat_l = s_left["chatWebFrame"]
    inp_l = s_left["inputFrame"]
    div_l = s_left["dividerFrame"]
    w = float(s_left["paneWidth"])
    share = float(s_left["codeShare"])
    if not (float(lab_l["x"]) > float(chat_l["x"])):
        bad.append(f"aipos=left 時應滿足 labFrame.x > chatWebFrame.x（lab.x={lab_l['x']}, chat.x={chat_l['x']}）")
    split_x = swift_round(w * (1.0 - share))
    expected_chat_w = max(0.0, split_x - 3.0)
    expected_lab_x = split_x + 3.0
    expected_lab_w = max(0.0, w - split_x - 3.0)
    tol = 1.5
    if abs(float(chat_l["x"]) - 0.0) > tol:
        bad.append(f"aipos=left 公式 chatX 應為 0，實際 {chat_l['x']}")
    if abs(float(inp_l["x"]) - 0.0) > tol:
        bad.append(f"aipos=left 公式 inputX 應為 0，實際 {inp_l['x']}")
    if abs(float(chat_l["w"]) - expected_chat_w) > tol:
        bad.append(f"aipos=left 公式 chatW 應為 {expected_chat_w}（w={w}, share={share}），實際 {chat_l['w']}")
    if abs(float(inp_l["w"]) - expected_chat_w) > tol:
        bad.append(f"aipos=left 公式 inputW 應為 {expected_chat_w}，實際 {inp_l['w']}")
    if abs(float(div_l["x"]) - (split_x - 3.0)) > tol:
        bad.append(f"aipos=left 公式 dividerX 應為 {split_x - 3.0}，實際 {div_l['x']}")
    if abs(float(lab_l["x"]) - expected_lab_x) > tol:
        bad.append(f"aipos=left 公式 labX 應為 {expected_lab_x}，實際 {lab_l['x']}")
    if abs(float(lab_l["w"]) - expected_lab_w) > tol:
        bad.append(f"aipos=left 公式 labW 應為 {expected_lab_w}，實際 {lab_l['w']}")

    # aipos=right 回來
    if s_right["aiOnRight"] is not True or s_after["aiOnRight"] is not True:
        bad.append(f"切回右後 aiOnRight 應為 True（right={s_right['aiOnRight']}, after={s_after['aiOnRight']}）")
    if not (float(s_after["labFrame"]["x"]) < float(s_after["chatWebFrame"]["x"])):
        bad.append("切回右後未恢復 labFrame.x < chatWebFrame.x")
    return bad


def judge_s4_divider_and_persist(steps_a: list[dict[str, Any]], reopened: dict[str, Any]) -> list[str]:
    if len(steps_a) != 11:
        return [f"階段 4a 步驟數應為 11，實際 {len(steps_a)}"]
    for idx, st in enumerate(steps_a):
        err = _check_base_layout_fields(st)
        if err:
            return [f"4a[{idx}]：" + "；".join(err)]
    err_b = _check_base_layout_fields(reopened)
    if err_b:
        return ["4b：" + "；".join(err_b)]

    bad: list[str] = []
    # 全部步驟 codeShare 皆須在 [0.25, 0.75] 內
    for idx, st in enumerate(steps_a):
        sh = float(st["codeShare"])
        if sh < MIN_SHARE - 0.001 or sh > MAX_SHARE + 0.001:
            bad.append(f"4a[{idx}] codeShare={sh} 超出 [0.25, 0.75]")

    # AI 在右（index 0..3）：dragdiv=350, dragdiv=650, dragdiv=10, dragdiv=5000
    r_lo, r_hi, r_min, r_max = steps_a[0], steps_a[1], steps_a[2], steps_a[3]
    if r_lo["aiOnRight"] is not True or r_hi["aiOnRight"] is not True:
        bad.append("AI 在右階段 aiOnRight 應為 True")
    if not (float(r_hi["codeShare"]) > float(r_lo["codeShare"]) + 0.01):
        bad.append(f"AI 在右往右拖應使 codeShare 變大：{r_lo['codeShare']} -> {r_hi['codeShare']}")
    if not (float(r_hi["labFrame"]["w"]) > float(r_lo["labFrame"]["w"]) + 1.0):
        bad.append(f"AI 在右往右拖程式區應變寬：{r_lo['labFrame']['w']} -> {r_hi['labFrame']['w']}")
    if abs(float(r_min["codeShare"]) - MIN_SHARE) > 0.005:
        bad.append(f"AI 在右極左拖應 clamp 到 0.25，實際 {r_min['codeShare']}")
    if abs(float(r_max["codeShare"]) - MAX_SHARE) > 0.005:
        bad.append(f"AI 在右極右拖應 clamp 到 0.75，實際 {r_max['codeShare']}")

    # AI 在左（index 4..8）：aipos=left, dragdiv=350, dragdiv=650, dragdiv=10, dragdiv=5000
    l_pos, l_lo, l_hi, l_max, l_min = steps_a[4], steps_a[5], steps_a[6], steps_a[7], steps_a[8]
    if l_pos["aiOnRight"] is not False or l_lo["aiOnRight"] is not False or l_hi["aiOnRight"] is not False:
        bad.append("AI 在左階段 aiOnRight 應為 False")
    if not (float(l_hi["codeShare"]) < float(l_lo["codeShare"]) - 0.01):
        bad.append(f"AI 在左往右拖應使 codeShare 變小：{l_lo['codeShare']} -> {l_hi['codeShare']}")
    if not (float(l_hi["labFrame"]["w"]) < float(l_lo["labFrame"]["w"]) - 1.0):
        bad.append(f"AI 在左往右拖程式區應變窄：{l_lo['labFrame']['w']} -> {l_hi['labFrame']['w']}")
    if abs(float(l_max["codeShare"]) - MAX_SHARE) > 0.005:
        bad.append(f"AI 在左極左拖應 clamp 到 0.75，實際 {l_max['codeShare']}")
    if abs(float(l_min["codeShare"]) - MIN_SHARE) > 0.005:
        bad.append(f"AI 在左極右拖應 clamp 到 0.25，實際 {l_min['codeShare']}")

    # 最後停在 0.75（非預設 0.55），重開實例後應保持相同 codeShare
    final_share = float(steps_a[10]["codeShare"])
    reopened_share = float(reopened["codeShare"])
    if abs(final_share - MAX_SHARE) > 0.005:
        bad.append(f"收尾拖到最右應為 0.75，實際 {final_share}")
    if abs(reopened_share - final_share) > 0.005:
        bad.append(f"重開測試實例後 codeShare 未保留：拖後={final_share}，重開={reopened_share}")
    return bad


def judge_s5_focusmove(steps: list[dict[str, Any]]) -> list[str]:
    if len(steps) != 7:
        return [f"步驟數應為 7，實際 {len(steps)}"]
    for idx, st in enumerate(steps):
        err = _check_base_layout_fields(st)
        if err:
            return [f"step[{idx}]：" + "；".join(err)]

    bad: list[str] = []
    # 0: focus=chatInput (right) -> chatInput
    # 1: focusmove=h (right) -> editor
    # 2: focusmove=l (right) -> chatInput
    # 3: aipos=left
    # 4: focus=chatInput (left) -> chatInput
    # 5: focusmove=l (left) -> editor
    # 6: focusmove=h (left) -> chatInput
    if steps[0]["aiOnRight"] is not True:
        bad.append(f"step[0] aiOnRight 應為 True，實際 {steps[0]['aiOnRight']!r}")
    if steps[0].get("firstResponderKind") != "chatInput":
        bad.append(f"起點焦點應為 chatInput，實際 {steps[0].get('firstResponderKind')!r}")
    if steps[1].get("firstResponderKind") != "editor":
        bad.append(f"AI 在右按 h 應切到 editor，實際 {steps[1].get('firstResponderKind')!r}")
    if steps[2].get("firstResponderKind") != "chatInput":
        bad.append(f"AI 在右按 l 應切回 chatInput，實際 {steps[2].get('firstResponderKind')!r}")
    if steps[3]["aiOnRight"] is not False:
        bad.append(f"aipos=left 後 aiOnRight 應為 False，實際 {steps[3]['aiOnRight']!r}")
    if steps[4].get("firstResponderKind") != "chatInput":
        bad.append(f"AI 在左起點焦點應為 chatInput，實際 {steps[4].get('firstResponderKind')!r}")
    if steps[5].get("firstResponderKind") != "editor":
        bad.append(f"AI 在左按 l 應切到 editor，實際 {steps[5].get('firstResponderKind')!r}")
    if steps[6].get("firstResponderKind") != "chatInput":
        bad.append(f"AI 在左按 h 應切回 chatInput，實際 {steps[6].get('firstResponderKind')!r}")
    return bad


def judge_s6_pet_narrow(steps: list[dict[str, Any]]) -> list[str]:
    if len(steps) != 2:
        return [f"步驟數應為 2，實際 {len(steps)}"]
    for idx, st in enumerate(steps):
        err = _check_base_layout_fields(st)
        if err:
            return [f"step[{idx}]：" + "；".join(err)]

    s_drag, s_pet = steps
    bad: list[str] = []
    if s_drag["aiOnRight"] is not True or s_pet["aiOnRight"] is not True:
        bad.append("場景 6 應維持 AI 在右")
    if abs(float(s_drag["codeShare"]) - MAX_SHARE) > 0.005:
        bad.append(f"右欄拖到最窄後 codeShare 應為 0.75，實際 {s_drag['codeShare']}")
    if abs(float(s_pet["petReserveW"]) - 360.0) > 0.5:
        bad.append(f"pet=360 後 petReserveW 應為 360，實際 {s_pet['petReserveW']}")

    pane_w = float(s_pet["paneWidth"])
    lab = s_pet["labFrame"]
    chat = s_pet["chatWebFrame"]
    inp = s_pet["inputFrame"]
    if float(inp["w"]) < 0:
        bad.append(f"inputFrame.w 不可為負：{inp['w']}")
    if float(inp["x"]) < -0.5 or float(inp["x"]) + float(inp["w"]) > pane_w + 0.5:
        bad.append(f"inputFrame 超出 ChatPane bounds（paneWidth={pane_w}）：input={inp}")
    if rects_overlap(inp, lab):
        bad.append(f"inputFrame 與 labFrame 重疊：input={inp}, lab={lab}")
    expected_max_w = max(0.0, float(chat["w"]) - float(s_pet["petReserveW"]))
    if float(inp["w"]) > expected_max_w + 1.5:
        bad.append(f"inputFrame 未扣除 petReserveW（chat.w={chat['w']}, pet={s_pet['petReserveW']}，預期 <= {expected_max_w}，實際 {inp['w']}）")
    return bad


def judge_s7_swap_and_noai(steps: list[dict[str, Any]]) -> list[str]:
    if len(steps) != 6:
        return [f"步驟數應為 6，實際 {len(steps)}"]
    # index 0: mode=2, 1: runstart, 2: layoutb(swap running), 3: stop, 4: mode=4, 5: layoutb(noAI)
    for idx in (0, 2, 4, 5):
        err = _check_base_layout_fields(steps[idx])
        if err:
            return [f"step[{idx}]：" + "；".join(err)]

    s_swap_idle = steps[0]
    s_swap_run = steps[2]
    s_noai = steps[5]
    bad: list[str] = []

    # swap（靜止）
    if s_swap_idle["mode"] != 2 or s_swap_idle["aiOnRight"] is not True:
        bad.append(f"swap 靜止狀態異常：mode={s_swap_idle['mode']}, aiOnRight={s_swap_idle['aiOnRight']}")
    if s_swap_idle["hasToolbar"] is not True:
        bad.append("swap 靜止時 hasToolbar 應為 True")
    if rects_overlap(s_swap_idle["labFrame"], s_swap_idle["chatWebFrame"]):
        bad.append("swap 靜止時 labFrame 與 chatWebFrame 重疊")
    if rects_overlap(s_swap_idle["labFrame"], s_swap_idle["inputFrame"]):
        bad.append("swap 靜止時 labFrame 與 inputFrame 重疊")

    # swap（執行中：執行畫面不蓋工具列）
    if s_swap_run["mode"] != 2 or s_swap_run["aiOnRight"] is not True:
        bad.append(f"swap 執行狀態異常：mode={s_swap_run['mode']}, aiOnRight={s_swap_run['aiOnRight']}")
    if s_swap_run["isRunShown"] is not True:
        bad.append(f"swap 執行時 isRunShown 應為 True，實際 {s_swap_run['isRunShown']!r}")
    if s_swap_run["hasToolbar"] is not True:
        bad.append("swap 執行時 hasToolbar 應為 True（執行畫面不可蓋住工具列）")
    run_fr = s_swap_run["runPanelFrame"]
    if float(run_fr["w"]) <= 0 or float(run_fr["h"]) <= 0:
        bad.append(f"swap 執行時 runPanelFrame 寬高應 > 0：{run_fr}")
    tb_fr = s_swap_run.get("toolbarFrame")
    if rect_valid(tb_fr) and rects_overlap(run_fr, tb_fr):
        bad.append(f"swap 執行時 runPanelFrame 蓋住 toolbarFrame：run={run_fr}, toolbar={tb_fr}")
    if rects_overlap(s_swap_run["labFrame"], s_swap_run["chatWebFrame"]):
        bad.append("swap 執行時 labFrame 與 chatWebFrame 重疊")
    if rects_overlap(s_swap_run["labFrame"], s_swap_run["inputFrame"]):
        bad.append("swap 執行時 labFrame 與 inputFrame 重疊")

    # noAI（聊天網頁與輸入框隱藏、程式碼區佔滿整格）
    if s_noai["mode"] != 4 or s_noai["aiOnRight"] is not True:
        bad.append(f"noAI 狀態異常：mode={s_noai['mode']}, aiOnRight={s_noai['aiOnRight']}")
    if s_noai["hasToolbar"] is not True:
        bad.append("noAI 時 hasToolbar 應為 True")
    if s_noai.get("chatHidden") is not True:
        bad.append(f"noAI 時 chatHidden 應為 True，實際 {s_noai.get('chatHidden')!r}")
    chat_noai = s_noai["chatWebFrame"]
    inp_noai = s_noai["inputFrame"]
    lab_noai = s_noai["labFrame"]
    if float(chat_noai["w"]) != 0.0 or float(chat_noai["h"]) != 0.0:
        bad.append(f"noAI 時 chatWebFrame 應隱藏（寬高皆為 0），實際 {chat_noai}")
    if float(inp_noai["w"]) != 0.0 or float(inp_noai["h"]) != 0.0:
        bad.append(f"noAI 時 inputFrame 應隱藏（寬高皆為 0），實際 {inp_noai}")
    if float(lab_noai["x"]) != 0.0:
        bad.append(f"noAI 時 labFrame.x 應為 0，實際 {lab_noai['x']}")
    if abs(float(lab_noai["w"]) - float(s_noai["paneWidth"])) > 1.5:
        bad.append(f"noAI 時 labFrame.w 應佔滿 paneWidth：lab.w={lab_noai['w']}, paneWidth={s_noai['paneWidth']}")
    return bad


# ---------- 啟動／程序管理（沿用 C519 骨架） ----------

def find_pids(state_dir: str) -> list[int]:
    out = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True, check=False).stdout
    pids = []
    for line in out.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit() and state_dir in parts[1] and "Workbench" in parts[1]:
            pids.append(int(parts[0]))
    return pids


def stop_all(state_dir: str) -> None:
    for pid in find_pids(state_dir):
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + 6.0
    while time.monotonic() < deadline and find_pids(state_dir):
        time.sleep(0.2)
    for pid in find_pids(state_dir):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def write_state(state_dir: pathlib.Path, proj_dir: pathlib.Path, title: str = "版面B測試") -> None:
    gid, pid, cid = (str(uuid.uuid4()).upper() for _ in range(3))
    state = {
        "projects": [{"id": pid, "name": proj_dir.name, "path": str(proj_dir), "expanded": True, "groupID": gid}],
        "groups": [{"id": gid, "name": "程式碼學習專區", "expanded": True, "archiveOpen": False}],
        "conversations": [
            {
                "id": cid,
                "projectID": pid,
                "groupID": gid,
                "title": title,
                "claudeSession": cid,
                "createdAt": 1000,
                "lastOpened": 1000,
                "renamed": True,
            }
        ],
        "selected": cid,
    }
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")


def launch(
    app: pathlib.Path,
    state_dir: pathlib.Path,
    extra: list[str],
    *,
    seq: str | None = None,
) -> tuple[bool, str]:
    compact_dir = state_dir / "compact-state"
    compact_dir.mkdir(parents=True, exist_ok=True)
    pool_file = state_dir / "pool-usage.json"
    env = os.environ.copy()
    env["CODENV_COMPACT_DIR"] = str(compact_dir)
    env["CODENV_POOL_USAGE_FILE"] = str(pool_file)
    cmd = [
        "/usr/bin/open", "-g", "-n",
        "--env", f"CODENV_COMPACT_DIR={compact_dir}",
        "--env", f"CODENV_POOL_USAGE_FILE={pool_file}",
    ]
    if seq is not None:
        env["CODENV_TEST_CODELAB_SEQ"] = seq
        cmd += ["--env", f"CODENV_TEST_CODELAB_SEQ={seq}"]
    cmd += [
        str(app),
        "--args",
        "--state-dir", str(state_dir),
        "--background",
        "-NSAppSleepDisabled", "YES",
        *extra,
    ]
    p = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    return (p.returncode == 0), p.stderr.strip()


def wait_files(files: list[pathlib.Path], timeout: float) -> list[str]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if all(f.exists() and f.stat().st_size > 0 for f in files):
            time.sleep(0.3)
            return []
        time.sleep(0.25)
    return [f.name for f in files if not (f.exists() and f.stat().st_size > 0)]


def defaults_write(suite: str, key: str, typ: str, val: str) -> None:
    p = subprocess.run(
        ["/usr/bin/defaults", "write", suite, key, typ, val],
        check=False,
        capture_output=True,
        text=True,
    )
    if p.returncode != 0:
        err = (p.stderr or p.stdout or "").strip()
        raise RuntimeError(f"defaults write 失敗（suite={suite}, key={key}, rc={p.returncode}）：{err}")


def parse_ndjson_file(path: pathlib.Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    raw = path.read_text(encoding="utf-8")
    out: list[dict[str, Any]] = []
    for line in raw.splitlines():
        s = line.strip()
        if not s:
            continue
        try:
            obj = json.loads(s)
            out.append(obj if isinstance(obj, dict) else {"error": f"非物件行：{s[:80]}"})
        except json.JSONDecodeError as exc:
            out.append({"error": f"JSON 解析失敗：{exc}"})
    return out


# ---------- 對照組（好樣本 + 每個斷言皆有變異測試） ----------

def make_sample(
    *,
    ai_on_right: bool = True,
    mode: int = 1,
    share: float = 0.55,
    pane_w: float = 1000.0,
    pane_h: float = 700.0,
    pet_w: float = 0.0,
    token: str = "tok-good",
    text: str = "int main(){return 0;}\n",
    is_run_shown: bool = False,
    has_toolbar: bool = True,
    first_responder: str | None = None,
) -> dict[str, Any]:
    if mode == 4:
        lab = {"x": 0.0, "y": 0.0, "w": pane_w, "h": pane_h}
        div = {"x": 0.0, "y": 0.0, "w": 0.0, "h": 0.0}
        chat = {"x": 0.0, "y": 0.0, "w": 0.0, "h": 0.0}
        inp = {"x": 0.0, "y": 0.0, "w": 0.0, "h": 0.0}
        chat_hidden = True
    elif ai_on_right:
        split_x = swift_round(pane_w * share)
        code_w = max(0.0, split_x - 3.0)
        chat_x = split_x + 3.0
        chat_w = max(0.0, pane_w - chat_x)
        inp_w = max(0.0, chat_w - pet_w)
        lab = {"x": 0.0, "y": 0.0, "w": code_w, "h": pane_h}
        div = {"x": split_x - 3.0, "y": 0.0, "w": 6.0, "h": pane_h}
        chat = {"x": chat_x, "y": 80.0, "w": chat_w, "h": pane_h - 80.0}
        inp = {"x": chat_x, "y": 0.0, "w": inp_w, "h": 80.0}
        chat_hidden = False
    else:
        split_x = swift_round(pane_w * (1.0 - share))
        chat_w = max(0.0, split_x - 3.0)
        lab_x = split_x + 3.0
        lab_w = max(0.0, pane_w - lab_x)
        lab = {"x": lab_x, "y": 0.0, "w": lab_w, "h": pane_h}
        div = {"x": split_x - 3.0, "y": 0.0, "w": 6.0, "h": pane_h}
        chat = {"x": 0.0, "y": 80.0, "w": chat_w, "h": pane_h - 80.0}
        inp = {"x": 0.0, "y": 0.0, "w": chat_w, "h": 80.0}
        chat_hidden = False

    tb = {"x": lab["x"], "y": pane_h - 34.0, "w": lab["w"], "h": 34.0}
    run_fr = (
        {"x": lab["x"], "y": 0.0, "w": lab["w"], "h": pane_h - 56.0}
        if is_run_shown
        else ({"x": lab["x"], "y": 0.0, "w": lab["w"], "h": 240.0} if mode in (1, 4) else {"x": 0.0, "y": 0.0, "w": 0.0, "h": 0.0})
    )
    web_fr = {"x": lab["x"], "y": 245.0, "w": lab["w"], "h": 399.0}
    obj: dict[str, Any] = {
        "aiOnRight": ai_on_right,
        "mode": mode,
        "codeShare": share,
        "paneWidth": pane_w,
        "labFrame": lab,
        "chatWebFrame": chat,
        "inputFrame": inp,
        "dividerFrame": div,
        "petReserveW": pet_w,
        "editorToken": token,
        "file": "/tmp/proj/a.cpp",
        "dirty": False,
        "hasToolbar": has_toolbar,
        "runPanelFrame": run_fr,
        "webFrame": web_fr,
        "isRunShown": is_run_shown,
        "toolbarFrame": tb,
        "chatHidden": chat_hidden,
        "text": text,
    }
    if first_responder is not None:
        obj["firstResponderKind"] = first_responder
    return obj


def control_group(rec: Recorder) -> None:
    good_s1 = make_sample(ai_on_right=True, mode=1, share=0.55)
    good_s2 = make_sample(ai_on_right=True, mode=3, share=0.55)
    good_s3 = [
        make_sample(ai_on_right=True, text="int main(){}\nXYZ未存", token="tok-A"),
        make_sample(ai_on_right=True, text="int main(){}\nXYZ未存", token="tok-A"),
        make_sample(ai_on_right=False, text="int main(){}\nXYZ未存", token="tok-A"),
        make_sample(ai_on_right=True, text="int main(){}\nXYZ未存", token="tok-A"),
        make_sample(ai_on_right=True, text="int main(){}\nXYZ未存", token="tok-A"),
        make_sample(ai_on_right=True, text="int main(){}\n", token="tok-A"),
    ]
    good_s4a = [
        make_sample(ai_on_right=True, share=0.35),
        make_sample(ai_on_right=True, share=0.65),
        make_sample(ai_on_right=True, share=0.25),
        make_sample(ai_on_right=True, share=0.75),
        make_sample(ai_on_right=False, share=0.75),
        make_sample(ai_on_right=False, share=0.65),
        make_sample(ai_on_right=False, share=0.35),
        make_sample(ai_on_right=False, share=0.75),
        make_sample(ai_on_right=False, share=0.25),
        make_sample(ai_on_right=True, share=0.25),
        make_sample(ai_on_right=True, share=0.75),
    ]
    good_s4b = make_sample(ai_on_right=True, share=0.75)
    good_s5 = [
        make_sample(ai_on_right=True, first_responder="chatInput"),
        make_sample(ai_on_right=True, first_responder="editor"),
        make_sample(ai_on_right=True, first_responder="chatInput"),
        make_sample(ai_on_right=False),
        make_sample(ai_on_right=False, first_responder="chatInput"),
        make_sample(ai_on_right=False, first_responder="editor"),
        make_sample(ai_on_right=False, first_responder="chatInput"),
    ]
    good_s6 = [
        make_sample(ai_on_right=True, share=0.75, pet_w=0.0),
        make_sample(ai_on_right=True, share=0.75, pet_w=360.0),
    ]
    good_s7 = [
        make_sample(ai_on_right=True, mode=2, is_run_shown=False),
        {"action": "runstart", "output": "running=true showingRun=true"},
        make_sample(ai_on_right=True, mode=2, is_run_shown=True, has_toolbar=True),
        {"action": "stop", "output": "已按停止 running=false"},
        make_sample(ai_on_right=True, mode=4),
        make_sample(ai_on_right=True, mode=4),
    ]

    good_all_ok = (
        not judge_s1_default(good_s1)
        and not judge_s2_preset_popup(good_s2)
        and not judge_s3_toggle_preserve_and_undo(good_s3)
        and not judge_s4_divider_and_persist(good_s4a, good_s4b)
        and not judge_s5_focusmove(good_s5)
        and not judge_s6_pet_narrow(good_s6)
        and not judge_s7_swap_and_noai(good_s7)
    )
    rec.check("[對照組] 7 個場景的好樣本全部判過", good_all_ok)

    def mut(base: Any, fn: Callable[[Any], None], judge: Callable[..., list[str]], *extra: Any) -> bool:
        copied = copy.deepcopy(base)
        fn(copied)
        return bool(judge(copied, *extra))

    def mut_s4b(fn: Callable[[Any], None]) -> bool:
        copied_b = copy.deepcopy(good_s4b)
        fn(copied_b)
        return bool(judge_s4_divider_and_persist(good_s4a, copied_b))

    mutations: dict[str, bool] = {
        # S1
        "S1: 預設 mode 不是 below(1)": mut(good_s1, lambda r: r.update(mode=3), judge_s1_default),
        "S1: 預設 aiOnRight=False": mut(good_s1, lambda r: r.update(aiOnRight=False), judge_s1_default),
        "S1: labFrame 在 chat 右邊": mut(good_s1, lambda r: r["labFrame"].update(x=700), judge_s1_default),
        "S1: labFrame 與 chatWebFrame 重疊": mut(good_s1, lambda r: r["labFrame"].update(w=600), judge_s1_default),
        "S1: inputFrame 跑到 chatWebFrame 外": mut(good_s1, lambda r: r["inputFrame"].update(x=10), judge_s1_default),
        # S2
        "S2: 預存 popup(3) 被蓋成 below(1)": mut(good_s2, lambda r: r.update(mode=1), judge_s2_preset_popup),
        # S3
        "S3: 切換後 editorToken 改變（重建編輯器）": mut(good_s3, lambda s: s[4].update(editorToken="tok-rebuilt"), judge_s3_toggle_preserve_and_undo),
        "S3: 切換兩次後未存文字遺失": mut(good_s3, lambda s: s[4].update(text="int main(){}\n"), judge_s3_toggle_preserve_and_undo),
        "S3: undo 後仍殘留 XYZ未存": mut(good_s3, lambda s: s[5].update(text="int main(){}\nXYZ未存"), judge_s3_toggle_preserve_and_undo),
        "S3: aipos=left 時 labFrame 仍在左邊": mut(good_s3, lambda s: s[2]["labFrame"].update(x=0), judge_s3_toggle_preserve_and_undo),
        "S3: aipos=left 公式 chatX 不為 0": mut(good_s3, lambda s: s[2]["chatWebFrame"].update(x=20), judge_s3_toggle_preserve_and_undo),
        "S3: aipos=left 公式 chatW 錯誤": mut(good_s3, lambda s: s[2]["chatWebFrame"].update(w=300), judge_s3_toggle_preserve_and_undo),
        # S4
        "S4: AI 在右往右拖 share 反而變小": mut(good_s4a, lambda s: (s[0].update(codeShare=0.65), s[1].update(codeShare=0.35)), judge_s4_divider_and_persist, good_s4b),
        "S4: AI 在左往右拖 share 反而變大": mut(good_s4a, lambda s: (s[5].update(codeShare=0.35), s[6].update(codeShare=0.65)), judge_s4_divider_and_persist, good_s4b),
        "S4: clamp 超過 0.75 上限": mut(good_s4a, lambda s: s[3].update(codeShare=0.90), judge_s4_divider_and_persist, good_s4b),
        "S4: clamp 低於 0.25 下限": mut(good_s4a, lambda s: s[2].update(codeShare=0.10), judge_s4_divider_and_persist, good_s4b),
        "S4: 重開實例後 codeShare 退回 0.55": mut_s4b(lambda r: r.update(codeShare=0.55)),
        # S5
        "S5: AI 在右按 h 沒進 editor": mut(good_s5, lambda s: s[1].update(firstResponderKind="chatInput"), judge_s5_focusmove),
        "S5: AI 在右按 l 沒回 chatInput": mut(good_s5, lambda s: s[2].update(firstResponderKind="editor"), judge_s5_focusmove),
        "S5: AI 在左按 l 沒進 editor": mut(good_s5, lambda s: s[5].update(firstResponderKind="chatInput"), judge_s5_focusmove),
        "S5: AI 在左按 h 沒回 chatInput": mut(good_s5, lambda s: s[6].update(firstResponderKind="editor"), judge_s5_focusmove),
        # S6
        "S6: inputFrame.w 為負值": mut(good_s6, lambda s: s[1]["inputFrame"].update(w=-40), judge_s6_pet_narrow),
        "S6: inputFrame 超出 paneWidth": mut(good_s6, lambda s: s[1]["inputFrame"].update(x=900, w=200), judge_s6_pet_narrow),
        "S6: inputFrame 與 labFrame 重疊": mut(good_s6, lambda s: s[1]["inputFrame"].update(x=500, w=100), judge_s6_pet_narrow),
        "S6: inputFrame 沒扣除 petReserveW": mut(good_s6, lambda s: s[1]["inputFrame"].update(w=247), judge_s6_pet_narrow),
        # S7
        "S7: swap 時 hasToolbar=False": mut(good_s7, lambda s: s[2].update(hasToolbar=False), judge_s7_swap_and_noai),
        "S7: swap 時執行畫面未顯示": mut(good_s7, lambda s: s[2].update(isRunShown=False), judge_s7_swap_and_noai),
        "S7: swap 時 runPanel 蓋住工具列": mut(good_s7, lambda s: s[2]["runPanelFrame"].update(h=700), judge_s7_swap_and_noai),
        "S7: swap 時 labFrame 與 chatWebFrame 重疊": mut(good_s7, lambda s: s[2]["labFrame"].update(w=620), judge_s7_swap_and_noai),
        "S7: noAI 時 mode 不是 4": mut(good_s7, lambda s: s[5].update(mode=1), judge_s7_swap_and_noai),
        "S7: noAI 但 chatHidden=False": mut(good_s7, lambda s: s[5].update(chatHidden=False), judge_s7_swap_and_noai),
        "S7: noAI 但 chatWebFrame 有寬度": mut(good_s7, lambda s: s[5]["chatWebFrame"].update(w=200), judge_s7_swap_and_noai),
        "S7: noAI 但 inputFrame 有寬度": mut(good_s7, lambda s: s[5]["inputFrame"].update(w=200), judge_s7_swap_and_noai),
        "S7: noAI 但 labFrame.x 不為 0": mut(good_s7, lambda s: s[5]["labFrame"].update(x=10), judge_s7_swap_and_noai),
        "S7: noAI 但 labFrame.w 小於 paneWidth": mut(good_s7, lambda s: s[5]["labFrame"].update(w=600), judge_s7_swap_and_noai),
    }
    leaks = [k for k, caught in mutations.items() if not caught]
    rec.check(f"[對照組] {len(mutations)} 種壞樣本變異全被判 FAIL", not leaks, f"漏網={leaks}")


# ---------- 主程式 ----------

def run_seq_instance(
    app: pathlib.Path,
    sd: pathlib.Path,
    out_file: pathlib.Path,
    seq: str,
    *,
    delay_sec: float = 5.5,
    timeout: float = 45.0,
) -> tuple[bool, list[dict[str, Any]], str]:
    ok, err = launch(app, sd, ["--codelab", f"{delay_sec:.1f}:seq:{out_file}"], seq=seq)
    if not ok:
        return False, [], f"啟動失敗：{err}"
    missing = wait_files([out_file], timeout)
    stop_all(str(sd))
    if missing:
        return False, [], f"逾時未產生輸出檔：{missing}"
    rows = parse_ndjson_file(out_file)
    if not rows:
        return False, [], "輸出檔為空或無法解析"
    return True, rows, ""


def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] != "C520":
        print("用法：codelab-layoutb-probe.py C520 <worktree 根目錄>", flush=True)
        return 2
    exam_app_raw = os.environ.get("EXAM_APP", "").strip()
    if not exam_app_raw:
        print("失敗：必須提供 EXAM_APP（測試版 codenv.app）", flush=True)
        return 1
    app = pathlib.Path(exam_app_raw).resolve()
    if app == PROD_APP_PATH.resolve() or not app.exists():
        print(f"失敗：EXAM_APP 不可為正式版或不存在：{app}", flush=True)
        return 1

    rec = Recorder()
    marker = psg.new_marker()
    base = TEMP_ROOT / f"codelab-layoutb-{marker}"
    base.mkdir(parents=True, exist_ok=True)
    control_group(rec)

    state_dirs: list[pathlib.Path] = []
    suites: list[str] = []
    all_dump: dict[str, Any] = {}
    scenarios_ran = 0

    def prep_env(tag: str, code_file: tuple[str, str] = ("a.cpp", "int main(){return 0;}\n")) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, str]:
        sd = base / f"state-{tag}"
        proj = base / f"proj-{tag}"
        out = base / f"out-{tag}"
        for d in (sd, proj, out):
            d.mkdir(parents=True, exist_ok=True)
        (proj / code_file[0]).write_text(code_file[1], encoding="utf-8")
        write_state(sd, proj, title=f"版面B-{tag}")
        state_dirs.append(sd)
        suite = psg.compute_test_suite_name(app, sd)
        suites.append(suite)
        return sd, proj, out, suite

    try:
        # 場景 1：預設（全新 state-dir）
        sd, _, out, _ = prep_env("s1")
        ok, rows, err = run_seq_instance(app, sd, out / "s1.ndjson", "layoutb")
        all_dump["s1"] = rows
        if ok and len(rows) == 1:
            scenarios_ran += 1
            bad = judge_s1_default(rows[0])
            rec.check("[S1] 全新 state-dir 預設 below＋AI 在右＋不重疊＋輸入框在右欄", not bad, "；".join(bad))
        else:
            rec.check("[S1] 全新 state-dir 預設 below＋AI 在右（執行失敗）", False, err or f"行數={len(rows)}")

        # 場景 2：預存 codeLabLayout=3(popup) 的 suite
        sd, _, out, suite = prep_env("s2")
        prefs_ok = True
        try:
            defaults_write(suite, "codeLabLayout", "-int", "3")
        except RuntimeError as exc:
            rec.check("[S2] defaults write 寫入預存 codeLabLayout=3", False, str(exc))
            prefs_ok = False
        if prefs_ok:
            ok, rows, err = run_seq_instance(app, sd, out / "s2.ndjson", "layoutb")
            all_dump["s2"] = rows
            if ok and len(rows) == 1:
                scenarios_ran += 1
                bad = judge_s2_preset_popup(rows[0])
                rec.check("[S2] 預存 codeLabLayout=3(popup) 開啟仍維持 mode==3", not bad, "；".join(bad))
            else:
                rec.check("[S2] 預存 codeLabLayout=3(popup)（執行失敗）", False, err or f"行數={len(rows)}")

        # 場景 3：2′（未存文字、token 不變、aipos=left 符合 8ad336e 公式、undo 還原）
        sd, _, out, _ = prep_env("s3")
        seq3 = "typetext=XYZ未存|layoutb|aipos=left|aipos=right|layoutb|undo"
        ok, rows, err = run_seq_instance(app, sd, out / "s3.ndjson", seq3, timeout=60.0)
        all_dump["s3"] = rows
        if ok and len(rows) == 6:
            scenarios_ran += 1
            bad = judge_s3_toggle_preserve_and_undo(rows)
            rec.check("[S3] 2′ 切換兩次保留未存字與 editorToken、aipos=left 符合 8ad336e 公式、undo 還原", not bad, "；".join(bad))
        else:
            rec.check("[S3] 2′ 切換保留未存字與 undo（執行失敗）", False, err or f"行數={len(rows)}，期望 6")

        # 場景 4：7 & 3（分隔條雙向拖曳、clamp 0.25–0.75、重開同一 state-dir 保留）
        sd, _, out, _ = prep_env("s4")
        seq4a = "dragdiv=350|dragdiv=650|dragdiv=10|dragdiv=5000|aipos=left|dragdiv=350|dragdiv=650|dragdiv=10|dragdiv=5000|aipos=right|dragdiv=5000"
        ok_a, rows_a, err_a = run_seq_instance(app, sd, out / "s4a.ndjson", seq4a, timeout=65.0)
        ok_b, rows_b, err_b = (False, [], "跳過重開（4a 未完成）")
        if ok_a and len(rows_a) == 11:
            ok_b, rows_b, err_b = run_seq_instance(app, sd, out / "s4b.ndjson", "layoutb", timeout=45.0)
        all_dump["s4a"] = rows_a
        all_dump["s4b"] = rows_b
        if ok_a and len(rows_a) == 11 and ok_b and len(rows_b) == 1:
            scenarios_ran += 1
            bad = judge_s4_divider_and_persist(rows_a, rows_b[0])
            rec.check("[S4] 分隔條雙向拖曳方向、clamp 0.25–0.75 與重開實例保留 codeShare", not bad, "；".join(bad))
        else:
            rec.check("[S4] 分隔條拖曳與持久化（執行失敗）", False, f"4a=({err_a or len(rows_a)}) 4b=({err_b or len(rows_b)})")

        # 場景 5：8（focusmove 在 AI 在右／左兩種設定下雙向切換）
        sd, _, out, _ = prep_env("s5")
        seq5 = "focus=chatInput|focusmove=h|focusmove=l|aipos=left|focus=chatInput|focusmove=l|focusmove=h"
        ok, rows, err = run_seq_instance(app, sd, out / "s5.ndjson", seq5, timeout=60.0)
        all_dump["s5"] = rows
        if ok and len(rows) == 7:
            scenarios_ran += 1
            bad = judge_s5_focusmove(rows)
            rec.check("[S5] focusmove 在 AI 在右／左皆以 firstResponderKind 正確切換編輯器↔聊天輸入框", not bad, "；".join(bad))
        else:
            rec.check("[S5] focusmove 雙設定切換（執行失敗）", False, err or f"行數={len(rows)}，期望 7")

        # 場景 6：9（pet=360＋右欄最窄 0.75）
        sd, _, out, _ = prep_env("s6")
        seq6 = "dragdiv=5000|pet=360"
        ok, rows, err = run_seq_instance(app, sd, out / "s6.ndjson", seq6, timeout=50.0)
        all_dump["s6"] = rows
        if ok and len(rows) == 2:
            scenarios_ran += 1
            bad = judge_s6_pet_narrow(rows)
            rec.check("[S6] pet=360＋右欄最窄(0.75)：inputFrame.w >= 0、不超界、不與 labFrame 重疊", not bad, "；".join(bad))
        else:
            rec.check("[S6] pet=360 窄右欄保護（執行失敗）", False, err or f"行數={len(rows)}，期望 2")

        # 場景 7：11（mode=2 swap 含執行畫面不蓋工具列 + mode=4 noAI，AI 在右）
        sd, _, out, _ = prep_env("s7", code_file=("a.py", "import time\ntime.sleep(15)\n"))
        seq7 = "mode=2|runstart|layoutb|stop|mode=4|layoutb"
        ok, rows, err = run_seq_instance(app, sd, out / "s7.ndjson", seq7, timeout=65.0)
        all_dump["s7"] = rows
        if ok and len(rows) == 6:
            scenarios_ran += 1
            bad = judge_s7_swap_and_noai(rows)
            rec.check("[S7] mode=2(swap 執行中 hasToolbar==true 且不蓋工具列) 與 mode=4(noAI) 聊天隱藏且佔滿", not bad, "；".join(bad))
        else:
            rec.check("[S7] swap 與 noAI 版面驗證（執行失敗）", False, err or f"行數={len(rows)}，期望 6")

        rec.check("[總覽] 實際跑出結果的場景數 == 7（0 個場景跑成功＝FAIL）", scenarios_ran == 7 and scenarios_ran > 0, f"scenarios_ran={scenarios_ran}/7")
        (base / "reports.json").write_text(json.dumps(all_dump, ensure_ascii=False, indent=2), encoding="utf-8")
        psg.check_prod_state_untouched(rec.check, marker, state_dirs, label="C520")
    finally:
        for sd in state_dirs:
            stop_all(str(sd))
        for s in suites:
            try:
                psg.delete_suite_plist(s)
            except Exception:
                pass
        if os.environ.get("CODELAB_LAYOUTB_KEEP") != "1":
            shutil.rmtree(base, ignore_errors=True)
        else:
            print(f"保留暫存：{base}", flush=True)

    print(f"  總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 0 if rec.failed == 0 and rec.total > 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
