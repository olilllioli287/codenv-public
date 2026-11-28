import Combine
import CoreGraphics
import Foundation

/// F12 額度面板卡片順序與固定欄的純函式：讀寫解析、保留隱藏卡位置、固定欄推導與橫向拖曳插入。
enum UsageCardOrder {
    /// 舊版一維順序鍵（保留不刪，供回退與無固定欄時使用）。
    static let defaultsKey = "usageCardOrder"
    /// 新版固定欄鍵：`{"1".."4": [[key...], ...]}`，每欄由上到下、含隱藏卡。
    static let columnsDefaultsKey = "usageCardColumns.v1"
    static let validColumnCountRange = 1...4

    enum DropTarget: Equatable {
        case before(String)
        case after(String)
        case columnEnd(Int)
        case end
    }

    struct ColumnGeometry: Equatable {
        let index: Int
        let cardMinX: CGFloat
        let cardWidth: CGFloat
        let hitMinX: CGFloat
        let hitMaxX: CGFloat
    }

    static func poolKey(_ pool: UsagePool) -> String {
        "pool:\(pool.rawValue)"
    }

    static func extraKey(_ pool: ExtraKeyPool) -> String {
        "extra:\(pool.name)"
    }

    static let colabKey = "extra:Colab"

    // MARK: - 舊版一維順序讀寫（保留）

    /// 驗證儲存值必須是純字串陣列；損壞或非字串陣列一律視同沒存（回空陣列）。
    static func decodeSavedOrder(_ raw: Any?) -> [String] {
        guard let array = raw as? [Any] else { return [] }
        var seen = Set<String>()
        var out: [String] = []
        for element in array {
            guard let key = element as? String else { return [] }
            if !key.isEmpty, seen.insert(key).inserted {
                out.append(key)
            }
        }
        return out
    }

    static func loadSavedOrder(from defaults: UserDefaults = appDefaults) -> [String] {
        decodeSavedOrder(defaults.object(forKey: defaultsKey))
    }

    static func saveOrder(_ order: [String], to defaults: UserDefaults = appDefaults) {
        defaults.set(order, forKey: defaultsKey)
    }

    /// 讀：已存且目前存在的 key 照存的順序；目前存在但沒存過的排最後、維持預設順序；存了但目前不存在的忽略。
    static func orderedKeys(currentKeys: [String], savedOrder: [String]) -> [String] {
        var uniqueCurrent: [String] = []
        var currentSet = Set<String>()
        for key in currentKeys where !key.isEmpty {
            if currentSet.insert(key).inserted {
                uniqueCurrent.append(key)
            }
        }

        var emitted = Set<String>()
        var result: [String] = []
        result.reserveCapacity(uniqueCurrent.count)

        for key in savedOrder where currentSet.contains(key) {
            if emitted.insert(key).inserted {
                result.append(key)
            }
        }
        for key in uniqueCurrent where !emitted.contains(key) {
            emitted.insert(key)
            result.append(key)
        }
        return result
    }

    /// 寫：以已存陣列為基底，先把新出現的 key 補在最後，再只重排「目前可見的 key」在陣列中佔的位置；
    /// 不可見（暫時隱藏／查不到）的 key 保留原本位置。
    static func mergeOrderForSave(savedOrder: [String], newVisibleOrder: [String]) -> [String] {
        var base: [String] = []
        var baseSet = Set<String>()
        for key in savedOrder where !key.isEmpty {
            if baseSet.insert(key).inserted {
                base.append(key)
            }
        }

        var visible: [String] = []
        var visibleSet = Set<String>()
        for key in newVisibleOrder where !key.isEmpty {
            if visibleSet.insert(key).inserted {
                visible.append(key)
            }
        }

        for key in visible where !baseSet.contains(key) {
            baseSet.insert(key)
            base.append(key)
        }

        var nextVisibleIndex = 0
        for index in base.indices where visibleSet.contains(base[index]) {
            base[index] = visible[nextVisibleIndex]
            nextVisibleIndex += 1
        }
        return base
    }

    /// 把 `sourceKey` 拿掉，插在目標卡前或後；拖到自己或找不到時不動。
    static func move(key sourceKey: String, relativeTo targetKey: String, after: Bool, in visibleOrder: [String]) -> [String] {
        guard sourceKey != targetKey,
              let sourceIndex = visibleOrder.firstIndex(of: sourceKey),
              let originalTargetIndex = visibleOrder.firstIndex(of: targetKey) else {
            return visibleOrder
        }
        var updated = visibleOrder
        let moved = updated.remove(at: sourceIndex)
        let targetIndex = originalTargetIndex - (sourceIndex < originalTargetIndex ? 1 : 0)
        updated.insert(moved, at: targetIndex + (after ? 1 : 0))
        return updated
    }

    /// 套用一維拖曳落點（舊介面保留）。
    static func applyDrop(sourceKey: String, target: DropTarget, in visibleOrder: [String]) -> [String] {
        switch target {
        case .before(let targetKey):
            return move(key: sourceKey, relativeTo: targetKey, after: false, in: visibleOrder)
        case .after(let targetKey):
            return move(key: sourceKey, relativeTo: targetKey, after: true, in: visibleOrder)
        case .columnEnd, .end:
            guard let sourceIndex = visibleOrder.firstIndex(of: sourceKey) else {
                return visibleOrder
            }
            var updated = visibleOrder
            let moved = updated.remove(at: sourceIndex)
            updated.append(moved)
            return updated
        }
    }

    // MARK: - 固定欄讀寫（單一欄數壞資料粒度、跨欄無重複檢查）

    /// 檢查單一欄數的固定欄陣列是否合法：欄數在 1...4、陣列長度等於欄數、所有 key 非空且全欄合計無重複。
    static func validateColumns(_ columns: [[String]], expectedCount: Int) -> Bool {
        guard validColumnCountRange.contains(expectedCount),
              columns.count == expectedCount else {
            return false
        }
        var seen = Set<String>()
        for column in columns {
            for key in column {
                guard !key.isEmpty, seen.insert(key).inserted else {
                    return false
                }
            }
        }
        return true
    }

    /// 解析 `usageCardColumns.v1`：只忽略損壞的那個欄數，其餘合法欄數照常保留。
    static func decodeSavedColumns(_ raw: Any?) -> [Int: [[String]]] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var out: [Int: [[String]]] = [:]
        for (rawKey, rawValue) in dict {
            guard let colCount = Int(rawKey),
                  validColumnCountRange.contains(colCount),
                  String(colCount) == rawKey,
                  let rawCols = rawValue as? [Any],
                  rawCols.count == colCount else {
                continue
            }
            var parsedCols: [[String]] = []
            parsedCols.reserveCapacity(colCount)
            var seen = Set<String>()
            var valid = true
            for rawCol in rawCols {
                guard let rawKeys = rawCol as? [Any] else {
                    valid = false
                    break
                }
                var keys: [String] = []
                keys.reserveCapacity(rawKeys.count)
                for element in rawKeys {
                    guard let key = element as? String,
                          !key.isEmpty,
                          seen.insert(key).inserted else {
                        valid = false
                        break
                    }
                    keys.append(key)
                }
                if !valid { break }
                parsedCols.append(keys)
            }
            if valid {
                out[colCount] = parsedCols
            }
        }
        return out
    }

    static func loadSavedColumns(from defaults: UserDefaults = appDefaults) -> [Int: [[String]]] {
        decodeSavedColumns(defaults.object(forKey: columnsDefaultsKey))
    }

    /// 每次寫前先重讀 defaults，只改目前欄數那一份；寫前檢查全部欄合計無重複 key，有重複就不寫並記一行 log。
    @discardableResult
    static func saveColumns(
        _ columns: [[String]],
        forColumnCount columnCount: Int,
        to defaults: UserDefaults = appDefaults
    ) -> Bool {
        guard validateColumns(columns, expectedCount: columnCount) else {
            NSLog("codenv usage：拒絕寫入固定欄（欄數 %d 有重複 key 或格式不符）", columnCount)
            return false
        }
        var rawDict = (defaults.object(forKey: columnsDefaultsKey) as? [String: Any]) ?? [:]
        rawDict[String(columnCount)] = columns
        defaults.set(rawDict, forKey: columnsDefaultsKey)
        return true
    }

    static func encodedColumnsPayload(_ columnsByCount: [Int: [[String]]]) -> [String: [[String]]] {
        var out: [String: [[String]]] = [:]
        for (colCount, cols) in columnsByCount {
            out[String(colCount)] = cols
        }
        return out
    }

    // MARK: - 固定欄排版、推導、拍照與隱藏卡保留

    private static func safeHeight(_ raw: CGFloat?) -> CGFloat {
        guard let h = raw, h.isFinite, h > 0 else { return 0 }
        return h
    }

    private static func columnMasonryBottom(
        keys: [String],
        visibleSet: Set<String>,
        cardHeights: [String: CGFloat],
        gap: CGFloat
    ) -> CGFloat {
        let effectiveGap: CGFloat = (gap.isFinite && gap > 0) ? gap : 0.001
        var bottom: CGFloat = 0
        for key in keys where visibleSet.contains(key) {
            bottom += safeHeight(cardHeights[key]) + effectiveGap
        }
        return bottom
    }

    private static func shortestColumnIndex(_ bottoms: [CGFloat]) -> Int {
        guard !bottoms.isEmpty else { return 0 }
        var bestIdx = 0
        var bestVal = bottoms[0]
        for i in 1..<bottoms.count {
            if bottoms[i] < bestVal {
                bestVal = bottoms[i]
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// 瀑布流排版純函式：依 `orderedVisibleKeys` 逐張放入當下最矮欄（平手取最左）。
    static func masonryColumns(
        columnCount: Int,
        orderedVisibleKeys: [String],
        cardHeights: [String: CGFloat],
        gap: CGFloat = 12
    ) -> [[String]] {
        let count = max(1, min(4, columnCount))
        let effectiveGap: CGFloat = (gap.isFinite && gap > 0) ? gap : 0.001
        var cols = Array(repeating: [String](), count: count)
        var bottoms = Array(repeating: CGFloat.zero, count: count)
        for key in orderedVisibleKeys {
            let col = shortestColumnIndex(bottoms)
            cols[col].append(key)
            bottoms[col] += safeHeight(cardHeights[key]) + effectiveGap
        }
        return cols
    }

    /// 把 `fullOrder` 裡的隱藏卡（不在 `visibleColumns` 內）插回「它在舊清單裡前一張可見卡」所在欄、緊接其後；
    /// 前面沒有可見卡時插在第 1 欄最上方並維持相對順序。
    static func insertHiddenKeys(_ fullOrder: [String], into visibleColumns: [[String]]) -> [[String]] {
        guard !visibleColumns.isEmpty else { return visibleColumns }
        var full = visibleColumns
        var visibleSet = Set<String>()
        for col in visibleColumns {
            for key in col { visibleSet.insert(key) }
        }
        var seen = visibleSet
        var lastAnchorCol = 0
        var lastAnchorKey: String? = nil
        var leadingHiddenCount = 0

        for key in fullOrder where !key.isEmpty {
            if visibleSet.contains(key) {
                for c in full.indices {
                    if full[c].contains(key) {
                        lastAnchorCol = c
                        lastAnchorKey = key
                        break
                    }
                }
            } else if seen.insert(key).inserted {
                if let anchor = lastAnchorKey,
                   let idx = full[lastAnchorCol].firstIndex(of: anchor) {
                    full[lastAnchorCol].insert(key, at: idx + 1)
                    lastAnchorKey = key
                } else {
                    full[0].insert(key, at: leadingHiddenCount)
                    leadingHiddenCount += 1
                    lastAnchorCol = 0
                    lastAnchorKey = key
                }
            }
        }
        return full
    }

    /// 找出最接近 `targetCount` 的已存欄數（距離平手時取較大欄數）。
    static func closestSavedColumnCount(
        for targetCount: Int,
        in savedColumnsByCount: [Int: [[String]]]
    ) -> Int? {
        savedColumnsByCount.keys.min { a, b in
            let da = abs(a - targetCount)
            let db = abs(b - targetCount)
            if da != db { return da < db }
            return a > b
        }
    }

    private static func appendNewVisibleKeys(
        _ uniqueVisible: [String],
        to columns: inout [[String]],
        visibleSet: Set<String>,
        cardHeights: [String: CGFloat],
        gap: CGFloat
    ) {
        let effectiveGap: CGFloat = (gap.isFinite && gap > 0) ? gap : 0.001
        var existing = Set<String>()
        for col in columns {
            for key in col { existing.insert(key) }
        }
        var bottoms = columns.map {
            columnMasonryBottom(keys: $0, visibleSet: visibleSet, cardHeights: cardHeights, gap: gap)
        }
        for key in uniqueVisible where !existing.contains(key) {
            existing.insert(key)
            let col = shortestColumnIndex(bottoms)
            columns[col].append(key)
            bottoms[col] += safeHeight(cardHeights[key]) + effectiveGap
        }
    }

    /// 計算指定欄數下的完整欄清單（含隱藏卡與新卡落點）：
    /// 1. 該欄數已存過 → 沿用已存完整欄清單，新卡補到當下最矮欄（平手最左）。
    /// 2. 該欄數沒存過但其他欄數存過 → 從最接近欄數推導（變少：多出的欄整欄接最矮欄底；變多：逐欄攤平後瀑布流並保留隱藏卡）。
    /// 3. 全部欄數都沒存過 → 依舊 `usageCardOrder`＋瀑布流，並保留舊清單裡的隱藏卡。
    static func snapshotFullColumns(
        columnCount: Int,
        visibleKeys: [String],
        cardHeights: [String: CGFloat] = [:],
        gap: CGFloat = 12,
        savedColumnsByCount: [Int: [[String]]],
        legacySavedOrder: [String]
    ) -> [[String]] {
        let count = max(1, min(4, columnCount))
        var uniqueVisible: [String] = []
        var visibleSet = Set<String>()
        for key in visibleKeys where !key.isEmpty {
            if visibleSet.insert(key).inserted {
                uniqueVisible.append(key)
            }
        }

        if let saved = savedColumnsByCount[count], validateColumns(saved, expectedCount: count) {
            var full = saved
            appendNewVisibleKeys(uniqueVisible, to: &full, visibleSet: visibleSet, cardHeights: cardHeights, gap: gap)
            return full
        }

        if let sourceCount = closestSavedColumnCount(for: count, in: savedColumnsByCount),
           let sourceCols = savedColumnsByCount[sourceCount],
           validateColumns(sourceCols, expectedCount: sourceCount) {
            if count < sourceCount {
                var full = Array(sourceCols.prefix(count))
                var bottoms = full.map {
                    columnMasonryBottom(keys: $0, visibleSet: visibleSet, cardHeights: cardHeights, gap: gap)
                }
                for extraCol in sourceCols[count..<sourceCount] {
                    let dst = shortestColumnIndex(bottoms)
                    full[dst].append(contentsOf: extraCol)
                    bottoms[dst] += columnMasonryBottom(keys: extraCol, visibleSet: visibleSet, cardHeights: cardHeights, gap: gap)
                }
                appendNewVisibleKeys(uniqueVisible, to: &full, visibleSet: visibleSet, cardHeights: cardHeights, gap: gap)
                return full
            } else {
                let flattened = sourceCols.flatMap { $0 }
                let orderedVisible = orderedKeys(currentKeys: uniqueVisible, savedOrder: flattened)
                let visCols = masonryColumns(columnCount: count, orderedVisibleKeys: orderedVisible, cardHeights: cardHeights, gap: gap)
                return insertHiddenKeys(flattened, into: visCols)
            }
        }

        let orderedVisible = orderedKeys(currentKeys: uniqueVisible, savedOrder: legacySavedOrder)
        let visCols = masonryColumns(columnCount: count, orderedVisibleKeys: orderedVisible, cardHeights: cardHeights, gap: gap)
        return insertHiddenKeys(legacySavedOrder, into: visCols)
    }

    /// 計算指定欄數下實際顯示的各欄可見卡清單（過濾掉隱藏卡）。
    static func resolveVisibleColumns(
        columnCount: Int,
        visibleKeys: [String],
        cardHeights: [String: CGFloat] = [:],
        gap: CGFloat = 12,
        savedColumnsByCount: [Int: [[String]]],
        legacySavedOrder: [String]
    ) -> [[String]] {
        let visibleSet = Set(visibleKeys.filter { !$0.isEmpty })
        let full = snapshotFullColumns(
            columnCount: columnCount,
            visibleKeys: visibleKeys,
            cardHeights: cardHeights,
            gap: gap,
            savedColumnsByCount: savedColumnsByCount,
            legacySavedOrder: legacySavedOrder
        )
        return full.map { col in col.filter { visibleSet.contains($0) } }
    }

    // MARK: - 固定欄移動與無效落點判定

    /// 在完整欄清單（含隱藏卡）中執行移動：從原欄拿掉 `sourceKey`，插到目標欄的目標位置；隱藏卡原位不動。
    static func applyColumnDrop(
        sourceKey: String,
        target: DropTarget,
        in fullColumns: [[String]]
    ) -> [[String]] {
        guard !fullColumns.isEmpty else { return fullColumns }
        var sourceLocation: (col: Int, idx: Int)?
        for c in fullColumns.indices {
            if let idx = fullColumns[c].firstIndex(of: sourceKey) {
                sourceLocation = (c, idx)
                break
            }
        }
        guard let src = sourceLocation else { return fullColumns }

        switch target {
        case .before(let targetKey), .after(let targetKey):
            guard targetKey != sourceKey else { return fullColumns }
            var updated = fullColumns
            let moved = updated[src.col].remove(at: src.idx)
            var dstLocation: (col: Int, idx: Int)?
            for c in updated.indices {
                if let idx = updated[c].firstIndex(of: targetKey) {
                    dstLocation = (c, idx)
                    break
                }
            }
            guard let dst = dstLocation else { return fullColumns }
            let insertAt = (target == .after(targetKey)) ? (dst.idx + 1) : dst.idx
            updated[dst.col].insert(moved, at: insertAt)
            return updated

        case .columnEnd(let targetCol):
            guard targetCol >= 0, targetCol < fullColumns.count else { return fullColumns }
            var updated = fullColumns
            let moved = updated[src.col].remove(at: src.idx)
            updated[targetCol].append(moved)
            return updated

        case .end:
            var updated = fullColumns
            let moved = updated[src.col].remove(at: src.idx)
            updated[updated.count - 1].append(moved)
            return updated
        }
    }

    /// 判斷放開後可見位置是否完全不變（拖到自己、自己正上方／正下方縫隙、或已在該欄最底又拖到同欄底）。
    static func isNoOpColumnDrop(
        sourceKey: String,
        target: DropTarget,
        visibleColumns: [[String]]
    ) -> Bool {
        let nextVisible = applyColumnDrop(sourceKey: sourceKey, target: target, in: visibleColumns)
        return nextVisible == visibleColumns
    }

    // MARK: - 固定欄落點計算與橫向插入線

    /// 由排版明確算出的各欄 x 幾何範圍（欄區間＝欄寬＋右側半個間距，最右欄延伸到面板右緣）。
    static func columnGeometries(
        columnCount: Int,
        cardWidth: CGFloat,
        gap: CGFloat,
        gridWidth: CGFloat
    ) -> [ColumnGeometry] {
        let count = max(1, min(4, columnCount))
        guard cardWidth.isFinite, cardWidth > 0,
              gridWidth.isFinite, gridWidth > 0 else {
            return []
        }
        let safeGap = (gap.isFinite && gap >= 0) ? gap : 0
        let halfGap = safeGap / 2
        return (0..<count).map { c in
            let cardMinX = CGFloat(c) * (cardWidth + safeGap)
            let cardMaxX = cardMinX + cardWidth
            let hitMinX: CGFloat = (c == 0) ? 0 : (cardMinX - halfGap)
            let hitMaxX: CGFloat = (c == count - 1) ? max(gridWidth, cardMaxX) : (cardMaxX + halfGap)
            return ColumnGeometry(
                index: c,
                cardMinX: cardMinX,
                cardWidth: cardWidth,
                hitMinX: hitMinX,
                hitMaxX: hitMaxX
            )
        }
    }

    /// 固定欄落點計算（座標系為 `"usage-card-grid"`）：
    /// 1. 先用 `point.x` 落在哪個 `columnGeometries` 區間決定欄索引（不從 cardFrames 反推）。
    /// 2. 再在該欄內用 `point.y`：
    ///    - 空欄 → `.columnEnd(col)`
    ///    - 最後一張可見卡 maxY 以下（含 bottomMargin）→ `.columnEnd(col)`（不用全畫面 maxBottom、不跨欄）
    ///    - 卡片上半 → `.before(key)`；下半 → `.after(key)`（`useLegacyLeftRightHalf == true` 僅供對照組）
    ///    - 兩卡縫隙 → `.before(下一張)`
    static func dropTarget(
        at point: CGPoint,
        gridSize: CGSize,
        columnGeometries: [ColumnGeometry],
        visibleColumns: [[String]],
        cardFrames: [String: CGRect],
        bottomMargin: CGFloat = 0,
        useLegacyLeftRightHalf: Bool = false
    ) -> DropTarget? {
        guard point.x.isFinite, point.y.isFinite,
              gridSize.width.isFinite, gridSize.height.isFinite,
              gridSize.width > 0, gridSize.height >= 0,
              !columnGeometries.isEmpty else {
            return nil
        }

        let allowedHeight = gridSize.height + max(0, bottomMargin.isFinite ? bottomMargin : 0)
        guard point.x >= 0, point.x <= gridSize.width,
              point.y >= 0, point.y <= allowedHeight else {
            return nil
        }

        var matchedColumn: ColumnGeometry?
        for (idx, col) in columnGeometries.enumerated() {
            let isLast = (idx == columnGeometries.count - 1)
            if point.x >= col.hitMinX && (isLast ? point.x <= col.hitMaxX : point.x < col.hitMaxX) {
                matchedColumn = col
                break
            }
        }
        guard let colGeo = matchedColumn else { return nil }

        let colKeys = colGeo.index < visibleColumns.count ? visibleColumns[colGeo.index] : []
        let colCards: [(key: String, frame: CGRect)] = colKeys.compactMap { key in
            guard let frame = cardFrames[key], frame.width > 0, frame.height > 0 else { return nil }
            return (key, frame)
        }.sorted { $0.frame.minY < $1.frame.minY }

        guard !colCards.isEmpty else {
            return .columnEnd(colGeo.index)
        }

        if point.y > colCards.last!.frame.maxY {
            return .columnEnd(colGeo.index)
        }

        if point.y < colCards[0].frame.minY {
            return .before(colCards[0].key)
        }

        for i in colCards.indices {
            let card = colCards[i]
            if point.y >= card.frame.minY && point.y <= card.frame.maxY {
                if useLegacyLeftRightHalf && columnGeometries.count > 1 {
                    return point.x >= card.frame.midX ? .after(card.key) : .before(card.key)
                }
                return point.y >= card.frame.midY ? .after(card.key) : .before(card.key)
            }
            if i + 1 < colCards.count {
                let nextCard = colCards[i + 1]
                if point.y > card.frame.maxY && point.y < nextCard.frame.minY {
                    return .before(nextCard.key)
                }
            }
        }

        return .columnEnd(colGeo.index)
    }

    /// 計算橫向插入線 frame（高 3pt ≤ 4pt，寬＝卡寬／空欄＝欄寬）：
    /// - 兩卡之間＝縫隙正中
    /// - 欄頂第一張之前＝第一張 minY 上方半個間距
    /// - 欄底＝最後一張 maxY 下方半個間距
    /// - 空欄＝欄頂（y＝0）
    /// - 若放開後位置不變（拖到自己、正上方或正下方縫隙等）→ 回傳 `nil` 不顯示插入線。
    static func insertionIndicator(
        for target: DropTarget?,
        activeKey: String,
        columnGeometries: [ColumnGeometry],
        visibleColumns: [[String]],
        cardFrames: [String: CGRect],
        gap: CGFloat
    ) -> CGRect? {
        guard let target else { return nil }
        guard !isNoOpColumnDrop(sourceKey: activeKey, target: target, visibleColumns: visibleColumns) else {
            return nil
        }

        let lineHeight: CGFloat = 3
        let halfGap = max(0, gap.isFinite ? gap : 0) / 2

        func locateKey(_ key: String) -> (col: Int, row: Int)? {
            for c in visibleColumns.indices {
                if let r = visibleColumns[c].firstIndex(of: key) {
                    return (c, r)
                }
            }
            return nil
        }

        switch target {
        case .before(let key):
            guard let loc = locateKey(key), let frame = cardFrames[key] else { return nil }
            let centerY: CGFloat
            if loc.row > 0, let prevFrame = cardFrames[visibleColumns[loc.col][loc.row - 1]] {
                centerY = (prevFrame.maxY + frame.minY) / 2
            } else {
                centerY = frame.minY - halfGap
            }
            return CGRect(x: frame.minX, y: centerY - lineHeight / 2, width: frame.width, height: lineHeight)

        case .after(let key):
            guard let loc = locateKey(key), let frame = cardFrames[key] else { return nil }
            let centerY: CGFloat
            if loc.row + 1 < visibleColumns[loc.col].count,
               let nextFrame = cardFrames[visibleColumns[loc.col][loc.row + 1]] {
                centerY = (frame.maxY + nextFrame.minY) / 2
            } else {
                centerY = frame.maxY + halfGap
            }
            return CGRect(x: frame.minX, y: centerY - lineHeight / 2, width: frame.width, height: lineHeight)

        case .columnEnd(let colIdx):
            guard colIdx >= 0, colIdx < columnGeometries.count else { return nil }
            let colGeo = columnGeometries[colIdx]
            let colKeys = colIdx < visibleColumns.count ? visibleColumns[colIdx] : []
            if let lastKey = colKeys.last, let lastFrame = cardFrames[lastKey] {
                let centerY = lastFrame.maxY + halfGap
                return CGRect(x: lastFrame.minX, y: centerY - lineHeight / 2, width: lastFrame.width, height: lineHeight)
            }
            return CGRect(x: colGeo.cardMinX, y: -lineHeight / 2, width: colGeo.cardWidth, height: lineHeight)

        case .end:
            guard !columnGeometries.isEmpty else { return nil }
            return insertionIndicator(
                for: .columnEnd(columnGeometries.count - 1),
                activeKey: activeKey,
                columnGeometries: columnGeometries,
                visibleColumns: visibleColumns,
                cardFrames: cardFrames,
                gap: gap
            )
        }
    }
}

/// F12 面板卡片順序與固定欄的可觀察狀態；手勢放開與 `--usage-panel-move` 共用同一套移動與存檔入口。
final class UsageCardOrderStore: ObservableObject {
    static let shared = UsageCardOrderStore()

    private let defaults: UserDefaults
    @Published private(set) var savedOrder: [String]
    @Published private(set) var savedColumnsByCount: [Int: [[String]]]

    init(defaults: UserDefaults = appDefaults) {
        self.defaults = defaults
        self.savedOrder = UsageCardOrder.loadSavedOrder(from: defaults)
        self.savedColumnsByCount = UsageCardOrder.loadSavedColumns(from: defaults)
    }

    func reload() {
        let latestOrder = UsageCardOrder.loadSavedOrder(from: defaults)
        if latestOrder != savedOrder {
            savedOrder = latestOrder
        }
        let latestCols = UsageCardOrder.loadSavedColumns(from: defaults)
        if latestCols != savedColumnsByCount {
            savedColumnsByCount = latestCols
        }
    }

    func orderedKeys(for currentKeys: [String]) -> [String] {
        UsageCardOrder.orderedKeys(currentKeys: currentKeys, savedOrder: savedOrder)
    }

    func resolveVisibleColumns(
        columnCount: Int,
        visibleKeys: [String],
        cardHeights: [String: CGFloat] = [:],
        gap: CGFloat = 12
    ) -> [[String]] {
        UsageCardOrder.resolveVisibleColumns(
            columnCount: columnCount,
            visibleKeys: visibleKeys,
            cardHeights: cardHeights,
            gap: gap,
            savedColumnsByCount: savedColumnsByCount,
            legacySavedOrder: savedOrder
        )
    }

    /// 唯一共用的固定欄「移動卡片並存檔」函式（拖曳手勢與 `--usage-panel-move` 都走這裡）。
    /// - 第一次在某欄數拖曳：把當前擺法（含隱藏卡）拍成固定欄，再套用移動並只寫回該欄數。
    /// - 放開後可見位置不變：不寫檔、不建固定欄、回傳 `false`。
    /// - 舊 `usageCardOrder` 保留不動。
    @discardableResult
    func moveCardInColumns(
        sourceKey: String,
        target: UsageCardOrder.DropTarget,
        columnCount: Int,
        visibleKeys: [String],
        cardHeights: [String: CGFloat] = [:],
        gap: CGFloat = 12
    ) -> Bool {
        let count = max(1, min(4, columnCount))
        let latestColumnsByCount = UsageCardOrder.loadSavedColumns(from: defaults)
        let latestLegacyOrder = UsageCardOrder.loadSavedOrder(from: defaults)

        let currentFull = UsageCardOrder.snapshotFullColumns(
            columnCount: count,
            visibleKeys: visibleKeys,
            cardHeights: cardHeights,
            gap: gap,
            savedColumnsByCount: latestColumnsByCount,
            legacySavedOrder: latestLegacyOrder
        )
        let visibleSet = Set(visibleKeys.filter { !$0.isEmpty })
        let currentVisible = currentFull.map { col in col.filter { visibleSet.contains($0) } }

        guard !UsageCardOrder.isNoOpColumnDrop(sourceKey: sourceKey, target: target, visibleColumns: currentVisible) else {
            return false
        }

        let nextFull = UsageCardOrder.applyColumnDrop(sourceKey: sourceKey, target: target, in: currentFull)
        guard nextFull != currentFull else { return false }
        guard UsageCardOrder.saveColumns(nextFull, forColumnCount: count, to: defaults) else {
            return false
        }
        savedOrder = latestLegacyOrder
        savedColumnsByCount = UsageCardOrder.loadSavedColumns(from: defaults)
        return true
    }

    /// 舊版一維移動入口（保留供舊單測使用）。
    @discardableResult
    func moveCard(sourceKey: String, target: UsageCardOrder.DropTarget, visibleKeys: [String]) -> Bool {
        let currentVisible = orderedKeys(for: visibleKeys)
        let nextVisible = UsageCardOrder.applyDrop(sourceKey: sourceKey, target: target, in: currentVisible)
        guard nextVisible != currentVisible else { return false }
        let latestSaved = UsageCardOrder.loadSavedOrder(from: defaults)
        let merged = UsageCardOrder.mergeOrderForSave(savedOrder: latestSaved, newVisibleOrder: nextVisible)
        UsageCardOrder.saveOrder(merged, to: defaults)
        savedOrder = merged
        return true
    }

    @discardableResult
    func moveCard(from sourceKey: String, to targetKey: String, visibleKeys: [String]) -> Bool {
        moveCard(sourceKey: sourceKey, target: .before(targetKey), visibleKeys: visibleKeys)
    }
}
