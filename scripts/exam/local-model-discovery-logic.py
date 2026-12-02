#!/usr/bin/env python3
"""C633：本機模型自動偵測靜態契約與 fake oMLX 父程序監看驗證。"""

import json
import os
import shlex
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def require(condition, message):
    if not condition:
        raise AssertionError(message)
    print(f"  斷言通過：{message}")


def read(root, relative):
    return (root / relative).read_text(encoding="utf-8")


def static_contract(root):
    discovery = read(root, "Sources/Workbench/LocalModelDiscovery.swift")
    bridge = read(root, "Sources/Workbench/LocalBridge.swift")
    edition = read(root, "Sources/Workbench/Edition.swift")
    harness = read(root, "Sources/Workbench/TestHarness.swift")
    pane = read(root, "Sources/Workbench/ChatPane.swift")
    popover = read(root, "Sources/Workbench/ModelPopover.swift")
    tests = read(root, "Tests/WorkbenchTests/LocalModelDiscoveryTests.swift")
    plist = read(root, "Info.plist")
    public_export = read(root, "scripts/export-public.sh")

    checks = [
        ("static func modelID(fromCacheDirectoryName", "只轉第一個 HF `--` 分隔符"),
        ("static func sizeGB(_ bytes: Int64)", "模型 blob 位元組數向上換算 GiB"),
        ("newestCompleteSnapshot(in:", "依 snapshot mtime 選最新完整快照"),
        ("chat_template.jinja", "只收完整且具 chat template 的未知對話模型"),
        ("modelTypeAliases", "model_type 別名表為明確字串對照"),
        ("private func makeFingerprint()", "快取指紋覆蓋模型目錄、blobs、snapshots 與環境目錄"),
        ("now.timeIntervalSince(lastScanAt) < 2", "兩秒內避免重複掃描"),
        ("lastFingerprint = fingerprint", "掃描後保存掃描前取得的指紋"),
        ("DispatchQueue.main.sync", "非主執行緒掃描回主執行緒序列化"),
        ("lastResult", "掃描出錯時沿用上次結果"),
        ("loggedModelErrors.insert(key).inserted", "同模型同錯誤只記錄一次"),
        ("else if mlxExecutable || omlxAvailable", "公版沒有任一模型環境時不建立不支援列"),
        ("需要 oMLX 環境但找不到", "區分缺少 oMLX 環境與無法辨認 model_type"),
        ("static func omlxLaunchConfiguration", "oMLX 啟動參數可純邏輯測試"),
        ("static func streamParts(in delta:", "reasoning 與 reasoning_content 共用串流解析"),
        ("static func complete(_ snapshot:", "完整權重判斷保留在純邏輯掃描器"),
    ]
    for token, message in checks:
        require(token in discovery, message)

    current = discovery.split("func current(now: Date = Date())", 1)[1].split("\n    private func makeFingerprint", 1)[0]
    require(current.index("now.timeIntervalSince(lastScanAt) < 2") < current.index("makeFingerprint()"),
            "節流檢查在計算指紋之前，不會先 stat")
    complete = discovery.split("static func complete(_ snapshot:", 1)[1].split("\n    }", 1)[0]
    require('object["weight_map"] as? [String: String]' in complete and "!map.isEmpty" not in complete,
            "weight_map 完成判斷維持修前空 map 語意")

    for token, message in [
        ("Model(id: \"mlx-community/Inkling-2-Mini-oQ3e-mtp\"", "Inkling 覆寫表固定列為 oMLX 模型"),
        ("tools: false, engine: .omlx, maxTokens: 8192", "Inkling 關工具並設定 8192 max_tokens 下限"),
        ("static func defaultInfo(for id:", "未知模型 info 使用安全預設"),
        ("models.first(where: { $0.id == model })", "已知模型 info 優先採用覆寫值"),
        ("static var hasModelEnvironment:", "執行環境都不可用時不顯示不支援模型"),
        ("static func orderedModels(from candidatesList:", "已知覆寫排序與新模型排序分開"),
        ("static func availableModels(from candidates:", "available 只收可啟動候選"),
        ("static func omlxBasePath(isTestMode:", "正式與測試 base path 可注入測試"),
        ("static func port(isTestMode:", "測試埠使用 LocalServer 的計算結果"),
        ("let allowed = candidates.filter { $0.engine != .omlx }", "封存摘要與預設選模排除 oMLX"),
        ("max(8192, m.maxTokens ?? 8192)", "請求 max_tokens 不低於 8192"),
        ("LocalModelDiscovery.modelIDForOmlx(model)", "oMLX 請求與就緒檢查轉換模型 ID"),
        ("LocalModelDiscovery.streamParts(in: d)", "實際 SSE 解析接兩種思考欄位"),
        ("static let omlxLauncher", "oMLX 使用 main() launcher 並監看父程序"),
        ("SIGTERM", "正常停止向伺服器送 SIGTERM"),
        ("SIGKILL", "12 秒後只強制終止自己的 stopping 程序"),
        ("LocalBridge.omlxBasePath", "oMLX base path 使用 Edition 或隔離暫存路徑"),
    ]:
        require(token in bridge, message)

    require("CodenvOmlxPython" in plist and "tools/local-llm/.venv-inkling/bin/python" in plist,
            "Info.plist 設定 oMLX Python 相對家目錄路徑")
    require("static var omlxPython" in edition and "--test-omlx-python" in edition and "isTestProbeOutput" in bridge,
            "測試 Python 覆寫僅接受 state-dir 內路徑")
    require("--local-model-discovery-probe" in harness and "isTestProbeOutput(output, inside: stateRoot)" in harness,
            "偵測結果 hook 限定 state-dir 內輸出")
    require("--local-model-orphan-probe" in harness and "startOmlxParentWatchProbe" in harness,
            "父程序監看 hook 只能由隔離測試模式啟動")
    require("LocalBridge.hasModelEnvironment ? LocalBridge.unsupported : []" in pane
            and "disabled: true" in pane and "不支援（\\(item.reason)）" in pane and ".disabled(row.disabled)" in popover,
            "不支援模型灰字顯示原因並停用選取")
    require("CodenvOmlxPython" in public_export, "公版匯出會刪除私人 oMLX Python 設定")

    test_names = [
        "testKnownModelUsesExactOverrideSettings",
        "testUnknownQwenDialogUsesToolsAndBlobSizeDefaults",
        "testEngineSelectionUnsupportedAndMissingTemplateRules",
        "testPublicBuildHidesUnsupportedAndKnownInfoUsesOverrideWithoutCandidate",
        "testUnsupportedDialogDoesNotHideValidCandidate",
        "testIncompleteMissingShardsAndCorruptConfigAreIgnored",
        "testOneBadModelDirectoryDoesNotAbortFirstScanOrDuplicateErrorLog",
        "testKnownOrderingAndDefaultSelectionExcludeOmlx",
        "testOmlxOnlyModelIsAvailableButNeverDefaultOrArchiveSummary",
        "testFingerprintTracksBlobsAndSnapshotWithoutParentMtimeAndAvoidsRereads",
        "testThrottleDefersCacheChangesUntilTwoSecondsPass",
        "testOmlxLaunchArgumentsEnvironmentAndUnknownInfoDefaults",
        "testStreamParserKeepsReasoningAliasesAndAnswerSeparate",
        "testKillNineParentWithOmlxLauncherExitsWithinFiveSeconds",
        "testAllDiscoveryFixturesStayInTemporaryRootsAndUseTestPort",
    ]
    for index, name in enumerate(test_names, start=1):
        require(f"func {name}()" in tests, f"8.1 第 {index} 條有對應單元測試 {name}")
    require("func testNewestCompleteSnapshotWinsByDirectoryModificationDate()" in tests,
            "多個 snapshot 時會按資料夾 mtime 選最新完整版本")
    require("func testMemoryGuard507IsNotRetried()" in tests,
            "HTTP 507 記憶護欄有不重試單元斷言")
    require("伺服器回 507：記憶護欄" in tests, "507 測試餵入 request() 實際錯誤格式")
    require("HTTP 507" not in read(root, "Sources/Workbench/RetryPolicy.swift"), "記憶護欄 507 不會進入可重試錯誤清單")
    require("kill(parent.processIdentifier, SIGKILL)" in tests and "LocalServer.omlxLauncher" in tests,
            "kill -9 測試只殺假 App 父程序並沿用 oMLX launcher")


def process_state(pid):
    result = subprocess.run(["ps", "-p", str(pid), "-o", "stat=,command="], capture_output=True, text=True)
    if result.returncode != 0 or not result.stdout.strip():
        return None
    state, _, command = result.stdout.strip().partition(" ")
    return state, command


def agy_processes():
    result = subprocess.run(["pgrep", "-fl", "agy -p="], capture_output=True, text=True)
    matches = set()
    for line in result.stdout.splitlines():
        fields = line.strip().split(None, 1)
        if len(fields) != 2:
            continue
        try:
            matches.add(int(fields[0]))
        except ValueError:
            pass
    return matches


def run_fake_app_kill(root):
    raw_app = os.environ.get("EXAM_APP", "").strip()
    require(bool(raw_app), "C633 kill -9 驗證需要 EXAM_APP 測試版 App")
    app = Path(raw_app).expanduser().resolve()
    production_app = (Path.home() / "Applications/codenv.app").resolve()
    require(app != production_app and app.is_dir(), "EXAM_APP 是存在的測試版 App")
    binary = app / "Contents/MacOS/Workbench"
    require(binary.is_file() and os.access(binary, os.X_OK), "測試版 Workbench 執行檔存在")

    temp_root = Path(tempfile.mkdtemp(prefix="codenv-exam-c632-", dir="/private/tmp"))
    state = temp_root / "state"
    cache = state / "hf-cache"
    snapshot = cache / "models--mlx-community--Inkling-2-Mini-oQ3e-mtp/snapshots/fake-revision"
    blobs = snapshot.parent.parent / "blobs"
    fake_site = state / "fake-site"
    fake_cli = fake_site / "omlx"
    output = state / "orphan-probe.json"
    local_python_root = state / "fake-local-env"
    fake_local_python = local_python_root / "bin/python"
    fake_python = state / "fake-omlx-python"
    fake_agy = state / "fake-agy"
    state.mkdir(parents=True)
    snapshot.mkdir(parents=True)
    blobs.mkdir(parents=True)
    fake_cli.mkdir(parents=True)
    (local_python_root / "bin").mkdir(parents=True)
    (state / ".claude").mkdir()
    (state / "compact-state").mkdir()
    (snapshot / "config.json").write_text('{"model_type":"inkling2_loop"}', encoding="utf-8")
    (snapshot / "model.safetensors").write_bytes(b"fake-weights")
    (blobs / "fake-weight").write_bytes(b"fake-weights")
    (fake_cli / "__init__.py").write_text("", encoding="utf-8")
    ready_file = state / "fake-omlx-ready"
    (fake_cli / "cli.py").write_text("import time\ndef main():\n    open(" + repr(str(ready_file)) + ", \"w\").close()\n    time.sleep(60)\n", encoding="utf-8")

    python_wrapper = "#!/bin/sh\nexport PYTHONPATH=" + shlex.quote(str(fake_site)) + "\nexec " + shlex.quote(sys.executable) + " \"$@\"\n"
    fake_local_python.write_text("#!/bin/sh\nexec " + shlex.quote(sys.executable) + " \"$@\"\n", encoding="utf-8")
    fake_python.write_text(python_wrapper, encoding="utf-8")
    fake_agy.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    fake_local_python.chmod(0o755)
    fake_python.chmod(0o755)
    fake_agy.chmod(0o755)

    production_support = Path.home() / "Library/Application Support/codenv"
    before_listing = sorted(entry.name for entry in production_support.iterdir()) if production_support.is_dir() else []
    agy_before = agy_processes()
    env = dict(os.environ)
    env["CODENV_COMPACT_DIR"] = str(state / "compact-state")
    env["CODENV_POOL_USAGE_FILE"] = str(state / "pool-usage.json")
    args = [
        "open", "-g", "-n", str(app), "--args",
        "--state-dir", str(state), "--test-screen", "ipad", "--background", "--test-hidden",
        "-NSAppSleepDisabled", "YES", "-ApplePersistenceIgnoreState", "YES", "-interfaceFont", "",
        "--claude-home", str(state / ".claude"), "--agy-bin", str(fake_agy),
        "--hf-hub-cache-dir", str(cache), "--test-local-python", str(fake_local_python),
        "--test-omlx-python", str(fake_python),
        "--local-model-orphan-probe", str(output),
    ]

    app_pid = None
    omlx_pid = None
    try:
        subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if output.is_file():
                try:
                    payload = json.loads(output.read_text(encoding="utf-8"))
                    app_pid = int(payload["appPID"])
                    omlx_pid = int(payload["omlxPID"])
                    if payload.get("launcherStarted") and payload.get("port") == 8792:
                        break
                except (OSError, ValueError, KeyError, json.JSONDecodeError):
                    pass
            time.sleep(0.1)
        require(app_pid is not None and omlx_pid is not None, "測試 App 以 8792 與 fake oMLX launcher 寫出 PID")
        state_info = process_state(app_pid)
        require(state_info is not None and str(binary) in state_info[1] and "--state-dir" in state_info[1],
                "只對指定隔離 state-dir 的測試 App 發 SIGKILL")
        # 啟動器第一行 os.getppid() 要先跑過（假 main 寫出就緒檔）才殺 App；否則子程序記到的「父親」已是 1（只有測試會這麼快殺）
        ready_deadline = time.monotonic() + 10
        while time.monotonic() < ready_deadline and not ready_file.exists():
            time.sleep(0.05)
        require(ready_file.exists(), "fake oMLX 已進到 main()（啟動器已記下父程序）")
        os.kill(app_pid, signal.SIGKILL)
        app_gone_deadline = time.monotonic() + 5
        while time.monotonic() < app_gone_deadline and process_state(app_pid) is not None:
            time.sleep(0.1)
        require(process_state(app_pid) is None, "測試 App 已被 kill -9 結束")

        child_deadline = time.monotonic() + 5
        child_state = process_state(omlx_pid)
        while time.monotonic() < child_deadline and child_state is not None and not child_state[0].startswith("Z"):
            time.sleep(0.1)
            child_state = process_state(omlx_pid)
        require(child_state is None or child_state[0].startswith("Z"), "fake oMLX 在 App 被 kill -9 後 5 秒內結束")
        require(not (agy_processes() - agy_before), "沒有啟動真正的 agy -p= 子程序")
        after_listing = sorted(entry.name for entry in production_support.iterdir()) if production_support.is_dir() else []
        require(after_listing == before_listing, "正式 Application Support 頂層清單未改變")
    finally:
        if app_pid is not None and process_state(app_pid) is not None:
            try:
                os.kill(app_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        if omlx_pid is not None:
            state_info = process_state(omlx_pid)
            if state_info is not None and not state_info[0].startswith("Z"):
                try:
                    os.kill(omlx_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        # 保留暫存目錄供收件的人檢查；不刪測試產物。
        print(f"暫存保留：{temp_root}")


def main():
    if len(sys.argv) != 3:
        raise SystemExit("用法：local-model-discovery-logic.py <CASE_ID> <REPO_ROOT>")
    case_id, root_arg = sys.argv[1:]
    require(case_id == "C633", f"考卷案例為 C633（收到 {case_id}）")
    root = Path(root_arg).resolve()
    static_contract(root)
    run_fake_app_kill(root)
    print("通過 C633 靜態契約與 fake oMLX 父程序監看驗證")


if __name__ == "__main__":
    main()
