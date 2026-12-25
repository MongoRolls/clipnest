import AppKit

@MainActor
final class SettingsExcludedAppsView: SettingsAppListView {
    private var lastIDs: Set<String>?, lastLocale: Locale?
    private lazy var addButton = NSButton.rounded(L("添加 App…"), target: self, action: #selector(addApps), accessibilityLabel: L("添加忽略的应用"))
    private lazy var restoreButton = NSButton.rounded(L("恢复默认"), target: self, action: #selector(restoreDefaults), accessibilityLabel: L("恢复默认排除"))

    override init(settings: AppSettings, report: @escaping (String, Error) -> Void) {
        super.init(settings: settings, report: report)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let cur = settings.ignoredBundleIDs, loc = L10n.locale
        if lastIDs != cur || lastLocale != loc {
            (lastIDs, lastLocale) = (cur, loc)
            let defaults = AppSettings.defaultIgnoredBundleOrder.filter(cur.contains)
            let others = cur.subtracting(defaults).map { ($0, displayName(for: $0)) }
                .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }.map(\.0)
            rebuild(with: defaults + others)
        }
        setIfChanged(&restoreButton.isHidden, AppSettings.defaultIgnoredBundleIDs.isSubset(of: cur))
    }

    private func displayName(for id: String) -> String {
        let resolved = AppMetadataCache.shared.displayName(for: id)
        if resolved != id { return resolved }
        return id == "com.apple.keychainaccess" ? L("钥匙串访问") : (id == "com.apple.Passwords" ? L("密码") : id)
    }


    private func rebuild(with ids: [String]) {
        card.clearRows()
        if ids.isEmpty {
            card.addRow(row(44, [NSTextField.makeLabel(L("暂未排除任何 App"), color: .secondaryLabelColor)]))
        } else {
            for id in ids {
                addAppRow(id: id, name: displayName(for: id)) { [weak self] in self?.mutateIgnored { $0.remove(id) } }
            }
        }
        card.addRow(row(46, [addButton], [restoreButton]))
    }

    private func mutateIgnored(_ edit: (inout Set<String>) -> Void) { var ids = settings.ignoredBundleIDs; edit(&ids); settings.ignoredBundleIDs = ids; refresh() }

    @objc private func addApps() {
        selectApps(label: L("添加忽略的应用")) { [weak self] ids in self?.mutateIgnored { $0.formUnion(ids) } }
    }

    @objc private func restoreDefaults() { mutateIgnored { $0.formUnion(AppSettings.defaultIgnoredBundleIDs) } }
}
