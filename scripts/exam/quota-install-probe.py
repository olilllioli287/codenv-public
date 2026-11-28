#!/usr/bin/env python3
"""C626 純邏輯考卷：codenv-todo quota／pick 在「安裝位置」（只有被安裝的檔）也要能跑。

00.08.19 出版時 ~/.local/bin/codenv-todo 是複製過去的，但它 import 的同資料夾 quota_picker.py 沒有跟著裝，
結果 quota／pick 直接 FileNotFoundError。這題從 release.sh 與 build.sh 實際的安裝清單解析出「會被裝進去的檔」，
在暫存資料夾只放這些檔（模擬安裝位置），實跑 codenv-todo quota --json 與 pick code --json，結束碼都要是 0。
全部在暫存資料夾與 --state-dir 暫存目錄，不碰正式 ~/.local/bin 與 App 資料。
"""
import json, os, re, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
failures = []

def check(ok, msg):
    print(("  通過：" if ok else "  失敗：") + msg)
    if not ok:
        failures.append(msg)

def release_files():
    s = open(os.path.join(ROOT, "release.sh"), encoding="utf-8").read()
    m = re.search(r'for pair in ((?:"[^"]+" ?)+); do', s)
    return [x.split(":", 1)[0] for x in re.findall(r'"([^"]+)"', m.group(1))] if m else []

def build_files():
    s = open(os.path.join(ROOT, "build.sh"), encoding="utf-8").read()
    m = re.search(r'for t in ([^;]+); do cp scripts/\$t', s)
    return m.group(1).split() if m else []

def run_installed(label, names):
    check(bool(names) and "codenv-todo" in names, "%s：解析得到安裝清單且含 codenv-todo（%s）" % (label, " ".join(names)))
    tmp = tempfile.mkdtemp(prefix="quota-install-")
    try:
        bindir = os.path.join(tmp, "bin"); state = os.path.join(tmp, "state")
        os.makedirs(bindir); os.makedirs(state)
        for n in names:
            src = os.path.join(ROOT, "scripts", n)
            if os.path.isfile(src):
                shutil.copy2(src, os.path.join(bindir, n))
        # 與正式安裝一樣是「複製」不是連結
        todo = os.path.join(bindir, "codenv-todo")
        for args in (["quota", "--json", "--state-dir", state], ["pick", "code", "--json", "--state-dir", state]):
            r = subprocess.run([sys.executable, todo] + args, capture_output=True, text=True, timeout=60)
            good_rc = (0,) if args[0] == "quota" else (0, 3)   # pick 沒有任何額度來源時依設計以 exit 3 給靜態退路
            try:
                json.loads(r.stdout); parsed = True
            except Exception:
                parsed = False
            ok = r.returncode in good_rc and parsed and "Traceback" not in r.stderr and "FileNotFoundError" not in r.stderr and "找不到" not in r.stderr
            check(ok, "%s：安裝位置跑 codenv-todo %s 成功（rc=%s、輸出為合法 JSON=%s %s）" % (label, args[0], r.returncode, parsed, (r.stderr or "").strip()[:120]))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

run_installed("release.sh 安裝（~/.local/bin）", release_files())
run_installed("build.sh 打包（App Resources/bin）", build_files())
if failures:
    print("C626 失敗 %d 項" % len(failures)); sys.exit(1)
print("C626 全部通過")
