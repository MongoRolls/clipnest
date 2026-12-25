import AppKit

package final class AppMetadataCache {
    package static let shared = AppMetadataCache()
    private let lock = NSLock()
    private let applicationURL: (String) -> URL?

    private struct Target {
        let rawText: String, field: EntryPresentation.SearchField, tokenIndex: FuzzyMatcher.TokenIndex
    }

    private struct Metadata {
        let englishDisplay: String, chineseDisplay: String
        // 预先折叠来源应用各别名并构建紧凑词元索引，避免每次 @app 筛选重复分词与扫描。
        let searchTargets: [Target]
    }

    private var cache: [String: Metadata] = [:]

    package init(applicationURL: @escaping (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) {
        self.applicationURL = applicationURL
    }

    package func displayName(for bundleID: String) -> String {
        let meta = metadata(for: bundleID)
        return L10n.isEnglish ? meta.englishDisplay : meta.chineseDisplay
    }

    package func matches(_ term: String, bundleID: String) -> Bool {
        let lowered = term.lowercased()
        if lowered.isEmpty { return true }
        var scratch = FuzzyMatcher.Scratch()
        return matchesPrepared(term: EntryPresentation.OCRQueryTerm(lowered), bundleID: bundleID, scratch: &scratch)
    }

    // 供 SearchRanker 在同一次查询的多来源应用间复用 OCRQueryTerm 与 Scratch，避免重复构造。
    func matchesPrepared(term: EntryPresentation.OCRQueryTerm, bundleID: String,
                         scratch: inout FuzzyMatcher.Scratch) -> Bool {
        if term.pattern.bytes.isEmpty { return true }
        let targets = metadata(for: bundleID).searchTargets
        if targets.contains(where: { $0.field.containsExact(term, rawText: $0.rawText) }) { return true }
        guard let prepared = term.fuzzyQuery else { return false }
        return targets.contains { FuzzyMatcher.fuzzy(prepared, index: $0.tokenIndex, scratch: &scratch) != nil }
    }

    private func metadata(for bundleID: String) -> Metadata {
        if let cached = lock.withLock({ cache[bundleID] }) { return cached }
        var names: Set<String> = [bundleID], display = bundleID, localized: [String: String] = [:]
        if let url = applicationURL(bundleID), let bundle = Bundle(url: url) {
            let filename = url.deletingPathExtension().lastPathComponent
            let keys = ["CFBundleDisplayName", "CFBundleName"]
            display = keys.compactMap { bundle.object(forInfoDictionaryKey: $0) as? String }.first ?? filename
            names.formUnion([filename, display])
            for key in keys {
                if let name = bundle.infoDictionary?[key] as? String { names.insert(name) }
                for lang in ["en", "zh-Hans"] {
                    let name: String
                    if #available(macOS 15.4, *) {
                        name = bundle.localizedString(forKey: key, value: key, table: "InfoPlist",
                                                      localizations: [Locale.Language(identifier: lang)])
                    } else if let loc = Bundle.preferredLocalizations(from: bundle.localizations, forPreferences: [lang]).first,
                              let path = bundle.path(forResource: loc, ofType: "lproj"),
                              let locBundle = Bundle(path: path) {
                        name = locBundle.localizedString(forKey: key, value: key, table: "InfoPlist")
                    } else { continue }
                    if name != key, !name.isEmpty {
                        names.insert(name)
                        if localized[lang] == nil { localized[lang] = name }
                    }
                }
            }
        }
        let targets = names.map {
            Target(rawText: $0, field: EntryPresentation.SearchField.makeFolded($0),
                   tokenIndex: FuzzyMatcher.previewTokenIndex($0[...]))
        }
        let metadata = Metadata(englishDisplay: localized["en"] ?? display,
                                chineseDisplay: localized["zh-Hans"] ?? display,
                                searchTargets: targets)
        lock.withLock {
            // 来源标识可以任意增长，缓存只保留有限个检索索引。
            if cache[bundleID] == nil, cache.count >= 512, let evicted = cache.keys.first { cache.removeValue(forKey: evicted) }
            cache[bundleID] = metadata
        }
        return metadata
    }
}
