import Foundation
import os

struct QueryParser {
    enum Filter {
        case all, text, image, files

        func matches(_ content: Content) -> Bool {
            switch (self, content) {
            case (.all, _), (.text, .text), (.image, .image), (.files, .files): return true
            default: return false
            }
        }
    }

    enum Regex { case empty, invalid, expression(NSRegularExpression) }

    var filter: Filter = .all
    var apps: [String] = [], tags: [String] = [], terms: [String] = []

    init(_ query: String) {
        var remaining = query[...]
        while !remaining.isEmpty {
            remaining = remaining.drop(while: \.isWhitespace)
            guard !remaining.isEmpty else { break }
            // 只在带引号的标签内允许空格，普通搜索与路径的转义语义沿用旧规则。
            if let prefix = ["tag:\"", "标签:\""].first(where: { remaining.prefix($0.count).lowercased() == $0 }) {
                let content = remaining.dropFirst(prefix.count)
                var index = content.startIndex, value = "", escaped = false
                while index != content.endIndex {
                    let character = content[index]
                    index = content.index(after: index)
                    if escaped { value.append(character); escaped = false }
                    else if character == "\\" { escaped = true }
                    else if character == "\"" { break }
                    else { value.append(character) }
                }
                if escaped { value.append("\\") }
                remaining = content[index...]
                if !value.isEmpty { tags.append(value.lowercased()) }
                continue
            }
            let raw = remaining.prefix(while: { !$0.isWhitespace })
            remaining = remaining[raw.endIndex...]
            let token = raw.lowercased()
            switch token {
            case "type:text", "类型:文本": filter = .text
            case "type:image", "type:img", "类型:图片": filter = .image
            case "type:file", "type:files", "类型:文件": filter = .files
            default:
                if token.hasPrefix("\\"), let prefix = token.dropFirst().first, "/>#@\\".contains(prefix) {
                    terms.append(String(token.dropFirst()))
                } else if token.hasPrefix("@"), token.count > 1 {
                    apps.append(String(token.dropFirst()))
                } else if let prefix = ["tag:", "标签:"].first(where: { token.hasPrefix($0) }), token.count > prefix.count {
                    tags.append(String(token.dropFirst(prefix.count)))
                } else { terms.append(token) }
            }
        }
    }

    // 复用近期编译好的正则对象，避免 OCR 摘要逐行计算或重复搜索时反复触发 ICU 编译。
    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    static func regex(_ body: Substring) -> Regex {
        let key = String(body)
        if let cached = regexCacheLock.withLock({ regexCache[key] }) { return .expression(cached) }
        var delimiter: String.Index?, escaped = false, inClass = false
        for index in body.indices {
            if escaped { escaped = false; continue }
            switch body[index] {
            case "\\": escaped = true
            case "[": inClass = true
            case "]": inClass = false
            case "/" where !inClass: delimiter = index
            default: break
            }
        }
        let pattern = delimiter.map { String(body[..<$0]) } ?? key
        var options: NSRegularExpression.Options = []
        if let delimiter {
            for flag in body[body.index(after: delimiter)...] {
                switch flag {
                case "i": options.insert(.caseInsensitive)
                case "m": options.insert(.anchorsMatchLines)
                case "s": options.insert(.dotMatchesLineSeparators)
                default: return .invalid
                }
            }
        }
        if pattern.isEmpty { return .empty }
        guard let expression = try? NSRegularExpression(pattern: pattern, options: options) else { return .invalid }
        regexCacheLock.withLock {
            if regexCache.count >= 32 { regexCache.removeAll(keepingCapacity: true) }
            regexCache[key] = expression
        }
        return .expression(expression)
    }
}

// 由主线程提交快照和接收结果，后台只处理最近一次查询。
@MainActor
package final class HistorySearch {
    package init() {}
    package nonisolated static func includesImages(in query: String) -> Bool {
        if query.hasPrefix("/") { return true }
        let filter = QueryParser(query).filter
        return filter == .all || filter == .image
    }
    package enum Result {
        case entries([Entry], [String: [NSRange]], [String: EntryPresentation.OCRSnippet])
        case commands(String)
        case invalidRegex
        case regexTimedOut
    }

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.clipnest.search"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var pending: BlockOperation?
    package var isPending: Bool { pending != nil }

    // 只在各任务交回结果时加锁，按任务编号保留原始顺序。
    nonisolated static func parallelHits<Hit: Sendable>(workers: Int, scan: (Int) -> [Hit]) -> [[Hit]] {
        let buckets = OSAllocatedUnfairLock(initialState: Array<[Hit]>(repeating: [], count: workers))
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let hits = scan(worker)
            buckets.withLock { $0[worker] = hits }
        }
        return buckets.withLock { $0 }
    }

    package func cancel() {
        pending?.cancel()
        pending = nil
    }

    package func filter(_ entries: [Entry], query: String, apply: @escaping @MainActor (Result) -> Void) {
        cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(">") { apply(.commands(String(text.dropFirst()))); return }
        if text.isEmpty { apply(.entries(entries, [:], [:])); return }
        let operation = BlockOperation()
        pending = operation
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let operation, !operation.isCancelled else { return }
            let result = autoreleasepool { Self.evaluate(entries, query: text, cancelled: { operation.isCancelled }) }
            // 快速连击被取消时不再唤醒主线程投递过期结果。
            guard !operation.isCancelled else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.pending === operation else { return }
                    self.pending = nil
                    apply(result)
                }
            }
        }
        queue.addOperation(operation)
    }

    package nonisolated static func evaluate(
        _ entries: [Entry], query: String,
        matchesSourceApp: ((String, String) -> Bool)? = nil,
        cancelled: @escaping () -> Bool = { false }
    ) -> Result {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix(">") { return .commands(String(text.dropFirst())) }
        if text.hasPrefix("/") { return RegexSearcher.evaluate(entries, body: text.dropFirst(), cancelled: cancelled) }
        return SearchRanker.evaluate(entries, request: QueryParser(text),
                                     matchesSourceApp: matchesSourceApp, cancelled: cancelled)
    }
}
