#!/usr/bin/env python3
"""C519 原生考卷探針：CodeLab 工具列各寬度的收合級別、可見按鈕與不截斷（用 --codelab "秒:toolbar=<寬度>:<輸出檔>" 掛鉤）。

用法：
  EXAM_APP=/path/to/codenv-test.app python3 scripts/exam/codelab-toolbar-probe.py C519 <worktree 根目錄>

隔離：
  - 專屬 /private/tmp/codenv-test/codelab-toolbar-<UUID> 暫存 --state-dir 與暫存練習資料夾；不碰正式資料、不啟動正式 ~/Applications/codenv.app
  - 縮放／字型只寫進「測試專用 suite」（com.local.aiworkbench.test.<hash>），收尾刪掉；不碰正式偏好；defaults write 失敗必報錯
  - open -g -n … --background -NSAppSleepDisabled YES，不送真鍵盤、不 activate 視窗、不搶焦點
  - 結束後確認正式 state.json 找不到本次隨機標記（含對照組，見 prod_state_guard.py；不比 mtime）
  - 只對命令列吻合本次 --state-dir 的 PID 送 SIGTERM／SIGKILL

斷言（每個縮放／狀態組合 × 每個寬度）：
  A. 掛鉤有輸出、JSON 可解析、width 等於要求的寬度（0 個寬度跑成功＝FAIL）
  B. barLevel 介於 0..3；iconOnly == (barLevel>=1)；寬度越窄 barLevel 不會變小（單調）
  C. 無截斷：hasOverlap=false、hasOverflow=false；可見控制項寬高 > 0；檔案下拉寬 >= 48
  D. 執行鈕任何級別都可見、讀取真實 layer 背景色（閒置綠、執行中紅）；「更多（⋯）」在 barLevel>=2 可見、<2 隱藏
  E. barLevel>=2：版面鈕收進「⋯」（隱藏）；barLevel>=3：輸入、對照、返回程式碼、問 AI 也收進「⋯」（隱藏）；barLevel<2 版面鈕可見
  F. 「⋯」選單內容：barLevel>=2 含「版面」且打勾與目前模式一致；barLevel>=3 另含「輸入資料」「對照範例」及收進來的「返回程式碼」「問 AI」；檔案下拉含「新檔案…」
  G. 1.55＋Sarasa 斷言報告 font 確為 Sarasa（未退回系統字型）；另掃描 mode2＋有選取＋執行中（showBack/showAsk 同現）1600→240
  H. 整組寬度掃過後 barLevel 0 與 3 都出現過（最寬沒收、最窄全收），且 1.55＋Sarasa 的收合起點寬度 >= 1.0 的
對照組：把好報告改壞（重疊／截斷／寬度不符／級別反向／缺執行鈕／缺⋯鈕／假色／字型退回／檔案過窄／⋯選單缺項或打勾錯）全部要被判 FAIL。
"""

from __future__ import annotations

import json
import os
import pathlib
import re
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
WIDTHS = [1600, 1200, 1000, 900, 800, 700, 640, 560, 480, 420, 360, 300, 240]
MIN_FILE_WIDTH = 48.0
SARASA = "Sarasa-Term-TC-Regular"
SARASA_MONO = "Sarasa-Term-CL-Regular"
# (標籤, 縮放, 是否 Sarasa)
COMBOS = [("s100", 1.0, False), ("s155", 1.55, True)]
HEX_COLOR_RE = re.compile(r"^#([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})$")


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


# ---------- 判題（純函式，對照組也用它） ----------

def _classify_hex_color(hex_str: Any) -> str:
    if not isinstance(hex_str, str):
        return "none"
    m = HEX_COLOR_RE.match(hex_str.strip())
    if not m:
        return "none"
    r, g, b = (int(m.group(i), 16) / 255.0 for i in (1, 2, 3))
    if g >= 0.45 and g > r * 1.5 and g > b * 1.3:
        return "green"
    if r >= 0.65 and r > g * 1.5 and r > b * 1.5:
        return "red"
    return "other"


def judge_report(
    rep: dict[str, Any],
    width: int,
    *,
    expect_font: str | None = None,
    expect_running: bool = False,
    expect_mode_title: str | None = None,
    expect_show_back: bool | None = None,
    expect_show_ask: bool | None = None,
    min_file_width: float = MIN_FILE_WIDTH,
) -> list[str]:
    """回傳違反項目（空＝全過）。"""
    bad: list[str] = []
    if not isinstance(rep, dict) or not rep:
        return ["報告不是物件／空"]
    if abs(float(rep.get("width", -1)) - width) > 0.6:
        bad.append(f"width={rep.get('width')} != {width}")
    if expect_font:
        actual_font = str(rep.get("font") or "")
        if actual_font != expect_font:
            bad.append(f"字型退回系統字型（期望 {expect_font}，實際 {actual_font!r}）")

    lv = rep.get("barLevel")
    if not isinstance(lv, int) or not 0 <= lv <= 3:
        bad.append(f"barLevel 不合法：{lv}")
        return bad
    if rep.get("iconOnly") != (lv >= 1):
        bad.append(f"iconOnly={rep.get('iconOnly')} 與 barLevel={lv} 不一致")
    if rep.get("hasOverlap") is not False:
        bad.append("可見控制項重疊")
    if rep.get("hasOverflow") is not False:
        bad.append("可見控制項超出工具列左右界（截斷）")
    ctrls = {c.get("id"): c for c in rep.get("controls", []) if isinstance(c, dict)}
    for cid in (
        "codelab.run", "codelab.more", "codelab.mode", "codelab.input",
        "codelab.ref", "codelab.file", "codelab.check", "codelab.back", "codelab.ask",
    ):
        if cid not in ctrls:
            bad.append(f"缺控制項 {cid}")
    if bad and any(b.startswith("缺控制項") for b in bad):
        return bad
    for cid, c in ctrls.items():
        if not c.get("hidden"):
            fr = c.get("frame") or {}
            if not (fr.get("w", 0) > 0 and fr.get("h", 0) > 0):
                bad.append(f"{cid} 可見但寬或高 <= 0")

    def vis(cid: str) -> bool:
        return not ctrls[cid].get("hidden")

    if not vis("codelab.file"):
        bad.append("檔案下拉被隱藏")
    else:
        file_w = float((ctrls["codelab.file"].get("frame") or {}).get("w", 0))
        if file_w < min_file_width:
            bad.append(f"檔案下拉寬度 {file_w} < 最小可用寬度 {min_file_width}")

    if not vis("codelab.run"):
        bad.append("執行鈕被隱藏")
    run_state = rep.get("runState") or {}
    if bool(run_state.get("running")) != expect_running:
        bad.append(f"runState.running={run_state.get('running')} != {expect_running}")
    expected_color = "red" if expect_running else "green"
    actual_color = run_state.get("solidColor")
    layer_hex = run_state.get("layerBackgroundColor")
    layer_class = _classify_hex_color(layer_hex)
    if actual_color != expected_color:
        bad.append(f"執行鈕真實色不是{('紅色（執行中）' if expect_running else '綠色（閒置時）')}：solidColor={actual_color!r}")
    if layer_class != expected_color:
        bad.append(f"執行鈕 layer 背景色不符（期望 {expected_color}，實際 layerBackgroundColor={layer_hex!r} → {layer_class}）")

    show_back = rep.get("showBack") if expect_show_back is None else expect_show_back
    show_ask = rep.get("showAsk") if expect_show_ask is None else expect_show_ask
    if expect_show_back is not None and bool(rep.get("showBack")) != expect_show_back:
        bad.append(f"showBack={rep.get('showBack')} != {expect_show_back}")
    if expect_show_ask is not None and bool(rep.get("showAsk")) != expect_show_ask:
        bad.append(f"showAsk={rep.get('showAsk')} != {expect_show_ask}")

    if (lv >= 2) != vis("codelab.more"):
        bad.append(f"「⋯」可見性與 barLevel={lv} 不符（vis={vis('codelab.more')}）")
    if lv >= 2 and vis("codelab.mode"):
        bad.append("barLevel>=2 版面鈕應收進「⋯」")
    if lv < 2 and not vis("codelab.mode"):
        bad.append("barLevel<2 版面鈕應可見")
    if lv >= 3 and (vis("codelab.input") or vis("codelab.ref")):
        bad.append("barLevel>=3 輸入／對照應收進「⋯」")
    if lv < 3 and not (vis("codelab.input") and vis("codelab.ref")):
        bad.append("barLevel<3 輸入／對照應可見")
    if lv >= 3:
        if vis("codelab.back"):
            bad.append("barLevel>=3 返回程式碼應收進「⋯」")
        if vis("codelab.ask"):
            bad.append("barLevel>=3 問 AI 應收進「⋯」")
    else:
        if show_back is not None and vis("codelab.back") != bool(show_back):
            bad.append(f"barLevel<3 返回程式碼可見性與 showBack={show_back} 不符")
        if show_ask is not None and vis("codelab.ask") != bool(show_ask):
            bad.append(f"barLevel<3 問 AI 可見性與 showAsk={show_ask} 不符")

    if lv >= 2:
        more_items = rep.get("moreMenuItems") or []
        if not more_items:
            bad.append("barLevel>=2 但「⋯」選單是空的")
        else:
            by_title = {
                str(it.get("title")): it
                for it in more_items
                if isinstance(it, dict) and it.get("title") != "---"
            }
            mode_item = by_title.get("版面")
            if not mode_item:
                bad.append("「⋯」選單缺「版面」")
            else:
                mode_sub = mode_item.get("items") or []
                checked = [str(s.get("title")) for s in mode_sub if isinstance(s, dict) and s.get("checked")]
                target_mode = expect_mode_title or rep.get("modeTitle")
                if len(checked) != 1:
                    bad.append(f"「⋯」→「版面」打勾數量不為 1：{checked}")
                elif target_mode and checked[0] != target_mode:
                    bad.append(f"「⋯」→「版面」打勾與目前模式不符（期望 {target_mode}，實際 {checked[0]}）")
            if lv >= 3:
                input_item = by_title.get("輸入資料")
                if not input_item or not (input_item.get("items") or []):
                    bad.append("barLevel>=3 「⋯」選單缺「輸入資料」或其子選單為空")
                ref_item = by_title.get("對照範例")
                if not ref_item or not (ref_item.get("items") or []):
                    bad.append("barLevel>=3 「⋯」選單缺「對照範例」或其子選單為空")
                if show_back and "返回程式碼" not in by_title:
                    bad.append("barLevel>=3 showBack=true 但「⋯」選單缺「返回程式碼」")
                if show_ask and "問 AI" not in by_title:
                    bad.append("barLevel>=3 showAsk=true 但「⋯」選單缺「問 AI」")

    if not any("新檔案" in str(t) for t in rep.get("filePopupItems", [])):
        bad.append("檔案下拉缺「新檔案…」")
    return bad


def judge_sweep(reports: dict[int, dict[str, Any]]) -> list[str]:
    bad: list[str] = []
    ws = sorted(reports, reverse=True)
    prev = -1
    for w in ws:
        lv = reports[w].get("barLevel", -1)
        if lv < prev:
            bad.append(f"非單調：寬度 {w} 的 barLevel={lv} 小於更寬者的 {prev}")
        prev = max(prev, lv)
    levels = {reports[w].get("barLevel") for w in ws}
    if 0 not in levels:
        bad.append("整組寬度沒有出現 barLevel 0（最寬也收了）")
    if 3 not in levels:
        bad.append("整組寬度沒有出現 barLevel 3（最窄也沒收完）")
    return bad


def first_collapse_width(reports: dict[int, dict[str, Any]]) -> int:
    """最寬的、已經收合（barLevel>=1）的寬度；從來沒收＝0。"""
    hits = [w for w, r in reports.items() if r.get("barLevel", 0) >= 1]
    return max(hits) if hits else 0


# ---------- 啟動／程序 ----------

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
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and find_pids(state_dir):
        time.sleep(0.2)
    for pid in find_pids(state_dir):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass


def write_state(state_dir: pathlib.Path, proj_dir: pathlib.Path) -> None:
    gid, pid, cid = (str(uuid.uuid4()).upper() for _ in range(3))
    state = {
        "projects": [{"id": pid, "name": proj_dir.name, "path": str(proj_dir), "expanded": True, "groupID": gid}],
        "groups": [{"id": gid, "name": "程式碼學習專區", "expanded": True, "archiveOpen": False}],
        "conversations": [{"id": cid, "projectID": pid, "groupID": gid, "title": "工具列測試", "claudeSession": cid,
                           "createdAt": 1000, "lastOpened": 1000, "renamed": True}],
        "selected": cid,
    }
    state_dir.mkdir(parents=True, exist_ok=True)
    (state_dir / "state.json").write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")


def launch(app: pathlib.Path, state_dir: pathlib.Path, extra: list[str]) -> tuple[bool, str]:
    cmd = ["/usr/bin/open", "-g", "-n", str(app), "--args", "--state-dir", str(state_dir), "--background",
           "-NSAppSleepDisabled", "YES", *extra]
    p = subprocess.run(cmd, capture_output=True, text=True, check=False)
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


# ---------- 對照組 ----------

def good_report(
    width: int,
    level: int,
    *,
    running: bool = False,
    font: str = SARASA,
    mode_title: str = "上下分",
    show_back: bool = False,
    show_ask: bool = False,
) -> dict[str, Any]:
    def c(i: str, hidden: bool = False, w: float = 40.0) -> dict[str, Any]:
        return {"id": i, "hidden": hidden, "title": i, "frame": {"x": 1, "y": 1, "w": w, "h": 24}}

    more_items: list[dict[str, Any]] = []
    if level >= 2:
        if level >= 3:
            if show_back:
                more_items.append({"title": "返回程式碼", "checked": False})
            if show_ask:
                more_items.append({"title": "問 AI", "checked": False})
            if show_back or show_ask:
                more_items.append({"title": "---", "checked": False})
            more_items.append({
                "title": "輸入資料",
                "checked": False,
                "items": [{"title": "自己打字（在執行結果裡輸入）", "checked": True}],
            })
            more_items.append({
                "title": "對照範例",
                "checked": False,
                "items": [{"title": "關閉對照", "checked": True}],
            })
        more_items.append({
            "title": "版面",
            "checked": False,
            "items": [
                {"title": t, "checked": t == mode_title}
                for t in ("上下分", "F10 換畫面", "F10 開視窗", "不用 AI")
            ],
        })

    return {
        "width": width,
        "scale": 1.55 if font == SARASA else 1.0,
        "font": font,
        "barLevel": level,
        "iconOnly": level >= 1,
        "modeTitle": mode_title,
        "showBack": show_back,
        "showAsk": show_ask,
        "runState": {
            "running": running,
            "title": "■" if running else "▶",
            "fullTitle": "停止" if running else "執行 F10",
            "solidColor": "red" if running else "green",
            "layerBackgroundColor": "#D13838" if running else "#248F45",
        },
        "refBorderActive": False,
        "hasOverlap": False,
        "hasOverflow": False,
        "rightmostId": "codelab.more" if level >= 2 else "codelab.mode",
        "controls": [
            c("codelab.file", False, 100.0),
            c("codelab.run", False, 55.0),
            c("codelab.check", False, 55.0),
            c("codelab.back", (not show_back) or level >= 3, 55.0),
            c("codelab.input", level >= 3, 75.0),
            c("codelab.ref", level >= 3, 75.0),
            c("codelab.ask", (not show_ask) or level >= 3, 55.0),
            c("codelab.mode", level >= 2, 75.0),
            c("codelab.more", level < 2, 56.0),
        ],
        "filePopupItems": ["a.cpp", "---", "新檔案…"],
        "moreMenuItems": more_items,
    }


def control_group(rec: Recorder) -> None:
    good_ok = all(
        not judge_report(good_report(w, lv), w, expect_font=SARASA, expect_mode_title="上下分")
        for w, lv in [(1600, 0), (700, 1), (500, 2), (300, 3)]
    )
    rec.check("[對照組] 四個級別的好樣本全部判過", good_ok)

    good_running_ok = all(
        not judge_report(
            good_report(w, lv, running=True, mode_title="F10 換畫面", show_back=True, show_ask=True),
            w,
            expect_font=SARASA,
            expect_running=True,
            expect_mode_title="F10 換畫面",
            expect_show_back=True,
            expect_show_ask=True,
        )
        for w, lv in [(1600, 0), (700, 1), (660, 2), (240, 3)]
    )
    rec.check("[對照組] 執行中（紅）＋mode2＋showBack/showAsk 四級好樣本全判過", good_running_ok)

    def mutate(
        fn: Callable[[dict[str, Any]], None],
        w: int = 500,
        lv: int = 2,
        *,
        running: bool = False,
        show_back: bool = False,
        show_ask: bool = False,
        expect_font: str | None = SARASA,
    ) -> list[str]:
        r = good_report(w, lv, running=running, show_back=show_back, show_ask=show_ask)
        fn(r)
        return judge_report(
            r,
            w,
            expect_font=expect_font,
            expect_running=running,
            expect_mode_title="上下分",
            expect_show_back=show_back,
            expect_show_ask=show_ask,
        )

    def hide(cid: str, val: bool) -> Callable[[dict[str, Any]], None]:
        def f(r: dict[str, Any]) -> None:
            for c in r["controls"]:
                if c["id"] == cid:
                    c["hidden"] = val
        return f

    cases: dict[str, list[str]] = {
        "重疊": mutate(lambda r: r.update(hasOverlap=True)),
        "截斷（超出界）": mutate(lambda r: r.update(hasOverflow=True)),
        "寬度不符": mutate(lambda r: r.update(width=999)),
        "iconOnly 與級別不一致": mutate(lambda r: r.update(iconOnly=False)),
        "執行鈕被隱藏": mutate(hide("codelab.run", True)),
        "級別>=2 卻沒有「⋯」": mutate(hide("codelab.more", True)),
        "級別>=2 版面鈕沒收": mutate(hide("codelab.mode", False)),
        "執行鈕不是綠色（閒置時）": mutate(lambda r: r["runState"].update(solidColor="red", layerBackgroundColor="#D13838")),
        "假造 solidColor 但真實 layer 色為灰": mutate(lambda r: r["runState"].update(layerBackgroundColor="#808080")),
        "執行中卻仍是綠色": mutate(lambda r: r["runState"].update(solidColor="green", layerBackgroundColor="#248F45"), running=True),
        "「⋯」選單是空的": mutate(lambda r: r.update(moreMenuItems=[])),
        "「⋯」版面打勾與模式不符": mutate(lambda r: r["moreMenuItems"][-1].update(items=[{"title": "不用 AI", "checked": True}])),
        "level 3 缺輸入資料／對照範例": mutate(lambda r: r.update(moreMenuItems=[r["moreMenuItems"][-1]]), w=300, lv=3),
        "level 3 showBack/showAsk 缺返回程式碼／問 AI": mutate(
            lambda r: r.update(moreMenuItems=[m for m in r["moreMenuItems"] if m.get("title") not in ("返回程式碼", "問 AI")]),
            w=240, lv=3, show_back=True, show_ask=True,
        ),
        "檔案下拉過窄（<48）": mutate(lambda r: [c["frame"].update(w=40) for c in r["controls"] if c["id"] == "codelab.file"]),
        "檔案下拉缺新檔案": mutate(lambda r: r.update(filePopupItems=["a.cpp"])),
        "缺執行鈕": mutate(lambda r: r.update(controls=[c for c in r["controls"] if c["id"] != "codelab.run"])),
        "可見控制項寬度 0": mutate(lambda r: [c["frame"].update(w=0) for c in r["controls"] if c["id"] == "codelab.run"]),
    }
    rejected = {k: bool(v) for k, v in cases.items()}
    rec.check(f"[對照組] {len(cases)} 種壞報告全被判 FAIL", all(rejected.values()), f"漏網={[k for k, v in rejected.items() if not v]}")

    fallback_errs = mutate(lambda r: r.update(font=".AppleSystemUIFont"), expect_font=SARASA)
    rec.check(
        "[對照組] Sarasa 退回系統字型時明確回報「字型退回系統字型」",
        any("字型退回系統字型" in e for e in fallback_errs),
        f"errs={fallback_errs}",
    )

    rev = {1600: good_report(1600, 2), 300: good_report(300, 0)}
    rec.check("[對照組] 級別反向（窄的反而比寬的小）被判非單調", bool(judge_sweep(rev)))
    only0 = {w: good_report(w, 0) for w in (1600, 300)}
    rec.check("[對照組] 掃完都沒收合（沒有級別 3）被判 FAIL", bool(judge_sweep(only0)))
    ok_sweep = {1600: good_report(1600, 0), 700: good_report(700, 1), 500: good_report(500, 2), 300: good_report(300, 3)}
    rec.check("[對照組] 好的整組掃描判過", not judge_sweep(ok_sweep))


# ---------- 主程式 ----------

def _parse_report_file(path: pathlib.Path) -> dict[str, Any]:
    raw = path.read_text(encoding="utf-8").strip() if path.exists() else ""
    try:
        obj = json.loads(raw)
        return obj if isinstance(obj, dict) else {}
    except json.JSONDecodeError:
        return {}


def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] != "C519":
        print("用法：codelab-toolbar-probe.py C519 <worktree 根目錄>", flush=True)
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
    base = TEMP_ROOT / f"codelab-toolbar-{marker}"
    base.mkdir(parents=True, exist_ok=True)
    control_group(rec)

    state_dirs: list[pathlib.Path] = []
    suites: list[str] = []
    all_reports: dict[str, dict[int, dict[str, Any]]] = {}
    try:
        # 1) 既有兩組閒置掃描（1.0 與 1.55＋Sarasa）
        for tag, scale, sarasa in COMBOS:
            sd = base / f"state-{tag}"
            proj = base / f"proj-{tag}"
            out = base / f"out-{tag}"
            for d in (sd, proj, out):
                d.mkdir(parents=True, exist_ok=True)
            (proj / "a.cpp").write_text("int main(){return 0;}\n", encoding="utf-8")
            write_state(sd, proj)
            state_dirs.append(sd)
            suite = psg.compute_test_suite_name(app, sd)
            suites.append(suite)
            try:
                defaults_write(suite, "uiScale", "-float", str(scale))
                if sarasa:
                    defaults_write(suite, "interfaceFont", "-string", SARASA)
                    defaults_write(suite, "fontName", "-string", SARASA_MONO)
                    defaults_write(suite, "fontSize", "-float", "20")
            except RuntimeError as exc:
                rec.check(f"[{tag}] defaults write 寫入測試偏好", False, str(exc))
                continue

            outs = {w: out / f"w{w}.json" for w in WIDTHS}
            args: list[str] = []
            t = 6.0
            for w in WIDTHS:
                args += ["--codelab", f"{t:.1f}:toolbar={w}:{outs[w]}"]
                t += 0.8
            ok, err = launch(app, sd, args)
            if not ok:
                rec.check(f"[{tag}] 啟動測試實例", False, err)
                continue
            missing = wait_files(list(outs.values()), 60.0)
            rec.check(f"[{tag}] {len(WIDTHS)} 個寬度全部有輸出（掛鉤存在且 CodeLab 有掛上）", not missing, f"缺={missing}")
            reports = {w: _parse_report_file(f) for w, f in outs.items()}
            ran = sum(1 for r in reports.values() if r)
            rec.check(f"[{tag}] 實際解析出報告的寬度數 > 0（0 個算失敗）", ran == len(WIDTHS), f"{ran}/{len(WIDTHS)}")
            for w in WIDTHS:
                bad = judge_report(
                    reports[w],
                    w,
                    expect_font=SARASA if sarasa else None,
                    expect_running=False,
                    expect_mode_title="上下分",
                    expect_show_back=False,
                    expect_show_ask=False,
                )
                lv = reports[w].get("barLevel", "?")
                rec.check(f"[{tag}] 寬度 {w}：級別 {lv}，無重疊／截斷、按鈕與真實色／選單符合", not bad, "；".join(bad))
            sweep_bad = judge_sweep({w: r for w, r in reports.items() if r})
            rec.check(f"[{tag}] 掃描：單調、級別 0 與 3 都出現", not sweep_bad, "；".join(sweep_bad))
            all_reports[tag] = reports
            stop_all(str(sd))

        # 2) 新增掃描組：1.55＋Sarasa＋mode2（F10 換畫面）＋編輯器有選取＋執行中（showBack & showAsk 同現＋執行中實心紅）
        tag = "s155_m2"
        sd = base / f"state-{tag}"
        proj = base / f"proj-{tag}"
        out = base / f"out-{tag}"
        for d in (sd, proj, out):
            d.mkdir(parents=True, exist_ok=True)
        (proj / "a.py").write_text("import time\ntime.sleep(45)\n", encoding="utf-8")
        write_state(sd, proj)
        state_dirs.append(sd)
        suite = psg.compute_test_suite_name(app, sd)
        suites.append(suite)
        prefs_ok = True
        try:
            defaults_write(suite, "uiScale", "-float", "1.55")
            defaults_write(suite, "interfaceFont", "-string", SARASA)
            defaults_write(suite, "fontName", "-string", SARASA_MONO)
            defaults_write(suite, "fontSize", "-float", "20")
        except RuntimeError as exc:
            rec.check(f"[{tag}] defaults write 寫入測試偏好", False, str(exc))
            prefs_ok = False

        if prefs_ok:
            setup_mode2 = out / "setup_mode2.txt"
            setup_select = out / "setup_select.txt"
            setup_run = out / "setup_run.txt"
            setup_stop = out / "setup_stop.txt"
            after_stop = out / "after_stop.json"
            outs_m2 = {w: out / f"w{w}.json" for w in WIDTHS}
            args_m2: list[str] = [
                "--codelab", f"6.0:mode2:{setup_mode2}",
                "--codelab", f"7.0:select=import:{setup_select}",
                "--codelab", f"8.0:runstart:{setup_run}",
            ]
            t = 10.5
            for w in WIDTHS:
                args_m2 += ["--codelab", f"{t:.1f}:toolbar={w}:{outs_m2[w]}"]
                t += 0.7
            args_m2 += [
                "--codelab", f"{t + 0.6:.1f}:stop:{setup_stop}",
                # 停止收尾最長 1.5 秒（CodeRunner.settleAfterStop 保底），取樣要晚於 stop 之後 >1.5 秒，留餘裕
                "--codelab", f"{t + 3.2:.1f}:toolbar=1200:{after_stop}",
            ]
            ok, err = launch(app, sd, args_m2)
            if not ok:
                rec.check(f"[{tag}] 啟動測試實例", False, err)
            else:
                expected_files = [setup_mode2, setup_select, setup_run, *outs_m2.values(), setup_stop, after_stop]
                missing = wait_files(expected_files, 75.0)
                rec.check(f"[{tag}] mode2＋選取＋執行中 {len(WIDTHS)} 個寬度與前置／收尾掛鉤全有輸出", not missing, f"缺={missing}")
                reports_m2 = {w: _parse_report_file(f) for w, f in outs_m2.items()}
                ran_m2 = sum(1 for r in reports_m2.values() if r)
                rec.check(f"[{tag}] 實際解析出報告的寬度數 > 0", ran_m2 == len(WIDTHS), f"{ran_m2}/{len(WIDTHS)}")
                for w in WIDTHS:
                    bad = judge_report(
                        reports_m2[w],
                        w,
                        expect_font=SARASA,
                        expect_running=True,
                        expect_mode_title="F10 換畫面",
                        expect_show_back=True,
                        expect_show_ask=True,
                    )
                    lv = reports_m2[w].get("barLevel", "?")
                    rec.check(f"[{tag}] 寬度 {w}：級別 {lv}，執行中紅＋showBack/showAsk＋不超界／檔案寬>=48", not bad, "；".join(bad))
                sweep_bad_m2 = judge_sweep({w: r for w, r in reports_m2.items() if r})
                rec.check(f"[{tag}] 掃描：單調、級別 0 與 3 都出現", not sweep_bad_m2, "；".join(sweep_bad_m2))
                after_rep = _parse_report_file(after_stop)
                after_bad = judge_report(
                    after_rep,
                    1200,
                    expect_font=SARASA,
                    expect_running=False,
                    expect_mode_title="F10 換畫面",
                    expect_show_back=True,
                    expect_show_ask=True,
                )
                rec.check(f"[{tag}] 停止後執行鈕真實 layer 背景色恢復為綠色", not after_bad, "；".join(after_bad))
                all_reports[tag] = reports_m2
            stop_all(str(sd))

        if "s100" in all_reports and "s155" in all_reports:
            a = first_collapse_width(all_reports["s100"])
            b = first_collapse_width(all_reports["s155"])
            rec.check("[比較] 1.55＋Sarasa 比 1.0 更早（寬度更大時）開始收合", b >= a and b > 0,
                      f"1.0 起收寬度={a}，1.55 起收寬度={b}")
        (base / "reports.json").write_text(json.dumps({k: {str(w): r for w, r in v.items()} for k, v in all_reports.items()},
                                                      ensure_ascii=False), encoding="utf-8")
        psg.check_prod_state_untouched(rec.check, marker, state_dirs, label="C519")
    finally:
        for sd in state_dirs:
            stop_all(str(sd))
        for s in suites:
            try:
                psg.delete_suite_plist(s)
            except Exception:
                pass
        if os.environ.get("CODELAB_TOOLBAR_KEEP") != "1":
            shutil.rmtree(base, ignore_errors=True)
        else:
            print(f"保留暫存：{base}", flush=True)

    print(f"  總計：{rec.total} 項，失敗 {rec.failed} 項", flush=True)
    return 0 if rec.failed == 0 and rec.total > 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
