import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor
struct ContentEditorTests {
    private func key(_ code: Int, _ string: String, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: 0, context: nil, characters: string,
            charactersIgnoringModifiers: string, isARepeat: false, keyCode: UInt16(code)))
    }

    private func open(_ store: TestStore, _ strings: String...) async throws -> PastePanelController {
        _ = NSApplication.shared
        _ = try store.engine.updateSettings(patch: .init(linkPreviews: false))
        for text in strings {
            _ = try store.engine.ingest(snapshot: .init(sourceAppId: "notes", sourceAppName: "Notes", text: text))
        }
        let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
        let model = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in
            Issue.record("Editing must not paste")
            return .pasted
        }
        let deck = PastePanelController(viewModel: model, frontmostPID: { nil }, reduceMotion: { true })
        deck.show()
        try await waitUntil { model.isCurrentPageReady && model.cards.count == strings.count }
        return deck
    }

    private func edit(_ deck: PastePanelController) async throws -> ContentEditor {
        let shortcut = try key(kVK_ANSI_E, "e")
        #expect(deck.handlePanelKeyDownForTesting(shortcut))
        let editor = try #require(deck.editor)
        #expect(editor.window.isVisible)
        try await waitUntil { editor.textView.isEditable }
        #expect(editor.window.firstResponder === editor.textView)
        #expect(editor.window.isKeyWindow)
        #expect(editor.window.parent === deck.searchField.window)
        #expect(editor.textView.window === editor.window)
        #expect(editor.textView.accessibilityLabel() == editor.window.title)
        #expect(editor.saveButton.window === editor.window)
        #expect(editor.message.window === editor.window)
        #expect(editor.toolButtons.allSatisfy { $0.window === editor.window })
        #expect(editor.window.sharingType == deck.panelSharingType)
        #expect(!editor.saveButton.isEnabled)
        return editor
    }

    private func checkPreviewFrame(_ editor: ContentEditor, preview: CGRect) throws {
        let frame = editor.window.frame
        #expect(frame.minX == preview.minX + PreviewPopoverGeometry.shadowInsetHorizontal)
        #expect(frame.maxX == preview.maxX - PreviewPopoverGeometry.shadowInsetHorizontal)
        #expect(frame.maxY == preview.maxY - PreviewPopoverGeometry.shadowInsetTop)
        #expect(frame.minY == preview.minY + PreviewPopoverGeometry.shadowInsetBottom + PreviewPopoverGeometry.arrowHeight)
        #expect(editor.saveButton.frame.maxX == frame.width - 8)
        #expect(editor.saveButton.frame.maxY == frame.height - 6)
        #expect(editor.message.frame.width >= frame.width - 32)
        let body = try #require(editor.textView.enclosingScrollView)
        #expect(body.frame.width == frame.width - 10)
        #expect(body.frame.height == frame.height - 44)
        if let first = editor.toolButtons.first, let last = editor.toolButtons.last {
            #expect(abs(first.frame.minX + last.frame.maxX - frame.width) <= 1)
        }
    }

    @Test func fullTextFormattingAndPasteSurvivePreviewAndReopen() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let text = "Paste 示例\n" + String(repeating: "全文 ", count: 2500) + "last"
        let deck = try await open(store, text)
        defer { deck.hide(animated: false) }
        let model = deck.viewModel
        let id = try #require(model.cards.first?.id)
        model.dispatch(.requestPreview(cardID: id))
        try await waitUntil { deck.preview.detail != nil }
        let frame = deck.preview.windowFrame
        let editor = try await edit(deck)
        #expect(!deck.preview.isVisible)
        #expect(editor.textView.string == text)
        try checkPreviewFrame(editor, preview: frame)
        #expect(editor.window.title == "编辑文本")
        #expect(editor.textView.selectedRange() == NSRange(location: 0, length: 0))
        #expect(editor.textView.isRichText)
        #expect(editor.textView.enclosingScrollView?.hasVerticalScroller == true)
        editor.textView.scrollRangeToVisible(NSRange(location: text.utf16.count, length: 0))
        #expect(editor.textView.visibleRect.minY > 0)
        editor.window.sendEvent(try key(kVK_ANSI_E, "e"))
        #expect(deck.editor === editor)
        let range = NSRange(location: 0, length: 5)
        editor.textView.setSelectedRange(range)
        editor.window.sendEvent(try key(kVK_ANSI_B, "b"))
        #expect(editor.saveButton.isEnabled)
        editor.window.sendEvent(try key(kVK_ANSI_B, "b"))
        #expect(!editor.saveButton.isEnabled)
        for (code, letter) in [(kVK_ANSI_B, "b"), (kVK_ANSI_I, "i"), (kVK_ANSI_U, "u")] {
            editor.window.sendEvent(try key(code, letter))
            #expect(editor.textView.selectedRange() == range)
        }
        let strike = try #require(editor.toolButtons.last)
        #expect(strike.sendAction(strike.action, to: strike.target))
        #expect(editor.saveButton.isEnabled)
        editor.window.sendEvent(try key(kVK_ANSI_S, "s"))
        try await waitUntil { deck.editor == nil && model.queryTask == nil }
        #expect(!deck.preview.isVisible)
        #expect(model.focusState == .browsing(selectedCardID: id))
        #expect(deck.handlePanelKeyDownForTesting(try key(kVK_Space, " ", [])))
        try await waitUntil { deck.preview.detail != nil }
        #expect(!editor.window.isVisible)
        #expect(editor.window.parent == nil)
        #expect(model.deckCards.first?.metadata == .text(characters: UInt64(text.unicodeScalars.count), lines: 2, richFormat: .rtf))
        let detail = try store.engine.loadItemDetail(id: id)
        #expect(deck.preview.detail == detail)
        let paste = try await PasteExecutor.representations(of: detail, plain: false)
        let item = try #require(paste.items.first)
        #expect(item.string(forType: .string) == text)
        let bytes = try #require(item.data(forType: .rtf))
        let formatted = try #require(NSAttributedString(rtf: bytes, documentAttributes: nil))
        #expect(formatted.string == text)
        let attributes = formatted.attributes(at: 0, effectiveRange: nil)
        let font = try #require(attributes[.font] as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains([.bold, .italic]))
        #expect(attributes[.underlineStyle] as? Int == 1)
        #expect(attributes[.strikethroughStyle] as? Int == 1)
        #expect(formatted.attribute(.underlineStyle, at: 9, effectiveRange: nil) == nil)
        let plain = try await PasteExecutor.representations(of: detail, plain: true)
        #expect(plain.items.first?.data(forType: .rtf) == nil)
        let next = try await edit(deck)
        #expect(next.toolButtons.count == 4)
        #expect(next.toolButtons.allSatisfy { $0.state == .on })
        next.textView.setSelectedRange(NSRange(location: 9, length: 1))
        #expect(next.toolButtons.allSatisfy { $0.state == .off })
        next.textView.setSelectedRange(range)
        #expect(next.toolButtons.allSatisfy { $0.state == .on })
        next.textView.insertText("discard", replacementRange: range)
        next.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(deck.editor == nil)
        #expect(!deck.preview.isVisible)
        #expect(try store.engine.loadItemDetail(id: id) == detail)
        #expect(model.focusState == .browsing(selectedCardID: id))
    }

    @Test func previewCannotReplaceTheExactTextOfANewerRevision() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "café")
        defer { deck.hide(animated: false) }
        let id = try #require(deck.viewModel.cards.first?.id)
        deck.viewModel.dispatch(.requestPreview(cardID: id))
        try await waitUntil { deck.preview.detail != nil }
        let latest = "cafe\u{301}"
        let draft = try store.engine.loadEditable(id: id)
        _ = try store.engine.editItem(version: draft.version, text: latest, rich: nil)
        let editor = try await edit(deck)
        #expect(editor.textView.string.utf16.elementsEqual(latest.utf16))
        editor.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
    }

    @Test func cancellingInPlaceLinkEditReturnsToThePreviousSelection() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "https://example.org", "selected")
        defer { deck.hide(animated: false) }
        let model = deck.viewModel
        let previous = model.focusState
        model.dispatch(.requestPreview(cardID: model.cards.last?.id))
        try await waitUntil { deck.preview.detail != nil }
        let frame = deck.preview.windowFrame
        let editor = try await edit(deck)
        try checkPreviewFrame(editor, preview: frame)
        #expect(editor.window.title == "编辑链接")
        let cancel = try #require(editor.saveButton.superview?.subviews.compactMap { $0 as? NSButton }.first { $0.title == "取消" })
        cancel.performClick(nil)
        #expect(!deck.preview.isVisible)
        #expect(model.focusState == previous)
        #expect(deck.editor == nil)
        let direct = try await edit(deck)
        #expect(direct.window.frame.size == CGSize(width: 390, height: 283))
    }

    @Test func linkValidationAndSaveUseOnlyTheRawURL() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let original = "https://example.org/a"
        let deck = try await open(store, original)
        defer { deck.hide(animated: false) }
        let editor = try await edit(deck)
        let field = editor.textView
        #expect(editor.window.title == "编辑链接")
        #expect(editor.window.frame.size == CGSize(width: 390, height: 170))
        #expect(field.selectedRange().location == original.utf16.count)
        #expect(field.string == original)
        #expect(!field.isRichText)
        #expect(editor.toolButtons.isEmpty)
        for url in ["  ", "ftp://foo", "https:///abc", "https://host/a b", "https://", " \(original) "] {
            field.selectAll(nil)
            field.insertText(url, replacementRange: field.selectedRange())
            #expect(!editor.saveButton.isEnabled)
        }
        let next = "https://example.net/b?q=hello"
        field.selectAll(nil)
        field.insertText(" \(next) ", replacementRange: field.selectedRange())
        #expect(editor.saveButton.isEnabled)
        #expect(editor.saveButton.sendAction(editor.saveButton.action, to: editor.saveButton.target))
        try await waitUntil { deck.editor == nil && deck.viewModel.cards.first?.previewText == next }
        let detail = try store.engine.loadItemDetail(id: #require(deck.viewModel.focusState.selectedCardID))
        let items = try await PasteExecutor.representations(of: detail, plain: false)
        #expect(items.items.first?.string(forType: .URL) == next)
        #expect(items.items.first?.data(forType: .rtf) == nil)
    }

    @Test func errorsKeepTheDraftAndSelectionRulesStayIntact() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "original", "duplicate", "#abcdef")
        defer { deck.hide(animated: false) }
        let model = deck.viewModel
        let shortcut = try key(kVK_ANSI_E, "e")
        _ = deck.handlePanelKeyDownForTesting(shortcut)
        #expect(deck.editor == nil)
        model.selectAllCards()
        _ = deck.handlePanelKeyDownForTesting(shortcut)
        #expect(deck.editor == nil)
        #expect(model.multipleSelection?.ids.count == 3)
        let id = try #require(model.cards.last?.id)
        model.selectCard(id)
        #expect(deck.editor == nil)
        model.dispatch(.openModal(.renameCard(cardID: id, currentTitle: nil)))
        _ = deck.handlePanelKeyDownForTesting(shortcut)
        #expect(deck.editor == nil)
        model.dispatch(.closeModal)
        let editor = try await edit(deck)
        let field = editor.textView
        field.selectAll(nil)
        field.insertText(" \n", replacementRange: field.selectedRange())
        #expect(!editor.saveButton.isEnabled)
        field.selectAll(nil)
        field.insertText("duplicate", replacementRange: field.selectedRange())
        #expect(editor.saveButton.sendAction(editor.saveButton.action, to: editor.saveButton.target))
        try await waitUntil { editor.message.stringValue.contains("已有") }
        #expect(field.string == "duplicate")
        #expect(editor.message.isHiddenOrHasHiddenAncestor == false)
        #expect(editor.saveButton.isEnabled)
        #expect(deck.editor === editor)
        field.selectAll(nil)
        field.insertText("corrected\n第二行", replacementRange: field.selectedRange())
        #expect(editor.saveButton.sendAction(editor.saveButton.action, to: editor.saveButton.target))
        try await waitUntil { deck.editor == nil && model.cards.last?.previewText == "corrected\n第二行" }
        #expect(model.cards.last?.id == id)
        #expect(model.cards.count == 3)
        #expect(try store.engine.loadItemDetail(id: id) == .text(text: "corrected\n第二行", rich: nil))
    }

    @Test(arguments: [CGFloat(160), 222])
    func clickTitleEditsInPlaceAndRespectsCompositionAndCancellation(side: CGFloat) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "body", "other")
        defer { deck.hide(animated: false) }
        let model = deck.viewModel
        let card = try #require(model.cards.last)
        let panel = try #require(deck.searchField.window)
        let root = try #require(panel.contentView)
        panel.setContentSize(CGSize(width: 800, height: side + 76))
        func click(_ point: CGPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
            }
        }
        func clickTitle() async throws -> CGPoint {
            try await waitUntil {
                root.layoutSubtreeIfNeeded()
                guard let source = findCardSource(card.id, in: root) else { return false }
                return source.bounds.width == side && source.card?.titleFrame.isEmpty == false
            }
            let source = try #require(findCardSource(card.id, in: root))
            let title = try #require(source.card?.titleFrame)
            let rect = source.convert(source.bounds, to: nil)
            let point = CGPoint(x: rect.minX + title.midX, y: rect.maxY - title.midY)
            try click(point)
            return point
        }
        func startRename() async throws -> NSTextView {
            let point = try await clickTitle()
            try await waitUntil { (panel.firstResponder as? NSTextView)?.isFieldEditor == true }
            let editor = try #require(panel.firstResponder as? NSTextView)
            let field = try #require(editor.delegate as? NSTextField)
            #expect(field.accessibilityLabel() == "卡片标题")
            #expect(!field.isBordered && !field.isBezeled && !field.drawsBackground)
            #expect(field.focusRingType == .none)
            #expect(field.textColor == (side < 208 ? NSColor.labelColor : NSColor.white))
            #expect(field.convert(field.bounds, to: nil).contains(point))
            #expect(editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count))
            #expect(model.focusState.cardTitleDraft?.id == card.id)
            return editor
        }
        #expect(!model.isSelected(card.id))
        _ = try await clickTitle()
        #expect(model.isSelected(card.id))
        #expect(model.focusState.cardTitleDraft == nil)
        let editor = try await startRename()
        #expect(editor.string == card.kind.localizedLabel)
        let field = try #require(editor.delegate as? NSTextField)
        editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: editor.selectedRange())
        for command in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:))] {
            #expect(field.delegate?.control?(field, textView: editor, doCommandBy: command) == false)
        }
        editor.insertText("  你好  ", replacementRange: editor.markedRange())
        try click(CGPoint(x: panel.frame.width / 2, y: 30))
        try await waitUntil { model.cards.last?.customTitle == "你好" }
        try await waitUntil { (try? store.engine.queryCards(filter: .init()).items.last?.customTitle) == "你好" }
        let renamed = try await startRename()
        #expect(renamed.string == "你好")
        renamed.insertText(String(repeating: "字", count: 121), replacementRange: renamed.selectedRange())
        renamed.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(model.focusState.cardTitleDraft?.exceedsLimit == true)
        panel.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(model.focusState == .browsing(selectedCardID: card.id))
        #expect(model.cards.last?.customTitle == "你好")
        let clear = try await startRename()
        clear.deleteBackward(nil)
        clear.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil { model.cards.last?.customTitle == nil && model.focusState.acceptsDeckSwitch }
        try await waitUntil {
            (try? store.engine.queryCards(filter: .init()).items.contains { $0.id == card.id && $0.customTitle == nil }) == true
        }
        #expect(try store.engine.loadItemDetail(id: card.id) == .text(text: "body", rich: nil))
    }

    @Test func contextMenuAndPreviewButtonEditTheSameCardWithoutRenamingIt() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "content", "selected")
        defer { deck.hide(animated: false) }
        let model = deck.viewModel
        let id = try #require(model.cards.last?.id)
        let panel = try #require(deck.searchField.window)
        let root = try #require(panel.contentView)
        try await waitUntil { root.layoutSubtreeIfNeeded(); return findCardSource(id, in: root) != nil }
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(findCardSource(id, in: root)?.menu(for: click))
        let item = try #require(menu.item(withTitle: "编辑"))
        #expect(item.keyEquivalent == "e")
        #expect(item.keyEquivalentModifierMask == .command)
        #expect(deck.editor == nil)
        menu.performActionForItem(at: menu.index(of: item))
        try await waitUntil { deck.editor?.textView.string == "content" }
        let editor = try #require(deck.editor)
        editor.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(model.focusState == .browsing(selectedCardID: id))
        let secondMenu = try #require(findCardSource(id, in: root)?.menu(for: click))
        #expect(secondMenu.item(withTitle: "删除") != nil)
        let rename = try #require(secondMenu.item(withTitle: "重命名"))
        secondMenu.performActionForItem(at: secondMenu.index(of: rename))
        try await waitUntil { (panel.firstResponder as? NSTextView)?.isFieldEditor == true }
        let title = try #require(panel.firstResponder as? NSTextView)
        title.insertText("new title", replacementRange: title.selectedRange())
        try await Task.sleep(for: .milliseconds(50))
        title.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await waitUntil { model.cards.contains { $0.id == id && $0.customTitle == "new title" } }
        model.dispatch(.requestPreview(cardID: id))
        try await waitUntil { deck.preview.detail != nil }
        let preview = deck.preview.panelForTesting
        let frame = preview.frame
        preview.contentView?.layoutSubtreeIfNeeded()
        // Text has one action, centred inside the rightmost header pill.
        let point = CGPoint(x: preview.frame.width - PreviewPopoverGeometry.shadowInsetHorizontal - 36,
                            y: preview.frame.height - PreviewPopoverGeometry.shadowInsetTop - PreviewPopoverGeometry.headerHeight / 2)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: preview.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            preview.sendEvent(event)
        }
        try await waitUntil { deck.editor?.textView.string == "content" }
        let previewEditor = try #require(deck.editor)
        try checkPreviewFrame(previewEditor, preview: frame)
        #expect(previewEditor.window.firstResponder === previewEditor.textView)
        #expect(!deck.preview.isVisible)
        previewEditor.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(!deck.preview.isVisible)
        #expect(model.focusState == .browsing(selectedCardID: id))
    }

    @Test func insertingFromAPasteboardAlwaysUsesThePlainRepresentation() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "sample")
        defer { deck.hide(animated: false) }
        let editor = try await edit(deck)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([.rtf, .string], owner: nil)
        board.setData(Data("{\\rtf1\\ansi\\b ignored}".utf8), forType: .rtf)
        board.setString("pasted", forType: .string)
        editor.textView.selectAll(nil)
        #expect(editor.textView.readSelection(from: board))
        #expect(editor.textView.string == "pasted")
        #expect(editor.toolButtons.allSatisfy { $0.state == .off })
    }

    @Test func editedTextPastesIntoANativeReceiverWithAndWithoutFormatting() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "original")
        defer { deck.hide(animated: false) }
        let id = try #require(deck.viewModel.cards.first?.id)
        let editor = try await edit(deck)
        editor.textView.selectAll(nil)
        editor.textView.insertText("edited", replacementRange: editor.textView.selectedRange())
        editor.textView.selectAll(nil)
        editor.window.sendEvent(try key(kVK_ANSI_U, "u"))
        editor.window.sendEvent(try key(kVK_ANSI_S, "s"))
        try await waitUntil { deck.editor == nil }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: AppIconCache(dataDirectory: store.dir),
                                       settings: try store.engine.getSettings(),
                                       source: { .init(id: "notes", name: "Notes", icon: { nil }) })
        for plain in [false, true] {
            let receiver = NSTextView()
            receiver.isRichText = true
            let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor,
                                         isTrusted: { true }, frontmostPID: { 7 }, sendPaste: {
                try #require(receiver.readSelection(from: board))
            })
            let outcome = try await executor.paste(id: id, asPlainText: plain, dismiss: {})
            #expect(outcome == .pasted)
            try #require(receiver.string == "edited")
            let underline = receiver.attributedString().attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int
            #expect((underline ?? 0) == (plain ? 0 : 1))
        }
    }

    @Test func deckAndOutsideClicksProtectAnOpenDraft() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "text")
        defer { deck.hide(animated: false) }
        let panel = try #require(deck.searchField.window as? PasteNonActivatingPanel)
        let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        var delivered = false
        panel.onBeforeMouseEvent = { _ in delivered = true; return true }
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let editor = try await edit(deck)
        let field = editor.textView
        field.insertText("draft", replacementRange: field.selectedRange())
        #expect(!deck.handleLocalClick(in: other))
        #expect(deck.viewModel.focusState.hasModalFocus)
        #expect(deck.handleLocalClick(in: panel))
        NSApp.sendEvent(click)
        #expect(!delivered)
        #expect(!deck.handleLocalClick(in: editor.window))
        #expect(field.string == "drafttext")
        editor.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(!deck.handleLocalClick(in: panel))
        NSApp.sendEvent(click)
        #expect(delivered)
        #expect(deck.isVisible)
        #expect(!deck.handleLocalClick(in: other))
        #expect(!deck.viewModel.focusState.isVisible)
    }

    @Test func screenSharingChangesKeepTheDraftWithItsDeck() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "text")
        defer { deck.hide(animated: false) }
        let editor = try await edit(deck)
        editor.textView.insertText("draft", replacementRange: editor.textView.selectedRange())
        let selection = NSRange(location: 1, length: 3)
        editor.textView.setSelectedRange(selection)
        let frame = editor.window.frame
        for show in [false, true, false, true] {
            deck.viewModel.applySettings(try store.engine.updateSettings(patch: .init(showDuringScreenSharing: show)))
            #expect(editor.window.sharingType == (show ? .readOnly : .none))
            #expect(editor.window.parent === deck.searchField.window)
            #expect(editor.window.isVisible)
            #expect(editor.window.isKeyWindow)
            #expect(editor.window.firstResponder === editor.textView)
            #expect(editor.textView.string == "drafttext")
            #expect(editor.textView.selectedRange() == selection)
            #expect(editor.window.frame == frame)
        }
        editor.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(deck.editor == nil && deck.isVisible)
    }

    @Test func caretFormattingSearchFocusAndConflict() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "alpha")
        defer { deck.hide(animated: false) }
        let model = deck.viewModel
        let id = try #require(model.cards.first?.id)
        let panel = try #require(deck.searchField.window)
        panel.sendEvent(try key(kVK_ANSI_F, "f"))
        try await waitUntil { deck.searchField.currentEditor() != nil && model.isCurrentPageReady && model.focusState.selectedCardID == id }
        let editor = try await edit(deck)
        let field = editor.textView
        deck.toggle()
        #expect(deck.editor === editor)
        #expect(deck.isVisible)
        #expect(deck.handlePanelKeyDownForTesting(try key(kVK_Escape, "\u{1b}", [])))
        #expect(deck.editor === editor)
        editor.window.sendEvent(try key(kVK_ANSI_B, "b"))
        #expect(editor.toolButtons.first?.state == .on)
        #expect(editor.toolButtons.first?.contentTintColor == .controlAccentColor)
        #expect(editor.toolButtons.last?.contentTintColor == .labelColor)
        #expect(!editor.saveButton.isEnabled)
        field.insertText("before ", replacementRange: field.selectedRange())
        #expect(field.string == "before alpha")
        let font = try #require(field.attributedString().attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        editor.window.sendEvent(try key(kVK_ANSI_A, "a"))
        #expect(field.selectedRange().length == field.string.utf16.count)
        let other = try store.engine.loadEditable(id: id)
        _ = try store.engine.editItem(version: other.version, text: "newer", rich: nil)
        editor.window.sendEvent(try key(kVK_ANSI_S, "s"))
        try await waitUntil { editor.message.stringValue.contains("更改或删除") }
        #expect(editor.textView.string == "before alpha")
        #expect(editor.window.firstResponder === field)
        #expect(try store.engine.loadItemDetail(id: id) == .text(text: "newer", rich: nil))
        editor.window.sendEvent(try key(kVK_Escape, "\u{1b}", []))
        #expect(deck.editor == nil)
        #expect(deck.searchField.currentEditor() != nil)
        #expect(panel.isKeyWindow)
    }

    @Test func nonEditableDataSourceFailsClosedAndUnsupportedKindsCannotEdit() async throws {
        _ = NSApplication.shared
        let source = ControlledDataSource()
        source.queryHandler = { _ in CardPage(items:[makeTestCard(id: "alpha")], nextCursor: nil) }
        let store = try TestStore()
        defer { try? store.remove() }
        let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: store.dir)) { _,_,_ in .pasted }
        let deck = PastePanelController(viewModel: model)
        deck.show()
        defer { deck.hide(animated: false) }
        try await waitUntil { model.focusState.selectedCardID == "alpha" }
        model.requestEdit()
        #expect(model.focusState == .browsing(selectedCardID: "alpha"))
        #expect(model.lastHUDNotice == .readFailed)
        #expect(deck.editor == nil)
        #expect(!ItemKind.files.supportsEditing)
        #expect(ItemKind.image.supportsEditing)
        #expect(!ItemKind.color.supportsEditing)
    }

    @Test func cancellingBeforeLoadAndHidingCannotReopenAnEditor() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let deck = try await open(store, "sample")
        let id = try #require(deck.viewModel.cards.first?.id)
        deck.viewModel.requestEdit(cardID: id)
        let pending = try #require(deck.editor)
        deck.hide(animated: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!pending.window.isVisible)
        #expect(!pending.textView.isEditable)
        #expect(pending.textView.string.isEmpty)
        #expect(deck.editor == nil)
    }
}

extension ContentEditorTests {
    // Sample only the requested glyphs, excluding the caret and the surrounding glass.
    private func checkInk(_ field: NSTextView, _ text: String, under appearance: NSAppearance.Name,
                          sourceLocation: SourceLocation = #_sourceLocation) throws {
        let window = try #require(field.window)
        window.appearance = NSAppearance(named: appearance)
        window.contentView?.layoutSubtreeIfNeeded()
        let range = (field.string as NSString).range(of: text)
        try #require(range.location != NSNotFound)
        let screenRect = field.firstRect(forCharacterRange: range, actualRange: nil)
        let glyphs = field.convert(window.convertFromScreen(screenRect), from: nil).insetBy(dx: 2, dy: 0)
        try #require(glyphs.width > 12)
        let pixels = try #require(field.bitmapImageRepForCachingDisplay(in: glyphs))
        field.cacheDisplay(in: glyphs, to: pixels)
        let dark = appearance == .darkAqua
        if field.isRichText && !field.hasMarkedText() {
            #expect(field.attributedString().attribute(.foregroundColor, at: range.location, effectiveRange: nil) == nil,
                    sourceLocation: sourceLocation)
        }
        let columns = (0..<pixels.pixelsWide).count { x in
            (0..<pixels.pixelsHigh).contains { y in
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.8 else { return false }
                return dark ? color.greenComponent > 0.7 : color.greenComponent < 0.3
            }
        }
        #expect(columns > pixels.pixelsWide / 4, "“\(text)”在 \(appearance.rawValue) 下不可读", sourceLocation: sourceLocation)
    }

    @Test(arguments: [false, true])
    func editorInkTracksAppearanceWithoutChangingTheDraft(link: Bool) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let original = link ? "https://example.org/Initial" : "Initial"
        let deck = try await open(store, original)
        defer { deck.hide(animated: false) }
        let id = try #require(deck.viewModel.cards.first?.id)
        let editor = try await edit(deck)
        let field = editor.textView
        for mode in [NSAppearance.Name.darkAqua, .aqua, .darkAqua] {
            try checkInk(field, "Initial", under: mode)
            #expect(!editor.saveButton.isEnabled)
        }
        field.setSelectedRange(NSRange(location: link ? "https://example.org/".utf16.count : 0, length: 0))
        field.insertText("Before", replacementRange: field.selectedRange())
        field.setSelectedRange(NSRange(location: field.string.utf16.count, length: 0))
        field.insertText("After", replacementRange: field.selectedRange())
        for word in ["Before", "Initial", "After"] {
            try checkInk(field, word, under: .darkAqua)
        }
        field.selectAll(nil)
        field.insertText(original, replacementRange: field.selectedRange())
        #expect(!editor.saveButton.isEnabled)
        let replacement = link ? "https://example.org/Updated" : "Updated"
        field.selectAll(nil)
        field.insertText(replacement, replacementRange: field.selectedRange())
        try checkInk(field, "Updated", under: .darkAqua)
        if !link {
            field.selectAll(nil)
            editor.window.sendEvent(try key(kVK_ANSI_B, "b"))
            field.setSelectedRange(NSRange(location: replacement.utf16.count, length: 0))
            try checkInk(field, "Updated", under: .darkAqua)
            editor.window.sendEvent(try key(kVK_ANSI_U, "u"))
            field.insertText("Extra", replacementRange: field.selectedRange())
            try checkInk(field, "Extra", under: .darkAqua)
        }
        #expect(editor.saveButton.isEnabled)
        editor.window.sendEvent(try key(kVK_ANSI_S, "s"))
        try await waitUntil { deck.editor == nil && deck.viewModel.queryTask == nil }
        let expected = link ? replacement : replacement + "Extra"
        let detail = try store.engine.loadItemDetail(id: id)
        let paste = try await PasteExecutor.representations(of: detail, plain: false)
        let item = try #require(paste.items.first)
        #expect(item.string(forType: .string) == expected)
        if link {
            #expect(item.data(forType: .rtf) == nil)
        } else {
            let clean = NSMutableAttributedString(string: expected, attributes: TextFormat.attributes([.bold]))
            clean.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue,
                               range: (expected as NSString).range(of: "Extra"))
            let data = try clean.data(from: NSRange(location: 0, length: clean.length),
                                      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            #expect(item.data(forType: .rtf) == data)
        }
        let reopened = try await edit(deck)
        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            try checkInk(reopened.textView, "Updated", under: mode)
            if !link { try checkInk(reopened.textView, "Extra", under: mode) }
            #expect(!reopened.saveButton.isEnabled)
        }
    }
}

extension ContentEditorTests {
    @Test(arguments: [false, true])
    func markedPinyinUsesAdaptiveInkUntilTheCandidateIsCommitted(link: Bool) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let prefix = link ? "https://example.org/" : "输入"
        let deck = try await open(store, prefix)
        defer { deck.hide(animated: false) }
        let editor = try await edit(deck)
        let field = editor.textView
        let caret = NSRange(location: prefix.utf16.count, length: 0)
        field.setSelectedRange(caret)
        let replacement = NSRange(location: NSNotFound, length: 0)
        for (mode, pinyin) in [(NSAppearance.Name.darkAqua, "zhong"), (.aqua, "zhongguo"), (.darkAqua, "zhongwen")] {
            editor.window.appearance = NSAppearance(named: mode)
            let count = pinyin.utf16.count
            let composition = NSAttributedString(string: pinyin, attributes: [
                .foregroundColor: NSColor.black, .underlineStyle: NSUnderlineStyle.single.rawValue,
                .markedClauseSegment: 0
            ])
            field.setMarkedText(composition, selectedRange: NSRange(location: count, length: 0), replacementRange: replacement)
            #expect(field.hasMarkedText())
            #expect(field.markedRange() == NSRange(location: caret.location, length: count))
            #expect(field.selectedRange().location == caret.location + count)
            try checkInk(field, pinyin, under: mode)
        }
        field.insertText("中文", replacementRange: field.markedRange())
        #expect(!field.hasMarkedText())
        #expect(field.string == prefix + "中文")
        try checkInk(field, "中文", under: .darkAqua)
        editor.window.sendEvent(try key(kVK_ANSI_S, "s"))
        try await waitUntil { deck.editor == nil }
        let id = try #require(deck.viewModel.cards.first?.id)
        let detail = try store.engine.loadItemDetail(id: id)
        if link {
            guard case let .link(value, _, _, _, _) = detail else { Issue.record("链接类型改变"); return }
            #expect(value == prefix + "中文")
        } else {
            #expect(detail == .text(text: prefix + "中文", rich: nil))
        }
    }
}
