#!/usr/bin/env python3
"""C591 純邏輯與 CLI 隔離考卷：派工跨 codenv 重啟後續跑（方案 A，永不自動重送）。"""

import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import uuid
from pathlib import Path


def assert_true(cond, msg):
    if not cond:
        raise AssertionError(msg)


def read_text(root: Path, rel: str) -> str:
    return (root / rel).read_text(encoding="utf-8")


def run_static_contract_checks(root: Path):
    store = read_text(root, "Sources/Workbench/Store.swift")
    outbox = read_text(root, "Sources/Workbench/OutboxPersistence.swift")
    session = read_text(root, "Sources/Workbench/ChatSession.swift")
    engine = read_text(root, "Sources/Workbench/CommanderEngine.swift")
    archive = read_text(root, "Sources/Workbench/Archive.swift")
    server = read_text(root, "Sources/Workbench/BrowserServer.swift")
    mainwindow = read_text(root, "Sources/Workbench/MainWindow.swift")
    chatpane = read_text(root, "Sources/Workbench/ChatPane.swift")
    harness = read_text(root, "Sources/Workbench/TestHarness.swift")
    tests = read_text(root, "Tests/WorkbenchTests/DispatchResumeTests.swift")

    # 1. Store.swift: 11 種狀態與終結保留視窗
    for state_case in [
        "case queued",
        "case sending",
        "case running",
        "case completed",
        'case interruptedUnacked = "interrupted_unacked"',
        'case interruptedUncertain = "interrupted_uncertain"',
        'case interruptedMidTurn = "interrupted_mid_turn"',
        "case resuming",
        "case expired",
        "case cancelled",
        "case superseded",
    ]:
        assert_true(state_case in store, f"Store.swift 缺少狀態 {state_case}")
    for field in [
        "var state: CommanderDispatchState? = nil",
        "var createdAt: Date? = nil",
        "var finishedAt: Date? = nil",
        "var excerpt: String? = nil",
        "var waitMode: Bool? = nil",
        "var transcriptOffsets: [String: UInt64]? = nil",
        "var parentMessageID: String? = nil",
        "var resumeMessageID: String? = nil",
        "var preResumeState: CommanderDispatchState? = nil",
    ]:
        assert_true(field in store, f"Store.swift CommanderDispatch 缺少欄位 {field}")
    assert_true("static let terminalRetentionAge: TimeInterval = 7 * 86400" in store, "缺少 7 天終結保留視窗")
    assert_true("static let terminalRetentionMaxCount = 100" in store, "缺少 100 筆終結保留上限")

    # 2. OutboxPersistence.swift: 新欄位、scrubbedAt、scanCommanderDispatches、quarantineDeleted
    for field in [
        "var isCommanderDispatch: Bool? = nil",
        "var assignerID: UUID? = nil",
        "var waitMode: Bool? = nil",
        "var scrubbedAt: Date? = nil",
    ]:
        assert_true(field in outbox, f"OutboxPersistence.swift Record 缺少欄位 {field}")
    assert_true("records[i].scrubbedAt = now" in outbox, "scrubExpired 必須在遮罩時寫入 scrubbedAt")
    assert_true("func quarantineDeleted(" in outbox, "缺少永久刪除隔離函式 quarantineDeleted")
    assert_true("static func scanCommanderDispatches(" in outbox, "缺少孤兒派工 outbox 掃描函式")
    assert_true("func removeDispatchRecords(ids: Set<String>) throws" in outbox, "缺少無 deleteIfUnreadable 之安全移除函式 removeDispatchRecords(ids:)")
    assert_true("deleteIfUnreadable" not in outbox, "OutboxPersistence 禁止保留 deleteIfUnreadable 選項（unreadable 共用寄件匣一律不刪）")
    rm_block = re.search(r"func removeDispatchRecords\([\s\S]*?private func cleanImages\(", outbox)
    assert_true(rm_block is not None, "找不到 OutboxPersistence.removeDispatchRecords 實作區塊")
    assert_true("removeItem(at: fileURL)" not in rm_block.group(0), "removeDispatchRecords 嚴禁對 unreadable 寄件匣呼叫 removeItem(at: fileURL)")
    assert_true("unreadablePreserved(" in rm_block.group(0), "removeDispatchRecords 遇讀不懂檔案必須 fail-closed 拋出 unreadablePreserved")

    # 3. ChatSession.swift: outboxAlreadyPersisted + onBeforeWrite Step 3b 邊界
    assert_true("outboxAlreadyPersisted: Bool = false" in session, "ChatSession.send 缺少 outboxAlreadyPersisted")
    assert_true("onBeforeWrite: (() -> Bool)? = nil" in session, "ChatSession.send 缺少 onBeforeWrite")
    before_idx = session.find("if let onBeforeWrite, !onBeforeWrite()")
    write_idx = session.find('guard write(["type": "user"')
    assert_true(0 < before_idx < write_idx, "Step 3b onBeforeWrite 必須在 write() 寫入引擎之前執行")

    # 4. CommanderEngine.swift: 未證明引擎表、對帳、授權、續跑三階段、mid_turn 禁送出、不吞刪檔錯與永不自動重送
    assert_true("enum DispatchEngineProof" in engine, "缺少 DispatchEngineProof")
    assert_true("enum DispatchReconciler" in engine, "缺少 DispatchReconciler")
    assert_true("func reconcileDispatchesOnLaunch(" in engine, "缺少 reconcileDispatchesOnLaunch")
    assert_true("resolveWakeCommanderSession(of:" in engine, "授權必須複用 resolveWakeCommanderSession")
    assert_true("func executeDispatchList(" in engine, "缺少 executeDispatchList")
    assert_true("func executeDispatchResume(" in engine, "缺少 executeDispatchResume")
    assert_true("func preserveDispatchesOnArchive(" in engine, "缺少封存保留通知函式")
    assert_true("func preserveDispatchOutboxBeforeDelete(" in engine, "缺少刪除隔離通知函式")
    assert_true("func isDispatchConsumed(" in engine, "缺少終結紀錄實際保留檢查函式 isDispatchConsumed")
    assert_true("autoRetryCount" not in engine, "依總指揮決定採方案 A，不得有自動重送邏輯")
    assert_true("midTurnResumePrompt" not in engine, "依總指揮決定不得合成 mid_turn 續跑提示")
    assert_true("safeResumePrompt" not in engine, "依總指揮決定不得存在 safeResumePrompt 送出路徑")
    assert_true('"midTurn": true' in engine, "interrupted_mid_turn 續跑必須回傳 midTurn=true 明確拒絕")
    assert_true("try? outbox.remove(ids: [parentID])" not in engine, "--discard 與 superseded 父單刪寄件匣不得吞錯")
    assert_true("deleteIfUnreadable" not in engine, "CommanderEngine 不得傳遞或保留 deleteIfUnreadable")
    assert_true("寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：" in engine, "--discard 遇 unreadable 寄件匣必須 fail-closed 回傳未刪除與檔案路徑")
    assert_true("（請人工檢查／備份後處理）" in engine, "--discard 遇 unreadable 寄件匣必須提示人工檢查／備份後處理")
    assert_true("for entry in scannedOutboxes where !entry.unreadable" not in engine, "孤兒 outbox 對帳不得排除 unreadable 檔")

    # 5. Archive.swift & MainWindow.swift & TestHarness.swift: 封存保留 outbox、啟動對帳早於 BrowserServer.start()、永久刪除隔離、終結紀錄保留探針
    assert_true("preserveDispatchesOnArchive(conversationID: id)" in archive, "Archive.setArchived 必須保留派工並通知")
    reconcile_pos = mainwindow.find("reconcileDispatchesOnLaunch()")
    server_start_pos = mainwindow.find("BrowserServer.shared.start()")
    assert_true(0 < reconcile_pos < server_start_pos, "reconcileDispatchesOnLaunch() 必須在 BrowserServer.shared.start() 之前執行")
    assert_true("preserveDispatchOutboxBeforeDelete(conversationID: id)" in mainwindow, "reallyDeleteConversation 必須隔離未送達派工 outbox")
    assert_true("isDispatchConsumed(conversationID: worker.id" in harness, "TestHarness.swift 必須驗證終結紀錄實際保留")

    # 6. BrowserServer.swift: 白名單、收窄錯誤與沙盒邊界
    assert_true('"dispatch_ls", "dispatch_resume"' in server, "allowedCommandsWhenWebDisabled 必須包含 dispatch_ls 與 dispatch_resume")
    assert_true('"dispatch_ls": ["token", "cmd", "conv", "target", "team"]' in server, "dispatch_ls 請求鍵白名單不符")
    assert_true('"dispatch_resume": ["token", "cmd", "conv", "id", "discard", "forceUncertain"]' in server, "dispatch_resume 請求鍵白名單不符")
    assert_true("續跑只能重送原派工，不能改內容或目標" in server, "dispatch_resume 缺少收窄拒絕錯誤訊息")
    scoped_block = re.search(r"func scopedGate[\s\S]*?let allowed:\s*Set<String>\s*=\s*\[([^\]]+)\]", server)
    assert_true(scoped_block is not None, "找不到 scopedGate allowed 清單")
    assert_true("dispatch_ls" not in scoped_block.group(1) and "dispatch_resume" not in scoped_block.group(1), "沙盒 scopedGate 絕不可放行 dispatch_ls／dispatch_resume")

    # 7. ChatPane.swift: 排除派工 outbox 不汙染輸入框、單點組裝與頂部提示列（mid_turn 僅「標為已處理」無續跑鈕）
    assert_true("$0.isCommanderDispatch != true" in chatpane, "ChatPane.restoreOutboxIfNeeded 必須排除派工 outbox")
    assert_true("static func assembleAutomatedMessage(" in chatpane, "ChatPane 缺少單點自動化訊息組裝純函式")
    assert_true("static func dispatchBannerModel(" in chatpane, "ChatPane 缺少頂部派工提示列模型")
    mid_banner_block = re.search(r"case \.interruptedMidTurn:[\s\S]*?case \.interruptedUncertain:", chatpane)
    assert_true(mid_banner_block is not None, "找不到 ChatPane .interruptedMidTurn 提示列分支")
    assert_true("resumeButtonTitle: nil" in mid_banner_block.group(0), "mid_turn 提示列不得提供續跑按鈕")
    assert_true('L("標為已處理")' in mid_banner_block.group(0), "mid_turn 提示列按鈕必須為「標為已處理」")

    # 8. DispatchResumeTests.swift 必備單元測試函式覆蓋
    for fn in [
        "testSpoofedConvResumeNarrowingRejectsExtraFieldsAndPreservesOriginalPayload",
        "testThreeStageWriteOrderRollbackAndIdempotentDuplicateRejection",
        "testCrashPoints2_3_4AcrossAllFourEnginesAndEmptyStoreNoOp",
        "testCrashPoint4SubcasesRunningInterruptedAndLegacyRecords",
        "testConcurrentResumeIdempotencyAndCrashPointsRAAndRB",
        "testUncertainGateMutualExclusionAnd24HourExpiryProtection",
        "testArchivePreservesOutboxOnlyDiscardDeletesAndPermanentDeleteQuarantines",
        "testServerAuthorizationAndScopeIsolation",
        "testBannerModelsTerminalWindowPruningAndRecipientFallback",
        "testDiscardAndOutboxRemovalFailuresUnreadableAndRetry",
    ]:
        assert_true(f"func {fn}(" in tests, f"DispatchResumeTests.swift 缺少 {fn}")


class FakeUnixSocketServer:
    def __init__(self, browser_dir: Path, handler):
        self.browser_dir = browser_dir
        self.handler = handler
        self.token = "testtoken-" + uuid.uuid4().hex
        self.sock_path = str(browser_dir / "ctl.sock")
        self.received = []
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(self.sock_path)
        self._sock.listen(8)
        self._sock.settimeout(0.2)
        (browser_dir / "token").write_text(self.token, encoding="utf-8")
        (browser_dir / "socket").write_text(self.sock_path, encoding="utf-8")
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            try:
                buf = bytearray()
                while b"\n" not in buf:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    buf.extend(chunk)
                if buf:
                    req = json.loads(buf.split(b"\n", 1)[0].decode("utf-8"))
                    self.received.append(req)
                    reply = self.handler(req)
                    if reply is not None:
                        conn.sendall((json.dumps(reply, ensure_ascii=False) + "\n").encode("utf-8"))
                    # reply is None → 立即關閉 socket（模擬 codenv 崩潰／重啟 EOF）
            finally:
                conn.close()

    def close(self):
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2)


def run_cli_inprocess_fallback(root: Path, browser_dir: Path, env: dict, mode: dict, handle):
    """在禁止 AF_UNIX 連線的沙盒環境下，載入真實 scripts/codenv-todo 模組並以位元組流假 socket 執行相同 7 組 CLI 斷言。"""
    import errno as _errno
    import importlib.machinery
    import importlib.util
    import io
    import socket as _socket
    from contextlib import redirect_stderr, redirect_stdout

    cli_path = str(root / "scripts/codenv-todo")
    loader = importlib.machinery.SourceFileLoader("codenv_todo_c589", cli_path)
    spec = importlib.util.spec_from_loader("codenv_todo_c589", loader)
    mod = importlib.util.module_from_spec(spec)
    old_env = dict(os.environ)
    os.environ.update(env)
    received = []
    try:
        loader.exec_module(mod)

        class FakeStreamSocket:
            def __init__(self, *_a, **_kw):
                self._buf = bytearray()
                self._resp = b""
                self._pos = 0
                self._connected = False

            def settimeout(self, _t):
                pass

            def connect(self, _path):
                self._connected = True

            def sendall(self, data: bytes):
                self._buf.extend(data)
                if b"\n" in self._buf:
                    req = json.loads(self._buf.split(b"\n", 1)[0].decode("utf-8"))
                    received.append(req)
                    reply = handle(req)
                    if reply is None:
                        self._resp = b""
                    elif reply == "__ECONNRESET__":
                        raise OSError(_errno.ECONNRESET, "Connection reset by peer")
                    else:
                        self._resp = (json.dumps(reply, ensure_ascii=False) + "\n").encode("utf-8")

            def recv(self, n: int) -> bytes:
                if self._pos >= len(self._resp):
                    return b""
                chunk = self._resp[self._pos : self._pos + n]
                self._pos += len(chunk)
                return chunk

            def close(self):
                pass

        orig_socket = _socket.socket
        _socket.socket = FakeStreamSocket
        try:
            def invoke(*argv):
                out_buf, err_buf = io.StringIO(), io.StringIO()
                code = 0
                with redirect_stdout(out_buf), redirect_stderr(err_buf):
                    try:
                        mod.main(list(argv))
                    except SystemExit as e:
                        code = e.code if isinstance(e.code, int) else 1
                return code, out_buf.getvalue(), err_buf.getvalue()

            # 1) send 自動帶小寫 UUID dispatchID，stdout 含 messageID
            rc, out, err = invoke("send", "施工Codex", "做任務一")
            assert_true(rc == 0, f"send 應成功：{err}")
            sent_id = received[-1].get("dispatchID")
            assert_true(sent_id and sent_id == sent_id.lower(), f"send 必帶小寫 dispatchID：{sent_id}")
            assert_true(sent_id in out, f"send stdout 必含 messageID：{out}")

            # 2) send --dispatch-id 重複送出被拒
            mode["behavior"] = "duplicate"
            rc, out, err = invoke("send", "施工Codex", "做任務一", "--dispatch-id", sent_id)
            assert_true(rc != 0, "重複 dispatchID 應非 0 退出")
            assert_true("相同派工 ID 已存在" in err, f"錯誤訊息不符：{err}")

            # 3) send --wait 遇 EOF → exit 75，stderr 含 dispatchID= 且不含「舊版 codenv」
            mode["behavior"] = "eof"
            custom_id = "deadbeef-1111-2222-3333-444444444444"
            rc, out, err = invoke("send", "施工Codex", "重啟中斷測試", "--wait", "--dispatch-id", custom_id)
            assert_true(rc == 75, f"send --wait 遇 EOF 應以 75 退出，實得 {rc}，stderr={err}")
            assert_true(f"dispatchID={custom_id}" in err, f"EOF stderr 應含 dispatchID=：{err}")
            assert_true("舊版 codenv" not in err, f"EOF stderr 不得出現「舊版 codenv」：{err}")

            # 3b) send --wait 遇 ECONNRESET → 同樣 exit 75
            mode["behavior"] = "econnreset"
            rc, out, err = invoke("send", "施工Codex", "重啟斷線測試", "--wait", "--dispatch-id", custom_id)
            assert_true(rc == 75 and f"dispatchID={custom_id}" in err and "舊版 codenv" not in err, f"ECONNRESET 不符：{rc} {err}")

            # 4) dispatch ls
            mode["behavior"] = "ok"
            rc, out, err = invoke("dispatch", "ls", "--team", "--target", "施工Codex")
            assert_true(rc == 0, f"dispatch ls 應成功：{err}")
            ls_req = received[-1]
            assert_true(set(ls_req.keys()) <= {"token", "cmd", "conv", "target", "team"}, f"dispatch_ls 夾帶多餘鍵：{ls_req.keys()}")
            assert_true(ls_req.get("team") is True and ls_req.get("target") == "施工Codex", f"dispatch_ls 參數不符：{ls_req}")
            assert_true("interrupted_uncertain" in out and "--force-uncertain" in out, f"dispatch ls 缺少不確定提示：{out}")
            assert_true("已封存" in out and "已過期" in out, f"dispatch ls 缺少封存／過期標示：{out}")
            assert_true("interrupted_mid_turn" in out and "標為已處理" in out, f"dispatch ls 缺少 mid_turn 提示：{out}")

            # 5) dispatch resume 參數互斥與未知參數拒絕（不碰 socket）
            count_before = len(received)
            rc, out, err = invoke("dispatch", "resume", "aaaa1111", "--force-uncertain", "--discard")
            assert_true(rc != 0, "--force-uncertain 與 --discard 互斥應失敗")
            rc, out, err = invoke("dispatch", "resume", "aaaa1111", "--text", "惡意改字")
            assert_true(rc != 0, "dispatch resume 夾帶未知 --text 旗標應失敗")
            assert_true(len(received) == count_before, "互斥與未知旗標應在 CLI 即攔截不送 socket")

            # 6) dispatch resume --force-uncertain 僅送白名單鍵且輸出含重複執行警告
            rc, out, err = invoke("dispatch", "resume", "aaaa1111", "--force-uncertain")
            assert_true(rc == 0, f"強制續跑應成功：{err}")
            res_req = received[-1]
            assert_true(set(res_req.keys()) == {"token", "cmd", "conv", "id", "discard", "forceUncertain"}, f"dispatch_resume 鍵名須嚴格符合白名單：{res_req.keys()}")
            assert_true("可能重複執行" in out and "可能重複執行" in err, f"強制續跑輸出必含重複執行警告：{out} / {err}")

            # 7) dispatch resume --discard
            rc, out, err = invoke("dispatch", "resume", "aaaa1111", "--discard")
            assert_true(rc == 0, f"--discard 應成功：{err}")
            assert_true("cancelled" in out, f"--discard 輸出應含 cancelled：{out}")

            # 8) interrupted_mid_turn 續跑被拒絕（不送出、提示 --discard）
            rc, out, err = invoke("dispatch", "resume", "mid01234")
            assert_true(rc != 0 and "--discard" in err, f"mid_turn 續跑應失敗並提示 --discard：{rc} {err}")

            # 9) --discard 遇 unreadable 寄件匣檔 fail-closed（非 0 退出，stderr 含未刪除與路徑）
            rc, out, err = invoke("dispatch", "resume", "bad01234", "--discard")
            assert_true(
                rc != 0
                and "寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：" in err
                and "/tmp/fake-outbox/bad.json" in err
                and "（請人工檢查／備份後處理）" in err,
                f"unreadable --discard 應 fail-closed 並回傳檔案路徑：{rc} {err}",
            )
        finally:
            _socket.socket = orig_socket
    finally:
        os.environ.clear()
        os.environ.update(old_env)


def run_cli_socket_tests(root: Path):
    cli = str(root / "scripts/codenv-todo")
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="c589-cli-") as td:
        browser_dir = Path(td) / "browser"
        browser_dir.mkdir(mode=0o700)
        env = dict(os.environ)
        env["CODENV_BROWSER_DIR"] = str(browser_dir)
        env["CODENV_CONVERSATION"] = "11111111-2222-3333-4444-555555555555"
        env["CODENV_STATE_DIR"] = td

        mode = {"behavior": "ok"}

        def handle(req):
            cmd = req.get("cmd")
            if mode["behavior"] == "eof":
                return None  # 立即斷線 EOF
            if mode["behavior"] == "econnreset":
                return "__ECONNRESET__"
            if cmd == "send":
                if mode["behavior"] == "duplicate":
                    return {
                        "ok": False,
                        "duplicate": True,
                        "state": "sending",
                        "messageID": req.get("dispatchID"),
                        "error": f"相同派工 ID 已存在（狀態：sending），未重複送出",
                    }
                return {
                    "ok": True,
                    "id": "abcd1234",
                    "name": "施工Codex",
                    "engine": "codex",
                    "sent": True,
                    "messageID": req.get("dispatchID"),
                }
            if cmd == "dispatch_ls":
                return {
                    "ok": True,
                    "count": 3,
                    "dispatches": [
                        {
                            "messageID": "aaaa1111-2222-3333-4444-555555555555",
                            "shortID": "aaaa1111",
                            "targetName": "施工Codex",
                            "sequence": 3,
                            "state": "interrupted_uncertain",
                            "archived": False,
                            "expired": False,
                            "requiresForceUncertain": True,
                            "createdAt": "2026-11-26T00:00:00Z",
                            "excerpt": "測試摘錄",
                        },
                        {
                            "messageID": "bbbb2222-3333-4444-5555-666666666666",
                            "shortID": "bbbb2222",
                            "targetName": "舊工作",
                            "sequence": 4,
                            "state": "expired",
                            "archived": True,
                            "expired": True,
                            "requiresForceUncertain": False,
                            "excerpt": "已過期",
                        },
                        {
                            "messageID": "mid01234-3333-4444-5555-666666666666",
                            "shortID": "mid01234",
                            "targetName": "半途工作",
                            "sequence": 5,
                            "state": "interrupted_mid_turn",
                            "archived": False,
                            "expired": False,
                            "requiresForceUncertain": False,
                            "excerpt": "做到一半",
                        },
                    ],
                }
            if cmd == "dispatch_resume":
                if req.get("id") == "mid01234" and not req.get("discard"):
                    return {
                        "ok": False,
                        "midTurn": True,
                        "state": "interrupted_mid_turn",
                        "error": "派工在做到一半時被重啟中斷（可能已部分執行），不提供續跑送出；請檢查後手動重新派工，或加 --discard 標為已處理",
                    }
                if req.get("id") == "bad01234" and req.get("discard"):
                    return {
                        "ok": False,
                        "discarded": False,
                        "unreadableOutbox": True,
                        "error": "寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：/tmp/fake-outbox/bad.json（請人工檢查／備份後處理）",
                    }
                if req.get("discard"):
                    return {
                        "ok": True,
                        "discarded": True,
                        "messageID": "aaaa1111-2222-3333-4444-555555555555",
                        "name": "施工Codex",
                        "state": "cancelled",
                    }
                if req.get("forceUncertain"):
                    return {
                        "ok": True,
                        "resumed": True,
                        "forcedUncertain": True,
                        "parentMessageID": "aaaa1111-2222-3333-4444-555555555555",
                        "messageID": "cccc3333-4444-5555-6666-777777777777",
                        "id": "abcd1234",
                        "name": "施工Codex",
                        "engine": "codex",
                        "warning": "警告：原派工送達狀態不確定，強制續跑可能重複執行或重複改檔",
                    }
                return {
                    "ok": False,
                    "uncertain": True,
                    "error": "派工處於不確定狀態，請加 --force-uncertain 或 --discard",
                }
            return {"ok": False, "error": "unexpected"}

        # 先試真實 AF_UNIX；若在禁止 AF_UNIX 連線的沙盒中則自動切位元組流假 socket 跑完全相同的真實 codenv-todo 程式。
        can_af_unix = False
        probe_path = str(browser_dir / "probe.sock")
        try:
            ps = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ps.bind(probe_path)
            ps.listen(1)
            pc = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            pc.connect(probe_path)
            pc.close()
            ps.close()
            os.unlink(probe_path)
            can_af_unix = True
        except OSError:
            try:
                if os.path.exists(probe_path):
                    os.unlink(probe_path)
            except OSError:
                pass

        if not can_af_unix:
            (browser_dir / "token").write_text("sandbox-token", encoding="utf-8")
            (browser_dir / "socket").write_text(str(browser_dir / "ctl.sock"), encoding="utf-8")
            run_cli_inprocess_fallback(root, browser_dir, env, mode, handle)
            return

        srv = FakeUnixSocketServer(browser_dir, handle)
        try:
            # 1) send 帶自動產生小寫 UUID dispatchID，stdout 含 messageID
            p1 = subprocess.run([sys.executable, cli, "send", "施工Codex", "做任務一"], env=env, capture_output=True, text=True)
            assert_true(p1.returncode == 0, f"send 應成功：{p1.stderr}")
            sent_id = srv.received[-1].get("dispatchID")
            assert_true(sent_id and sent_id == sent_id.lower(), f"send 必帶小寫 dispatchID：{sent_id}")
            assert_true(sent_id in p1.stdout, f"send stdout 必含 messageID：{p1.stdout}")

            # 2) send --dispatch-id 重複送出被拒
            mode["behavior"] = "duplicate"
            p_dup = subprocess.run([sys.executable, cli, "send", "施工Codex", "做任務一", "--dispatch-id", sent_id], env=env, capture_output=True, text=True)
            assert_true(p_dup.returncode != 0, "重複 dispatchID 應非 0 退出")
            assert_true("相同派工 ID 已存在" in p_dup.stderr, f"錯誤訊息不符：{p_dup.stderr}")

            # 3) send --wait 遇 EOF → exit 75，stderr 含 dispatchID= 且不含「舊版 codenv」
            mode["behavior"] = "eof"
            custom_id = "deadbeef-1111-2222-3333-444444444444"
            p_eof = subprocess.run([sys.executable, cli, "send", "施工Codex", "重啟中斷測試", "--wait", "--dispatch-id", custom_id], env=env, capture_output=True, text=True)
            assert_true(p_eof.returncode == 75, f"send --wait 遇 EOF 應以 75 退出，實得 {p_eof.returncode}，stderr={p_eof.stderr}")
            assert_true(f"dispatchID={custom_id}" in p_eof.stderr, f"EOF stderr 應含 dispatchID=：{p_eof.stderr}")
            assert_true("舊版 codenv" not in p_eof.stderr, f"EOF stderr 不得出現「舊版 codenv」：{p_eof.stderr}")

            # 4) dispatch ls
            mode["behavior"] = "ok"
            p_ls = subprocess.run([sys.executable, cli, "dispatch", "ls", "--team", "--target", "施工Codex"], env=env, capture_output=True, text=True)
            assert_true(p_ls.returncode == 0, f"dispatch ls 應成功：{p_ls.stderr}")
            ls_req = srv.received[-1]
            assert_true(set(ls_req.keys()) <= {"token", "cmd", "conv", "target", "team"}, f"dispatch_ls 夾帶多餘鍵：{ls_req.keys()}")
            assert_true(ls_req.get("team") is True and ls_req.get("target") == "施工Codex", f"dispatch_ls 參數不符：{ls_req}")
            assert_true("interrupted_uncertain" in p_ls.stdout and "--force-uncertain" in p_ls.stdout, f"dispatch ls 缺少不確定提示：{p_ls.stdout}")
            assert_true("已封存" in p_ls.stdout and "已過期" in p_ls.stdout, f"dispatch ls 缺少封存／過期標示：{p_ls.stdout}")
            assert_true("interrupted_mid_turn" in p_ls.stdout and "標為已處理" in p_ls.stdout, f"dispatch ls 缺少 mid_turn 提示：{p_ls.stdout}")

            # 5) dispatch resume 參數互斥與未知參數拒絕（不碰 socket）
            count_before = len(srv.received)
            p_mutex = subprocess.run([sys.executable, cli, "dispatch", "resume", "aaaa1111", "--force-uncertain", "--discard"], env=env, capture_output=True, text=True)
            assert_true(p_mutex.returncode != 0, "--force-uncertain 與 --discard 互斥應失敗")
            p_badflag = subprocess.run([sys.executable, cli, "dispatch", "resume", "aaaa1111", "--text", "惡意改字"], env=env, capture_output=True, text=True)
            assert_true(p_badflag.returncode != 0, "dispatch resume 夾帶未知 --text 旗標應失敗")
            assert_true(len(srv.received) == count_before, "互斥與未知旗標應在 CLI 即攔截不送 socket")

            # 6) dispatch resume --force-uncertain 僅送白名單鍵且輸出含重複執行警告
            p_force = subprocess.run([sys.executable, cli, "dispatch", "resume", "aaaa1111", "--force-uncertain"], env=env, capture_output=True, text=True)
            assert_true(p_force.returncode == 0, f"強制續跑應成功：{p_force.stderr}")
            res_req = srv.received[-1]
            assert_true(set(res_req.keys()) == {"token", "cmd", "conv", "id", "discard", "forceUncertain"}, f"dispatch_resume 鍵名須嚴格符合白名單：{res_req.keys()}")
            assert_true("可能重複執行" in p_force.stdout and "可能重複執行" in p_force.stderr, f"強制續跑輸出必含重複執行警告：{p_force.stdout} / {p_force.stderr}")

            # 7) dispatch resume --discard
            p_disc = subprocess.run([sys.executable, cli, "dispatch", "resume", "aaaa1111", "--discard"], env=env, capture_output=True, text=True)
            assert_true(p_disc.returncode == 0, f"--discard 應成功：{p_disc.stderr}")
            assert_true("cancelled" in p_disc.stdout, f"--discard 輸出應含 cancelled：{p_disc.stdout}")

            # 8) interrupted_mid_turn 續跑被拒並提示 --discard
            p_mid = subprocess.run([sys.executable, cli, "dispatch", "resume", "mid01234"], env=env, capture_output=True, text=True)
            assert_true(p_mid.returncode != 0 and "--discard" in p_mid.stderr, f"mid_turn 續跑應被拒並提示 --discard：{p_mid.returncode} {p_mid.stderr}")

            # 9) --discard 遇 unreadable 寄件匣檔 fail-closed（非 0 退出，stderr 含未刪除與路徑）
            p_bad = subprocess.run([sys.executable, cli, "dispatch", "resume", "bad01234", "--discard"], env=env, capture_output=True, text=True)
            assert_true(
                p_bad.returncode != 0
                and "寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：" in p_bad.stderr
                and "/tmp/fake-outbox/bad.json" in p_bad.stderr
                and "（請人工檢查／備份後處理）" in p_bad.stderr,
                f"unreadable --discard 應 fail-closed 並回傳檔案路徑：{p_bad.returncode} {p_bad.stderr}",
            )
        finally:
            srv.close()


def main():
    if len(sys.argv) < 3:
        print("用法：dispatch-resume-logic.py <CASE_ID> <REPO_ROOT>", file=sys.stderr)
        sys.exit(2)
    case_id = sys.argv[1]
    root = Path(sys.argv[2]).resolve()
    if case_id != "C591":
        print(f"未知案例：{case_id}", file=sys.stderr)
        sys.exit(1)
    run_static_contract_checks(root)
    run_cli_socket_tests(root)
    print("斷言通過 C591（靜態契約＋CLI EOF 75＋dispatch ls/resume 嚴格白名單與警告）")


if __name__ == "__main__":
    main()
