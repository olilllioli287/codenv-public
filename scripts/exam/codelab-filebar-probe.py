#!/usr/bin/env python3
"""C522 原生考卷探針：CodeLab 版面 B ②a 檔案欄（清單一致性、快速換檔不丟字＋真實 F10 執行、四種反白還原路徑、對照同檔自動關、收合／寬度持久化與動態窄收合、修洞與 2000 上限、4 Mode×展開收合×1.0/1.55 不重疊、⌃A moveFocus 檔案欄站點）。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/codelab-filebar-probe.py C522 <worktree 根目錄>

隔離（沿用 C520 骨架）：
  - 專屬 /private/tmp/codenv-test/codelab-filebar-<MARKER> 暫存 --state-dir 與暫存練習資料夾；不碰正式資料、不啟動正式 ~/Applications/codenv.app
  - 偏好只寫進「測試專用 suite」（com.local.aiworkbench.test.<hash>），收尾刪掉；不碰正式偏好
  - open -g -n --env CODENV_TEST_CODELAB_SEQ=... … --background -NSAppSleepDisabled YES，覆寫 CODENV_COMPACT_DIR 與 CODENV_POOL_USAGE_FILE，不 activate 視窗、不搶焦點
  - 結束後確認正式 state.json 找不到本次隨機標記（見 prod_state_guard.py）
  - 只對命令列吻合本次 --state-dir 的 PID 送 SIGTERM／SIGKILL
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
import unicodedata
import uuid
from typing import Any, Callable

_SCRIPT_DIR = str(pathlib.Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
import prod_state_guard as psg  # noqa: E402

TEMP_ROOT = pathlib.Path("/private/tmp/codenv-test")
PROD_APP_PATH = pathlib.Path.home() / "Applications" / "codenv.app"
SARASA = "Sarasa-Term-TC-Regular"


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


# ---------- 純判題函式（對照組與實測共用） ----------

def rect_valid(r: Any) -> bool:
    return (
        isinstance(r, dict)
        and all(k in r and isinstance(r[k], (int, float)) and math.isfinite(float(r[k])) for k in ("x", "y", "w", "h"))
    )


def rects_overlap(a: Any, b: Any, eps: float = 0.5) -> bool:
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


def clean_raw_popup_items(raw: Any) -> list[str]:
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    for item in raw:
        if not isinstance(item, str):
            continue
        if item in ("---", "新檔案…", "（還沒有程式檔，點此開新檔案）", ""):
            continue
        cleaned = item[2:] if item.startswith("● ") else item
        out.append(unicodedata.normalize("NFC", cleaned))
    return out


def _check_base_fb(rep: Any) -> list[str]:
    if not isinstance(rep, dict) or not rep:
        return ["輸出不是合法 JSON 物件"]
    if rep.get("error"):
        return [f"掛鉤回報錯誤：{rep.get('error')}"]
    bad: list[str] = []
    for k in (
        "renderedFiles", "rawPopupItems", "popupFiles", "selectedRow",
        "userCollapsed", "autoCollapsed", "effectiveCollapsed", "fileBarWidth",
        "hasFileBarOverlap", "defaultsCollapsedExists", "defaultsWidthExists",
    ):
        if k not in rep:
            bad.append(f"缺少欄位 {k}")
    for rk in ("fileBarFrame", "splitFrame", "barFrame", "statusFrame"):
        if not rect_valid(rep.get(rk)):
            bad.append(f"欄位 {rk} 不是合法矩形：{rep.get(rk)!r}")
    return bad


def judge_s1_list_group_and_defaults(steps: list[dict[str, Any]], expected_files: set[str], files_unchanged: bool) -> list[str]:
    if len(steps) != 4:
        return [f"S1 步驟數應為 4，實際 {len(steps)}"]
    for idx, st in enumerate(steps):
        err = _check_base_fb(st)
        if err:
            return [f"S1[{idx}]：" + "；".join(err)]
    s0, s1_col, s2_ref, s3_after = steps
    bad: list[str] = []

    # Q2：全新 state＋寬度夠＝展開，且 appDefaults 無新增鍵
    if s0["effectiveCollapsed"] is not False or s0["userCollapsed"] is not False or s0["autoCollapsed"] is not False:
        bad.append(f"全新 state＋寬度夠應為展開：eff={s0['effectiveCollapsed']}, user={s0['userCollapsed']}, auto={s0['autoCollapsed']}")
    if s0["defaultsCollapsedExists"] is not False or s0["defaultsWidthExists"] is not False:
        bad.append(f"全新 state 不應寫入 appDefaults：col={s0['defaultsCollapsedExists']}, width={s0['defaultsWidthExists']}")

    # A1′：實際渲染列集合 == filePopup 清理後集合 == 預期有效檔案集合
    rendered_set = set(s0["renderedFiles"])
    popup_set = set(clean_raw_popup_items(s0["rawPopupItems"]))
    if rendered_set != popup_set:
        bad.append(f"renderedFiles 與 filePopup 清理後集合不一致：rendered={sorted(rendered_set)}, popup={sorted(popup_set)}")
    if rendered_set != expected_files:
        bad.append(f"renderedFiles 與預期集合不符：actual={sorted(rendered_set)}, expected={sorted(expected_files)}")
    for forbidden in ("demo.cpp", "escape.cpp", "escape_dir/secret.cpp", "empty_dir"):
        if forbidden in rendered_set:
            bad.append(f"不該出現的項目出現在 renderedFiles：{forbidden}")

    # 分組與排序：根目錄檔在最上，子資料夾依名稱（sub_a 在 sub_b 之前）
    rows = s0.get("renderedRows") or []
    first_folder_idx = next((i for i, r in enumerate(rows) if r.get("kind") == "folder"), len(rows))
    for i, r in enumerate(rows):
        if r.get("kind") == "file" and r.get("folder") is None and i > first_folder_idx:
            bad.append(f"根目錄檔 {r.get('relativePath')} 出現在資料夾列之後")
    folder_order = [r.get("name") for r in rows if r.get("kind") == "folder"]
    if folder_order != ["sub_a", "sub_b"]:
        bad.append(f"子資料夾排序應為 ['sub_a', 'sub_b']，實際 {folder_order}")

    # 手動收合 sub_a 後重掃仍保留收合狀態
    if s1_col.get("toggled") is not True:
        bad.append("fbcollapsefolder=sub_a 未成功切換")
    if "sub_a" not in (s2_ref.get("collapsedFolders") or []):
        bad.append(f"重掃後 sub_a 收合狀態遺失：{s2_ref.get('collapsedFolders')}")
    if "sub_a/y.cpp" in (s3_after.get("renderedFiles") or []):
        bad.append("sub_a 收合時其子檔仍不應出現在展開渲染列")
    if not files_unchanged:
        bad.append("操作檔案欄後練習資料夾出現額外檔案")
    return bad


def judge_s2_switch_f10_and_restore(
    steps_a: list[dict[str, Any]],
    step_conflict: dict[str, Any],
) -> list[str]:
    if len(steps_a) != 11:
        return [f"S2a 步驟數應為 11，實際 {len(steps_a)}"]
    bad: list[str] = []
    # 0: typetext, 1: fbclick=b.py, 2: fbdisk=a.cpp, 3: fbf10, 4: fbclick=b.py(same),
    # 5: fbclick=big.txt, 6: fbclick=bin.txt, 7: fbclick=a.cpp, 8: fbsave,
    # 9: typetext, 10: fbreentry=b.py;c.cpp
    s_to_b = steps_a[1]
    s_disk_a = steps_a[2]
    s_f10 = steps_a[3]
    s_same = steps_a[4]
    s_big = steps_a[5]
    s_bin = steps_a[6]
    s_back_a = steps_a[7]
    s_save = steps_a[8]
    s_reentry = steps_a[10]

    for name, st in (
        ("fbclick=b.py", s_to_b), ("fbclick=same", s_same), ("fbclick=big", s_big),
        ("fbclick=bin", s_bin), ("fbclick=a.cpp", s_back_a), ("fbsave", s_save),
        ("fbreentry", s_reentry), ("conflict", step_conflict),
    ):
        err = _check_base_fb(st)
        if err:
            return [f"{name}：" + "；".join(err)]

    # < 2 秒換檔＋焦點進編輯器＋換檔最多掃描 1 次
    if s_to_b.get("switchOutcome") != "switched" or s_to_b.get("currentRelativePath") != "b.py":
        bad.append(f"切到 b.py 失敗：outcome={s_to_b.get('switchOutcome')}, cur={s_to_b.get('currentRelativePath')}")
    if s_to_b.get("selectedFile") != "b.py":
        bad.append(f"切到 b.py 後反白不對：{s_to_b.get('selectedFile')}")
    if s_to_b.get("firstResponderIsWeb") is not True or s_to_b.get("edFocus") is not True:
        bad.append(f"點檔後焦點未進編輯器：web={s_to_b.get('firstResponderIsWeb')}, edFocus={s_to_b.get('edFocus')}")
    if s_to_b.get("scanDelta") != 1:
        bad.append(f"換檔＋有未存字應只掃描 1 次，實際 scanDelta={s_to_b.get('scanDelta')!r}")

    # 立刻在 fbclick=b.py 之後用 fbdisk=a.cpp 讀磁碟，驗證 <2s 換檔當下即已寫盤
    if not isinstance(s_disk_a, dict) or s_disk_a.get("ok") is not True or s_disk_a.get("relativePath") != "a.cpp":
        bad.append(f"fbdisk=a.cpp 讀取失敗：{s_disk_a!r}")
    else:
        if "FAST_UNSAVED_2S" not in str(s_disk_a.get("content") or ""):
            bad.append(f"<2s 切檔後立刻讀磁碟 a.cpp 未含未存字：{s_disk_a.get('content')!r}")
        mtime = s_disk_a.get("mtime")
        if not isinstance(mtime, (int, float)) or not math.isfinite(float(mtime)) or float(mtime) <= 0:
            bad.append(f"fbdisk=a.cpp 未回傳合法 mtime：{mtime!r}")

    # 真實 F10 事件執行
    if s_f10.get("ran") is not True or s_f10.get("exitCode") != 0:
        bad.append(f"真實 F10 按鍵未成功執行：ran={s_f10.get('ran')}, exitCode={s_f10.get('exitCode')}, status={s_f10.get('status')}")
    if "F10_PROBE_OK" not in str(s_f10.get("runOutput") or ""):
        bad.append(f"F10 執行輸出未包含 F10_PROBE_OK：{s_f10.get('runOutput')!r}")
    if s_f10.get("beforeFirstResponderIsWeb") is not True or s_f10.get("beforeEdFocus") is not True:
        bad.append(f"送 F10 前焦點不在編輯器：web={s_f10.get('beforeFirstResponderIsWeb')}, edFocus={s_f10.get('beforeEdFocus')}")

    # 還原路徑 1：點同一檔
    if s_same.get("switchOutcome") != "sameFile" or s_same.get("selectedFile") != "b.py":
        bad.append(f"點同一檔路徑異常：outcome={s_same.get('switchOutcome')}, sel={s_same.get('selectedFile')}")
    if s_same.get("firstResponderIsWeb") is not True or s_same.get("edFocus") is not True:
        bad.append("點同一檔後焦點未回編輯器")

    # 還原路徑 3a / 3b：>2MB 與二進位檔 open() 失敗
    if s_big.get("switchOutcome") != "openFailed" or s_big.get("selectedFile") != "b.py" or s_big.get("currentRelativePath") != "b.py":
        bad.append(f">2MB 開檔失敗未還原反白：outcome={s_big.get('switchOutcome')}, sel={s_big.get('selectedFile')}, cur={s_big.get('currentRelativePath')}")
    if s_bin.get("switchOutcome") != "openFailed" or s_bin.get("selectedFile") != "b.py" or s_bin.get("currentRelativePath") != "b.py":
        bad.append(f"二進位開檔失敗未還原反白：outcome={s_bin.get('switchOutcome')}, sel={s_bin.get('selectedFile')}, cur={s_bin.get('currentRelativePath')}")

    # 點回 a.cpp：未存字仍在
    if s_back_a.get("currentRelativePath") != "a.cpp" or "FAST_UNSAVED_2S" not in str(s_back_a.get("text") or ""):
        bad.append(f"切回 a.cpp 後未存字遺失：cur={s_back_a.get('currentRelativePath')}, text={s_back_a.get('text')!r}")

    # 存已在清單的檔：不重掃（scanDelta == 0）
    if s_save.get("saved") is not True:
        bad.append(f"fbsave 存檔失敗：saved={s_save.get('saved')!r}")
    if s_save.get("scanDelta") != 0:
        bad.append(f"存已在清單的檔不應重掃，實際 scanDelta={s_save.get('scanDelta')!r}")

    # 還原路徑 2：isSwitchingFile 重入拒絕
    if s_reentry.get("secondOutcome") != "reentryBlocked":
        bad.append(f"重入換檔未被拒絕：secondOutcome={s_reentry.get('secondOutcome')}")
    if s_reentry.get("selectedFile") != s_reentry.get("currentRelativePath") or s_reentry.get("selectedFile") == "c.cpp":
        bad.append(f"重入被拒後反白未還原：sel={s_reentry.get('selectedFile')}, cur={s_reentry.get('currentRelativePath')}")

    # 還原路徑 4：外部修改衝突取消
    if step_conflict.get("switchOutcome") != "saveFailed":
        bad.append(f"衝突取消 outcome 應為 saveFailed，實際 {step_conflict.get('switchOutcome')}")
    if step_conflict.get("currentRelativePath") != "a.cpp" or step_conflict.get("selectedFile") != "a.cpp":
        bad.append(f"衝突取消後反白未回到舊檔 a.cpp：cur={step_conflict.get('currentRelativePath')}, sel={step_conflict.get('selectedFile')}")
    return bad


def judge_s3_ref_autoclose(steps: list[dict[str, Any]]) -> list[str]:
    if len(steps) != 3:
        return [f"S3 步驟數應為 3，實際 {len(steps)}"]
    s_before, s_after = steps[1], steps[2]
    for name, st in (("before", s_before), ("after", s_after)):
        err = _check_base_fb(st)
        if err:
            return [f"S3 {name}：" + "；".join(err)]
    bad: list[str] = []
    if s_before.get("refActive") is not True:
        bad.append("點檔前對照範本未開啟")
    if s_after.get("switchOutcome") != "switched" or s_after.get("currentRelativePath") != "ref_tpl.cpp":
        bad.append(f"未切到對照同檔：outcome={s_after.get('switchOutcome')}, cur={s_after.get('currentRelativePath')}")
    if s_after.get("refActive") is not False:
        bad.append("點到對照範本同一檔後，對照未自動關閉")
    if s_after.get("firstResponderIsWeb") is not True or s_after.get("edFocus") is not True:
        bad.append(f"點到對照同檔後焦點不在編輯器：web={s_after.get('firstResponderIsWeb')}, edFocus={s_after.get('edFocus')}")
    return bad


def judge_s4_narrow_and_persist(steps_a: list[dict[str, Any]], steps_b: list[dict[str, Any]]) -> list[str]:
    if len(steps_a) != 10:
        return [f"S4a 步驟數應為 10，實際 {len(steps_a)}"]
    if len(steps_b) != 2:
        return [f"S4b 步驟數應為 2，實際 {len(steps_b)}"]
    for idx, st in enumerate(steps_a):
        err = _check_base_fb(st)
        if err:
            return [f"S4a[{idx}]：" + "；".join(err)]
    for idx, st in enumerate(steps_b):
        err = _check_base_fb(st)
        if err:
            return [f"S4b[{idx}]：" + "；".join(err)]

    bad: list[str] = []
    # Q2 第二格 + A4′ 第一趟（展開 → 縮窄 → 拉寬）
    s_init_narrow, s_w1, s_n1, s_w2 = steps_a[0], steps_a[1], steps_a[2], steps_a[3]
    for name, st in (("init_narrow", s_init_narrow), ("n1", s_n1)):
        if st["autoCollapsed"] is not True or st["effectiveCollapsed"] is not True or st["userCollapsed"] is not False:
            bad.append(f"{name} 應自動收合：auto={st['autoCollapsed']}, eff={st['effectiveCollapsed']}, user={st['userCollapsed']}")
        if st["defaultsCollapsedExists"] is not False or st["defaultsWidthExists"] is not False:
            bad.append(f"{name} 窄收合偷寫了 appDefaults：col={st['defaultsCollapsedExists']}, w={st['defaultsWidthExists']}")
    for name, st in (("w1", s_w1), ("w2", s_w2)):
        if st["autoCollapsed"] is not False or st["effectiveCollapsed"] is not False:
            bad.append(f"{name} 拉寬後未恢復展開：auto={st['autoCollapsed']}, eff={st['effectiveCollapsed']}")
        if st["defaultsCollapsedExists"] is not False or st["defaultsWidthExists"] is not False:
            bad.append(f"{name} 拉寬後不應有 appDefaults 寫入")

    # A4′ 第二趟（手動收合 → 縮窄 → 拉寬 → 仍收合，appDefaults 前後不變）
    s_manual_col, s_n2, s_w3 = steps_a[4], steps_a[5], steps_a[6]
    if s_manual_col["userCollapsed"] is not True or s_manual_col["defaultsCollapsedValue"] is not True:
        bad.append("手動收合未寫入 defaults")
    if s_n2["effectiveCollapsed"] is not True or s_n2["defaultsCollapsedValue"] is not True:
        bad.append("手動收合後縮窄狀態異常")
    if s_w3["effectiveCollapsed"] is not True or s_w3["userCollapsed"] is not True or s_w3["defaultsCollapsedValue"] is not True:
        bad.append("手動收合後拉寬被錯誤展開")

    # 拖寬 245＋再收合，重開同 state-dir 後保留
    s_w245 = steps_a[8]
    if abs(float(s_w245["fileBarWidth"]) - 245.0) > 2.0 or abs(float(s_w245.get("defaultsWidthValue") or 0) - 245.0) > 2.0:
        bad.append(f"調寬 245 失敗：w={s_w245['fileBarWidth']}, def={s_w245.get('defaultsWidthValue')}")

    s_reopen_col, s_reopen_exp = steps_b[0], steps_b[1]
    if s_reopen_col["userCollapsed"] is not True or s_reopen_col["effectiveCollapsed"] is not True:
        bad.append(f"重開實例後收合狀態遺失：user={s_reopen_col['userCollapsed']}, eff={s_reopen_col['effectiveCollapsed']}")
    if s_reopen_exp["effectiveCollapsed"] is not False or abs(float(s_reopen_exp["fileBarWidth"]) - 245.0) > 2.0:
        bad.append(f"重開實例展開後寬度 245 遺失：eff={s_reopen_exp['effectiveCollapsed']}, w={s_reopen_exp['fileBarWidth']}")
    return bad


def judge_s5_external_and_cap(steps_a: list[dict[str, Any]], step_cap: dict[str, Any]) -> list[str]:
    if len(steps_a) != 8:
        return [f"S5a 步驟數應為 8，實際 {len(steps_a)}"]
    for idx in (0, 2, 3, 5, 7):
        err = _check_base_fb(steps_a[idx])
        if err:
            return [f"S5a[{idx}]：" + "；".join(err)]
    err_cap = _check_base_fb(step_cap)
    if err_cap:
        return ["S5b：" + "；".join(err_cap)]

    bad: list[str] = []
    s0, s_pre_ref, s_ref, s_act, s_del_click = steps_a[0], steps_a[2], steps_a[3], steps_a[5], steps_a[7]
    if "ext_refresh.cpp" in s0["renderedFiles"] or "gone.cpp" not in s0["renderedFiles"]:
        bad.append(f"初始清單異常：{s0['renderedFiles']}")
    if "ext_refresh.cpp" in s_pre_ref["renderedFiles"]:
        bad.append("尚未重整前 renderedFiles 就出現外部新增檔（疑似繞過 UI 列直接讀磁碟）")
    if "ext_refresh.cpp" not in s_ref["renderedFiles"]:
        bad.append("按重新整理後 ext_refresh.cpp 未出現在檔案欄")
    if set(s_ref["renderedFiles"]) != set(clean_raw_popup_items(s_ref["rawPopupItems"])):
        bad.append("重整後 renderedFiles 與 filePopup 不一致")
    if "ext_active.cpp" not in s_act["renderedFiles"]:
        bad.append("App 回前景後 ext_active.cpp 未出現在檔案欄")
    if s_del_click.get("switchOutcome") != "deleted":
        bad.append(f"點到已刪檔 outcome 應為 deleted，實際 {s_del_click.get('switchOutcome')}")
    if "檔案不見了" not in str(s_del_click.get("status") or ""):
        bad.append(f"點到已刪檔狀態列未顯示「檔案不見了」：{s_del_click.get('status')!r}")
    if "gone.cpp" in s_del_click["renderedFiles"]:
        bad.append("點到已刪檔重掃後 gone.cpp 仍殘留在檔案欄")
    if s_del_click.get("selectedFile") != "a.cpp":
        bad.append(f"點到已刪檔後反白未回舊檔 a.cpp：{s_del_click.get('selectedFile')}")

    # 2000 筆上限
    if len(step_cap["renderedFiles"]) != 2000:
        bad.append(f"2005 檔時上限應截斷為 2000 筆，實際 {len(step_cap['renderedFiles'])}")
    if step_cap.get("truncated") is not True or step_cap.get("truncationBannerVisible") is not True:
        bad.append(f"2000 上限提示未顯示：truncated={step_cap.get('truncated')}, banner={step_cap.get('truncationBannerVisible')}")
    if "2000" not in str(step_cap.get("truncationNotice") or ""):
        bad.append(f"上限提示文字未含 2000：{step_cap.get('truncationNotice')!r}")
    return bad


def is_macos_font_installed(postscript_name: str) -> bool:
    """透過 macOS CoreText 偵測指定 PostScript 名稱字型是否存在（與 NSFont(name:size:) 一致）。"""
    try:
        import ctypes

        cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        ct = ctypes.CDLL("/System/Library/Frameworks/CoreText.framework/CoreText")

        cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        cf.CFStringCreateWithCString.restype = ctypes.c_void_p
        cf.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
        cf.CFStringGetCString.restype = ctypes.c_bool
        cf.CFRelease.argtypes = [ctypes.c_void_p]
        cf.CFRelease.restype = None

        ct.CTFontCreateWithName.argtypes = [ctypes.c_void_p, ctypes.c_double, ctypes.c_void_p]
        ct.CTFontCreateWithName.restype = ctypes.c_void_p
        ct.CTFontCopyPostScriptName.argtypes = [ctypes.c_void_p]
        ct.CTFontCopyPostScriptName.restype = ctypes.c_void_p

        kCFStringEncodingUTF8 = 0x08000100
        cf_name = cf.CFStringCreateWithCString(None, postscript_name.encode("utf-8"), kCFStringEncodingUTF8)
        if not cf_name:
            return False
        font = None
        ps_cf = None
        try:
            font = ct.CTFontCreateWithName(cf_name, 12.0, None)
            if not font:
                return False
            ps_cf = ct.CTFontCopyPostScriptName(font)
            if not ps_cf:
                return False
            buf = ctypes.create_string_buffer(256)
            if not cf.CFStringGetCString(ps_cf, buf, ctypes.sizeof(buf), kCFStringEncodingUTF8):
                return False
            return buf.value.decode("utf-8", errors="ignore") == postscript_name
        finally:
            if ps_cf:
                cf.CFRelease(ps_cf)
            if font:
                cf.CFRelease(font)
            cf.CFRelease(cf_name)
    except Exception:
        return False


def judge_s6_modes_and_scales(
    steps: list[dict[str, Any]],
    *,
    label: str,
    expect_scale: float | None = None,
    expect_font: str | None = None,
) -> list[str]:
    # 每個縮放組跑 4 Mode × (展開, 收合) 共 8 個 fbsnap 檢查點
    if len(steps) != 8:
        return [f"S6({label}) 截圖點數應為 8，實際 {len(steps)}"]
    bad: list[str] = []
    expected_modes = [1, 1, 2, 2, 3, 3, 4, 4]
    expected_collapsed = [False, True, False, True, False, True, False, True]
    for idx, st in enumerate(steps):
        err = _check_base_fb(st)
        if err:
            return [f"S6({label})[{idx}]：" + "；".join(err)]
        if st.get("mode") != expected_modes[idx]:
            bad.append(f"{label}[{idx}] mode 應為 {expected_modes[idx]}，實際 {st.get('mode')}")
        if st.get("effectiveCollapsed") is not expected_collapsed[idx]:
            bad.append(f"{label}[{idx}] collapsed 應為 {expected_collapsed[idx]}，實際 {st.get('effectiveCollapsed')}")
        if st.get("hasFileBarOverlap") is not False:
            bad.append(f"{label}[{idx}] 檔案欄與其他區塊重疊")
        if rects_overlap(st["fileBarFrame"], st["splitFrame"]):
            bad.append(f"{label}[{idx}] fileBarFrame 與 splitFrame 重疊")
        if rects_overlap(st["fileBarFrame"], st["barFrame"]):
            bad.append(f"{label}[{idx}] fileBarFrame 與 barFrame 重疊")
        if st.get("mode") == 2:
            if st.get("showingRun") is not True:
                bad.append(f"{label}[{idx}] swap 執行畫面未顯示")
            run_fr = st.get("runPanelFrame")
            if rects_overlap(run_fr, st["fileBarFrame"]):
                bad.append(f"{label}[{idx}] swap 執行畫面蓋住檔案欄")
            if rects_overlap(run_fr, st["barFrame"]):
                bad.append(f"{label}[{idx}] swap 執行畫面蓋住工具列")
        if int(st.get("snapBytes") or 0) <= 0:
            bad.append(f"{label}[{idx}] 截圖未成功寫出（snapBytes={st.get('snapBytes')}）")
        if expect_scale is not None:
            actual_scale = st.get("scale")
            if not isinstance(actual_scale, (int, float)) or not math.isfinite(float(actual_scale)) or abs(float(actual_scale) - float(expect_scale)) > 0.02:
                bad.append(f"{label}[{idx}] scale 不符：期望 {expect_scale}，實際 {actual_scale!r}")
        if expect_font and st.get("font") != expect_font:
            bad.append(f"{label}[{idx}] 字型不符：期望 {expect_font}，實際 {st.get('font')!r}")
    return bad


def judge_s7_movefocus_files(steps: list[dict[str, Any]]) -> list[str]:
    if len(steps) != 7:
        return [f"S7 步驟數應為 7，實際 {len(steps)}"]
    # 0: mode=1, 1: fbfocus, 2: focusmove=l, 3: focusmove=h, 4: mode=4, 5: fbfocus, 6: focusmove=l
    bad: list[str] = []
    checks = [
        (1, "files", "below fbfocus 應將焦點移至 files"),
        (2, "editor", "below 焦點在 files 時 ⌃A+→ 應先進 editor（不可跳去 chatInput）"),
        (3, "files", "below AI 在右、焦點在 editor 時 ⌃A+← 應進 files"),
        (5, "files", "noAI fbfocus 應將焦點移至 files"),
        (6, "editor", "noAI 焦點在 files 時 ⌃A+→ 應先進 editor（不可跳去 run）"),
    ]
    for idx, expected, msg in checks:
        st = steps[idx]
        if not isinstance(st, dict) or st.get("error"):
            return [f"S7[{idx}] 錯誤：{st!r}"]
        if st.get("firstResponderKind") != expected:
            bad.append(f"{msg}（實際={st.get('firstResponderKind')!r}）")
    return bad


# ---------- 啟動／程序管理（沿用 C520 骨架） ----------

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


def write_state(state_dir: pathlib.Path, proj_dir: pathlib.Path, title: str = "檔案欄測試") -> None:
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


def run_seq_instance(
    app: pathlib.Path,
    sd: pathlib.Path,
    out_file: pathlib.Path,
    seq: str,
    *,
    extra_args: list[str] | None = None,
    delay_sec: float = 5.5,
    timeout: float = 60.0,
) -> tuple[bool, list[dict[str, Any]], str]:
    args = ["--codelab", f"{delay_sec:.1f}:seq:{out_file}"] + (extra_args or [])
    ok, err = launch(app, sd, args, seq=seq)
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


def list_tree(root: pathlib.Path) -> list[str]:
    items: list[str] = []
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        rel_dir = os.path.relpath(dirpath, root)
        for d in sorted(dirnames):
            items.append("D:" + (d if rel_dir == "." else f"{rel_dir}/{d}"))
        for f in sorted(filenames):
            items.append("F:" + (f if rel_dir == "." else f"{rel_dir}/{f}"))
    return sorted(items)


# ---------- 對照組（好樣本 + 變異壞樣本） ----------

def make_fb_sample(
    *,
    rendered: list[str] | None = None,
    raw_popup: list[str] | None = None,
    rows: list[dict[str, Any]] | None = None,
    selected_file: str | None = "a.cpp",
    cur: str | None = "a.cpp",
    user_collapsed: bool = False,
    auto_collapsed: bool = False,
    effective_collapsed: bool = False,
    fb_width: float = 180.0,
    def_col_exists: bool = False,
    def_col_val: bool | None = None,
    def_w_exists: bool = False,
    def_w_val: float | None = None,
    mode: int = 1,
    showing_run: bool = False,
    ref_active: bool = False,
    scale: float = 1.0,
    font: str = ".AppleSystemUIFont",
    fr_kind: str = "editor",
    fr_web: bool = True,
    ed_focus: bool = True,
    status: str = "a.cpp",
    text: str = "int main(){return 0;}\n",
    truncated: bool = False,
    trunc_banner: bool = False,
    trunc_notice: str = "",
    collapsed_folders: list[str] | None = None,
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    r_files = ["a.cpp", "b.py"] if rendered is None else list(rendered)
    p_raw = (list(r_files) + ["---", "新檔案…"]) if raw_popup is None else list(raw_popup)
    fb_w = 26.0 if effective_collapsed else fb_width
    div_w = 0.0 if effective_collapsed else 5.0
    split_x = fb_w + div_w
    obj: dict[str, Any] = {
        "renderedFiles": r_files,
        "renderedRows": rows if rows is not None else [],
        "selectedRow": 0 if selected_file else -1,
        "selectedFile": selected_file,
        "rawPopupItems": p_raw,
        "popupFiles": clean_raw_popup_items(p_raw),
        "file": f"/tmp/proj/{cur}" if cur else None,
        "currentRelativePath": cur,
        "dirty": False,
        "status": status,
        "editorToken": "tok-1",
        "refActive": ref_active,
        "refFile": "/tmp/proj/ref_tpl.cpp" if ref_active else None,
        "mode": mode,
        "aiOnRight": True,
        "showingRun": showing_run,
        "scale": scale,
        "font": font,
        "labWidth": 760.0,
        "labHeight": 600.0,
        "userCollapsed": user_collapsed,
        "autoCollapsed": auto_collapsed,
        "effectiveCollapsed": effective_collapsed,
        "fileBarWidth": fb_w,
        "userWidth": def_w_val,
        "thresholdWidth": 405.0,
        "fileBarFrame": {"x": 0.0, "y": 0.0, "w": fb_w, "h": 544.0},
        "dividerFrame": {"x": fb_w, "y": 0.0, "w": div_w, "h": 544.0},
        "splitFrame": {"x": split_x, "y": 0.0, "w": max(0.0, 760.0 - split_x), "h": 544.0},
        "barFrame": {"x": 0.0, "y": 566.0, "w": 760.0, "h": 34.0},
        "statusFrame": {"x": 12.0, "y": 547.0, "w": 736.0, "h": 18.0},
        "runPanelFrame": {"x": split_x, "y": 0.0, "w": max(0.0, 760.0 - split_x), "h": 544.0} if showing_run else {"x": 0.0, "y": 0.0, "w": 0.0, "h": 0.0},
        "hasFileBarOverlap": False,
        "truncated": truncated,
        "truncationNotice": trunc_notice,
        "truncationBannerVisible": trunc_banner,
        "collapsedFolders": collapsed_folders or [],
        "defaultsCollapsedExists": def_col_exists,
        "defaultsCollapsedValue": def_col_val,
        "defaultsWidthExists": def_w_exists,
        "defaultsWidthValue": def_w_val,
        "firstResponderKind": fr_kind,
        "firstResponderIsWeb": fr_web,
        "edFocus": ed_focus,
        "text": text,
    }
    if extra:
        obj.update(extra)
    return obj


def control_group(rec: Recorder) -> None:
    expected_s1 = {"a.cpp", "b.py", "café.cpp", "sub_a/y.cpp", "sub_b/x.cpp"}
    s1_rows = [
        {"row": 0, "kind": "file", "name": "a.cpp", "relativePath": "a.cpp", "folder": None},
        {"row": 1, "kind": "file", "name": "b.py", "relativePath": "b.py", "folder": None},
        {"row": 2, "kind": "file", "name": "café.cpp", "relativePath": "café.cpp", "folder": None},
        {"row": 3, "kind": "folder", "name": "sub_a", "expanded": True},
        {"row": 4, "kind": "file", "name": "y.cpp", "relativePath": "sub_a/y.cpp", "folder": "sub_a"},
        {"row": 5, "kind": "folder", "name": "sub_b", "expanded": True},
        {"row": 6, "kind": "file", "name": "x.cpp", "relativePath": "sub_b/x.cpp", "folder": "sub_b"},
    ]
    good_s1 = [
        make_fb_sample(rendered=sorted(expected_s1), raw_popup=["● a.cpp", "b.py", "café.cpp", "sub_a/y.cpp", "sub_b/x.cpp", "---", "新檔案…"], rows=s1_rows),
        make_fb_sample(rendered=["a.cpp", "b.py", "café.cpp", "sub_b/x.cpp"], collapsed_folders=["sub_a"], extra={"toggled": True}),
        make_fb_sample(rendered=["a.cpp", "b.py", "café.cpp", "sub_b/x.cpp"], collapsed_folders=["sub_a"]),
        make_fb_sample(rendered=["a.cpp", "b.py", "café.cpp", "sub_b/x.cpp"], collapsed_folders=["sub_a"]),
    ]

    good_s2a = [
        {"text": "// FAST_UNSAVED_2S"},
        make_fb_sample(cur="b.py", selected_file="b.py", extra={"switchOutcome": "switched", "scanDelta": 1}),
        {"ok": True, "relativePath": "a.cpp", "content": "int main(){}\n// FAST_UNSAVED_2S", "mtime": 1700000001.5},
        {"ran": True, "exitCode": 0, "beforeFirstResponderIsWeb": True, "beforeEdFocus": True, "runOutput": "F10_PROBE_OK\n"},
        make_fb_sample(cur="b.py", selected_file="b.py", extra={"switchOutcome": "sameFile", "scanDelta": 1}),
        make_fb_sample(cur="b.py", selected_file="b.py", extra={"switchOutcome": "openFailed", "scanDelta": 1}),
        make_fb_sample(cur="b.py", selected_file="b.py", extra={"switchOutcome": "openFailed", "scanDelta": 1}),
        make_fb_sample(cur="a.cpp", selected_file="a.cpp", text="int main(){}\n// FAST_UNSAVED_2S", extra={"switchOutcome": "switched", "scanDelta": 1}),
        make_fb_sample(cur="a.cpp", selected_file="a.cpp", extra={"saved": True, "scanDelta": 0}),
        {"text": "// REENTRY_DIRTY"},
        make_fb_sample(cur="b.py", selected_file="b.py", extra={"firstOutcome": "switched", "secondOutcome": "reentryBlocked"}),
    ]
    good_s2_conflict = make_fb_sample(cur="a.cpp", selected_file="a.cpp", extra={"switchOutcome": "saveFailed"})

    good_s3 = [
        {"action": "refopen=ref_tpl.cpp"},
        make_fb_sample(cur="a.cpp", selected_file="a.cpp", ref_active=True),
        make_fb_sample(cur="ref_tpl.cpp", selected_file="ref_tpl.cpp", ref_active=False, extra={"switchOutcome": "switched"}),
    ]

    good_s4a = [
        make_fb_sample(user_collapsed=False, auto_collapsed=True, effective_collapsed=True),
        make_fb_sample(user_collapsed=False, auto_collapsed=False, effective_collapsed=False),
        make_fb_sample(user_collapsed=False, auto_collapsed=True, effective_collapsed=True),
        make_fb_sample(user_collapsed=False, auto_collapsed=False, effective_collapsed=False),
        make_fb_sample(user_collapsed=True, auto_collapsed=False, effective_collapsed=True, def_col_exists=True, def_col_val=True),
        make_fb_sample(user_collapsed=True, auto_collapsed=False, effective_collapsed=True, def_col_exists=True, def_col_val=True),
        make_fb_sample(user_collapsed=True, auto_collapsed=False, effective_collapsed=True, def_col_exists=True, def_col_val=True),
        make_fb_sample(user_collapsed=False, auto_collapsed=False, effective_collapsed=False, def_col_exists=True, def_col_val=False),
        make_fb_sample(user_collapsed=False, auto_collapsed=False, effective_collapsed=False, fb_width=245.0, def_col_exists=True, def_col_val=False, def_w_exists=True, def_w_val=245.0),
        make_fb_sample(user_collapsed=True, auto_collapsed=False, effective_collapsed=True, def_col_exists=True, def_col_val=True, def_w_exists=True, def_w_val=245.0),
    ]
    good_s4b = [
        make_fb_sample(user_collapsed=True, auto_collapsed=False, effective_collapsed=True, def_col_exists=True, def_col_val=True, def_w_exists=True, def_w_val=245.0),
        make_fb_sample(user_collapsed=False, auto_collapsed=False, effective_collapsed=False, fb_width=245.0, def_col_exists=True, def_col_val=False, def_w_exists=True, def_w_val=245.0),
    ]

    good_s5a = [
        make_fb_sample(rendered=["a.cpp", "gone.cpp"]),
        {"ok": True},
        make_fb_sample(rendered=["a.cpp", "gone.cpp"]),
        make_fb_sample(rendered=["a.cpp", "gone.cpp", "ext_refresh.cpp"]),
        {"ok": True},
        make_fb_sample(rendered=["a.cpp", "gone.cpp", "ext_refresh.cpp", "ext_active.cpp"]),
        {"ok": True},
        make_fb_sample(rendered=["a.cpp", "ext_refresh.cpp", "ext_active.cpp"], cur="a.cpp", selected_file="a.cpp", status="檔案不見了", extra={"switchOutcome": "deleted"}),
    ]
    good_s5b = make_fb_sample(
        rendered=[f"p_{i:04d}.cpp" for i in range(2000)],
        truncated=True,
        trunc_banner=True,
        trunc_notice="檔案太多，只列前 2000 個",
    )

    good_s6 = [
        make_fb_sample(mode=1, effective_collapsed=False, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=1, effective_collapsed=True, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=2, effective_collapsed=False, showing_run=True, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=2, effective_collapsed=True, showing_run=True, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=3, effective_collapsed=False, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=3, effective_collapsed=True, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=4, effective_collapsed=False, scale=1.0, extra={"snapBytes": 1234}),
        make_fb_sample(mode=4, effective_collapsed=True, scale=1.0, extra={"snapBytes": 1234}),
    ]
    good_s6_155 = [
        make_fb_sample(mode=1, effective_collapsed=False, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=1, effective_collapsed=True, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=2, effective_collapsed=False, showing_run=True, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=2, effective_collapsed=True, showing_run=True, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=3, effective_collapsed=False, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=3, effective_collapsed=True, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=4, effective_collapsed=False, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
        make_fb_sample(mode=4, effective_collapsed=True, scale=1.55, font=SARASA, extra={"snapBytes": 1234}),
    ]

    good_s7 = [
        {"mode": 1},
        make_fb_sample(fr_kind="files"),
        {"firstResponderKind": "editor"},
        {"firstResponderKind": "files"},
        {"mode": 4},
        make_fb_sample(mode=4, fr_kind="files"),
        {"firstResponderKind": "editor"},
    ]

    good_ok = (
        not judge_s1_list_group_and_defaults(good_s1, expected_s1, True)
        and not judge_s2_switch_f10_and_restore(good_s2a, good_s2_conflict)
        and not judge_s3_ref_autoclose(good_s3)
        and not judge_s4_narrow_and_persist(good_s4a, good_s4b)
        and not judge_s5_external_and_cap(good_s5a, good_s5b)
        and not judge_s6_modes_and_scales(good_s6, label="1.0", expect_scale=1.0)
        and not judge_s6_modes_and_scales(good_s6_155, label="1.55", expect_scale=1.55, expect_font=SARASA)
        and not judge_s7_movefocus_files(good_s7)
    )
    rec.check("[對照組] 7 個場景的好樣本全部判過", good_ok)

    def mut(base: Any, fn: Callable[[Any], None], judge: Callable[..., list[str]], *extra: Any, **kw: Any) -> bool:
        copied = copy.deepcopy(base)
        fn(copied)
        return bool(judge(copied, *extra, **kw))

    mutations: dict[str, bool] = {
        "S1: 全新 state 寬度夠卻預設收合": mut(good_s1, lambda s: s[0].update(effectiveCollapsed=True), judge_s1_list_group_and_defaults, expected_s1, True),
        "S1: 全新 state 偷寫 defaultsCollapsed": mut(good_s1, lambda s: s[0].update(defaultsCollapsedExists=True), judge_s1_list_group_and_defaults, expected_s1, True),
        "S1: renderedFiles 少一項與 filePopup 不符": mut(good_s1, lambda s: s[0]["renderedFiles"].pop(), judge_s1_list_group_and_defaults, expected_s1, True),
        "S1: demo.cpp/ 資料夾漏進清單": mut(good_s1, lambda s: (s[0]["renderedFiles"].append("demo.cpp"), s[0]["rawPopupItems"].insert(0, "demo.cpp")), judge_s1_list_group_and_defaults, expected_s1, True),
        "S1: 重掃後 sub_a 收合狀態被彈開": mut(good_s1, lambda s: s[2].update(collapsedFolders=[]), judge_s1_list_group_and_defaults, expected_s1, True),
        "S1: 練習資料夾被建了額外檔": bool(judge_s1_list_group_and_defaults(good_s1, expected_s1, False)),
        "S2: 點檔後焦點沒回編輯器": mut(good_s2a, lambda s: s[1].update(edFocus=False), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: 換檔＋有未存字重複掃描（scanDelta=3）": mut(good_s2a, lambda s: s[1].update(scanDelta=3), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: <2s 切檔後 fbdisk=a.cpp 磁碟未含未存字": mut(good_s2a, lambda s: s[2].update(content="int main(){}"), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: fbdisk=a.cpp 回報失敗或缺少 mtime": mut(good_s2a, lambda s: s[2].update(ok=False, mtime=0), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: F10 沒執行": mut(good_s2a, lambda s: s[3].update(ran=False), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: >2MB 開檔失敗反白停在 big.txt": mut(good_s2a, lambda s: s[5].update(selectedFile="big.txt"), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: 存已在清單的檔仍重掃（scanDelta=1）": mut(good_s2a, lambda s: s[8].update(scanDelta=1), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: 重入換檔沒擋": mut(good_s2a, lambda s: s[10].update(secondOutcome="switched"), judge_s2_switch_f10_and_restore, good_s2_conflict),
        "S2: 衝突取消反白沒回舊檔": bool(judge_s2_switch_f10_and_restore(good_s2a, {**good_s2_conflict, "selectedFile": "b.cpp"})),
        "S3: 點對照同檔未自動關對照": mut(good_s3, lambda s: s[2].update(refActive=True), judge_s3_ref_autoclose),
        "S3: 點對照同檔後焦點不在編輯器": mut(good_s3, lambda s: s[2].update(firstResponderIsWeb=False), judge_s3_ref_autoclose),
        "S4: 窄收合偷寫回 appDefaults": mut(good_s4a, lambda s: s[0].update(defaultsCollapsedExists=True), judge_s4_narrow_and_persist, good_s4b),
        "S4: 展開→縮窄→拉寬沒恢復展開": mut(good_s4a, lambda s: s[3].update(effectiveCollapsed=True), judge_s4_narrow_and_persist, good_s4b),
        "S4: 手動收合→縮窄→拉寬被錯誤展開": mut(good_s4a, lambda s: s[6].update(effectiveCollapsed=False), judge_s4_narrow_and_persist, good_s4b),
        "S4: 重開實例後寬度 245 遺失": bool(judge_s4_narrow_and_persist(good_s4a, [good_s4b[0], {**good_s4b[1], "fileBarWidth": 180.0}])),
        "S5: 按重新整理忘記 reloadData（新檔沒出現）": mut(good_s5a, lambda s: s[3]["renderedFiles"].remove("ext_refresh.cpp"), judge_s5_external_and_cap, good_s5b),
        "S5: 回前景新檔沒出現": mut(good_s5a, lambda s: s[5]["renderedFiles"].remove("ext_active.cpp"), judge_s5_external_and_cap, good_s5b),
        "S5: 點已刪檔沒提示檔案不見了": mut(good_s5a, lambda s: s[7].update(status=""), judge_s5_external_and_cap, good_s5b),
        "S5: 2005 檔沒截斷到 2000": bool(judge_s5_external_and_cap(good_s5a, {**good_s5b, "renderedFiles": [f"p_{i}.cpp" for i in range(2005)]})),
        "S6: swap 執行畫面蓋住檔案欄": mut(good_s6, lambda s: s[2]["runPanelFrame"].update(x=0.0, w=760.0), judge_s6_modes_and_scales, label="1.0", expect_scale=1.0),
        "S6: fileBar 與 split 重疊": mut(good_s6, lambda s: s[0]["splitFrame"].update(x=100.0), judge_s6_modes_and_scales, label="1.0", expect_scale=1.0),
        "S6: 1.55 字型退回系統字型": mut(good_s6_155, lambda s: s[0].update(font=".AppleSystemUIFont"), judge_s6_modes_and_scales, label="1.55", expect_scale=1.55, expect_font=SARASA),
        "S6: 1.55 快照 scale 與 uiScale 不符": mut(good_s6_155, lambda s: s[0].update(scale=1.0), judge_s6_modes_and_scales, label="1.55", expect_scale=1.55, expect_font=SARASA),
        "S7: below 檔案欄按 → 跳去 chatInput": mut(good_s7, lambda s: s[2].update(firstResponderKind="chatInput"), judge_s7_movefocus_files),
        "S7: noAI 檔案欄按 → 跳去 run": mut(good_s7, lambda s: s[6].update(firstResponderKind="run"), judge_s7_movefocus_files),
    }
    leaks = [k for k, caught in mutations.items() if not caught]
    rec.check(f"[對照組] {len(mutations)} 種壞樣本變異全被判 FAIL", not leaks, f"漏網={leaks}")


# ---------- 主程式 ----------

def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] != "C522":
        print("用法：codelab-filebar-probe.py C522 <worktree 根目錄>", flush=True)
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
    base = TEMP_ROOT / f"codelab-filebar-{marker}"
    base.mkdir(parents=True, exist_ok=True)
    control_group(rec)

    state_dirs: list[pathlib.Path] = []
    suites: list[str] = []
    all_dump: dict[str, Any] = {}
    scenarios_ran = 0

    def prep_env(tag: str) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, str]:
        sd = base / f"state-{tag}"
        proj = base / f"proj-{tag}"
        out = base / f"out-{tag}"
        for d in (sd, proj, out):
            d.mkdir(parents=True, exist_ok=True)
        write_state(sd, proj, title=f"檔案欄-{tag}")
        state_dirs.append(sd)
        suite = psg.compute_test_suite_name(app, sd)
        suites.append(suite)
        return sd, proj, out, suite

    try:
        # ── S1：A1′＋Q2 寬＋A5′（demo.cpp/、外部 symlink、NFD）＋資料夾收合保留＋零額外檔 ──
        sd, proj, out, _ = prep_env("s1")
        outside = base / "outside-s1"
        outside.mkdir(parents=True, exist_ok=True)
        (outside / "secret.cpp").write_text("// outside\n", encoding="utf-8")

        now = time.time()
        f_a = proj / "a.cpp"
        f_b = proj / "b.py"
        f_nfd = proj / "cafe\u0301.cpp"
        (proj / "sub_a").mkdir()
        (proj / "sub_b").mkdir()
        (proj / "empty_dir").mkdir()
        (proj / "demo.cpp").mkdir()
        f_y = proj / "sub_a" / "y.cpp"
        f_x = proj / "sub_b" / "x.cpp"
        f_a.write_text("int main(){return 0;}\n", encoding="utf-8")
        f_b.write_text("print('hi')\n", encoding="utf-8")
        f_nfd.write_text("int main(){return 1;}\n", encoding="utf-8")
        f_y.write_text("int main(){return 2;}\n", encoding="utf-8")
        f_x.write_text("int main(){return 3;}\n", encoding="utf-8")
        os.utime(f_a, (now, now))
        os.utime(f_b, (now - 10, now - 10))
        os.utime(f_nfd, (now - 20, now - 20))
        os.symlink(outside / "secret.cpp", proj / "escape.cpp")
        os.symlink(outside, proj / "escape_dir")

        tree_before = list_tree(proj)
        seq1 = "filebar|fbcollapsefolder=sub_a|fbrefresh|filebar"
        ok, rows, err = run_seq_instance(app, sd, out / "s1.ndjson", seq1)
        tree_after = list_tree(proj)
        all_dump["s1"] = rows
        expected_s1 = {"a.cpp", "b.py", unicodedata.normalize("NFC", "cafe\u0301.cpp"), "sub_a/y.cpp", "sub_b/x.cpp"}
        if ok and len(rows) == 4:
            scenarios_ran += 1
            bad = judge_s1_list_group_and_defaults(rows, expected_s1, tree_before == tree_after)
            rec.check("[S1] A1′/Q2/A5′ 全新展開無預設鍵＋渲染列==filePopup＋排除目錄與外部symlink＋NFD正規化＋零額外檔", not bad, "；".join(bad))
        else:
            rec.check("[S1] 檔案欄清單與分組（執行失敗）", False, err or f"行數={len(rows)}")

        # ── S2：A2′（<2s 換檔不丟字＋真實 F10＋四種反白還原路徑） ──
        sd, proj, out, _ = prep_env("s2a")
        now = time.time()
        (proj / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
        (proj / "b.py").write_text("print('F10_PROBE_OK')\n", encoding="utf-8")
        (proj / "c.cpp").write_text("int main(){return 9;}\n", encoding="utf-8")
        (proj / "big.txt").write_bytes(b"A" * (2 * 1024 * 1024 + 4096))
        (proj / "bin.txt").write_bytes(b"\x00\x80\xff\xfe\x80\xff\x81\x00\xfe\xff")
        os.utime(proj / "a.cpp", (now, now))
        os.utime(proj / "b.py", (now - 10, now - 10))
        os.utime(proj / "c.cpp", (now - 20, now - 20))
        os.utime(proj / "big.txt", (now - 30, now - 30))
        os.utime(proj / "bin.txt", (now - 40, now - 40))

        seq2a = "typetext=// FAST_UNSAVED_2S|fbclick=b.py|fbdisk=a.cpp|fbf10|fbclick=b.py|fbclick=big.txt|fbclick=bin.txt|fbclick=a.cpp|fbsave|typetext=// REENTRY_DIRTY|fbreentry=b.py;c.cpp"
        ok_a, rows_a, err_a = run_seq_instance(app, sd, out / "s2a.ndjson", seq2a, timeout=80.0)

        sd_c, proj_c, out_c, _ = prep_env("s2b")
        now = time.time()
        (proj_c / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
        (proj_c / "b.cpp").write_text("int main(){return 1;}\n", encoding="utf-8")
        os.utime(proj_c / "a.cpp", (now, now))
        os.utime(proj_c / "b.cpp", (now - 10, now - 10))
        seq2b = "typetext=// LOCAL_CONFLICT|fbextwrite=a.cpp;// EXTERNAL_CONFLICT\\n|fbclick=b.cpp"
        ok_b, rows_b, err_b = run_seq_instance(
            app, sd_c, out_c / "s2b.ndjson", seq2b,
            extra_args=["--codelab-conflict-answer", "cancel"],
            timeout=65.0,
        )
        all_dump["s2a"] = rows_a
        all_dump["s2b"] = rows_b
        if ok_a and len(rows_a) == 11 and ok_b and len(rows_b) == 3:
            scenarios_ran += 1
            bad = judge_s2_switch_f10_and_restore(rows_a, rows_b[2])
            rec.check("[S2] A2′ <2s 切檔即時 fbdisk 寫盤不丟字＋換檔只掃 1 次／存已列檔掃 0 次＋真實 F10＋四種反白還原", not bad, "；".join(bad))
        else:
            rec.check("[S2] 換檔與還原路徑（執行失敗）", False, f"2a=({err_a or len(rows_a)}) 2b=({err_b or len(rows_b)})")

        # ── S3：A3′（點到對照範本同一檔 → 對照自動關＋焦點在編輯器） ──
        sd, proj, out, _ = prep_env("s3")
        now = time.time()
        (proj / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
        (proj / "ref_tpl.cpp").write_text("// template\nint main(){return 42;}\n", encoding="utf-8")
        os.utime(proj / "a.cpp", (now, now))
        os.utime(proj / "ref_tpl.cpp", (now - 10, now - 10))
        seq3 = "refopen=ref_tpl.cpp|filebar|fbclick=ref_tpl.cpp"
        ok, rows, err = run_seq_instance(app, sd, out / "s3.ndjson", seq3)
        all_dump["s3"] = rows
        if ok and len(rows) == 3:
            scenarios_ran += 1
            bad = judge_s3_ref_autoclose(rows)
            rec.check("[S3] A3′ 點到對照範本同一檔→對照自動關且焦點在編輯器", not bad, "；".join(bad))
        else:
            rec.check("[S3] 對照同檔防呆（執行失敗）", False, err or f"行數={len(rows)}")

        # ── S4：A4′＋Q2 窄寬（正反兩趟窄收合不寫 appDefaults＋收合與寬度持久化重開保留） ──
        sd, proj, out, _ = prep_env("s4")
        (proj / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
        seq4a = "fbresize=300|fbresize=760|fbresize=300|fbresize=760|fbtoggle|fbresize=300|fbresize=760|fbtoggle|fbwidth=245|fbtoggle"
        ok_a, rows_a, err_a = run_seq_instance(app, sd, out / "s4a.ndjson", seq4a, timeout=70.0)
        ok_b, rows_b, err_b = (False, [], "跳過重開")
        if ok_a and len(rows_a) == 10:
            ok_b, rows_b, err_b = run_seq_instance(app, sd, out / "s4b.ndjson", "fbresize=760|fbtoggle", timeout=50.0)
        all_dump["s4a"] = rows_a
        all_dump["s4b"] = rows_b
        if ok_a and len(rows_a) == 10 and ok_b and len(rows_b) == 2:
            scenarios_ran += 1
            bad = judge_s4_narrow_and_persist(rows_a, rows_b)
            rec.check("[S4] A4′/Q2 窄收合正反兩趟不寫回 appDefaults＋收合與寬度 245 重開實例保留", not bad, "；".join(bad))
        else:
            rec.check("[S4] 窄收合與持久化（執行失敗）", False, f"4a=({err_a or len(rows_a)}) 4b=({err_b or len(rows_b)})")

        # ── S5：A5＋A5′（外部新增→重新整理／回前景出現；外部刪除→「檔案不見了」；2000 上限） ──
        sd, proj, out, _ = prep_env("s5a")
        now = time.time()
        (proj / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
        (proj / "gone.cpp").write_text("int main(){return 1;}\n", encoding="utf-8")
        os.utime(proj / "a.cpp", (now, now))
        os.utime(proj / "gone.cpp", (now - 10, now - 10))
        seq5a = "filebar|fbextwrite=ext_refresh.cpp;int main(){return 1;}\\n|filebar|fbrefresh|fbextwrite=ext_active.cpp;int main(){return 2;}\\n|fbactivate|fbextdel=gone.cpp|fbclick=gone.cpp"
        ok_a, rows_a, err_a = run_seq_instance(app, sd, out / "s5a.ndjson", seq5a, timeout=70.0)

        sd_cap, proj_cap, out_cap, _ = prep_env("s5b")
        for i in range(2005):
            (proj_cap / f"p_{i:04d}.cpp").write_bytes(b"")
        ok_cap, rows_cap, err_cap = run_seq_instance(app, sd_cap, out_cap / "s5b.ndjson", "filebar", timeout=65.0)
        all_dump["s5a"] = rows_a
        all_dump["s5b"] = rows_cap
        if ok_a and len(rows_a) == 8 and ok_cap and len(rows_cap) == 1:
            scenarios_ran += 1
            bad = judge_s5_external_and_cap(rows_a, rows_cap[0])
            rec.check("[S5] A5/A5′ 外部新增→重整與回前景出現＋已刪檔提示「檔案不見了」＋2000 筆上限截斷與提示", not bad, "；".join(bad))
        else:
            rec.check("[S5] 外部異動與 2000 上限（執行失敗）", False, f"5a=({err_a or len(rows_a)}) 5b=({err_cap or len(rows_cap)})")

        # ── S6：A6（4 種 Mode × 展開／收合 × uiScale 1.0 與 1.55＋Sarasa 不重疊、swap 不蓋檔案欄與工具列） ──
        s6_all_ran = True
        s6_errors: list[str] = []
        sarasa_installed = is_macos_font_installed(SARASA)
        if not sarasa_installed:
            print(f"  INFO：S6 本機未偵測到 {SARASA}，略過字型名稱比對（仍驗證 uiScale）", flush=True)
        for tag, scale_val, use_sarasa, lab_w in (("s100", 1.0, False, 820), ("s155", 1.55, True, 1180)):
            sd, proj, out, suite = prep_env(f"s6-{tag}")
            (proj / "a.py").write_text("import time\ntime.sleep(15)\n", encoding="utf-8")
            try:
                defaults_write(suite, "uiScale", "-float", str(scale_val))
                if use_sarasa:
                    defaults_write(suite, "interfaceFont", "-string", SARASA)
            except RuntimeError as exc:
                s6_all_ran = False
                s6_errors.append(str(exc))
                continue
            snaps = out / "snaps"
            snaps.mkdir(parents=True, exist_ok=True)
            seq6_steps = [
                "mode=1", f"fbresize={lab_w}", f"fbsnap={snaps}/m1_exp.png", "fbtoggle", f"fbsnap={snaps}/m1_col.png", "fbtoggle",
                "mode=2", f"fbresize={lab_w}", "runstart", f"fbsnap={snaps}/m2_exp.png", "fbtoggle", f"fbsnap={snaps}/m2_col.png", "fbtoggle", "stop",
                "mode=3", f"fbresize={lab_w}", f"fbsnap={snaps}/m3_exp.png", "fbtoggle", f"fbsnap={snaps}/m3_col.png", "fbtoggle",
                "mode=4", f"fbresize={lab_w}", f"fbsnap={snaps}/m4_exp.png", "fbtoggle", f"fbsnap={snaps}/m4_col.png",
            ]
            seq6 = "|".join(seq6_steps)
            ok6, rows6, err6 = run_seq_instance(app, sd, out / "s6.ndjson", seq6, timeout=100.0)
            all_dump[f"s6_{tag}"] = rows6
            if ok6 and len(rows6) == len(seq6_steps):
                snap_rows = [r for r in rows6 if isinstance(r, dict) and "snapPath" in r]
                expect_font = SARASA if (use_sarasa and sarasa_installed) else None
                bad6 = judge_s6_modes_and_scales(
                    snap_rows,
                    label=tag,
                    expect_scale=scale_val,
                    expect_font=expect_font,
                )
                s6_errors.extend(bad6)
            else:
                s6_all_ran = False
                s6_errors.append(f"s6-{tag} 失敗：{err6 or f'行數={len(rows6)}/{len(seq6_steps)}'}")
        if s6_all_ran:
            scenarios_ran += 1
        rec.check("[S6] A6 4 Mode×展開收合×1.0與1.55+Sarasa 不重疊且 swap 不蓋檔案欄與工具列（16 張截圖）", s6_all_ran and not s6_errors, "；".join(s6_errors))

        # ── S7：A7（⌃A＋方向鍵 moveFocus 在檔案欄焦點下先進編輯器，不跳過編輯器） ──
        sd, proj, out, _ = prep_env("s7")
        (proj / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
        seq7 = "mode=1|fbfocus|focusmove=l|focusmove=h|mode=4|fbfocus|focusmove=l"
        ok, rows, err = run_seq_instance(app, sd, out / "s7.ndjson", seq7)
        all_dump["s7"] = rows
        if ok and len(rows) == 7:
            scenarios_ran += 1
            bad = judge_s7_movefocus_files(rows)
            rec.check("[S7] A7 ⌃A＋方向鍵 moveFocus 在檔案欄焦點下先進編輯器（below／noAI）", not bad, "；".join(bad))
        else:
            rec.check("[S7] moveFocus 檔案欄站點（執行失敗）", False, err or f"行數={len(rows)}")

        rec.check("[總覽] 實際跑出結果的場景數 == 7（0 個場景跑成功＝FAIL）", scenarios_ran == 7 and scenarios_ran > 0, f"scenarios_ran={scenarios_ran}/7")
        (base / "reports.json").write_text(json.dumps(all_dump, ensure_ascii=False, indent=2), encoding="utf-8")
        psg.check_prod_state_untouched(rec.check, marker, state_dirs, label="C522")
    finally:
        for sd in state_dirs:
            stop_all(str(sd))
        for s in suites:
            try:
                psg.delete_suite_plist(s)
            except Exception:
                pass
        if os.environ.get("CODELAB_FILEBAR_KEEP") != "1":
            shutil.rmtree(base, ignore_errors=True)
        else:
            print(f"保留暫存：{base}", flush=True)

    print(f"  總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 0 if rec.failed == 0 and rec.total > 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
