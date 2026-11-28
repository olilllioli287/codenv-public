import Foundation
import Darwin

/// 與 ChatSession 一樣由主執行緒同步呼叫。先落盤才交給後端，回送 UUID 才逐則刪除。
final class OutboxPersistence {
    struct Image: Codable {
        let path: String
        let mediaType: String
        let no: Int?
        let edited: Bool?
    }
    struct Record: Codable {
        let id: String
        var text: String
        var wireText: String
        var quotes: [MessageQuote]
        let filePaths: [String]
        let images: [Image]
        // 只比對送出後新增的紀錄，舊的同文訊息不能拿來確認這次送出。
        var transcriptOffsets: [String: UInt64]
        // 寫入時間：超過 plaintextTTL 就只留遮罩版（07-30）。舊檔沒有這欄 → 當成已過期。
        var createdAt: Date? = nil
        // 總指揮派工帳本擴充（舊檔無此欄時均為 nil，視為一般使用者寄件匣）
        var isCommanderDispatch: Bool? = nil
        var assignerID: UUID? = nil
        var waitMode: Bool? = nil
        var scrubbedAt: Date? = nil
    }

    /// outbox 明文（「仍要送出」才會有）最多留這麼久，之後只留遮罩版（跟非 Claude 引擎寫進 jsonl 的規則相同）
    static let plaintextTTL: TimeInterval = 24 * 3600
    /// 測試用：--outbox-ttl 秒數 可縮短
    static var ttl: TimeInterval = {
        let a = CommandLine.arguments
        if let i = a.firstIndex(of: "--outbox-ttl"), i + 1 < a.count, let v = TimeInterval(a[i + 1]) { return v }
        return plaintextTTL
    }()
    static func masked(_ s: String) -> String { KeyScan.redact(s, strongOnly: true) }

    /// 紀錄是否已逾明文保存期限或已經遮罩（兩者皆禁止原樣重送派工）。
    static func isExpired(_ record: Record, now: Date = Date(), ttl: TimeInterval = OutboxPersistence.ttl) -> Bool {
        if record.scrubbedAt != nil { return true }
        guard let created = record.createdAt else { return true }
        return now.timeIntervalSince(created) >= ttl
    }

    /// 超過存活上限的紀錄改成遮罩版（有改才寫檔並寫入 scrubbedAt）。遮罩版仍能跟紀錄比對：非 Claude 引擎寫進 jsonl 的就是這個樣子。
    func scrubExpired(now: Date = Date(), ttl: TimeInterval = OutboxPersistence.ttl) throws {
        var records = try read()
        var changed = false
        for i in records.indices {
            if let t = records[i].createdAt, now.timeIntervalSince(t) < ttl { continue }
            let text = Self.masked(records[i].text), wire = Self.masked(records[i].wireText)
            let quotes = records[i].quotes.map { MessageQuote(qid: $0.qid, role: $0.role, text: Self.masked($0.text)) }
            if text != records[i].text || wire != records[i].wireText || quotes != records[i].quotes {
                records[i].text = text; records[i].wireText = wire; records[i].quotes = quotes
                if records[i].scrubbedAt == nil { records[i].scrubbedAt = now }
                changed = true
            }
        }
        if changed { try save(records) }
    }

    let fileURL: URL
    private let directory: URL
    private let imageDirectory: URL

    init(directory: URL, conversationID: UUID) {
        self.directory = directory.appendingPathComponent("outbox", isDirectory: true)
        fileURL = self.directory.appendingPathComponent("\(conversationID.uuidString.lowercased()).json")
        imageDirectory = self.directory.appendingPathComponent(conversationID.uuidString.lowercased(), isDirectory: true)
    }

    func read() throws -> [Record] {
        // 讀不懂時保留原檔，後續 append 也必須失敗，不能用空陣列蓋掉。
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        let records = try JSONDecoder().decode([Record].self, from: data)
        let imagePaths = records.flatMap(\.images).map(\.path)
        guard Set(records.map(\.id)).count == records.count,
              Set(imagePaths).count == imagePaths.count,
              records.allSatisfy({ record in
                  let numbers = record.images.enumerated().map { $0.element.no ?? ($0.offset + 1) }
                  return !record.id.isEmpty && record.id == record.id.lowercased()
                      && Set(numbers).count == numbers.count && numbers.allSatisfy { $0 > 0 && $0 < Int.max }
                      && record.images.allSatisfy { image in
                          let url = URL(fileURLWithPath: image.path).standardizedFileURL
                          return containsImageURL(url)
                              && ["image/png", "image/jpeg"].contains(image.mediaType)
                      }
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return records
    }

    /// 寄件匣檔存在但讀不懂（read() 丟錯）
    var isUnreadable: Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        return (try? read()) == nil
    }

    /// 讀不懂的寄件匣改名成 <檔名>.bad-<時間>（不刪），之後就能開新的一份
    func quarantine() throws {
        // 加年份與短亂碼：同一秒隔離兩次時不會撞名、害這則送不出去（agy Argon 11/6 審查）
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let tag = f.string(from: Date()) + "-" + UUID().uuidString.prefix(6)
        let bad = fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.lastPathComponent + ".bad-" + tag)
        try FileManager.default.moveItem(at: fileURL, to: bad)
    }

    /// 永久刪除聊天室時，若該聊天室仍有派工寄件匣（或檔案讀不懂），改名隔離至 `outbox/<uuid>.deleted-<時間>.json`，絕不靜默刪掉原文。
    @discardableResult
    func quarantineDeleted(now: Date = Date()) throws -> URL? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let shouldIsolate: Bool
        do {
            let records = try read()
            shouldIsolate = records.contains { $0.isCommanderDispatch == true }
        } catch {
            shouldIsolate = true
        }
        guard shouldIsolate else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let tag = f.string(from: now) + "-" + UUID().uuidString.prefix(6).lowercased()
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let dest = fileURL.deletingLastPathComponent().appendingPathComponent("\(stem).deleted-\(tag).json")
        try FileManager.default.moveItem(at: fileURL, to: dest)
        return dest
    }

    /// 掃描 `directory/outbox/` 底下全部含 `isCommanderDispatch == true` 或讀不懂的對話寄件匣（供啟動孤兒補建對帳）。
    static func scanCommanderDispatches(in directory: URL) -> [(conversationID: UUID, records: [Record], unreadable: Bool)] {
        let outboxDir = directory.appendingPathComponent("outbox", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: outboxDir.path) else { return [] }
        var results: [(conversationID: UUID, records: [Record], unreadable: Bool)] = []
        for name in entries.sorted() {
            guard !name.hasPrefix("."), name.hasSuffix(".json") else { continue }
            let stem = String(name.dropLast(5))
            guard let id = UUID(uuidString: stem) else { continue }
            let store = OutboxPersistence(directory: directory, conversationID: id)
            do {
                let records = try store.read()
                let dispatches = records.filter { $0.isCommanderDispatch == true }
                if !dispatches.isEmpty {
                    results.append((id, dispatches, false))
                }
            } catch {
                results.append((id, [], true))
            }
        }
        return results
    }

    @discardableResult
    func append(id: String, text: String, wireText: String, quotes: [MessageQuote], filePaths: [String],
                images: [(data: Data, mediaType: String)], transcriptURLs: [URL], imageDrafts: [DraftPersistence.Image] = [],
                isCommanderDispatch: Bool? = nil, assignerID: UUID? = nil, waitMode: Bool? = nil, createdAt: Date = Date()) throws -> [String: UInt64] {
        var records = try read()
        guard !id.isEmpty, !records.contains(where: { $0.id == id.lowercased() }) else { throw CocoaError(.fileWriteFileExists) }
        var offsets: [String: UInt64] = [:]
        for url in transcriptURLs {
            if FileManager.default.fileExists(atPath: url.path) {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                offsets[url.path] = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            } else { offsets[url.path] = 0 }
        }
        var saved: [Image] = []
        for (i, image) in images.enumerated() {
            guard ["image/png", "image/jpeg"].contains(image.mediaType) else { throw CocoaError(.fileWriteInvalidFileName) }
            let ext = image.mediaType == "image/jpeg" ? "jpg" : "png"
            let url = imageDirectory.appendingPathComponent(UUID().uuidString.lowercased() + "." + ext)
            try Self.atomicWrite(image.data, to: url)
            let draft = imageDrafts.indices.contains(i) ? imageDrafts[i] : nil
            saved.append(Image(path: url.path, mediaType: image.mediaType, no: draft?.no ?? (i + 1), edited: draft?.edited ?? false))
        }
        // 不套 KeyScan.redact：wireText 要跟實際送出的字完全一致，才能拿去比對「已送達」，遮了會重送或誤判沒送到；只有使用者在金鑰卡片選「仍要送出」才會留明文，送達後即刪（金鑰管理，總指揮 11/8 裁決）
        records.append(Record(id: id.lowercased(), text: text, wireText: wireText, quotes: quotes,
                              filePaths: filePaths, images: saved, transcriptOffsets: offsets, createdAt: createdAt,
                              isCommanderDispatch: isCommanderDispatch, assignerID: assignerID, waitMode: waitMode, scrubbedAt: nil))
        try save(records)
        return offsets
    }

    /// 有沒有讀不懂而隔離的寄件匣檔，或還留著的圖片資料夾：有的話這段對話不能被當成空草稿清掉（agy Argon 11/6）
    var hasLeftovers: Bool {
        let dir = fileURL.deletingLastPathComponent(), prefix = fileURL.lastPathComponent + ".bad"
        if let imgs = try? FileManager.default.contentsOfDirectory(atPath: imageDirectory.path), !imgs.isEmpty { return true }   // 空資料夾不算
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.contains { $0.hasPrefix(prefix) } ?? false
    }

    enum OutboxRemovalError: LocalizedError {
        case unreadableDirectory(fileName: String)
        case unreadablePreserved(fileName: String, filePath: String, underlying: Error)
        case deleteFailed(fileName: String, underlying: Error)

        var errorDescription: String? {
            switch self {
            case .unreadableDirectory(let fileName):
                return "寄件匣路徑 \(fileName) 為資料夾，無法安全刪除"
            case .unreadablePreserved(_, let filePath, _):
                return "寄件匣檔案損壞無法讀取，為避免丟失同一聊天室的其他待送訊息，未刪除；檔案：\(filePath)（請人工檢查／備份後處理）"
            case .deleteFailed(let fileName, let underlying):
                return "無法刪除寄件匣檔案 \(fileName)（\(underlying.localizedDescription)）"
            }
        }
    }

    func remove(ids: Set<String>) throws {
        let ids = Set(ids.map { $0.lowercased() })   // 寄件匣存的一律小寫
        guard !ids.isEmpty else { return }
        let records = try read()
        let removed = records.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        try save(records.filter { !ids.contains($0.id) })
        cleanImages(removed)
    }

    /// 安全移除指定派工紀錄；絕不靜默吞錯，且永遠不刪除讀不懂的整份寄件匣檔。
    /// 一個聊天室共用同一份 `outbox/<uuid>.json`（`[Record]` 陣列）：
    /// - 檔案可讀時只移除 `ids` 對應紀錄並原樣保留其餘紀錄（全部清完才刪空檔）；
    /// - 檔案損壞／結構異常／權限不可讀時一律 fail-closed 保留原檔不刪，避免連帶丟失同一聊天室其他待送訊息／派工原文；
    /// - 目標為資料夾或寫刪失敗時一律拋出錯誤。
    func removeDispatchRecords(ids: Set<String>) throws {
        let lowered = Set(ids.map { $0.lowercased() })
        guard !lowered.isEmpty else { return }
        let fileName = fileURL.lastPathComponent
        let filePath = fileURL.path
        var st = stat()
        if lstat(filePath, &st) != 0 {
            if errno == ENOENT { return }
            let posix = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            throw OutboxRemovalError.deleteFailed(fileName: fileName, underlying: posix)
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFDIR {
            throw OutboxRemovalError.unreadableDirectory(fileName: fileName)
        }
        if fileType != S_IFREG {
            throw OutboxRemovalError.unreadablePreserved(fileName: fileName, filePath: filePath, underlying: CocoaError(.fileReadCorruptFile))
        }
        do {
            let records = try read()
            let removed = records.filter { lowered.contains($0.id) }
            guard !removed.isEmpty else { return }
            do {
                try save(records.filter { !lowered.contains($0.id) })
            } catch {
                throw OutboxRemovalError.deleteFailed(fileName: fileName, underlying: error)
            }
            cleanImages(removed)
        } catch let err as OutboxRemovalError {
            throw err
        } catch {
            // 共用寄件匣檔讀不懂時一律不刪，避免丟失同一聊天室其他待送訊息或派工原文。
            throw OutboxRemovalError.unreadablePreserved(fileName: fileName, filePath: filePath, underlying: error)
        }
    }

    private func cleanImages(_ removed: [Record]) {
        // JSON 更新成功後才清圖；當掉最多留下孤兒圖，不會留下指向已刪圖片的紀錄。
        for image in removed.flatMap(\.images) {
            let url = URL(fileURLWithPath: image.path).standardizedFileURL
            if containsImageURL(url) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private func containsImageURL(_ url: URL) -> Bool {
        // macOS 對存在的檔案會把 /private/tmp 標準化成 /tmp，缺圖時卻保留 /private/tmp。
        // 取父目錄後再標準化，避免驗證結果隨圖片存在與否改變；比 path 也不受 URL 結尾斜線影響。
        url.deletingLastPathComponent().standardizedFileURL.path == imageDirectory.standardizedFileURL.path
    }

    /// 每則保留原始編號；多則合併時由 ChatPane 重編避免 [Image #1] 互撞。
    func draftImages(_ record: Record) throws -> [DraftPersistence.Image] {
        try record.images.enumerated().map { i, image in
            DraftPersistence.Image(data: try Data(contentsOf: URL(fileURLWithPath: image.path)),
                                   mediaType: image.mediaType, no: image.no ?? (i + 1), edited: image.edited ?? false)
        }
    }

    /// 每個紀錄行最多確認一則。只比對 user 的實際文字區塊，不把 assistant／tool_result 裡的引文當送達。
    func reconcile(transcriptURLs: [URL], now: Date = Date(), ttl: TimeInterval = OutboxPersistence.ttl) throws -> [Record] {
        try scrubExpired(now: now, ttl: ttl)
        let original = try read()
        guard !original.isEmpty else { return [] }
        var pending = original
        var confirmed = Set<String>()
        let paths = Set(transcriptURLs.map(\.path) + pending.flatMap { $0.transcriptOffsets.keys })
        for path in paths.sorted() {
            guard !pending.isEmpty, let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { continue }
            defer { try? handle.close() }
            let textEligibleIDs = Set(pending.filter { $0.transcriptOffsets[path] != nil }.map(\.id))
            let start = pending.map { $0.transcriptOffsets[path] ?? 0 }.min() ?? 0
            do {
                try handle.seek(toOffset: start)
                var buffer = Data(), position = start
                while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0a) {
                        let line = Data(buffer[..<newline])
                        let offset = position
                        position += UInt64(line.count + 1)
                        buffer.removeSubrange(...newline)
                        // 已掃過的行不能在下次啟動再次拿來確認另一則同文訊息。
                        defer {
                            for i in pending.indices {
                                pending[i].transcriptOffsets[path] = max(pending[i].transcriptOffsets[path] ?? 0, position)
                            }
                        }
                        guard let rawObj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
                        let obj: [String: Any]
                        let matchedUUIDs: Set<String>
                        if rawObj["type"] as? String == "attachment",
                           let normalized = ChatPane.normalizeQueuedCommandAttachment(rawObj) {
                            obj = normalized.record
                            matchedUUIDs = normalized.uuids
                        } else if rawObj["type"] as? String == "user", rawObj["isCompactSummary"] as? Bool != true {
                            obj = rawObj
                            matchedUUIDs = Set([(rawObj["uuid"] as? String)?.lowercased()].compactMap { $0 })
                        } else {
                            continue
                        }
                        guard let message = obj["message"] as? [String: Any] else { continue }
                        let blocks = message["content"] as? [[String: Any]] ?? []
                        if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { continue }
                        let text = (message["content"] as? String) ?? blocks.compactMap {
                            $0["type"] as? String == "text" ? $0["text"] as? String : nil
                        }.joined(separator: "\n")
                        let eligible = pending.indices.filter { offset >= (pending[$0].transcriptOffsets[path] ?? 0) }
                        let match = eligible.first { matchedUUIDs.contains(pending[$0].id) } ?? eligible.first { i in
                            let record = pending[i]
                            // 有 UUID 必須對 UUID；無 UUID 的橋接紀錄才用送出後的文字＋圖片比對。
                            guard matchedUUIDs.isEmpty, textEligibleIDs.contains(record.id),
                                  !record.wireText.isEmpty || !record.images.isEmpty,
                                  // 非 Claude 引擎寫 jsonl 前已把金鑰遮成末四碼，所以原文與遮罩版都算相等（07-30）
                                  text == record.wireText || text == Self.masked(record.wireText) else { return false }
                            let sources = blocks.filter { $0["type"] as? String == "image" }.compactMap { $0["source"] as? [String: Any] }
                            return sources.count == record.images.count && zip(sources, record.images).allSatisfy { source, image in
                                guard let data = try? Data(contentsOf: URL(fileURLWithPath: image.path)) else { return false }
                                return source["data"] as? String == data.base64EncodedString()
                            }
                        }
                        if let i = match { confirmed.insert(pending.remove(at: i).id) }
                    }
                }
            } catch {
                // 讀不到／半行紀錄都不能當確認；保留待確認資料。
                NSLog("codenv 寄件匣對照紀錄失敗：%@", String(describing: error))
            }
        }
        try save(pending)
        cleanImages(original.filter { confirmed.contains($0.id) })
        return pending
    }

    private func save(_ records: [Record]) throws {
        if records.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
        } else { try Self.atomicWrite(JSONEncoder().encode(records), to: fileURL) }
    }

    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temporary) }
        try data.write(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.synchronize()
        let result = temporary.path.withCString { source in url.path.withCString { rename(source, $0) } }
        if result != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
