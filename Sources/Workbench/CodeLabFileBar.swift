import AppKit
import Foundation

// CodeLab 檔案欄（版面 B ②a）：原生 AppKit 檔案清單、偏好讀寫、動態窄收合、目錄掃描與分組排序純邏輯。

// MARK: - 偏好鍵（建立時讀、使用者操作時寫；自動窄收合不寫回）

enum CodeLabFileBarPrefs {
    static let collapsedKey = "codeLabFileBarCollapsed"
    static let widthKey = "codeLabFileBarWidth"

    static func readCollapsed(defaults: UserDefaults = appDefaults) -> Bool {
        guard let raw = defaults.object(forKey: collapsedKey) else { return false }
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if ["yes", "true", "1"].contains(s) { return true }
            if ["no", "false", "0"].contains(s) { return false }
        }
        return false
    }

    static func writeCollapsed(_ collapsed: Bool, defaults: UserDefaults = appDefaults) {
        defaults.set(collapsed, forKey: collapsedKey)
    }

    static func readWidth(defaults: UserDefaults = appDefaults) -> CGFloat? {
        guard let raw = defaults.object(forKey: widthKey) else { return nil }
        let value: Double?
        if let n = raw as? NSNumber {
            value = n.doubleValue
        } else if let s = raw as? String {
            value = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            value = nil
        }
        guard let v = value, v.isFinite, v > 0 else { return nil }
        return CGFloat(v)
    }

    static func writeWidth(_ width: CGFloat, defaults: UserDefaults = appDefaults) {
        guard width.isFinite, width > 0 else { return }
        defaults.set(Double(width.rounded()), forKey: widthKey)
    }
}

// MARK: - 動態窄收合與幾何排版純邏輯（不依賴 App 實例）

enum CodeLabFileBarLayout {
    static let dividerWidth: CGFloat = 5

    static func defaultExpandedWidth(scale: CGFloat) -> CGFloat {
        (180 * max(0.5, scale)).rounded()
    }

    static func minExpandedWidth(scale: CGFloat) -> CGFloat {
        (130 * max(0.5, scale)).rounded()
    }

    static func maxExpandedWidth(scale: CGFloat) -> CGFloat {
        (360 * max(0.5, scale)).rounded()
    }

    static func collapsedStripWidth(scale: CGFloat) -> CGFloat {
        max(24, (26 * max(0.5, scale)).rounded())
    }

    static func clampUserWidth(_ width: CGFloat, scale: CGFloat) -> CGFloat {
        let minW = minExpandedWidth(scale: scale)
        let maxW = maxExpandedWidth(scale: scale)
        guard width.isFinite else { return defaultExpandedWidth(scale: scale) }
        return max(minW, min(maxW, width.rounded()))
    }

    /// 右側編輯／對照／執行區的最小合理寬度：隨 uiScale、字型實際寬度、對照開啟與 noAI 左右分割動態調整。
    static func minContentWidth(scale: CGFloat, font: NSFont, refActive: Bool, isNoAI: Bool) -> CGFloat {
        let sc = max(0.5, scale)
        let sampleWidth = CodeLabView.measureTextWidth("int main() { return 0; }", font: font)
        var minW = max(ceil(220 * sc), ceil(sampleWidth * 1.45))
        if refActive {
            // editor.html 的 #ref-pane (min-width 120px) + #splitter (5px)
            minW += max(125, ceil(125 * sc))
        }
        if isNoAI {
            // noAI 模式左右分割 web｜runPanel，保留右側執行區最小可用空間
            minW += ceil(120 * sc)
        }
        return minW
    }

    struct Input: Equatable {
        var availableWidth: CGFloat
        var contentHeight: CGFloat
        var scale: CGFloat
        var font: NSFont
        var userCollapsed: Bool
        var userWidth: CGFloat?
        var refActive: Bool
        var isNoAI: Bool
    }

    struct Result: Equatable {
        let fileBarFrame: NSRect
        let dividerFrame: NSRect
        let splitFrame: NSRect
        let effectiveCollapsed: Bool
        let autoCollapsed: Bool
        let thresholdWidth: CGFloat
        let expandedWidth: CGFloat
    }

    static func compute(_ input: Input) -> Result {
        let availW = max(0, input.availableWidth)
        let contentH = max(0, input.contentHeight)
        let sc = max(0.5, input.scale)
        let desiredW = clampUserWidth(input.userWidth ?? defaultExpandedWidth(scale: sc), scale: sc)
        let minContentW = minContentWidth(scale: sc, font: input.font, refActive: input.refActive, isNoAI: input.isNoAI)
        let threshold = desiredW + dividerWidth + minContentW
        let autoCollapsed = !input.userCollapsed && (availW < threshold)
        let effectiveCollapsed = input.userCollapsed || autoCollapsed

        if effectiveCollapsed {
            let stripW = min(availW, collapsedStripWidth(scale: sc))
            let barFrame = NSRect(x: 0, y: 0, width: stripW, height: contentH)
            let splitFrame = NSRect(x: stripW, y: 0, width: max(0, availW - stripW), height: contentH)
            return Result(
                fileBarFrame: barFrame,
                dividerFrame: .zero,
                splitFrame: splitFrame,
                effectiveCollapsed: true,
                autoCollapsed: autoCollapsed,
                thresholdWidth: threshold,
                expandedWidth: desiredW
            )
        }

        let barW = min(desiredW, max(0, availW - dividerWidth))
        let divW = min(dividerWidth, max(0, availW - barW))
        let splitX = barW + divW
        let barFrame = NSRect(x: 0, y: 0, width: barW, height: contentH)
        let divFrame = NSRect(x: barW, y: 0, width: divW, height: contentH)
        let splitFrame = NSRect(x: splitX, y: 0, width: max(0, availW - splitX), height: contentH)
        return Result(
            fileBarFrame: barFrame,
            dividerFrame: divFrame,
            splitFrame: splitFrame,
            effectiveCollapsed: false,
            autoCollapsed: false,
            thresholdWidth: threshold,
            expandedWidth: desiredW
        )
    }
}

// MARK: - 檔案掃描、路徑正規化、分組與排序純邏輯

struct CodeLabFileEntry: Equatable, Hashable {
    /// NFC 正規化後的相對路徑（用於顯示、比對、filePopup 與檔案欄一致性）
    let relativePath: String
    /// 檔案系統原始相對路徑（保留原始位元組，避免特殊檔案系統查找誤差）
    let diskRelativePath: String
    /// 磁碟絕對路徑
    let fullPath: String
    /// 子資料夾名稱（NFC）；根目錄檔案為 nil
    let folder: String?
    /// 顯示用檔名（NFC）
    let name: String
    let modificationDate: Date
}

struct CodeLabFileScanResult: Equatable {
    /// 依修改時間由新到舊排序（同時間以相對路徑升冪）；已截斷至 limit。
    /// 若超過 scanCap（sawMoreThanScanCap == true），會依目錄列舉順序提早停止再排序，
    /// 不保證涵蓋全目錄最新的檔，但若提供目前開著的檔則保證它在結果內。
    let entries: [CodeLabFileEntry]
    let truncated: Bool
    let sawMoreThanScanCap: Bool
    let limit: Int

    init(entries: [CodeLabFileEntry], truncated: Bool, sawMoreThanScanCap: Bool = false, limit: Int) {
        self.entries = entries
        self.truncated = truncated
        self.sawMoreThanScanCap = sawMoreThanScanCap
        self.limit = limit
    }
}

struct CodeLabFileFolderGroup: Equatable {
    let name: String
    let files: [CodeLabFileEntry]
}

struct CodeLabFileTree: Equatable {
    let rootFiles: [CodeLabFileEntry]
    let folders: [CodeLabFileFolderGroup]

    static let empty = CodeLabFileTree(rootFiles: [], folders: [])
}

enum CodeLabFileSwitchOutcome: String, Equatable {
    case switched
    case sameFile
    case deleted
    case reentryBlocked
    case saveFailed
    case openFailed
}

enum CodeLabFileBarModel {
    static let defaultMaxFiles = 2000

    static func canonicalPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let fm = FileManager.default
        // 路徑已存在或本身是符號連結（含壞 symlink）時維持現狀行為。
        if fm.fileExists(atPath: url.path) || (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil {
            return url.resolvingSymlinksInPath().path
        }
        // 路徑（含多層父目錄）不存在時，往上找到最近的已存在祖先，只對祖先解開符號連結再接回剩餘元件，
        // 確保 /private/tmp 與 /tmp 前綴一致，且父層經過指向工作區外的符號連結時能正確展開。
        var probe = url
        var trailing: [String] = []
        while probe.path != "/"
            && !fm.fileExists(atPath: probe.path)
            && (try? fm.destinationOfSymbolicLink(atPath: probe.path)) == nil {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            trailing.append(probe.lastPathComponent)
            probe = parent
        }
        var resolved = probe.resolvingSymlinksInPath()
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.path
    }

    static func normalizedRelativePath(_ rel: String) -> String {
        rel.precomposedStringWithCanonicalMapping
    }

    static func isSameNormalizedPath(_ a: String, _ b: String) -> Bool {
        canonicalPath(a).precomposedStringWithCanonicalMapping == canonicalPath(b).precomposedStringWithCanonicalMapping
    }

    static func isSameRelativePath(_ a: String, _ b: String) -> Bool {
        normalizedRelativePath(a) == normalizedRelativePath(b)
    }

    static func isInsideWorkspace(_ path: String, directory: String) -> Bool {
        let rootCanon = canonicalPath(directory).precomposedStringWithCanonicalMapping
        let rootPrefix = rootCanon.hasSuffix("/") ? rootCanon : rootCanon + "/"
        let resolved = canonicalPath(path).precomposedStringWithCanonicalMapping
        return resolved.hasPrefix(rootPrefix)
    }

    static func relativePath(of path: String, in directory: String) -> String {
        let rootCanon = canonicalPath(directory).precomposedStringWithCanonicalMapping
        let rootPrefix = rootCanon.hasSuffix("/") ? rootCanon : rootCanon + "/"
        let fileCanon = canonicalPath(path).precomposedStringWithCanonicalMapping
        if fileCanon.hasPrefix(rootPrefix) {
            return String(fileCanon.dropFirst(rootPrefix.count))
        }
        let stdRoot = (directory as NSString).standardizingPath.precomposedStringWithCanonicalMapping
        let stdPrefix = stdRoot.hasSuffix("/") ? stdRoot : stdRoot + "/"
        let stdFile = (path as NSString).standardizingPath.precomposedStringWithCanonicalMapping
        if stdFile.hasPrefix(stdPrefix) {
            return String(stdFile.dropFirst(stdPrefix.count))
        }
        return (stdFile as NSString).lastPathComponent
    }

    static func truncationNotice(truncated: Bool, sawMoreThanScanCap: Bool, limit: Int) -> String {
        guard truncated else { return "" }
        if sawMoreThanScanCap {
            return L("檔案太多，只列部分（最多 \(limit) 個），可能不含最新的檔")
        }
        return L("檔案太多，只列前 \(limit) 個")
    }

    /// 存檔成功後是否需要重掃磁碟：若該檔已在目前清單中則免重掃（只更新髒標記），新檔才重掃。
    static func shouldReloadAfterSave(
        savedPath: String,
        directory: String,
        existingRelativePaths: Set<String>
    ) -> Bool {
        guard isInsideWorkspace(savedPath, directory: directory) else { return true }
        let normRel = normalizedRelativePath(relativePath(of: savedPath, in: directory))
        if existingRelativePaths.contains(normRel) { return false }
        return !existingRelativePaths.contains { isSameRelativePath($0, normRel) }
    }

    /// 保證目前開著的檔一定出現在掃描結果中（若因截斷或超過 scanCap 而未列出，且該檔仍在工作區內、存在且屬支援副檔名，則補上並維持筆數不超過 limit）。
    static func ensuringCurrentFile(
        in result: CodeLabFileScanResult,
        currentFilePath: String?,
        directory: String,
        extensions: Set<String>,
        fileManager fm: FileManager = .default
    ) -> CodeLabFileScanResult {
        guard let currentPath = currentFilePath, !currentPath.isEmpty else { return result }
        let diskRel = relativePath(of: currentPath, in: directory)
        let normRel = normalizedRelativePath(diskRel)
        if result.entries.contains(where: { isSameRelativePath($0.relativePath, normRel) }) {
            return result
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: currentPath, isDirectory: &isDir), !isDir.boolValue else { return result }
        let rootCanon = canonicalPath(directory).precomposedStringWithCanonicalMapping
        let rootPrefix = rootCanon.hasSuffix("/") ? rootCanon : rootCanon + "/"
        let resolved = canonicalPath(currentPath).precomposedStringWithCanonicalMapping
        guard resolved.hasPrefix(rootPrefix) else { return result }

        let rawName = (currentPath as NSString).lastPathComponent
        let ext = (rawName as NSString).pathExtension.lowercased()
        guard extensions.contains(ext) else { return result }

        let normName = normalizedRelativePath(rawName)
        let rawFolder = (normRel as NSString).deletingLastPathComponent
        let normFolder: String? = (rawFolder.isEmpty || rawFolder == ".") ? nil : rawFolder
        let mtime = (try? fm.attributesOfItem(atPath: currentPath)[.modificationDate] as? Date) ?? .distantPast
        let currentEntry = CodeLabFileEntry(
            relativePath: normRel,
            diskRelativePath: diskRel,
            fullPath: currentPath,
            folder: normFolder,
            name: normName,
            modificationDate: mtime
        )
        var entries = result.entries
        if entries.count >= result.limit, !entries.isEmpty {
            entries.removeLast()
        }
        entries.append(currentEntry)
        entries.sort { a, b in
            if a.modificationDate != b.modificationDate {
                return a.modificationDate > b.modificationDate
            }
            return a.relativePath < b.relativePath
        }
        return CodeLabFileScanResult(
            entries: entries,
            truncated: result.truncated,
            sawMoreThanScanCap: result.sawMoreThanScanCap,
            limit: result.limit
        )
    }

    /// 掃描練習資料夾（根目錄＋一層子資料夾；略過隱藏檔與 bin）：
    /// 1) 只列真實檔案，不列資料夾（例如 `demo.cpp/` 不列）
    /// 2) 解開符號連結並檢查必須落在練習資料夾內（工作區外 symlink 一律略過，也不遞迴掃描外部 symlink 目錄）
    /// 3) 單次取得 modificationDate 再排序（排序比較函式內零 stat），並套用筆數上限；
    ///    未超過 scanCap 時會完整掃描並取最新前 limit 筆；超過 scanCap 時會依目錄列舉順序提早停止再排序，
    ///    不再保證涵蓋全目錄最新的檔（sawMoreThanScanCap = true），但會保證 currentFilePath 在結果內。
    static func scanSourceFiles(
        in directory: String,
        extensions: Set<String>,
        limit: Int = defaultMaxFiles,
        scanCap: Int? = nil,
        currentFilePath: String? = nil,
        fileManager fm: FileManager = .default
    ) -> CodeLabFileScanResult {
        let effectiveLimit = max(1, limit)
        let rootCanon = canonicalPath(directory).precomposedStringWithCanonicalMapping
        let rootPrefix = rootCanon.hasSuffix("/") ? rootCanon : rootCanon + "/"
        let topNames = ((try? fm.contentsOfDirectory(atPath: directory)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != "bin" }

        var collected: [CodeLabFileEntry] = []
        var seenCanonPaths: Set<String> = []
        var sawMoreThanScanCap = false
        // 避免超大目錄（數萬檔）拖住主執行緒：未超過 scanCap 時會掃完並精準取最新前 limit 筆；
        // 超過 scanCap 時依目錄列舉順序提早停止再排序，不再保證涵蓋全目錄最新的檔（由 sawMoreThanScanCap 標記）。
        let defaultCap = max(effectiveLimit * 4, effectiveLimit + 1000)
        let effectiveScanCap = max(effectiveLimit, scanCap ?? defaultCap)

        func tryAppendFile(diskRel: String, fullPath: String, folder: String?, rawName: String) {
            let ext = (rawName as NSString).pathExtension.lowercased()
            guard extensions.contains(ext) else { return }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), !isDir.boolValue else { return }
            let resolved = canonicalPath(fullPath).precomposedStringWithCanonicalMapping
            guard resolved.hasPrefix(rootPrefix) else { return }
            guard seenCanonPaths.insert(resolved).inserted else { return }
            if collected.count >= effectiveScanCap {
                sawMoreThanScanCap = true
                return
            }
            let mtime = (try? fm.attributesOfItem(atPath: fullPath)[.modificationDate] as? Date) ?? .distantPast
            let normName = normalizedRelativePath(rawName)
            let normFolder = folder.map(normalizedRelativePath)
            let normRel = normFolder.map { $0 + "/" + normName } ?? normName
            collected.append(CodeLabFileEntry(
                relativePath: normRel,
                diskRelativePath: diskRel,
                fullPath: fullPath,
                folder: normFolder,
                name: normName,
                modificationDate: mtime
            ))
        }

        for item in topNames {
            let full = (directory as NSString).appendingPathComponent(item)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                // 先檢查資料夾（含符號連結）是否指向工作區內，避免對外部大目錄做 contentsOfDirectory
                let dirResolved = canonicalPath(full).precomposedStringWithCanonicalMapping
                guard dirResolved.hasPrefix(rootPrefix) else { continue }
                let children = ((try? fm.contentsOfDirectory(atPath: full)) ?? []).filter { !$0.hasPrefix(".") }
                for child in children {
                    let childFull = (full as NSString).appendingPathComponent(child)
                    tryAppendFile(diskRel: item + "/" + child, fullPath: childFull, folder: item, rawName: child)
                    if sawMoreThanScanCap { break }
                }
            } else {
                tryAppendFile(diskRel: item, fullPath: full, folder: nil, rawName: item)
            }
            if sawMoreThanScanCap { break }
        }

        collected.sort { a, b in
            if a.modificationDate != b.modificationDate {
                return a.modificationDate > b.modificationDate
            }
            return a.relativePath < b.relativePath
        }

        let truncated = sawMoreThanScanCap || collected.count > effectiveLimit
        let finalEntries = collected.count > effectiveLimit ? Array(collected.prefix(effectiveLimit)) : collected
        let rawResult = CodeLabFileScanResult(
            entries: finalEntries,
            truncated: truncated,
            sawMoreThanScanCap: sawMoreThanScanCap,
            limit: effectiveLimit
        )
        return ensuringCurrentFile(
            in: rawResult,
            currentFilePath: currentFilePath,
            directory: directory,
            extensions: extensions,
            fileManager: fm
        )
    }

    /// 建立檔案欄樹狀分組：根目錄檔放最上、子資料夾依名稱排序、組內依修改時間新到舊、空資料夾不顯示。
    static func buildTree(from entries: [CodeLabFileEntry]) -> CodeLabFileTree {
        var root: [CodeLabFileEntry] = []
        var grouped: [String: [CodeLabFileEntry]] = [:]
        for entry in entries {
            if let folder = entry.folder, !folder.isEmpty {
                grouped[folder, default: []].append(entry)
            } else {
                root.append(entry)
            }
        }

        func sortFiles(_ list: inout [CodeLabFileEntry]) {
            list.sort { a, b in
                if a.modificationDate != b.modificationDate {
                    return a.modificationDate > b.modificationDate
                }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
                    || (a.name.localizedStandardCompare(b.name) == .orderedSame && a.relativePath < b.relativePath)
            }
        }

        sortFiles(&root)
        let sortedFolderNames = grouped.keys.sorted { a, b in
            let cmp = a.localizedStandardCompare(b)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a < b
        }
        var folders: [CodeLabFileFolderGroup] = []
        for name in sortedFolderNames {
            guard var files = grouped[name], !files.isEmpty else { continue }
            sortFiles(&files)
            folders.append(CodeLabFileFolderGroup(name: name, files: files))
        }
        return CodeLabFileTree(rootFiles: root, folders: folders)
    }

    /// 清理 filePopup 原始選單文字：去除分隔線、新檔案…、空佔位項與「● 」dirty 前綴。
    static func cleanFilePopupItems(
        _ rawTitles: [String],
        emptyPlaceholder: String = L("（還沒有程式檔，點此開新檔案）"),
        newFileTitle: String = L("新檔案…")
    ) -> [String] {
        var out: [String] = []
        for raw in rawTitles {
            if raw == "---" || raw == newFileTitle || raw == emptyPlaceholder || raw.isEmpty {
                continue
            }
            let cleaned = raw.hasPrefix("● ") ? String(raw.dropFirst(2)) : raw
            out.append(normalizedRelativePath(cleaned))
        }
        return out
    }
}

// MARK: - 檔案欄右側可拖曳分隔線（不套用 NSSplitViewDelegate）

final class CodeLabFileBarDivider: NSView {
    var onDrag: ((CGFloat) -> Void)?

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        Theme.separatorColor(for: effectiveAppearance).setFill()
        NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill()
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(event.locationInWindow.x)
    }
}

// MARK: - 原生 AppKit 檔案欄視圖

private final class CodeLabFileBarFolderNode: NSObject {
    let name: String
    var files: [CodeLabFileBarFileNode]
    init(name: String, files: [CodeLabFileBarFileNode] = []) {
        self.name = name
        self.files = files
    }
}

private final class CodeLabFileBarFileNode: NSObject {
    let entry: CodeLabFileEntry
    weak var parentFolder: CodeLabFileBarFolderNode?
    init(entry: CodeLabFileEntry, parentFolder: CodeLabFileBarFolderNode?) {
        self.entry = entry
        self.parentFolder = parentFolder
    }
}

private final class CodeLabFileOutlineView: NSOutlineView {
    var onActivateSelected: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76),
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            onActivateSelected?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class CodeLabFileBarRowCellView: NSTableCellView {
    let iconView = NSImageView()
    let titleField = NSTextField(labelWithString: "")
    var scale: CGFloat = 1.0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.imageScaling = .scaleProportionallyDown
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.usesSingleLineMode = true
        addSubview(iconView)
        addSubview(titleField)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let iconSide = ceil(14 * scale)
        let padX: CGFloat = 4
        let gap: CGFloat = 5
        iconView.frame = NSRect(x: padX, y: ((bounds.height - iconSide) / 2).rounded(), width: iconSide, height: iconSide)
        let textX = iconView.frame.maxX + gap
        let textH = min(bounds.height, ceil((titleField.font?.ascender ?? 12) - (titleField.font?.descender ?? -3) + 2))
        titleField.frame = NSRect(x: textX, y: ((bounds.height - textH) / 2).rounded(), width: max(0, bounds.width - textX - padX), height: textH)
    }
}

private final class CodeLabFileBarCollapsedStripView: NSView {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

final class CodeLabFileBarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelectFile: ((String) -> Void)?
    var onToggleCollapse: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onDragBegan: ((String) -> Void)?
    var onDragEnded: ((NSDragOperation) -> Void)?

    private let headerView = NSView()
    private let headerTitle = NSTextField(labelWithString: L("檔案"))
    private let refreshButton = NSButton()
    private let collapseButton = NSButton()
    private let headerSeparator = NSView()

    private let stripView = CodeLabFileBarCollapsedStripView()
    private let expandButton = NSButton()
    private let stripSeparator = NSView()

    private let scrollView = NSScrollView()
    private let outlineView = CodeLabFileOutlineView()
    private let truncationBanner = NSTextField(labelWithString: "")

    private var rootFileNodes: [CodeLabFileBarFileNode] = []
    private var folderNodes: [CodeLabFileBarFolderNode] = []
    private var fileNodeByNormRel: [String: CodeLabFileBarFileNode] = [:]
    private var collapsedFolders: Set<String> = []
    private var suppressFolderTracking = false

    private var currentRelPath: String?
    private var currentDirty = false
    private var isCollapsedMode = false
    private var isTruncated = false
    private var isScanCapExceeded = false
    private var truncationLimit = CodeLabFileBarModel.defaultMaxFiles
    private var currentScale: CGFloat = 1.0
    private var currentFont: NSFont = CodeLabView.statusFont(scale: 1.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityIdentifier("codelab.filebar")

        // 展開態標題列
        headerTitle.lineBreakMode = .byTruncatingTail
        headerTitle.maximumNumberOfLines = 1
        headerTitle.textColor = .secondaryLabelColor
        headerView.addSubview(headerTitle)

        refreshButton.bezelStyle = .inline
        refreshButton.isBordered = false
        refreshButton.imagePosition = .imageOnly
        refreshButton.target = self
        refreshButton.action = #selector(clickRefresh)
        refreshButton.toolTip = L("重新整理檔案清單")
        refreshButton.setAccessibilityIdentifier("codelab.filebar.refresh")
        headerView.addSubview(refreshButton)

        collapseButton.bezelStyle = .inline
        collapseButton.isBordered = false
        collapseButton.imagePosition = .imageOnly
        collapseButton.target = self
        collapseButton.action = #selector(clickToggle)
        collapseButton.toolTip = L("收合檔案欄")
        collapseButton.setAccessibilityIdentifier("codelab.filebar.toggle")
        headerView.addSubview(collapseButton)

        headerSeparator.wantsLayer = true
        headerView.addSubview(headerSeparator)
        addSubview(headerView)

        // 檔案樹
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("codelab.filebar.col"))
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outlineView.rowSizeStyle = .custom
        outlineView.selectionHighlightStyle = .regular
        outlineView.backgroundColor = .clear
        outlineView.focusRingType = .none
        outlineView.floatsGroupRows = false
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = true
        outlineView.intercellSpacing = NSSize(width: 0, height: 1)
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.action = #selector(outlineClicked)
        outlineView.setDraggingSourceOperationMask(.copy, forLocal: true)
        outlineView.setDraggingSourceOperationMask([], forLocal: false)
        outlineView.setAccessibilityIdentifier("codelab.filebar.outline")
        outlineView.onActivateSelected = { [weak self] in
            self?.activateSelectedRow()
        }

        scrollView.documentView = outlineView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        addSubview(scrollView)

        // 筆數上限提示列
        truncationBanner.textColor = .secondaryLabelColor
        truncationBanner.lineBreakMode = .byTruncatingTail
        truncationBanner.maximumNumberOfLines = 1
        truncationBanner.isHidden = true
        truncationBanner.setAccessibilityIdentifier("codelab.filebar.truncation")
        addSubview(truncationBanner)

        // 收合態窄邊
        stripView.isHidden = true
        stripView.toolTip = L("展開檔案欄")
        stripView.onClick = { [weak self] in self?.onToggleCollapse?() }
        expandButton.bezelStyle = .inline
        expandButton.isBordered = false
        expandButton.imagePosition = .imageOnly
        expandButton.target = self
        expandButton.action = #selector(clickToggle)
        expandButton.toolTip = L("展開檔案欄")
        expandButton.setAccessibilityIdentifier("codelab.filebar.expand")
        stripView.addSubview(expandButton)
        stripSeparator.wantsLayer = true
        stripView.addSubview(stripSeparator)
        addSubview(stripView)

        applyScaleAndFont(scale: UIScale.shared.f, font: CodeLabView.statusFont(scale: UIScale.shared.f))
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func applyTheme(_ theme: Theme) {
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.panelBackground(for: effectiveAppearance).cgColor
            let sepColor = Theme.separatorColor(for: effectiveAppearance).cgColor
            headerSeparator.layer?.backgroundColor = sepColor
            stripSeparator.layer?.backgroundColor = sepColor
        }
        headerTitle.textColor = Theme.secondaryTextColor
        truncationBanner.textColor = Theme.secondaryTextColor
        refreshButton.contentTintColor = Theme.secondaryTextColor
        collapseButton.contentTintColor = Theme.secondaryTextColor
        expandButton.contentTintColor = Theme.secondaryTextColor
    }

    func applyScaleAndFont(scale: CGFloat, font: NSFont) {
        currentScale = max(0.5, scale)
        currentFont = font
        headerTitle.font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        truncationBanner.font = NSFont(descriptor: font.fontDescriptor, size: max(10.5, 11 * currentScale)) ?? font
        let symSize = 12 * currentScale
        refreshButton.image = CodeLabView.symbolImage("arrow.clockwise", size: symSize, description: L("重新整理檔案清單"))
        collapseButton.image = CodeLabView.symbolImage("sidebar.left", size: symSize, description: L("收合檔案欄"))
        expandButton.image = CodeLabView.symbolImage("sidebar.left", size: symSize, description: L("展開檔案欄"))
        outlineView.indentationPerLevel = (12 * currentScale).rounded()
        suppressFolderTracking = true
        outlineView.reloadData()
        for folderNode in folderNodes {
            if collapsedFolders.contains(folderNode.name) {
                outlineView.collapseItem(folderNode)
            } else {
                outlineView.expandItem(folderNode)
            }
        }
        suppressFolderTracking = false
        restoreSelectionOnly()
        needsLayout = true
    }

    func setCollapsed(_ collapsed: Bool) {
        isCollapsedMode = collapsed
        headerView.isHidden = collapsed
        scrollView.isHidden = collapsed
        truncationBanner.isHidden = collapsed || !isTruncated
        stripView.isHidden = !collapsed
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if isCollapsedMode {
            stripView.frame = bounds
            let btnSide = min(bounds.width, max(22, (24 * currentScale).rounded()))
            expandButton.frame = NSRect(
                x: ((bounds.width - btnSide) / 2).rounded(),
                y: max(0, bounds.height - btnSide - (4 * currentScale).rounded()),
                width: btnSide,
                height: btnSide
            )
            stripSeparator.frame = NSRect(x: max(0, bounds.width - 1), y: 0, width: 1, height: bounds.height)
            return
        }

        let headerH = max(ceil(28 * currentScale), ceil(18 * currentScale + 10))
        headerView.frame = NSRect(x: 0, y: max(0, bounds.height - headerH), width: bounds.width, height: headerH)
        let btnSide = max(20, (22 * currentScale).rounded())
        let padX: CGFloat = 8
        let gap: CGFloat = 4
        let btnY = ((headerH - btnSide) / 2).rounded()
        collapseButton.frame = NSRect(x: max(0, bounds.width - padX - btnSide), y: btnY, width: btnSide, height: btnSide)
        refreshButton.frame = NSRect(x: max(0, collapseButton.frame.minX - gap - btnSide), y: btnY, width: btnSide, height: btnSide)
        let titleH = min(headerH, ceil((headerTitle.font?.ascender ?? 12) - (headerTitle.font?.descender ?? -3) + 2))
        headerTitle.frame = NSRect(
            x: padX,
            y: ((headerH - titleH) / 2).rounded(),
            width: max(0, refreshButton.frame.minX - padX - gap),
            height: titleH
        )
        headerSeparator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)

        let bannerH: CGFloat = isTruncated ? max(ceil(22 * currentScale), ceil(16 * currentScale + 6)) : 0
        truncationBanner.isHidden = !isTruncated
        if isTruncated {
            truncationBanner.frame = NSRect(x: 8, y: 3, width: max(0, bounds.width - 16), height: max(0, bannerH - 6))
        }
        let scrollH = max(0, bounds.height - headerH - bannerH)
        scrollView.frame = NSRect(x: 0, y: bannerH, width: bounds.width, height: scrollH)
        if let col = outlineView.tableColumns.first {
            col.width = max(40, scrollView.contentSize.width)
        }
    }

    // MARK: - 資料更新與選取同步

    func update(
        tree: CodeLabFileTree,
        currentRelativePath: String?,
        dirty: Bool,
        truncated: Bool,
        sawMoreThanScanCap: Bool = false,
        limit: Int,
        scrollToCurrent: Bool
    ) {
        let prevNorm = currentRelPath.map(CodeLabFileBarModel.normalizedRelativePath)
        let nextNorm = currentRelativePath.map(CodeLabFileBarModel.normalizedRelativePath)
        let fileChanged = prevNorm != nextNorm

        currentRelPath = nextNorm
        currentDirty = dirty
        isTruncated = truncated
        isScanCapExceeded = sawMoreThanScanCap
        truncationLimit = limit
        let notice = CodeLabFileBarModel.truncationNotice(
            truncated: truncated,
            sawMoreThanScanCap: sawMoreThanScanCap,
            limit: limit
        )
        truncationBanner.stringValue = notice
        truncationBanner.toolTip = notice
        truncationBanner.isHidden = isCollapsedMode || !truncated

        var lookup: [String: CodeLabFileBarFileNode] = [:]
        rootFileNodes = tree.rootFiles.map { entry in
            let node = CodeLabFileBarFileNode(entry: entry, parentFolder: nil)
            lookup[entry.relativePath] = node
            return node
        }
        folderNodes = tree.folders.map { group in
            let folderNode = CodeLabFileBarFolderNode(name: group.name)
            folderNode.files = group.files.map { entry -> CodeLabFileBarFileNode in
                let fNode = CodeLabFileBarFileNode(entry: entry, parentFolder: folderNode)
                lookup[entry.relativePath] = fNode
                return fNode
            }
            return folderNode
        }
        fileNodeByNormRel = lookup

        suppressFolderTracking = true
        outlineView.reloadData()
        for folderNode in folderNodes {
            if collapsedFolders.contains(folderNode.name) {
                outlineView.collapseItem(folderNode)
            } else {
                outlineView.expandItem(folderNode)
            }
        }
        suppressFolderTracking = false

        // 切換到新檔案且其父資料夾被收合時自動展開以顯示反白；單純重掃同一檔時保留使用者手動收合狀態
        if scrollToCurrent, fileChanged, let nextNorm, let node = fileNodeByNormRel[nextNorm], let parent = node.parentFolder {
            if !outlineView.isItemExpanded(parent) {
                collapsedFolders.remove(parent.name)
                suppressFolderTracking = true
                outlineView.expandItem(parent)
                suppressFolderTracking = false
            }
        }
        selectFile(relativePath: nextNorm, scrollToVisible: scrollToCurrent)
        needsLayout = true
    }

    func selectFile(relativePath: String?, scrollToVisible: Bool) {
        let norm = relativePath.map(CodeLabFileBarModel.normalizedRelativePath)
        currentRelPath = norm
        guard let norm, let node = fileNodeByNormRel[norm] else {
            outlineView.deselectAll(nil)
            return
        }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else {
            outlineView.deselectAll(nil)
            return
        }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        if scrollToVisible {
            outlineView.scrollRowToVisible(row)
        }
    }

    func restoreSelectionOnly() {
        selectFile(relativePath: currentRelPath, scrollToVisible: false)
    }

    func updateDirtyState(currentRelativePath: String?, dirty: Bool) {
        currentRelPath = currentRelativePath.map(CodeLabFileBarModel.normalizedRelativePath)
        currentDirty = dirty
        let rowCount = outlineView.numberOfRows
        guard rowCount > 0 else { return }
        for row in 0..<rowCount {
            guard let node = outlineView.item(atRow: row) as? CodeLabFileBarFileNode,
                  let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? CodeLabFileBarRowCellView else {
                continue
            }
            let isCur = currentRelPath != nil && CodeLabFileBarModel.isSameRelativePath(node.entry.relativePath, currentRelPath!)
            cell.titleField.stringValue = (isCur && currentDirty) ? ("● " + node.entry.name) : node.entry.name
        }
    }

    @discardableResult
    func focusOutlineView() -> Bool {
        guard !isCollapsedMode, let w = window else { return false }
        return w.makeFirstResponder(outlineView)
    }

    // MARK: - 動作

    @objc private func clickToggle() {
        onToggleCollapse?()
    }

    @objc private func clickRefresh() {
        onRefresh?()
    }

    @objc private func outlineClicked() {
        let row = outlineView.clickedRow
        guard row >= 0, let item = outlineView.item(atRow: row) else {
            restoreSelectionOnly()
            return
        }
        if let folder = item as? CodeLabFileBarFolderNode {
            if outlineView.isItemExpanded(folder) {
                outlineView.collapseItem(folder)
            } else {
                outlineView.expandItem(folder)
            }
            restoreSelectionOnly()
            return
        }
        if let fileNode = item as? CodeLabFileBarFileNode {
            onSelectFile?(fileNode.entry.relativePath)
        }
    }

    private func activateSelectedRow() {
        let row = outlineView.selectedRow
        guard row >= 0, let fileNode = outlineView.item(atRow: row) as? CodeLabFileBarFileNode else { return }
        onSelectFile?(fileNode.entry.relativePath)
    }

    // MARK: - 測試用檢查與模擬介面（讀取真實 outlineView UI 列）

    /// 從 NSOutlineView 目前實際渲染出的資料列逐列讀取相對路徑（非直接讀 sourceFiles）。
    func renderedFilePaths() -> [String] {
        var out: [String] = []
        let count = outlineView.numberOfRows
        for row in 0..<count {
            if let fileNode = outlineView.item(atRow: row) as? CodeLabFileBarFileNode {
                out.append(fileNode.entry.relativePath)
            }
        }
        return out
    }

    func renderedRowSummaries() -> [[String: Any]] {
        var out: [[String: Any]] = []
        let count = outlineView.numberOfRows
        for row in 0..<count {
            guard let item = outlineView.item(atRow: row) else { continue }
            if let folder = item as? CodeLabFileBarFolderNode {
                out.append([
                    "row": row,
                    "kind": "folder",
                    "name": folder.name,
                    "expanded": outlineView.isItemExpanded(folder),
                ])
            } else if let fileNode = item as? CodeLabFileBarFileNode {
                out.append([
                    "row": row,
                    "kind": "file",
                    "name": fileNode.entry.name,
                    "relativePath": fileNode.entry.relativePath,
                    "folder": fileNode.entry.folder.map { $0 as Any } ?? NSNull(),
                ])
            }
        }
        return out
    }

    var selectedRowIndex: Int { outlineView.selectedRow }

    var selectedRelativePath: String? {
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? CodeLabFileBarFileNode else { return nil }
        return node.entry.relativePath
    }

    var collapsedFolderNames: [String] { collapsedFolders.sorted() }
    var isTruncationBannerVisible: Bool { !isCollapsedMode && isTruncated && !truncationBanner.isHidden }
    var truncationNoticeText: String { truncationBanner.stringValue }

    /// 測試掛鉤前置：模擬真實點擊檔案欄列時 AppKit 先把第一回應者移到 outlineView 並反白該列。
    func prepareSimulatedClick(relativePath: String) {
        if !isCollapsedMode {
            window?.makeFirstResponder(outlineView)
        }
        let norm = CodeLabFileBarModel.normalizedRelativePath(relativePath)
        if let node = fileNodeByNormRel[norm] {
            let row = outlineView.row(forItem: node)
            if row >= 0 {
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        }
    }

    /// 測試掛鉤：模擬使用者點選檔案欄列（先讓 outlineView 成為第一回應者並反白該列，再走正式 onSelectFile）。
    func simulateClickFile(relativePath: String) {
        let norm = CodeLabFileBarModel.normalizedRelativePath(relativePath)
        prepareSimulatedClick(relativePath: norm)
        onSelectFile?(norm)
    }

    @discardableResult
    func simulateToggleFolder(named name: String) -> Bool {
        let norm = CodeLabFileBarModel.normalizedRelativePath(name)
        guard let folder = folderNodes.first(where: { $0.name == norm }) else { return false }
        if outlineView.isItemExpanded(folder) {
            outlineView.collapseItem(folder)
        } else {
            outlineView.expandItem(folder)
        }
        return true
    }

    // MARK: - NSOutlineViewDataSource & NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil {
            return rootFileNodes.count + folderNodes.count
        }
        if let folder = item as? CodeLabFileBarFolderNode {
            return folder.files.count
        }
        return 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil {
            if index < rootFileNodes.count {
                return rootFileNodes[index]
            }
            return folderNodes[index - rootFileNodes.count]
        }
        let folder = item as! CodeLabFileBarFolderNode
        return folder.files[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is CodeLabFileBarFolderNode
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is CodeLabFileBarFileNode
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        let lineH = ceil(currentFont.ascender - currentFont.descender + currentFont.leading)
        return max(ceil(22 * currentScale), ceil(lineH + 6 * currentScale))
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("CodeLabFileBarCell")
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? CodeLabFileBarRowCellView) ?? {
            let v = CodeLabFileBarRowCellView(frame: .zero)
            v.identifier = id
            return v
        }()
        cell.scale = currentScale

        if let folder = item as? CodeLabFileBarFolderNode {
            cell.iconView.image = CodeLabView.symbolImage("folder", size: 12 * currentScale, description: folder.name)
            cell.iconView.contentTintColor = Theme.secondaryTextColor
            cell.titleField.font = NSFontManager.shared.convert(currentFont, toHaveTrait: .boldFontMask)
            cell.titleField.textColor = Theme.secondaryTextColor
            cell.titleField.stringValue = folder.name
            cell.toolTip = folder.name
        } else if let fileNode = item as? CodeLabFileBarFileNode {
            let ext = (fileNode.entry.name as NSString).pathExtension.lowercased()
            let sym = ["cpp", "cc", "cxx", "c", "h", "hpp", "py"].contains(ext)
                ? "chevron.left.forwardslash.chevron.right"
                : "doc.text"
            let isCur = currentRelPath != nil && CodeLabFileBarModel.isSameRelativePath(fileNode.entry.relativePath, currentRelPath!)
            cell.iconView.image = CodeLabView.symbolImage(sym, size: 11.5 * currentScale, description: fileNode.entry.name)
            cell.iconView.contentTintColor = Theme.secondaryTextColor
            cell.titleField.font = currentFont
            cell.titleField.textColor = .labelColor
            cell.titleField.stringValue = (isCur && currentDirty) ? ("● " + fileNode.entry.name) : fileNode.entry.name
            cell.toolTip = fileNode.entry.relativePath
        }
        cell.needsLayout = true
        return cell
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !suppressFolderTracking, let folder = notification.userInfo?["NSObject"] as? CodeLabFileBarFolderNode else { return }
        collapsedFolders.insert(folder.name)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !suppressFolderTracking, let folder = notification.userInfo?["NSObject"] as? CodeLabFileBarFolderNode else { return }
        collapsedFolders.remove(folder.name)
        restoreSelectionOnly()
    }

    // MARK: - 拖曳設範例（NSOutlineViewDataSource 拖曳來源，只寫自訂內部型別）

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let fileNode = item as? CodeLabFileBarFileNode else { return nil }
        return CodeLabDragRef.makePasteboardItem(relativePath: fileNode.entry.relativePath)
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        draggingSession session: NSDraggingSession,
        willBeginAt screenPoint: NSPoint,
        forItems draggedItems: [Any]
    ) {
        guard let fileNode = draggedItems.compactMap({ $0 as? CodeLabFileBarFileNode }).first else { return }
        onDragBegan?(fileNode.entry.relativePath)
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        draggingSession session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        handleOutlineDragEnded(operation: operation)
    }

    /// 真實 draggingSession endedAt 與測試掛鉤共用的拖曳結束路徑：還原檔案欄反白並通知宿主結束拖曳。
    func handleOutlineDragEnded(operation: NSDragOperation) {
        restoreSelectionOnly()
        onDragEnded?(operation)
    }

    /// 測試用：回傳指定列的 pasteboardWriter（走與真實拖曳相同的 NSOutlineViewDataSource 路徑）。
    func pasteboardWriterForRow(_ row: Int) -> NSPasteboardWriting? {
        guard row >= 0, row < outlineView.numberOfRows, let item = outlineView.item(atRow: row) else { return nil }
        return self.outlineView(outlineView, pasteboardWriterForItem: item)
    }
}

// MARK: - ②c 拖曳設範例：自訂 Pasteboard 型別、幾何純邏輯、原生覆蓋層與生命週期控制器

enum CodeLabDragRef {
    /// 內部專屬拖曳型別：嚴禁寫入 .fileURL / .string，避免 WKWebView 或其他 App 當成檔案導覽或插入文字。
    static let pasteboardType = NSPasteboard.PasteboardType("com.codenv.codelab.fileref")

    static func makePasteboardItem(relativePath: String) -> NSPasteboardItem {
        let norm = CodeLabFileBarModel.normalizedRelativePath(relativePath)
        let item = NSPasteboardItem()
        _ = item.setString(norm, forType: pasteboardType)
        return item
    }

    static func extractRelativePath(from pasteboard: NSPasteboard) -> String? {
        guard let raw = pasteboard.string(forType: pasteboardType) else { return nil }
        return sanitizedRelativePath(raw)
    }

    static func sanitizedRelativePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(""), !parts.contains("."), !parts.contains("..") else { return nil }
        return CodeLabFileBarModel.normalizedRelativePath(trimmed)
    }

    /// 放置區覆蓋層在 CodeLabView 內的 frame：位於 split 左側（範例欄將出現處），寬約 split 寬的 40%（不超過 split）、高度同 split。
    static func computeDropOverlayFrame(splitFrame: NSRect) -> NSRect {
        guard splitFrame.width > 0, splitFrame.height > 0 else { return .zero }
        let width = max(0, min(splitFrame.width, (splitFrame.width * 0.4).rounded()))
        return NSRect(x: splitFrame.minX, y: splitFrame.minY, width: width, height: splitFrame.height)
    }

    /// 判斷是否允許顯示拖曳放置區與接受放置：必須已有開啟檔案，且不在 swap 執行畫面（showingRun）。
    static func canShowDropOverlay(hasCurrentFile: Bool, showingRun: Bool) -> Bool {
        hasCurrentFile && !showingRun
    }

    /// 檢查 web (WKWebView) 或宿主視圖是否誤註冊了自訂拖曳型別。
    static func hasForbiddenDraggedType(
        webTypes: [NSPasteboard.PasteboardType],
        hostTypes: [NSPasteboard.PasteboardType]
    ) -> Bool {
        webTypes.contains(pasteboardType) || hostTypes.contains(pasteboardType)
    }
}

/// 拖曳進行中才顯示的原生 AppKit 放置區覆蓋層：只接受 CodeLabDragRef.pasteboardType，隱藏時不攔截任何滑鼠事件。
final class CodeLabDragRefOverlayView: NSView {
    var onDropRelativePath: ((String) -> Bool)?
    var onDetachedFromWindow: (() -> Void)?

    private(set) var isDragHovered = false
    private let label = NSTextField(labelWithString: L("放開以設為對照範例"))
    private var currentScale: CGFloat = 1.0
    private var currentFont: NSFont = CodeLabView.statusFont(scale: 1.0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        setAccessibilityIdentifier("codelab.dragref.overlay")
        registerForDraggedTypes([CodeLabDragRef.pasteboardType])

        label.alignment = .center
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.isSelectable = false
        label.drawsBackground = false
        addSubview(label)

        applyScaleAndFont(scale: UIScale.shared.f, font: CodeLabView.statusFont(scale: UIScale.shared.f))
        updateColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.001 else { return nil }
        return frame.contains(point) ? self : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
        needsDisplay = true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            hideOverlay()
            onDetachedFromWindow?()
        }
    }

    func applyTheme(_ theme: Theme) {
        updateColors()
        needsDisplay = true
    }

    func applyScaleAndFont(scale: CGFloat, font: NSFont) {
        currentScale = max(0.5, scale)
        currentFont = font
        let size = max(12, (13.5 * currentScale).rounded())
        label.font = NSFont(descriptor: font.fontDescriptor, size: size)
            .map { NSFontManager.shared.convert($0, toHaveTrait: .boldFontMask) }
            ?? NSFont.systemFont(ofSize: size, weight: .semibold)
        needsLayout = true
    }

    private func updateColors() {
        label.textColor = isDragHovered ? NSColor.controlAccentColor : NSColor.labelColor
    }

    func showOverlay() {
        isDragHovered = false
        isHidden = false
        updateColors()
        needsLayout = true
        needsDisplay = true
    }

    func hideOverlay() {
        isDragHovered = false
        if !isHidden {
            isHidden = true
        }
        updateColors()
        needsDisplay = false
    }

    private func setDragHovered(_ hovered: Bool) {
        guard isDragHovered != hovered else { return }
        isDragHovered = hovered
        updateColors()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 12
        let textW = max(0, bounds.width - padX * 2)
        let fittingH = max(24, ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(40, textW), height: 200)).height ?? 24))
        let textH = min(bounds.height, fittingH)
        label.frame = NSRect(
            x: padX,
            y: ((bounds.height - textH) / 2).rounded(),
            width: textW,
            height: textH
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden, bounds.width > 2, bounds.height > 2 else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let inset = min(8, bounds.width * 0.08, bounds.height * 0.08)
            let rect = bounds.insetBy(dx: inset, dy: inset)
            let radius: CGFloat = 10
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            let fillAlpha: CGFloat = isDragHovered ? 0.24 : 0.12
            let strokeAlpha: CGFloat = isDragHovered ? 0.90 : 0.55
            NSColor.controlAccentColor.withAlphaComponent(fillAlpha).setFill()
            path.fill()
            NSColor.controlAccentColor.withAlphaComponent(strokeAlpha).setStroke()
            path.lineWidth = isDragHovered ? 2.5 : 1.5
            if !isDragHovered {
                var dash: [CGFloat] = [6, 4]
                path.setLineDash(&dash, count: dash.count, phase: 0)
            }
            path.stroke()
        }
    }

    // MARK: - NSDraggingDestination（核心邏輯拆出方便單測直接以 NSPasteboard 驗證）

    @discardableResult
    func evaluateDragEntered(pasteboard: NSPasteboard) -> NSDragOperation {
        guard !isHidden, CodeLabDragRef.extractRelativePath(from: pasteboard) != nil else {
            return []
        }
        setDragHovered(true)
        return .copy
    }

    @discardableResult
    func evaluateDragUpdated(pasteboard: NSPasteboard) -> NSDragOperation {
        guard !isHidden, CodeLabDragRef.extractRelativePath(from: pasteboard) != nil else {
            setDragHovered(false)
            return []
        }
        if !isDragHovered { setDragHovered(true) }
        return .copy
    }

    func evaluateDragExited() {
        setDragHovered(false)
    }

    func evaluatePrepareForDrag(pasteboard: NSPasteboard) -> Bool {
        !isHidden && CodeLabDragRef.extractRelativePath(from: pasteboard) != nil
    }

    @discardableResult
    func evaluatePerformDrag(pasteboard: NSPasteboard) -> Bool {
        setDragHovered(false)
        guard !isHidden, let rel = CodeLabDragRef.extractRelativePath(from: pasteboard) else {
            return false
        }
        return onDropRelativePath?(rel) ?? false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        evaluateDragEntered(pasteboard: sender.draggingPasteboard)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        evaluateDragUpdated(pasteboard: sender.draggingPasteboard)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        evaluateDragExited()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        evaluateDragExited()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        evaluatePrepareForDrag(pasteboard: sender.draggingPasteboard)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        evaluatePerformDrag(pasteboard: sender.draggingPasteboard)
    }
}

/// 拖曳設範例的生命週期與放置協調器：綁定單一 CodeLabView 實例，不走全域通知蓋別格。
final class CodeLabDragRefController {
    let directory: String
    let overlay: CodeLabDragRefOverlayView

    private let hasCurrentFile: () -> Bool
    private let isShowingRun: () -> Bool
    private let isAppActive: () -> Bool
    private let isFocusInsideHost: () -> Bool
    private let openRefAtPath: (String) -> Bool
    private let focusEditor: () -> Void
    private let onInvalidWorkspacePath: (() -> Void)?
    private let onDragFinished: (() -> Void)?

    private(set) var isDragging = false
    private(set) var sourceRelativePath: String?

    init(
        directory: String,
        overlay: CodeLabDragRefOverlayView,
        hasCurrentFile: @escaping () -> Bool,
        isShowingRun: @escaping () -> Bool,
        isAppActive: @escaping () -> Bool = { true },
        isFocusInsideHost: @escaping () -> Bool,
        openRefAtPath: @escaping (String) -> Bool,
        focusEditor: @escaping () -> Void,
        onInvalidWorkspacePath: (() -> Void)? = nil,
        onDragFinished: (() -> Void)? = nil
    ) {
        self.directory = directory
        self.overlay = overlay
        self.hasCurrentFile = hasCurrentFile
        self.isShowingRun = isShowingRun
        self.isAppActive = isAppActive
        self.isFocusInsideHost = isFocusInsideHost
        self.openRefAtPath = openRefAtPath
        self.focusEditor = focusEditor
        self.onInvalidWorkspacePath = onInvalidWorkspacePath
        self.onDragFinished = onDragFinished

        overlay.onDropRelativePath = { [weak self] rel in
            self?.handleDrop(relativePath: rel) ?? false
        }
        overlay.onDetachedFromWindow = { [weak self] in
            self?.handleWillLeaveWindow()
        }
    }

    func updateOverlayFrame(splitFrame: NSRect) {
        overlay.frame = CodeLabDragRef.computeDropOverlayFrame(splitFrame: splitFrame)
    }

    func handleDragBegan(relativePath: String, splitFrame: NSRect) {
        guard CodeLabDragRef.canShowDropOverlay(hasCurrentFile: hasCurrentFile(), showingRun: isShowingRun()) else {
            hideOverlay()
            return
        }
        guard let sanitized = CodeLabDragRef.sanitizedRelativePath(relativePath) else {
            hideOverlay()
            return
        }
        isDragging = true
        sourceRelativePath = sanitized
        updateOverlayFrame(splitFrame: splitFrame)
        overlay.showOverlay()
    }

    private func finishDrag(
        alwaysNotify: Bool,
        restoreFocus: Bool,
        focusWasInHost: Bool? = nil,
        allowFocusWhenNotDragging: Bool = false
    ) {
        let wasDragging = isDragging
        let focusInHost = focusWasInHost ?? isFocusInsideHost()
        hideOverlay()
        if alwaysNotify || wasDragging {
            onDragFinished?()
        }
        if restoreFocus,
           wasDragging || allowFocusWhenNotDragging,
           isAppActive(),
           !isShowingRun(),
           hasCurrentFile(),
           focusInHost {
            focusEditor()
        }
    }

    func handleDragEnded() {
        finishDrag(alwaysNotify: true, restoreFocus: true)
    }

    func handleResignActive() {
        finishDrag(alwaysNotify: false, restoreFocus: false)
    }

    func handleWillLeaveWindow() {
        finishDrag(alwaysNotify: false, restoreFocus: false)
    }

    func handleShowingRunChanged(_ showingRun: Bool) {
        if showingRun {
            finishDrag(alwaysNotify: false, restoreFocus: false)
        }
    }

    func handleCurrentFileChanged(_ hasFile: Bool) {
        if !hasFile {
            finishDrag(alwaysNotify: false, restoreFocus: false)
        }
    }

    func hideOverlay() {
        isDragging = false
        sourceRelativePath = nil
        overlay.hideOverlay()
    }

    @discardableResult
    func handleDrop(relativePath: String) -> Bool {
        let focusWasInHost = isFocusInsideHost()
        var dropSucceeded = false
        defer {
            finishDrag(
                alwaysNotify: true,
                restoreFocus: true,
                focusWasInHost: focusWasInHost,
                allowFocusWhenNotDragging: dropSucceeded
            )
        }
        guard CodeLabDragRef.canShowDropOverlay(hasCurrentFile: hasCurrentFile(), showingRun: isShowingRun()) else {
            return false
        }
        guard let sanitized = CodeLabDragRef.sanitizedRelativePath(relativePath) else {
            return false
        }
        let fullPath = (directory as NSString).appendingPathComponent(sanitized)
        guard CodeLabFileBarModel.isInsideWorkspace(fullPath, directory: directory) else {
            onInvalidWorkspacePath?()
            return false
        }
        let ok = openRefAtPath(fullPath)
        dropSucceeded = ok
        return ok
    }
}
