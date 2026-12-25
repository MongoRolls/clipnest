import AppKit

func clamp<T: Comparable>(_ value: T, _ low: T, _ high: T) -> T { min(max(value, low), high) }

@MainActor
func afterMain(_ delay: TimeInterval, work: inout DispatchWorkItem?, _ body: @escaping @MainActor () -> Void) {
    work?.cancel()
    let item = DispatchWorkItem { MainActor.assumeIsolated(body) }
    work = item; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
}

@MainActor
final class PinWindowManager {
    private static var pinTitle: String { L("固定到屏幕") }
    private let service: HistoryService, settings: AppSettings
    private(set) var controllers: [PinWindowController] = [], allHidden = false
    // 递增代次作废在途异步解密与解码回调，防止 closeAll() 或退出后弹出幽灵贴图。
    private var generation: UInt64 = 0

    var onChange: (() -> Void)?, onError: ((String, Error) -> Void)?
    var count: Int { controllers.count }
    var clickThroughCount: Int { controllers.filter(\.isClickThrough).count }
    var hasClickThrough: Bool { clickThroughCount > 0 }

    init(service: HistoryService, settings: AppSettings) { (self.service, self.settings) = (service, settings) }

    @discardableResult
    func pin(image: CGImage, screenRect: NSRect? = nil, scale: CGFloat? = nil) -> PinWindowController {
        screenRect.map { present(.image(image), frame: $0) } ?? presentImage(image, near: NSEvent.mouseLocation, scale: scale)
    }

    @discardableResult
    func pin(text: String, near point: NSPoint? = nil) -> PinWindowController {
        present(.text(text, color: ClipboardColor.parse(.text(text))), frame: defaultTextFrame(for: text, near: point ?? NSEvent.mouseLocation))
    }

    func pinFromClipboard() {
        let cursor = NSEvent.mouseLocation, gen = generation
        do {
            switch try service.readClipboardForPin() {
            case .text(let t)?: pin(text: t, near: cursor)
            case .imageData(let d)?: pinImageData(d, near: cursor, gen: gen)
            case .imageFile(let url)?: pinImageFile(url, near: cursor, gen: gen)
            case nil: break
            }
        } catch { onError?(Self.pinTitle, error) }
    }

    func pin(entry: Entry) {
        let cursor = NSEvent.mouseLocation, gen = generation
        switch entry.content {
        case .text(let t):
            let pin = pin(text: t, near: cursor)
            pin.sourceEntryID = entry.id
        case .image:
            service.readPayload(for: entry.id) { [weak self] result in
                guard let self, generation == gen, !service.quitting else { return }
                switch result {
                case let .success(.image(png, _, _)): pinImageData(png, near: cursor, gen: gen, sourceEntryID: entry.id)
                case let .success(.text(t, _, _)): pin(text: t, near: cursor)
                case .success(.files): break
                case .failure(let e): onError?(Self.pinTitle, e)
                }
            }
        case .files(let paths):
            if paths.count == 1, let path = paths.first { pinImageFile(URL(fileURLWithPath: path), near: cursor, gen: gen) }
        }
    }

    func toggleAllVisibility() {
        guard !controllers.isEmpty else { return }
        allHidden.toggle()
        controllers.forEach { allHidden ? $0.window?.orderOut(nil) : $0.window?.orderFrontRegardless() }
        onChange?()
    }
    func disableAllClickThrough() { controllers.filter(\.isClickThrough).forEach { $0.setClickThrough(false) } }

    func closeAll() {
        generation &+= 1
        guard !controllers.isEmpty || allHidden else { return }
        let list = controllers; controllers.removeAll(); allHidden = false
        for c in list { c.onClose = nil; c.closePin() }
        onChange?()
    }
    func updateAppearance(_ appearance: PanelAppearance) { controllers.forEach { $0.applyAppearance(appearance) } }
    func relocalize() { controllers.forEach { $0.relocalize() } }

    static func canPin(_ entry: Entry) -> Bool {
        if case .files(let paths) = entry.content {
            return paths.count == 1 && paths.first.map { ClipImage.isImageFile(URL(fileURLWithPath: $0)) } == true
        }
        return true
    }

    private func pinImageFile(_ url: URL, near cursor: NSPoint, gen: UInt64) {
        guard ClipImage.isImageFile(url) else { return }
        decodePin(near: cursor, gen: gen, sourceEntryID: nil) {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, (1...Limits.bytes).contains(size) else {
                throw AppError(L("图片文件为空、过大或不是普通文件。"))
            }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
    }

    private func pinImageData(_ data: Data, near cursor: NSPoint, gen: UInt64, sourceEntryID: String? = nil) {
        decodePin(near: cursor, gen: gen, sourceEntryID: sourceEntryID) { data }
    }

    private func decodePin(near cursor: NSPoint, gen: UInt64, sourceEntryID: String?, data: @escaping () throws -> Data) {
        BackgroundWork.run(on: .global(qos: .userInitiated), {
            let bytes = try data()
            guard bytes.count <= Limits.bytes else { throw AppError(L("图片文件为空、过大或不是普通文件。")) }
            let src = try ClipImage.source(bytes); _ = try ClipImage.size(src)
            guard let img = ClipImage.cgImage(from: src, immediate: true, requireComplete: true) else { throw AppError(L("无法读取图片数据。")) }
            return img
        }) { [weak self] result in
            guard let self, generation == gen, !service.quitting else { return }
            switch result {
            case .success(let img):
                let pin = presentImage(img, near: cursor)
                pin.sourceEntryID = sourceEntryID
            case .failure(let e): onError?(Self.pinTitle, e)
            }
        }
    }

    private func screenInfo(near cursor: NSPoint) -> (NSScreen?, NSRect) {
        let s = NSScreen.nearest(to: cursor)
        return (s, s?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
    }

    private func presentImage(_ img: CGImage, near cursor: NSPoint, scale: CGFloat? = nil) -> PinWindowController {
        let (screen, visible) = screenInfo(near: cursor)
        let size = Self.fittedImageSize(pixelWidth: img.width, pixelHeight: img.height,
                                        scale: max(1, scale ?? screen?.backingScaleFactor ?? 2),
                                        maxSize: NSSize(width: visible.width * 0.72, height: visible.height * 0.72))
        return present(.image(img), frame: centeredFrame(size: size, near: cursor, in: visible))
    }

    private func present(_ content: PinWindowController.Content, frame: NSRect) -> PinWindowController {
        if allHidden { allHidden = false; controllers.forEach { $0.window?.orderFrontRegardless() } }
        let pin = PinWindowController(content: content, initialFrame: frame, service: service, settings: settings)
        pin.onClose = { [weak self] id in
            guard let self else { return }
            controllers.removeAll { $0.id == id }
            if controllers.isEmpty { allHidden = false }
            onChange?()
        }
        pin.onCloseAll = { [weak self] in self?.closeAll() }
        pin.onPinText = { [weak self] text in _ = self?.pin(text: text) }
        pin.onStateChange = { [weak self] in self?.onChange?() }
        pin.onError = { [weak self] in self?.onError?($0, $1) }
        controllers.append(pin); pin.window?.orderFrontRegardless(); onChange?()
        return pin
    }

    static func fittedImageSize(pixelWidth: Int, pixelHeight: Int, scale: CGFloat, maxSize: NSSize, minShortSide: CGFloat = 32) -> NSSize {
        let s = max(1, scale), w = max(1, CGFloat(pixelWidth) / s), h = max(1, CGFloat(pixelHeight) / s)
        let fit = min(max(1, maxSize.width) / w, max(1, maxSize.height) / h)
        let k = fit < 1 ? fit : (min(w, h) < minShortSide ? max(1, min(minShortSide / min(w, h), fit)) : 1)
        return NSSize(width: max(1, round(w * k)), height: max(1, round(h * k)))
    }

    func defaultTextFrame(for text: String, near cursor: NSPoint) -> NSRect {
        let v = screenInfo(near: cursor).1, maxW = min(460, v.width * 0.6), maxH = min(380, v.height * 0.6)
        let maxChars = max(10, Int(ceil((maxW - 40) / 8.5))), maxLines = max(1, Int(ceil((maxH - 64) / 20)))
        // 限制总扫描字节预算与单行前瞻上限，确保超大单行文本微秒级收敛。
        let utf8 = text.utf8, limit = utf8.index(utf8.startIndex, offsetBy: 16 * 1024, limitedBy: utf8.endIndex) ?? utf8.endIndex
        var lines = 1, longest = 0, start = utf8.startIndex
        while start < limit {
            let probe = utf8.index(start, offsetBy: maxChars * 4, limitedBy: limit) ?? limit
            let nl = utf8[start..<probe].firstIndex(of: 0x0A)
            if nl != nil || probe == utf8.endIndex {
                if longest < maxChars { longest = max(longest, text[start..<(nl ?? probe)].prefix(maxChars).count) }
                guard let nl else { break }
                lines += 1; if lines >= maxLines && longest >= maxChars { break }
                start = utf8.index(after: nl)
            } else {
                longest = maxChars
                var i = probe
                while i < limit && lines < maxLines, let next = utf8[i..<limit].firstIndex(of: 0x0A) { lines += 1; i = utf8.index(after: next) }
                break
            }
        }
        return centeredFrame(size: NSSize(width: round(clamp(CGFloat(longest) * 8.5 + 40, 260, maxW)),
                                          height: round(clamp(CGFloat(lines) * 20 + 64, 112, maxH))), near: cursor, in: v)
    }

    private func centeredFrame(size: NSSize, near pt: NSPoint, in v: NSRect) -> NSRect {
        let x = clamp(round(pt.x - size.width / 2), v.minX + 16, max(v.minX + 16, v.maxX - size.width - 16))
        let y = clamp(round(pt.y - size.height / 2), v.minY + 16, max(v.minY + 16, v.maxY - size.height - 16))
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    static func nearestScreenIndex(for point: NSPoint, in frames: [NSRect]) -> Int? { NSScreen.nearestIndex(for: point, in: frames) }
}
