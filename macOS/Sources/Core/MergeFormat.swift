import Foundation

package struct MergeSelection: Equatable {
    package private(set) var ids: [String] = []
    package init() {}

    package mutating func toggle(_ id: String) {
        if let index = ids.firstIndex(of: id) { ids.remove(at: index) }
        else { ids.append(id) }
    }

    package mutating func reverse() { ids.reverse() }

    package mutating func retain(_ available: Set<String>) {
        ids.removeAll { !available.contains($0) }
    }
}

package enum MergeFormat: String, CaseIterable {
    case newline, comma, space, joined, sql, json, custom

    package func combine(_ values: [String], custom: String = "") throws -> String {
        let separator: String
        switch self {
        case .newline: separator = "\n"
        case .space: separator = " "
        case .joined: separator = ""
        case .custom: separator = custom
        case .comma, .sql, .json: separator = ","
        }
        let prefix = self == .sql ? "(" : self == .json ? "[" : ""
        let suffix = self == .sql ? ")" : self == .json ? "]" : ""
        var remaining = Limits.bytes - prefix.utf8.count - suffix.utf8.count
        func check(_ bytes: Int) throws {
            guard bytes <= remaining else { throw AppError(L("该记录超过 %ld MiB。", Limits.recordSizeMiB), code: .validation) }
        }
        // 先检查原文及分隔符，再逐项检查转义后的实际字节数。
        var minimum = 0
        for (i, value) in values.enumerated() {
            minimum += value.utf8.count + (i == 0 ? 0 : separator.utf8.count)
            try check(minimum)
        }
        var result = prefix
        result.reserveCapacity(minimum)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        for (i, value) in values.enumerated() {
            let part: String
            switch self {
            case .sql: part = "'" + value.replacingOccurrences(of: "'", with: "''", options: .literal) + "'"
            case .json: part = String(decoding: try encoder.encode(value), as: UTF8.self)
            default: part = value
            }
            let bytes = part.utf8.count + (i == 0 ? 0 : separator.utf8.count)
            try check(bytes)
            remaining -= bytes
            if i > 0 { result += separator }
            result += part
        }
        result += suffix
        return result
    }
}
