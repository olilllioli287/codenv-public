import Foundation

enum AgentActivityKind: String, CaseIterable {
    case claude
    case agy
    case codexExec

    var label: String {
        switch self {
        case .claude: "Claude"
        case .agy: "agy"
        case .codexExec: "Codex exec"
        }
    }
}

struct AgentProcessRecord: Equatable {
    let pid: Int32
    let ppid: Int32
    let elapsedSeconds: Int?
    let comm: String
    let arguments: String
}

struct AgentActivityJob: Identifiable, Equatable {
    let pid: Int32
    let kind: AgentActivityKind
    let owner: String
    let elapsedSeconds: Int?

    var id: Int32 { pid }
}

struct AgentActivitySnapshot: Equatable {
    let jobs: [AgentActivityJob]

    static let empty = AgentActivitySnapshot(jobs: [])

    func count(for kind: AgentActivityKind) -> Int {
        jobs.lazy.filter { $0.kind == kind }.count
    }

    var claudeCount: Int { count(for: .claude) }
    var agyCount: Int { count(for: .agy) }
    var codexExecCount: Int { count(for: .codexExec) }
}

struct AgentChatState: Equatable {
    let engineCategory: String
    let isChat: Bool
    let isWorking: Bool
}

enum AgentActivityLogic {
    /// 解析一次 `ps -axo pid=,ppid=,etime=,comm=,args=` 的完整輸出。
    static func parseProcessList(_ text: String) -> [AgentProcessRecord] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard fields.count >= 4,
                  let pid = Int32(fields[0]),
                  let ppid = Int32(fields[1]) else { return nil }
            return AgentProcessRecord(
                pid: pid,
                ppid: ppid,
                elapsedSeconds: parseElapsed(String(fields[2])),
                comm: String(fields[3]),
                arguments: fields.count > 4 ? String(fields[4]) : String(fields[3])
            )
        }
    }

    static func snapshot(from processList: String, ownerLabels: [Int32: String] = [:]) -> AgentActivitySnapshot {
        snapshot(records: parseProcessList(processList), ownerLabels: ownerLabels)
    }

    static func snapshot(records: [AgentProcessRecord], ownerLabels: [Int32: String] = [:]) -> AgentActivitySnapshot {
        var byPID: [Int32: AgentProcessRecord] = [:]
        for record in records where byPID[record.pid] == nil { byPID[record.pid] = record }
        let kinds = Dictionary(uniqueKeysWithValues: byPID.values.compactMap { record in
            classify(record).map { (record.pid, $0) }
        })

        var roots: [Int32: AgentProcessRecord] = [:]
        var cycleRoots: [Int32: AgentProcessRecord] = [:]
        for record in byPID.values {
            guard let kind = kinds[record.pid] else { continue }
            var path: [Int32] = []
            var pathIndex: [Int32: Int] = [:]
            var current = record.pid
            var hasSameKindAncestor = false

            while let node = byPID[current] {
                if let cycleStart = pathIndex[current] {
                    let cycle = path[cycleStart...]
                    if let representative = cycle
                        .filter({ kinds[$0] == kind })
                        .min(), let root = byPID[representative] {
                        cycleRoots[representative] = root
                    }
                    hasSameKindAncestor = true
                    break
                }
                pathIndex[current] = path.count
                path.append(current)

                guard node.ppid > 0, let parent = byPID[node.ppid] else { break }
                if kinds[parent.pid] == kind { hasSameKindAncestor = true }
                current = parent.pid
            }

            if !hasSameKindAncestor { roots[record.pid] = record }
        }

        let topLevel = Array(roots.values) + Array(cycleRoots.values)
        let jobs = topLevel.compactMap { record -> AgentActivityJob? in
            guard let kind = kinds[record.pid] else { return nil }
            return AgentActivityJob(
                pid: record.pid,
                kind: kind,
                owner: owner(for: record, records: byPID, labels: ownerLabels) ?? "不明",
                elapsedSeconds: record.elapsedSeconds
            )
        }.sorted {
            if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.pid < $1.pid
        }
        return AgentActivitySnapshot(jobs: jobs)
    }

    static func headline(workingClaude: Int, snapshot: AgentActivitySnapshot) -> String {
        "Claude 工作中 \(max(0, workingClaude))／開著 \(openedClaudeCount(workingClaude: workingClaude, snapshot: snapshot))・背景 agy \(snapshot.agyCount)・Codex exec \(snapshot.codexExecCount)"
    }

    static func openedClaudeCount(workingClaude: Int, snapshot: AgentActivitySnapshot) -> Int {
        max(snapshot.claudeCount, max(0, workingClaude))
    }

    /// 與 MemoryMonitor 共用 Claude 名稱判斷；桌面 App 的主執行檔不算 Claude Code。
    static func isClaudeProcess(processName: String, executablePath: String? = nil) -> Bool {
        let paths = [processName, executablePath ?? ""]
        let names = paths.map(executableBasename)
        guard names.contains(where: { $0.contains("claude") }) else { return false }
        return !paths.contains(where: hasAppBundleContentsPath)
    }

    static func workingClaudeCount(in chats: [AgentChatState]) -> Int {
        chats.filter { $0.isChat && $0.engineCategory == "claude" && $0.isWorking }.count
    }

    static func durationLabel(_ seconds: Int?) -> String {
        guard let seconds else { return "時間不明" }
        let value = max(0, seconds)
        if value >= 86_400 {
            let days = value / 86_400
            let hours = (value % 86_400) / 3_600
            return "\(days)d\(hours)h"
        }
        if value >= 3_600 {
            let hours = value / 3_600
            let minutes = (value % 3_600) / 60
            return "\(hours)h\(minutes)m"
        }
        if value >= 60 { return "\(value / 60)m" }
        return "<1m"
    }

    private static func classify(_ record: AgentProcessRecord) -> AgentActivityKind? {
        guard !hasAppBundleContentsPath(record.arguments) else { return nil }
        let arguments = record.arguments.split(whereSeparator: \.isWhitespace).map(String.init)
        if isClaudeProcess(processName: record.comm, executablePath: arguments.first) { return .claude }
        let commName = executableBasename(record.comm)
        let argvName = arguments.first.map(executableBasename) ?? ""
        let name = isRecognizedExecutable(commName) ? commName : argvName
        let isAgypBashScript = name == "bash" &&
            arguments.dropFirst().first.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() == "agyp" } == true &&
            hasPrintMode(arguments)
        if name == "agyp" || isAgypBashScript {
            guard !hasStreamJSONInput(arguments) else { return nil }
            return .agy
        }
        if name == "agy" || name == "agy-swap" {
            guard !hasStreamJSONInput(arguments), hasPrintMode(arguments) else { return nil }
            return .agy
        }
        guard name == "codex" else { return nil }
        guard arguments.dropFirst().first == "exec" else { return nil }
        return .codexExec
    }

    private static func executableBasename(_ value: String) -> String {
        URL(fileURLWithPath: value).lastPathComponent.lowercased()
    }

    private static func hasAppBundleContentsPath(_ value: String) -> Bool {
        value.range(of: ".app/Contents/", options: .caseInsensitive) != nil
    }

    private static func isRecognizedExecutable(_ name: String) -> Bool {
        ["agy", "agyp", "agy-swap", "bash", "codex"].contains(name)
    }

    private static func hasStreamJSONInput(_ arguments: [String]) -> Bool {
        for index in arguments.indices {
            let token = arguments[index]
            if token == "-p" || token.hasPrefix("-p=") { break }
            if token == "--input-format=stream-json" { return true }
            if token == "--input-format", index + 1 < arguments.count, arguments[index + 1] == "stream-json" {
                return true
            }
        }
        return false
    }

    private static func hasPrintMode(_ arguments: [String]) -> Bool {
        arguments.contains {
            $0 == "-p" || $0.hasPrefix("-p=") ||
                $0 == "--print-timeout" || $0.hasPrefix("--print-timeout=")
        }
    }

    private static func owner(for record: AgentProcessRecord, records: [Int32: AgentProcessRecord], labels: [Int32: String]) -> String? {
        var current = record.pid
        var visited = Set<Int32>()
        while visited.insert(current).inserted, let node = records[current] {
            if let label = labels[current], !label.isEmpty { return label }
            guard node.ppid > 0 else { return nil }
            current = node.ppid
        }
        return nil
    }

    private static func parseElapsed(_ value: String) -> Int? {
        let dayParts = value.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let days: Int
        let time: Substring
        if dayParts.count == 2 {
            guard let parsedDays = Int(dayParts[0]), parsedDays >= 0 else { return nil }
            days = parsedDays
            time = dayParts[1]
        } else {
            days = 0
            time = dayParts[0]
        }
        let parts = time.split(separator: ":", omittingEmptySubsequences: false)
        let values = parts.compactMap { Int($0) }
        guard values.count == parts.count else { return nil }
        let seconds: Int
        switch values.count {
        case 2: seconds = values[0] * 60 + values[1]
        case 3: seconds = values[0] * 3_600 + values[1] * 60 + values[2]
        default: return nil
        }
        return days * 86_400 + seconds
    }
}
