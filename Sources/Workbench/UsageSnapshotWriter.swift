import AppKit
import Darwin
import Foundation

// MARK: - F12 額度唯讀快照寫出器（schema_version = 1）
// 1. 僅供外部程式（如 Hub）唯讀使用；codenv 與 agy-swap 絕不讀回這份檔。
// 2. 本檔不得呼叫任何讀檔 API，只做記憶體狀態組裝與 0600 原子寫檔。
// 3. 絕不輸出 email、token、金鑰、路徑、指令原文、原始 notes/message、Colab 機器名、Codex user/id/alias、magpieAccounts/magpieQuotaTips。
// 4. 寫入失敗僅記一行 EventLog（不含任何快照內容），不影響額度刷新。

final class UsageSnapshotWriter {
    static let shared = UsageSnapshotWriter(observeAppTermination: true)
    static let schemaVersion = 1
    static let fileName = "usage-snapshot.json"
    static let unknownLabel = "unknown"
    static let unknownResource = "unknown"
    static let defaultStaleInterval: TimeInterval = 30 * 60
    static let cacheBackedPoolStaleInterval: TimeInterval = 45 * 60
    static let defaultDebounceInterval: TimeInterval = 1.0
    static let defaultMaxWaitInterval: TimeInterval = 5.0

    static let allowedErrorCodes: Set<String> = [
        "fetch_failed",
        "credential_denied",
        "credential_failed",
        "credential_pending",
        "ledger_unreadable",
        "balance_unavailable",
        "agy_failed",
        "agy_stopped",
        "agy_skipped",
    ]

    private let writerQueue = DispatchQueue(label: "codenv.usage.snapshot.writer", qos: .utility)
    private let debounceInterval: TimeInterval
    private let maxWaitInterval: TimeInterval
    private let targetURLProvider: () -> URL?
    private let cacheStateDirProvider: () -> URL
    private let defaultsProvider: () -> UserDefaults
    private let appVersionProvider: () -> String
    private let nowProvider: () -> Date
    private var snapshotDataOverride: (() -> Data?)?
    private var writeCompletionHandler: ((Bool) -> Void)?
    private weak var boundMonitor: UsageMonitor?

    // 以下狀態皆僅於主執行緒讀寫
    // 僅主流程首輪收尾（completeMainCycleOnMain 或假資料 apply）完成後才解鎖首次寫檔；
    // agy／額外池／Colab 等分支通知在解鎖前只更新記憶體資料、不解鎖也不寫檔。
    private var hasCompletedInitialMainRefresh = false
    private var pendingWork: DispatchWorkItem?
    private var firstPendingAt: Date?
    private var terminateObserver: NSObjectProtocol?

    init(
        debounceInterval: TimeInterval = UsageSnapshotWriter.defaultDebounceInterval,
        maxWaitInterval: TimeInterval = UsageSnapshotWriter.defaultMaxWaitInterval,
        targetURLProvider: @escaping () -> URL? = { UsageSnapshotWriter.defaultFileURL() },
        cacheStateDirProvider: @escaping () -> URL = { AgySwapConfig.current().cacheStateDir },
        defaultsProvider: @escaping () -> UserDefaults = { appDefaults },
        appVersionProvider: @escaping () -> String = { Edition.version },
        nowProvider: @escaping () -> Date = Date.init,
        observeAppTermination: Bool = false,
        snapshotDataOverride: (() -> Data?)? = nil,
        writeCompletionHandler: ((Bool) -> Void)? = nil
    ) {
        self.debounceInterval = max(0, debounceInterval)
        self.maxWaitInterval = max(0, maxWaitInterval)
        self.targetURLProvider = targetURLProvider
        self.cacheStateDirProvider = cacheStateDirProvider
        self.defaultsProvider = defaultsProvider
        self.appVersionProvider = appVersionProvider
        self.nowProvider = nowProvider
        self.snapshotDataOverride = snapshotDataOverride
        self.writeCompletionHandler = writeCompletionHandler

        if observeAppTermination {
            terminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.flushOnTerminate()
            }
        }
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
    }

    func bind(monitor: UsageMonitor) {
        let work: () -> Void = { [weak self, weak monitor] in
            self?.boundMonitor = monitor
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// 測試隔離防線：
    /// 1) XCTest 一律回 nil 拒寫（僅由單測顯式注入暫存 URL）；
    /// 2) 帶 `--state-dir` 但缺少有效路徑、或解析後（含 symlink／子目錄）落在正式 `Edition.supportDir` 底下時一律回 nil，絕不碰正式目錄；
    /// 3) `CODENV_USAGE_FAKE=1` 或其他 `--` 測試旗標未帶 `--state-dir` 時一律回 nil。
    static func defaultIsXCTest(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return true }
        return NSClassFromString("XCTestCase") != nil
    }

    private static func stripTrailingSlash(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func lexicallyNormalizePath(_ path: String) -> String {
        let isAbsolute = path.hasPrefix("/")
        var stack: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if !stack.isEmpty && stack.last != ".." {
                    stack.removeLast()
                } else if !isAbsolute {
                    stack.append("..")
                }
            } else {
                stack.append(String(part))
            }
        }
        let joined = stack.joined(separator: "/")
        return isAbsolute ? "/" + joined : joined
    }

    /// 供路徑守門比對使用的正規化元件：統一為 Unicode NFC 並採 POSIX 大小寫不敏感折疊（macOS 大小寫與 NFC／NFD 不敏感磁碟一致）。
    private static func normalizedPathComponentsForComparison(_ path: String) -> [String] {
        let normalized = stripTrailingSlash(path)
            .precomposedStringWithCanonicalMapping
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
        return normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    /// 取得目錄的正規化實體路徑（以 POSIX `realpath` 展開 symlink 與 `..`；
    /// 目標尚未建立時往上找最近已存在祖先做 `realpath` 再接回剩餘片段，遇懸空 symlink 亦持續解析）。
    static func canonicalDirectoryPath(_ url: URL) -> String {
        func resolveExisting(_ path: String) -> String? {
            guard let resolved = Darwin.realpath(path, nil) else { return nil }
            defer { Darwin.free(resolved) }
            return stripTrailingSlash(String(cString: resolved))
        }
        func readSymlinkTarget(_ path: String) -> String? {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let len = Darwin.readlink(path, &buf, Int(PATH_MAX))
            guard len > 0 else { return nil }
            buf[len] = 0
            return String(cString: buf)
        }

        var current = stripTrailingSlash(url.path)
        for _ in 0..<40 {
            if let exact = resolveExisting(current) {
                return exact
            }
            let segments = current.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if segments.isEmpty {
                return "/"
            }

            var resolvedViaSymlink = false
            var idx = segments.count
            while idx > 0 {
                let prefixPath = "/" + segments[0..<idx].joined(separator: "/")
                let suffix = Array(segments[idx...])
                if let realPrefix = resolveExisting(prefixPath) {
                    let combined = suffix.isEmpty
                        ? realPrefix
                        : realPrefix + "/" + suffix.joined(separator: "/")
                    let normalized = stripTrailingSlash(lexicallyNormalizePath(combined))
                    return resolveExisting(normalized) ?? normalized
                }
                if let linkTarget = readSymlinkTarget(prefixPath) {
                    let parentPath = idx > 1
                        ? "/" + segments[0..<(idx - 1)].joined(separator: "/")
                        : "/"
                    let targetBase = linkTarget.hasPrefix("/")
                        ? linkTarget
                        : (parentPath == "/" ? "/" + linkTarget : parentPath + "/" + linkTarget)
                    current = stripTrailingSlash(
                        suffix.isEmpty
                            ? targetBase
                            : targetBase + "/" + suffix.joined(separator: "/")
                    )
                    resolvedViaSymlink = true
                    break
                }
                idx -= 1
            }
            if !resolvedViaSymlink {
                break
            }
        }
        return stripTrailingSlash(lexicallyNormalizePath(url.standardizedFileURL.resolvingSymlinksInPath().path))
    }

    /// 判斷候選目錄在解析 symlink 與 `..` 後，是否等於或落在正式 `Edition.supportDir` 底下。
    /// 比較一律採大小寫不敏感＋Unicode 正規化（NFC／NFD 視為相同），防止 macOS 預設磁碟別名繞過。
    static func isInsideFormalSupportDir(_ candidate: URL, formalSupportDir: URL) -> Bool {
        func matchesOrInside(path: String, root: String) -> Bool {
            let pathComps = normalizedPathComponentsForComparison(path)
            let rootComps = normalizedPathComponentsForComparison(root)
            guard pathComps.count >= rootComps.count else { return false }
            return zip(pathComps, rootComps).allSatisfy(==)
        }

        let resolvedCandidate = canonicalDirectoryPath(candidate)
        let resolvedFormal = canonicalDirectoryPath(formalSupportDir)
        if matchesOrInside(path: resolvedCandidate, root: resolvedFormal) {
            return true
        }

        let resolvedStdCandidate = canonicalDirectoryPath(candidate.standardizedFileURL)
        let resolvedStdFormal = canonicalDirectoryPath(formalSupportDir.standardizedFileURL)
        if matchesOrInside(path: resolvedStdCandidate, root: resolvedStdFormal) {
            return true
        }

        let stdCandidate = stripTrailingSlash(candidate.standardizedFileURL.path)
        let stdFormal = stripTrailingSlash(formalSupportDir.standardizedFileURL.path)
        return matchesOrInside(path: stdCandidate, root: stdFormal)
    }

    static func defaultFileURL(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        formalSupportDir: URL = Edition.supportDir,
        isXCTest: Bool = UsageSnapshotWriter.defaultIsXCTest()
    ) -> URL? {
        guard !isXCTest else { return nil }

        if let idx = arguments.firstIndex(of: "--state-dir") {
            guard idx + 1 < arguments.count else { return nil }
            let raw = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, !raw.hasPrefix("-") else { return nil }
            let expanded = (raw as NSString).expandingTildeInPath
            let stateDirURL = URL(fileURLWithPath: expanded, isDirectory: true)
            guard !isInsideFormalSupportDir(stateDirURL, formalSupportDir: formalSupportDir) else {
                return nil
            }
            return stateDirURL
                .standardizedFileURL
                .appendingPathComponent(fileName)
        }

        if environment["CODENV_USAGE_FAKE"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
            return nil
        }
        if KeyVault.isTestInstance(arguments) {
            return nil
        }

        return formalSupportDir.standardizedFileURL.appendingPathComponent(fileName)
    }

    /// 確保快照目錄與 `agy-swap` 快取目錄不同，避免 `scanDiskCache` 的 `usage-*.json` 誤認快照檔為帳號。
    static func isSafeTargetDirectory(_ targetDir: URL, cacheStateDir: URL) -> Bool {
        let lhs = normalizedPathComponentsForComparison(canonicalDirectoryPath(targetDir))
        let rhs = normalizedPathComponentsForComparison(canonicalDirectoryPath(cacheStateDir))
        return lhs != rhs
    }

    /// 主流程（`completeMainCycleOnMain` 或假資料 `apply`）收尾時呼叫：解鎖首次寫檔並排程 debounce 寫入。
    func noteMainCycleCompleted() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.noteMainCycleCompleted() }
            return
        }
        hasCompletedInitialMainRefresh = true
        scheduleDebouncedWriteOnMain()
    }

    /// 非主流程分支（agy／額外池／Colab／重置扣次／倍率切換）狀態更新時呼叫：
    /// 若主流程首輪尚未收尾，僅維持記憶體資料、不解鎖首次寫檔；已解鎖後則合併排程寫入。
    func noteChanged() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.noteChanged() }
            return
        }
        guard hasCompletedInitialMainRefresh else { return }
        scheduleDebouncedWriteOnMain()
    }

    private func scheduleDebouncedWriteOnMain() {
        assert(Thread.isMainThread)
        let now = Date()
        if firstPendingAt == nil {
            firstPendingAt = now
        }
        let elapsed = now.timeIntervalSince(firstPendingAt ?? now)
        pendingWork?.cancel()
        pendingWork = nil

        if elapsed >= maxWaitInterval || debounceInterval == 0 {
            firstPendingAt = nil
            enqueueSnapshotOnMain(syncWrite: false)
            return
        }

        let remainingMaxWait = max(0, maxWaitInterval - elapsed)
        let delay = min(debounceInterval, remainingMaxWait)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingWork = nil
            self.firstPendingAt = nil
            self.enqueueSnapshotOnMain(syncWrite: false)
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// App 退出前同步 flush 尚未落盤的快照；若主流程首輪從未收尾解鎖，則不寫任何檔案。
    func flushOnTerminate() {
        let performFlush = { [weak self] in
            guard let self else { return }
            guard self.hasCompletedInitialMainRefresh else { return }
            if let work = self.pendingWork {
                work.cancel()
                self.pendingWork = nil
                self.firstPendingAt = nil
                self.enqueueSnapshotOnMain(syncWrite: true)
            } else {
                self.writerQueue.sync {}
            }
        }
        if Thread.isMainThread {
            performFlush()
        } else {
            DispatchQueue.main.sync(execute: performFlush)
        }
    }

    /// 僅供單元測試等待背景串列佇列寫完。
    func waitForPendingWritesForTest() {
        writerQueue.sync {}
    }

    private func enqueueSnapshotOnMain(syncWrite: Bool) {
        assert(Thread.isMainThread)
        guard let targetURL = targetURLProvider() else {
            return
        }
        let cacheDir = cacheStateDirProvider()
        guard Self.isSafeTargetDirectory(targetURL.deletingLastPathComponent(), cacheStateDir: cacheDir) else {
            EventLog.log("額度快照", "寫入略過（目標目錄與快取目錄重疊）")
            writeCompletionHandler?(false)
            return
        }

        let encodedData: Data?
        if let snapshotDataOverride {
            encodedData = snapshotDataOverride()
        } else if let monitor = boundMonitor {
            let payload = Self.buildPayload(
                monitor: monitor,
                defaults: defaultsProvider(),
                appVersion: appVersionProvider(),
                now: nowProvider()
            )
            encodedData = Self.encodePayload(payload)
        } else {
            encodedData = nil
        }

        guard let data = encodedData else {
            EventLog.log("額度快照", "寫入失敗（序列化失敗）")
            writeCompletionHandler?(false)
            return
        }

        let completion = writeCompletionHandler
        let writeBlock = {
            let ok = Self.writeAtomically(data: data, to: targetURL)
            if !ok {
                EventLog.log("額度快照", "寫入失敗（磁碟寫入錯誤）")
            }
            completion?(ok)
        }

        if syncWrite {
            writerQueue.sync(execute: writeBlock)
        } else {
            writerQueue.async(execute: writeBlock)
        }
    }

    // MARK: - 0600 原子寫檔（open O_EXCL|O_NOFOLLOW + fchmod + writeAllBytes + fsync + close + rename）

    @discardableResult
    static func writeAtomically(data: Data, to targetURL: URL) -> Bool {
        let dirURL = targetURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let tempURL = dirURL.appendingPathComponent(".\(fileName).\(UUID().uuidString).tmp")
        let fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard fd >= 0 else { return false }

        var ok = (Darwin.fchmod(fd, S_IRUSR | S_IWUSR) == 0)
        if ok {
            ok = AgySwapUsageCache.writeAllBytes(data) { ptr, count in
                Darwin.write(fd, ptr, count)
            }
        }
        if ok {
            ok = (Darwin.fsync(fd) == 0)
        }
        let closedOK = (Darwin.close(fd) == 0)
        guard ok && closedOK else {
            _ = Darwin.unlink(tempURL.path)
            return false
        }

        if Darwin.rename(tempURL.path, targetURL.path) != 0 {
            _ = Darwin.unlink(tempURL.path)
            return false
        }
        return true
    }

    // MARK: - 編碼與清洗工具

    static func encodePayload(_ payload: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(payload) else { return nil }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    static func clampedUsedPercent(_ used: Int) -> Int {
        max(0, min(100, used))
    }

    static func finiteDouble(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    static func isValidCurrencyCode(_ raw: String) -> Bool {
        let scalars = Array(raw.unicodeScalars)
        guard scalars.count == 3 else { return false }
        return scalars.allSatisfy { $0.value >= 0x41 && $0.value <= 0x5A }
    }

    private static let forbiddenSecretPatterns: [String] = [
        "sk-",
        "gsk_",
        "nvapi-",
        "aiza",
        "ghp_",
        "gho_",
        "ghs_",
        "ghu_",
        "github_pat_",
        "eyj",
        "bearer",
        "xox",
        "token=",
        "secret",
        "password",
        "api_key",
        "api-key",
        "apikey",
    ]

    /// 共用密鑰／憑證特徵偵測（不分大小寫），供 bucket label 與 Kaggle `resource` 清洗共用。
    static func containsSecretOrCredentialPattern(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("@") || lowered.contains("%40") { return true }
        if forbiddenSecretPatterns.contains(where: { lowered.contains($0) }) {
            return true
        }
        if hasLongASCIIAlnumRun(text, threshold: 20) {
            return true
        }
        return false
    }

    static func sanitizeKaggleResource(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...20).contains(trimmed.count) else { return unknownResource }
        if trimmed.lowercased().contains("http")
            || containsPathOrURLPattern(trimmed)
            || containsSecretOrCredentialPattern(trimmed) {
            return unknownResource
        }
        let allowed = trimmed.unicodeScalars.allSatisfy { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x20 || v == 0x5F || v == 0x2D
        }
        return allowed ? trimmed : unknownResource
    }

    static func mapCodexPlan(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered.contains("enterprise") { return "enterprise" }
        if lowered.contains("team") { return "team" }
        if lowered.contains("plus") { return "plus" }
        if lowered.contains("pro") { return "pro" }
        if lowered.contains("free") { return "free" }
        return "unknown"
    }

    static func mapExtraPoolSource(_ raw: String) -> String {
        if raw.contains("鑰匙圈") { return "keychain" }
        if raw.contains("DeepSeek 官方 API") || raw.contains("官方即時") { return "official-api" }
        if raw.contains("官方數字") {
            return raw.contains("探測") ? "official-probe" : "official-api"
        }
        if raw.contains("本機計數") { return "local-count" }
        if raw.contains("本機估計") { return "local-estimate" }
        if raw.contains("本機帳本") { return "local-ledger" }
        return "unknown"
    }

    private static func hasLongASCIIAlnumRun(_ text: String, threshold: Int) -> Bool {
        var run = 0
        for s in text.unicodeScalars {
            let v = s.value
            let isAlnum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            if isAlnum {
                run += 1
                if run >= threshold { return true }
            } else {
                run = 0
            }
        }
        return false
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 0x30 && s.value <= 0x39
    }

    private static func isCJK(_ v: UInt32) -> Bool {
        (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0x20000 && v <= 0x2A6DF)
    }

    private static let pathSegmentRegex = try! NSRegularExpression(pattern: #"/[A-Za-z0-9._-]+/"#)
    private static let leadingSlashPathRegex = try! NSRegularExpression(pattern: #"(?:^|\s)/[A-Za-z._-][A-Za-z0-9._-]*"#)

    /// 偵測路徑／網址／家目錄特徵，避免把本機路徑或 URL 放進快照 label。
    static func containsPathOrURLPattern(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let forbiddenTokens = [
            "/users/",
            "/private/",
            "/var/",
            "/applications/",
            "/tmp/",
            "/home/",
            "/etc/",
            "/library/",
            "/system/",
            "/volumes/",
            "~/",
            "://",
            ".local/",
        ]
        if forbiddenTokens.contains(where: { lowered.contains($0) }) {
            return true
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        if pathSegmentRegex.firstMatch(in: text, range: range) != nil {
            return true
        }
        if leadingSlashPathRegex.firstMatch(in: text, range: range) != nil {
            return true
        }
        return false
    }

    /// 白名單清洗 bucket label：
    /// 允許 ASCII 字母數字、空白、`* - · ( ) % ／ $ _`、CJK，以及「僅在數字之間」的小數點 `.` 與半形 `/`（如 `1/5`）；
    /// 長度限 1...40，且不含 `@`、`%40`、路徑／網址／家目錄特徵、常見密鑰／憑證前綴或 20 字以上連續 ASCII 英數。不通過一律換成固定值 `"unknown"`。
    static func sanitizeLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return unknownLabel }
        if containsPathOrURLPattern(trimmed) { return unknownLabel }
        if containsSecretOrCredentialPattern(trimmed) { return unknownLabel }

        let scalars = Array(trimmed.unicodeScalars)
        for i in scalars.indices {
            let s = scalars[i]
            let v = s.value
            if v == 0x2E || v == 0x2F { // '.' 與半形 '/' 僅限數字之間（如 4.5、1/5）
                guard i > 0, i + 1 < scalars.count,
                      isASCIIDigit(scalars[i - 1]),
                      isASCIIDigit(scalars[i + 1]) else {
                    return unknownLabel
                }
                continue
            }
            let allowed = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x20   // ' '
                || v == 0x2A   // '*'
                || v == 0x2D   // '-'
                || v == 0xB7   // '·'
                || v == 0x28   // '('
                || v == 0x29   // ')'
                || v == 0x25   // '%'
                || v == 0xFF0F // '／'
                || v == 0x24   // '$'
                || v == 0x5F   // '_'
                || isCJK(v)
            if !allowed { return unknownLabel }
        }
        return trimmed
    }

    private static func normalizedExtraBucketLabel(poolID: String, raw: String) -> String {
        if poolID == "groq" {
            if raw.contains("每日請求") { return "每日請求" }
            if raw.contains("每分鐘") { return "每分鐘額度" }
            if raw.contains("今天呼叫") { return "今日呼叫" }
        } else if poolID == "openrouter" {
            if raw.contains("免費模型每日") { return "免費模型每日" }
            if raw.hasPrefix("用量 $") || raw.contains("用量 $") { return "付費額度" }
            if raw.hasPrefix("今日 $") || raw.contains("今日 $") { return "今日額度" }
            if raw.contains("今天呼叫") { return "今日呼叫" }
        }
        return sanitizeLabel(raw)
    }

    private static func serializeBucket(_ bucket: UsageBucket, labelOverride: String? = nil) -> [String: Any] {
        let used = clampedUsedPercent(bucket.used)
        let remaining = 100 - used
        let cleanLabel = sanitizeLabel(labelOverride ?? bucket.label)
        return [
            "label": cleanLabel,
            "used_pct": used,
            "remaining_pct": remaining,
            "reset_at": UsageMonitor.validResetDate(bucket.resetAt).map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
        ]
    }

    private static func normalizedPoolErrorCode(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return allowedErrorCodes.contains(raw) ? raw : "fetch_failed"
    }

    private static func isStale(readAt: Date?, now: Date, threshold: TimeInterval) -> Bool {
        guard let readAt else { return false }
        return now.timeIntervalSince(readAt) > threshold
    }

    // MARK: - 快照組裝（必須於主執行緒呼叫）

    private struct ExtraPoolSpec {
        let id: String
        let title: String
        let staleTTL: TimeInterval
    }

    private static let extraPoolSpecs: [String: ExtraPoolSpec] = [
        "OpenRouter": ExtraPoolSpec(id: "openrouter", title: "OpenRouter", staleTTL: defaultStaleInterval),
        "Groq": ExtraPoolSpec(id: "groq", title: "Groq", staleTTL: cacheBackedPoolStaleInterval),
        "DeepSeek": ExtraPoolSpec(id: "deepseek", title: "DeepSeek", staleTTL: defaultStaleInterval),
        "Qwen": ExtraPoolSpec(id: "qwen", title: "Qwen", staleTTL: defaultStaleInterval),
        "NVIDIA": ExtraPoolSpec(id: "nvidia", title: "NVIDIA", staleTTL: defaultStaleInterval),
        "AI Studio": ExtraPoolSpec(id: "ai-studio", title: "AI Studio", staleTTL: defaultStaleInterval),
        "Kaggle": ExtraPoolSpec(id: "kaggle", title: "Kaggle", staleTTL: cacheBackedPoolStaleInterval),
        "OpenCode 免費模型": ExtraPoolSpec(id: "opencode", title: "OpenCode 免費模型", staleTTL: defaultStaleInterval),
    ]

    private static let extraPoolOrderedNames: [String] = [
        "OpenRouter",
        "Groq",
        "DeepSeek",
        "Qwen",
        "NVIDIA",
        "AI Studio",
        "Kaggle",
        "OpenCode 免費模型",
    ]

    static func buildPayload(
        monitor: UsageMonitor,
        defaults: UserDefaults = appDefaults,
        appVersion: String = Edition.version,
        now: Date = Date()
    ) -> [String: Any] {
        let versionString = appVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "unknown"
            : appVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        let colab = monitor.currentColabSnapshot()
        let mainReadAt = [monitor.claudeReadAt, monitor.codexReadAt, monitor.copilotReadAt]
            .compactMap { $0 }
            .max()
        let agyEffectiveReadAt = monitor.agyReadAt ?? monitor.agyLegacyCachedReadAtForSnapshot

        var pools: [[String: Any]] = []
        pools.append(buildClaudePool(monitor: monitor, now: now))
        pools.append(buildCodexPool(monitor: monitor, now: now))
        pools.append(buildCopilotPool(monitor: monitor, now: now))
        pools.append(buildAgyAccountsPool(monitor: monitor, now: now))
        pools.append(buildAgyTotalPool(monitor: monitor, defaults: defaults, now: now))
        pools.append(buildColabPool(colab: colab, now: now))
        pools.append(contentsOf: buildExtraPools(monitor: monitor, now: now))

        let refreshPayload: [String: Any] = [
            "main_read_at": mainReadAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "extra_read_at": monitor.extraLoadedAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "agy_read_at": agyEffectiveReadAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "colab_read_at": colab.readAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
        ]

        return [
            "schema_version": schemaVersion,
            "generated_at": AgySwapUsageCache.formatISO8601UTC(now),
            "app_version": versionString,
            "refresh": refreshPayload,
            "pools": pools,
        ]
    }

    private static func buildClaudePool(monitor: UsageMonitor, now: Date) -> [String: Any] {
        let readAt = monitor.claudeReadAt
        let stale = isStale(readAt: readAt, now: now, threshold: defaultStaleInterval)
        let buckets = monitor.buckets.map { serializeBucket($0) }
        var metrics: [String: Any] = [:]
        if let expiry = monitor.claudeLoginExpiry {
            metrics["login_expires_at"] = AgySwapUsageCache.formatISO8601UTC(expiry.expiresAt)
        }

        let fallbackError = (monitor.mainCycleAttemptedClaude && monitor.error != nil) ? "fetch_failed" : nil
        let errorCode = normalizedPoolErrorCode(monitor.claudeError ?? fallbackError)
        let hasError = (errorCode != nil)
        let hasData = !buckets.isEmpty
        let status: String
        if hasError {
            status = "error"
        } else if hasData {
            status = stale ? "stale" : "ok"
        } else {
            status = "no_data"
        }

        var entry: [String: Any] = [
            "id": "claude",
            "title": "Claude Code",
            "source": "claude-cli",
            "status": status,
            "read_at": readAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "stale": hasData ? stale : false,
            "buckets": buckets,
            "metrics": metrics,
        ]
        if let errorCode { entry["error_code"] = errorCode }
        return entry
    }

    private static func buildCodexPool(monitor: UsageMonitor, now: Date) -> [String: Any] {
        let readAt = monitor.codexReadAt
        let stale = isStale(readAt: readAt, now: now, threshold: defaultStaleInterval)
        let source: String
        if let s = monitor.codexSource, s == "magpie" || s == "codex-app-server" {
            source = s
        } else {
            source = "unknown"
        }

        let buckets = monitor.codexBuckets.map { serializeBucket($0) }
        // 絕不輸出 user／id／alias／plan 原字串
        let accounts: [[String: Any]] = monitor.codexAccounts.enumerated().map { index, account in
            [
                "index": index,
                "plan": mapCodexPlan(account.plan),
                "active": account.active,
                "buckets": account.buckets.map { serializeBucket($0) },
                "reset_credits": max(0, account.resetCredits),
                "reset_expiries": account.resetExpiries.compactMap(UsageMonitor.validResetDate).map(AgySwapUsageCache.formatISO8601UTC),
            ]
        }

        let errorCode = normalizedPoolErrorCode(monitor.codexError)
        let hasError = (errorCode != nil)
        let hasData = !buckets.isEmpty || !accounts.isEmpty
        let status: String
        if hasError {
            status = "error"
        } else if hasData {
            status = stale ? "stale" : "ok"
        } else {
            status = "no_data"
        }
        let metrics: [String: Any] = [
            "reset_credits": max(0, monitor.codexResets),
            "reset_expiries": monitor.codexResetExpiries.compactMap(UsageMonitor.validResetDate).map(AgySwapUsageCache.formatISO8601UTC),
        ]

        var entry: [String: Any] = [
            "id": "codex",
            "title": "Codex",
            "source": source,
            "status": status,
            "read_at": readAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "stale": hasData ? stale : false,
            "buckets": buckets,
            "accounts": accounts,
            "metrics": metrics,
        ]
        if let errorCode { entry["error_code"] = errorCode }
        return entry
    }

    private static func buildCopilotPool(monitor: UsageMonitor, now: Date) -> [String: Any] {
        let readAt = monitor.copilotReadAt
        let stale = isStale(readAt: readAt, now: now, threshold: defaultStaleInterval)
        let buckets = monitor.copilotBuckets.map { serializeBucket($0) }
        var metrics: [String: Any] = [:]
        if let rem = monitor.copilotRemaining { metrics["remaining"] = max(0, rem) }
        if let tot = monitor.copilotTotal { metrics["total"] = max(0, tot) }

        let footnoteOnly = buckets.isEmpty && !(monitor.copilotFootnote?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if footnoteOnly {
            metrics["footnote_only"] = true
        }

        let errorCode = normalizedPoolErrorCode(monitor.copilotError)
        let hasError = (errorCode != nil)
        let hasData = !buckets.isEmpty
        let status: String
        if hasError {
            status = "error"
        } else if hasData {
            status = stale ? "stale" : "ok"
        } else {
            status = "no_data"
        }

        var entry: [String: Any] = [
            "id": "copilot",
            "title": "GitHub Copilot",
            "source": "gh",
            "status": status,
            "read_at": readAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "stale": hasData ? stale : false,
            "buckets": buckets,
            "metrics": metrics,
        ]
        if let errorCode { entry["error_code"] = errorCode }
        return entry
    }

    /// 將 `monitor.agySwapAccounts` 轉回改動前給 `quota_picker`／`codenv-todo pick` 使用的舊語意：
    /// 1. `loginInvalid == true` 的帳號即使有 Syrtis 補位數字，在快照中仍降回 `.invalid` 與空 `buckets`（避免 pick 誤當成可自動切換帳號）。
    /// 2. Syrtis 歷史檔 mtime > 30 分鐘（`syrtisStale == true`）時，所有 `source == "syrtis"` 的帳號清空回 `.never` 與空 `buckets`。
    ///    差異說明：若現用帳號本輪無 Mac 即時值而由過舊 Syrtis 補位，舊流程曾退回磁碟快取（`.cached`）；
    ///    Writer 在主執行緒僅讀記憶體狀態、不做額外磁碟快取 I/O，故此情境統一轉為 `.never`（兩者皆非 `.live`，皆不進 `agy-total` 亦不使 pool 變 `ok`）。
    ///    已知後果（審查第 2 輪確認、接受）：pick 看不到該現用帳號的磁碟快取數字；若沒有其他帳號有 buckets，`agy-accounts` 的 status 會由 `stale` 變 `no_data`（或依 lastAgyOutcome 為 `error`）。
    static func legacyPickAccounts(
        from accounts: [AgySwapAccountDisplay],
        syrtisStale: Bool
    ) -> [AgySwapAccountDisplay] {
        accounts.map { account in
            if account.loginInvalid {
                return AgySwapAccountDisplay(
                    name: account.name,
                    isActive: account.isActive,
                    state: .invalid,
                    readAt: nil,
                    ageText: L("登入失效"),
                    buckets: [],
                    source: nil,
                    loginInvalid: true
                )
            }
            if syrtisStale && account.source == "syrtis" {
                return AgySwapAccountDisplay(
                    name: account.name,
                    isActive: account.isActive,
                    state: .never,
                    readAt: nil,
                    ageText: L("還沒讀過"),
                    buckets: [],
                    source: nil,
                    loginInvalid: false
                )
            }
            return account
        }
    }

    private static func buildAgyAccountsPool(monitor: UsageMonitor, now: Date) -> [String: Any] {
        // 明確禁止讀取 monitor.magpieAccounts / monitor.magpieQuotaTips（含未遮罩 email）。
        let isSwap = monitor.usesSwapAccountDisplay
        let mode = isSwap ? "swap" : "legacy"
        let syrtisStale = isSwap ? monitor.syrtisReadResult.stale : false

        var accountsPayload: [[String: Any]] = []
        var hasLiveAccount = false
        var hasAnyAccountBuckets = false

        if isSwap {
            let pickAccounts = legacyPickAccounts(from: monitor.agySwapAccounts, syrtisStale: syrtisStale)
            for account in pickAccounts {
                guard AgySwapUsageCache.isValidAccountName(account.name) else { continue }
                let acctSource: Any
                if let src = account.source, src == "mac" || src == "syrtis" {
                    acctSource = src
                } else {
                    acctSource = NSNull()
                }
                let cleanBuckets = account.buckets
                    .filter { !$0.label.lowercased().contains("argon") }
                    .map { serializeBucket($0) }
                if !cleanBuckets.isEmpty {
                    hasAnyAccountBuckets = true
                    if account.state == .live { hasLiveAccount = true }
                }
                accountsPayload.append([
                    "name": account.name,
                    "active": account.isActive,
                    "source": acctSource,
                    "state": account.state.rawValue,
                    "read_at": account.readAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
                    "buckets": cleanBuckets,
                ])
            }
        } else {
            let candidateName = monitor.agyLegacyAccountNameForSnapshot
            let safeName: String
            if let candidateName, AgySwapUsageCache.isValidAccountName(candidateName) {
                safeName = candidateName
            } else {
                safeName = "default"
            }
            let cleanBuckets = monitor.agyBuckets
                .filter { !$0.label.lowercased().contains("argon") }
                .map { serializeBucket($0) }
            let state: AgySwapAccountState
            let acctReadAt: Date?
            let acctSource: Any
            if !cleanBuckets.isEmpty, let cachedAt = monitor.agyLegacyCachedReadAtForSnapshot {
                state = .cached
                acctReadAt = cachedAt
                acctSource = (monitor.agyLegacyCachedSourceForSnapshot == "mac") ? "mac" : NSNull()
                hasAnyAccountBuckets = true
            } else if !cleanBuckets.isEmpty {
                state = .live
                acctReadAt = monitor.agyReadAt ?? monitor.updated
                acctSource = "mac"
                hasAnyAccountBuckets = true
                hasLiveAccount = true
            } else {
                state = .never
                acctReadAt = nil
                acctSource = NSNull()
            }
            accountsPayload.append([
                "name": safeName,
                "active": true,
                "source": acctSource,
                "state": state.rawValue,
                "read_at": acctReadAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
                "buckets": cleanBuckets,
            ])
        }

        let effectiveReadAt = monitor.agyReadAt ?? monitor.agyLegacyCachedReadAtForSnapshot
        let timeStale = isStale(readAt: effectiveReadAt, now: now, threshold: defaultStaleInterval)

        let status: String
        var errorCode: String? = nil
        if hasAnyAccountBuckets {
            if !hasLiveAccount || timeStale {
                status = "stale"
            } else {
                status = "ok"
            }
        } else {
            switch monitor.lastAgyOutcome {
            case .failed:
                status = "error"
                errorCode = "agy_failed"
            case .stopped:
                status = "error"
                errorCode = "agy_stopped"
            case .skipped:
                status = "error"
                errorCode = "agy_skipped"
            case .ok, .none:
                status = "no_data"
            }
        }

        var entry: [String: Any] = [
            "id": "agy-accounts",
            "title": "agy",
            "source": "agy-swap",
            "mode": mode,
            "syrtis_stale": syrtisStale,
            "status": status,
            "read_at": effectiveReadAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "stale": (effectiveReadAt != nil) && (status == "stale"),
            "accounts": accountsPayload,
        ]
        if let errorCode { entry["error_code"] = errorCode }
        return entry
    }

    private static func buildAgyTotalPool(
        monitor: UsageMonitor,
        defaults: UserDefaults,
        now: Date
    ) -> [String: Any] {
        let effectiveReadAt = monitor.agyReadAt
        let stale = isStale(readAt: effectiveReadAt, now: now, threshold: defaultStaleInterval)

        let summary: AgyTotalSummary?
        if monitor.usesSwapAccountDisplay {
            let multipliers = AgyPlanMultipliers.load(from: defaults)
            let syrtisStale = monitor.syrtisReadResult.stale
            let pickAccounts = legacyPickAccounts(
                from: monitor.agySwapAccounts,
                syrtisStale: syrtisStale
            )
            summary = AgyTotalSummary.computeTotalSummary(
                accounts: pickAccounts,
                syrtisStale: syrtisStale,
                planMultipliers: multipliers
            )
        } else {
            summary = nil
        }

        let rows: [[String: Any]] = (summary?.rows ?? []).map { row in
            [
                "label": sanitizeLabel(row.displayLabel),
                "remaining_pct": max(0, min(100, row.percent)),
                "covered": max(0, row.covered),
                "eligible_total": max(0, row.eligibleTotal),
                "total": max(0, row.total),
            ]
        }

        let excluded: [[String: Any]] = (summary?.rows.first?.excludedAccounts ?? []).compactMap { item in
            guard AgySwapUsageCache.isValidAccountName(item.name) else { return nil }
            return [
                "name": item.name,
                "reason": item.reason.rawValue,
            ]
        }

        let status: String = rows.isEmpty ? "no_data" : (stale ? "stale" : "ok")
        return [
            "id": "agy-total",
            "title": "agy 合計",
            "source": "agy-swap",
            "status": status,
            "read_at": effectiveReadAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "stale": rows.isEmpty ? false : stale,
            "weighted": summary?.isWeighted ?? false,
            "rows": rows,
            "excluded": excluded,
        ]
    }

    private static func buildColabPool(colab: UsageMonitor.ColabSnapshot, now: Date) -> [String: Any] {
        let readAt = colab.readAt
        let balance = finiteDouble(colab.balance)
        let rate = finiteDouble(colab.ratePerHour)
        let stale = isStale(readAt: readAt, now: now, threshold: defaultStaleInterval)

        var metrics: [String: Any] = [
            "machine_count": max(0, colab.machineCount),
        ]
        if let balance { metrics["balance"] = balance }
        if let rate { metrics["rate_per_hour"] = rate }

        let status: String
        if balance != nil {
            status = stale ? "stale" : "ok"
        } else {
            status = "no_data"
        }

        return [
            "id": "colab",
            "title": "Colab",
            "source": "colab-cli",
            "status": status,
            "read_at": readAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
            "stale": (balance != nil) ? stale : false,
            "buckets": [] as [[String: Any]],
            "metrics": metrics,
        ]
    }

    private static func inferExtraErrorCode(pool: ExtraKeyPool) -> String? {
        if let explicit = pool.snapshotMetrics?.errorCode, allowedErrorCodes.contains(explicit) {
            return explicit
        }
        guard let message = pool.message, !message.isEmpty else {
            // Kaggle 失敗時 notes[0] 為 "查不到（...）" 且 kaggleQuotas 為空
            if pool.name == "Kaggle" && pool.kaggleQuotas.isEmpty && pool.notes.first?.hasPrefix("查不到") == true {
                return "fetch_failed"
            }
            return nil
        }
        if message == ExtraKeySources.denied || message.contains("沒權限") { return "credential_denied" }
        if message.contains("等鑰匙圈授權") { return "credential_pending" }
        if message.contains("讀金鑰失敗") { return "credential_failed" }
        if message.contains("帳本") { return "ledger_unreadable" }
        if message.contains("餘額不足") { return "balance_unavailable" }
        return "fetch_failed"
    }

    private static func buildExtraPools(monitor: UsageMonitor, now: Date) -> [[String: Any]] {
        let allPools = monitor.allExtraKeyPools
        // 額外池尚未載入（includeExtraKeys: false 且 extraLoadedAt == nil）
        if monitor.extraLoadedAt == nil && allPools.isEmpty {
            return extraPoolOrderedNames.compactMap { name -> [String: Any]? in
                guard let spec = extraPoolSpecs[name] else { return nil }
                return [
                    "id": spec.id,
                    "title": spec.title,
                    "source": "unknown",
                    "status": "no_data",
                    "read_at": NSNull(),
                    "stale": false,
                    "buckets": [] as [[String: Any]],
                    "metrics": [:] as [String: Any],
                ]
            }
        }

        var result: [[String: Any]] = []
        for pool in allPools {
            // 固定對映表，不認識的池名一律略過
            guard let spec = extraPoolSpecs[pool.name] else { continue }
            let source = mapExtraPoolSource(pool.source)
            let errorCode = inferExtraErrorCode(pool: pool)

            let buckets: [[String: Any]] = pool.buckets.map { bucket in
                let label = normalizedExtraBucketLabel(poolID: spec.id, raw: bucket.label)
                return serializeBucket(bucket, labelOverride: label)
            }

            var metrics: [String: Any] = [:]
            if let m = pool.snapshotMetrics {
                if let calls = m.callsToday { metrics["calls_today"] = max(0, calls) }
                if let d = m.last429At { metrics["last_429_at"] = AgySwapUsageCache.formatISO8601UTC(d) }
                if let metric = m.last429Metric, ["RPM", "TPM", "RPD"].contains(metric.uppercased()) {
                    metrics["last_429_metric"] = metric.uppercased()
                }
                if let d = m.lastFailureAt { metrics["last_failure_at"] = AgySwapUsageCache.formatISO8601UTC(d) }
                if !m.deepSeekBalances.isEmpty {
                    let cleanBalances: [[String: Any]] = m.deepSeekBalances.compactMap { b in
                        let cur = b.currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        guard isValidCurrencyCode(cur),
                              let total = finiteDouble(b.total),
                              let toppedUp = finiteDouble(b.toppedUp),
                              let granted = finiteDouble(b.granted) else {
                            return nil
                        }
                        return [
                            "currency": cur,
                            "total": total,
                            "topped_up": toppedUp,
                            "granted": granted,
                        ]
                    }
                    if !cleanBalances.isEmpty { metrics["balances"] = cleanBalances }
                }
                if let spent = finiteDouble(m.qwenSpentUSD), spent >= 0 { metrics["spent_usd"] = spent }
                if let cap = finiteDouble(m.qwenCapUSD), cap > 0 { metrics["cap_usd"] = cap }
                if let count = m.qwenCallCount { metrics["call_count"] = max(0, count) }
                if let v = m.freeDailyRemaining { metrics["free_daily_remaining"] = max(0, v) }
                if let v = m.freeDailyLimit { metrics["free_daily_limit"] = max(0, v) }
                if let v = finiteDouble(m.paidUsageUSD) { metrics["paid_usage_usd"] = v }
                if let v = finiteDouble(m.paidLimitUSD) { metrics["paid_limit_usd"] = v }
                if let v = finiteDouble(m.dailyUsageUSD) { metrics["daily_usage_usd"] = v }
                if let v = finiteDouble(m.dailyLimitUSD) { metrics["daily_limit_usd"] = v }
                if let v = finiteDouble(m.weeklyUsageUSD) { metrics["weekly_usage_usd"] = v }
                if let v = finiteDouble(m.monthlyUsageUSD) { metrics["monthly_usage_usd"] = v }
                if let v = m.remainingRequests { metrics["remaining_requests"] = max(0, v) }
                if let v = m.limitRequests { metrics["limit_requests"] = max(0, v) }
                if let v = m.remainingTokens { metrics["remaining_tpm"] = max(0, v) }
                if let v = m.limitTokens { metrics["limit_tpm"] = max(0, v) }
            }

            if !pool.kaggleQuotas.isEmpty {
                let quotas: [[String: Any]] = pool.kaggleQuotas.compactMap { line in
                    guard let rem = finiteDouble(line.remaining),
                          let tot = finiteDouble(line.total),
                          tot > 0 else {
                        return nil
                    }
                    return [
                        "resource": sanitizeKaggleResource(line.resource),
                        "remaining_hours": max(0, rem),
                        "total_hours": tot,
                        "refresh_at": UsageMonitor.validResetDate(line.refreshAt).map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
                    ]
                }
                if !quotas.isEmpty { metrics["quotas"] = quotas }
            }

            let hasStructuredData = !buckets.isEmpty || !metrics.isEmpty
            let effectiveReadAt: Date? = (errorCode != nil && !hasStructuredData)
                ? nil
                : (pool.readAt ?? monitor.extraLoadedAt)
            let stale = isStale(readAt: effectiveReadAt, now: now, threshold: spec.staleTTL)

            let status: String
            if errorCode != nil {
                status = "error"
            } else if !hasStructuredData {
                status = "no_data"
            } else if stale {
                status = "stale"
            } else {
                status = "ok"
            }

            var entry: [String: Any] = [
                "id": spec.id,
                "title": spec.title,
                "source": source,
                "status": status,
                "read_at": effectiveReadAt.map(AgySwapUsageCache.formatISO8601UTC) ?? NSNull(),
                "stale": (status == "stale"),
                "buckets": buckets,
                "metrics": metrics,
            ]
            if let errorCode { entry["error_code"] = errorCode }
            result.append(entry)
        }
        return result
    }
}
