import AppKit
import Darwin
import Foundation

// MARK: - 一鍵回報 codenv bug 進看板（私人版方案 A）
// 硬規定：
// 1. 全欄位（描述、聊天室名、署名、事件紀錄）皆經獨立無狀態 BugReportSanitizer 強制遮罩，
//    絕不依賴受使用者 allowlist／學習抑制影響的 KeyScan.redact。
// 2. 帶 --state-dir 時強制鎖定於 --state-dir 內，忽略指向正式 Edition.supportDir 的 CODENV_COLLAB_FILE。
// 3. EventLog.enabled == false 時嚴禁讀取磁碟既有舊事件檔；啟用時讀檔錯誤顯式回傳、不用 try? 吞錯。
// 4. 寫入 collab.json 採無損追加（不清理舊完成項目），.lock 取得採 LOCK_NB 輪詢、上限 5 秒不卡死。
// 5. 截圖預設不勾選、只截目前 codenv 視窗、不動剪貼簿、只存本機 <state-dir>/bug-reports/<id>.png。

enum BugReportSanitizer {
    static let defaultMaxLogLines = 30
    static let defaultMaxLineChars = 300
    static let defaultMaxLogChars = 2000
    static let defaultMaxDescChars = 500

    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    private static func regex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = "\(options.rawValue)::\(pattern)"
        regexCacheLock.lock()
        if let cached = regexCache[key] {
            regexCacheLock.unlock()
            return cached
        }
        regexCacheLock.unlock()
        guard let built = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        regexCacheLock.lock()
        regexCache[key] = built
        regexCacheLock.unlock()
        return built
    }

    private static func replace(
        in text: String,
        pattern: String,
        options: NSRegularExpression.Options = [],
        with template: String
    ) -> String {
        guard let re = regex(pattern, options: options) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    static let maxRawInputChars = 16_384

    private static func isBase64PEMLine(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 16 else { return false }
        for scalar in t.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A)   // a-z
                || (v >= 0x30 && v <= 0x39)   // 0-9
                || v == 0x2B || v == 0x2F || v == 0x3D // + / =
            if !ok { return false }
        }
        return true
    }

    private static func isPEMBeginLine(_ line: String) -> Bool {
        line.contains("-----BEGIN ") && (line.contains("PRIVATE KEY-----") || line.contains("CERTIFICATE-----"))
    }

    private static func isPEMEndLine(_ line: String) -> Bool {
        line.contains("-----END ") && (line.contains("PRIVATE KEY-----") || line.contains("CERTIFICATE-----"))
    }

    /// 線性時間 O(n) PEM 私鑰遮蔽：同時涵蓋完整 BEGIN..END、缺少 END 的截斷開頭、
    /// 以及 64 KB 尾讀切在 PEM 中間所留下的「無 BEGIN 但含 base64 本體＋END」尾段，且絕無 ReDoS 回溯。
    static func redactPEMBlocks(_ input: String) -> String {
        let lines = input.components(separatedBy: "\n")
        var out: [String] = []
        var inPEM = false
        for line in lines {
            if isPEMBeginLine(line) {
                if isPEMEndLine(line) {
                    if let beginRange = line.range(of: "-----BEGIN "),
                       let endRange = line.range(of: "-----", options: .backwards),
                       beginRange.lowerBound < endRange.upperBound {
                        let prefix = String(line[..<beginRange.lowerBound])
                        let suffix = String(line[endRange.upperBound...])
                        out.append(prefix + "[REDACTED]" + suffix)
                    } else {
                        out.append("[REDACTED]")
                    }
                    inPEM = false
                } else {
                    if let beginRange = line.range(of: "-----BEGIN ") {
                        out.append(String(line[..<beginRange.lowerBound]) + "[REDACTED]")
                    } else {
                        out.append("[REDACTED]")
                    }
                    inPEM = true
                }
            } else if inPEM {
                if isPEMEndLine(line) {
                    inPEM = false
                }
            } else if isPEMEndLine(line) {
                // 截斷尾段（BEGIN 在 64 KB 視窗之外）：往回清掉緊鄰的 base64 私鑰內容列
                while let last = out.last {
                    let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty || isBase64PEMLine(trimmed) {
                        out.removeLast()
                    } else {
                        break
                    }
                }
                if let endMarker = line.range(of: "-----END "),
                   let closeMarker = line.range(of: "-----", options: .backwards),
                   endMarker.lowerBound < closeMarker.upperBound {
                    let suffix = String(line[closeMarker.upperBound...])
                    out.append("[REDACTED]" + suffix)
                } else {
                    out.append("[REDACTED]")
                }
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private static func trimTrailingHorizontalSpaces(_ text: String, in range: Range<String.Index>) -> Range<String.Index> {
        var end = range.upperBound
        while end > range.lowerBound {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return range.lowerBound..<end
    }

    /// 獨立無狀態強制遮罩：涵蓋完整與截斷 PEM 私鑰、Authorization/Cookie 整行標頭、長短前綴金鑰、
    /// 鍵值對（含高熵值無前綴）、Email、他者 /Users/<other>/...（含空白路徑）與家目錄外私人路徑（整條遮蔽不留尾段）、
    /// 以及當前家目錄縮寫為 ~。
    static func redact(
        _ input: String,
        homeDir: String = NSHomeDirectory(),
        currentUser: String = NSUserName()
    ) -> String {
        guard !input.isEmpty else { return input }
        var s = redactPEMBlocks(input)

        // 1. Authorization / Proxy-Authorization / Cookie / Set-Cookie 整行遮罩（涵蓋非 Bearer 值與分號後多組 cookie）
        s = replace(
            in: s,
            pattern: #"(?im)\b(authorization|proxy-authorization|cookie|set-cookie)\s*([:=])\s*[^\r\n]+"#,
            with: "$1$2 [REDACTED]"
        )

        // 2. Bearer / Basic / Token 認證字與明確鍵值對（含無前綴高熵值金鑰、忽略任何 allowlist）
        s = replace(
            in: s,
            pattern: #"(?i)\b(Bearer|Basic|Token)\s+[A-Za-z0-9._~+/=-]{4,}\b"#,
            with: "$1 [REDACTED]"
        )
        s = replace(
            in: s,
            pattern: #"(?i)\b(api[_ -]?key|access[_ -]?token|refresh[_ -]?token|auth[_ -]?token|secret[_ -]?key|client[_ -]?secret|private[_ -]?key|session[_ -]?token|token|secret|password|passwd|pwd)\s*([:=])\s*(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,;}\]"']+)"#,
            with: "$1$2 [REDACTED]"
        )

        // 3. 已知服務商金鑰／token 前綴（含 4 字元以上短 token，不受 16/32 字門檻限制）
        s = replace(
            in: s,
            pattern: #"\b(?:sk-ant-|sk-proj-|sk-|nvapi-|gsk_|AIza|ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|xoxb-|xoxp-|xoxa-|xoxr-|glpat-|hf_|r8_)[A-Za-z0-9._-]{4,}"#,
            with: "[REDACTED]"
        )
        s = replace(
            in: s,
            pattern: #"\b(?:AKIA|ASIA)[0-9A-Z]{8,}\b"#,
            with: "[REDACTED]"
        )

        // 4. Email
        s = replace(
            in: s,
            pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#,
            with: "[email]"
        )

        // 5. 家目錄以外的私人路徑（支援路徑中空白，整條遮成 <private-path>，不保留尾段）
        for pathPat in [
            #"/Volumes/(?:(?![ \t]+[A-Za-z0-9_.-]+[=:])[^\r\n"'<>()\[\]{},;，。；（）])+"#,
            #"/(?:private/)?var/folders/(?:(?![ \t]+[A-Za-z0-9_.-]+[=:])[^\r\n"'<>()\[\]{},;，。；（）])+"#,
        ] {
            if let re = regex(pathPat) {
                let matches = re.matches(in: s, options: [], range: NSRange(s.startIndex..<s.endIndex, in: s))
                for m in matches.reversed() {
                    guard let r = Range(m.range, in: s) else { continue }
                    let trimmedRange = trimTrailingHorizontalSpaces(s, in: r)
                    if trimmedRange.lowerBound < trimmedRange.upperBound {
                        s.replaceSubrange(trimmedRange, with: "<private-path>")
                    }
                }
            }
        }

        // 6. 其他使用者的 /Users/<other>/...（支援含空白目錄／檔名，整條全遮成 <private-path>）
        let normalizedHome = homeDir.hasSuffix("/") && homeDir.count > 1 ? String(homeDir.dropLast()) : homeDir
        let homeUserFromPath: String = {
            let comps = normalizedHome.split(separator: "/")
            if comps.count >= 2 && comps[0].lowercased() == "users" {
                return String(comps[1])
            }
            return currentUser
        }()
        let selfUsers = Set([currentUser.lowercased(), homeUserFromPath.lowercased()].filter { !$0.isEmpty })

        if let usersRe = regex(#"/(?:private/)?Users/([^/\s"'<>()\[\]{}]+)(?:/(?:(?![ \t]+[A-Za-z0-9_.-]+[=:])[^\r\n"'<>()\[\]{},;，。；（）])*)?"#) {
            let matches = usersRe.matches(in: s, options: [], range: NSRange(s.startIndex..<s.endIndex, in: s))
            for m in matches.reversed() {
                guard let fullRange = Range(m.range, in: s) else { continue }
                let trimmedRange = trimTrailingHorizontalSpaces(s, in: fullRange)
                guard trimmedRange.lowerBound < trimmedRange.upperBound else { continue }
                let rawPath = String(s[trimmedRange])
                // 先純詞法正規化（折疊 . 與 ..）再判定是否仍在自己家目錄，避免 /Users/bob/../alice/... 繞過遮罩
                var stack: [Substring] = []
                for part in rawPath.split(separator: "/", omittingEmptySubsequences: true) {
                    if part == "." { continue }
                    if part == ".." {
                        if !stack.isEmpty { stack.removeLast() }
                    } else {
                        stack.append(part)
                    }
                }
                let staysInSelfHome: Bool = {
                    if stack.count >= 2 && stack[0].lowercased() == "users" && selfUsers.contains(stack[1].lowercased()) {
                        return true
                    }
                    if stack.count >= 3 && stack[0].lowercased() == "private" && stack[1].lowercased() == "users" && selfUsers.contains(stack[2].lowercased()) {
                        return true
                    }
                    return false
                }()
                if !staysInSelfHome {
                    s.replaceSubrange(trimmedRange, with: "<private-path>")
                }
            }
        }

        // 7. 當前使用者家目錄前綴換成 ~
        if !normalizedHome.isEmpty && normalizedHome != "/" {
            s = s.replacingOccurrences(of: normalizedHome, with: "~")
            if normalizedHome.hasPrefix("/Users/") {
                s = s.replacingOccurrences(of: "/private" + normalizedHome, with: "~")
            }
        }
        return s
    }

    static func sanitizeField(
        _ raw: String,
        maxChars: Int = defaultMaxDescChars,
        homeDir: String = NSHomeDirectory(),
        currentUser: String = NSUserName()
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // 遮罩前先限制原始輸入長度上限，避免超長輸入耗用過多 CPU
        let bounded = trimmed.count > maxRawInputChars ? String(trimmed.prefix(maxRawInputChars)) : trimmed
        let clean = redact(bounded, homeDir: homeDir, currentUser: currentUser)
        if clean.count <= maxChars { return clean }
        return String(clean.prefix(maxChars)) + "…"
    }

    static func sanitizeLogLines(
        _ raw: String,
        maxLines: Int = defaultMaxLogLines,
        maxLineChars: Int = defaultMaxLineChars,
        maxTotalChars: Int = defaultMaxLogChars,
        homeDir: String = NSHomeDirectory(),
        currentUser: String = NSUserName()
    ) -> String {
        // 先對整段尾讀執行多行／截斷 PEM 與敏感資料遮罩，再切行與裁長度，確保跨行私鑰絕不漏網
        let fullRedacted = redact(raw, homeDir: homeDir, currentUser: currentUser)
        let rawLines = fullRedacted
            .split(whereSeparator: \.isNewline)
            .suffix(maxLines)
            .map { String($0.prefix(maxLineChars)) }
        var joined = rawLines.joined(separator: "\n")
        if joined.count > maxTotalChars {
            joined = String(joined.suffix(maxTotalChars))
        }
        return joined
    }
}

// MARK: - EventLog 收集器（尊重停用設定、顯式報錯不靜默吞錯）

enum BugReportLogCollector {
    enum Outcome: Equatable {
        case disabled
        case empty
        case ok(String)
        case failed(String)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func collectRecent(
        dir: URL = EventLog.dir,
        enabled: Bool = EventLog.enabled,
        maxLines: Int = BugReportSanitizer.defaultMaxLogLines,
        maxReadBytesPerFile: Int = 65536,
        now: Date = Date(),
        homeDir: String = NSHomeDirectory(),
        currentUser: String = NSUserName()
    ) -> Outcome {
        guard enabled else { return .disabled }
        // 拒絕事件目錄為符號連結，防止透過 symlink 讀取或越界至正式事件目錄
        var dirStat = stat()
        if lstat(dir.path, &dirStat) == 0 {
            if (dirStat.st_mode & S_IFMT) == S_IFLNK {
                return .failed("事件紀錄資料夾為符號連結，已拒絕讀取")
            }
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir) else { return .empty }
        guard isDir.boolValue else { return .failed("事件紀錄路徑不是資料夾") }

        let allEntries: [URL]
        do {
            allEntries = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        } catch {
            return .failed("無法讀取事件紀錄資料夾：\(error.localizedDescription)")
        }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        let startOfToday = cal.startOfDay(for: now)
        let keepCutoff = cal.date(byAdding: .day, value: -2, to: startOfToday) ?? startOfToday

        let files = allEntries
            .filter { url in
                guard url.lastPathComponent.hasPrefix("events-") && url.pathExtension == "log" else { return false }
                let stem = String(url.deletingPathExtension().lastPathComponent.dropFirst("events-".count))
                if let fileDate = dayFormatter.date(from: stem) {
                    return cal.startOfDay(for: fileDate) >= keepCutoff
                }
                if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
                    return cal.startOfDay(for: mtime) >= keepCutoff
                }
                return false
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !files.isEmpty else { return .empty }

        var allLines: [String] = []
        for fileURL in files {
            switch readTailSafely(fileURL, maxBytes: maxReadBytesPerFile) {
            case .success(let text):
                let lines = text.split(whereSeparator: \.isNewline).map(String.init)
                allLines.append(contentsOf: lines)
            case .failure(let err):
                return .failed("無法讀取事件紀錄檔 \(fileURL.lastPathComponent)：\(err.message)")
            }
        }
        guard !allLines.isEmpty else { return .empty }
        let sanitized = BugReportSanitizer.sanitizeLogLines(
            allLines.suffix(maxLines).joined(separator: "\n"),
            maxLines: maxLines,
            homeDir: homeDir,
            currentUser: currentUser
        )
        return sanitized.isEmpty ? .empty : .ok(sanitized)
    }

    struct ReadError: Error {
        let message: String
    }

    /// 以 O_RDONLY | O_NONBLOCK | O_NOFOLLOW + fstat(S_ISREG) 安全讀取檔案尾端，遇權限或型別錯誤顯式回錯。
    static func readTailSafely(_ url: URL, maxBytes: Int = 65536) -> Result<String, ReadError> {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        if fd < 0 {
            return .failure(ReadError(message: String(cString: strerror(errno))))
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            return .failure(ReadError(message: String(cString: strerror(errno))))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(ReadError(message: "非一般檔案"))
        }
        let fileSize = Int64(st.st_size)
        if fileSize <= 0 { return .success("") }
        let offset = max(Int64(0), fileSize - Int64(maxBytes))
        if offset > 0 {
            guard Darwin.lseek(fd, off_t(offset), SEEK_SET) >= 0 else {
                return .failure(ReadError(message: String(cString: strerror(errno))))
            }
        }
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while data.count < maxBytes {
            let want = min(buf.count, maxBytes - data.count)
            let n = Darwin.read(fd, &buf, want)
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(ReadError(message: String(cString: strerror(errno))))
            }
            if n == 0 { break }
            data.append(buf, count: n)
        }
        var text = String(decoding: data, as: UTF8.self)
        // 若尾讀從檔案中間起算（offset > 0），第一行可能落在 Authorization:/token 等敏感值中間，
        // 一律捨棄不完整的首行（若整段 64 KB 皆無換行則不保留無頭殘段），避免遮罩漏網。
        if offset > 0 {
            if let nl = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: nl)...])
            } else {
                text = ""
            }
        }
        return .success(text)
    }
}

// MARK: - 隔離路徑守門與無損原子寫入（5 秒鎖上限）

enum BugReportError: Error, Equatable {
    case emptyDescription
    case lockTimeout
    case lockFailed(String)
    case corruptCollabFile(String)
    case writeFailed(String)

    var message: String {
        switch self {
        case .emptyDescription:
            return L("請至少寫一句現象描述")
        case .lockTimeout:
            return L("看板檔正被其他程序佔用（超過 5 秒未釋放鎖），這次回報未寫入，請稍後再試")
        case .lockFailed(let detail):
            return L("無法鎖定看板檔：\(detail)")
        case .corruptCollabFile(let detail):
            return L("看板檔（collab.json）讀不了或格式壞了（\(detail)），這次回報未寫入（原檔沒動）")
        case .writeFailed(let detail):
            return L("看板檔寫入失敗：\(detail)")
        }
    }
}

struct BugReportReceipt: Equatable {
    let id: String
    let collabFile: URL
    let screenshotFile: URL?
    let text: String
}

enum BugReportStore {
    static let defaultLockTimeout: TimeInterval = 5.0

    /// 判斷目標路徑是否落在指定根目錄之內（經 canonicalDirectoryPath 展開 symlink 與大小寫正規化）。
    static func isInsideDirectory(_ candidate: URL, root: URL) -> Bool {
        let candPath = UsageSnapshotWriter.canonicalDirectoryPath(candidate)
        let rootPath = UsageSnapshotWriter.canonicalDirectoryPath(root)
        let candNorm = candPath.precomposedStringWithCanonicalMapping.lowercased()
        let rootNorm = rootPath.precomposedStringWithCanonicalMapping.lowercased()
        if candNorm == rootNorm { return true }
        return candNorm.hasPrefix(rootNorm == "/" ? "/" : rootNorm + "/")
    }

    static func isSymlinkPath(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func stateDirFromArguments(_ arguments: [String] = CommandLine.arguments) -> URL? {
        guard let idx = arguments.firstIndex(of: "--state-dir"), idx + 1 < arguments.count else { return nil }
        let rawState = arguments[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawState.isEmpty && !rawState.hasPrefix("-") else { return nil }
        return URL(fileURLWithPath: (rawState as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// 驗證 --state-dir 是否安全隔離：不可本身是符號連結指向正式支援目錄、亦不可解析落入正式支援目錄。
    static func validateIsolatedTarget(
        _ targetFile: URL,
        arguments: [String] = CommandLine.arguments,
        formalSupportDir: URL = Edition.supportDir
    ) -> Result<Void, BugReportError> {
        guard let stateURL = stateDirFromArguments(arguments) else {
            return .success(())
        }
        if isSymlinkPath(stateURL) || UsageSnapshotWriter.isInsideFormalSupportDir(stateURL.appendingPathComponent("collab.json"), formalSupportDir: formalSupportDir) {
            return .failure(.writeFailed("測試 --state-dir 為符號連結或指向正式支援目錄，已拒絕寫入"))
        }
        if UsageSnapshotWriter.isInsideFormalSupportDir(targetFile, formalSupportDir: formalSupportDir) {
            return .failure(.writeFailed("目標路徑落入正式支援目錄，已拒絕寫入"))
        }
        if !isInsideDirectory(targetFile, root: stateURL) {
            return .failure(.writeFailed("目標路徑越出 --state-dir，已拒絕寫入"))
        }
        return .success(())
    }

    /// 嚴格隔離路徑解析：
    /// 帶 `--state-dir <tmp>` 時強制優先鎖定 `<tmp>/collab.json`，僅允許落在 `<tmp>` 內且不落在正式 `Edition.supportDir` 的 `CODENV_COLLAB_FILE`；
    /// 任何指向正式目錄的繼承環境變數一律忽略；若 `--state-dir` 本身為指向正式目錄的 symlink，寫入端會額外以 validateIsolatedTarget 拒絕。
    static func resolvedCollabFile(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        formalSupportDir: URL = Edition.supportDir
    ) -> URL {
        if let stateURL = stateDirFromArguments(arguments) {
            if let envCollab = environment["CODENV_COLLAB_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envCollab.isEmpty {
                let candidate = URL(fileURLWithPath: (envCollab as NSString).expandingTildeInPath)
                if isInsideDirectory(candidate, root: stateURL),
                   !UsageSnapshotWriter.isInsideFormalSupportDir(candidate, formalSupportDir: formalSupportDir) {
                    return candidate
                }
            }
            return stateURL.appendingPathComponent("collab.json")
        }
        if let envCollab = environment["CODENV_COLLAB_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envCollab.isEmpty {
            return URL(fileURLWithPath: (envCollab as NSString).expandingTildeInPath)
        }
        return formalSupportDir.appendingPathComponent("collab.json")
    }

    static func resolvedScreenshotDir(collabFile: URL) -> URL {
        collabFile.deletingLastPathComponent().appendingPathComponent("bug-reports", isDirectory: true)
    }

    private static func acquireLockWithTimeout(_ lockPath: String, timeout: TimeInterval) -> Result<Int32, BugReportError> {
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, 0o600)
        if fd < 0 {
            return .failure(.lockFailed(String(cString: strerror(errno))))
        }
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return .success(fd)
            }
            let err = errno
            if err != EWOULDBLOCK && err != EINTR {
                Darwin.close(fd)
                return .failure(.lockFailed(String(cString: strerror(err))))
            }
            if Date() >= deadline {
                Darwin.close(fd)
                return .failure(.lockTimeout)
            }
            usleep(50_000)
        }
    }

    /// 無損追加一則 bug 回報進 collab.json（不清理 7 天前舊完成項、5 秒鎖上限、損壞檔原封不動）。
    static func appendReport(
        description rawDescription: String,
        chatTitle rawChatTitle: String?,
        conversationID: UUID?,
        by rawBy: String? = nil,
        logOutcome: BugReportLogCollector.Outcome,
        screenshotPNG: Data? = nil,
        collabFile explicitCollabFile: URL? = nil,
        screenshotDir explicitScreenshotDir: URL? = nil,
        lockTimeout: TimeInterval = defaultLockTimeout,
        appVersion: String = Edition.version,
        systemLine: String = Feedback.systemLine,
        now: Date = Date(),
        homeDir: String = NSHomeDirectory(),
        currentUser: String = NSUserName()
    ) -> Result<BugReportReceipt, BugReportError> {
        let cleanDesc = BugReportSanitizer.sanitizeField(
            rawDescription,
            maxChars: BugReportSanitizer.defaultMaxDescChars,
            homeDir: homeDir,
            currentUser: currentUser
        )
        guard !cleanDesc.isEmpty else { return .failure(.emptyDescription) }

        let cleanChat = rawChatTitle.map {
            BugReportSanitizer.sanitizeField($0, maxChars: 120, homeDir: homeDir, currentUser: currentUser)
        }?.nilIfEmpty
        let cleanBy = rawBy.map {
            BugReportSanitizer.sanitizeField($0, maxChars: 80, homeDir: homeDir, currentUser: currentUser)
        }?.nilIfEmpty

        let targetFile = explicitCollabFile ?? resolvedCollabFile()
        if case .failure(let isoErr) = validateIsolatedTarget(targetFile) {
            return .failure(isoErr)
        }
        let shotDir = explicitScreenshotDir ?? resolvedScreenshotDir(collabFile: targetFile)
        if case .failure(let isoErr) = validateIsolatedTarget(shotDir.appendingPathComponent("probe.png")) {
            return .failure(isoErr)
        }
        let parentDir = targetFile.deletingLastPathComponent()

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return .failure(.writeFailed("無法建立看板目錄：\(error.localizedDescription)"))
        }

        let lockPath = targetFile.path + ".lock"
        let lockFD: Int32
        switch acquireLockWithTimeout(lockPath, timeout: lockTimeout) {
        case .success(let fd): lockFD = fd
        case .failure(let err): return .failure(err)
        }
        defer {
            flock(lockFD, LOCK_UN)
            Darwin.close(lockFD)
        }

        var rootObj: [String: Any] = [:]
        var previousElementCount: Int?
        if isSymlinkPath(targetFile) {
            return .failure(.writeFailed("collab.json 為符號連結，已拒絕讀取與寫入"))
        }
        if fm.fileExists(atPath: targetFile.path) {
            let readFD = Darwin.open(targetFile.path, O_RDONLY | O_NOFOLLOW)
            if readFD < 0 {
                return .failure(.corruptCollabFile("無法安全開檔（拒絕符號連結）：\(String(cString: strerror(errno)))"))
            }
            defer { Darwin.close(readFD) }
            var st = stat()
            guard Darwin.fstat(readFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                return .failure(.corruptCollabFile("collab.json 非一般檔案，拒絕讀取"))
            }
            var rawData = Data()
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return .failure(.corruptCollabFile("無法讀檔：\(String(cString: strerror(errno)))"))
                }
                if n == 0 { break }
                rawData.append(buf, count: n)
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
                return .failure(.corruptCollabFile("JSON 格式無效或非物件"))
            }
            rootObj = parsed
            previousElementCount = CollabBoardModel.elementCount(parsed)
        }

        guard var items = CollabBoardModel.rawArray(rootObj["items"]) else {
            return .failure(.corruptCollabFile("items 欄位不是陣列"))
        }

        let itemID = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(6))
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let nowISO = iso.string(from: now)

        var savedShotURL: URL?
        var shotRelName: String?
        if let png = screenshotPNG, !png.isEmpty {
            do {
                try fm.createDirectory(at: shotDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let file = shotDir.appendingPathComponent("\(itemID).png")
                let tmpShot = shotDir.appendingPathComponent(".shot.\(getpid()).\(itemID).tmp")
                guard fm.createFile(atPath: tmpShot.path, contents: png, attributes: [.posixPermissions: 0o600]) else {
                    return .failure(.writeFailed("無法建立截圖暫存檔"))
                }
                Store.fsyncFile(tmpShot.path)
                guard Darwin.rename(tmpShot.path, file.path) == 0 else {
                    try? fm.removeItem(at: tmpShot)
                    return .failure(.writeFailed("無法儲存截圖檔：\(String(cString: strerror(errno)))"))
                }
                savedShotURL = file
                shotRelName = "bug-reports/\(itemID).png"
            } catch {
                return .failure(.writeFailed("無法建立截圖目錄：\(error.localizedDescription)"))
            }
        }

        let shortConv = conversationID.map { String($0.uuidString.prefix(8)).lowercased() }
        let chatLine: String
        if let cleanChat, let shortConv {
            chatLine = "\(cleanChat)（\(shortConv)）"
        } else if let cleanChat {
            chatLine = cleanChat
        } else {
            chatLine = "未聚焦聊天室"
        }

        let logSection: String
        switch logOutcome {
        case .disabled:
            logSection = "（事件紀錄已停用，未附加）"
        case .empty:
            logSection = "（無可用事件紀錄）"
        case .ok(let text):
            logSection = text
        case .failed(let reason):
            let cleanReason = BugReportSanitizer.sanitizeField(reason, maxChars: 200, homeDir: homeDir, currentUser: currentUser)
            logSection = "（無法讀取事件紀錄：\(cleanReason)）"
        }

        var lines: [String] = [
            "[bug][修bug區] \(cleanDesc)",
            "來源聊天室：\(chatLine)",
            "接手：總指揮（分派修bug區）",
            "環境：codenv \(appVersion) / \(systemLine)",
        ]
        if let shotRelName {
            lines.append("附圖：\(shotRelName)")
        }
        lines.append("--- 最近事件紀錄 ---")
        lines.append(logSection)
        let fullText = lines.joined(separator: "\n")

        var newItem: [String: Any] = [
            "id": itemID,
            "col": "deliver",
            "text": fullText,
            "at": nowISO,
            "assignee": "總指揮",
        ]
        if let cleanBy { newItem["by"] = cleanBy }
        if let cleanChat { newItem["sourceChat"] = cleanChat }
        if let conversationID { newItem["sourceConvID"] = conversationID.uuidString.lowercased() }
        if let shotRelName { newItem["screenshot"] = shotRelName }

        // 無損追加：完整保留既有 items（含 doneAt > 7 天舊項）與其餘所有頂層欄位
        items.append(newItem)
        rootObj["items"] = items

        guard let outData = try? JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys]) else {
            if let savedShotURL { try? fm.removeItem(at: savedShotURL) }
            return .failure(.writeFailed("JSON 序列化失敗"))
        }

        // 比照 CollabBoardModel.edit 的 .bak 輪替保護
        let bakPath = targetFile.path + ".bak"
        let bakCount = (try? Data(contentsOf: URL(fileURLWithPath: bakPath)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .map(CollabBoardModel.elementCount)
        let shouldRotateBackup = previousElementCount.map { oldCount in bakCount.map { oldCount >= $0 } ?? true } ?? false
        if fm.fileExists(atPath: targetFile.path), shouldRotateBackup {
            let btmp = targetFile.path + ".bak.\(getpid()).tmp"
            try? fm.removeItem(atPath: btmp)
            if (try? fm.copyItem(atPath: targetFile.path, toPath: btmp)) != nil {
                _ = Darwin.rename(btmp, bakPath)
            }
        }

        let tmpFile = parentDir.appendingPathComponent(".collab.\(getpid()).\(itemID).tmp")
        guard fm.createFile(atPath: tmpFile.path, contents: outData, attributes: [.posixPermissions: 0o600]) else {
            if let savedShotURL { try? fm.removeItem(at: savedShotURL) }
            return .failure(.writeFailed("無法建立暫存寫入檔"))
        }
        Store.fsyncFile(tmpFile.path)
        guard Darwin.rename(tmpFile.path, targetFile.path) == 0 else {
            let errStr = String(cString: strerror(errno))
            try? fm.removeItem(at: tmpFile)
            if let savedShotURL { try? fm.removeItem(at: savedShotURL) }
            return .failure(.writeFailed("原子寫入失敗：\(errStr)"))
        }

        return .success(BugReportReceipt(id: itemID, collabFile: targetFile, screenshotFile: savedShotURL, text: fullText))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - GUI 入口與視窗截圖（私人版）

enum BugReport {
    /// 僅私人版啟用（公版維持既有 Feedback.swift 不動）
    static var available: Bool { !Edition.isPublic }

    /// 只擷取目前 codenv 視窗內容為 PNG，絕不截全螢幕、絕不觸碰剪貼簿。
    static func captureWindowPNG(_ window: NSWindow?) -> Data? {
        guard let view = window?.contentView, view.bounds.width > 1, view.bounds.height > 1 else { return nil }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// 建立回報對話框的 accessoryView（多行文字欄＋預設不勾選的截圖核取方塊），供 GUI 與 AlertFieldFocus 單元測試共用。
    static func makeReportAccessory(canCaptureWindow: Bool) -> (container: NSView, textView: NSTextView, shotCheck: NSButton) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 132))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 30, width: 420, height: 100))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 404, height: 100))
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        scroll.documentView = textView
        container.addSubview(scroll)

        // 待決 2 = A：預設不勾選截圖
        let shotCheck = NSButton(
            checkboxWithTitle: L("附帶目前 codenv 視窗截圖（可能含私人聊天內容，僅存本機不外傳）"),
            target: nil,
            action: nil
        )
        shotCheck.frame = NSRect(x: 0, y: 2, width: 420, height: 22)
        shotCheck.state = .off
        shotCheck.isEnabled = canCaptureWindow
        container.addSubview(shotCheck)
        return (container, textView, shotCheck)
    }

    static func present(store: Store, window: NSWindow?) {
        guard available else { return }
        let focusedConv = store.selected.flatMap { store.conversation($0) }
        let chatLabel = focusedConv.map {
            let clean = BugReportSanitizer.sanitizeField($0.title, maxChars: 80)
            return "\(clean)（\(String($0.id.uuidString.prefix(8)).lowercased())）"
        } ?? L("未聚焦聊天室")
        let logOutcome = BugReportLogCollector.collectRecent()

        let alert = NSAlert()
        alert.messageText = L("回報 codenv 問題進看板")
        let logSummary: String
        switch logOutcome {
        case .disabled: logSummary = L("事件紀錄已停用（不會附加舊紀錄）")
        case .empty: logSummary = L("目前無事件紀錄")
        case .ok(let s): logSummary = L("將自動附上最近 \(s.split(whereSeparator: \.isNewline).count) 行已遮罩事件紀錄")
        case .failed(let why): logSummary = L("警告：無法讀取事件紀錄（\(why)）")
        }
        alert.informativeText = L("來源聊天室：\(chatLabel)\n版本：codenv \(Edition.version)（\(Feedback.systemLine)）\n\(logSummary)\n\n送出前會自動遮罩金鑰、token、email 與家目錄外私人路徑，並標註 [bug][修bug區] 交由總指揮接手。")
        alert.addButton(withTitle: L("送進看板"))
        alert.addButton(withTitle: L("取消"))

        let (container, textView, shotCheck) = makeReportAccessory(canCaptureWindow: window?.contentView != nil)
        alert.accessoryView = container
        alert.window.initialFirstResponder = textView
        let resp = AlertFieldFocus.runModal(alert, field: textView)
        guard resp == .alertFirstButtonReturn else { return }

        let desc = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !desc.isEmpty else {
            let warn = NSAlert()
            warn.messageText = L("沒有寫現象描述")
            warn.informativeText = L("請至少寫一句遇到的問題，再送進看板。")
            warn.runModal()
            return
        }

        var pngData: Data?
        if shotCheck.state == .on {
            pngData = captureWindowPNG(window)
            if pngData == nil {
                let failShot = NSAlert()
                failShot.messageText = L("視窗截圖失敗")
                failShot.informativeText = L("無法擷取目前視窗畫面；要改為不附截圖繼續送出，還是取消？")
                failShot.addButton(withTitle: L("改不附截圖送出"))
                failShot.addButton(withTitle: L("取消"))
                if failShot.runModal() != .alertFirstButtonReturn { return }
                EventLog.log("回報", "視窗截圖失敗，使用者選擇改為不附截圖送出")
            }
        }

        let targetChatTitle = focusedConv?.title
        let targetConvID = focusedConv?.id
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BugReportStore.appendReport(
                description: desc,
                chatTitle: targetChatTitle,
                conversationID: targetConvID,
                by: "使用者",
                logOutcome: logOutcome,
                screenshotPNG: pngData
            )
            DispatchQueue.main.async {
                switch result {
                case .success(let receipt):
                    CollabBoardModel.shared.refresh()
                    Toast.show(L("已回報進看板（#\(receipt.id)）"), over: window)
                    EventLog.log("回報", "已新增看板 bug 回報 #\(receipt.id)")
                case .failure(let err):
                    EventLog.log("回報", "看板 bug 回報寫入失敗：\(err.message)")
                    let errAlert = NSAlert()
                    errAlert.messageText = L("沒能送進看板")
                    errAlert.informativeText = err.message
                    errAlert.runModal()
                }
            }
        }
    }

    static func isAvailable(isPublicEdition: Bool) -> Bool { !isPublicEdition }

    // MARK: - 隔離原生測試探針（僅 --state-dir 有效；輸出路徑鎖在 stateDir 內，不碰正式資料與剪貼簿）

    static func runProbe(in stateDir: URL, output outputPath: String, formalSupportDir: URL = Edition.supportDir) -> Bool {
        let fm = FileManager.default
        // 紅線：拒絕 symlink stateDir、拒絕落入正式支援目錄、拒絕把輸出 JSON 寫到 stateDir 之外
        if BugReportStore.isSymlinkPath(stateDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(stateDir.appendingPathComponent("collab.json"), formalSupportDir: Edition.supportDir) {
            FileHandle.standardError.write(Data("codenv：--bug-report-probe 拒絕指向正式支援目錄或符號連結的 --state-dir\n".utf8))
            return false
        }
        let outURL = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath)
        if BugReportStore.isSymlinkPath(outURL)
            || !BugReportStore.isInsideDirectory(outURL, root: stateDir)
            || UsageSnapshotWriter.isInsideFormalSupportDir(outURL, formalSupportDir: Edition.supportDir) {
            FileHandle.standardError.write(Data("codenv：--bug-report-probe 輸出路徑必須位於 --state-dir 內且不得為符號連結\n".utf8))
            return false
        }

        var report: [String: Any] = ["ok": false]
        func writeOut(_ obj: [String: Any]) {
            if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                try? d.write(to: outURL, options: .atomic)
            }
        }

        do {
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)

            // 1. 驗證 --state-dir 隔離（使用傳入的模擬 formalSupportDir，全程絕不指到使用者真實正式看板）
            let resolved = BugReportStore.resolvedCollabFile(formalSupportDir: formalSupportDir)
            let insideState = BugReportStore.isInsideDirectory(resolved, root: stateDir)
            let insideFormal = UsageSnapshotWriter.isInsideFormalSupportDir(resolved, formalSupportDir: formalSupportDir)
                || UsageSnapshotWriter.isInsideFormalSupportDir(resolved, formalSupportDir: Edition.supportDir)
            report["resolvedCollabFile"] = resolved.path
            report["insideStateDir"] = insideState
            report["insideFormalSupportDir"] = insideFormal
            guard insideState && !insideFormal else {
                writeOut(report)
                return false
            }

            // 驗證 --state-dir 若是指向模擬正式目錄的 symlink，validateIsolatedTarget 必拒絕
            let symState = stateDir.appendingPathComponent("sym-to-formal")
            try? fm.removeItem(at: symState)
            try fm.createSymbolicLink(at: symState, withDestinationURL: formalSupportDir)
            defer { try? fm.removeItem(at: symState) }
            let symRejected: Bool = {
                if case .failure = BugReportStore.validateIsolatedTarget(
                    symState.appendingPathComponent("collab.json"),
                    arguments: ["codenv", "--state-dir", symState.path],
                    formalSupportDir: formalSupportDir
                ) { return true }
                return false
            }()
            report["symlinkStateDirRejected"] = symRejected

            // 2. 預置舊事件檔並驗證 EventLog.enabled == false 不洩漏舊檔；先確認 evDir 非 symlink
            let evDir = stateDir.appendingPathComponent("events", isDirectory: true)
            guard !BugReportStore.isSymlinkPath(evDir) else {
                writeOut(["ok": false, "error": "events 目錄不可為符號連結"])
                return false
            }
            try fm.createDirectory(at: evDir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.calendar = Calendar(identifier: .gregorian)
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd"
            let todayFile = evDir.appendingPathComponent("events-\(df.string(from: Date())).log")
            let rawEventContent = "2026-11-27 10:00:00 [錯誤] Authorization: RawTokenSecret99 Cookie: sid=abc; csrftoken=xyz999 token=secret_from_log_123 sk-short9988 alice@example.com /Users/otherperson/Medical Records/chart.pdf /Volumes/Secret Drive/tax.xlsx\n"
            try rawEventContent.write(to: todayFile, atomically: true, encoding: .utf8)

            // 同時驗證 symlink 事件目錄必被拒讀
            let symEvDir = stateDir.appendingPathComponent("events-symlink")
            try? fm.removeItem(at: symEvDir)
            try fm.createSymbolicLink(at: symEvDir, withDestinationURL: evDir)
            defer { try? fm.removeItem(at: symEvDir) }
            let symEvOutcome = BugReportLogCollector.collectRecent(dir: symEvDir, enabled: true)
            let symEvRejected: Bool = {
                if case .failed = symEvOutcome { return true }
                return false
            }()
            report["symlinkEventDirRejected"] = symEvRejected

            let disabledOutcome = BugReportLogCollector.collectRecent(dir: evDir, enabled: false)
            report["disabledOutcomeIsDisabled"] = (disabledOutcome == .disabled)

            // 3. 啟用時正常收集並驗證遮罩後寫入 collab.json（含 10 天前舊 doneAt 保留）
            let oldDone: [String: Any] = [
                "items": [[
                    "id": "old999",
                    "col": "done",
                    "text": "十天前已完成的舊項目",
                    "doneAt": "2026-11-10T01:00:00Z",
                ]]
            ]
            let seedData = try JSONSerialization.data(withJSONObject: oldDone, options: [.prettyPrinted])
            try seedData.write(to: resolved, options: .atomic)

            let okOutcome = BugReportLogCollector.collectRecent(dir: evDir, enabled: true)
            let pasteWriteBefore = AppPasteboard.generalWriteCount
            let pasteChangeBefore = AppPasteboard.readForPaste().changeCount

            // 建立一個螢幕外 NSWindow 測試視窗截圖（不顯示、不搶焦點、不動剪貼簿）
            let offscreenWin = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 240, height: 120),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let sampleView = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
            sampleView.wantsLayer = true
            sampleView.layer?.backgroundColor = NSColor.systemBlue.cgColor
            offscreenWin.contentView = sampleView
            let shotPNG = captureWindowPNG(offscreenWin)
            let pasteWriteAfter = AppPasteboard.generalWriteCount
            let pasteChangeAfter = AppPasteboard.readForPaste().changeCount
            let pasteboardUnchanged = (pasteWriteBefore == pasteWriteAfter) && (pasteChangeBefore == pasteChangeAfter)

            // (a) 預設不附圖寫入
            let rNoShot = BugReportStore.appendReport(
                description: "編輯器打字異常 API key: SuperSecretEntropyValue1234567890ABCDEF",
                chatTitle: "施工室 bob@example.com",
                conversationID: UUID(uuidString: "11111111-2222-3333-4444-555555555555"),
                by: "tester@example.com",
                logOutcome: okOutcome,
                screenshotPNG: nil,
                collabFile: resolved
            )
            // (b) 顯式附圖寫入
            let rWithShot = BugReportStore.appendReport(
                description: "附圖測試回報",
                chatTitle: "主控室",
                conversationID: UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"),
                by: "使用者",
                logOutcome: disabledOutcome,
                screenshotPNG: shotPNG,
                collabFile: resolved
            )

            // 4. 不可讀事件檔（chmod 000）→ 必顯式回 .failed 而非 .empty
            let unreadableDir = stateDir.appendingPathComponent("events-unreadable", isDirectory: true)
            try fm.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
            let lockedLog = unreadableDir.appendingPathComponent("events-\(df.string(from: Date())).log")
            try "2026-11-27 10:00:00 [測試] unreadable\n".write(to: lockedLog, atomically: true, encoding: .utf8)
            chmod(lockedLog.path, 0o000)
            defer { chmod(lockedLog.path, 0o600) }
            let unreadableOutcome = BugReportLogCollector.collectRecent(dir: unreadableDir, enabled: true)
            let isUnreadableFailed: Bool = {
                if case .failed = unreadableOutcome { return true }
                return false
            }()

            // 5. 損壞 collab.json → 拒絕寫入且原位元組不動
            let badCollab = stateDir.appendingPathComponent("bad-collab.json")
            let badBytes = Data("{broken json".utf8)
            try badBytes.write(to: badCollab)
            let rBad = BugReportStore.appendReport(
                description: "寫壞檔測試",
                chatTitle: nil,
                conversationID: nil,
                logOutcome: .empty,
                collabFile: badCollab
            )
            let badBytesAfter = try Data(contentsOf: badCollab)

            // 6. 鎖逾時測試：預先持鎖，設 0.25s 逾時 → 快速回 .lockTimeout 不卡死
            let busyCollab = stateDir.appendingPathComponent("busy-collab.json")
            try "{}".write(to: busyCollab, atomically: true, encoding: .utf8)
            let busyLockFD = Darwin.open(busyCollab.path + ".lock", O_CREAT | O_RDWR, 0o600)
            guard busyLockFD >= 0, flock(busyLockFD, LOCK_EX | LOCK_NB) == 0 else {
                writeOut(["ok": false, "error": "無法建立測試鎖"])
                return false
            }
            let tLock = Date()
            let rLock = BugReportStore.appendReport(
                description: "持鎖逾時測試",
                chatTitle: nil,
                conversationID: nil,
                logOutcome: .empty,
                collabFile: busyCollab,
                lockTimeout: 0.25
            )
            let lockElapsed = Date().timeIntervalSince(tLock)
            flock(busyLockFD, LOCK_UN)
            Darwin.close(busyLockFD)

            var noShotID = ""
            var withShotID = ""
            var shotFileExists = false
            var shotFileInsideState = false
            if case .success(let rec) = rNoShot { noShotID = rec.id }
            if case .success(let rec) = rWithShot {
                withShotID = rec.id
                if let sf = rec.screenshotFile {
                    shotFileExists = fm.fileExists(atPath: sf.path)
                    shotFileInsideState = BugReportStore.isInsideDirectory(sf, root: stateDir)
                }
            }

            report["noShotID"] = noShotID
            report["withShotID"] = withShotID
            report["shotCaptured"] = (shotPNG != nil && !(shotPNG?.isEmpty ?? true))
            report["shotFileExists"] = shotFileExists
            report["shotFileInsideState"] = shotFileInsideState
            report["pasteboardUnchanged"] = pasteboardUnchanged
            report["unreadableFailedExplicitly"] = isUnreadableFailed
            report["badCollabRejected"] = { if case .failure(.corruptCollabFile) = rBad { return true }; return false }()
            report["badCollabBytesUnchanged"] = (badBytes == badBytesAfter)
            report["lockTimeoutTriggered"] = { if case .failure(.lockTimeout) = rLock { return true }; return false }()
            report["lockElapsedSec"] = lockElapsed
            report["bugReportDisabledInPublicEdition"] = !BugReport.isAvailable(isPublicEdition: true)
            report["bugReportEnabledInPrivateEdition"] = BugReport.isAvailable(isPublicEdition: false)
            report["bugReportAvailable"] = BugReport.available
            report["ok"] = insideState
                && !insideFormal
                && symRejected
                && symEvRejected
                && (disabledOutcome == .disabled)
                && !noShotID.isEmpty
                && !withShotID.isEmpty
                && shotFileExists
                && shotFileInsideState
                && pasteboardUnchanged
                && isUnreadableFailed
                && (badBytes == badBytesAfter)
                && (report["lockTimeoutTriggered"] as? Bool == true)
                && lockElapsed < 2.0

            writeOut(report)
            return report["ok"] as? Bool == true
        } catch {
            report["error"] = error.localizedDescription
            writeOut(report)
            return false
        }
    }
}
