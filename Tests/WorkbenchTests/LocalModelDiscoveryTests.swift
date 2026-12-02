import Foundation
import XCTest
@testable import Workbench

final class LocalModelDiscoveryTests: XCTestCase {
    private var temporaryRoot: URL!
    private var cacheRoot: URL!
    private var mlxPython: String!
    private var omlxPython: String!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-test-local-model-discovery-\(UUID().uuidString)", isDirectory: true)
        cacheRoot = temporaryRoot.appendingPathComponent("hf-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        mlxPython = try makePythonEnvironment(name: "mlx", lmModules: ["qwen3_5"], vlmModels: ["qwen3_5"])
        omlxPython = try makeExecutable(name: "fake-omlx-python")
    }

    override func tearDownWithError() throws {
        if let temporaryRoot { try? FileManager.default.removeItem(at: temporaryRoot) }
    }

    func testKnownModelUsesExactOverrideSettings() throws {
        let overrides = LocalBridge.models
        XCTAssertEqual(overrides.count, 8)
        XCTAssertEqual(Array(overrides.prefix(7)).map(\.id), [
            LocalBridge.boltModel,
            "LiquidAI/LFM2.5-24B-A2B-MLX-4bit",
            "mlx-community/Qwen3-VL-30B-A3B-Instruct-4bit",
            "mlx-community/Qwen3.5-4B-MLX-4bit",
            "mlx-community/gemma-3-4b-it-qat-4bit",
            "mlx-community/Ministral-3-3B-Instruct-2512-4bit",
            "MXLouis/Llama-Breeze2-3B-Instruct-Text-mlx-8Bit",
        ])
        let expected: [(LocalBridge.Think, Double, Bool, Bool, Int, LocalModelDiscovery.Engine, Int?)] = [
            (.qwen, 1.0, true, false, 8, .mlxLM, nil),
            (.lfm, 0.1, true, false, 14, .mlxLM, nil),
            (.none, 0.7, true, true, 17, .mlxVLM, nil),
            (.qwen, 0.7, true, true, 3, .mlxVLM, nil),
            (.none, 1.0, false, true, 3, .mlxVLM, nil),
            (.none, 0.15, false, true, 3, .mlxVLM, nil),
            (.none, 0.7, false, false, 4, .mlxLM, nil),
            (.none, 1.0, false, false, 13, .omlx, 8192),
        ]
        for (model, values) in zip(overrides, expected) {
            XCTAssertEqual(model.think, values.0, model.id)
            XCTAssertEqual(model.temperature, values.1, model.id)
            XCTAssertEqual(model.tools, values.2, model.id)
            XCTAssertEqual(model.vision, values.3, model.id)
            XCTAssertEqual(model.gb, values.4, model.id)
            XCTAssertEqual(model.engine, values.5, model.id)
            XCTAssertEqual(model.maxTokens, values.6, model.id)
            _ = try makeModel(id: model.id, modelType: model.id == LocalBridge.boltModel ? nil : "gemma4", chatTemplate: false)
        }

        let knownIDs = Set(overrides.map(\.id))
        let candidates = makeScanner(knownIDs: knownIDs).current(now: Date(timeIntervalSince1970: 100)).candidates
        let cachedOverrides = LocalBridge.orderedModels(from: candidates)
        XCTAssertEqual(cachedOverrides.map(\.id), overrides.map(\.id), "完整的已知快取套用固定覆寫順序")
        for (model, values) in zip(cachedOverrides, expected) {
            XCTAssertEqual(model.think, values.0, model.id)
            XCTAssertEqual(model.temperature, values.1, model.id)
            XCTAssertEqual(model.tools, values.2, model.id)
            XCTAssertEqual(model.vision, values.3, model.id)
            XCTAssertEqual(model.engine, values.5, model.id)
        }
    }

    func testUnknownQwenDialogUsesToolsAndBlobSizeDefaults() throws {
        let id = "example.test/qwen3_5-small"
        _ = try makeModel(id: id, modelType: "qwen3_5", chatTemplate: true, blobBytes: 0)
        let result = makeScanner(knownIDs: []).current(now: Date(timeIntervalSince1970: 100))
        let candidate = try XCTUnwrap(result.candidates.first { $0.id == id })
        XCTAssertEqual(candidate.engine, .mlxLM)
        XCTAssertFalse(candidate.vision)
        let model = LocalBridge.discoveredModel(candidate)
        XCTAssertEqual(model.think, .none)
        XCTAssertEqual(model.temperature, 0.7)
        XCTAssertTrue(model.tools)
        XCTAssertEqual(model.gb, 1)
        XCTAssertEqual(LocalBridge.levels(id, in: [model]), [])
        XCTAssertEqual(LocalModelDiscovery.sizeGB(0), 1)
        XCTAssertEqual(LocalModelDiscovery.sizeGB(1), 1)
        XCTAssertEqual(LocalModelDiscovery.sizeGB(1_073_741_824), 1)
        XCTAssertEqual(LocalModelDiscovery.sizeGB(1_073_741_825), 2)
    }

    func testEngineSelectionUnsupportedAndMissingTemplateRules() throws {
        let inklingID = "example.test/inkling-test"
        let unknownID = "example.test/foo_unknown"
        let ignoredID = "example.test/embedding-no-template"
        _ = try makeModel(id: inklingID, modelType: "inkling2_loop", chatTemplate: true)
        _ = try makeModel(id: unknownID, modelType: "foo_unknown", chatTemplate: true)
        _ = try makeModel(id: ignoredID, modelType: "foo_unknown", chatTemplate: false)

        let withOmlx = makeScanner(knownIDs: [], omlxModelTypes: ["inkling2_loop"]).current(now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(withOmlx.candidates.first(where: { $0.id == inklingID })?.engine, .omlx)
        XCTAssertTrue(withOmlx.unsupported.contains { $0.id == unknownID })
        XCTAssertFalse(withOmlx.unsupported.contains { $0.id == ignoredID })

        let withoutOmlx = makeScanner(knownIDs: [], omlxModelTypes: ["inkling2_loop"], omlxPythonPath: "/does-not-exist/fake-python")
            .current(now: Date(timeIntervalSince1970: 100))
        XCTAssertFalse(withoutOmlx.candidates.contains { $0.id == inklingID })
        XCTAssertEqual(withoutOmlx.unsupported.first(where: { $0.id == inklingID })?.reason,
                       "需要 oMLX 環境但找不到（model_type=inkling2_loop）")
        XCTAssertTrue(withOmlx.unsupported.first(where: { $0.id == unknownID })?.reason.contains("無法判斷可用引擎") == true)
    }

    func testPublicBuildHidesUnsupportedAndKnownInfoUsesOverrideWithoutCandidate() throws {
        let unknownID = "example.test/unknown-without-environments"
        _ = try makeModel(id: unknownID, modelType: "foo_unknown", chatTemplate: true)
        let result = makeScanner(knownIDs: [], mlxPythonPath: "/does-not-exist/mlx-python",
                                 omlxPythonPath: "/does-not-exist/omlx-python")
            .current(now: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(result.unsupported.isEmpty)
        let available = LocalBridge.availableModels(from: LocalBridge.orderedModels(from: result.candidates), canLaunch: { _ in false })
        XCTAssertTrue(available.isEmpty)

        let known = try XCTUnwrap(LocalBridge.models.first)
        let info = LocalBridge.info(known.id, in: [])
        XCTAssertEqual(info.id, known.id)
        XCTAssertEqual(info.think, known.think)
        XCTAssertEqual(info.temperature, known.temperature)
        XCTAssertEqual(info.tools, known.tools)
        XCTAssertEqual(info.engine, known.engine)
    }

    func testUnsupportedDialogDoesNotHideValidCandidate() throws {
        let validID = "example.test/qwen3_5-valid"
        let unsupportedID = "example.test/foo_unknown"
        let ignoredID = "example.test/no-template"
        _ = try makeModel(id: validID, modelType: "qwen3_5", chatTemplate: true)
        _ = try makeModel(id: unsupportedID, modelType: "foo_unknown", chatTemplate: true)
        _ = try makeModel(id: ignoredID, modelType: "foo_unknown", chatTemplate: false)
        let result = makeScanner(knownIDs: []).current(now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(result.candidates.map(\.id), [validID])
        XCTAssertEqual(result.unsupported.map(\.id), [unsupportedID])
        let available = LocalBridge.availableModels(from: LocalBridge.orderedModels(from: result.candidates), canLaunch: { _ in true })
        XCTAssertEqual(available.map(\.id), [validID])
        XCTAssertFalse(available.contains { $0.id == unsupportedID || $0.id == ignoredID })
        XCTAssertEqual(LocalBridge.defaultModel(in: available)?.id, validID)
        XCTAssertEqual(LocalBridge.archiveSummaryModel(in: available)?.id, validID)
    }

    func testIncompleteMissingShardsAndCorruptConfigAreIgnored() throws {
        let partial = try makeModel(id: "example.test/partial", modelType: "qwen3_5", chatTemplate: true,
                                    incompleteBlob: true, completeWeights: true)
        let shards = try makeModel(id: "example.test/missing-shards", modelType: "qwen3_5", chatTemplate: true,
                                   completeWeights: false, weightMap: ["model-00001-of-00002.safetensors", "model-00002-of-00002.safetensors"])
        let corrupt = try makeModel(id: "example.test/corrupt", modelType: "qwen3_5", chatTemplate: true,
                                    completeWeights: true, configContents: "{")
        let noType = try makeModel(id: "example.test/no-model-type", modelType: nil, chatTemplate: true)
        let emptyWeightMap = try makeModel(id: "example.test/empty-weight-map", modelType: "qwen3_5", chatTemplate: true,
                                           completeWeights: false, weightMap: [])
        XCTAssertFalse(LocalModelDiscovery.complete(partial))
        XCTAssertFalse(LocalModelDiscovery.complete(shards))
        XCTAssertTrue(LocalModelDiscovery.complete(corrupt))
        XCTAssertTrue(LocalModelDiscovery.complete(noType))
        XCTAssertTrue(LocalModelDiscovery.complete(emptyWeightMap))
        let result = makeScanner(knownIDs: []).current(now: Date(timeIntervalSince1970: 100))
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let excluded = Set([partial, shards, corrupt, noType].map(resolved))
        XCTAssertFalse(result.candidates.contains { excluded.contains(resolved($0.snapshot)) })
        XCTAssertTrue(result.candidates.contains { resolved($0.snapshot) == resolved(emptyWeightMap) }, "空 weight_map 延續修前完整判斷")
        XCTAssertTrue(result.unsupported.isEmpty)
    }

    func testOneBadModelDirectoryDoesNotAbortFirstScanOrDuplicateErrorLog() throws {
        let validID = "example.test/valid-beside-bad-config"
        _ = try makeModel(id: validID, modelType: "qwen3_5", chatTemplate: true)

        let badModelDirectory = cacheRoot.appendingPathComponent("models--example.test--bad-config-directory", isDirectory: true)
        let badSnapshot = badModelDirectory.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: badSnapshot.appendingPathComponent("config.json", isDirectory: true),
                                               withIntermediateDirectories: true)
        try Data("x".utf8).write(to: badSnapshot.appendingPathComponent("model.safetensors"))
        let blobs = badModelDirectory.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: blobs.appendingPathComponent("weight"))

        var loggedErrors: [String] = []
        let scanner = makeScanner(knownIDs: [], logError: { loggedErrors.append($0) })
        let first = scanner.current(now: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(first.candidates.map(\.id), [validID], "首次掃描仍應列出其他合法模型")
        XCTAssertEqual(loggedErrors.count, 1)

        _ = try makeModel(id: "example.test/second-valid", modelType: "qwen3_5", chatTemplate: true)
        let rescanned = scanner.current(now: Date(timeIntervalSince1970: 103))
        XCTAssertTrue(rescanned.candidates.contains { $0.id == "example.test/second-valid" })
        XCTAssertEqual(loggedErrors.count, 1, "同一模型同一錯誤只記錄一次")
    }

    func testKnownOrderingAndDefaultSelectionExcludeOmlx() throws {
        let overrides = LocalBridge.models
        let knownIDs = Set(overrides.map(\.id))
        for model in overrides {
            _ = try makeModel(id: model.id, modelType: "gemma4", chatTemplate: false)
        }
        _ = try makeModel(id: "example.test/zulu-model", modelType: "qwen3_5", chatTemplate: true)
        _ = try makeModel(id: "example.test/alpha-model", modelType: "qwen3_5", chatTemplate: true)
        let result = makeScanner(knownIDs: knownIDs).current(now: Date(timeIntervalSince1970: 100))
        let models = LocalBridge.orderedModels(from: result.candidates)
        XCTAssertEqual(Array(models.prefix(7)).map(\.id), Array(overrides.prefix(7)).map(\.id))
        XCTAssertEqual(models[7].id, overrides[7].id)
        XCTAssertEqual(Array(models.suffix(2)).map(\.name), ["alpha-model", "zulu-model"])
        XCTAssertNotEqual(LocalBridge.defaultModel(in: models)?.engine, .omlx)
        XCTAssertNotEqual(LocalBridge.archiveSummaryModel(in: models)?.engine, .omlx)

        let unknownID = "example.test/alpha-model"
        let withoutBolt = models.filter { $0.id == overrides[1].id || $0.id == unknownID }
        XCTAssertFalse(withoutBolt.contains { $0.id == LocalBridge.boltModel })
        XCTAssertTrue(withoutBolt.contains { $0.id == unknownID })
        XCTAssertEqual(LocalBridge.defaultModel(in: withoutBolt)?.id, overrides[1].id)
        XCTAssertEqual(LocalBridge.archiveSummaryModel(in: withoutBolt)?.id, overrides[1].id)
    }

    func testOmlxOnlyModelIsAvailableButNeverDefaultOrArchiveSummary() throws {
        let inkling = try XCTUnwrap(LocalBridge.models.first { $0.engine == .omlx })
        _ = try makeModel(id: inkling.id, modelType: nil, chatTemplate: false)
        let result = makeScanner(knownIDs: Set(LocalBridge.models.map(\.id)))
            .current(now: Date(timeIntervalSince1970: 100))
        let cached = LocalBridge.orderedModels(from: result.candidates)
        XCTAssertEqual(cached.map(\.id), [inkling.id])
        let available = LocalBridge.availableModels(from: cached, canLaunch: { $0 == .omlx })
        XCTAssertEqual(available.map(\.id), [inkling.id])
        XCTAssertNil(LocalBridge.defaultModel(in: available))
        XCTAssertNil(LocalBridge.archiveSummaryModel(in: available))
    }

    func testFingerprintTracksBlobsAndSnapshotWithoutParentMtimeAndAvoidsRereads() throws {
        var reads = 0
        let completeID = "example.test/complete"
        _ = try makeModel(id: completeID, modelType: "qwen3_5", chatTemplate: true)
        let stableScanner = makeScanner(knownIDs: [], onConfigRead: { reads += 1 })
        let first = stableScanner.current(now: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(first.candidates.contains { $0.id == completeID })
        let readsAfterFirstScan = reads
        _ = stableScanner.current(now: Date(timeIntervalSince1970: 103))
        XCTAssertEqual(reads, readsAfterFirstScan, "指紋未變時不得再次讀 config.json")

        let downloadingID = "example.test/downloading"
        let modelDirectory = cacheRoot.appendingPathComponent("models--example.test--downloading", isDirectory: true)
        let blobs = modelDirectory.appendingPathComponent("blobs", isDirectory: true)
        let snapshot = modelDirectory.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data(#"{"model_type":"qwen3_5"}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data(#"{"chat_template":"{{ messages }}"}"#.utf8).write(to: snapshot.appendingPathComponent("tokenizer_config.json"))
        try Data().write(to: blobs.appendingPathComponent("weight.incomplete"))
        let parentTime = Date(timeIntervalSince1970: 5)
        try FileManager.default.setAttributes([.modificationDate: parentTime], ofItemAtPath: modelDirectory.path)
        let downloadScanner = makeScanner(knownIDs: [])
        XCTAssertFalse(downloadScanner.current(now: Date(timeIntervalSince1970: 200)).candidates.contains { $0.id == downloadingID })
        try FileManager.default.removeItem(at: blobs.appendingPathComponent("weight.incomplete"))
        try Data("x".utf8).write(to: blobs.appendingPathComponent("weight"))
        try Data("x".utf8).write(to: snapshot.appendingPathComponent("model.safetensors"))
        let parentTimeAfter = try XCTUnwrap((try FileManager.default.attributesOfItem(atPath: modelDirectory.path)[.modificationDate] as? Date))
        XCTAssertEqual(parentTimeAfter, parentTime)
        let refreshed = downloadScanner.current(now: Date(timeIntervalSince1970: 203))
        XCTAssertTrue(refreshed.candidates.contains { $0.id == downloadingID })
    }

    func testThrottleDefersCacheChangesUntilTwoSecondsPass() throws {
        let scanner = makeScanner(knownIDs: [])
        let initial = scanner.current(now: Date(timeIntervalSince1970: 100))
        XCTAssertTrue(initial.candidates.isEmpty)

        let addedID = "example.test/added-during-throttle"
        _ = try makeModel(id: addedID, modelType: "qwen3_5", chatTemplate: true)
        let throttled = scanner.current(now: Date(timeIntervalSince1970: 101.5))
        XCTAssertFalse(throttled.candidates.contains { $0.id == addedID }, "兩秒內沿用上次結果")

        let refreshed = scanner.current(now: Date(timeIntervalSince1970: 102.1))
        XCTAssertTrue(refreshed.candidates.contains { $0.id == addedID }, "超過兩秒後偵測快取變動")
    }

    func testThrottleAlsoAppliesAfterAnUnchangedFingerprintCheck() throws {
        let scanner = makeScanner(knownIDs: [])
        _ = scanner.current(now: Date(timeIntervalSince1970: 100))
        _ = scanner.current(now: Date(timeIntervalSince1970: 103))   // 指紋沒變：不重掃，但這次檢查也要算進節流起點

        let addedID = "example.test/added-after-unchanged-check"
        _ = try makeModel(id: addedID, modelType: "qwen3_5", chatTemplate: true)
        let throttled = scanner.current(now: Date(timeIntervalSince1970: 104))
        XCTAssertFalse(throttled.candidates.contains { $0.id == addedID }, "指紋沒變的檢查之後兩秒內也不再 stat")
        let refreshed = scanner.current(now: Date(timeIntervalSince1970: 105.1))
        XCTAssertTrue(refreshed.candidates.contains { $0.id == addedID })
    }

    func testNewestCompleteSnapshotWinsByDirectoryModificationDate() throws {
        let modelDirectory = cacheRoot.appendingPathComponent("models--example.test--multiple-revisions", isDirectory: true)
        let snapshots = modelDirectory.appendingPathComponent("snapshots", isDirectory: true)
        let olderComplete = snapshots.appendingPathComponent("older-complete", isDirectory: true)
        let newerComplete = snapshots.appendingPathComponent("newer-complete", isDirectory: true)
        let newestIncomplete = snapshots.appendingPathComponent("newest-incomplete", isDirectory: true)
        for (snapshot, complete) in [(olderComplete, true), (newerComplete, true), (newestIncomplete, false)] {
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            try Data(#"{"model_type":"qwen3_5"}"#.utf8).write(to: snapshot.appendingPathComponent("config.json"))
            try Data(#"{"chat_template":"{{ messages }}"}"#.utf8).write(to: snapshot.appendingPathComponent("tokenizer_config.json"))
            if complete { try Data("x".utf8).write(to: snapshot.appendingPathComponent("model.safetensors")) }
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: olderComplete.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: newerComplete.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 300)], ofItemAtPath: newestIncomplete.path)

        let result = makeScanner(knownIDs: []).current(now: Date(timeIntervalSince1970: 400))
        XCTAssertEqual(result.candidates.first?.snapshot.resolvingSymlinksInPath().path, newerComplete.resolvingSymlinksInPath().path,
                       "最新 snapshot 不完整時，應取 mtime 次新的完整 snapshot")
    }

    func testOmlxLaunchArgumentsEnvironmentAndUnknownInfoDefaults() throws {
        let fakeSupport = temporaryRoot.appendingPathComponent("fake-support/omlx", isDirectory: true)
        let fakeTemporary = temporaryRoot.appendingPathComponent("fake-temporary", isDirectory: true)
        var supportLookups = 0
        let formalBase = LocalBridge.omlxBasePath(isTestMode: false, supportDirectory: {
            supportLookups += 1
            return fakeSupport
        }, temporaryDirectory: fakeTemporary)
        let testBase = LocalBridge.omlxBasePath(isTestMode: true, supportDirectory: {
            supportLookups += 1
            return fakeSupport
        }, temporaryDirectory: fakeTemporary)
        XCTAssertEqual(formalBase, fakeSupport, "正式模式的路徑選擇使用注入的假 Support 路徑")
        XCTAssertEqual(testBase, fakeTemporary.appendingPathComponent("codenv-test-local/omlx", isDirectory: true))
        XCTAssertEqual(supportLookups, 1, "測試模式不呼叫正式 Support 路徑提供器")

        let testPort = LocalServer.port(isTestMode: true)
        let config = LocalModelDiscovery.omlxLaunchConfiguration(cacheRoot: cacheRoot, basePath: testBase, port: testPort)
        XCTAssertEqual(config.arguments, ["serve", "--hf-cache", "--host", "127.0.0.1", "--port", String(testPort),
                                          "--memory-guard-gb", "18", "--base-path", testBase.path])
        XCTAssertEqual(config.environment["HF_HUB_OFFLINE"], "1")
        XCTAssertEqual(config.environment["HF_HUB_CACHE"], cacheRoot.path)
        XCTAssertTrue(testBase.path.hasPrefix(temporaryRoot.path))
        XCTAssertTrue(config.arguments.contains(String(LocalServer.port(isTestMode: true))))
        XCTAssertEqual(LocalModelDiscovery.modelIDForOmlx("mlx-community/example--repo"), "mlx-community--example--repo")
        let unknownID = "example.test/unknown-model"
        let unknown = LocalBridge.info(unknownID, in: [])
        XCTAssertTrue(unknown.tools)
        XCTAssertEqual(unknown.think, .none)
        XCTAssertEqual(unknown.temperature, 0.7)
        XCTAssertEqual(LocalBridge.levels(unknownID, in: []), [])
    }

    func testStreamParserKeepsReasoningAliasesAndAnswerSeparate() {
        XCTAssertEqual(LocalModelDiscovery.streamParts(in: ["reasoning_content": "thinking", "content": "answer"]),
                       .init(reasoning: ["thinking"], content: "answer"))
        XCTAssertEqual(LocalModelDiscovery.streamParts(in: ["reasoning": "thinking", "content": "answer"]),
                       .init(reasoning: ["thinking"], content: "answer"))
        XCTAssertEqual(LocalModelDiscovery.streamParts(in: ["reasoning_content": "first", "reasoning": "second", "content": "answer"]),
                       .init(reasoning: ["first", "second"], content: "answer"))
    }

    func testKillNineParentWithOmlxLauncherExitsWithinFiveSeconds() throws {
        guard let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("找不到可安全執行假 oMLX 程式的 Python")
        }
        let site = temporaryRoot.appendingPathComponent("fake-site", isDirectory: true)
        let package = site.appendingPathComponent("omlx", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appendingPathComponent("__init__.py"))
        let readyFile = temporaryRoot.appendingPathComponent("fake-omlx-ready")
        try Data("import os, time\ndef main():\n    open(os.environ[\"FAKE_OMLX_READY\"], \"w\").close()\n    time.sleep(60)\n".utf8).write(to: package.appendingPathComponent("cli.py"))

        let parentCode = #"import os,subprocess,sys,time; child=subprocess.Popen([sys.executable,"-c",sys.argv[1],"serve","--hf-cache"],env=os.environ.copy()); print(child.pid,flush=True); time.sleep(60)"#
        let pipe = Pipe()
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: python)
        parent.arguments = ["-u", "-c", parentCode, LocalServer.omlxLauncher]
        parent.environment = ["PATH": "/usr/bin:/bin", "PYTHONPATH": site.path, "FAKE_OMLX_READY": readyFile.path]
        parent.standardOutput = pipe
        parent.standardError = FileHandle.nullDevice
        try parent.run()

        let lineReady = DispatchSemaphore(value: 0)
        let output = pipe.fileHandleForReading
        var line = Data()
        var childPIDForCleanup: Int32?
        output.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            line.append(data)
            if line.contains(0x0A) { lineReady.signal() }
        }
        defer {
            output.readabilityHandler = nil
            if parent.isRunning { _ = kill(parent.processIdentifier, SIGKILL); parent.waitUntilExit() }
            if let childPIDForCleanup, kill(childPIDForCleanup, 0) == 0 { _ = kill(childPIDForCleanup, SIGKILL) }
        }

        func childIsRunning(_ pid: Int32) -> Bool {
            guard kill(pid, 0) == 0 else { return false }
            let ps = Process()
            let statePipe = Pipe()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-p", String(pid), "-o", "stat="]
            ps.standardOutput = statePipe
            ps.standardError = FileHandle.nullDevice
            do { try ps.run() } catch { return false }
            ps.waitUntilExit()
            let state = String(decoding: statePipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !state.isEmpty && !state.hasPrefix("Z")
        }

        XCTAssertEqual(lineReady.wait(timeout: .now() + 5), .success, "假 oMLX 沒有回報子程序 PID")
        output.readabilityHandler = nil
        let childPID = try XCTUnwrap(String(data: line, encoding: .utf8).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
        childPIDForCleanup = childPID
        // 啟動器第一行 os.getppid() 要先跑過（假 main 寫出就緒檔），否則子程序記到的「父親」已是 1，永遠不會發現父親死了（只有測試會這麼快殺，真實 App 啟動後至少數秒）
        let readyDeadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: readyFile.path) && Date() < readyDeadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile.path), "假 oMLX 沒有進到 main()")
        _ = kill(parent.processIdentifier, SIGKILL)
        parent.waitUntilExit()
        let deadline = Date().addingTimeInterval(5)
        var stillRunning = childIsRunning(childPID)
        while stillRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            stillRunning = childIsRunning(childPID)
        }
        XCTAssertFalse(stillRunning, "App 被 kill -9 後，假 oMLX 程序應在 5 秒內自行結束（ps 不應仍在執行）")
    }

    func testAllDiscoveryFixturesStayInTemporaryRootsAndUseTestPort() throws {
        let fake = try makeModel(id: "example.test/qwen3_5-safe", modelType: "qwen3_5", chatTemplate: true)
        XCTAssertTrue(fake.path.hasPrefix(temporaryRoot.path))
        let testPort = LocalServer.port(isTestMode: true)
        let testBase = LocalBridge.omlxBasePath(isTestMode: true,
                                                supportDirectory: { temporaryRoot.appendingPathComponent("fake-support/omlx") },
                                                temporaryDirectory: temporaryRoot.appendingPathComponent("fake-temporary"))
        let launch = LocalModelDiscovery.omlxLaunchConfiguration(cacheRoot: cacheRoot,
                                                                 basePath: testBase, port: testPort)
        XCTAssertTrue(launch.arguments.contains(String(testPort)))
        XCTAssertFalse(launch.arguments.contains("18799"))
        XCTAssertEqual(LocalModelDiscovery.modelID(fromCacheDirectoryName: "models--example.test--qwen--repo"),
                       "example.test/qwen--repo")
    }

    func testMemoryGuard507IsNotRetried() {
        XCTAssertNil(RetryPolicy.plan(error: "伺服器回 507：記憶護欄", completedRetries: 0))
    }

    private func makeScanner(knownIDs: Set<String>, omlxModelTypes: Set<String> = ["inkling2_loop"],
                             mlxPythonPath: String? = nil, omlxPythonPath: String? = nil,
                             onConfigRead: (() -> Void)? = nil, logError: @escaping (String) -> Void = { _ in }) -> LocalModelDiscovery {
        LocalModelDiscovery(cacheRoot: cacheRoot, mlxPythonPath: mlxPythonPath ?? mlxPython,
                            omlxPythonPath: omlxPythonPath ?? omlxPython,
                            knownModelIDs: knownIDs, omlxModelTypes: omlxModelTypes, onConfigRead: onConfigRead,
                            logError: logError)
    }

    @discardableResult
    private func makePythonEnvironment(name: String, lmModules: [String], vlmModels: [String]) throws -> String {
        let root = temporaryRoot.appendingPathComponent(name, isDirectory: true)
        let python = try makeExecutable(at: root.appendingPathComponent("bin/python"))
        let site = root.appendingPathComponent("lib/python3.11/site-packages", isDirectory: true)
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        let lmModels = site.appendingPathComponent("mlx_lm/models", isDirectory: true)
        try FileManager.default.createDirectory(at: lmModels, withIntermediateDirectories: true)
        for module in lmModules { try Data().write(to: lmModels.appendingPathComponent(module + ".py")) }
        if !vlmModels.isEmpty {
            let vlm = site.appendingPathComponent("mlx_vlm/models", isDirectory: true)
            try FileManager.default.createDirectory(at: vlm, withIntermediateDirectories: true)
            for model in vlmModels { try FileManager.default.createDirectory(at: vlm.appendingPathComponent(model), withIntermediateDirectories: true) }
        }
        return python
    }

    private func makeExecutable(name: String) throws -> String {
        try makeExecutable(at: temporaryRoot.appendingPathComponent(name))
    }

    private func makeExecutable(at url: URL) throws -> String {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func makeModel(id: String, modelType: String?, chatTemplate: Bool, blobBytes: Int64 = 1,
                           incompleteBlob: Bool = false, completeWeights: Bool = true,
                           weightMap: [String]? = nil, configContents: String? = nil) throws -> URL {
        let cacheName = "models--" + id.replacingOccurrences(of: "/", with: "--")
        let modelDirectory = cacheRoot.appendingPathComponent(cacheName, isDirectory: true)
        let blobs = modelDirectory.appendingPathComponent("blobs", isDirectory: true)
        let snapshot = modelDirectory.appendingPathComponent("snapshots/rev1", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        let config: String
        if let configContents {
            config = configContents
        } else if let modelType {
            config = "{\"model_type\":\"\(modelType)\"}"
        } else {
            config = "{}"
        }
        try Data(config.utf8).write(to: snapshot.appendingPathComponent("config.json"))
        if chatTemplate {
            try Data(#"{"chat_template":"{{ messages }}"}"#.utf8)
                .write(to: snapshot.appendingPathComponent("tokenizer_config.json"))
        }
        if let weightMap {
            let map = Dictionary(uniqueKeysWithValues: weightMap.map { ($0, $0) })
            let data = try JSONSerialization.data(withJSONObject: ["weight_map": map])
            try data.write(to: snapshot.appendingPathComponent("model.safetensors.index.json"))
        }
        if completeWeights { try Data("x".utf8).write(to: snapshot.appendingPathComponent("model.safetensors")) }
        if incompleteBlob { try Data().write(to: blobs.appendingPathComponent("weight.incomplete")) }
        if blobBytes >= 0 {
            let blob = blobs.appendingPathComponent("weight")
            try Data().write(to: blob)
            let handle = try FileHandle(forWritingTo: blob)
            try handle.truncate(atOffset: UInt64(blobBytes))
            try handle.close()
        }
        return snapshot
    }
}
