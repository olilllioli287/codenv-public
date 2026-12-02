import AppKit

// 本機模型（MLX）：自己開一個 mlx_lm（看得懂圖的模型用 mlx_vlm）的伺服器（CodenvLocalPython 指到的 Python 環境、Hugging Face 快取裡的模型），
// 講 OpenAI 的 chat completions 格式。這裡把它的串流翻成 Claude Code 的格式，畫面照舊。
// 跟 agy／Codex／Copilot 不一樣：沒有別人幫忙跑工具，讀檔、寫檔、改檔、跑指令都是這裡自己做（權限卡也是這裡發）；
// 對話也是這裡自己記（每次把整段送過去，伺服器有前綴快取，不會每次重算）。
// 伺服器整個 App 共用一個（模型吃 13～15 GB 記憶體），閒置 15 分鐘自動關掉，下一則訊息再開。
// 截斷回覆的工具安全閘與工具回合間插話參考 earendil-works/pi packages/agent/src/agent-loop.ts（MIT，Mario Zechner，2025），依本機 Bridge 生命週期改寫。

final class LocalServer {
    static let shared = LocalServer()
    static let python = Edition.localPython ?? "/nonexistent/python"   // 沒設＝這台沒有本機模型的環境（選單不列、不啟動）
    static let omlxPython = Edition.omlxPython ?? "/nonexistent/omlx-python"
    /// 測試 App 用另一個埠，不跟正式版搶
    var port: Int { Self.port(isTestMode: appDefaults !== UserDefaults.standard) }
    static func port(isTestMode: Bool) -> Int { isTestMode ? 8792 : 8790 }
    var base: String { "http://127.0.0.1:\(port)" }

    private var process: Process?
    private var stoppingProcess: Process?
    private var stoppingPID: pid_t?
    private(set) var model: String?
    private var ready = false
    private var waiters: [(String?) -> Void] = []
    private var users = 0                   // 正在用的（一輪還沒做完的）
    private var idle: Timer?
    private var logTail = ""
    var isReady: Bool { ready && process?.isRunning == true }

    /// --local-model-orphan-probe 專用：只用隔離 state-dir 下的 fake oMLX Python，啟動同一 launcher 後由考卷 kill -9 測試 App。
    func startOmlxParentWatchProbe(output: URL) {
        let args = CommandLine.arguments
        guard args.contains("--state-dir"), appDefaults !== UserDefaults.standard,
              let stateIndex = args.firstIndex(of: "--state-dir"), stateIndex + 1 < args.count,
              let pythonIndex = args.firstIndex(of: "--test-omlx-python"), pythonIndex + 1 < args.count,
              isTestProbeOutput(output, inside: URL(fileURLWithPath: args[stateIndex + 1], isDirectory: true)),
              isTestProbeOutput(URL(fileURLWithPath: Self.omlxPython), inside: URL(fileURLWithPath: args[stateIndex + 1], isDirectory: true)),
              LocalBridge.info("mlx-community/Inkling-2-Mini-oQ3e-mtp").engine == .omlx,
              LocalBridge.available.contains(where: { $0.id == "mlx-community/Inkling-2-Mini-oQ3e-mtp" }),
              FileManager.default.isExecutableFile(atPath: Self.omlxPython) else { return }

        let model = "mlx-community/Inkling-2-Mini-oQ3e-mtp"
        let config = LocalModelDiscovery.omlxLaunchConfiguration(cacheRoot: LocalBridge.hfHubCacheDirectory,
                                                                 basePath: LocalBridge.omlxBasePath, port: port)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Self.omlxPython)
        child.arguments = ["-c", Self.omlxLauncher] + config.arguments
        var environment: [String: String] = [:]
        for entry in Workspace.environment() {
            if let separator = entry.firstIndex(of: "=") {
                environment[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
            }
        }
        for (key, value) in config.environment { environment[key] = value }
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async {
                guard let self, self.process === terminated else { return }
                self.process = nil
                self.ready = false
                self.model = nil
            }
        }
        do { try child.run() } catch {
            EventLog.log("本機模型", "父程序監看探針啟動失敗：\(error.localizedDescription)")
            return
        }
        process = child
        self.model = model
        ready = false
        let payload: [String: Any] = ["appPID": ProcessInfo.processInfo.processIdentifier,
                                      "omlxPID": child.processIdentifier,
                                      "port": port,
                                      "launcherStarted": true]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: output, options: .atomic)
        }
    }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in self?.stop() }
    }

    /// 這個模型的伺服器開好了就 done(nil)，開不起來 done(原因)
    func ensure(_ model: String, _ done: @escaping (String?) -> Void) {
        if process?.isRunning == true, self.model == model {
            if ready { done(nil) } else { waiters.append(done) }
            return
        }
        // 一次只開得了一個本機模型：別的聊天室的模型正在回答（users 含自己這一輪，所以 > 1），不要把它半路關掉
        // 還在等埠空出來、準備開別的模型的（process 還是 nil，只有 launching）也算
        if let other = (process?.isRunning == true ? self.model : nil) ?? launching, other != model, users > 1 {
            done(L("另一個聊天室的 \(LocalBridge.name(other)) 正在回答。本機模型一次只能開一個，等它答完再送"))
            return
        }
        // 正在等埠空出來、準備開同一個模型：跟著等，不要再開第二個
        if launching == model { waiters.append(done); return }
        stop()
        launching = model
        waiters = [done]
        // 埠已經有別的程式在聽（可能是上次沒關掉的、或別的服務）：不開，也不去問它——它只要回 200 就會被當成自己的伺服器，對話就送到它那裡了。
        // 自己剛收到 SIGTERM 的上一個伺服器還在收尾，最多等 12 秒讓它放掉埠。
        let port = self.port
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var busy = true
            for _ in 0..<60 {
                if !Self.portAnswers(port) { busy = false; break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            DispatchQueue.main.async {
                guard let self, self.launching == model else { return }
                if busy, let pid = self.stoppingPID, self.stoppingProcess?.isRunning == true {
                    _ = kill(pid, SIGKILL)
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        var stillBusy = true
                        for _ in 0..<10 {
                            if !Self.portAnswers(port) { stillBusy = false; break }
                            Thread.sleep(forTimeInterval: 0.2)
                        }
                        DispatchQueue.main.async {
                            guard let self, self.launching == model else { return }
                            self.finishPortWait(model, port: port, busy: stillBusy)
                        }
                    }
                    return
                }
                self.finishPortWait(model, port: port, busy: busy)
            }
        }
    }

    private func finishPortWait(_ model: String, port: Int, busy: Bool) {
        guard launching == model else { return }
        launching = nil
        if busy {
            EventLog.log("本機模型", "啟動失敗：本機模型埠仍被占用（\(port)）")
            flush(L("本機模型要用的埠 \(port) 已經被別的程式占用了（可能是上次沒關掉的伺服器），先不開，免得對話送到它那裡。把它關掉再試"))
            return
        }
        guard !waiters.isEmpty else { return }
        let waiting = waiters
        waiters = []
        launch(model) { error in waiting.forEach { $0(error) } }
    }

    private var launching: String?

    /// 127.0.0.1 的這個埠現在有沒有東西在聽
    private static func portAnswers(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(port).bigEndian
        a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }

    /// 包一層：每 2 秒看一次開它的 App 還在不在，不在了（當掉、被強制結束，收不到 willTerminate）就自己結束，不會留著吃記憶體
    private static let launcher = """
    import os, sys, threading, time, runpy
    parent = os.getppid()
    def watch():
        while True:
            time.sleep(2)
            if os.getppid() != parent: os._exit(0)
    threading.Thread(target=watch, daemon=True).start()
    mod = sys.argv[1]
    sys.argv = [mod] + sys.argv[2:]
    runpy.run_module(mod, run_name="__main__", alter_sys=True)
    """

    /// oMLX 的入口是 CLI main()，沒有可由 runpy 執行的 __main__ 模組。
    static let omlxLauncher = """
    import os, sys, threading, time
    parent = os.getppid()
    def watch():
        while True:
            time.sleep(2)
            if os.getppid() != parent: os._exit(0)
    threading.Thread(target=watch, daemon=True).start()
    from omlx.cli import main
    sys.argv = ["omlx", *sys.argv[1:]]
    main()
    """

    private func launch(_ model: String, _ done: @escaping (String?) -> Void) {
        let info = LocalBridge.info(model)
        let python = info.engine == .omlx ? Self.omlxPython : Self.python
        guard FileManager.default.isExecutableFile(atPath: python) else {
            EventLog.log("本機模型", "啟動失敗：Python 環境不可執行（\(info.engine.rawValue)）")
            done(L("找不到 \(python)（\(info.engine == .omlx ? "oMLX" : "mlx_lm／mlx_vlm") 的 Python 環境）"))
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        var args: [String]
        if info.engine == .omlx {
            let config = LocalModelDiscovery.omlxLaunchConfiguration(cacheRoot: LocalBridge.hfHubCacheDirectory,
                                                                     basePath: LocalBridge.omlxBasePath, port: port)
            args = ["-c", Self.omlxLauncher] + config.arguments
        } else if info.engine == .mlxVLM {
            // mlx_vlm 預設聽 0.0.0.0（整個網路都連得到），只開給本機
            args = ["-c", Self.launcher, "mlx_vlm.server", "--host", "127.0.0.1", "--port", "\(port)", "--model", model]
        } else {
            args = ["-c", Self.launcher, "mlx_lm", "server", "--model", model, "--host", "127.0.0.1", "--port", "\(port)", "--max-tokens", "\(max(8192, info.maxTokens ?? 8192))"]
            if let template = LocalBridge.template(model) { args += ["--chat-template", template] }
        }
        p.arguments = args
        var env: [String: String] = [:]
        for kv in Workspace.environment() { if let i = kv.firstIndex(of: "=") { env[String(kv[..<i])] = String(kv[kv.index(after: i)...]) } }
        env["HF_HUB_OFFLINE"] = "1"
        env["HF_HUB_CACHE"] = LocalBridge.hfHubCacheDirectory.path
        p.environment = env
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { guard let self else { return }; self.logTail = String((self.logTail + s).suffix(1500)) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.stoppingProcess === proc {
                    self.stoppingProcess = nil
                    self.stoppingPID = nil
                    return
                }
                guard self.process === proc else { return }
                self.process = nil
                self.ready = false
                let tail = self.logTail.split(separator: "\n").suffix(3).joined(separator: "\n")
                EventLog.log("本機模型", "伺服器結束：\(tail)")
                self.flush(L("本機模型伺服器結束了：") + tail)
            }
        }
        do { try p.run() } catch {
            EventLog.log("本機模型", "啟動失敗：\(error.localizedDescription)")
            done(L("開不了本機模型伺服器：\(error.localizedDescription)"))
            return
        }
        process = p
        self.model = model
        ready = false
        waiters = [done]
        logTail = ""
        wait(p, model: model, tries: 0)
    }

    private enum ProbeResult { case retry, ready, missingTarget }

    /// 等埠開起來（模型本身第一個請求時才讀進記憶體）；oMLX 另確認有列目標模型。
    private func wait(_ p: Process, model: String, tries: Int) {
        guard process === p else { return }
        probe(model) { [weak self] result in
            guard let self, self.process === p else { return }
            switch result {
            case .ready:
                self.ready = true
                self.flush(nil)
            case .missingTarget:
                let target = LocalModelDiscovery.modelIDForOmlx(model)
                let tail = self.logTail.split(separator: "\n").suffix(3).joined(separator: "\n")
                EventLog.log("本機模型", "oMLX 就緒檢查失敗：回傳清單未含目標模型")
                self.flush(L("oMLX 已啟動，但 /v1/models 沒有目標模型 \(target)") + (tail.isEmpty ? "" : "\n" + tail))
                self.stop()
            case .retry:
                if tries > 120 {
                    let tail = self.logTail.split(separator: "\n").suffix(3).joined(separator: "\n")
                    EventLog.log("本機模型", "啟動逾時：伺服器 60 秒仍未就緒")
                    self.flush(L("本機模型伺服器 60 秒還沒開好") + (tail.isEmpty ? "" : "\n" + tail))
                    self.stop()
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.wait(p, model: model, tries: tries + 1) }
            }
        }
    }

    private func probe(_ model: String, _ done: @escaping (ProbeResult) -> Void) {
        var request = URLRequest(url: URL(string: base + "/v1/models")!)
        request.timeoutInterval = 1
        URLSession.shared.dataTask(with: request) { data, response, _ in
            var result: ProbeResult = .retry
            if (response as? HTTPURLResponse)?.statusCode == 200 {
                if LocalBridge.info(model).engine == .omlx {
                    let object = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
                    let ids = (object?["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                    result = ids.contains(LocalModelDiscovery.modelIDForOmlx(model)) ? .ready : .missingTarget
                } else {
                    result = .ready
                }
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    private func flush(_ err: String?) {
        let w = waiters
        waiters = []
        w.forEach { $0(err) }
    }

    /// 一輪開始／結束：閒著 15 分鐘就關掉，把記憶體還回去
    func begin() { users += 1; idle?.invalidate(); idle = nil }
    func beginBackgroundSummary() -> String? {
        guard isReady, users == 0, let model else { return nil }
        begin()
        return model
    }
    /// 封存摘要先借用閒置伺服器；沒有啟動中的本機對話時才開預設快取模型。
    func beginBackgroundSummary(_ done: @escaping (String?) -> Void) {
        if let model = beginBackgroundSummary() { done(model); return }
        guard users == 0, let model = LocalBridge.archiveSummaryModel(in: LocalBridge.available)?.id else {
            done(nil)
            return
        }
        begin()   // 開伺服器期間也保留名額，避免另一格換模型
        ensure(model) { [weak self] error in
            guard let self else { done(nil); return }
            if error != nil { self.end(); done(nil) }
            else { done(model) }
        }
    }
    func end() {
        users = max(0, users - 1)
        guard users == 0 else { return }
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: false) { [weak self] _ in
            guard let self, self.users == 0 else { return }
            self.stop()
        }
    }

    func stop() {
        idle?.invalidate(); idle = nil
        if let p = process {
            process = nil
            if p.isRunning {
                stoppingProcess = p
                stoppingPID = p.processIdentifier
                _ = kill(p.processIdentifier, SIGTERM)
            }
        }
        launching = nil
        ready = false
        model = nil
        if !waiters.isEmpty { flush(L("本機模型伺服器被關掉了")) }
    }
}

final class LocalBridge {
    static let boltModel = "mlx-community/NVIDIA-Nemotron-3.5-Bolt-E4B-OptiQ-4bit"
    static let defaultModelID = boltModel
    private static let testHFHubCache: URL? = {
        let args = CommandLine.arguments
        guard args.contains("--state-dir"), let i = args.firstIndex(of: "--hf-hub-cache-dir"), i + 1 < args.count,
              !args[i + 1].isEmpty else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }()

    static var hfHubCacheDirectory: URL {
        if let testHFHubCache { return testHFHubCache }
        let env = ProcessInfo.processInfo.environment
        if let path = env["HF_HUB_CACHE"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        if let path = env["HF_HOME"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("hub", isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    }

    /// 怎麼開關思考：lfm＝範本自己補 </think>；qwen＝enable_thinking；harmony＝reasoning_effort；none＝不提供拉桿。
    enum Think: Equatable { case lfm, qwen, harmony, none }
    struct Model {
        let id: String, name: String
        let gb: Int
        let think: Think
        let temperature: Double
        let tools: Bool
        let vision: Bool
        let engine: LocalModelDiscovery.Engine
        let maxTokens: Int?

        init(id: String, name: String, gb: Int, think: Think, temperature: Double,
             tools: Bool = true, vision: Bool = false, engine: LocalModelDiscovery.Engine? = nil, maxTokens: Int? = nil) {
            self.id = id
            self.name = name
            self.gb = gb
            self.think = think
            self.temperature = temperature
            self.tools = tools
            self.vision = vision
            self.engine = engine ?? (vision ? .mlxVLM : .mlxLM)
            self.maxTokens = maxTokens
        }
    }

    /// 已知模型覆寫表。未出現在快取中的 id 不會因此出現在選單。
    static let models: [Model] = [
        Model(id: boltModel, name: "Bolt-E4B", gb: 8, think: .qwen, temperature: 1.0),
        Model(id: "LiquidAI/LFM2.5-24B-A2B-MLX-4bit", name: "LFM2.5 24B", gb: 14, think: .lfm, temperature: 0.1),
        Model(id: "mlx-community/Qwen3-VL-30B-A3B-Instruct-4bit", name: "Qwen3-VL 30B", gb: 17, think: .none, temperature: 0.7, vision: true),
        Model(id: "mlx-community/Qwen3.5-4B-MLX-4bit", name: "Qwen3.5 4B", gb: 3, think: .qwen, temperature: 0.7, vision: true),
        Model(id: "mlx-community/gemma-3-4b-it-qat-4bit", name: "Gemma 3 4B", gb: 3, think: .none, temperature: 1.0, tools: false, vision: true),
        Model(id: "mlx-community/Ministral-3-3B-Instruct-2512-4bit", name: "Ministral 3 3B", gb: 3, think: .none, temperature: 0.15, tools: false, vision: true),
        Model(id: "MXLouis/Llama-Breeze2-3B-Instruct-Text-mlx-8Bit", name: "Breeze2 3B", gb: 4, think: .none, temperature: 0.7, tools: false),
        Model(id: "mlx-community/Inkling-2-Mini-oQ3e-mtp", name: "Inkling-2-Mini", gb: 13, think: .none,
              temperature: 1.0, tools: false, engine: .omlx, maxTokens: 8192),
    ]

    private static let discovery = LocalModelDiscovery(
        cacheRoot: hfHubCacheDirectory,
        mlxPythonPath: LocalServer.python,
        omlxPythonPath: LocalServer.omlxPython,
        knownModelIDs: Set(models.map(\.id))
    )

    static var omlxBasePath: URL {
        omlxBasePath(isTestMode: appDefaults !== UserDefaults.standard,
                     supportDirectory: { Edition.support("omlx") },
                     temporaryDirectory: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
    }
    static func omlxBasePath(isTestMode: Bool, supportDirectory: () -> URL, temporaryDirectory: URL) -> URL {
        if isTestMode { return temporaryDirectory.appendingPathComponent("codenv-test-local/omlx", isDirectory: true) }
        return supportDirectory()
    }

    private static var scan: LocalModelDiscovery.Result { discovery.current() }

    static func discoveredModel(_ candidate: LocalModelDiscovery.Candidate) -> Model {
        Model(id: candidate.id, name: LocalModelDiscovery.displayName(for: candidate.id), gb: candidate.gb,
              think: .none, temperature: 0.7, tools: true, vision: candidate.vision, engine: candidate.engine ?? .mlxLM)
    }

    static func defaultInfo(for id: String) -> Model {
        Model(id: id, name: LocalModelDiscovery.displayName(for: id), gb: 1, think: .none, temperature: 0.7, tools: true)
    }

    static func info(_ model: String, in candidates: [Model]) -> Model {
        models.first(where: { $0.id == model })
            ?? candidates.first(where: { $0.id == model })
            ?? defaultInfo(for: model)
    }

    static func levels(_ model: String?, in candidates: [Model]) -> [String] {
        guard let model else { return [] }
        switch info(model, in: candidates).think {
        case .none: return []
        case .harmony: return ["low", "medium", "high"]
        default: return ["low", "high"]
        }
    }

    /// 快取中已完整、可辨識引擎的模型；保持原七筆覆寫順序，新模型依名稱排序。
    static var cachedModels: [Model] {
        orderedModels(from: scan.candidates)
    }

    static func orderedModels(from candidatesList: [LocalModelDiscovery.Candidate]) -> [Model] {
        let candidates = Dictionary(uniqueKeysWithValues: candidatesList.map { ($0.id, $0) })
        let known = models.compactMap { candidates[$0.id] == nil ? nil : $0 }
        let knownIDs = Set(models.map(\.id))
        let discovered = candidatesList.compactMap { candidate -> Model? in
            guard !knownIDs.contains(candidate.id), candidate.engine != nil else { return nil }
            return discoveredModel(candidate)
        }.sorted {
            let left = $0.name.lowercased(), right = $1.name.lowercased()
            return left == right ? $0.id < $1.id : left < right
        }
        return known + discovered
    }

    static var hasModelEnvironment: Bool {
        FileManager.default.isExecutableFile(atPath: LocalServer.python)
            || FileManager.default.isExecutableFile(atPath: LocalServer.omlxPython)
    }
    static var unsupported: [LocalModelDiscovery.Unsupported] {
        guard hasModelEnvironment else { return [] }
        return scan.unsupported
    }

    static func defaultModel(in candidates: [Model]) -> Model? {
        let allowed = candidates.filter { $0.engine != .omlx }
        return allowed.first { $0.id == defaultModelID } ?? allowed.first
    }
    static func archiveSummaryModel(in candidates: [Model]) -> Model? { defaultModel(in: candidates) }
    static var defaultAvailableModel: Model? { defaultModel(in: available) }
    static func resolveAvailableModel(_ requested: String) -> Model? {
        let candidates = available
        return candidates.first { $0.id == requested } ?? defaultModel(in: candidates)
    }
    static var available: [Model] {
        availableModels(from: cachedModels, canLaunch: canLaunch)
    }
    static func availableModels(from candidates: [Model], canLaunch: (LocalModelDiscovery.Engine) -> Bool) -> [Model] {
        candidates.filter { canLaunch($0.engine) }
    }
    private static func canLaunch(_ engine: LocalModelDiscovery.Engine) -> Bool {
        switch engine {
        case .mlxLM: FileManager.default.isExecutableFile(atPath: LocalServer.python)
        case .mlxVLM: FileManager.default.isExecutableFile(atPath: LocalServer.python) && hasVLM
        case .omlx: FileManager.default.isExecutableFile(atPath: LocalServer.omlxPython)
        }
    }

    /// Python 環境裡裝了 mlx_vlm（pip install mlx-vlm）；不解開 Python 的符號連結。
    static var hasVLM: Bool {
        let root = URL(fileURLWithPath: LocalServer.python).deletingLastPathComponent().deletingLastPathComponent()
        let lib = root.appendingPathComponent("lib", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []).contains { name in
            name.hasPrefix("python") && FileManager.default.fileExists(atPath: lib.appendingPathComponent("\(name)/site-packages/mlx_vlm").path)
        }
    }

    static func complete(_ snapshot: URL) -> Bool { LocalModelDiscovery.complete(snapshot) }
    static func info(_ model: String) -> Model {
        info(model, in: cachedModels)
    }
    /// 思考強度：低＝直接回答（LFM 想起來很久還會鬼打牆），高＝先想再答；不會思考的模型沒有拉桿
    static func levels(_ model: String?) -> [String] {
        levels(model, in: cachedModels)
    }
    static func defaultLevel(_ model: String?) -> String? { levels(model).first }
    static func name(_ model: String) -> String { info(model).name }

    /// Hugging Face 快取裡這個模型的資料夾
    static func snapshotsDirectory(_ model: String) -> URL {
        hfHubCacheDirectory
            .appendingPathComponent("models--" + model.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
    }
    static func snapshot(_ model: String) -> URL? {
        scan.candidates.first(where: { $0.id == model })?.snapshot
    }

    /// 模型的對話範本，加一個 enable_thinking 開關：關掉時直接補上 </think>（跳過思考）
    static func template(_ model: String) -> String? {
        guard info(model).think == .lfm, let s = snapshot(model), var t = try? String(contentsOf: s.appendingPathComponent("chat_template.jinja"), encoding: .utf8) else { return nil }
        let gen = #"{{- "<|im_start|>assistant\n<think>" -}}"#
        guard t.contains(gen) else { return nil }
        t = t.replacingOccurrences(of: gen, with: gen + #"{%- if enable_thinking is defined and not enable_thinking -%}{{- "</think>" -}}{%- endif -%}"#)
        return t
    }

    /// 自己記的 Claude 格式紀錄（給 loadHistory 讀，也拿來接回對話）；測試 App 寫到暫存資料夾
    static func transcript(for id: UUID) -> URL {
        let base = appDefaults === UserDefaults.standard
            ? Edition.support("local")
            : URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("codenv-test-local")
        return base.appendingPathComponent(id.uuidString.lowercased() + ".jsonl")
    }

    let session: UUID
    let directory: String
    let transcriptURL: URL
    let model: String
    var mode: String?
    var effort: String?
    /// 交給畫面的事件（Claude 格式）
    var emit: (([String: Any]) -> Void)?
    /// 聊天室現在的名字（每次組系統提示時問，改名下一輪就生效）
    var chatName: (() -> String?)?
    private func nameLine() -> String {
        guard let n = chatName?()?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return "" }
        return "\n這段對話的聊天室名稱目前是「\(n)」（使用者在側欄看到的名字）。被問到聊天室名稱就直接回這個，不要依對話內容編。"
    }

    private var messages: [[String: Any]] = []          // 送給模型的整段對話（OpenAI 格式，不含系統提示）
    private var queue: [(uuid: String, text: String, msg: [String: Any])] = []   // msg：輪到它時才記進紀錄（排隊時記會插在上一則回覆前面）
    private var steeringIDs: [String] = []              // ⌃ Enter 訊息在工具批次結束時優先插入
    private var busy = false
    private var turn = 0                                // 每輪加一：停止之後晚到的回呼看這個丟掉
    private var rounds = 0
    private var sse: SSE?
    private var shell: Process?
    private var calls: [(id: String, name: String, args: String)] = []   // 這次回覆要的工具，一個一個做
    private var approvals: [String: (id: String, name: String, input: [String: Any])] = [:]
    private var always: Set<String> = []                // 選了「永遠允許」的工具
    private var open: (id: String, kind: String, text: String)?
    private var usage: [String: Any]?
    private var started = Date()
    private var lastTokens = 0                          // 上一輪結束時上下文多大（超過門檻就先壓縮，LocalCompact.swift）
    private var compacting = false
    private var retryAttempts = 0
    private var retryWorkItem: DispatchWorkItem?
    private var retryGeneration = 0
    private static let truncatedToolError = L("模型輸出被長度上限截斷，為了安全沒有執行這個工具，請重新輸出完整指令")

    static func shouldRejectToolBatch(finishReason: String?, toolCount: Int) -> Bool {
        guard toolCount > 0, let reason = finishReason?.lowercased() else { return false }
        return ["length", "max_tokens", "max_output_tokens", "max_tokens_reached", "token_limit"].contains(reason)
    }

    init(session: UUID, directory: String, model: String) {
        self.session = session
        self.directory = directory
        self.model = model
        transcriptURL = Self.transcript(for: session)
        messages = Self.rebuild(transcriptURL, vision: Self.info(model).vision)
    }

    // MARK: 送進去

    func start() {
        emit?(["type": "system", "subtype": "init", "model": "local-" + Self.name(model).lowercased().replacingOccurrences(of: " ", with: "-"),
               "cwd": directory, "session_id": session.uuidString.lowercased()])
    }

    /// 工作台要寫給 claude 的東西 → 使用者訊息排隊、權限回覆接著做
    func outgoing(_ obj: [String: Any]) {
        switch obj["type"] as? String {
        case "user":
            guard let msg = obj["message"] as? [String: Any] else { return }
            // 內部送的 /effort 之類（沒有 uuid）是給 Claude 的；使用者打的 / 開頭路徑有 uuid，要照送，吃掉了狀態會一直是工作中
            if obj["uuid"] == nil, let s = msg["content"] as? String, s.hasPrefix("/") { return }
            let uuid = (obj["uuid"] as? String)?.lowercased() ?? UUID().uuidString.lowercased()
            queue.append((uuid, Self.text(msg), msg))
            next()
        case "control_response":
            guard let r = obj["response"] as? [String: Any], let rid = r["request_id"] as? String,
                  let a = approvals.removeValue(forKey: rid) else { return }
            let ans = r["response"] as? [String: Any] ?? [:]
            if ans["behavior"] as? String == "allow" {
                if ans["updatedPermissions"] != nil { always.insert(a.name) }
                run(a.id, a.name, a.input)
            } else {
                denied(a.id)
            }
        default:
            break
        }
    }

    /// 停止這一輪（Esc）：斷掉串流、殺掉正在跑的指令，還在等的權限卡收掉
    func interrupt() {
        guard busy, !compacting else { return }   // 壓縮中按停止：等 Claude 整理完（最多幾分鐘），不中斷
        cancelRetry()
        retryAttempts = 0
        turn += 1
        sse?.cancel(); sse = nil
        if shell?.isRunning == true { shell?.terminate() }
        shell = nil
        for rid in approvals.keys { emit?(["type": "control_cancel_request", "request_id": rid]) }
        approvals.removeAll()
        let partial = open?.kind == "text" ? (open?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        closeOpen()
        // 模型要了工具但還沒做完的：補上結果，不然下一輪的對話格式不對
        for c in calls { messages.append(["role": "tool", "tool_call_id": c.id, "content": "Interrupted by the user."]) }
        calls.removeAll()
        // 對話要 user／assistant 交替（很多本機模型的範本不接受連續兩個 user）：中斷的這輪補一則 assistant 收尾，已經串流出來的字也帶進去
        messages.append(["role": "assistant", "content": (partial.isEmpty ? "" : partial + "\n\n") + "[Request interrupted by user]"])
        emit?(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user]"]])
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "duration_ms": ms()])
        done()
    }

    /// ⌃ Enter：工具批次結束後、下次叫模型前插入；不打斷目前的模型或工具工作
    func steer(_ uuid: String) {
        let id = uuid.lowercased()
        guard let i = queue.firstIndex(where: { $0.uuid == id }), !steeringIDs.contains(id) else { return }
        let message = queue.remove(at: i)
        let insertAt = queue.prefix { steeringIDs.contains($0.uuid) }.count
        queue.insert(message, at: insertAt)
        steeringIDs.append(id)
    }

    /// 格子關掉：停下來，不再送事件
    func close() {
        if busy { turn += 1; sse?.cancel(); if shell?.isRunning == true { shell?.terminate() }; if !compacting { LocalServer.shared.end() } }      // 壓縮中已經交還過使用名額（done 先 end 才進 compact），再扣一次會把別的聊天室的模型關掉
        queue.removeAll()
        steeringIDs.removeAll()
        cancelRetry()
        emit = nil
    }

    private func next() {
        guard !busy, !queue.isEmpty else { return }
        retryAttempts = 0
        let q = queue.removeFirst()
        steeringIDs.removeAll { $0 == q.uuid }
        record(["type": "user", "message": q.msg])
        busy = true
        started = Date()
        rounds = 0
        LocalServer.shared.begin()
        emit?(["type": "user", "isReplay": true, "uuid": q.uuid, "message": ["role": "user", "content": []]])
        messages.append(["role": "user", "content": Self.content(q.msg, vision: Self.info(model).vision)])
        ask()
    }

    private func done() {
        busy = false
        cancelRetry()
        LocalServer.shared.end()
        if lastTokens >= LocalCompact.threshold(model: model), messages.count > 2 { compact() } else { next() }
    }

    /// When a complete tool batch has returned, deliver the earliest ⌃ Enter message before the next model request.
    @discardableResult
    private func consumeSteeredMessage() -> Bool {
        while let id = steeringIDs.first {
            steeringIDs.removeFirst()
            guard let index = queue.firstIndex(where: { $0.uuid == id }) else { continue }
            let q = queue.remove(at: index)
            record(["type": "user", "message": q.msg])
            emit?(["type": "user", "isReplay": true, "uuid": q.uuid, "message": ["role": "user", "content": []]])
            messages.append(["role": "user", "content": Self.content(q.msg, vision: Self.info(model).vision)])
            return true
        }
        return false
    }

    private func cancelRetry() {
        retryGeneration += 1
        retryWorkItem?.cancel()
        retryWorkItem = nil
    }

    private func retry(_ error: String) -> Bool {
        guard let plan = RetryPolicy.plan(error: error, completedRetries: retryAttempts) else { return false }
        retryAttempts = plan.attempt
        closeOpen()
        emit?(RetryPolicy.event(attempt: plan.attempt, delay: plan.delay))
        cancelRetry()
        let generation = retryGeneration
        let expectedTurn = turn
        retryWorkItem = RetryPolicy.schedule(after: plan.delay) { [weak self] in
            guard let self, self.retryGeneration == generation, self.turn == expectedTurn, self.busy else { return }
            self.retryWorkItem = nil
            self.ask()
        }
        return true
    }

    /// 上下文太長：先請 Claude 把前面整理成摘要，再送下一則（排隊中的訊息等它做完）。失敗就照原樣繼續
    private func compact() {
        compacting = true
        busy = true
        let pre = lastTokens
        let t = turn
        emit?(["type": "system", "subtype": "status", "status": "compacting"])
        LocalCompact.summarize(messages, model: Self.name(model)) { [weak self] summary, err in
            guard let self else { return }
            self.compacting = false
            self.busy = false
            guard self.turn == t else { return }      // 壓縮的時候這格被關了（close 會把 turn 加一）：不要再接著做佇列裡的訊息和工具
            if let summary {
                let note = LocalCompact.summaryMessage(summary)
                self.messages = [["role": "user", "content": note], ["role": "assistant", "content": LocalCompact.ack]]
                let meta: [String: Any] = ["trigger": "auto", "pre_tokens": pre, "post_tokens": LocalCompact.estimateTokens(note), "summarized_by": "claude-" + (LocalCompact.claudeModel(Prefs.shared.localCompactModel) ?? "haiku")]
                self.record(["type": "system", "subtype": "compact_boundary", "compact_metadata": meta])
                self.record(["type": "user", "isCompactSummary": true, "message": ["role": "user", "content": note]])
                self.emit?(["type": "system", "subtype": "status", "status": NSNull()])
                self.emit?(["type": "system", "subtype": "compact_boundary", "compact_metadata": meta])
                self.lastTokens = 0
            } else {
                // 這次不壓（下一輪還超過會再試）；照原樣送，紀錄不動
                self.emit?(["type": "system", "subtype": "status", "status": "compact_failed", "message": L("自動壓縮沒成功，照原樣繼續：") + (err ?? "")])
                self.lastTokens = 0
            }
            self.next()
        }
    }

    private func fail(_ msg: String) {
        retryAttempts = 0
        let partial = open?.kind == "text" ? (open?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        closeOpen()
        // 跟 interrupt 一樣：補工具結果、補一則 assistant 收尾，不然下一則會是連續兩個 user（Gemma 等範本會一直報錯）
        if busy {
            for c in calls { messages.append(["role": "tool", "tool_call_id": c.id, "content": "Failed."]) }
            calls.removeAll()
            if messages.last?["role"] as? String != "assistant" {
                messages.append(["role": "assistant", "content": (partial.isEmpty ? "" : partial + "\n\n") + "[Request failed]"])
            }
        }
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "result": msg, "duration_ms": ms()])
        done()
    }

    private func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }

    /// 問模型一次（一輪裡可能好幾次：每做完一批工具就再問）
    private func ask() {
        rounds += 1
        guard rounds <= 40 else { fail(L("本機模型這一輪叫了太多次工具，先停在這裡")); return }
        let t = turn
        LocalServer.shared.ensure(model) { [weak self] err in
            guard let self, self.turn == t else { return }
            if let err { self.fail(err); return }
            self.request()
        }
    }

    private func request() {
        let m = Self.info(model)
        // 這個模型認得的強度（從別的模型帶來的 xhigh 之類就用它的預設）
        let level = effort.flatMap { Self.levels(model).contains($0) ? $0 : nil } ?? Self.defaultLevel(model)
        var body: [String: Any] = [
            "model": m.engine == .omlx ? LocalModelDiscovery.modelIDForOmlx(model) : model,
            "stream": true, "stream_options": ["include_usage": true], "max_tokens": max(8192, m.maxTokens ?? 8192),
            "temperature": m.temperature,
            "messages": [["role": "system", "content": systemPrompt()]] + messages,
        ]
        switch m.think {
        case .lfm:
            body["top_k"] = 50; body["repetition_penalty"] = 1.05   // LFM2.5 建議的取樣
            body["chat_template_kwargs"] = ["enable_thinking": level == "high"]   // 範本加的開關（template）
        case .qwen:
            body["chat_template_kwargs"] = ["enable_thinking": level == "high"]
            // mlx_vlm 的伺服器不看 chat_template_kwargs，要寫在最外層，避免模型忽略關閉思考的設定。
            if m.vision { body["enable_thinking"] = level == "high" }
        case .harmony: body["chat_template_kwargs"] = ["reasoning_effort": level ?? "low"]
        default: break
        }
        if m.tools { body["tools"] = Self.toolSpecs(plan: mode == "plan") }
        var r = URLRequest(url: URL(string: LocalServer.shared.base + "/v1/chat/completions")!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        r.timeoutInterval = 600   // 第一次要把模型讀進記憶體
        usage = nil
        var pending: [Int: (id: String, name: String, args: String)] = [:]
        var finishReason: String?
        // LFM 關掉思考時還是常常先講一小段、吐一個 </think> 才正式回答（實測）：開頭先壓著，
        // 看到 </think> 就把前面那段當思考；壓了 200 字還沒看到、或講完了，就當一般回答放出來。其他模型不用壓
        var held = "", decided = m.think != .lfm || level == "high"
        // LFM 放行之後還是可能吐 </think>，而且會被切在兩段之間（"</thi" + "nk>"）：結尾可能是半個標記的先留著，跟下一段接起來再刪
        var carry = ""
        let tag = "</think>"
        func flushCarry() { if !carry.isEmpty { chunk("text", carry); carry = "" } }
        func release() {
            guard !decided else { return }
            decided = true
            chunk("text", held.trimmingCharacters(in: .newlines))
        }
        func content(_ s: String) {
            if decided {
                guard m.think == .lfm else { chunk("text", s); return }
                let t = (carry + s).replacingOccurrences(of: tag, with: "")
                let k = (1..<tag.count).reversed().first { t.hasSuffix(String(tag.prefix($0))) } ?? 0
                carry = String(t.suffix(k))
                chunk("text", String(t.dropLast(k)))
                return
            }
            held += s
            if let r = held.range(of: "</think>") {
                decided = true
                chunk("thinking", String(held[..<r.lowerBound]))
                closeOpen()
                chunk("text", String(held[r.upperBound...]).trimmingCharacters(in: .newlines))
            } else if held.count > 200 { release() }
        }
        let t = turn
        sse = SSE(r, onEvent: { [weak self] o in
            guard let self, self.turn == t else { return }
            if let u = o["usage"] as? [String: Any] { self.usage = u }
            for c in o["choices"] as? [[String: Any]] ?? [] {
                if let reason = c["finish_reason"] as? String { finishReason = reason }
                let d = c["delta"] as? [String: Any] ?? [:]
                let parts = LocalModelDiscovery.streamParts(in: d)
                for reasoning in parts.reasoning { self.chunk("thinking", reasoning) }
                if let answer = parts.content { content(answer) }
                for tc in d["tool_calls"] as? [[String: Any]] ?? [] {
                    release()
                    let i = (tc["index"] as? NSNumber)?.intValue ?? pending.count
                    let f = tc["function"] as? [String: Any] ?? [:]
                    var cur = pending[i] ?? (tc["id"] as? String ?? "call_" + UUID().uuidString.prefix(8).lowercased(), "", "")
                    if let n = f["name"] as? String { cur.name += n }
                    if let a = f["arguments"] as? String { cur.args += a }
                    pending[i] = cur
                }
            }
        }, onDone: { [weak self] err in
            guard let self, self.turn == t else { return }
            self.sse = nil
            if let err {
                if self.retry(err) { return }
                self.fail(L("本機模型：") + err)
                return
            }
            self.retryAttempts = 0
            release()
            flushCarry()
            let tools = pending.keys.sorted().compactMap { pending[$0] }
            // 想到結束都沒吐 </think>（伺服器整段都當思考送）：沒有正式回答也沒叫工具，不要當成功
            let answered = self.open?.kind == "text" && !(self.open?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if m.think == .lfm, level == "high", tools.isEmpty, !answered {
                self.fail(L("本機模型想完之前就結束了，沒有正式回答，請重試"))
                return
            }
            self.replied(tools, finishReason: finishReason)
        })
    }

    /// 模型這次講完了：有要工具就一個一個做，做完再問；沒有就是這一輪結束
    private func replied(_ tools: [(id: String, name: String, args: String)], finishReason: String? = nil, continueAfterTruncation: Bool = true) {
        let text = open?.kind == "text" ? open!.text : ""
        closeOpen()
        var a: [String: Any] = ["role": "assistant", "content": text.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !tools.isEmpty {
            a["tool_calls"] = tools.map { ["id": $0.id, "type": "function", "function": ["name": $0.name, "arguments": $0.args.isEmpty ? "{}" : $0.args]] }
        }
        messages.append(a)
        if Self.shouldRejectToolBatch(finishReason: finishReason, toolCount: tools.count) {
            failTruncatedToolBatch(tools)
            if continueAfterTruncation { ask() }
            return
        }
        guard !tools.isEmpty else {
            var out: [String: Any] = ["type": "result", "subtype": "success", "is_error": false, "duration_ms": ms()]
            if let u = usage { out["usage"] = ["input_tokens": u["prompt_tokens"] ?? 0, "output_tokens": u["completion_tokens"] ?? 0] }
            if let u = usage { lastTokens = ((u["prompt_tokens"] as? NSNumber)?.intValue ?? 0) + ((u["completion_tokens"] as? NSNumber)?.intValue ?? 0) }
            emit?(out)
            done()
            return
        }
        calls = tools
        nextTool()
    }

    private func failTruncatedToolBatch(_ tools: [(id: String, name: String, args: String)]) {
        calls.removeAll()
        for c in tools {
            let input = (try? JSONSerialization.jsonObject(with: Data(c.args.utf8))) as? [String: Any] ?? [:]
            let use = toolUse(c.id, c.name, input)
            emit?(use); record(use)
            let result: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": c.id, "content": Self.truncatedToolError, "is_error": true]]]]
            emit?(result); record(result)
            messages.append(["role": "tool", "tool_call_id": c.id, "content": Self.truncatedToolError])
        }
        emit?(["type": "system", "subtype": "status", "status": "tool_calls_truncated", "message": Self.truncatedToolError])
    }

    private func nextTool() {
        guard let c = calls.first else {
            if consumeSteeredMessage() { ask(); return }
            ask()
            return
        }
        let input = (try? JSONSerialization.jsonObject(with: Data(c.args.utf8))) as? [String: Any] ?? [:]
        let use = toolUse(c.id, c.name, input)
        emit?(use); record(use)
        guard Self.toolNames.contains(c.name) else {
            finishTool(c.id, "沒有這個工具：\(c.name)", error: true, toModel: "Unknown tool \(c.name). Available tools: \(Self.toolNames.joined(separator: ", ")).")
            return
        }
        if c.name != "Read", mode == "plan" {
            finishTool(c.id, "規劃模式不能改東西", error: true, toModel: "Plan mode: you may only read files. Describe the plan instead.")
            return
        }
        let writeInside: Bool = {
            guard mode == "acceptEdits", c.name == "Write" || c.name == "Edit" else { return false }
            let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
            let target = URL(fileURLWithPath: Self.path(input, directory)).resolvingSymlinksInPath().standardizedFileURL.path
            func contains(_ base: String, _ child: String) -> Bool {
                let a = (base.hasSuffix("/") ? base : base + "/").lowercased()
                let b = child.lowercased()
                return b == String(a.dropLast()) || b.hasPrefix(a)
            }
            return contains(root, target) || contains("/private/tmp", target) || contains("/tmp", target)
        }()
        // 不用問的：讀檔；接受修改＝讀、寫、改檔；自動、全部允許＝都不問；選過「永遠允許」的
        // 讀檔：在這個工作資料夾裡才不問；資料夾外的絕對路徑（模型被誘導去讀私密檔案）要問
        let readInside: Bool = c.name == "Read" && Self.isInside(Self.path(input, directory), root: directory)
        let auto = readInside || writeInside || always.contains(c.name) || mode == "auto" || mode == "bypassPermissions"
            || (mode == "acceptEdits" && c.name != "Bash" && (c.name != "Write" && c.name != "Edit" || writeInside))
        if auto { run(c.id, c.name, input); return }
        let rid = "local-\(UUID().uuidString.prefix(8))"
        approvals[rid] = (c.id, c.name, input)
        emit?(["type": "control_request", "request_id": rid,
               "request": ["subtype": "can_use_tool", "tool_name": c.name, "input": input, "tool_use_id": c.id]])
    }

    /// 做工具（在背景做，做完回主執行緒）
    private func run(_ id: String, _ name: String, _ input: [String: Any]) {
        let t = turn
        let dir = directory
        if name == "Bash" {
            let p = Process()
            shell = p
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let (out, ok) = Self.bash(input["command"] as? String ?? "", dir: dir, process: p)
                DispatchQueue.main.async {
                    guard let self, self.turn == t else { return }
                    self.shell = nil
                    self.finishTool(id, out, error: !ok)
                }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (out, ok) = Self.file(name, input, dir: dir)
            DispatchQueue.main.async {
                guard let self, self.turn == t else { return }
                self.finishTool(id, out, error: !ok)
            }
        }
    }

    /// 拒絕：跟 Claude Code 一樣這一輪就停下來等使用者（實測這個模型被拒絕後會假裝沒事、換個指令再試）
    private func denied(_ id: String) {
        let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": "使用者拒絕", "is_error": true]]]]
        emit?(res); record(res)
        for c in calls {
            messages.append(["role": "tool", "tool_call_id": c.id,
                             "content": c.id == id ? "The user denied this tool call. Wait for the user's next instruction." : "Skipped: the user denied an earlier tool call."])
        }
        calls.removeAll()
        emit?(["type": "user", "message": ["role": "user", "content": "[Request interrupted by user for tool use]"]])
        emit?(["type": "result", "subtype": "error_during_execution", "is_error": true, "duration_ms": ms()])
        done()
    }

    /// 一個工具做完：畫面上放結果，對話裡記給模型看的版本，接著做下一個
    private func finishTool(_ id: String, _ shown: String, error: Bool, toModel: String? = nil) {
        let res: [String: Any] = ["type": "user", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": shown, "is_error": error]]]]
        emit?(res); record(res)
        messages.append(["role": "tool", "tool_call_id": id, "content": toModel ?? shown])
        calls.removeAll { $0.id == id }
        nextTool()
    }

    private func systemPrompt() -> String {
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd EEEE"; df.locale = Locale(identifier: "zh_TW")
        var s = """
        你是在使用者 Mac 上執行的本機 AI 助手（\(Self.name(model))），由 codenv 工作台呼叫。
        一律用繁體中文（台灣用語）回答，語氣自然、冷靜，先講重點，不要過度條列。
        工作資料夾：\(directory)
        今天：\(df.string(from: Date()))
        不確定的事實直接說不確定，不要編造。
        """ + nameLine()
        if Self.info(model).tools {
            s += "\n要看檔案、跑指令、建立或修改檔案時，用提供的工具；路徑用絕對路徑。工具結果回來之前不要假設結果。"
            s += "\n「這個專案」就是工作資料夾；只給檔名沒給路徑時，先自己在工作資料夾裡找，不要反問使用者。"
        } else {
            s += "\n你沒有讀檔、跑指令的工具：要看檔案內容就請使用者貼上來。"
        }
        if mode == "plan" { s += "\n現在是規劃模式：只能讀檔，不能改東西或跑指令；先把計畫講清楚。" }
        let unattendedCtrl = UnattendedModeController.shared
        if unattendedCtrl.mode == .unattended {
            s += "\n" + UnattendedModeStore.startupSystemPromptNote(mode: unattendedCtrl.mode, stateFilePath: unattendedCtrl.stateFile.path)
        }
        return s
    }

    // MARK: 工具

    static let toolNames = ["Read", "Write", "Edit", "Bash"]

    static func toolSpecs(plan: Bool) -> [[String: Any]] {
        func f(_ name: String, _ desc: String, _ props: [String: [String: String]], _ req: [String]) -> [String: Any] {
            ["type": "function", "function": ["name": name, "description": desc,
                                              "parameters": ["type": "object", "properties": props, "required": req]]]
        }
        let read = f("Read", "Read a text file. Returns lines with line numbers.",
                     ["file_path": ["type": "string", "description": "Absolute path"],
                      "offset": ["type": "integer", "description": "First line (1-based), optional"],
                      "limit": ["type": "integer", "description": "Number of lines, optional (default 2000)"]], ["file_path"])
        if plan { return [read] }
        return [read,
                f("Write", "Create or overwrite a file with the given content.",
                  ["file_path": ["type": "string", "description": "Absolute path"], "content": ["type": "string"]], ["file_path", "content"]),
                f("Edit", "Replace an exact string in a file. old_string must appear exactly once.",
                  ["file_path": ["type": "string", "description": "Absolute path"], "old_string": ["type": "string"], "new_string": ["type": "string"]],
                  ["file_path", "old_string", "new_string"]),
                f("Bash", "Run a shell command (zsh) in the working directory. Times out after 2 minutes.",
                  ["command": ["type": "string"], "description": ["type": "string", "description": "What the command does, in a few words"]], ["command"])]
    }

    /// target 在 root 裡面嗎：兩邊都解開 symlink 並標準化（去掉 . 和 ..；不存在的子路徑加 .. 也不能繞出去，跟 writeInside 同一套）
    static func isInside(_ target: String, root: String) -> Bool {
        // 先去掉 . 和 ..（不存在的路徑 resolvingSymlinksInPath 不會處理 ..），再用 realpath 解開「最深的、存在的那一層」的 symlink，
        // 剩下不存在的部分接回去；兩邊用同一套，/tmp 和 /private/tmp 這類別名才會一致
        func norm(_ p: String) -> String {
            let std = URL(fileURLWithPath: p).standardizedFileURL.path
            var existing = std, rest: [String] = []
            while existing != "/", !FileManager.default.fileExists(atPath: existing) {
                rest.insert((existing as NSString).lastPathComponent, at: 0)
                existing = (existing as NSString).deletingLastPathComponent
            }
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
            let real = realpath(existing, &buf) != nil ? String(cString: buf) : existing
            return rest.isEmpty ? real : (real == "/" ? "" : real) + "/" + rest.joined(separator: "/")
        }
        let r = norm(root), t = norm(target)
        let base = r.hasSuffix("/") ? r : r + "/"
        return t == String(base.dropLast()) || t.hasPrefix(base)
    }

    private static func path(_ input: [String: Any], _ dir: String) -> String {
        let p = (input["file_path"] as? String ?? "") as NSString
        let e = p.expandingTildeInPath
        return e.hasPrefix("/") ? e : (dir as NSString).appendingPathComponent(e)
    }

    /// Read／Write／Edit
    static func file(_ name: String, _ input: [String: Any], dir: String) -> (String, Bool) {
        let p = path(input, dir)
        let fm = FileManager.default
        switch name {
        case "Read":
            guard let s = try? String(contentsOfFile: p, encoding: .utf8) else {
                return (fm.fileExists(atPath: p) ? "讀不了（不是文字檔？）：\(p)" : "沒有這個檔案：\(p)", false)
            }
            let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
            let from = max(1, (input["offset"] as? NSNumber)?.intValue ?? 1)
            let count = max(1, (input["limit"] as? NSNumber)?.intValue ?? 2000)
            guard from <= lines.count else { return ("檔案只有 \(lines.count) 行", true) }
            var out = ""
            for i in from...(from + min(count, lines.count - from + 1) - 1) {   // 先夾住再加：limit 給 Int.max 會溢位當掉
                let l = lines[i - 1]
                out += String(format: "%6d\t", i) + (l.count > 2000 ? String(l.prefix(2000)) + "…" : String(l)) + "\n"
                if out.count > 100_000 { out += "…（太長，後面截掉）"; break }
            }
            return (out, true)
        case "Write":
            guard let c = input["content"] as? String else { return ("缺少 content（要寫入的內容，要空檔案就給空字串）；沒有動檔案", false) }      // 缺欄位當成空字串會把既有檔案清空
            do {
                try fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try c.write(toFile: p, atomically: true, encoding: .utf8)
                return ("已寫入 \(p)", true)
            } catch { return ("寫不進去：\(error.localizedDescription)", false) }
        case "Edit":
            guard let s = try? String(contentsOfFile: p, encoding: .utf8) else { return ("沒有這個檔案：\(p)", false) }
            let old = input["old_string"] as? String ?? ""
            guard let new = input["new_string"] as? String else { return ("缺少 new_string（要刪掉就給空字串）；沒有動檔案", false) }      // 缺欄位當成空字串會把 old_string 整段刪掉
            guard !old.isEmpty else { return ("old_string 是空的", false) }
            let n = s.components(separatedBy: old).count - 1
            guard n == 1 else { return (n == 0 ? "檔案裡找不到 old_string" : "old_string 出現 \(n) 次，要剛好一次", false) }
            do {
                try s.replacingOccurrences(of: old, with: new).write(toFile: p, atomically: true, encoding: .utf8)
                return ("已修改 \(p)", true)
            } catch { return ("寫不進去：\(error.localizedDescription)", false) }
        default:
            return ("沒有這個工具", false)
        }
    }

    /// Bash：登入 shell、工作資料夾裡跑，2 分鐘到就停；輸出（含錯誤輸出）最多 3 萬字
    static func bash(_ command: String, dir: String, process p: Process) -> (String, Bool) {
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-l", "-c", command]
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env: [String: String] = [:]
        for kv in Workspace.environment() { if let i = kv.firstIndex(of: "=") { env[String(kv[..<i])] = String(kv[kv.index(after: i)...]) } }
        env["CODENV_UNATTENDED_FILE"] = UnattendedModeController.shared.stateFile.path
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return ("開不了 zsh：\(error.localizedDescription)", false) }
        let timer = DispatchWorkItem {
            guard p.isRunning else { return }
            p.terminate()
            // 指令擋掉 SIGTERM（trap '' TERM）就永遠等不到：3 秒後直接 SIGKILL
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: timer)
        // 不用 readDataToEndOfFile：指令留了背景程序（`sleep 500 & echo hi`）時它握著管子，讀到底要等它結束。
        // 改成邊跑邊收，zsh 結束後再等 0.3 秒收尾巴就交差，背景程序照跑
        // 收的時候就設上限（3 萬字最多 12 萬 bytes）：超過的照讀、照丟（不讀的話管子塞滿，指令會卡住），免得 `yes` 之類兩分鐘內把記憶體吃光
        let lock = NSLock()
        var data = Data()
        var dropped = false
        let cap = 120_000
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }   // 讀到底了
            lock.lock()
            let room = cap - data.count
            if room > 0 { data.append(d.prefix(room)) }
            if d.count > max(0, room) { dropped = true }
            lock.unlock()
        }
        p.waitUntilExit()
        timer.cancel()
        Thread.sleep(forTimeInterval: 0.3)
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); let got = data; let wasDropped = dropped; lock.unlock()
        var out = String(decoding: got, as: UTF8.self)
        if out.count > 30_000 || wasDropped { out = String(out.prefix(30_000)) + "\n…（輸出太長，後面截掉）" }
        out = out.trimmingCharacters(in: .newlines)
        let code = p.terminationStatus
        if p.terminationReason == .uncaughtSignal { out += (out.isEmpty ? "" : "\n") + "（被停掉了）" }
        else if code != 0 { out += (out.isEmpty ? "" : "\n") + "（結束代碼 \(code)）" }
        return (out.isEmpty ? "（沒有輸出）" : out, code == 0)
    }

    // MARK: 讀出來

    /// 串流的文字／思考：同一種連續的算一則；換種類就收尾
    private func chunk(_ kind: String, _ t: String) {
        guard !t.isEmpty else { return }
        if open?.kind != kind {
            // 開頭的空行不要（跳過思考時會先吐換行）
            if open == nil, t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            closeOpen()
            let id = "local-" + UUID().uuidString.prefix(8).lowercased()
            open = (id, kind, "")
            emit?(stream(["type": "message_start", "message": ["id": id, "role": "assistant"]], id))
            emit?(stream(["type": "content_block_start", "index": 0, "content_block": kind == "text" ? ["type": "text", "text": ""] : ["type": "thinking", "thinking": ""]], id))
        }
        open?.text += t
        guard let id = open?.id else { return }
        emit?(stream(["type": "content_block_delta", "index": 0, "delta": kind == "text" ? ["type": "text_delta", "text": t] : ["type": "thinking_delta", "thinking": t]], id))
    }

    private func closeOpen() {
        guard let o = open else { return }
        open = nil
        // 完整內容要在 content_block_stop 之前送：畫面收到 stop 就把那塊標成完成，之後來的整則會當成新的一塊（思考會畫兩次）
        let body = o.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            let block: [String: Any] = o.kind == "text" ? ["type": "text", "text": body] : ["type": "thinking", "thinking": body]
            var msg: [String: Any] = ["id": o.id, "role": "assistant", "content": [block]]
            // 上下文大小（ContextSize 看 input_tokens）
            if let u = usage { msg["usage"] = ["input_tokens": u["prompt_tokens"] ?? 0, "output_tokens": u["completion_tokens"] ?? 0] }
            let a: [String: Any] = ["type": "assistant", "message": msg]
            emit?(a); record(a)
        }
        emit?(stream(["type": "content_block_stop", "index": 0], o.id))
        emit?(stream(["type": "message_stop"], o.id))
    }

    private func toolUse(_ id: String, _ name: String, _ input: [String: Any]) -> [String: Any] {
        ["type": "assistant", "message": ["id": "local-tool-" + id, "role": "assistant", "content": [["type": "tool_use", "id": id, "name": name, "input": input]]]]
    }

    private func stream(_ event: [String: Any], _ msgID: String) -> [String: Any] {
        ["type": "stream_event", "event": event, "api_message_id": msgID]
    }

    /// 用假 OpenAI 相容回應測長度截斷：執行 Bash 工具的副作用路徑必須完全不被呼叫。
    static func runToolTruncationSelfTest(in dir: URL, out: String) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let sentinel = dir.appendingPathComponent("truncated-tool-ran")
        let command = "touch " + sentinel.path
        let args = (try? JSONSerialization.data(withJSONObject: ["command": command]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let fakeResponse: [String: Any] = ["choices": [["finish_reason": "length", "delta": ["tool_calls": [[
            "index": 0, "id": "fake-truncated-call", "function": ["name": "Bash", "arguments": args]
        ]]]]]]
        let choice = (fakeResponse["choices"] as? [[String: Any]])?.first ?? [:]
        let reason = choice["finish_reason"] as? String
        let calls = ((choice["delta"] as? [String: Any])?["tool_calls"] as? [[String: Any]] ?? []).map { call -> (id: String, name: String, args: String) in
            let function = call["function"] as? [String: Any] ?? [:]
            return (call["id"] as? String ?? "fake", function["name"] as? String ?? "", function["arguments"] as? String ?? "{}")
        }
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "fake")
        var events: [[String: Any]] = []
        bridge.emit = { events.append($0) }
        bridge.replied(calls, finishReason: reason, continueAfterTruncation: false)
        let hasErrorResult = events.contains { event in
            guard event["type"] as? String == "user",
                  let message = event["message"] as? [String: Any],
                  let block = (message["content"] as? [[String: Any]])?.first,
                  block["type"] as? String == "tool_result" else { return false }
            return block["content"] as? String == truncatedToolError && block["is_error"] as? Bool == true
        }
        let hasVisibleNotice = events.contains { $0["type"] as? String == "system" && $0["status"] as? String == "tool_calls_truncated" && $0["message"] as? String == truncatedToolError }
        let blocked = shouldRejectToolBatch(finishReason: reason, toolCount: calls.count)
        let safeFinishAllowed = !shouldRejectToolBatch(finishReason: "tool_calls", toolCount: 1)
        let textOnlyAllowed = !shouldRejectToolBatch(finishReason: "length", toolCount: 0)
        let noSideEffect = !FileManager.default.fileExists(atPath: sentinel.path)
        let values: [(String, Bool)] = [
            ("length_finish_reason_blocks_tool_batch", blocked),
            ("truncated_tool_returns_error", hasErrorResult),
            ("truncation_notice_is_visible", hasVisibleNotice),
            ("truncated_bash_was_not_run", noSideEffect),
            ("complete_tool_finish_reason_is_allowed", safeFinishAllowed),
            ("length_without_tools_is_not_blocked", textOnlyAllowed)
        ]
        let text = values.map { "\($0.0)=\($0.1)" }.joined(separator: "\n") + "\n"
        try? text.write(toFile: out, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: bridge.transcriptURL)
        return values.allSatisfy(\.1)
    }

    /// Fake tool turn verifies ⌃ Enter is consumed after tools without cancelling the turn or its pending calls.
    static func runSteerSelfTest(in dir: URL, out: String) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let bridge = LocalBridge(session: UUID(), directory: dir.path, model: "fake")
        var events: [[String: Any]] = []
        bridge.emit = { events.append($0) }
        bridge.busy = true
        bridge.turn = 7
        bridge.calls = [("tool-1", "Read", "{}")]
        bridge.queue = [
            ("later", "later", ["role": "user", "content": "later"]),
            ("urgent", "urgent", ["role": "user", "content": "urgent"])
        ]
        bridge.steer("urgent")
        let steeringDidNotInterrupt = bridge.busy && bridge.turn == 7 && bridge.calls.count == 1 && bridge.queue.first?.uuid == "urgent"
        bridge.calls.removeAll()
        let consumed = bridge.consumeSteeredMessage()
        let appended = (bridge.messages.last?["content"] as? String) == "urgent"
        let replayed = events.contains { $0["type"] as? String == "user" && $0["isReplay"] as? Bool == true && $0["uuid"] as? String == "urgent" }
        let queuedOrderKept = bridge.queue.map(\.uuid) == ["later"]
        let remainsInSameTurn = bridge.busy && bridge.turn == 7
        let values: [(String, Bool)] = [
            ("steer_does_not_interrupt_tools", steeringDidNotInterrupt),
            ("steered_message_consumed_after_tool_batch", consumed),
            ("steered_message_added_to_next_model_context", appended),
            ("steered_bubble_replayed_into_chat", replayed),
            ("other_queued_messages_keep_order", queuedOrderKept),
            ("current_turn_remains_active", remainsInSameTurn)
        ]
        let text = values.map { "\($0.0)=\($0.1)" }.joined(separator: "\n") + "\n"
        try? text.write(toFile: out, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: bridge.transcriptURL)
        return values.allSatisfy(\.1)
    }

    /// 送給模型的使用者訊息：看得懂圖的模型有附圖就照 OpenAI 格式（文字＋data URL 圖片）送，其他的只送文字
    private static func content(_ msg: [String: Any], vision: Bool) -> Any {
        let blocks = msg["content"] as? [[String: Any]] ?? []
        guard vision, blocks.contains(where: { $0["type"] as? String == "image" }) else { return text(msg) }
        return blocks.compactMap { b -> [String: Any]? in
            switch b["type"] as? String {
            case "text": return ["type": "text", "text": b["text"] as? String ?? ""]
            case "image":
                guard let src = b["source"] as? [String: Any], let d = src["data"] as? String else { return nil }
                return ["type": "image_url", "image_url": ["url": "data:\(src["media_type"] as? String ?? "image/png");base64,\(d)"]]
            default: return nil
            }
        }
    }

    /// Claude 格式的訊息內容 → 純文字（這個模型看不到圖）
    private static func text(_ msg: [String: Any]) -> String {
        if let s = msg["content"] as? String { return s }
        var parts: [String] = []
        for b in msg["content"] as? [[String: Any]] ?? [] {
            if b["type"] as? String == "text", let t = b["text"] as? String { parts.append(t) }
            if b["type"] as? String == "image" { parts.append("（使用者附了一張圖片，但你看不到圖片；需要的話請使用者用文字描述）") }
        }
        return parts.joined(separator: "\n")
    }

    /// 重開 App 接回對話：從自己記的紀錄排回 OpenAI 格式（思考不送回去）
    private static func rebuild(_ url: URL, vision: Bool) -> [[String: Any]] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        var out: [[String: Any]] = []
        var waiting: [String] = []   // 要了工具還沒有結果的
        func closeTools() {
            for id in waiting { out.append(["role": "tool", "tool_call_id": id, "content": "(no result)"]) }
            waiting.removeAll()
        }
        // 中斷或失敗的那輪紀錄裡沒有回答：補一則 assistant，不要連續兩個 user（很多本機模型的範本不接受）
        func alternate() {
            if out.last?["role"] as? String == "user" { out.append(["role": "assistant", "content": "[Request interrupted by user]"]) }
        }
        for raw in d.split(separator: 0x0a) {
            guard let o = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { continue }
            // 自動壓縮過（LocalCompact.swift）：從最後一次的摘要接著算，前面的不送
            if o["type"] as? String == "system", o["subtype"] as? String == "compact_boundary" { out.removeAll(); waiting.removeAll(); continue }
            if o["isCompactSummary"] as? Bool == true, let s = (o["message"] as? [String: Any])?["content"] as? String {
                out.append(["role": "user", "content": s]); out.append(["role": "assistant", "content": LocalCompact.ack]); continue
            }
            guard let msg = o["message"] as? [String: Any] else { continue }
            let blocks = msg["content"] as? [[String: Any]] ?? []
            switch o["type"] as? String {
            case "user":
                if let s = msg["content"] as? String {
                    if s != "[Request interrupted by user]" { closeTools(); alternate(); out.append(["role": "user", "content": s]) }
                    continue
                }
                let results = blocks.filter { $0["type"] as? String == "tool_result" }
                for r in results {
                    let id = r["tool_use_id"] as? String ?? ""
                    waiting.removeAll { $0 == id }
                    out.append(["role": "tool", "tool_call_id": id, "content": r["content"] as? String ?? ""])
                }
                if results.isEmpty { closeTools(); alternate(); out.append(["role": "user", "content": content(msg, vision: vision)]) }
            case "assistant":
                for b in blocks {
                    switch b["type"] as? String {
                    case "text":
                        closeTools()
                        out.append(["role": "assistant", "content": b["text"] as? String ?? ""])
                    case "tool_use":
                        let id = b["id"] as? String ?? UUID().uuidString
                        let args = (try? JSONSerialization.data(withJSONObject: b["input"] ?? [:])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                        let call: [String: Any] = ["id": id, "type": "function", "function": ["name": b["name"] as? String ?? "", "arguments": args]]
                        // 接在前一則助手訊息後面（同一次回覆的文字＋工具）；前面已經有工具結果就另開一則
                        if var last = out.last, last["role"] as? String == "assistant" {
                            last["tool_calls"] = (last["tool_calls"] as? [[String: Any]] ?? []) + [call]
                            out[out.count - 1] = last
                        } else {
                            out.append(["role": "assistant", "content": "", "tool_calls": [call]])
                        }
                        waiting.append(id)
                    default:
                        break
                    }
                }
            default:
                break
            }
        }
        closeTools()
        alternate()     // 最後一則是 user（上次失敗或中斷、沒有回答就關了）：補 assistant，下一則送出才不會連續兩個 user
        return out
    }

    /// 記一筆進自己的紀錄檔（只記訊息；太長的工具結果截掉，重開才不會慢）
    private func record(_ obj: [String: Any]) {
        var obj = obj
        obj["timestamp"] = obj["timestamp"] ?? Transcripts.stamp()   // 跟 Claude 紀錄同欄位：md 和交接看得到時間
        if var msg = obj["message"] as? [String: Any], var blocks = msg["content"] as? [[String: Any]] {
            for i in blocks.indices {
                if blocks[i]["type"] as? String == "tool_result", let c = blocks[i]["content"] as? String, c.count > 20_000 {
                    blocks[i]["content"] = String(c.prefix(20_000)) + "\n…（紀錄只存前 2 萬字）"
                }
            }
            msg["content"] = blocks
            obj["message"] = msg
        }
        guard let d = Transcripts.redactedJSON(obj) else { return }
        Transcripts.append(d + Data([0x0a]), to: transcriptURL)      // 寫不進去會記進事件紀錄（Transcripts.append）
    }
}

/// 讀 server-sent events（一行一個「data: {…}」）；事件、結束都回主執行緒
final class SSE: NSObject, URLSessionDataDelegate {
    private var buffer = Data()
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private let onEvent: ([String: Any]) -> Void
    private let onDone: (String?) -> Void
    private var status = 0
    private var body = Data()   // 不是 200 時的錯誤內容
    private var receivedDone = false
    private var receivedFinishReason = false

    init(_ request: URLRequest, onEvent: @escaping ([String: Any]) -> Void, onDone: @escaping (String?) -> Void) {
        self.onEvent = onEvent
        self.onDone = onDone
        super.init()
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: .main)
        task = session.dataTask(with: request)
        task?.resume()
    }

    func cancel() { task?.cancel(); session.invalidateAndCancel() }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 0
        completionHandler(.allow)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard status == 200 else { body.append(data); return }
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0a) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            consume(line)
        }
    }

    private func consume(_ rawLine: Data) {
        var line = rawLine
        if line.last == 0x0d { line.removeLast() }
        guard line.starts(with: Data("data: ".utf8)) else { return }
        let payload = line.dropFirst(6)
        if payload.starts(with: Data("[DONE]".utf8)) { receivedDone = true; return }
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return }
        if let choices = o["choices"] as? [[String: Any]],
           choices.contains(where: { $0["finish_reason"] is String }) {
            receivedFinishReason = true
        }
        onEvent(o)
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if status == 200, !buffer.isEmpty {
            // SSE 最後一行可能沒有換行；關閉連線時仍要解析完整的 data frame。
            consume(buffer)
            buffer.removeAll()
        }
        if let e = error as? URLError, e.code == .cancelled { return }
        if let error {
            if receivedFinishReason { onDone(nil); return }
            if let e = error as? URLError { onDone("URLError \(e.errorCode)：\(e.localizedDescription)") }
            else { onDone(error.localizedDescription) }
            return
        }
        if status != 200 { onDone(L("伺服器回 \(status)：") + String(decoding: body.prefix(300), as: UTF8.self)); return }
        guard receivedDone || receivedFinishReason else { onDone(L("串流中途斷掉")); return }
        onDone(nil)
    }
}
