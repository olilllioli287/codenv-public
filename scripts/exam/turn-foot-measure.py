#!/usr/bin/env python3
"""C630：回覆底列用像素量間距與時間字串（離螢幕的 WKWebView，載入 Resources/chat/test.html，不搶焦點、不碰正式資料）。

量法：scripts/exam/turn-foot-measure.swift 編成暫存執行檔，送一則假回覆（result 事件帶指定 timestamp），
讀 DOM 的 getBoundingClientRect：複製圖示→引用圖示、引用圖示→完成文字的水平間距必須相等（±0.5px），
且兩者都等於 chat.css 的 --turn-foot-gap（10px）。另驗：今天只顯示時段＋時間、昨天加 M/D、去年加 YYYY/M/D、沒有時間戳就不顯示。
"""
import json, os, re, subprocess, sys, tempfile, datetime

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
failures = []

def check(ok, msg):
    print(("  通過：" if ok else "  失敗：") + msg)
    if not ok: failures.append(msg)

tmp = tempfile.mkdtemp(prefix="turn-foot-measure-")
exe = os.path.join(tmp, "m")
r = subprocess.run(["swiftc", "-O", os.path.join(ROOT, "scripts/exam/turn-foot-measure.swift"), "-o", exe], capture_output=True, text=True, timeout=300)
check(r.returncode == 0, "量測程式編譯成功 %s" % r.stderr[-200:])
if r.returncode != 0:
    sys.exit(1)

def measure(ts):
    p = subprocess.run([exe, ROOT, os.path.join(tmp, "o.png"), ts], capture_output=True, text=True, timeout=90)
    m = re.search(r"^RESULT (.*)$", p.stdout, re.M)
    return json.loads(m.group(1)) if m else None

now = datetime.datetime.now(datetime.timezone.utc)
iso = lambda d: d.strftime("%Y-%m-%dT%H:%M:%SZ")
res = measure(iso(now))
check(res is not None, "取得量測結果")
if res:
    gap1 = res["quoteIcon"]["l"] - res["copyIcon"]["r"]
    gap2 = res["metaRect"]["l"] - res["quoteIcon"]["r"]
    css = open(os.path.join(ROOT, "Resources/chat/chat.css"), encoding="utf-8").read()
    want = float(re.search(r"--turn-foot-gap:\s*([0-9.]+)px", css).group(1))
    check(abs(gap1 - gap2) <= 0.5, "複製→引用間距 %.2fpx 與 引用→完成文字間距 %.2fpx 相等" % (gap1, gap2))
    check(res["copyBtn"]["r"] <= res["quoteBtn"]["l"] + 0.5, "複製鈕與引用鈕的點擊區不重疊（複製右緣 %.2f ≤ 引用左緣 %.2f）" % (res["copyBtn"]["r"], res["quoteBtn"]["l"]))
    check(res["copyBtn"]["w"] >= 32 and res["quoteBtn"]["w"] >= 32 and res["copyBtn"]["h"] >= 32 and res["quoteBtn"]["h"] >= 32, "兩顆按鈕點擊區都至少 32×32")
    check(abs(gap1 - want) <= 0.5, "實際間距 %.2fpx 等於 --turn-foot-gap %.1fpx" % (gap1, want))
    check(re.search(r"^完成 · 11 秒 · (凌晨|早上|中午|下午|晚上) \d{1,2}:\d{2}$", res["meta"] or "") is not None, "今天只顯示時段＋時間：%s" % res["meta"])
yday = measure(iso(now - datetime.timedelta(hours=30)))
check(bool(yday) and re.search(r"· \d{1,2}/\d{1,2} (凌晨|早上|中午|下午|晚上) \d{1,2}:\d{2}$", yday["meta"] or "") is not None, "昨天以前加 M/D：%s" % (yday and yday["meta"]))
old = measure(iso(now - datetime.timedelta(days=400)))
check(bool(old) and re.search(r"· \d{4}/\d{1,2}/\d{1,2} (凌晨|早上|中午|下午|晚上) \d{1,2}:\d{2}$", old["meta"] or "") is not None, "去年加 YYYY/M/D：%s" % (old and old["meta"]))
none = measure("")
check(bool(none) and none["meta"] == "完成 · 11 秒", "沒有時間戳就不顯示時間：%s" % (none and none["meta"]))
if failures:
    print("C630 失敗 %d 項" % len(failures)); sys.exit(1)
print("C630 全部通過")
