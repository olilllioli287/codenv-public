import AppKit
import SwiftUI

/// 側欄總指揮列測試探針（C514）：僅在帶 `--state-dir` 的隔離測試實例中生效。
/// 負責 `--commander-color-op` 與 `--commander-row-probe` 兩個命令列掛鉤，並提供內部量測入口供單元測試共用。
enum CommanderRowProbeRunner {
    static let iconRailWidth: CGFloat = 52
    static let dividerWidth: CGFloat = 1
    static let listHorizontalPadding: CGFloat = 12 // SidebarView commanderList .padding(.horizontal, 6)

    struct RowInput {
        let sessionID: UUID
        let name: String
        let isCommander: Bool
        let chief: String?
        let count: Int?
        let running: Bool
        let working: Bool
        let interrupted: Bool
        let nameColorRaw: String?
        let selected: Bool
    }

    struct MeasuredRow {
        let input: RowInput
        let metrics: CommanderRowLayoutMetrics
        let singleLineCountHeight: CGFloat
        let chiefIntrinsicWidth: CGFloat?
    }

    struct SnapshotResult {
        let sidebarWidth: CGFloat
        let rowContainerWidth: CGFloat
        let uiScale: CGFloat
        let colorSchemeName: String
        let singleLineCountHeight: CGFloat
        let screenshotPath: String?
        let rows: [MeasuredRow]
    }

    static func rowContainerWidth(forSidebarWidth sidebarWidth: CGFloat) -> CGFloat {
        max(1, sidebarWidth - iconRailWidth - dividerWidth - listHorizontalPadding)
    }

    @MainActor
    static func measureSingleLineCountHeight(scale: CGFloat, appearance: NSAppearance) -> CGFloat {
        let view = Text("137")
            .font(InterfaceFont.swiftUIFont(size: 11 * scale))
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .environment(\.uiScale, scale)
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        host.layoutSubtreeIfNeeded()
        return max(1, host.fittingSize.height)
    }

    @MainActor
    static func measureChiefIntrinsicWidth(_ chief: String, scale: CGFloat, appearance: NSAppearance) -> CGFloat {
        let view = Text(chief)
            .font(InterfaceFont.swiftUIFont(size: 11 * scale))
            .lineLimit(1)
            .fixedSize()
            .environment(\.uiScale, scale)
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.width
    }

    @MainActor
    static func measureRows(
        _ rows: [RowInput],
        sidebarWidth: CGFloat,
        uiScale: CGFloat,
        colorSchemeName: String,
        screenshotURL: URL? = nil
    ) -> SnapshotResult {
        let isDark = colorSchemeName != "light"
        let scheme: ColorScheme = isDark ? .dark : .light
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua) ?? NSAppearance(named: .darkAqua)!
        let containerWidth = rowContainerWidth(forSidebarWidth: sidebarWidth)
        let singleLineHeight = measureSingleLineCountHeight(scale: uiScale, appearance: appearance)
        let collector = CommanderRowProbeCollector()

        let bgNSColor: NSColor = isDark ? .controlBackgroundColor : Theme.lightPanelBackground
        let content = VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                CommanderRow(
                    name: row.name,
                    chief: row.chief,
                    count: row.count,
                    running: row.running,
                    working: row.working,
                    interrupted: row.interrupted,
                    nameColor: row.nameColorRaw,
                    probeSessionID: row.sessionID,
                    selected: row.selected,
                    action: {}
                )
            }
        }
        .frame(width: containerWidth, alignment: .leading)
        .padding(.horizontal, listHorizontalPadding / 2)
        .padding(.vertical, 6)
        .background(Color(nsColor: bgNSColor))
        .environment(\.uiScale, uiScale)
        .environment(\.colorScheme, scheme)
        .environment(\.commanderRowProbe, collector)

        let totalWidth = containerWidth + listHorizontalPadding
        let host = NSHostingView(rootView: content)
        host.appearance = appearance
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: totalWidth, height: 800)

        // 使用畫面外隱藏視窗承載 NSHostingView，使 SwiftUI ViewThatFits 與 PreferenceKey 完成真實排版，且不顯示、不搶焦點。
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: totalWidth, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.contentView = host
        window.orderOut(nil)

        host.layoutSubtreeIfNeeded()
        let fittedHeight = max(24, min(1600, host.fittingSize.height))
        window.setContentSize(NSSize(width: totalWidth, height: fittedHeight))
        host.frame = NSRect(x: 0, y: 0, width: totalWidth, height: fittedHeight)
        host.layoutSubtreeIfNeeded()

        for _ in 0..<8 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            host.layoutSubtreeIfNeeded()
            let allReady = rows.allSatisfy { row in
                guard let m = collector.metricsBySession[row.sessionID] else { return false }
                return m.rowFrame != nil && m.nameFrame != nil && m.layoutMode != nil
            }
            if allReady { break }
        }

        // 重新量測高度以確保兩行展開後不被裁切
        let finalHeight = max(24, min(1600, host.fittingSize.height))
        if abs(finalHeight - host.frame.height) > 0.5 {
            window.setContentSize(NSSize(width: totalWidth, height: finalHeight))
            host.frame = NSRect(x: 0, y: 0, width: totalWidth, height: finalHeight)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
        }

        var writtenShotPath: String? = nil
        if let screenshotURL {
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try? FileManager.default.createDirectory(at: screenshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? png.write(to: screenshotURL, options: .atomic)) != nil {
                        writtenShotPath = screenshotURL.path
                    }
                }
            }
        }

        let measured: [MeasuredRow] = rows.map { row in
            let metrics = collector.metricsBySession[row.sessionID] ?? CommanderRowLayoutMetrics()
            let chiefWidth = row.chief.map { measureChiefIntrinsicWidth($0, scale: uiScale, appearance: appearance) }
            return MeasuredRow(
                input: row,
                metrics: metrics,
                singleLineCountHeight: singleLineHeight,
                chiefIntrinsicWidth: chiefWidth
            )
        }

        window.contentView = nil
        window.orderOut(nil)

        return SnapshotResult(
            sidebarWidth: sidebarWidth,
            rowContainerWidth: containerWidth,
            uiScale: uiScale,
            colorSchemeName: isDark ? "dark" : "light",
            singleLineCountHeight: singleLineHeight,
            screenshotPath: writtenShotPath,
            rows: measured
        )
    }

    static func rectJSON(_ rect: CGRect?) -> Any {
        guard let r = rect else { return NSNull() }
        return [
            "x": (Double(r.origin.x) * 100).rounded() / 100,
            "y": (Double(r.origin.y) * 100).rounded() / 100,
            "width": (Double(r.size.width) * 100).rounded() / 100,
            "height": (Double(r.size.height) * 100).rounded() / 100,
        ]
    }

    static func indicatorNSColor(for row: RowInput, appearance: NSAppearance) -> NSColor? {
        guard row.chief != nil else { return nil }
        let state = InterruptedIndicatorPresentation.commander(working: row.working, interrupted: row.interrupted, running: row.running)
        if state == "working" { return .systemGreen }
        if state == "interrupted" {
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? InterruptedIndicatorPresentation.darkColor : InterruptedIndicatorPresentation.lightColor
            let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255,
                alpha: 1
            )
        }
        return row.running ? .systemGreen : Theme.secondaryTextColor.withAlphaComponent(0.35)
    }
}

extension AppDelegate {
    @MainActor
    func installCommanderRowProbe(_ args: [String]) {
        guard let stateIdx = args.firstIndex(of: "--state-dir"), stateIdx + 1 < args.count else { return }
        let stateDir = URL(fileURLWithPath: args[stateIdx + 1], isDirectory: true).standardizedFileURL

        // 1. --commander-color-op "<秒>:<sessionRef>:<colorKey>"（可重複）
        for (i, flag) in args.enumerated() where flag == "--commander-color-op" && i + 1 < args.count {
            let parts = args[i + 1].split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, let sec = Double(parts[0]), sec.isFinite, sec >= 0 else { continue }
            let sessionRef = parts[1]
            let colorArg = parts[2]
            DispatchQueue.main.asyncAfter(deadline: .now() + sec) { [weak self] in
                guard let self else { return }
                let target = self.store.sessions.first { session in
                    session.id.uuidString.caseInsensitiveCompare(sessionRef) == .orderedSame
                } ?? self.store.sessions.first { session in
                    session.area == nil && session.name == sessionRef
                }
                guard let session = target else {
                    EventLog.log("測試", "commander-color-op 找不到 Session：\(sessionRef)")
                    return
                }
                let nextKey: String? = (colorArg.isEmpty || colorArg == "default") ? nil : colorArg
                self.store.setSessionNameColor(session.id, nextKey)
                let saved = self.store.saveNow()
                EventLog.log("測試", "commander-color-op \(session.name) -> \(nextKey ?? "default") saved=\(saved)")
            }
        }

        // 2. --commander-row-probe "<秒>:<輸出.json>[:<截圖目錄>]"
        guard let probeIdx = args.firstIndex(of: "--commander-row-probe"), probeIdx + 1 < args.count else { return }
        let raw = args[probeIdx + 1]
        let parts = raw.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, let delay = Double(parts[0]), delay.isFinite, delay >= 0 else { return }
        let outputURL = URL(fileURLWithPath: parts[1]).standardizedFileURL
        guard isTestProbeOutput(outputURL, inside: stateDir) else {
            EventLog.log("測試", "commander-row-probe 輸出路徑不在 state-dir 內，已拒寫")
            return
        }
        var shotDirURL: URL? = nil
        if parts.count >= 3 && !parts[2].isEmpty {
            let candidate = URL(fileURLWithPath: parts[2], isDirectory: true).standardizedFileURL
            guard isTestProbeOutput(candidate, inside: stateDir) else {
                EventLog.log("測試", "commander-row-probe 截圖目錄不在 state-dir 內，已拒寫")
                return
            }
            shotDirURL = candidate
        }

        let widths: [CGFloat] = {
            guard let i = args.firstIndex(of: "--commander-row-widths"), i + 1 < args.count else { return [250, 400] }
            let parsed = args[i + 1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter { $0.isFinite && $0 >= 100 }.map { CGFloat($0) }
            return parsed.isEmpty ? [250, 400] : parsed
        }()
        let scales: [CGFloat] = {
            guard let i = args.firstIndex(of: "--commander-row-scales"), i + 1 < args.count else { return [1.0, 1.15] }
            let parsed = args[i + 1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter { $0.isFinite && $0 > 0 }.map { CGFloat($0) }
            return parsed.isEmpty ? [1.0, 1.15] : parsed
        }()
        let schemes: [String] = {
            guard let i = args.firstIndex(of: "--commander-row-schemes"), i + 1 < args.count else { return ["dark", "light"] }
            let parsed = args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { $0 == "dark" || $0 == "light" }
            return parsed.isEmpty ? ["dark", "light"] : parsed
        }()

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.runCommanderRowProbe(
                    stateDir: stateDir,
                    outputURL: outputURL,
                    shotDirURL: shotDirURL,
                    widths: widths,
                    scales: scales,
                    schemes: schemes
                )
            }
        }
    }

    @MainActor
    private func runCommanderRowProbe(
        stateDir: URL,
        outputURL: URL,
        shotDirURL: URL?,
        widths: [CGFloat],
        scales: [CGFloat],
        schemes: [String]
    ) {
            let commanders = self.store.sessions.filter { $0.area == nil && $0.groups != nil }
            let others = self.store.sessions.filter { $0.area == nil && $0.groups == nil }
            let activeIDs = SessionActivity.shared.activeIDs

            var inputs: [CommanderRowProbeRunner.RowInput] = []
            for session in commanders {
                let covered = self.store.conversations(inCommander: session)
                let chiefInterrupted = session.chief.flatMap { self.store.conversation($0) }.map { !self.store.isArchived($0) && $0.interruptedAt != nil } ?? false
                let interrupted = chiefInterrupted || InterruptedIndicatorPresentation.aggregate(covered, archived: self.store.isArchived)
                let running = covered.contains { c in
                    if let pane = self.workspace.panes[c.id] as? ChatPane, pane.session.isRunning { return true }
                    if let pane = self.workspace.panes[c.id] as? TerminalPane, pane.hasRunningProcess { return true }
                    return activeIDs.contains(c.id)
                }
                let working = covered.contains { self.store.status[$0.id] == .working }
                inputs.append(CommanderRowProbeRunner.RowInput(
                    sessionID: session.id,
                    name: session.name,
                    isCommander: true,
                    chief: session.chief.flatMap { self.store.conversation($0)?.title } ?? L("尚未指定總指揮聊天室"),
                    count: covered.count,
                    running: running,
                    working: working,
                    interrupted: interrupted,
                    nameColorRaw: session.nameColor,
                    selected: self.store.currentSession == session.id
                ))
            }
            for session in others {
                inputs.append(CommanderRowProbeRunner.RowInput(
                    sessionID: session.id,
                    name: session.name,
                    isCommander: false,
                    chief: nil,
                    count: nil,
                    running: false,
                    working: false,
                    interrupted: false,
                    nameColorRaw: session.nameColor,
                    selected: self.store.currentSession == session.id
                ))
            }

            let darkApp = NSAppearance(named: .darkAqua)!
            let lightApp = NSAppearance(named: .aqua)!

            let paletteJSON: [[String: Any]] = CommanderNameColor.allCases.map { color in
                [
                    "key": color.rawValue,
                    "label": color.label,
                    "nsColorName": color.nsColorName,
                    "dark": CommanderNameColor.srgbComponents(of: color.nsColor, appearance: darkApp).jsonObject(),
                    "light": CommanderNameColor.srgbComponents(of: color.nsColor, appearance: lightApp).jsonObject(),
                ]
            }

            let menusJSON: [[String: Any]] = (commanders + others).map { session in
                let isCommander = session.groups != nil
                let submenu = CommanderRowMenuSpec.colorItems(currentKey: session.nameColor).map { item -> [String: Any] in
                    [
                        "key": item.key ?? NSNull(),
                        "title": item.title,
                        "checked": item.checked,
                    ]
                }
                return [
                    "sessionID": session.id.uuidString,
                    "name": session.name,
                    "isCommander": isCommander,
                    "topLevelItems": CommanderRowMenuSpec.topLevelTitles(isCommander: isCommander),
                    "colorSubmenu": submenu,
                ]
            }

            var snapshotsJSON: [[String: Any]] = []
            for width in widths {
                for scale in scales {
                    for scheme in schemes {
                        let shotURL: URL? = shotDirURL.map { dir in
                            let filename = String(format: "commander-rows-w%d-s%.2f-%@.png", Int(width.rounded()), Double(scale), scheme)
                            return dir.appendingPathComponent(filename)
                        }
                        let snap = CommanderRowProbeRunner.measureRows(
                            inputs,
                            sidebarWidth: width,
                            uiScale: scale,
                            colorSchemeName: scheme,
                            screenshotURL: shotURL
                        )
                        let appearance = scheme == "light" ? lightApp : darkApp
                        let defaultNameComp = CommanderNameColor.srgbComponents(of: .labelColor, appearance: appearance)
                        let secondaryComp = CommanderNameColor.srgbComponents(of: Theme.secondaryTextColor, appearance: appearance)

                        let rowsJSON: [[String: Any]] = snap.rows.map { measured in
                            let row = measured.input
                            let m = measured.metrics
                            let resolvedEnum = CommanderNameColor(storageKey: row.nameColorRaw)
                            let actualNameNS = resolvedEnum?.nsColor ?? .labelColor
                            let nameComp = CommanderNameColor.srgbComponents(of: actualNameNS, appearance: appearance)
                            let selectionOpacity = row.selected ? 0.12 : 0.0
                            let selectionComp = CommanderNameColor.srgbComponents(
                                of: NSColor.labelColor.withAlphaComponent(selectionOpacity),
                                appearance: appearance
                            )
                            let indicatorJSON: Any = CommanderRowProbeRunner.indicatorNSColor(for: row, appearance: appearance)
                                .map { CommanderNameColor.srgbComponents(of: $0, appearance: appearance).jsonObject() } ?? NSNull()

                            let countHeight = m.countFrame.map { Double($0.height) }
                            let countHeightRatio = countHeight.map { ($0 / Double(measured.singleLineCountHeight) * 1000).rounded() / 1000 }
                            let chiefIntrinsic = measured.chiefIntrinsicWidth.map { (Double($0) * 100).rounded() / 100 }
                            let chiefAvailable = m.chiefAvailableWidth.map { (Double($0) * 100).rounded() / 100 }
                            let chiefNotTruncated: Any = {
                                guard let iw = measured.chiefIntrinsicWidth, let aw = m.chiefAvailableWidth else { return NSNull() }
                                return iw <= aw + 0.5
                            }()
                            let secondLineAligned: Any = {
                                guard m.layoutMode == "two-line", let nf = m.nameFrame, let cf = m.chiefFrame else { return NSNull() }
                                return abs(cf.minX - nf.minX) <= 1.0
                            }()

                            return [
                                "sessionID": row.sessionID.uuidString,
                                "name": row.name,
                                "isCommander": row.isCommander,
                                "chief": row.chief ?? NSNull(),
                                "count": row.count ?? NSNull(),
                                "selected": row.selected,
                                "nameColorRaw": row.nameColorRaw ?? NSNull(),
                                "nameColorResolved": resolvedEnum?.rawValue ?? NSNull(),
                                "usesDefaultNameColor": resolvedEnum == nil,
                                "layoutMode": m.layoutMode ?? NSNull(),
                                "rowFrame": CommanderRowProbeRunner.rectJSON(m.rowFrame),
                                "nameFrame": CommanderRowProbeRunner.rectJSON(m.nameFrame),
                                "chiefFrame": CommanderRowProbeRunner.rectJSON(m.chiefFrame),
                                "countFrame": CommanderRowProbeRunner.rectJSON(m.countFrame),
                                "indicatorFrame": CommanderRowProbeRunner.rectJSON(m.indicatorFrame),
                                "countHeight": countHeight.map { ($0 * 100).rounded() / 100 } ?? NSNull(),
                                "countHeightRatio": countHeightRatio ?? NSNull(),
                                "chiefIntrinsicWidth": chiefIntrinsic ?? NSNull(),
                                "chiefAvailableWidth": chiefAvailable ?? NSNull(),
                                "chiefNotTruncated": chiefNotTruncated,
                                "secondLineAlignedWithName": secondLineAligned,
                                "colors": [
                                    "name": nameComp.jsonObject(),
                                    "defaultName": defaultNameComp.jsonObject(),
                                    "expectedColor": nameComp.jsonObject(),
                                    "secondaryText": secondaryComp.jsonObject(),
                                    "selectionBackground": selectionComp.jsonObject(extra: ["opacity": selectionOpacity]),
                                    "indicator": indicatorJSON,
                                ],
                            ]
                        }

                        snapshotsJSON.append([
                            "sidebarWidth": Double(snap.sidebarWidth),
                            "rowContainerWidth": Double(snap.rowContainerWidth),
                            "uiScale": Double(snap.uiScale),
                            "colorScheme": snap.colorSchemeName,
                            "screenshot": snap.screenshotPath ?? NSNull(),
                            "singleLineCountHeight": (Double(snap.singleLineCountHeight) * 100).rounded() / 100,
                            "rows": rowsJSON,
                        ])
                    }
                }
            }

            let bounds = self.main.sidebarThicknessBounds
            let payload: [String: Any] = [
                "schemaVersion": 1,
                "actualStateDir": stateDir.resolvingSymlinksInPath().standardizedFileURL.path,
                "sidebarMinWidth": Double(bounds?.min ?? 250),
                "sidebarMaxWidth": Double(bounds?.max ?? 420),
                "iconRailWidth": Double(CommanderRowProbeRunner.iconRailWidth),
                "listHorizontalPadding": Double(CommanderRowProbeRunner.listHorizontalPadding),
                "palette": paletteJSON,
                "menus": menusJSON,
                "snapshots": snapshotsJSON,
            ]

            guard isTestProbeOutput(outputURL, inside: stateDir),
                  let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
            try? data.write(to: outputURL, options: .atomic)
    }
}
