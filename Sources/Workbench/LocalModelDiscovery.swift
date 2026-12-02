import Foundation

/// 掃描 Hugging Face hub cache 中已完整下載的對話模型。此型別不啟動任何推論程序；
/// 路徑與 Python 環境由呼叫端提供，讓單元測試能使用完全隔離的假目錄。
final class LocalModelDiscovery {
    enum Engine: String, Equatable {
        case mlxLM = "mlx_lm"
        case mlxVLM = "mlx_vlm"
        case omlx
    }

    struct Candidate {
        let id: String
        let snapshot: URL
        let engine: Engine?
        let modelType: String?
        let vision: Bool
        let gb: Int
    }

    struct Unsupported {
        let id: String
        let name: String
        let reason: String
    }

    struct Result {
        let candidates: [Candidate]
        let unsupported: [Unsupported]
    }

    struct StreamParts: Equatable {
        let reasoning: [String]
        let content: String?
    }

    struct OmlxLaunchConfiguration: Equatable {
        let arguments: [String]
        let environment: [String: String]
    }

    private struct FingerprintPart: Hashable {
        let path: String
        let modificationTime: TimeInterval
    }

    private let cacheRoot: URL
    private let mlxPythonPath: String
    private let omlxPythonPath: String
    private let knownModelIDs: Set<String>
    private let omlxModelTypes: Set<String>
    private let isExecutable: (String) -> Bool
    private let onConfigRead: (() -> Void)?
    private let logError: (String) -> Void

    private var lastResult = Result(candidates: [], unsupported: [])
    private var lastFingerprint: Set<FingerprintPart>?
    private var lastScanAt = Date.distantPast
    private var loggedModelErrors = Set<String>()

    /// model_type 與 mlx_lm／mlx_vlm 模組檔名不一致時，在此明列對照；不 import Python。
    private static let modelTypeAliases: [String: Set<String>] = [
        "qwen3_5_moe_text": ["qwen3_5_moe", "qwen3_5"],
        "qwen3_5": ["qwen3_5_moe", "qwen3_5"],
        "llama4_text": ["llama4"],
    ]

    private static let nonModelModules: Set<String> = [
        "base", "cache", "convert", "distributed", "layers", "linear", "models",
        "quantization", "rotary_embedding", "sampling", "utils", "vision", "processing",
    ]

    init(
        cacheRoot: URL,
        mlxPythonPath: String,
        omlxPythonPath: String,
        knownModelIDs: Set<String>,
        omlxModelTypes: Set<String> = ["inkling2_loop"],
        isExecutable: @escaping (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        onConfigRead: (() -> Void)? = nil,
        logError: @escaping (String) -> Void = { message in EventLog.log("本機模型", message) }
    ) {
        self.cacheRoot = cacheRoot
        self.mlxPythonPath = mlxPythonPath
        self.omlxPythonPath = omlxPythonPath
        self.knownModelIDs = knownModelIDs
        self.omlxModelTypes = omlxModelTypes
        self.isExecutable = isExecutable
        self.onConfigRead = onConfigRead
        self.logError = logError
    }

    /// 檔案系統掃描及快取只由主執行緒存取。距離上次檢查（含指紋沒變的檢查）不到兩秒就直接沿用上次結果、不 stat；超過兩秒才算指紋，變了才重掃。
    func current(now: Date = Date()) -> Result {
        guard Thread.isMainThread else { return DispatchQueue.main.sync { self.current(now: now) } }

        if now.timeIntervalSince(lastScanAt) < 2 { return lastResult }
        let fingerprint = try? makeFingerprint()
        if let fingerprint, fingerprint == lastFingerprint { lastScanAt = now; return lastResult }

        do {
            let scanned = try scan()
            lastResult = scanned
            lastFingerprint = fingerprint
            lastScanAt = now
            return scanned
        } catch {
            lastScanAt = now
            logError("本機模型快取掃描失敗，保留上次結果：\(error.localizedDescription)")
            return lastResult
        }
    }

    private func makeFingerprint() throws -> Set<FingerprintPart> {
        let fm = FileManager.default
        var parts = Set<FingerprintPart>()
        func add(_ url: URL) throws {
            guard fm.fileExists(atPath: url.path) else { return }
            let attributes = try fm.attributesOfItem(atPath: url.path)
            guard let date = attributes[.modificationDate] as? Date else {
                throw NSError(domain: "LocalModelDiscovery", code: 1, userInfo: [NSLocalizedDescriptionKey: "無法取得目錄修改時間：\(url.lastPathComponent)"])
            }
            parts.insert(FingerprintPart(path: url.path, modificationTime: date.timeIntervalSince1970))
        }

        try add(cacheRoot)
        let roots: [URL]
        if fm.fileExists(atPath: cacheRoot.path) {
            roots = try fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("models--") }
        } else {
            roots = []
        }
        for root in roots {
            try add(root)
            let blobs = root.appendingPathComponent("blobs", isDirectory: true)
            let snapshots = root.appendingPathComponent("snapshots", isDirectory: true)
            try add(blobs)
            try add(snapshots)
            if fm.fileExists(atPath: snapshots.path) {
                for snapshot in try fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil) {
                    try add(snapshot)
                }
            }
        }

        for python in [mlxPythonPath, omlxPythonPath] {
            parts.insert(FingerprintPart(path: python, modificationTime: 0))
        }
        for url in modelDirectories(pythonPath: mlxPythonPath, package: "mlx_lm")
            + modelDirectories(pythonPath: mlxPythonPath, package: "mlx_vlm") {
            try add(url)
        }
        return parts
    }

    private func scan() throws -> Result {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheRoot.path) else { return Result(candidates: [], unsupported: []) }
        let modelDirectories = try fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("models--") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let mlxLMModules = supportedModules(pythonPath: mlxPythonPath, package: "mlx_lm")
        let mlxVLMModules = supportedModules(pythonPath: mlxPythonPath, package: "mlx_vlm")
        let mlxExecutable = isExecutable(mlxPythonPath)
        let vlmAvailable = mlxExecutable && hasPackage(pythonPath: mlxPythonPath, package: "mlx_vlm")
        let omlxAvailable = isExecutable(omlxPythonPath)
        var candidates: [Candidate] = []
        var unsupported: [Unsupported] = []

        for modelDirectory in modelDirectories {
            do {
                guard let id = Self.modelID(fromCacheDirectoryName: modelDirectory.lastPathComponent),
                      let snapshot = try newestCompleteSnapshot(in: modelDirectory),
                      let config = try readJSON(snapshot.appendingPathComponent("config.json")) else { continue }

                let modelType = config["model_type"] as? String
                let isKnown = knownModelIDs.contains(id)
                let vision = config["vision_config"] != nil
                if !isKnown {
                    guard let modelType, !modelType.isEmpty else { continue }
                    let hasTemplate = try hasChatTemplate(in: snapshot)
                    if !hasTemplate { continue }
                }

                if isKnown {
                    candidates.append(Candidate(id: id, snapshot: snapshot, engine: nil, modelType: modelType,
                                                vision: vision, gb: Self.sizeGB(try blobBytes(in: modelDirectory))))
                    continue
                }

                guard let modelType, !modelType.isEmpty else { continue }
                let engine: Engine?
                if vision && vlmAvailable && Self.supports(modelType: modelType, modules: mlxVLMModules) {
                    engine = .mlxVLM
                } else if mlxExecutable && Self.supports(modelType: modelType, modules: mlxLMModules) {
                    engine = .mlxLM
                } else if omlxAvailable && omlxModelTypes.contains(modelType) {
                    engine = .omlx
                } else {
                    engine = nil
                }

                if let engine {
                    candidates.append(Candidate(id: id, snapshot: snapshot, engine: engine, modelType: modelType,
                                                vision: engine == .mlxVLM, gb: Self.sizeGB(try blobBytes(in: modelDirectory))))
                } else if mlxExecutable || omlxAvailable {
                    let reason = omlxModelTypes.contains(modelType) && !omlxAvailable
                        ? "需要 oMLX 環境但找不到（model_type=\(modelType)）"
                        : "model_type=\(modelType) 無法判斷可用引擎（mlx_lm／mlx_vlm／oMLX 不支援）"
                    unsupported.append(Unsupported(id: id, name: Self.displayName(for: id), reason: reason))
                }
            } catch {
                let detail = error.localizedDescription
                let key = "\(modelDirectory.path)\n\(detail)"
                if loggedModelErrors.insert(key).inserted {
                    logError("跳過本機模型目錄 \(modelDirectory.lastPathComponent)：\(detail)")
                }
            }
        }

        return Result(candidates: candidates, unsupported: unsupported.sorted(by: Self.unsupportedOrder))
    }

    private func newestCompleteSnapshot(in modelDirectory: URL) throws -> URL? {
        let directory = modelDirectory.appendingPathComponent("snapshots", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        let snapshots = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        return snapshots.sorted { lhs, rhs in
            let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return left == right ? lhs.lastPathComponent > rhs.lastPathComponent : left > right
        }.first { Self.complete($0) }
    }

    private func readJSON(_ url: URL) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        onConfigRead?()
        let data = try Data(contentsOf: url)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object
    }

    private func hasChatTemplate(in snapshot: URL) throws -> Bool {
        if FileManager.default.fileExists(atPath: snapshot.appendingPathComponent("chat_template.jinja").path) { return true }
        guard let tokenizer = try readJSON(snapshot.appendingPathComponent("tokenizer_config.json")) else { return false }
        if let template = tokenizer["chat_template"] as? String { return !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let templates = tokenizer["chat_template"] as? [String: Any] { return !templates.isEmpty }
        if let templates = tokenizer["chat_template"] as? [[String: Any]] { return !templates.isEmpty }
        return false
    }

    private func blobBytes(in modelDirectory: URL) throws -> Int64 {
        let blobs = modelDirectory.appendingPathComponent("blobs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: blobs.path) else { return 0 }
        let names = try FileManager.default.contentsOfDirectory(atPath: blobs.path)
        return try names.reduce(Int64(0)) { total, name in
            let path = blobs.appendingPathComponent(name).path
            guard FileManager.default.fileExists(atPath: path) else { return total }
            let attributes = try FileManager.default.attributesOfItem(atPath: path)
            guard
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = attributes[.size] as? NSNumber else { return total }
            let (sum, overflow) = total.addingReportingOverflow(size.int64Value)
            return overflow ? Int64.max : sum
        }
    }

    private func modelDirectories(pythonPath: String, package: String) -> [URL] {
        let root = URL(fileURLWithPath: pythonPath).deletingLastPathComponent().deletingLastPathComponent()
        let lib = root.appendingPathComponent("lib", isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: lib.path) else { return [] }
        return names.filter { $0.hasPrefix("python") }.map {
            lib.appendingPathComponent($0, isDirectory: true)
                .appendingPathComponent("site-packages", isDirectory: true)
                .appendingPathComponent(package, isDirectory: true)
                .appendingPathComponent("models", isDirectory: true)
        }
    }

    private func hasPackage(pythonPath: String, package: String) -> Bool {
        let root = URL(fileURLWithPath: pythonPath).deletingLastPathComponent().deletingLastPathComponent()
        let lib = root.appendingPathComponent("lib", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []).contains { name in
            name.hasPrefix("python") && FileManager.default.fileExists(atPath:
                lib.appendingPathComponent(name, isDirectory: true)
                    .appendingPathComponent("site-packages", isDirectory: true)
                    .appendingPathComponent(package, isDirectory: true).path)
        }
    }

    private func supportedModules(pythonPath: String, package: String) -> Set<String> {
        var result = Set<String>()
        for directory in modelDirectories(pythonPath: pythonPath, package: package) {
            guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { continue }
            for url in urls {
                let name = url.lastPathComponent
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let module: String?
                if package == "mlx_lm", !isDirectory, name.hasSuffix(".py") { module = String(name.dropLast(3)) }
                else if package == "mlx_vlm", isDirectory { module = name }
                else { module = nil }
                if let module, !module.hasPrefix("_"), !Self.nonModelModules.contains(module) { result.insert(module) }
            }
        }
        return result
    }

    private static func supports(modelType: String, modules: Set<String>) -> Bool {
        if modules.contains(modelType) { return true }
        return modelTypeAliases[modelType, default: []].contains(where: modules.contains)
    }

    private static func unsupportedOrder(_ lhs: Unsupported, _ rhs: Unsupported) -> Bool {
        let left = lhs.name.lowercased(), right = rhs.name.lowercased()
        return left == right ? lhs.id < rhs.id : left < right
    }

    static func modelID(fromCacheDirectoryName name: String) -> String? {
        guard name.hasPrefix("models--") else { return nil }
        let body = String(name.dropFirst("models--".count))
        guard let separator = body.range(of: "--"),
              separator.lowerBound != body.startIndex,
              separator.upperBound < body.endIndex else { return nil }
        return String(body[..<separator.lowerBound]) + "/" + String(body[separator.upperBound...])
    }

    static func displayName(for id: String) -> String {
        id.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? id
    }

    static func sizeGB(_ bytes: Int64) -> Int {
        guard bytes > 0 else { return 1 }
        let gib = Int64(1_073_741_824)
        let (rounded, overflow) = bytes.addingReportingOverflow(gib - 1)
        if overflow { return Int.max }
        return max(1, Int(rounded / gib))
    }

    static func modelIDForOmlx(_ id: String) -> String { id.replacingOccurrences(of: "/", with: "--") }

    static func omlxLaunchConfiguration(cacheRoot: URL, basePath: URL, port: Int) -> OmlxLaunchConfiguration {
        OmlxLaunchConfiguration(
            arguments: ["serve", "--hf-cache", "--host", "127.0.0.1", "--port", String(port),
                        "--memory-guard-gb", "18", "--base-path", basePath.path],
            environment: ["HF_HUB_OFFLINE": "1", "HF_HUB_CACHE": cacheRoot.path]
        )
    }

    static func streamParts(in delta: [String: Any]) -> StreamParts {
        var reasoning: [String] = []
        if let value = delta["reasoning_content"] as? String { reasoning.append(value) }
        if let value = delta["reasoning"] as? String { reasoning.append(value) }
        return StreamParts(reasoning: reasoning, content: delta["content"] as? String)
    }

    /// 與 LocalBridge.complete 同一套完成判斷，可在不讀取權重內容的情況下測試。
    static func complete(_ snapshot: URL) -> Bool {
        let fm = FileManager.default
        let modelDirectory = snapshot.deletingLastPathComponent().deletingLastPathComponent()
        let blobs = modelDirectory.appendingPathComponent("blobs", isDirectory: true)
        if ((try? fm.contentsOfDirectory(atPath: blobs.path)) ?? []).contains(where: { $0.hasSuffix(".incomplete") }) { return false }
        if fm.fileExists(atPath: snapshot.appendingPathComponent("model.safetensors").path) { return true }
        let index = snapshot.appendingPathComponent("model.safetensors.index.json")
        if let data = try? Data(contentsOf: index),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let map = object["weight_map"] as? [String: String],
           Set(map.values).allSatisfy({ fm.fileExists(atPath: snapshot.appendingPathComponent($0).path) }) { return true }

        let names = (try? fm.contentsOfDirectory(atPath: snapshot.path)) ?? []
        var parts: [Int: Set<Int>] = [:]
        for name in names where name.hasPrefix("model-") && name.hasSuffix(".safetensors") {
            let numbers = name.dropFirst(6).dropLast(12).components(separatedBy: "-of-").compactMap(Int.init)
            if numbers.count == 2 { parts[numbers[1], default: []].insert(numbers[0]) }
        }
        return parts.contains { total, have in total > 0 && have == Set(1...total) }
    }
}
