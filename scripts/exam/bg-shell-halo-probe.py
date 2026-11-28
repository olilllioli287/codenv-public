#!/usr/bin/env python3
"""C593 原生黑箱探針：右欄背景 shell 光環脈動、時間進度條（0.50／0.90／1.00 與 ≥90% 變橘）、列高零位移與閒置格無光環。

全程以 --state-dir 隔離暫存目錄、--background --test-screen ipad --test-hidden -NSAppSleepDisabled YES 啟動，
絕不讀寫 ~/Library/Application Support/codenv/、~/.claude/ 或鑰匙圈，結束後確認零殘留行程。
"""
from __future__ import annotations

import json
import os
import pathlib
import signal
import struct
import subprocess
import sys
import time
import zlib


def check(label: str, passed: bool, detail: str = "") -> bool:
    status = "通過" if passed else "失敗"
    suffix = f"（{detail}）" if detail else ""
    print(f"  {status}：{label}{suffix}", flush=True)
    return passed


def read_ps_rows() -> list[tuple[int, int, str]]:
    """嚴格 fail-closed 讀取行程表：ps 失敗、逾時或空輸出（連自己都看不到）一律拋出 RuntimeError，不靜默回空列表。"""
    try:
        proc = subprocess.run(
            ["/bin/ps", "-axww", "-o", "pid=,ppid=,command="],
            capture_output=True,
            timeout=10,
            env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
        )
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"ps 執行失敗：{exc}") from exc
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"ps 回傳非零（{proc.returncode}）：{err}")
    text = proc.stdout.decode("utf-8", errors="replace")
    rows: list[tuple[int, int, str]] = []
    for line in text.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 3:
            continue
        try:
            rows.append((int(parts[0]), int(parts[1]), parts[2]))
        except ValueError:
            continue
    self_pid = os.getpid()
    if not rows or not any(pid == self_pid for pid, _ppid, _cmd in rows):
        raise RuntimeError(f"ps 輸出異常（總筆數={len(rows)}，缺少自身 pid={self_pid}）")
    return rows


def find_temp_pids(temp_root: pathlib.Path) -> list[int]:
    needle = str(temp_root)
    rows = read_ps_rows()
    return [
        pid
        for pid, _ppid, cmd in rows
        if needle in cmd
        and "bg-shell-halo-probe.py" not in cmd
        and "native.sh" not in cmd
    ]


def stop_temp_procs(temp_root: pathlib.Path, known_pids: set[int] | None = None) -> tuple[list[int], str | None]:
    ps_err: str | None = None
    try:
        pids = set(find_temp_pids(temp_root))
    except RuntimeError as exc:
        ps_err = str(exc)
        pids = set(known_pids or ())
    if known_pids:
        pids.update(known_pids)
    for pid in sorted(pids):
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 6.0
    while time.monotonic() < deadline:
        try:
            if not find_temp_pids(temp_root):
                break
        except RuntimeError as exc:
            ps_err = ps_err or str(exc)
            break
        time.sleep(0.2)
    try:
        rem = find_temp_pids(temp_root)
    except RuntimeError as exc:
        ps_err = ps_err or str(exc)
        rem = []
    for pid in rem:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    if rem:
        time.sleep(0.3)
    try:
        final_rem = find_temp_pids(temp_root)
    except RuntimeError as exc:
        ps_err = ps_err or str(exc)
        final_rem = []
    return final_rem, ps_err


def read_png_rgb(path: pathlib.Path) -> tuple[int, int, int, bytearray]:
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"非合法 PNG：{path}")
    pos = 8
    w = h = bd = ct = 0
    idat = bytearray()
    while pos < len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    if bd != 8 or ct not in (2, 6):
        raise ValueError(f"不支援的 PNG 格式：bitDepth={bd} colorType={ct}")
    bpp = 4 if ct == 6 else 3
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    recon = bytearray(h * stride)

    def paeth(a: int, b: int, c: int) -> int:
        p = a + b - c
        pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
        if pa <= pb and pa <= pc:
            return a
        return b if pb <= pc else c

    i = 0
    for y in range(h):
        ftype = raw[i]
        i += 1
        row_start = y * stride
        prev_start = (y - 1) * stride
        for x in range(stride):
            val = raw[i]
            i += 1
            a = recon[row_start + x - bpp] if x >= bpp else 0
            b = recon[prev_start + x] if y > 0 else 0
            c = recon[prev_start + x - bpp] if (x >= bpp and y > 0) else 0
            if ftype == 0:
                r = val
            elif ftype == 1:
                r = (val + a) & 0xFF
            elif ftype == 2:
                r = (val + b) & 0xFF
            elif ftype == 3:
                r = (val + ((a + b) >> 1)) & 0xFF
            elif ftype == 4:
                r = (val + paeth(a, b, c)) & 0xFF
            else:
                raise ValueError(f"未知 PNG filter：{ftype}")
            recon[row_start + x] = r
    return w, h, bpp, recon


def rect_pixels(
    w: int, h: int, bpp: int, buf: bytearray, rect_pt: list[float], scale: float
) -> list[tuple[int, int, int]]:
    x0 = max(0, int(round(rect_pt[0] * scale)))
    y0 = max(0, int(round(rect_pt[1] * scale)))
    x1 = min(w, int(round((rect_pt[0] + rect_pt[2]) * scale)))
    y1 = min(h, int(round((rect_pt[1] + rect_pt[3]) * scale)))
    pixels: list[tuple[int, int, int]] = []
    for y in range(y0, y1):
        base = y * w * bpp
        for x in range(x0, x1):
            idx = base + x * bpp
            pixels.append((buf[idx], buf[idx + 1], buf[idx + 2]))
    return pixels


def run_lang_suite(
    app: pathlib.Path,
    work_dir: pathlib.Path,
    lang: str,
    expected_labels: list[str],
) -> bool:
    ok = True
    case_dir = work_dir / f"c593-{lang}"
    state = case_dir / "state"
    (state / "compact-state").mkdir(parents=True, exist_ok=True)
    (state / ".claude").mkdir(parents=True, exist_ok=True)
    proj = case_dir / "proj"
    proj.mkdir(parents=True, exist_ok=True)

    fake_agy = case_dir / "fake-agy"
    fake_agy.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_agy.chmod(0o755)
    fake_claude = case_dir / "fake-claude"
    fake_claude.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_claude.chmod(0o755)

    idle1, idle2, meta_idle = case_dir / "idle1.png", case_dir / "idle2.png", case_dir / "meta-idle.json"
    act1, act2, meta_act = case_dir / "act1.png", case_dir / "act2.png", case_dir / "meta-act.json"
    clr1, clr2, meta_clr = case_dir / "clr1.png", case_dir / "clr2.png", case_dir / "meta-clr.json"

    env = os.environ.copy()
    env["CODENV_COMPACT_DIR"] = str(state / "compact-state")
    env["CODENV_POOL_USAGE_FILE"] = str(state / "pool-usage.json")

    cmd = [
        "open", "-g", "-n", str(app), "--args",
        "--state-dir", str(state),
        "--background", "--test-screen", "ipad", "--test-hidden",
        "-NSAppSleepDisabled", "YES",
        "-ApplePersistenceIgnoreState", "YES",
        "-interfaceFont", "",
        "--lang", lang,
        "--claude-home", str(state / ".claude"),
        "--agy-bin", str(fake_agy),
        "--chat-claude", str(fake_claude),
        "--new-conv-at", f"0.8:{proj}",
        # 階段 1：純閒置格（尚未注入背景 shell）
        "--render-activity-pair", f"1.5:0.5:{idle1}:{idle2}:{meta_idle}",
        # 階段 2：注入 3 筆假背景 shell（50% 綠、90% 外部 agy 橘、133% 夾 100% 橘）
        "--fake-bg-shell", "2.6:900/1800000,1620/1800000/agy,2400/1800000/sleep 999",
        "--render-activity-pair", f"3.4:0.5:{act1}:{act2}:{meta_act}",
        # 階段 3：清除背景 shell，光環必須停止並歸零
        "--fake-bg-shell", "4.8:clear",
        "--render-activity-pair", f"5.6:0.5:{clr1}:{clr2}:{meta_clr}",
    ]

    t0 = time.time()
    observed_pids: set[int] = set()
    ps_poll_err: str | None = None
    try:
        subprocess.run(cmd, env=env, check=True)
        deadline = time.monotonic() + 30.0
        while time.monotonic() < deadline:
            try:
                observed_pids.update(find_temp_pids(case_dir))
            except RuntimeError as exc:
                ps_poll_err = ps_poll_err or str(exc)
            if meta_idle.exists() and meta_act.exists() and meta_clr.exists():
                break
            time.sleep(0.25)
    finally:
        leftover, stop_ps_err = stop_temp_procs(case_dir, observed_pids)
    t1 = time.time()

    ps_err = ps_poll_err or stop_ps_err
    ok &= check(
        f"[{lang}] 行程表讀取成功且測試實例結束後零殘留行程",
        ps_err is None and not leftover,
        f"ps_err={ps_err} leftover={leftover}",
    )
    if not (meta_idle.exists() and meta_act.exists() and meta_clr.exists()):
        ok &= check(
            f"[{lang}] 三組 --render-activity-pair 輸出均存在",
            False,
            f"idle={meta_idle.exists()} act={meta_act.exists()} clr={meta_clr.exists()}",
        )
        return False

    m_idle = json.loads(meta_idle.read_text(encoding="utf-8"))
    m_act = json.loads(meta_act.read_text(encoding="utf-8"))
    m_clr = json.loads(meta_clr.read_text(encoding="utf-8"))

    # 1) 驗證閒置格（階段 1）：無光環、無脈動、雙圖位元組一致
    ok &= check(
        f"[{lang}] 閒置格無光環且未啟動 PulseClock",
        m_idle["frame1"].get("writeOK") is True
        and m_idle["frame2"].get("writeOK") is True
        and m_idle["frame1"].get("items") == []
        and m_idle["frame1"].get("pulseUsers") == 0
        and m_idle["frame1"].get("pulseRunning") is False
        and idle1.read_bytes() == idle2.read_bytes(),
        f"users={m_idle['frame1'].get('pulseUsers')} running={m_idle['frame1'].get('pulseRunning')}",
    )

    # 2) 驗證當次產出 metadata（pid / capturedAt / phase 推進 / afterClose 歸零）
    act_pid = m_act.get("pid")
    act_ts = m_act.get("capturedAt")
    ok &= check(
        f"[{lang}] meta.json 含本次實例 pid 與時間戳",
        isinstance(act_pid, int)
        and bool(observed_pids)
        and act_pid in observed_pids
        and isinstance(act_ts, (int, float))
        and (t0 - 1.0 <= act_ts <= t1 + 1.0),
        f"pid={act_pid} observed={sorted(observed_pids)} capturedAt={act_ts}",
    )
    ok &= check(
        f"[{lang}] 0.5 秒雙幀寫檔成功、PulseClock 推進且關閉後歸零",
        m_act["frame1"].get("writeOK") is True
        and m_act["frame2"].get("writeOK") is True
        and m_act["frame1"].get("pulseRunning") is True
        and (m_act["frame1"].get("pulseUsers") or 0) >= 3
        and m_act["frame1"].get("phase") != m_act["frame2"].get("phase")
        and m_act["afterClose"].get("pulseUsers") == 0
        and m_act["afterClose"].get("pulseRunning") is False,
        f"phase={m_act['frame1'].get('phase')}->{m_act['frame2'].get('phase')} afterUsers={m_act['afterClose'].get('pulseUsers')}",
    )

    w1, h1, bpp1, buf1 = read_png_rgb(act1)
    w2, h2, bpp2, buf2 = read_png_rgb(act2)
    scale = float(m_act.get("pixelScale") or 1.0)
    ok &= check(
        f"[{lang}] 雙幀 PNG 尺寸一致且無高度跳動",
        (w1, h1) == (w2, h2)
        and w1 > 100
        and h1 > 80
        and m_act.get("imagePoints") == m_act["frame2"].get("imagePoints"),
        f"px={w1}x{h1} pt1={m_act.get('imagePoints')} pt2={m_act['frame2'].get('imagePoints')}",
    )

    items = m_act["frame1"].get("items") or []
    ok &= check(f"[{lang}] 注入 3 筆假背景項目全數渲染", len(items) == 3, f"count={len(items)}")
    if len(items) != 3:
        return False

    specs = [
        ("fake-bg-0", 0.50, False, expected_labels[0], "green"),
        ("fake-bg-1", 0.90, True, expected_labels[1], "orange"),
        ("fake-bg-2", 1.00, True, expected_labels[2], "orange"),
    ]
    row_heights: list[float] = []
    for item, (eid, exp_ratio, exp_warn, exp_label, exp_color) in zip(items, specs):
        track = item.get("barTrackFrame")
        fill = item.get("barFillFrame")
        halo = item.get("haloFrame")
        row = item.get("rowFrame")
        if not (track and fill and halo and row and track[2] > 0):
            ok &= check(f"[{lang}] {eid} 回報完整座標", False, str(item))
            continue

        row_heights.append(float(row[3]))
        ratio = float(fill[2]) / float(track[2])
        ok &= check(
            f"[{lang}] {eid} 寬度比 {exp_ratio:.2f}（誤差 ≤ 5%）、標籤與警告旗標",
            item.get("id") == eid
            and item.get("hasHalo") is True
            and item.get("isWarning") is exp_warn
            and item.get("label") == exp_label
            and abs(ratio - exp_ratio) <= 0.05,
            f"ratio={ratio:.3f} warn={item.get('isWarning')} label={item.get('label')!r}",
        )

        # 0.5 秒雙幀光環區像素差異
        hp1 = rect_pixels(w1, h1, bpp1, buf1, halo, scale)
        hp2 = rect_pixels(w2, h2, bpp2, buf2, halo, scale)
        diff_cnt = sum(1 for a, b in zip(hp1, hp2) if a != b)
        ok &= check(
            f"[{lang}] {eid} 0.5 秒雙幀光環區像素有實際變化",
            len(hp1) > 0 and diff_cnt > 10,
            f"diff={diff_cnt}/{len(hp1)}",
        )

        # 進度條顏色（<90% 綠、≥90% 橘）
        fp = rect_pixels(w1, h1, bpp1, buf1, fill, scale)
        bright = [p for p in fp if max(p) > 80]
        if bright:
            avg_r = sum(p[0] for p in bright) / len(bright)
            avg_g = sum(p[1] for p in bright) / len(bright)
            avg_b = sum(p[2] for p in bright) / len(bright)
            if exp_color == "green":
                color_ok = avg_g > avg_r + 30 and avg_g > avg_b + 30
            else:
                color_ok = avg_r > avg_g + 20 and avg_g > avg_b + 30
            ok &= check(
                f"[{lang}] {eid} 進度條填色為{exp_color}",
                color_ok,
                f"avgRGB=({avg_r:.1f},{avg_g:.1f},{avg_b:.1f})",
            )
        else:
            ok &= check(f"[{lang}] {eid} 進度條填色區含可見像素", False, "no bright pixels")

        # 元件高度不撐高列高
        ok &= check(
            f"[{lang}] {eid} 光環與進度條不撐高 14pt 行高",
            float(halo[3]) <= 14.0 and float(track[3]) <= 6.0,
            f"haloH={halo[3]} trackH={track[3]}",
        )

    ok &= check(
        f"[{lang}] 三筆列高一致且維持既有 14pt（零版面位移）",
        len(row_heights) == 3
        and (max(row_heights) - min(row_heights) <= 0.5)
        and all(abs(rh - 14.0) <= 1.0 for rh in row_heights),
        f"rowHeights={row_heights}",
    )

    # 3) 驗證背景 shell 清除後（階段 3）：光環停止、PulseClock 歸零、雙圖位元組一致
    ok &= check(
        f"[{lang}] 清除背景 shell 後光環停止且無動畫差異",
        m_clr["frame1"].get("writeOK") is True
        and m_clr["frame2"].get("writeOK") is True
        and m_clr["frame1"].get("items") == []
        and m_clr["frame1"].get("pulseUsers") == 0
        and m_clr["frame1"].get("pulseRunning") is False
        and clr1.read_bytes() == clr2.read_bytes(),
        f"items={len(m_clr['frame1'].get('items') or [])} users={m_clr['frame1'].get('pulseUsers')}",
    )

    return ok


def main() -> int:
    if len(sys.argv) < 3:
        print("用法：bg-shell-halo-probe.py <codenv-test.app> <暫存目錄>", file=sys.stderr)
        return 2
    app = pathlib.Path(sys.argv[1]).resolve()
    work_dir = pathlib.Path(sys.argv[2]).resolve()
    if not (app / "Contents/MacOS/Workbench").is_file():
        print(f"找不到測試 App 執行檔：{app}", file=sys.stderr)
        return 2

    ok = True
    ok &= run_lang_suite(
        app,
        work_dir,
        "zh",
        ["已跑 15 分／上限 30 分", "已跑 27 分／上限 30 分", "已跑 40 分／上限 30 分"],
    )
    ok &= run_lang_suite(
        app,
        work_dir,
        "en",
        ["15m / 30m limit", "27m / 30m limit", "40m / 30m limit"],
    )
    if ok:
        print("PASS：C593 右欄背景 shell 光環脈動、時間進度條（0.50／0.90／1.00 與 ≥90% 變橘）、列高不變與閒置格無光環全數通過")
        return 0
    print("FAIL：C593 存在失敗斷言", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
