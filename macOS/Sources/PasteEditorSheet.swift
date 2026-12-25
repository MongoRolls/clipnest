import AppKit

@MainActor
final class PasteEditorSheet: NSPanel, NSTextViewDelegate {
    let textView: NSTextView
    private let confirmButton: NSButton
    private let cancelButton = NSButton.rounded(L("取消"))
    private let status = NSTextField.makeLabel(size: 12, color: .secondaryLabelColor, wrapping: true)
    var onSubmit: ((String) -> Void)?

    init(text: String, directPaste: Bool) {
        let (scroll, editor) = NSScrollView.readOnlyText(text, width: 392, autohidesScrollers: true)
        textView = editor
        confirmButton = .rounded(directPaste ? L("粘贴") : L("复制"))
        super.init(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)

        title = directPaste ? L("编辑后粘贴…") : L("编辑后复制…")
        editor.setAccessibilityLabel(title)
        editor.isEditable = true
        editor.allowsUndo = true
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 6, height: 6)
        // 终端参数中的引号、双连字符和空格需要逐字保留。
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.delegate = self
        initialFirstResponder = editor

        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.fixSize(width: 392, height: 168)
        confirmButton.target = self
        confirmButton.action = #selector(submit)
        confirmButton.keyEquivalent = "\r"
        confirmButton.keyEquivalentModifierMask = .command
        cancelButton.target = self
        cancelButton.action = #selector(cancelOperation(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.keyEquivalentModifierMask = []
        status.stringValue = L("⌘↩ 确认，Esc 取消。")

        let buttons = NSStackView.make(spacing: 8, views: [NSStackView.spacer(), cancelButton, confirmButton])
        let body = NSStackView.make(.vertical, spacing: 10, views: [NSTextField.makeLabel(title, weight: .semibold), scroll])
        body.addFullWidth(status)
        body.addFullWidth(buttons)
        let container = NSView()
        container.embed(body, insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
        contentView = container
        setContentSize(container.fittingSize)
        confirmButton.isEnabled = !text.isEmpty
    }

    func textDidChange(_ notification: Notification) {
        confirmButton.isEnabled = (textView.textStorage?.length ?? 0) > 0
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if textView.hasMarkedText(), ["\r", "\u{1b}"].contains(event.charactersIgnoringModifiers) { return false }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func submit() {
        guard confirmButton.isEnabled, !textView.hasMarkedText() else { return }
        confirmButton.isEnabled = false
        cancelButton.isEnabled = false
        textView.isEditable = false
        onSubmit?(textView.string)
    }

    func showError(_ error: Error) {
        status.stringValue = error.localizedDescription
        status.textColor = .systemRed
        textView.isEditable = true
        confirmButton.isEnabled = true
        cancelButton.isEnabled = true
        makeFirstResponder(textView)
    }

    override func cancelOperation(_ sender: Any?) {
        guard cancelButton.isEnabled else { return }
        sheetParent?.endSheet(self, returnCode: .cancel)
    }
}
