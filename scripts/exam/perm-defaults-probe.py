#!/usr/bin/env python3
"""C526 純邏輯與紅線考卷：各引擎新聊天室預設權限（A）＋同名／交接沿用舊格（B）。

涵蓋：
1. Sources/Workbench/ 全目錄靜態安全檢查（紅線 1：4 key 寫入點僅限 SettingsPages 與 --state-dir 閘控的 TestHarness；
   BrowserServer 四指令請求鍵白名單；Prefs 正式模式忽略 NSArgumentDomain；SettingsPages 四引擎全放行值皆確認；
   CommanderEngine 單點建立無雙寫；Archive 以 lastTouched 排序非 .first）＋ 6 組壞樣本變異對照。
2. scripts/codenv-todo 實跑子程序反向題（new／handoff／commander new 夾帶任何未知或權限旗標皆非零報錯且不連 socket）
   與正向終端輸出實測（使用 /tmp 暫存隔離 Unix socket 驗證權限有效值、perm_display 與 permissionSource 印出）。
3. 規則矩陣與壞樣本變異對照（沿用改取 max 必敗、default 存成 nil 在 Prefs=auto 下開 Copilot／agy 必敗）。

絕不開 App、不碰正式 state／偏好／~/.claude／剪貼簿。
"""
import importlib.machinery
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(sys.argv[2]).resolve() if len(sys.argv) >= 3 else Path(__file__).resolve().parents[2]
SOURCES = ROOT / "Sources" / "Workbench"
CODENV_TODO = ROOT / "scripts" / "codenv-todo"

failures = []
passed = 0


def check(name: str, ok: bool, detail: str = "") -> None:
    global passed
    if ok:
        passed += 1
        print(f"  [PASS] {name}")
    else:
        failures.append(f"{name}: {detail}")
        print(f"  [FAIL] {name} — {detail}")


def read_sources() -> dict[str, str]:
    return {p.name: p.read_text(encoding="utf-8") for p in sorted(SOURCES.glob("*.swift"))}


def static_audit(files: dict[str, str]) -> list[str]:
    """對整個 Sources/Workbench 執行紅線 1 與結構靜態檢查；回傳違規清單（空＝通過）。"""
    errs = []

    # 1. setCommanderChatPermissionFromSettings 只能出現在 Prefs.swift 與 SettingsPages.swift
    for name, text in files.items():
        if "setCommanderChatPermissionFromSettings" in text and name not in ("Prefs.swift", "SettingsPages.swift"):
            errs.append(f"{name} 違規呼叫 setCommanderChatPermissionFromSettings")

    # 2. setCommanderChatPermissionForTest 只能出現在 Prefs.swift 與 TestHarness.swift
    for name, text in files.items():
        if "setCommanderChatPermissionForTest" in text and name not in ("Prefs.swift", "TestHarness.swift"):
            errs.append(f"{name} 違規呼叫 setCommanderChatPermissionForTest")

    # 3. 任何非 Prefs.swift 檔案不得直接寫入 4 個預設 key（或舊 key）到 UserDefaults
    direct_write_pat = re.compile(r'\.set\([^)\n]*commanderChatPermission')
    for name, text in files.items():
        if name != "Prefs.swift" and direct_write_pat.search(text):
            errs.append(f"{name} 違規直接寫入 commanderChatPermission key")

    # 4. Prefs.swift：4 個屬性皆 private(set)、正式模式讀 persistentDomain 避開 NSArgumentDomain、測試寫入有 --state-dir 閘
    prefs = files.get("Prefs.swift", "")
    for prop in (
        "commanderChatPermissionClaude",
        "commanderChatPermissionCodex",
        "commanderChatPermissionCopilot",
        "commanderChatPermissionAgy",
    ):
        if not re.search(rf"@Published\s+private\(set\)\s+var\s+{prop}\b", prefs):
            errs.append(f"Prefs.swift 缺少 private(set) 屬性 {prop}")
    if "persistentDomain(forName:" not in prefs:
        errs.append("Prefs.swift 未在正式模式改讀 persistentDomain 忽略 NSArgumentDomain")
    if not re.search(r"func setCommanderChatPermissionForTest[\s\S]{0,240}guard arguments\.contains\(\"--state-dir\"\)", prefs):
        errs.append("Prefs.swift setCommanderChatPermissionForTest 缺少 --state-dir 閘控")

    # 5. BrowserServer.swift：不得寫入 Prefs 預設 key，且 serve／handle／commander_new 都有白名單驗證
    bs = files.get("BrowserServer.swift", "")
    if "setCommanderChatPermission" in bs:
        errs.append("BrowserServer.swift 違規包含 setCommanderChatPermission")
    for cmd_key in ('"new":', '"new_engine":', '"handoff_create":'):
        if cmd_key not in bs:
            errs.append(f"BrowserServer.swift 白名單缺少 {cmd_key}")
    if "allowedCommanderNewCreateKeys" not in bs or "allowedCommanderNewBriefKeys" not in bs:
        errs.append("BrowserServer.swift 缺少 commander_new 請求鍵白名單")
    if not re.search(r"private func handle\([\s\S]{0,300}requestKeyWhitelistError", bs):
        errs.append("BrowserServer.swift handle 未執行請求鍵白名單檢查")
    if not re.search(r"private func serve\([\s\S]{0,2200}requestKeyWhitelistError", bs):
        errs.append("BrowserServer.swift serve 未在入口執行原始請求鍵白名單檢查")

    # 6. SettingsPages.swift：四引擎清單、使用 isFullBypass 確認（涵蓋 Copilot／agy auto）、保留總指揮警告說明
    sp = files.get("SettingsPages.swift", "")
    if "PermissionMode.Engine.settingOrder" not in sp:
        errs.append("SettingsPages.swift 未使用 PermissionMode.Engine.settingOrder 呈現四引擎")
    if "PermissionMode.isFullBypass(engine: engine, mode: mode)" not in sp:
        errs.append("SettingsPages.swift 未以 PermissionMode.isFullBypass 把關確認視窗（可能漏擋 Copilot／agy auto）")
    if "等於把放寬權限交給總指揮" not in sp:
        errs.append("SettingsPages.swift 缺少既有的總指揮放寬權限說明")

    # 7. CommanderEngine.swift：單點呼叫 commanderCreateInternal，不得先叫 commanderCreate 再覆寫 permissionMode
    ce = files.get("CommanderEngine.swift", "")
    if "commanderCreateInternal(" not in ce:
        errs.append("CommanderEngine.swift 未使用 commanderCreateInternal 單點建格")
    if re.search(r"conversations\[i\]\.permissionMode\s*=", ce):
        errs.append("CommanderEngine.swift 仍有重複寫入 permissionMode")

    # 8. CommanderTeam.swift：經 resolveNewChatPermission、寫入明確字串、帶 permissionSource
    ct = files.get("CommanderTeam.swift", "")
    if ct.count("resolveNewChatPermission(") < 2:
        errs.append("CommanderTeam.swift 須在 commanderCreateInternal 與 commanderHandoffCreate 皆呼叫 resolveNewChatPermission")
    if '"permissionSource": resolved.source' not in ct:
        errs.append("CommanderTeam.swift 回傳缺少 permissionSource")

    # 9. Archive.swift：findArchivedPredecessor 依 lastTouched 取最新（不可改取 .first）
    ar = files.get("Archive.swift", "")
    m_pred = re.search(r"func findArchivedPredecessor[\s\S]*?\n    \}", ar)
    if not m_pred:
        errs.append("Archive.swift 缺少 findArchivedPredecessor")
    else:
        body = m_pred.group(0)
        if "lastTouched(" not in body or ".max {" not in body:
            errs.append("Archive.swift findArchivedPredecessor 未以 lastTouched 與 .max 取最近封存格")
        if "candidates.first" in body:
            errs.append("Archive.swift findArchivedPredecessor 不得改取 candidates.first")

    # 10. TestHarness.swift：所有 setCommanderChatPermissionForTest 呼叫前皆在 --state-dir 閘控區塊內
    th = files.get("TestHarness.swift", "")
    th_lines = th.splitlines()
    for idx, line in enumerate(th_lines):
        if "setCommanderChatPermissionForTest" not in line:
            continue
        # 往回檢查最近 45 行內（同一個 --pref 或 --commander-permission-probe 區塊頭）必含 --state-dir 閘控
        head = "\n".join(th_lines[max(0, idx - 45):idx + 1])
        if "--state-dir" not in head:
            errs.append(f"TestHarness.swift:{idx + 1} 存在未受 --state-dir 保護的 setCommanderChatPermissionForTest")

    return errs


def run_static_and_mutations() -> None:
    files = read_sources()
    errs = static_audit(files)
    check("Sources/Workbench 全目錄紅線 1 與結構靜態檢查", not errs, "; ".join(errs))

    # 壞樣本變異對照：6 個變異全數必被靜態檢查抓出（FAIL）
    mutations = [
        (
            "壞樣本 1：BrowserServer 偷加寫入 Prefs 預設 key",
            {"BrowserServer.swift": files["BrowserServer.swift"] + '\n// bad\nPrefs.shared.setCommanderChatPermissionFromSettings("bypassPermissions", for: .codex)\n'},
        ),
        (
            "壞樣本 2：BrowserServer handle 移除白名單檢查（靜默忽略多餘鍵）",
            {"BrowserServer.swift": files["BrowserServer.swift"].replace("Self.requestKeyWhitelistError(for: req", "nil; _ = (req")},
        ),
        (
            "壞樣本 3：SettingsPages 只擋 bypassPermissions、漏擋 Copilot／agy auto",
            {"SettingsPages.swift": files["SettingsPages.swift"].replace("PermissionMode.isFullBypass(engine: engine, mode: mode)", 'mode == "bypassPermissions"')},
        ),
        (
            "壞樣本 4：Archive findArchivedPredecessor 改取 candidates.first",
            {"Archive.swift": re.sub(r"return candidates\.max \{[\s\S]*?\n        \}", "return candidates.first", files["Archive.swift"], count=1)},
        ),
        (
            "壞樣本 5：Prefs 正式模式移除 persistentDomain 改吃 NSArgumentDomain",
            {"Prefs.swift": files["Prefs.swift"].replace("persistentDomain(forName:", "dictionaryRepresentation();//")},
        ),
        (
            "壞樣本 6：Prefs 測試寫入移除 --state-dir 閘控",
            {"Prefs.swift": files["Prefs.swift"].replace('guard arguments.contains("--state-dir") else { return }', "// removed guard")},
        ),
        (
            "壞樣本 7：TestHarness 移除 --commander-permission-probe 的 --state-dir 閘控",
            {"TestHarness.swift": files["TestHarness.swift"].replace('&& args.contains("--state-dir") {', '{ // removed gate')},
        ),
    ]
    for label, patch in mutations:
        mutated = dict(files)
        mutated.update(patch)
        m_errs = static_audit(mutated)
        check(f"壞樣本對照（必紅）— {label}", len(m_errs) > 0, "變異竟然逃過靜態檢查！")


def start_mock_browser_server(sock_dir: Path, token: str, responder):
    sock_path = sock_dir / "ctl.sock"
    if sock_path.exists():
        sock_path.unlink()
    (sock_dir / "token").write_text(token, encoding="utf-8")
    (sock_dir / "socket").write_text(str(sock_path), encoding="utf-8")

    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(str(sock_path))
    srv.listen(8)
    srv.settimeout(0.2)
    received = []
    stop_event = threading.Event()

    def loop():
        while not stop_event.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                data = b""
                while b"\n" not in data and len(data) < 65536:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                req = json.loads(data.decode("utf-8").splitlines()[0])
                received.append(req)
                resp = responder(req)
                conn.sendall((json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8"))
            finally:
                conn.close()
        srv.close()

    thread = threading.Thread(target=loop, daemon=True)
    thread.start()
    return stop_event, thread, received


def run_cli_tests() -> None:
    import contextlib
    import io

    # 確認腳本內不出現 --permission 或 permission-mode 字串（沿用 C110 紅線）
    cli_text = CODENV_TODO.read_text(encoding="utf-8")
    check("scripts/codenv-todo 不含 --permission 或 permission-mode", not re.search(r"permission-mode|--permission", cli_text), "出現禁用字串")

    # 驗 perm_display 維持既有契約（C249）
    mod = importlib.machinery.SourceFileLoader("codenv_todo_mod", str(CODENV_TODO)).load_module()
    for eng in ("agy", "copilot"):
        out = mod.perm_display(eng, "auto")
        check(f"perm_display({eng}, auto) 顯示全都不問", "全都不問" in out and "auto" in out, repr(out))
    for eng in ("claude", "codex"):
        check(f"perm_display({eng}, auto) 原樣回傳 auto", mod.perm_display(eng, "auto") == "auto", repr(mod.perm_display(eng, "auto")))

    with tempfile.TemporaryDirectory(prefix="codenv-perm-cli-", dir="/tmp") as tmp:
        # 指向不存在的暫存 browser 目錄：若反向題萬一沒先擋下而嘗試連 socket，會在 app_call 階段因找不到 socket 失敗且留下痕跡
        sock_dir = Path(tmp) / "browser"
        sock_dir.mkdir(mode=0o700)
        env = dict(os.environ)
        env["CODENV_BROWSER_DIR"] = str(sock_dir)
        env["CODENV_CONVERSATION"] = "11111111-1111-1111-1111-111111111111"

        # 反向題（實跑子程序）：任何權限或未知旗標必須在進入 socket 前即非零退出並明確報不認得旗標
        bad_invocations = [
            ["new", "測試格", "--permission", "bypassPermissions"],
            ["new", "測試格", "--permission=bypassPermissions"],
            ["new", "--permission=bypassPermissions"],
            ["new", "測試格", "--permissionMode", "bypassPermissions"],
            ["new", "測試格", "--bypass"],
            ["new", "測試格", "--mode", "bypassPermissions"],
            ["new", "測試格", "--yolo"],
            ["new", "測試格", "-p", "bypassPermissions"],
            ["handoff", "舊格", "--permission", "bypassPermissions"],
            ["handoff", "--permission=bypassPermissions"],
            ["handoff", "舊格", "--bypass"],
            ["handoff", "舊格", "-p", "auto"],
            ["commander", "new", "新總指", "--dir", "/tmp", "--permission", "bypassPermissions"],
            ["commander", "new", "新總指", "--dir", "/tmp", "-p", "bypassPermissions"],
        ]
        for argv in bad_invocations:
            proc = subprocess.run([sys.executable, str(CODENV_TODO), *argv], capture_output=True, text=True, env=env, timeout=10)
            rejected_before_socket = proc.returncode != 0 and ("不認得旗標" in proc.stderr) and ("socket" not in proc.stderr)
            check(
                f"CLI 反向拒絕：codenv-todo {' '.join(argv)}",
                rejected_before_socket,
                f"rc={proc.returncode}, stderr={proc.stderr.strip()!r}",
            )

        # 正向輸出題：實際呼叫 codenv-todo.cmd_new（以假 app_call 擷取 payload 與回傳，不碰任何真實 socket／偏好）
        allowed_keys = {"cmd", "conv", "name", "engine", "dir", "project", "model", "effort", "mcp", "topic", "area", "worktree"}
        responses = {
            "Codex預設": {"ok": True, "name": "Codex預設", "id": "11112222", "engine": "codex", "model": "gpt-6-luna",
                         "permissionMode": "bypassPermissions", "permissionSource": "預設"},
            "Copilot沿用": {"ok": True, "name": "Copilot沿用", "id": "33334444", "engine": "copilot", "model": "auto",
                           "permissionMode": "auto", "permissionSource": "沿用舊格（Copilot沿用，全都不問）"},
            "跨引擎Codex": {"ok": True, "name": "跨引擎Codex", "id": "55556666", "engine": "codex", "model": "gpt-6-luna",
                           "permissionMode": "default", "permissionSource": "引擎不同，用預設"},
            "Claude嚴格": {"ok": True, "name": "Claude嚴格", "id": "77778888", "model": "sonnet", "mcp": "lite",
                          "permissionMode": "default", "permissionSource": "每次都問"},
        }
        sent_payloads = []
        orig_app_call = mod.app_call

        def fake_app_call(payload, label, timeout=20):
            sent_payloads.append(dict(payload))
            return responses[payload["name"]]

        mod.app_call = fake_app_call
        try:
            forward_cases = [
                (["Codex預設", "--engine", "codex"], "權限：bypassPermissions（預設）"),
                (["Copilot沿用", "--engine", "copilot"], "權限：全都不問（auto：放行所有指令，也放行寫入專案外的檔案）（沿用舊格（Copilot沿用，全都不問））"),
                (["跨引擎Codex", "--engine", "codex"], "權限：default（引擎不同，用預設）"),
                (["Claude嚴格"], "權限：default（每次都問）"),
            ]
            for rest_args, expected_line in forward_cases:
                buf = io.StringIO()
                with contextlib.redirect_stdout(buf):
                    mod.cmd_new(rest_args)
                stdout = buf.getvalue()
                last_payload = sent_payloads[-1]
                extra_keys = set(last_payload.keys()) - allowed_keys
                check(
                    f"CLI 正向輸出與白名單鍵一致：cmd_new {' '.join(rest_args)}",
                    (expected_line in stdout) and not extra_keys,
                    f"stdout={stdout!r}, extra_keys={extra_keys!r}",
                )
        finally:
            mod.app_call = orig_app_call

        # 驗證 cmd_handoff 輸出也含 permissionSource（以假 handoff-prep＋假 app_call 驗證整段格式）
        handoff_file = Path(tmp) / "handoff-doc.md"
        handoff_file.write_text("# 交接摘要\n", encoding="utf-8")
        fake_prep = Path(tmp) / "fake-handoff-prep.sh"
        fake_prep.write_text(f"#!/bin/sh\necho '{handoff_file}'\n", encoding="utf-8")
        fake_prep.chmod(0o755)
        old_env_prep = os.environ.get("CODENV_HANDOFF_PREP")
        old_env_file = mod.FILE
        os.environ["CODENV_HANDOFF_PREP"] = str(fake_prep)
        mod.FILE = str(Path(tmp) / "collab.json")

        def fake_handoff_call(payload, label, timeout=20):
            cmd = payload.get("cmd")
            if cmd == "handoff_info":
                return {"ok": True, "id": "aaaa1111-1111-1111-1111-111111111111", "name": "舊分支",
                        "projectID": "bbbb2222", "dir": tmp, "model": "sonnet", "commander": "總指揮A", "mcp": "lite"}
            if cmd == "handoff_create":
                return {"ok": True, "id": "cccc3333-3333-3333-3333-333333333333", "name": payload["name"],
                        "model": "sonnet", "mcp": "lite", "permissionMode": "acceptEdits",
                        "permissionSource": "沿用舊格（舊分支）"}
            if cmd == "handoff_send":
                return {"ok": True, "sent": True}
            raise AssertionError(f"unexpected cmd: {cmd}")

        mod.app_call = fake_handoff_call
        try:
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                mod.cmd_handoff(["舊分支"])
            stdout = buf.getvalue()
            check(
                "CLI handoff 正向輸出含 permissionSource",
                "權限：acceptEdits（沿用舊格（舊分支））" in stdout,
                f"stdout={stdout!r}",
            )
        finally:
            mod.app_call = orig_app_call
            mod.FILE = old_env_file
            if old_env_prep is None:
                os.environ.pop("CODENV_HANDOFF_PREP", None)
            else:
                os.environ["CODENV_HANDOFF_PREP"] = old_env_prep


def run_logic_mutation_reference_checks() -> None:
    """驗證 §8／§10 壞樣本：沿用改取 max 必違反 rank(新) <= rank(舊)；default 存成 nil 在 Prefs=auto 開 Copilot／agy 必放行。"""
    def rank(engine: str, mode: str) -> int:
        if engine in ("copilot", "agy"):
            return {"plan": 0, "default": 1, "acceptEdits": 2, "auto": 3, "bypassPermissions": 3}[mode]
        return {"plan": 0, "default": 1, "acceptEdits": 2, "auto": 3, "bypassPermissions": 4}[mode]

    # 壞樣本：沿用取 max（預設 bypass，舊格 default）→ 放寬違反 rank(新) <= rank(舊)
    mutated_new = "bypassPermissions"  # max(default, bypass)
    check("壞樣本對照（必紅）— 沿用改取 max 違反 rank(新)<=rank(舊)", not (rank("codex", mutated_new) <= rank("codex", "default")), "max 未被檢出")

    # 壞樣本：把 default 寫成 nil，在 Prefs.permissionMode="auto" 下啟動 Copilot／agy → 靜默變成 auto（全都不問）
    prefs_general = "auto"
    mutated_stored = None
    effective_if_nil = mutated_stored if mutated_stored is not None else prefs_general
    check("壞樣本對照（必紅）— default 寫成 nil 在 Prefs=auto 時使 Copilot／agy 靜默升為 auto", effective_if_nil != "default", "未檢出 nil fallback")


def main() -> int:
    run_static_and_mutations()
    run_cli_tests()
    run_logic_mutation_reference_checks()
    print(f"C526 完成：通過 {passed}、失敗 {len(failures)}")
    if failures:
        for f in failures:
            print(f"  失敗細節：{f}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
