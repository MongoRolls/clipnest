import AppKit

extension KeepAwakeSession.Mode {
    var title: String {
        switch self {
        case .both: L("屏幕与任务")
        case .tasks: L("仅保持任务")
        case .screen: L("仅保持屏幕")
        }
    }

    fileprivate var detail: String {
        switch self {
        case .both: L("保持屏幕常亮，并防止 Mac 因闲置而睡眠。")
        case .tasks: L("让后台任务继续运行，屏幕可自动熄灭。")
        case .screen: L("只保持屏幕常亮。亮屏期间，Mac 也不会因闲置而睡眠。")
        }
    }
}

extension KeepAwakeSession.Limit {
    var title: String { self == .unlimited ? L("不限时") : L("%ld 小时", rawValue) }
}

extension SettingsPanes {
    func buildKeepAwake(_ page: SettingsPage) {
        let controller = actions.keepAwake
        let badge = SettingsStatusBadgeView(label: L("常亮状态"))
        let start = L("开始常亮"), stop = L("停止常亮")
        let action = button(start) { _ in
            if controller.canStop { controller.stop() } else { controller.start() }
        }
        let status = page.addCard().addRow(L("屏幕常亮"), icon: "sun.max", badge: badge, action)

        let options = page.addCard(footer: L("关闭设置窗口后常亮会继续，退出 ClipNest 时停止。合盖、手动睡眠或电量过低时，Mac 仍可能睡眠。"))
        let modes = KeepAwakeSession.Mode.allCases, limits = KeepAwakeSession.Limit.allCases
        let modeTitle = L("常亮模式"), limitTitle = L("持续时间")
        let mode = popup(modes.map(\.title), label: modeTitle) { picker in
            guard modes.indices.contains(picker.indexOfSelectedItem) else { return }
            controller.select(mode: modes[picker.indexOfSelectedItem], limit: controller.session.limit)
        }
        let limit = popup(limits.map(\.title), label: limitTitle) { picker in
            guard limits.indices.contains(picker.indexOfSelectedItem) else { return }
            controller.select(mode: controller.session.mode, limit: limits[picker.indexOfSelectedItem])
        }
        let modeRow = options.addRow(modeTitle, mode)
        options.addRow(limitTitle, limit)

        onRefresh {
            let session = controller.session, canStop = controller.canStop
            if let i = modes.firstIndex(of: session.mode), mode.indexOfSelectedItem != i { mode.selectItem(at: i) }
            if let i = limits.firstIndex(of: session.limit), limit.indexOfSelectedItem != i { limit.selectItem(at: i) }
            modeRow.setSubtitle(session.mode.detail)
            for picker in [mode, limit] { setIfChanged(&picker.isEnabled, !canStop) }
            if setIfChanged(&action.title, canStop ? stop : start) { action.setAccessibilityLabel(action.title) }

            if let code = controller.errorCode {
                badge.show((L("操作失败"), .systemRed))
                status.setSubtitle(canStop ? L("未能完全停止，请重试（%d）。", code) : L("无法开始常亮（%d）。", code), color: .systemRed)
            } else if session.running {
                badge.show((L("已启用"), .systemGreen))
                if let left = session.remainingSeconds() {
                    status.setSubtitle(L("剩余 %@", Duration.seconds(left).formatted(.time(pattern: .hourMinuteSecond))))
                } else {
                    status.setSubtitle(L("不限时"))
                }
            } else {
                badge.show((L("未启用"), .secondaryLabelColor))
                status.setSubtitle(L("按系统设置自动休眠。"))
            }
        }
    }
}
