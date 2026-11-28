import Combine
import Foundation

final class AgentActivityMonitor: ObservableObject {
    static let shared = AgentActivityMonitor()

    @Published private(set) var snapshot = AgentActivitySnapshot.empty
    @Published private(set) var isStale = false
    var ownerLabeler: () -> [Int32: String] = { [:] }

    private let processListSource: () -> String?
    private let scanTimeout: TimeInterval
    private let scanQueue = DispatchQueue(label: "codenv.agent-activity-scan", qos: .utility, attributes: .concurrent)
    private let scanLock = NSLock()
    private var scanInFlight = false
    private var scanGeneration: UInt64 = 0
    private var activeScanID: UInt64?
    private var activeScanDeadline: UInt64 = 0
    private var timeoutWorkItem: DispatchWorkItem?

    init() {
        processListSource = Self.readProcessList
        scanTimeout = 7
    }

    init(processListSource: @escaping () -> String?, scanTimeout: TimeInterval = 7) {
        self.processListSource = processListSource
        self.scanTimeout = scanTimeout
    }

    static func isIsolated(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        arguments.contains("--state-dir") || environment["CODENV_TEST_AGY_BIN"] != nil
    }

    func refresh(isolated: Bool = AgentActivityMonitor.isIsolated()) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refresh(isolated: isolated) }
            return
        }

        guard !isolated else {
            scanLock.lock()
            scanGeneration &+= 1
            scanInFlight = false
            activeScanID = nil
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            scanLock.unlock()
            snapshot = .empty
            isStale = false
            return
        }

        scanLock.lock()
        guard !scanInFlight else {
            scanLock.unlock()
            return
        }
        scanInFlight = true
        scanGeneration &+= 1
        let scanID = scanGeneration
        activeScanID = scanID
        activeScanDeadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, scanTimeout) * 1_000_000_000)
        let timeout = DispatchWorkItem { [weak self] in self?.finishScan(scanID: scanID, result: nil) }
        timeoutWorkItem = timeout
        scanLock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + scanTimeout, execute: timeout)
        let labels = ownerLabeler()
        scanLock.lock()
        let shouldStart = scanInFlight && activeScanID == scanID
        scanLock.unlock()
        guard shouldStart else { return }

        scanQueue.async { [weak self] in
            guard let self else { return }
            let next = self.snapshotFromProcessList(isolated: false, ownerLabels: labels)
            self.finishScan(scanID: scanID, result: next)
        }
    }

    /// 注入的來源只在明確非隔離時讀取；單測用假 process list，不掃目前主機。
    func snapshotFromProcessList(isolated: Bool, ownerLabels: [Int32: String] = [:]) -> AgentActivitySnapshot? {
        guard !isolated else { return .empty }
        guard let processList = processListSource() else { return nil }
        return AgentActivityLogic.snapshot(from: processList, ownerLabels: ownerLabels)
    }

    private func finishScan(scanID: UInt64, result: AgentActivitySnapshot?) {
        scanLock.lock()
        guard scanInFlight, activeScanID == scanID else {
            scanLock.unlock()
            return
        }
        let expired = DispatchTime.now().uptimeNanoseconds >= activeScanDeadline
        let acceptedResult = expired ? nil : result
        scanInFlight = false
        activeScanID = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        scanLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scanLock.lock()
            let isLatest = self.scanGeneration == scanID
            self.scanLock.unlock()
            guard isLatest else { return }
            if let acceptedResult {
                self.snapshot = acceptedResult
                self.isStale = false
            } else {
                self.isStale = true
            }
        }
    }

    private static func readProcessList() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,etime=,comm=,args="]
        guard let result = BoundedProcess.run(
            process,
            input: nil,
            timeout: 5,
            drainGrace: 0.25,
            killGrace: 0.25,
            maxWait: 6
        ), !result.timedOut, result.status == 0 else { return nil }
        return String(data: result.stdout, encoding: .utf8)
    }
}
