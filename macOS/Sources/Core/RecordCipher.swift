import CoreGraphics
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SQLite3

package enum KeyProvider {
    package static func historyKey(service: String = "com.clipnest.history", allowInteraction: Bool = true) throws -> SymmetricKey {
        var base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "history-key"]
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            base[kSecUseAuthenticationContext] = context
        }
        func q(_ extra: [CFString: Any]) -> CFDictionary { base.merging(extra) { _, new in new } as CFDictionary }
        func msg(_ s: OSStatus) -> String { SecCopyErrorMessageString(s, nil) as String? ?? String(s) }
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q([kSecReturnData: true]), &out)
        if st == errSecSuccess {
            guard let data = out as? Data, data.count == 32 else { throw AppError(L("钥匙串密钥格式无效。"), code: .keychain) }
            return SymmetricKey(data: data)
        }
        guard st == errSecItemNotFound else {
            throw AppError(L("读取钥匙串失败（%d）：%@。请解锁登录钥匙串并检查 ClipNest 的密钥访问权限。", st, msg(st)), code: .keychain)
        }
        let key = SymmetricKey(size: .bits256)
        let add = SecItemAdd(q([kSecValueData: key.withUnsafeBytes { Data($0) }, kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]), nil)
        guard add == errSecSuccess else {
            throw AppError(L("保存钥匙串密钥失败（%d）：%@。请检查登录钥匙串是否可写。", add, msg(add)), code: .keychain)
        }
        return key
    }
}

// 类型与尺寸参与逐列 AAD 认证，防止跨类型篡改。
struct RecordHeader {
    let id: String, kind: Int64, width: Int, height: Int

    init(id: String, content: Content) {
        self.id = id
        switch content {
        case .text: (kind, width, height) = (0, 0, 0)
        case let .image(w, h): (kind, width, height) = (1, w, h)
        case .files: (kind, width, height) = (2, 0, 0)
        }
    }

    init(_ r: OpaquePointer) throws {
        guard sqlite3_column_type(r, 0) == SQLITE_TEXT, sqlite3_column_bytes(r, 0) == 64, let ptr = sqlite3_column_text(r, 0),
              UnsafeBufferPointer(start: ptr, count: 64).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (1...3).allSatisfy({ sqlite3_column_type(r, $0) == SQLITE_INTEGER }) else { throw AppError(L("记录标识或类型无效。")) }
        let i64: (Int32) -> Int64 = { sqlite3_column_int64(r, $0) }
        id = String(decoding: UnsafeBufferPointer(start: ptr, count: 64), as: UTF8.self)
        (kind, width, height) = (i64(1), Int(i64(2)), Int(i64(3)))
        if kind == 1 { guard width > 0, height > 0, width <= Limits.pixels / height else { throw AppError(L("记录图片尺寸无效。")) } }
        else { guard (kind == 0 || kind == 2), width == 0, height == 0 else { throw AppError(L("记录类型或尺寸无效。")) } }
    }

    // 栈上拼装逐列 AAD（id:column:kind:width:height），零堆分配。
    func withAuthentication<T>(_ col: String, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        try withUnsafeTemporaryAllocation(byteCount: id.utf8.count + col.utf8.count + 68, alignment: 1) { raw in
            let base = raw.baseAddress!.assumingMemoryBound(to: UInt8.self); var n = 0
            @inline(__always) func put(_ b: UInt8) { base[n] = b; n += 1 }
            @inline(__always) func put(_ s: String) {
                var c = s
                c.withUTF8 { if let p = $0.baseAddress, !$0.isEmpty { memcpy(base + n, p, $0.count) }; n += $0.count }
            }
            @inline(__always) func putInt(_ v: Int64) {
                put(58); if v < 0 { put(45) }
                var m = v.magnitude; let start = n
                repeat { put(UInt8(48 + m % 10)); m /= 10 } while m > 0
                var d = UnsafeMutableBufferPointer(start: base + start, count: n - start); d.reverse()
            }
            put(id); put(58); put(col); putInt(kind); putInt(Int64(width)); putInt(Int64(height))
            return try body(UnsafeRawBufferPointer(start: raw.baseAddress, count: n))
        }
    }
}

struct RecordCipher {
    let key: SymmetricKey
    static let overhead = 28 // 12B nonce + 16B tag
    static let lightColumns = "id,kind,width,height,text,thumb,history_rank,history_at,favorite_rank,favorite_at,rowid,source_app,ocr_text"
    static let listColumns = lightColumns + ",tags,favorite_name"
    static let payloadColumns = "id,kind,width,height,text,html,rtf,png"
    static let ocrTargetColumns = "id,kind,width,height,length(png)"

    struct RawLightRow {
        let rowID: Int64, history: (rank: Int64, date: Date)?, favorite: (rank: Int64, date: Date)?
        let header: RecordHeader, text: Data?, thumb: Data?, source: Data?, ocr: Data?
        // 可选元数据单独保留读取错误，不能因一个标签或名称损坏而归档整条记录。
        let tags: Result<Data?, Error>, name: Result<Data?, Error>
        var date: Date { history?.date ?? favorite!.date }
        var byteCount: Int {
            var total = (text?.count ?? 0) + (thumb?.count ?? 0)
            total += (source?.count ?? 0) + (ocr?.count ?? 0)
            if case .success(let data) = tags { total += data?.count ?? 0 }
            if case .success(let data) = name { total += data?.count ?? 0 }
            return total
        }
    }
    enum CapturedRow { case damaged(rowID: Int64, error: Error), ready(RawLightRow) }
    enum DecodedRow {
        case entry(RawLightRow, Entry, tagError: Error?, nameError: Error?)
        case damaged(Int64, Error)
    }

    static func fingerprint(_ payload: Payload) -> String {
        var hash = SHA256()
        func num(_ v: UInt64) { withUnsafeBytes(of: v.bigEndian) { hash.update(bufferPointer: $0) } }
        func bytes(_ d: Data?) { guard let d else { return num(.max) }; num(UInt64(d.count)); hash.update(data: d) }
        func str(_ s: String) {
            num(UInt64(s.utf8.count))
            if s.utf8.withContiguousStorageIfAvailable({ hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }) == nil { hash.update(data: Data(s.utf8)) }
        }
        switch payload {
        case let .text(t, h, r): num(0); str(t); bytes(h); bytes(r)
        case let .image(png, w, h): num(1); num(UInt64(bitPattern: Int64(w))); num(UInt64(bitPattern: Int64(h))); bytes(png)
        case let .files(paths): num(2); num(UInt64(paths.count)); paths.forEach(str)
        }
        let digest = hash.finalize()
        func hex(_ v: UInt8) -> UInt8 { v < 10 ? 48 &+ v : 87 &+ v }
        return String(unsafeUninitializedCapacity: 64) { buf in
            var i = 0
            for b in digest { buf[i] = hex(b >> 4); buf[i + 1] = hex(b & 0x0F); i += 2 }
            return 64
        }
    }

    private func sealBytes<D: DataProtocol>(_ bytes: D, _ h: RecordHeader, _ col: String) throws -> HistoryDatabase.Value {
        guard let combined = try h.withAuthentication(col, { try AES.GCM.seal(bytes, using: key, authenticating: $0) }).combined else {
            throw AppError(L("无法生成加密记录。"), code: .crypto)
        }
        return .blob(combined as NSData)
    }

    func seal(_ data: Data?, _ h: RecordHeader, _ col: String) throws -> HistoryDatabase.Value { try data.map { try sealBytes($0, h, col) } ?? .null }
    func seal(_ string: String?, _ h: RecordHeader, _ col: String) throws -> HistoryDatabase.Value {
        guard var copy = string else { return .null }
        return try copy.withUTF8 { try sealBytes(UnsafeRawBufferPointer($0), h, col) }
    }

    private func blobSlice(_ s: OpaquePointer, _ i: Int32, _ col: String, max: Int = Limits.bytes) throws -> (UnsafeRawPointer, Int)? {
        let t = sqlite3_column_type(s, i)
        guard t != SQLITE_NULL else { return nil }
        let len = Int(sqlite3_column_bytes(s, i))
        guard t == SQLITE_BLOB, (Self.overhead...max + Self.overhead).contains(len), let ptr = sqlite3_column_blob(s, i) else {
            throw AppError(L("记录的 %@ 列长度或格式无效。", col), code: .crypto)
        }
        return (ptr, len)
    }

    func open(_ s: OpaquePointer, at i: Int32, header h: RecordHeader, column col: String, maxBytes max: Int = Limits.bytes) throws -> Data? {
        guard let (ptr, len) = try blobSlice(s, i, col, max: max) else { return nil }
        return try openData(Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: ptr), count: len, deallocator: .none), h, col)
    }

    private func openData(_ data: Data?, _ h: RecordHeader, _ col: String) throws -> Data? {
        guard let data else { return nil }
        do { return try h.withAuthentication(col) { try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key, authenticating: $0) } }
        catch { throw AppError(L("记录的 %@ 列解密失败：%@", col, error.localizedDescription), code: .crypto) }
    }

    func membership(_ r: OpaquePointer) -> (hasHistory: Bool, hasFavorite: Bool) {
        (sqlite3_column_type(r, 0) != SQLITE_NULL, sqlite3_column_type(r, 1) != SQLITE_NULL)
    }

    func ocrTarget(_ r: OpaquePointer) throws -> (header: RecordHeader, pngLength: Int) {
        (try RecordHeader(r), Int(sqlite3_column_int64(r, 4)) - Self.overhead)
    }

    func order(_ r: OpaquePointer, at i: Int32) throws -> (rank: Int64, date: Date)? {
        let rt = sqlite3_column_type(r, i), dt = sqlite3_column_type(r, i + 1)
        if rt == SQLITE_NULL && dt == SQLITE_NULL { return nil }
        let rank = sqlite3_column_int64(r, i), time = sqlite3_column_double(r, i + 1)
        guard rt == SQLITE_INTEGER, rank > 0, (dt == SQLITE_FLOAT || dt == SQLITE_INTEGER), time.isFinite else {
            throw AppError(L("记录顺位或日期无效。"))
        }
        return (rank, Date(timeIntervalSince1970: time))
    }

    private func textContent(_ bytes: Data?, _ h: RecordHeader) throws -> Content {
        guard let bytes, let s = String(data: bytes, encoding: .utf8), !s.isEmpty else { throw AppError(L("正文为空或编码无效。")) }
        if h.kind == 0 { return .text(s) }
        let paths = s.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        guard paths.allSatisfy({ $0.hasPrefix("/") }) else { throw AppError(L("文件路径无效。")) }
        return .files(paths)
    }

    static func decodeTags(_ data: Data) throws -> [String] {
        try JSONDecoder().decode([String].self, from: data)
    }

    static func decodeName(_ data: Data) throws -> String? {
        guard let value = String(data: data, encoding: .utf8) else { throw AppError(L("收藏名称编码无效。")) }
        return try Entry.normalizedFavoriteName(value)
    }

    func captureLightRow(_ r: OpaquePointer) -> CapturedRow? {
        let rowID = sqlite3_column_int64(r, 10)
        func blob(_ i: Int32, _ c: String, max: Int = Limits.bytes) throws -> Data? { try blobSlice(r, i, c, max: max).map { Data(bytes: $0.0, count: $0.1) } }
        do {
            let h = try order(r, at: 6), f = try order(r, at: 8)
            guard h != nil || f != nil else { return nil }
            return .ready(RawLightRow(rowID: rowID, history: h, favorite: f, header: try RecordHeader(r), text: try blob(4, "text"),
                                      thumb: try blob(5, "thumb"), source: try blob(11, "source_app"), ocr: try blob(12, "ocr_text", max: Limits.ocrBytes),
                                      tags: Result { try blob(13, "tags") },
                                      name: f == nil ? .success(nil) : Result { try blob(14, "favorite_name", max: 4096) }))
        } catch { return .damaged(rowID: rowID, error: error) }
    }

    private func buildLightEntry(_ h: RecordHeader, date: Date, text: Data?, thumb: Data?, src: Data?, ocr: Data?, pooled: Bool) throws -> Entry {
        func utf8(_ d: Data?, ok: (String) -> Bool, _ err: () -> AppError) throws -> String? {
            try d.map { guard let s = String(data: $0, encoding: .utf8), ok(s) else { throw err() }; return s }
        }
        let source = try utf8(src, ok: { !$0.isEmpty }) { AppError(L("来源应用标识无效。"), code: .database) }
        let ocrText = try utf8(ocr, ok: { _ in h.kind == 1 }) { AppError(L("图片文字的类型或编码无效。"), code: .database) }
        let content: Content, image: CGImage?
        if h.kind == 1 {
            guard text == nil, let thumb else { throw AppError(L("图片的缩略图或正文列无效。")) }
            let decode = { try ClipImage.thumbnail(thumb, maxPixelSize: Tuning.thumbnailMaxPixelSize) }
            (content, image) = (.image(width: h.width, height: h.height), try pooled ? autoreleasepool(invoking: decode) : decode())
        } else {
            guard thumb == nil else { throw AppError(L("文本或文件记录包含意外的缩略图。")) }
            (content, image) = (try textContent(text, h), nil)
        }
        return Entry(id: h.id, date: date, content: content, thumbnail: image, sourceAppBundleID: source, ocrText: ocrText)
    }

    /// 最多 6 路步进交错并行解码，按原 rowid 顺序汇总。
    func decodeLightRows(_ rows: [CapturedRow], byteCount: Int) -> [DecodedRow] {
        guard !rows.isEmpty else { return [] }
        func decode(_ row: CapturedRow) -> DecodedRow {
            switch row {
            case let .damaged(id, err): return .damaged(id, err)
            case let .ready(r):
                let h = r.header
                func dec(_ d: Data?, _ c: String) throws -> Data? { try openData(d, h, c) }
                do {
                    var entry = try buildLightEntry(h, date: r.date, text: try dec(r.text, "text"), thumb: try dec(r.thumb, "thumb"),
                                                    src: try dec(r.source, "source_app"), ocr: try dec(r.ocr, "ocr_text"), pooled: true)
                    var tagError: Error?, nameError: Error?
                    do {
                        if let data = try dec(r.tags.get(), "tags") { entry.tags = try Self.decodeTags(data) }
                    } catch { tagError = error }
                    do {
                        if let data = try dec(r.name.get(), "favorite_name") { entry.favoriteName = try Self.decodeName(data) }
                    } catch { nameError = error }
                    return .entry(r, entry, tagError: tagError, nameError: nameError)
                } catch { return .damaged(r.rowID, error) }
            }
        }
        var ready = 0, images = 0
        for case let .ready(r) in rows { ready += 1; if r.header.kind == 1 { images += 1 } }
        if ready < 2 || (ready < 16 && images < 3 && byteCount < 2 * 1024 * 1024) { return rows.map(decode) }
        let workers = min(6, ready, max(2, ready / 16, images / 4, byteCount / (1024 * 1024)))
        var out = Array<DecodedRow?>(repeating: nil, count: rows.count)
        out.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: workers) { w in
                for i in stride(from: w, to: rows.count, by: workers) { base[i] = decode(rows[i]) }
            }
        }
        return out.map { $0! }
    }

    func lightEntry(_ r: OpaquePointer, date: Date) throws -> Entry {
        let h = try RecordHeader(r)
        func col(_ i: Int32, _ c: String, max: Int = Limits.bytes) throws -> Data? { try open(r, at: i, header: h, column: c, maxBytes: max) }
        return try buildLightEntry(h, date: date, text: try col(4, "text"), thumb: try col(5, "thumb"),
                                   src: try col(11, "source_app"), ocr: try col(12, "ocr_text", max: Limits.ocrBytes), pooled: false)
    }

    func payload(_ r: OpaquePointer) throws -> Payload {
        let h = try RecordHeader(r)
        func col(_ i: Int32, _ c: String) throws -> Data? { try open(r, at: i, header: h, column: c) }
        let text = try col(4, "text"), html = try col(5, "html"), rtf = try col(6, "rtf"), png = try col(7, "png")
        if h.kind == 1, let png, text == nil, html == nil, rtf == nil { return .image(png: png, width: h.width, height: h.height) }
        if h.kind != 1, png == nil {
            switch try textContent(text, h) {
            case let .text(s): return .text(s, html: html, rtf: rtf)
            case let .files(paths) where html == nil && rtf == nil: return .files(paths)
            default: break
            }
        }
        throw AppError(L("记录的正文列无效。"))
    }
}
