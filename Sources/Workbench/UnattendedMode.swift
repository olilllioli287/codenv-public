import AppKit
import Combine
import Darwin
import Foundation
import IOKit.pwr_mgt
import SwiftUI

// MARK: - 無人看管模式資料模型與純邏輯持久化（C605–C609）
// 規則：
// 1. 狀態全部存於 <state-dir>/unattended.json（正式為 Edition.support("unattended.json")），
//    絕不寫入 UserDefaults（com.local.aiworkbench）。
// 2. 絕不動任何安全權限邊界（不改 ChatSession.claudePermissionArguments、--settings、settings.json 或 hook）。
// 3. 紅線動作一律走專用安全入隊（強制 status = "proposed"、忽略 autoApprove、僅 1 個 owner="你" 步驟、零 @agy 步驟）。
// 4. 任務連動防休眠只在 unattended + 活躍工作時啟用；測試實例（--state-dir 或 --background）一律注入 MockIdleSleepBackend。

enum PresenceMode: String, Codable, Equatable {
    case present
    case unattended
}

struct UnattendedDecision: Codable, Identifiable, Equatable {
    let id: String
    let at: String
    let by: String
    let summary: String
    let reason: String?
    var acknowledgedAt: String?
}

struct UnattendedPendingSummary: Codable, Equatable {
    let from: String
    let to: String
    var decisionIDs: [String]
}

struct UnattendedState: Codable, Equatable {
    var version: Int = 1
    var mode: PresenceMode = .present
    var since: String = ""
    /// 付費 API 自主花費上限（待決 #2 = A：固定 0 USD，fail-closed）
    var paidCapUSD: Double = 0.0
    /// 尚未按「知道了」確認的代決紀錄
    var decisions: [UnattendedDecision] = []
    /// 由 unattended 切回 present 時建立，按「知道了」後清除
    var pendingSummary: UnattendedPendingSummary? = nil
    /// 已歸檔的代決紀錄（上限 200 筆）
    var history: [UnattendedDecision] = []

    static let maxHistoryCount = 200
}

enum UnattendedStoreError: Error, Equatable, CustomStringConvertible {
    case corruptFile(String)
    case notUnattended
    case emptyInput(String)
    case lockTimeout
    case ioFailed(String)

    var description: String {
        switch self {
        case .corruptFile(let msg): return "unattended.json 損壞（已保留原檔不動，退回「人在」模式）：\(msg)"
        case .notUnattended: return "目前是「人在」模式，不能寫入無人看管代決（請先切換到「無人看管」）"
        case .emptyInput(let field): return "\(field) 不能是空的"
        case .lockTimeout: return "unattended.json 檔案鎖逾時，請稍後再試"
        case .ioFailed(let msg): return "unattended.json 讀寫失敗：\(msg)"
        }
    }
}

enum UnattendedPathGuard {
    static func isSymlinkPath(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    enum StateDirArg {
        case absent
        case valid(URL)
        case invalid(String)
    }

    static func parseStateDirArgument(
        _ arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> StateDirArg {
        if let i = arguments.firstIndex(of: "--state-dir") {
            guard i + 1 < arguments.count else {
                return .invalid("--state-dir 缺少目錄路徑，已拒絕退回正式資料夾")
            }
            let raw = arguments[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty && !raw.hasPrefix("-") else {
                return .invalid("--state-dir 不能為空或以 '-' 開頭，已拒絕退回正式資料夾")
            }
            return .valid(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true))
        }
        if let envVal = environment["CODENV_STATE_DIR"] {
            let raw = envVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty && !raw.hasPrefix("-") else {
                return .invalid("CODENV_STATE_DIR 不能為空或以 '-' 開頭，已拒絕退回正式資料夾")
            }
            return .valid(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true))
        }
        return .absent
    }

    static func stateDirFromArguments(
        _ arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        if case .valid(let url) = parseStateDirArgument(arguments, environment: environment) {
            return url
        }
        return nil
    }

    private static func invalidStateDirSentinel(filename: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("codenv-invalid-state-dir-rejected", isDirectory: true)
            .appendingPathComponent(filename)
    }

    static func isInsideDirectory(_ file: URL, root: URL) -> Bool {
        let std = file.standardizedFileURL
        guard !isSymlinkPath(file), !isSymlinkPath(std) else { return false }
        let canonRoot = UsageSnapshotWriter.canonicalDirectoryPath(root)
        let canonParent = UsageSnapshotWriter.canonicalDirectoryPath(std.deletingLastPathComponent())
        guard canonParent == canonRoot || canonParent.hasPrefix(canonRoot + "/") else { return false }
        let resolvedLeaf: String
        if let rp = realpath(std.path, nil) {
            resolvedLeaf = String(cString: rp)
            free(rp)
        } else {
            let leaf = std.lastPathComponent
            guard leaf != ".." && leaf != "." else { return false }
            resolvedLeaf = (canonParent as NSString).appendingPathComponent(leaf)
        }
        return resolvedLeaf == canonRoot || resolvedLeaf.hasPrefix(canonRoot + "/")
    }

    /// 寫入前強制驗證：帶 --state-dir 或 CODENV_STATE_DIR 時拒絕無效值（空字串／'-' 開頭）、symlink state-dir、目標檔本身 symlink 與任何解析落入正式支援目錄或越出 state-dir 的檔案。
    static func validateIsolatedTarget(
        _ targetFile: URL,
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        formalSupportDir: URL = Edition.supportDir
    ) -> Result<Void, UnattendedStoreError> {
        if isSymlinkPath(targetFile) {
            return .failure(.ioFailed("目標檔案為符號連結，已拒絕讀寫"))
        }
        let stateURL: URL
        switch parseStateDirArgument(arguments, environment: environment) {
        case .absent:
            return .success(())
        case .invalid(let why):
            return .failure(.ioFailed(why))
        case .valid(let url):
            stateURL = url
        }
        if isSymlinkPath(stateURL) || UsageSnapshotWriter.isInsideFormalSupportDir(stateURL.appendingPathComponent("unattended.json"), formalSupportDir: formalSupportDir) {
            return .failure(.ioFailed("測試 --state-dir 為符號連結或指向正式支援目錄，已拒絕寫入"))
        }
        if UsageSnapshotWriter.isInsideFormalSupportDir(targetFile, formalSupportDir: formalSupportDir) {
            return .failure(.ioFailed("目標路徑落入正式支援目錄，已拒絕寫入"))
        }
        if !isInsideDirectory(targetFile, root: stateURL) {
            return .failure(.ioFailed("目標路徑越出 --state-dir，已拒絕寫入"))
        }
        return .success(())
    }

    /// 決定 collab.json 路徑：帶 --state-dir 或 CODENV_STATE_DIR 時強制鎖在 state-dir 內；無效值絕不退回正式支援目錄。
    static func resolvedCollabFile(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        formalSupportDir: URL = Edition.supportDir
    ) -> URL {
        switch parseStateDirArgument(arguments, environment: environment) {
        case .invalid:
            return invalidStateDirSentinel(filename: "collab.json")
        case .valid(let dir):
            if let envPath = environment["CODENV_COLLAB_FILE"], !envPath.isEmpty {
                let candidate = URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
                if !UsageSnapshotWriter.isInsideFormalSupportDir(candidate, formalSupportDir: formalSupportDir),
                   isInsideDirectory(candidate, root: dir) {
                    return candidate
                }
            }
            return dir.appendingPathComponent("collab.json")
        case .absent:
            if let envPath = environment["CODENV_COLLAB_FILE"], !envPath.isEmpty {
                return URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
            }
            return formalSupportDir.appendingPathComponent("collab.json")
        }
    }

    /// 決定 unattended.json 路徑：帶 --state-dir 或 CODENV_STATE_DIR 時鎖在 state-dir 內；無效值絕不退回正式支援目錄。
    static func resolvedUnattendedFile(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        formalSupportDir: URL = Edition.supportDir
    ) -> URL {
        switch parseStateDirArgument(arguments, environment: environment) {
        case .invalid:
            return invalidStateDirSentinel(filename: "unattended.json")
        case .valid(let dir):
            if let envPath = environment["CODENV_UNATTENDED_FILE"], !envPath.isEmpty {
                let candidate = URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
                if !UsageSnapshotWriter.isInsideFormalSupportDir(candidate, formalSupportDir: formalSupportDir),
                   isInsideDirectory(candidate, root: dir) {
                    return candidate
                }
            }
            return dir.appendingPathComponent("unattended.json")
        case .absent:
            if let envPath = environment["CODENV_UNATTENDED_FILE"], !envPath.isEmpty {
                return URL(fileURLWithPath: (envPath as NSString).expandingTildeInPath)
            }
            return formalSupportDir.appendingPathComponent("unattended.json")
        }
    }
}

enum UnattendedModeStore {
    static let defaultLockTimeout: TimeInterval = 5.0

    static func formatISO(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    static func parseISO(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }

    static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
    }

    /// 內建紅線（待決 #2 = A：固定內建、付費自主上限 0 USD，暫無規則編輯器 UI）
    static let builtInRedLines: [String] = [
        "會花錢或呼叫付費 API（自主上限 0 USD）",
        "刪除重要檔案、設定或分支",
        "修改全域設定、權限或系統 hook",
        "公開發布、git push 或對外發文寄信",
        "需要使用者本人操作或輸入密碼",
    ]

    /// 新啟動聊天室附加於 --append-system-prompt 的單行模式指引（絕不動 --permission-mode 或 --settings）
    static func startupSystemPromptNote(mode: PresenceMode, stateFilePath: String) -> String {
        let label = mode == .unattended ? "無人看管" : "人在"
        return "目前 codenv 模式：\(label)（狀態檔 \(stateFilePath)，即時查詢請跑 `codenv-todo unattended status`）。「無人看管」時：一般可逆工程小取捨自行決定並記 `codenv-todo unattended decide \"摘要\" --reason \"理由\"`；紅線（花費上限 0 USD／刪重要資料／改全域設定／公開發布 push／需本人動手）一律走 `codenv-todo unattended ask \"決定內容\" --reason \"原因\"` 進「等你決定」佇列，勿停下來問。「人在」時照常互動確認。"
    }

    /// 切換開關當下送給「線上總指揮聊天室」的 1–2 行排隊短通知（硬規定：只送線上總指揮、一律 now=false）
    static func switchNoticeText(to mode: PresenceMode) -> String {
        switch mode {
        case .unattended:
            return "〔模式切換：無人看管〕使用者已離席。可逆小取捨自行決定並記 `codenv-todo unattended decide`；紅線（付費上限 0 USD／刪資料／改設定／發布／需本人動手）一律走 `codenv-todo unattended ask` 入隊，勿停下來問。"
        case .present:
            return "〔模式切換：人在〕使用者已回來。恢復一般協作，需要確認的事項直接詢問，停止自動代決。"
        }
    }

    /// codenv-todo send 於無人看管期間附加的單行模式標記
    static func sendModeTag(mode: PresenceMode) -> String? {
        guard mode == .unattended else { return nil }
        return "〔目前模式：無人看管（可逆小取捨可代決，紅線走 unattended ask）〕\n"
    }

    /// 篩選模式切換當下唯一應收通知的對象：僅限首頁頂層總指揮（area == nil && groups != nil）之未封存、線上運作中 chief 聊天室（絕不含施工子聊天室）。
    static func onlineChiefChatIDs(
        sessions: [SessionLayout],
        isArchived: (UUID) -> Bool,
        isRunning: (UUID) -> Bool
    ) -> [UUID] {
        var out: [UUID] = []
        var seen: Set<UUID> = []
        for session in sessions where session.area == nil && session.groups != nil {
            guard let chiefID = session.chief, seen.insert(chiefID).inserted else { continue }
            guard !isArchived(chiefID), isRunning(chiefID) else { continue }
            out.append(chiefID)
        }
        return out
    }

    /// 正式派送切換通知：只送 onlineChiefChatIDs 篩出的線上未封存總指揮聊天室，且硬編碼 now = false（排隊不插斷）。
    static func deliverSwitchNotice(
        sessions: [SessionLayout],
        text: String,
        isArchived: (UUID) -> Bool,
        isRunning: (UUID) -> Bool,
        deliver: (UUID, String, Bool) -> Bool
    ) -> Int {
        let targets = onlineChiefChatIDs(sessions: sessions, isArchived: isArchived, isRunning: isRunning)
        var sent = 0
        for chiefID in targets {
            if deliver(chiefID, text, false) {
                sent += 1
            }
        }
        return sent
    }

    /// 預留與第 1 件（auto-watch）銜接的唯讀鉤子（不於本分支合併 auto-watch 實作）
    static func shouldPreferAutoWatch(mode: PresenceMode) -> Bool {
        mode == .unattended
    }

    enum SafeReadResult {
        case notFound
        case data(Data)
        case failed(String)
    }

    /// 以 O_RDONLY | O_NOFOLLOW | O_NONBLOCK + fstat(S_ISREG) 安全讀取一般檔案，絕不跟隨符號連結、絕不因 FIFO 卡死。
    static func safeReadRegularFile(_ file: URL) -> SafeReadResult {
        if UnattendedPathGuard.isSymlinkPath(file) {
            return .failed("\(file.lastPathComponent) 為符號連結，已拒絕讀取")
        }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return .notFound }
            if code == ELOOP { return .failed("\(file.lastPathComponent) 為符號連結，已拒絕讀取") }
            return .failed("無法安全開檔（errno=\(code)）")
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return .failed("\(file.lastPathComponent) 非一般檔案，已拒絕讀取")
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .failed("讀檔失敗（errno=\(errno)）")
            }
            if n == 0 { break }
            data.append(buf, count: n)
        }
        return .data(data)
    }

    /// 原子寫入一般檔案（拒絕目標為符號連結；tmp + fsync + rename；失敗時拋錯絕不靜默吞掉）。
    static func atomicWriteBytes(_ data: Data, to file: URL, tmpPrefix: String) throws {
        if UnattendedPathGuard.isSymlinkPath(file) {
            throw UnattendedStoreError.ioFailed("\(file.lastPathComponent) 為符號連結，已拒絕寫入")
        }
        let dir = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(tmpPrefix).\(getpid()).\(UUID().uuidString.prefix(8)).tmp")
        let fd = Darwin.open(tmp.path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw UnattendedStoreError.ioFailed("無法建立暫存檔（errno=\(errno)）")
        }
        var writeErr: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 {
                    if errno == EINTR { continue }
                    writeErr = errno
                    break
                }
                written += n
            }
        }
        if writeErr == 0 && Darwin.fsync(fd) != 0 {
            writeErr = errno
        }
        Darwin.close(fd)
        if writeErr != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw UnattendedStoreError.ioFailed("寫入失敗（errno=\(writeErr)）")
        }
        if Darwin.rename(tmp.path, file.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: tmp)
            throw UnattendedStoreError.ioFailed("原子取代失敗（errno=\(code)）")
        }
    }

    private static func acquireLock(for file: URL, timeout: TimeInterval) -> Result<Int32, UnattendedStoreError> {
        if UnattendedPathGuard.isSymlinkPath(file) {
            return .failure(.ioFailed("目標檔案為符號連結，已拒絕鎖定"))
        }
        let dir = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return .failure(.ioFailed("無法建立目錄：\(error.localizedDescription)"))
        }
        let lockPath = file.path + ".lock"
        if UnattendedPathGuard.isSymlinkPath(URL(fileURLWithPath: lockPath)) {
            return .failure(.ioFailed("鎖檔為符號連結，已拒絕鎖定"))
        }
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            return .failure(.ioFailed("無法開啟鎖檔（errno=\(errno)）"))
        }
        var lst = stat()
        guard Darwin.fstat(fd, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return .failure(.ioFailed("鎖檔非一般檔案，已拒絕鎖定"))
        }
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return .success(fd)
            }
            if errno != EWOULDBLOCK && errno != EINTR {
                let code = errno
                Darwin.close(fd)
                return .failure(.ioFailed("鎖定失敗（errno=\(code)）"))
            }
            if Date() >= deadline {
                Darwin.close(fd)
                return .failure(.lockTimeout)
            }
            usleep(20_000)
        }
    }

    private static func atomicWrite(_ state: UnattendedState, to file: URL, backupBytes: Data?) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let outData = try encoder.encode(state)

        // 若原本已有合法檔案，先原子寫入 .bak；備份失敗即 fail-closed 中止，絕不覆蓋原檔。
        if let prev = backupBytes {
            let bak = file.appendingPathExtension("bak")
            try atomicWriteBytes(prev, to: bak, tmpPrefix: "unattended-bak")
        }
        try atomicWriteBytes(outData, to: file, tmpPrefix: "unattended")
    }

    private static func loadWithRawBytes(from file: URL) -> Result<(UnattendedState, Data?), UnattendedStoreError> {
        if UnattendedPathGuard.isSymlinkPath(file) {
            return .failure(.corruptFile("unattended.json 為符號連結，已拒絕讀取"))
        }
        if case .failure(let isoErr) = UnattendedPathGuard.validateIsolatedTarget(file) {
            return .failure(isoErr)
        }
        switch safeReadRegularFile(file) {
        case .notFound:
            return .success((UnattendedState(), nil))
        case .failed(let msg):
            return .failure(.corruptFile(msg))
        case .data(let data):
            do {
                let decoded = try JSONDecoder().decode(UnattendedState.self, from: data)
                return .success((decoded, data))
            } catch {
                return .failure(.corruptFile(error.localizedDescription))
            }
        }
    }

    /// 讀取狀態檔：以 O_RDONLY | O_NOFOLLOW | O_NONBLOCK + fstat(S_ISREG) 拒絕符號連結與 FIFO；檔不存在 → 預設 present；檔損壞 → 不覆蓋原檔，回傳 failure(.corruptFile)。
    static func load(from file: URL) -> Result<UnattendedState, UnattendedStoreError> {
        loadWithRawBytes(from: file).map(\.0)
    }

    /// 持鎖讀改寫；若原檔已損壞或為符號連結，拒絕覆蓋以保留證據。
    static func mutate(
        file: URL,
        lockTimeout: TimeInterval = defaultLockTimeout,
        _ body: (inout UnattendedState) -> Result<Void, UnattendedStoreError>
    ) -> Result<UnattendedState, UnattendedStoreError> {
        if case .failure(let isoErr) = UnattendedPathGuard.validateIsolatedTarget(file) {
            return .failure(isoErr)
        }
        let lockFD: Int32
        switch acquireLock(for: file, timeout: lockTimeout) {
        case .success(let fd): lockFD = fd
        case .failure(let err): return .failure(err)
        }
        defer {
            flock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
        }

        var state: UnattendedState
        let prevBytes: Data?
        switch loadWithRawBytes(from: file) {
        case .success(let (s, raw)):
            state = s
            prevBytes = raw
        case .failure(let err):
            return .failure(err)
        }

        switch body(&state) {
        case .success:
            do {
                try atomicWrite(state, to: file, backupBytes: prevBytes)
                return .success(state)
            } catch let e as UnattendedStoreError {
                return .failure(e)
            } catch {
                return .failure(.ioFailed(error.localizedDescription))
            }
        case .failure(let err):
            return .failure(err)
        }
    }

    static func setMode(
        _ newMode: PresenceMode,
        file: URL,
        waitingOnYouCount: Int = 0,
        waitingOnYouUnknown: Bool = false,
        now: Date = Date(),
        lockTimeout: TimeInterval = defaultLockTimeout
    ) -> Result<UnattendedState, UnattendedStoreError> {
        let iso = formatISO(now)
        return mutate(file: file, lockTimeout: lockTimeout) { state in
            let prev = state.mode
            if prev == newMode {
                if state.since.isEmpty { state.since = iso }
                return .success(())
            }
            if newMode == .unattended {
                state.mode = .unattended
                state.since = iso
                state.paidCapUSD = 0.0
            } else {
                let from = state.since.isEmpty ? iso : state.since
                state.mode = .present
                state.since = iso
                let unreadIDs = state.decisions.filter { $0.acknowledgedAt == nil }.map(\.id)
                if !unreadIDs.isEmpty || waitingOnYouCount > 0 || waitingOnYouUnknown {
                    state.pendingSummary = UnattendedPendingSummary(from: from, to: iso, decisionIDs: unreadIDs)
                } else {
                    state.pendingSummary = nil
                }
            }
            return .success(())
        }
    }

    static func recordDecision(
        summary: String,
        reason: String?,
        by: String?,
        file: URL,
        now: Date = Date(),
        lockTimeout: TimeInterval = defaultLockTimeout
    ) -> Result<(UnattendedDecision, UnattendedState), UnattendedStoreError> {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSummary.isEmpty else { return .failure(.emptyInput("代決摘要")) }
        let cleanReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBy = (by?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "總指揮"
        let decision = UnattendedDecision(
            id: newID(),
            at: formatISO(now),
            by: cleanBy,
            summary: cleanSummary,
            reason: (cleanReason?.isEmpty == false) ? cleanReason : nil,
            acknowledgedAt: nil
        )
        let res = mutate(file: file, lockTimeout: lockTimeout) { state in
            guard state.mode == .unattended else { return .failure(.notUnattended) }
            state.decisions.append(decision)
            return .success(())
        }
        switch res {
        case .success(let updated): return .success((decision, updated))
        case .failure(let err): return .failure(err)
        }
    }

    static func acknowledgeSummary(
        file: URL,
        now: Date = Date(),
        lockTimeout: TimeInterval = defaultLockTimeout
    ) -> Result<UnattendedState, UnattendedStoreError> {
        let iso = formatISO(now)
        return mutate(file: file, lockTimeout: lockTimeout) { state in
            var archived = state.history
            for var d in state.decisions {
                if d.acknowledgedAt == nil { d.acknowledgedAt = iso }
                archived.append(d)
            }
            if archived.count > UnattendedState.maxHistoryCount {
                archived = Array(archived.suffix(UnattendedState.maxHistoryCount))
            }
            state.history = archived
            state.decisions = []
            state.pendingSummary = nil
            return .success(())
        }
    }
}

// MARK: - 任務連動防休眠（僅限閒置系統睡眠；測試一律注入 Mock）

protocol IdleSleepBackend: AnyObject {
    func acquire(reason: String) -> UInt32?
    func release(id: UInt32)
}

final class RealIdleSleepBackend: IdleSleepBackend {
    func acquire(reason: String) -> UInt32? {
        var assertionID: IOPMAssertionID = 0
        let res = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        return res == kIOReturnSuccess ? assertionID : nil
    }

    func release(id: UInt32) {
        _ = IOPMAssertionRelease(id)
    }
}

final class MockIdleSleepBackend: IdleSleepBackend {
    var shouldFailNextAcquire = false
    private(set) var acquireCount = 0
    private(set) var releaseCount = 0
    private(set) var events: [String] = []
    private var nextID: UInt32 = 100
    private var activeIDs: Set<UInt32> = []

    var currentlyHeld: Bool { !activeIDs.isEmpty }

    func acquire(reason: String) -> UInt32? {
        if shouldFailNextAcquire {
            shouldFailNextAcquire = false
            events.append("acquire_failed:\(reason)")
            return nil
        }
        nextID += 1
        let id = nextID
        activeIDs.insert(id)
        acquireCount += 1
        events.append("acquire:\(id)")
        return id
    }

    func release(id: UInt32) {
        guard activeIDs.remove(id) != nil else { return }
        releaseCount += 1
        events.append("release:\(id)")
    }
}

final class IdleSleepGuard {
    let backend: IdleSleepBackend
    let graceInterval: TimeInterval
    private(set) var assertionID: UInt32?
    private(set) var lastWarning: String?
    private var idleSince: Date?
    private var graceWork: DispatchWorkItem?

    /// 寬限計時器到期瞬間回呼重查目前模式與最新活躍工作數，避免 debounce 期間新工作啟動卻被誤釋鎖。
    var recheckProvider: (() -> (mode: PresenceMode, activeWorkCount: Int))?

    var isHolding: Bool { assertionID != nil }

    init(backend: IdleSleepBackend, graceInterval: TimeInterval = 120) {
        self.backend = backend
        self.graceInterval = graceInterval
    }

    /// 依目前模式與活躍工作數同步防休眠鎖（可在單元測試傳入自訂 now 同步驗證寬限釋放）
    @discardableResult
    func sync(mode: PresenceMode, activeWorkCount: Int, now: Date = Date(), scheduleTimer: Bool = true) -> Bool {
        if mode == .present {
            idleSince = nil
            graceWork?.cancel()
            graceWork = nil
            lastWarning = nil
            releaseNow()
            return false
        }

        if activeWorkCount > 0 {
            idleSince = nil
            graceWork?.cancel()
            graceWork = nil
            if assertionID == nil {
                if let id = backend.acquire(reason: "codenv 無人看管執行活躍任務") {
                    assertionID = id
                    lastWarning = nil
                } else {
                    lastWarning = "防休眠啟用失敗（系統拒絕建立電源鎖，不影響無人看管模式）"
                    EventLog.log("無人看管", lastWarning ?? "防休眠啟用失敗")
                }
            }
            return assertionID != nil
        }

        // unattended 但目前無活躍工作：若未持鎖就不新建；若已持鎖則於寬限後釋放
        guard assertionID != nil else { return false }
        if idleSince == nil {
            idleSince = now
        }
        if let since = idleSince, now.timeIntervalSince(since) >= graceInterval {
            idleSince = nil
            graceWork?.cancel()
            graceWork = nil
            releaseNow()
            return false
        }
        if scheduleTimer && graceWork == nil {
            let remaining = max(0.05, graceInterval - now.timeIntervalSince(idleSince ?? now))
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.graceWork = nil
                // 到期瞬間即時重查最新活躍工作數（防止 debounce 視窗內剛啟動的新任務被誤釋放電源鎖）
                if let recheck = self.recheckProvider {
                    let current = recheck()
                    if current.mode == .unattended && current.activeWorkCount > 0 {
                        self.idleSince = nil
                        return
                    }
                }
                self.idleSince = nil
                self.releaseNow()
            }
            graceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        }
        return assertionID != nil
    }

    func shutdown() {
        idleSince = nil
        graceWork?.cancel()
        graceWork = nil
        releaseNow()
    }

    private func releaseNow() {
        guard let id = assertionID else { return }
        assertionID = nil
        backend.release(id: id)
    }
}

// MARK: - 執行期共享控制器（結合 UI、線上總指揮通知、檔案同步與防休眠）

final class UnattendedModeController: ObservableObject {
    static let shared = UnattendedModeController()

    @Published private(set) var state: UnattendedState = UnattendedState()
    @Published var corruptWarning: String?
    @Published private(set) var sleepGuardWarning: String?
    @Published var toastMessage: String?
    @Published var showingSummarySheet: Bool = false

    let stateFile: URL
    let sleepGuard: IdleSleepGuard
    let isTestIsolated: Bool

    /// 由 MainWindowController 注入：回報目前線上活躍工作數
    var activeWorkCountProvider: (() -> Int)?
    /// 由 MainWindowController 注入：送 1–2 行排隊短通知（now=false）給所有「線上總指揮聊天室」（絕不送給施工子聊天室）
    var notifyOnlineChiefs: ((String) -> Int)?
    /// 由 MainWindowController 注入：讀目前 CollabBoardModel.waitingOnYou
    var waitingOnYouProvider: (() -> Int)?
    /// 由 MainWindowController 注入：回報 collab.json 最近一次讀取是否失敗（無法確認 waitingOnYou 為 0 時 fail-safe 保留彙整）
    var waitingOnYouUnknownProvider: (() -> Bool)?

    private var lastLoadedStamp: (sec: Int, nsec: Int, size: Int64, ino: UInt64)?

    var mode: PresenceMode { state.mode }
    var hasPendingSummary: Bool {
        state.mode == .present && (state.pendingSummary != nil || !state.decisions.isEmpty)
    }

    init(
        stateFile: URL = UnattendedPathGuard.resolvedUnattendedFile(),
        isTestIsolated: Bool = CommandLine.arguments.contains("--state-dir") || CommandLine.arguments.contains("--background"),
        backend: IdleSleepBackend? = nil
    ) {
        self.stateFile = stateFile
        self.isTestIsolated = isTestIsolated
        let chosenBackend: IdleSleepBackend
        if let backend {
            chosenBackend = backend
        } else if isTestIsolated {
            // 硬規定（規格 §2 & C609）：測試實例一律注入 MockIdleSleepBackend，絕不呼叫真 IOKit 電源鎖
            chosenBackend = MockIdleSleepBackend()
        } else {
            chosenBackend = RealIdleSleepBackend()
        }
        self.sleepGuard = IdleSleepGuard(backend: chosenBackend)
        self.sleepGuard.recheckProvider = { [weak self] in
            guard let self else { return (.present, 0) }
            return (self.state.mode, self.activeWorkCountProvider?() ?? 0)
        }
        reloadFromDisk()
    }

    func reloadFromDisk() {
        switch UnattendedModeStore.load(from: stateFile) {
        case .success(let loaded):
            state = loaded
            corruptWarning = nil
            updateStamp()
        case .failure(let err):
            // 損壞檔 fail-safe 退回 present，絕不覆蓋損壞檔
            state = UnattendedState()
            corruptWarning = err.description
            EventLog.log("無人看管", err.description)
        }
        syncSleepGuard()
    }

    func reloadIfChanged() {
        var st = stat()
        if lstat(stateFile.path, &st) != 0 {
            if errno == ENOENT { return }
            reloadFromDisk()
            return
        }
        if (st.st_mode & S_IFMT) != S_IFREG {
            reloadFromDisk()
            return
        }
        let stamp = (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size, st.st_ino)
        if let last = lastLoadedStamp, last == stamp { return }
        let prevMode = state.mode
        reloadFromDisk()
        // 若外部 CLI 在沒有連上 socket 時直接切換狀態檔，App 偵測到模式變更後立即補送排隊通知給線上總指揮
        if corruptWarning == nil && state.mode != prevMode {
            let notified = notifyOnlineChiefs?(UnattendedModeStore.switchNoticeText(to: state.mode)) ?? 0
            EventLog.log("無人看管", "偵測到外部模式切換：\(prevMode.rawValue) → \(state.mode.rawValue)（通知線上總指揮 \(notified) 格）")
        }
    }

    private func updateStamp() {
        var st = stat()
        if lstat(stateFile.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG {
            lastLoadedStamp = (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size, st.st_ino)
        }
    }

    func syncSleepGuard() {
        let active = activeWorkCountProvider?() ?? 0
        _ = sleepGuard.sync(mode: state.mode, activeWorkCount: active)
        let prevWarn = sleepGuardWarning
        let nextWarn = sleepGuard.lastWarning
        if prevWarn != nextWarn {
            sleepGuardWarning = nextWarn
            if let nextWarn, prevWarn == nil {
                toastMessage = nextWarn
            }
        }
    }

    @discardableResult
    func setMode(_ target: PresenceMode, notifyChiefs: Bool = true, presentSummaryIfNeeded: Bool = true) -> Result<(state: UnattendedState, notifiedCount: Int), UnattendedStoreError> {
        let prev = state.mode
        let waitingCount = waitingOnYouProvider?() ?? CollabBoardModel.shared.waitingOnYou
        let waitingUnknown = waitingOnYouUnknownProvider?() ?? (CollabBoardModel.lastSnapshotError != nil)
        let res = UnattendedModeStore.setMode(target, file: stateFile, waitingOnYouCount: waitingCount, waitingOnYouUnknown: waitingUnknown)
        switch res {
        case .success(let updated):
            state = updated
            corruptWarning = nil
            updateStamp()
            syncSleepGuard()
            var notified = 0
            if notifyChiefs && prev != target {
                notified = notifyOnlineChiefs?(UnattendedModeStore.switchNoticeText(to: target)) ?? 0
            }
            if prev == .unattended && target == .present {
                let hasItems = !updated.decisions.isEmpty || waitingCount > 0 || waitingUnknown
                if hasItems && presentSummaryIfNeeded && !isTestIsolated {
                    showingSummarySheet = true
                } else if !hasItems {
                    toastMessage = L("已切回「人在」模式（離席期間無代決或待你決定項目）")
                }
            }
            EventLog.log("無人看管", "模式切換：\(prev.rawValue) → \(target.rawValue)（通知線上總指揮 \(notified) 格）")
            return .success((updated, notified))
        case .failure(let err):
            corruptWarning = err.description
            EventLog.log("無人看管", "切換失敗：\(err.description)")
            return .failure(err)
        }
    }

    func toggleFromUI() {
        let next: PresenceMode = (state.mode == .unattended) ? .present : .unattended
        if next == .present && waitingOnYouProvider == nil {
            CollabBoardModel.shared.reloadTodosSync()
        }
        _ = setMode(next, notifyChiefs: true, presentSummaryIfNeeded: true)
    }

    @discardableResult
    func recordDecision(summary: String, reason: String?, by: String?) -> Result<UnattendedDecision, UnattendedStoreError> {
        let res = UnattendedModeStore.recordDecision(summary: summary, reason: reason, by: by, file: stateFile)
        switch res {
        case .success(let (decision, updated)):
            state = updated
            updateStamp()
            return .success(decision)
        case .failure(let err):
            return .failure(err)
        }
    }

    @discardableResult
    func acknowledgeSummary() -> Result<UnattendedState, UnattendedStoreError> {
        let res = UnattendedModeStore.acknowledgeSummary(file: stateFile)
        switch res {
        case .success(let updated):
            state = updated
            showingSummarySheet = false
            updateStamp()
            return .success(updated)
        case .failure(let err):
            return .failure(err)
        }
    }

    func shutdown() {
        sleepGuard.shutdown()
    }
}

// MARK: - 側欄頂端開關膠囊與切回彙整面板（待決 #3 = A：左側欄頂端 codenv 標題列右側）

struct UnattendedModePill: View {
    @ObservedObject var controller = UnattendedModeController.shared
    @ObservedObject var board = CollabBoardModel.shared
    @Environment(\.uiScale) private var s

    private var elapsedShort: String {
        guard controller.mode == .unattended,
              let since = UnattendedModeStore.parseISO(controller.state.since) else { return "" }
        let mins = max(0, Int(Date().timeIntervalSince(since) / 60))
        if mins < 60 { return "\(mins)m" }
        return "\(mins / 60)h\(mins % 60)m"
    }

    var body: some View {
        HStack(spacing: 4) {
            if let warn = controller.corruptWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11 * s))
                    .foregroundStyle(Color.red)
                    .help(warn)
            }
            if let sleepWarn = controller.sleepGuardWarning {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 11 * s))
                    .foregroundStyle(Color.orange)
                    .help(sleepWarn)
            }
            if controller.hasPendingSummary {
                Button(action: { controller.showingSummarySheet = true }) {
                    Image(systemName: "tray.full.fill")
                        .font(.system(size: 11 * s))
                        .foregroundStyle(Color.orange)
                }
                .buttonStyle(.plain)
                .help(L("檢視離席期間未閱彙整"))
            }
            Button(action: { controller.toggleFromUI() }) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(controller.mode == .unattended ? Color.orange : Color.secondary.opacity(0.45))
                        .frame(width: 6 * s, height: 6 * s)
                    Text(controller.mode == .unattended ? L("無人看管") : L("人在"))
                        .font(InterfaceFont.swiftUIFont(size: 11 * s, weight: controller.mode == .unattended ? .semibold : .regular))
                    if controller.mode == .unattended, !elapsedShort.isEmpty {
                        Text(elapsedShort)
                            .font(InterfaceFont.swiftUIFont(size: 10 * s))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(controller.mode == .unattended ? Color.orange.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(controller.mode == .unattended ? Color.orange.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            .help(controller.mode == .unattended
                  ? L("目前為「無人看管」模式（不改任何權限邊界；紅線會進等你決定佇列）。點一下切回「人在」並檢視彙整。")
                  : L("目前為「人在」模式。點一下切到「無人看管」（總指揮可代決可逆小取捨，紅線進等你決定，活躍任務期間啟用防休眠）。"))
        }
        .sheet(isPresented: $controller.showingSummarySheet) {
            UnattendedSummarySheet(controller: controller, board: board)
        }
    }
}

struct UnattendedSummarySheet: View {
    @ObservedObject var controller: UnattendedModeController
    @ObservedObject var board: CollabBoardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("離席期間彙整")).font(.headline)
                Spacer()
                if let p = controller.state.pendingSummary {
                    Text("\(p.from.prefix(16)) → \(p.to.prefix(16))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("總指揮已代決（\(controller.state.decisions.count)）")).font(.subheadline.bold())
                        if controller.state.decisions.isEmpty {
                            Text(L("離席期間沒有代決紀錄。")).font(.caption).foregroundStyle(.secondary)
                        } else {
                            ForEach(controller.state.decisions) { d in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("• \(d.summary)（\(d.by)）").font(.callout)
                                    if let r = d.reason, !r.isEmpty {
                                        Text("  理由：\(r)").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("等你決定（看板收件匣：\(board.inbox.count)）")).font(.subheadline.bold())
                        if let boardErr = CollabBoardModel.lastSnapshotError {
                            Text(L("警告：目前無法讀取 collab.json（\(boardErr)），可能仍有未顯示的待決項目。"))
                                .font(.caption)
                                .foregroundStyle(Color.red)
                        }
                        if board.inbox.isEmpty {
                            Text(L("目前沒有待你決定的項目。")).font(.caption).foregroundStyle(.secondary)
                        } else {
                            ForEach(board.inbox) { item in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("• \(item.title)").font(.callout)
                                    if let done = item.done, !done.isEmpty {
                                        Text("  \(done)").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Text(L("註：看板「等你決定」項目需於協作看板決定；按「知道了」會標記以上代決已閱。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("稍後再看")) { controller.showingSummarySheet = false }
                Button(L("知道了")) { _ = controller.acknowledgeSummary() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 520, height: 420)
    }
}

// MARK: - MainWindowController 整合（線上總指揮排隊通知、防休眠工作數、socket 指令）

extension MainWindowController {
    func setupUnattendedMode() {
        let ctrl = UnattendedModeController.shared
        ctrl.activeWorkCountProvider = { [weak self] in
            guard let self else { return 0 }
            // 只算正在執行中的 .working（不含 .waiting「在等你」，避免卡在詢問時無限阻止閒置睡眠）
            let workingChats = self.store.status.values.filter { $0 == .working }.count
            let activeIDs = SessionActivity.shared.activeIDs.count
            return workingChats + activeIDs
        }
        ctrl.waitingOnYouProvider = {
            CollabBoardModel.shared.waitingOnYou
        }
        ctrl.waitingOnYouUnknownProvider = {
            CollabBoardModel.lastSnapshotError != nil
        }
        // 硬規定（待決 #1 = A）：經由 UnattendedModeStore.deliverSwitchNotice 篩選線上總指揮，一律 now = false（排隊不插斷）。
        ctrl.notifyOnlineChiefs = { [weak self] text in
            guard let self else { return 0 }
            return UnattendedModeStore.deliverSwitchNotice(
                sessions: self.store.sessions,
                text: text,
                isArchived: { id in
                    guard let conv = self.store.conversation(id) else { return true }
                    return self.store.isArchived(conv)
                },
                isRunning: { id in
                    (self.workspace.panes[id] as? ChatPane)?.session.isRunning == true
                },
                deliver: { [weak self] chiefID, msg, nowFlag in
                    guard let self, let pane = self.workspace.panes[chiefID] as? ChatPane else { return false }
                    return self.commanderDeliver(pane, msg, nil, nowFlag, nil, nil, "無人看管")
                }
            )
        }
        ctrl.syncSleepGuard()
    }

    func handleUnattendedSocketCommand(_ req: [String: Any]) -> [String: Any] {
        let ctrl = UnattendedModeController.shared
        ctrl.reloadIfChanged()
        let op = ((req["op"] as? String) ?? "status").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let callerTitle: String? = {
            if let explicit = (req["by"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            if let conv = req["conv"] as? String, let c = store.conversation(callerPrefix: conv) {
                return c.title
            }
            return nil
        }()

        switch op {
        case "status":
            let st = ctrl.state
            return [
                "ok": true,
                "mode": st.mode.rawValue,
                "since": st.since,
                "paidCapUSD": st.paidCapUSD,
                "unreadDecisions": st.decisions.count,
                "waitingOnYou": CollabBoardModel.shared.waitingOnYou,
                "hasPendingSummary": ctrl.hasPendingSummary,
                "sleepGuardHolding": ctrl.sleepGuard.isHolding,
                "stateFile": ctrl.stateFile.path,
            ]
        case "on":
            switch ctrl.setMode(.unattended, notifyChiefs: true, presentSummaryIfNeeded: false) {
            case .success(let (st, notified)):
                return ["ok": true, "mode": st.mode.rawValue, "since": st.since, "notifiedChiefs": notified, "sleepGuardHolding": ctrl.sleepGuard.isHolding]
            case .failure(let err):
                return ["ok": false, "error": err.description]
            }
        case "off":
            CollabBoardModel.shared.reloadTodosSync()
            switch ctrl.setMode(.present, notifyChiefs: true, presentSummaryIfNeeded: true) {
            case .success(let (st, notified)):
                return [
                    "ok": true,
                    "mode": st.mode.rawValue,
                    "since": st.since,
                    "notifiedChiefs": notified,
                    "unreadDecisions": st.decisions.count,
                    "waitingOnYou": CollabBoardModel.shared.waitingOnYou,
                    "hasPendingSummary": ctrl.hasPendingSummary,
                    "sleepGuardHolding": ctrl.sleepGuard.isHolding,
                ]
            case .failure(let err):
                return ["ok": false, "error": err.description]
            }
        case "decide":
            let summary = (req["summary"] as? String) ?? ""
            let reason = req["reason"] as? String
            switch ctrl.recordDecision(summary: summary, reason: reason, by: callerTitle) {
            case .success(let dec):
                return ["ok": true, "id": dec.id, "at": dec.at, "by": dec.by, "summary": dec.summary]
            case .failure(let err):
                return ["ok": false, "error": err.description]
            }
        case "ask":
            let summary = (req["summary"] as? String) ?? ""
            let reason = req["reason"] as? String
            guard let goalID = CollabBoardModel.addUnattendedDecisionProposal(title: summary, reason: reason, by: callerTitle) else {
                return ["ok": false, "error": "無法寫入等你決定佇列（內容空白、檔案損壞或鎖逾時）"]
            }
            CollabBoardModel.shared.reloadTodosSync()
            return ["ok": true, "id": goalID, "status": "proposed", "waitingOnYou": CollabBoardModel.shared.waitingOnYou]
        default:
            return ["ok": false, "error": "unattended 支援 status、on、off、decide、ask（標記已閱僅限使用者於彙整介面點擊「知道了」）"]
        }
    }
}

// MARK: - 原生隔離探針（--unattended-probe <output.json>，必須搭配 --state-dir 且輸出限於 state-dir 內）

enum UnattendedProbe {
    static func run(in stateDir: URL, outputPath: String, formalSupportDir: URL = Edition.supportDir) -> Bool {
        if UnattendedPathGuard.isSymlinkPath(stateDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(stateDir.appendingPathComponent("unattended.json"), formalSupportDir: Edition.supportDir) {
            FileHandle.standardError.write(Data("codenv：--unattended-probe 拒絕符號連結或正式目錄 --state-dir\n".utf8))
            return false
        }
        let outURL = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath)
        if UnattendedPathGuard.isSymlinkPath(outURL)
            || !UnattendedPathGuard.isInsideDirectory(outURL, root: stateDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(outURL, formalSupportDir: Edition.supportDir) {
            FileHandle.standardError.write(Data("codenv：--unattended-probe 輸出路徑必須位於 --state-dir 內\n".utf8))
            return false
        }

        func writeOut(_ obj: [String: Any]) {
            if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: outURL, options: .atomic)
            }
        }

        let resolvedUnattended = UnattendedPathGuard.resolvedUnattendedFile(formalSupportDir: formalSupportDir)
        let resolvedCollab = UnattendedPathGuard.resolvedCollabFile(formalSupportDir: formalSupportDir)
        let insideState = UnattendedPathGuard.isInsideDirectory(resolvedUnattended, root: stateDir)
            && UnattendedPathGuard.isInsideDirectory(resolvedCollab, root: stateDir)
        let insideFormal = UsageSnapshotWriter.isInsideFormalSupportDir(resolvedUnattended, formalSupportDir: formalSupportDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(resolvedCollab, formalSupportDir: formalSupportDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(resolvedUnattended, formalSupportDir: Edition.supportDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(resolvedCollab, formalSupportDir: Edition.supportDir)
        guard insideState && !insideFormal else {
            writeOut(["ok": false, "insideState": insideState, "insideFormal": insideFormal])
            return false
        }

        // 驗證 symlink --state-dir 指向模擬正式目錄會被 validateIsolatedTarget 拒絕
        let symState = stateDir.appendingPathComponent("sym-to-formal")
        try? FileManager.default.removeItem(at: symState)
        try? FileManager.default.createSymbolicLink(at: symState, withDestinationURL: formalSupportDir)
        defer { try? FileManager.default.removeItem(at: symState) }
        let symStateRejected: Bool = {
            if case .failure = UnattendedPathGuard.validateIsolatedTarget(
                symState.appendingPathComponent("unattended.json"),
                arguments: ["codenv", "--state-dir", symState.path],
                formalSupportDir: formalSupportDir
            ) { return true }
            return false
        }()

        // 1. 驗證測試實例一律注入 MockIdleSleepBackend，絕不使用 RealIdleSleepBackend
        let mockBackend = UnattendedModeController.shared.sleepGuard.backend as? MockIdleSleepBackend
        let isMockBackend = (mockBackend != nil)

        // 2. 直接呼叫正式 UnattendedModeStore.deliverSwitchNotice（與 MainWindowController 共用同一送訊路徑），
        //    捕獲真實傳入的 chiefID 與 nowFlag（不寫死假值），驗證只通知線上未封存總指揮且 now == false
        let chiefOnlineA = UUID(), chiefOfflineB = UUID(), chiefArchivedC = UUID(), workerOnlineD = UUID(), codelabChiefE = UUID()
        let sampleSessions = [
            SessionLayout(name: "A", windows: [], current: nil, area: nil, groups: [UUID()], chief: chiefOnlineA),
            SessionLayout(name: "B", windows: [], current: nil, area: nil, groups: [UUID()], chief: chiefOfflineB),
            SessionLayout(name: "C", windows: [], current: nil, area: nil, groups: [UUID()], chief: chiefArchivedC),
            SessionLayout(name: "Plain", windows: [], current: nil, area: nil, groups: nil, chief: workerOnlineD),
            SessionLayout(name: "CodeLab", windows: [], current: nil, area: "codelab", groups: [UUID()], chief: codelabChiefE),
        ]
        let runningSet: Set<UUID> = [chiefOnlineA, chiefArchivedC, workerOnlineD, codelabChiefE]
        let archivedSet: Set<UUID> = [chiefArchivedC]

        var notifiedTargets: [(id: UUID, nowFlag: Bool, lineCount: Int)] = []
        let controller = UnattendedModeController(stateFile: resolvedUnattended, isTestIsolated: false, backend: mockBackend)
        controller.activeWorkCountProvider = { 1 }
        controller.notifyOnlineChiefs = { text in
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).count
            return UnattendedModeStore.deliverSwitchNotice(
                sessions: sampleSessions,
                text: text,
                isArchived: { archivedSet.contains($0) },
                isRunning: { runningSet.contains($0) },
                deliver: { cid, _, nowFlag in
                    notifiedTargets.append((cid, nowFlag, lines))
                    return true
                }
            )
        }
        let chiefSelectionExact = UnattendedModeStore.onlineChiefChatIDs(
            sessions: sampleSessions,
            isArchived: { archivedSet.contains($0) },
            isRunning: { runningSet.contains($0) }
        ) == [chiefOnlineA]

        // 3. 驗證 --permission-mode 與 --settings 在 present 與 unattended 下完全一致（紅線）
        let permBefore = ChatSession.claudePermissionArguments(permissionMode: nil, generalDefault: "default", extraArgs: [])
        let settingsBefore = ChatSession.claudeSettingsPath(conversationID: "probe-c607", compactGuard: false, protectSharedMemory: false)

        // 切進 unattended → 記錄 1 筆代決 → 安全入隊 1 筆紅線（即使 autoApprove = true）
        let onRes = controller.setMode(.unattended, notifyChiefs: true, presentSummaryIfNeeded: false)
        guard case .success(let onInfo) = onRes else {
            writeOut(["ok": false, "error": "切進 unattended 失敗"])
            return false
        }
        let heldWhileWorking = controller.sleepGuard.isHolding
        let acquireCountAfterOn = mockBackend?.acquireCount ?? -1

        let permDuring = ChatSession.claudePermissionArguments(permissionMode: nil, generalDefault: "default", extraArgs: [])
        let settingsDuring = ChatSession.claudeSettingsPath(conversationID: "probe-c607", compactGuard: false, protectSharedMemory: false)
        let promptNoteDuring = UnattendedModeStore.startupSystemPromptNote(mode: controller.mode, stateFilePath: resolvedUnattended.path)

        let decRes = controller.recordDecision(summary: "採用方案 A 實作快取", reason: "可逆小取捨", by: "總指揮A")
        guard case .success(let dec) = decRes else {
            writeOut(["ok": false, "error": "記錄代決失敗"])
            return false
        }

        // 預置 autoApprove=true 到暫存 collab.json，驗證 addUnattendedDecisionProposal 仍強制 proposed 且零 @agy
        let seedCollab: [String: Any] = ["autoApprove": true, "items": [], "goals": []]
        if let seedData = try? JSONSerialization.data(withJSONObject: seedCollab, options: [.prettyPrinted]) {
            try? seedData.write(to: resolvedCollab, options: .atomic)
        }
        let askGoalID = CollabBoardModel.addUnattendedDecisionProposal(
            title: "是否要呼叫付費 API（預估 $2）",
            reason: "超過無人看管 0 USD 上限",
            by: "總指揮A",
            collabFile: resolvedCollab
        )

        // 讀取 CollabBoardModel 檢驗 waitingOnYou 與 inbox
        let board = CollabBoardModel.shared
        board.reloadTodosSync()
        let waitingAfterAsk = board.waitingOnYou
        let inboxHasAsk = board.inbox.contains { $0.goal == askGoalID && $0.kind == .proposal }

        // 4. 切回 present（presentSummaryIfNeeded: true）→ 檢查釋放防休眠、顯示彙整面板、建立 pendingSummary、重開保留未閱、按「知道了」後關閉並歸檔
        controller.waitingOnYouProvider = { waitingAfterAsk }
        let offRes = controller.setMode(.present, notifyChiefs: true, presentSummaryIfNeeded: true)
        guard case .success = offRes else {
            writeOut(["ok": false, "error": "切回 present 失敗"])
            return false
        }
        let summaryShownOnOff = controller.showingSummarySheet
        let heldAfterOff = controller.sleepGuard.isHolding
        let releaseCountAfterOff = mockBackend?.releaseCount ?? -1

        // 模擬 App 重開（新建 Controller 讀同一個 unattended.json）
        let reopenedBeforeAck = UnattendedModeController(stateFile: resolvedUnattended, isTestIsolated: false, backend: MockIdleSleepBackend())
        let pendingSurvivesReopen = reopenedBeforeAck.hasPendingSummary && reopenedBeforeAck.state.decisions.contains { $0.id == dec.id }

        // 於正開啟彙整面板的 controller 上點「知道了」→ 確認關閉 showingSummarySheet 並歸檔；再模擬 App 重開不重彈
        _ = controller.acknowledgeSummary()
        let summaryClosedAfterAck = !controller.showingSummarySheet
        let reopenedAfterAck = UnattendedModeController(stateFile: resolvedUnattended, isTestIsolated: false, backend: MockIdleSleepBackend())
        let clearedAfterAck = !reopenedAfterAck.hasPendingSummary && reopenedAfterAck.state.decisions.isEmpty
        let archivedWithAckAt = reopenedAfterAck.state.history.contains { $0.id == dec.id && $0.acknowledgedAt != nil }

        // 驗證外部 CLI 寫入磁碟變更時，reloadIfChanged() 會偵測模式切換並透過同一 deliverSwitchNotice 路徑通知線上總指揮
        let notifiedCountBeforeExternal = notifiedTargets.count
        _ = UnattendedModeStore.setMode(.unattended, file: resolvedUnattended)
        controller.reloadIfChanged()
        let externalReloadNotified = controller.mode == .unattended && notifiedTargets.count == notifiedCountBeforeExternal + 1
        _ = controller.setMode(.present, notifyChiefs: false, presentSummaryIfNeeded: false)

        // 驗證 symlink unattended.json 與 symlink collab.json 指向 stateDir 外檔案時必拒絕（絕不寫入 formalSupportDir）
        let extUnattended = stateDir.deletingLastPathComponent().appendingPathComponent("external-unattended-\(UUID().uuidString.prefix(8)).json")
        let extCollab = stateDir.deletingLastPathComponent().appendingPathComponent("external-collab-\(UUID().uuidString.prefix(8)).json")
        try? "{\"version\":1,\"mode\":\"unattended\",\"since\":\"2026-11-27T00:00:00Z\",\"paidCapUSD\":0,\"decisions\":[],\"history\":[]}".write(to: extUnattended, atomically: true, encoding: .utf8)
        try? "{\"items\":[],\"goals\":[]}".write(to: extCollab, atomically: true, encoding: .utf8)
        let symUnattendedFile = stateDir.appendingPathComponent("sym-unattended.json")
        let symCollabFile = stateDir.appendingPathComponent("sym-collab.json")
        try? FileManager.default.removeItem(at: symUnattendedFile)
        try? FileManager.default.removeItem(at: symCollabFile)
        try? FileManager.default.createSymbolicLink(at: symUnattendedFile, withDestinationURL: extUnattended)
        try? FileManager.default.createSymbolicLink(at: symCollabFile, withDestinationURL: extCollab)
        defer {
            try? FileManager.default.removeItem(at: symUnattendedFile)
            try? FileManager.default.removeItem(at: symCollabFile)
            try? FileManager.default.removeItem(at: extUnattended)
            try? FileManager.default.removeItem(at: extCollab)
        }
        let symFileCtrl = UnattendedModeController(stateFile: symUnattendedFile, isTestIsolated: true, backend: MockIdleSleepBackend())
        let symCollabAskRes = CollabBoardModel.addUnattendedDecisionProposal(title: "不該穿透寫入", reason: nil, by: "總指揮A", collabFile: symCollabFile)
        let symFileRejected = (symFileCtrl.mode == .present && symFileCtrl.corruptWarning != nil && symCollabAskRes == nil)

        // 5. 損壞 unattended.json → fail-safe 退回 present 且原檔位元組不動
        let badFile = stateDir.appendingPathComponent("corrupt-unattended.json")
        let badBytes = Data("{broken-json".utf8)
        try? badBytes.write(to: badFile)
        let badController = UnattendedModeController(stateFile: badFile, isTestIsolated: true, backend: MockIdleSleepBackend())
        let corruptFailSafePresent = (badController.mode == .present) && (badController.corruptWarning != nil)
        let corruptBytesIntact = ((try? Data(contentsOf: badFile)) == badBytes)

        // 6. 確認防休眠在活躍工作歸零且過寬限期後自動釋放
        let graceMock = MockIdleSleepBackend()
        let graceGuard = IdleSleepGuard(backend: graceMock, graceInterval: 120)
        let t0 = Date()
        _ = graceGuard.sync(mode: .unattended, activeWorkCount: 1, now: t0, scheduleTimer: false)
        let heldAtWork = graceGuard.isHolding
        _ = graceGuard.sync(mode: .unattended, activeWorkCount: 0, now: t0.addingTimeInterval(10), scheduleTimer: false)
        let stillHeldInGrace = graceGuard.isHolding
        _ = graceGuard.sync(mode: .unattended, activeWorkCount: 0, now: t0.addingTimeInterval(135), scheduleTimer: false)
        let releasedAfterGrace = !graceGuard.isHolding && graceMock.releaseCount == 1

        let payload: [String: Any] = [
            "ok": true,
            "insideState": insideState,
            "insideFormal": insideFormal,
            "symStateRejected": symStateRejected,
            "symFileRejected": symFileRejected,
            "externalReloadNotified": externalReloadNotified,
            "isMockBackend": isMockBackend,
            "permissionArgsUnchanged": permBefore == permDuring,
            "settingsPathUnchanged": settingsBefore == settingsDuring,
            "promptMentionsUnattended": promptNoteDuring.contains("無人看管") && promptNoteDuring.contains("unattended ask"),
            "notifiedOnCount": onInfo.notifiedCount,
            "allNotifiedAreChiefsOnly": chiefSelectionExact && !notifiedTargets.isEmpty && notifiedTargets.allSatisfy { $0.id == chiefOnlineA && !$0.nowFlag && $0.lineCount <= 2 },
            "decisionID": dec.id,
            "askGoalID": askGoalID ?? "",
            "waitingAfterAsk": waitingAfterAsk,
            "inboxHasAsk": inboxHasAsk,
            "summaryShownOnOff": summaryShownOnOff,
            "summaryClosedAfterAck": summaryClosedAfterAck,
            "pendingSurvivesReopen": pendingSurvivesReopen,
            "clearedAfterAck": clearedAfterAck,
            "archivedWithAckAt": archivedWithAckAt,
            "corruptFailSafePresent": corruptFailSafePresent,
            "corruptBytesIntact": corruptBytesIntact,
            "heldWhileWorking": heldWhileWorking,
            "heldAfterOff": heldAfterOff,
            "acquireCountAfterOn": acquireCountAfterOn,
            "releaseCountAfterOff": releaseCountAfterOff,
            "heldAtWork": heldAtWork,
            "stillHeldInGrace": stillHeldInGrace,
            "releasedAfterGrace": releasedAfterGrace,
        ]
        writeOut(payload)
        return true
    }
}
