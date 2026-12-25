import AppKit
import UniformTypeIdentifiers

extension HistoryPanelController {
    func openTransforms() {
        guard isInteractive, let selected else { return }
        transformSelection = (selected.id, search.stringValue)
        search.stringValue = ""
        refresh(resetSelection: true)
        window.makeFirstResponder(search)
    }

    func closeTransforms() {
        guard let selection = transformSelection else { return }
        transformSelection = nil
        pendingSelection = .entry(selection.entryID)
        search.stringValue = selection.query
        refresh(resetSelection: true)
    }

    func transformMenu(for entry: Entry) -> NSMenu {
        let menu = NSMenu()
        for action in EntryTransform.available(for: entry.content) {
            let item = menu.addItem(withTitle: action.title, action: #selector(transformMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = action.rawValue
        }
        return menu
    }

    @objc private func transformMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let action = EntryTransform(rawValue: raw), let entry = selected else { return }
        performTransform(action, id: entry.id)
    }

    func performTransform(_ action: EntryTransform, id: String) {
        guard isInteractive, let entry = currentList.first(where: { $0.id == id }) else { return }
        let ticket = presentation.ticket, request = transformRequest.begin()
        func stillSelected() -> Bool {
            presentation.isCurrent(ticket) && transformRequest.isCurrent(request) && isActiveWindow && isInteractive
                && (transformSelection?.entryID ?? selected?.id) == id
        }
        func fail(_ error: Error) { onError?(action.title, error); showError(error) }
        switch action {
        case .reveal:
            guard case .files(let paths) = entry.content else { return }
            let urls = paths.map { URL(fileURLWithPath: $0) }
            guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return fail(AppError(L("所选文件已不存在。"))) }
            hide()
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        case .savePNG:
            service.readPayload(for: id) { result in
                guard stillSelected() else { return }
                do {
                    guard case .image(let data, _, _) = try result.get() else { throw AppError(L("所选记录没有图片。")) }
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [.png]
                    panel.nameFieldStringValue = "ClipNest.png"
                    panel.beginSheetModal(for: self.window) { response in
                        guard response == .OK, let url = panel.url, stillSelected() else { return }
                        BackgroundWork.run(on: .global(qos: .utility), { try data.write(to: url, options: .atomic) }) { result in
                            if case .failure(let error) = result { fail(error) }
                        }
                    }
                } catch { fail(error) }
            }
        default:
            BackgroundWork.run(on: .global(qos: .userInitiated), { try action.transformed(entry.content) }) { result in
                guard stillSelected() else { return }
                switch result {
                case .success(let payload): self.copy(entry, payload: payload, promote: false)
                case .failure(let error): fail(error)
                }
            }
        }
    }

    func makeCommandContext() -> PanelCommandContext {
        PanelCommandContext(paused: settings.paused, directPaste: settings.directPaste,
                            plainText: settings.plainTextByDefault, imageOCR: settings.imageOCR)
    }
}
