import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import SwiftUI

private final class DraftTextView: NSTextView {
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        // Input methods can supply their own foreground before textDidChange.
        applyTextColor()
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.writablePasteboardTypes + [.pasteSelfOrigin]
    }

    override func writeSelection(to board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .pasteSelfOrigin { return board.setData(Data(), forType: type) }
        return super.writeSelection(to: board, type: type)
    }
}

private extension NSTextView {
    // Keep the adaptive foreground out of text storage, undo and exported RTF.
    func applyTextColor() {
        guard let layout = textLayoutManager else { return }
        layout.addRenderingAttribute(.foregroundColor, value: NSColor.textColor, for: layout.documentRange)
    }
}

@MainActor
final class ContentEditor: NSObject, NSTextViewDelegate {
    private(set) var window = PasteNonActivatingPanel(contentRect: .zero)
    private(set) lazy var textView: NSTextView = DraftTextView(usingTextLayoutManager: true)
    let saveButton = NSButton(title: "保存", target: nil, action: nil)
    let message = NSTextField(labelWithString: "")
    private(set) var toolButtons: [NSButton] = []
    private let cancelButton = NSButton(title: "取消", target: nil, action: nil)
    private let source: any ContentEditing
    enum Event {
        case invalidatedTarget
        case finished(CardSummary?)
    }

    private let onEvent: (ContentEditor, Event) -> Void
    private let link: Bool
    private let imageDraft: ImageDraft?
    private var original: NSAttributedString?
    private var version: ContentVersion?
    private var load: Task<Void, Never>?

    init(card: CardSummary, source: any ContentEditing, parent: NSPanel,
         preview: PreviewPanelController?, onEvent: @escaping (ContentEditor, Event) -> Void) {
        self.source = source
        self.onEvent = onEvent
        link = card.kind == .link
        imageDraft = card.kind == .image ? ImageDraft(raster: preview?.raster) : nil
        super.init()
        configure(parent: parent, preview: preview)
        load = Task { [weak self, previewed = preview?.detail] in
            do {
                let content = try await source.loadEditable(id: card.id)
                try Task.checkCancellation()
                try await self?.display(content, previewed: previewed)
            } catch {
                guard !Task.isCancelled, let self else { return }
                if case PasteError.NotFound = error { onEvent(self, .invalidatedTarget) }
                message.stringValue = "无法读取该条记录，请取消后重试"
            }
        }
    }

    private func configure(parent: NSPanel, preview: PreviewPanelController?) {
        let size: CGSize
        if imageDraft != nil {
            size = CGSize(width: 560, height: 380)
            window.title = "编辑图片"
        } else {
            size = CGSize(width: 390, height: link ? 170 : 283)
            window.title = link ? "编辑链接" : "编辑文本"
        }
        let frame = preview?.bubbleFrame ?? PanelLayoutGeometry.hudFrame(
            for: parent.screen?.visibleFrame ?? parent.frame, size: size, avoidingPanelFrame: parent.frame
        )
        window.setFrame(frame, display: false)
        let glass = NSGlassEffectView(frame: NSRect(origin: .zero, size: frame.size))
        glass.cornerRadius = 17
        let body = NSView(frame: glass.bounds)
        addToolbar(to: body)
        let area = NSRect(x: 5, y: 5, width: body.bounds.width - 10, height: body.bounds.height - 44)
        if let imageDraft {
            let host = NSHostingView(rootView: ImageDraftView(draft: imageDraft))
            host.frame = area
            body.addSubview(host)
        } else {
            addTextView(to: body, area: area)
            // Keep the visible content in place until the versioned read enables editing.
            if let detail = preview?.detail { showText(detail) }
        }
        message.frame = NSRect(x: 14, y: 10, width: body.bounds.width - 28, height: 18)
        message.textColor = .systemRed
        message.backgroundColor = .textBackgroundColor
        message.font = .systemFont(ofSize: 12)
        body.addSubview(message)
        glass.contentView = body
        window.contentView = glass
        attach(to: parent)
    }

    func syncSharing(with parent: NSPanel) {
        if window.sharingType != parent.sharingType { window.sharingType = parent.sharingType }
        guard window.parent !== parent || window.sharingType != parent.sharingType else { return }
        // AppKit may keep a window private after sharing is re-enabled. Move the
        // existing views so the draft and in-flight load stay with the editor.
        window.parent?.removeChildWindow(window)
        if window.sharingType != parent.sharingType {
            let replacement = PasteNonActivatingPanel(contentRect: window.frame)
            replacement.title = window.title
            let content = window.contentView
            window.contentView = nil
            window.orderOut(nil)
            replacement.contentView = content
            window = replacement
        }
        attach(to: parent)
    }

    private func attach(to parent: NSPanel) {
        window.hasShadow = true
        window.isMovable = true
        window.isMovableByWindowBackground = true
        window.sharingType = parent.sharingType
        window.interceptKey = { [weak self] event in self?.handle(event) ?? false }
        window.onCommandKey = window.interceptKey
        if imageDraft == nil { window.initialFirstResponder = textView }
        parent.addChildWindow(window, ordered: .above)
        window.level = PanelLayoutGeometry.hudWindowLevel
        window.makeKeyAndOrderFront(nil)
    }

    private func addToolbar(to body: NSView) {
        let y = body.bounds.height - 33
        cancelButton.frame = NSRect(x: 8, y: y, width: 60, height: 27)
        saveButton.frame = NSRect(x: body.bounds.width - 68, y: y, width: 60, height: 27)
        for button in [cancelButton, saveButton] {
            button.target = self
            button.bezelStyle = .rounded
            body.addSubview(button)
        }
        cancelButton.action = #selector(cancel)
        saveButton.action = #selector(save)
        saveButton.bezelColor = .controlAccentColor
        saveButton.isEnabled = false
        guard !link else { return }
        let tools = imageDraft == nil
            ? TextFormat.allCases.map { ($0.rawValue, $0.label) }
            : [("rotate.left", "向左旋转 90°"), ("rotate.right", "向右旋转 90°")]
        let groupWidth = CGFloat(tools.count * 39 - 6)
        for (index, tool) in tools.enumerated() {
            let icon = NSImage(systemSymbolName: tool.0, accessibilityDescription: tool.1)!
            let button = NSButton(image: icon, target: self, action: #selector(toolClicked))
            button.bezelStyle = .accessoryBarAction
            button.isBordered = false
            button.toolTip = tool.1
            button.isEnabled = false
            let x = (body.bounds.width - groupWidth) / 2 + CGFloat(index * 39)
            button.frame = NSRect(x: x.rounded(), y: y, width: 33, height: 27)
            toolButtons.append(button)
            body.addSubview(button)
        }
    }

    private func addTextView(to body: NSView, area: NSRect) {
        let scroll = NSScrollView(frame: area)
        scroll.hasVerticalScroller = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        scroll.layer?.masksToBounds = true
        textView.frame = scroll.contentView.bounds
        textView.isEditable = false
        textView.isRichText = !link
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = .width
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.setAccessibilityLabel(window.title)
        scroll.documentView = textView
        body.addSubview(scroll)
    }

    private func display(_ content: EditableContent, previewed: ItemDetail?) async throws {
        switch content.detail {
        case let .image(path, _, _, _):
            let url = URL(fileURLWithPath: path)
            if imageDraft?.raster?.url != url {
                imageDraft?.raster = try await ImageRaster.load(url)
            }
        case let .text(text, _), let .link(text, _, _, _, _):
            // Swift String equality permits canonically equivalent but different drafts.
            if previewed != content.detail || !textView.string.utf16.elementsEqual(text.utf16) {
                showText(content.detail)
            }
            textView.isEditable = true
            textView.setSelectedRange(NSRange(location: link ? textView.string.utf16.count : 0, length: 0))
            textView.delegate = self
            updateFormats()
        default: return
        }
        version = content.version
        for button in toolButtons { button.isEnabled = true }
    }

    private func showText(_ detail: ItemDetail) {
        let initial: NSAttributedString
        switch detail {
        case let .text(text, rich): initial = TextFormat.decode(text, rich: rich)
        case let .link(url, _, _, _, _): initial = TextFormat.decode(url, rich: nil)
        default: return
        }
        original = initial
        textView.textStorage?.setAttributedString(initial)
        textView.applyTextColor()
    }

    func dismiss() {
        load?.cancel()
        window.orderOut(nil)
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard imageDraft != nil || !textView.hasMarkedText() else { return false }
        if Int(event.keyCode) == kVK_Escape {
            cancel()
            return true
        }
        if event.modifierFlags.shortcutFlags == .command, Int(event.keyCode) == kVK_ANSI_S {
            save()
            return true
        }
        guard imageDraft == nil else { return false }
        return PastePanelController.handleTextEditing(event, editor: textView) || command(event)
    }

    private func command(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.shortcutFlags == .command else { return false }
        switch Int(event.keyCode) {
        case kVK_ANSI_E: window.makeFirstResponder(textView)
        case kVK_ANSI_B: toggle(.bold)
        case kVK_ANSI_I: toggle(.italic)
        case kVK_ANSI_U: toggle(.underline)
        default: return false
        }
        return true
    }

    private var selectionStyles: Set<TextFormat> {
        let range = textView.selectedRange()
        let attributes = range.length == 0 ? textView.typingAttributes :
            textView.attributedString().attributes(at: range.location, effectiveRange: nil)
        return TextFormat.styles(attributes)
    }

    func textViewDidChangeSelection(_ notification: Notification) { updateFormats() }

    private func updateFormats() {
        let selected = selectionStyles
        for (format, button) in zip(TextFormat.allCases, toolButtons) {
            button.state = selected.contains(format) ? .on : .off
            button.contentTintColor = button.state == .on ? .controlAccentColor : .labelColor
        }
    }

    @objc private func toolClicked(_ button: NSButton) {
        guard button.isEnabled, let index = toolButtons.firstIndex(of: button) else { return }
        if let imageDraft {
            imageDraft.rotate(right: index == 1)
            message.stringValue = ""
            message.drawsBackground = false
            saveButton.isEnabled = imageDraft.clockwiseQuarters != 0
        } else {
            toggle(TextFormat.allCases[index])
        }
    }

    private func toggle(_ format: TextFormat) {
        guard !link, textView.isEditable, !textView.hasMarkedText() else { return }
        let selection = textView.selectedRange()
        var current = selectionStyles
        if selection.length == 0 {
            current.formSymmetricDifference([format])
            textView.typingAttributes = TextFormat.attributes(current)
        } else {
            let selected = textView.attributedString().attributedSubstring(from: selection)
            let changed = TextFormat.normalized(selected, toggle: format, enabled: !current.contains(format))
            textView.insertText(changed, replacementRange: selection)
            textView.setSelectedRange(selection)
        }
        window.makeFirstResponder(textView)
        updateFormats()
    }

    func textDidChange(_ notification: Notification) {
        textView.applyTextColor()
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        message.stringValue = validationMessage(text)
        message.drawsBackground = !message.stringValue.isEmpty
        saveButton.isEnabled = message.stringValue.isEmpty && changed(text)
    }

    private func changed(_ trimmed: String) -> Bool {
        guard let original else { return false }
        if link { return trimmed != original.string.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard textView.string.utf16.elementsEqual(original.string.utf16) else { return true }
        return !TextFormat.normalized(textView.attributedString()).isEqual(to: original)
    }

    private func validationMessage(_ text: String) -> String {
        if text.isEmpty { return "内容不能为空" }
        guard link else { return "" }
        guard let url = LinkWebPreviewView.previewableURL(from: text),
              url.host?.isEmpty == false,
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              (0...65535).contains(url.port ?? 0) else { return "请输入完整的 http 或 https 网址" }
        return ""
    }

    @objc private func cancel() {
        if cancelButton.isEnabled { onEvent(self, .finished(nil)) }
    }

    @objc private func save() {
        guard saveButton.isEnabled, imageDraft != nil || !textView.hasMarkedText(), let version else { return }
        setSaving(true)
        Task {
            do {
                let card = try await source.editItem(version: version, change: pendingEdit())
                onEvent(self, .finished(card))
            } catch {
                if case PasteError.EditConflict = error { onEvent(self, .invalidatedTarget) }
                setSaving(false)
                message.stringValue = Self.failure(error)
                message.drawsBackground = true
                if imageDraft == nil { window.makeFirstResponder(textView) }
            }
        }
    }

    private func pendingEdit() throws -> ContentEdit {
        if let imageDraft { return .rotateImage(clockwiseQuarters: imageDraft.clockwiseQuarters) }
        let rich = link ? nil : try TextFormat.payload(TextFormat.normalized(textView.attributedString()))
        return .text(textView.string, rich)
    }

    private func setSaving(_ saving: Bool) {
        cancelButton.isEnabled = !saving
        saveButton.isEnabled = !saving
        if imageDraft == nil { textView.isEditable = !saving }
        for button in toolButtons { button.isEnabled = !saving }
    }

    static func failure(_ error: Error) -> String {
        switch error {
        case TextFormat.EncodingError.lossy: "含有无法无损保存的字符，请检查正文"
        case PasteError.EditConflict: "卡片已更改或删除，请重新打开"
        case PasteError.DuplicateContent: "已有相同内容的卡片"
        case PasteError.ContentTooLarge: "内容超出单条记录大小限制"
        case PasteError.InvalidInput: "请检查内容或网址"
        default: "未能保存更改，请重试"
        }
    }
}
