import AppKit

extension SettingsPanes {
    func buildHistory(_ page: SettingsPage) {
        let limits = AppSettings.historyLimits, limitTitle = L("保留条数")
        let limit = popup(limits.map { L("%d 条", $0) }, label: limitTitle) { [settings, actions] p in
            guard limits.indices.contains(p.indexOfSelectedItem) else { return }
            p.isEnabled = false
            settings.setHistoryLimit(limits[p.indexOfSelectedItem]) { [weak p] out in
                guard let p else { return }
                p.isEnabled = true
                if let i = limits.firstIndex(of: settings.historyLimit) { p.selectItem(at: i) }
                if case .failure(let e) = out { actions.report(L("无法调整保留条数"), e) }
            }
        }
        let record = page.addCard(L("记录"))
        record.addRow(limitTitle, subtitle: L("调低上限会立即清理较早的普通历史，收藏记录会保留。"), limit)
        addToggle(record, L("暂停记录"), subtitle: L("开启后暂时停止收录新的剪贴板内容。"), \.paused)
        addToggle(record, L("忽略其他设备的剪贴板"), subtitle: L("跳过通过通用剪贴板从其他设备复制的内容。"), \.ignoreRemoteClipboard)
        let ocrDefault = L("在本地识别图片中的文字以便搜索，结果加密保存在历史数据库中。")
        let ocrCard = SettingsCardView()
        addToggle(ocrCard, L("搜索图片中的文字"), icon: "text.viewfinder", subtitle: L("空闲时在这台 Mac 上识别。"), \.imageOCR)
        let ocrFooter = page.addSection(L("图片文字搜索"), content: ocrCard, footer: ocrDefault)
        let excluded = SettingsExcludedAppsView(settings: settings, report: actions.report)
        page.addSection(L("已排除的 App"), content: excluded, footer: L("不会记录来自这些 App 的拷贝内容。"))
        let sizeLabel = NSTextField.makeLabel("—", color: .secondaryLabelColor)
        sizeLabel.font = Self.digitFont; sizeLabel.setAccessibilityLabel(L("数据库占用大小"))
        let clear = button(L("清空历史…")) { [actions] in actions.clearHistory($0.window) }
        let storage = page.addCard(L("存储"))
        storage.addRow(L("数据库占用"), subtitle: L("本地加密存储的历史记录与图片索引。"), sizeLabel, revealButton())
        storage.addRow(L("清空历史"), subtitle: L("收藏记录和当前系统剪贴板不会被清空。"), clear)
        let export = button(L("导出备份…")) { [actions] button in
            if let window = button.window { actions.backup?(window, true) }
        }
        let restore = button(L("导入备份…")) { [actions] button in
            if let window = button.window { actions.backup?(window, false) }
        }
        storage.addRow(L("离线加密备份"), subtitle: L("用口令备份收藏与偏好，可选择包含普通历史。"), export, restore)
        onRefreshHistory = { [actions] in
            setIfChanged(&clear.isEnabled, actions.canClearHistory())
            guard let ocrFooter else { return }
            let p = actions.ocrProgress()
            let text = p.total == 0 ? ocrDefault : p.indexed >= p.total
                ? L("已为全部 %ld 张图片建立文字索引，可在搜索框直接输入图中文字查找。", p.total)
                : L("已为 %ld / %ld 张图片建立文字索引，识别结果加密保存在历史数据库中。", p.indexed, p.total)
            setIfChanged(&ocrFooter.stringValue, text)
        }
        onRefresh { [weak self, settings] in
            if let i = limits.firstIndex(of: settings.historyLimit), limit.indexOfSelectedItem != i { limit.selectItem(at: i) }
            self?.onRefreshHistory?(); excluded.refresh(); self?.refreshDatabaseSize(into: sizeLabel)
        }
    }

    private func refreshDatabaseSize(into field: NSTextField) {
        let ticket = sizeRequest.begin(), locale = L10n.locale
        BackgroundWork.run(on: .global(qos: .utility), { [paths] in try paths.historyDatabaseSize() }) { [weak self, weak field] res in
            guard let self, let field, sizeRequest.isCurrent(ticket), field.window?.isVisible == true, L10n.locale == locale else { return }
            do { setIfChanged(&field.stringValue, ByteCountFormatter.string(fromByteCount: try res.get(), countStyle: .file)) }
            catch { setIfChanged(&field.stringValue, "—"); actions.report(L("数据库占用大小"), error) }
        }
    }
}
