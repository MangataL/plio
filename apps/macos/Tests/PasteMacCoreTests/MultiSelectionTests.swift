import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor
struct MultiSelectionTests {
    let source = ControlledDataSource()
    let a = Pinboard(id: "a", name: "蓝板", color: .blue, position: 0, itemCount: 1)
    let b = Pinboard(id: "b", name: "灰板", color: .gray, position: 1, itemCount: 0)
    let four = ["one", "two", "three", "four"].map { makeTestCard(id: $0) }

    private func panel(cards: [CardSummary]? = nil,
                       paste: @escaping PanelViewModel.SelectionPasteHandler = { _, _, _, _, _, _ in .pasted })
        async throws -> PanelViewModel {
        source.boards = [a, b]
        let initial = cards ?? four
        source.queryHandler = { _ in CardPage(items: initial, nextCursor: nil) }
        let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory),
                                   pasteHandler: paste)
        model.openPanel(targetPID: 101)
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        return model
    }

    @Test func pasteStackAddsMenuSnapshotOnlyIfStillCurrentAndDismissesAfterHandoff() async throws {
        let model = try await panel()
        defer { model.closePanel() }
        var received = [String]()
        model.onAddToStack = { cards in received.append(contentsOf: cards.map(\.id)); return true }
        model.onDismissPanel = { received.append("dismiss") }
        model.selectCard("four")
        model.selectCard("one", toggling: true)
        let stale = try #require(model.batchActionGroups.flatMap { $0 }.first { $0.title == "加入 Plio Stack" })
        model.selectCard("three", toggling: true)
        stale.perform()
        #expect(received.isEmpty)
        let action = try #require(model.batchActionGroups.flatMap { $0 }.first { $0.title == "加入 Plio Stack" })
        action.perform()
        #expect(received == ["four", "one", "three", "dismiss"])
        #expect(!model.focusState.isVisible)
    }

    @Test func keepingPanelOpenStepsFromStackFocusWithoutLosingSearch() async throws {
        let model = try await panel()
        defer { model.closePanel() }
        model.dispatch(.activateSearch(initialText: "sample"))
        await model.queryTask?.value
        var settings = try await source.getSettings()
        settings.keepPanelOpenAfterAddingToStack = true
        model.applySettings(settings)
        var batches = [[String]]()
        model.onAddToStack = { cards in batches.append(cards.map(\.id)); return true }
        model.selectCard("four")
        model.selectCard("one", toggling: true)
        model.addToStack()
        #expect(model.selectedCardIDs == ["two"])
        #expect(model.scrollTarget?.cardID == "two")
        let owner = UUID()
        model.dragCoordinator.updateCardStripViewport(CGRect(x: 0, y: 0, width: 500, height: 150), owner: owner)
        model.dragCoordinator.updateCardSlot(.init(slotIndex: 2, frame: CGRect(x: 300, y: 0, width: 140, height: 140)),
                                             for: "three", owner: owner)
        let before = model.scrollTarget
        model.addToStack()
        #expect(model.selectedCardIDs == ["three"])
        #expect(model.scrollTarget == before)
        model.addToStack(cardID: "one")
        #expect(model.selectedCardIDs == ["two"])
        model.addToStack(cardID: "four")
        #expect(model.selectedCardIDs == ["four"])
        #expect(batches == [["four", "one"], ["two"], ["one"], ["four"]])
        #expect(model.focusState.searchState?.isEditing == true)
        #expect(model.focusState.searchState?.query == "sample")
        model.onAddToStack = { _ in false }
        model.selectCard("two", toggling: true)
        model.addToStack()
        #expect(model.selectedCardIDs == ["four", "two"])
    }

    @Test func stackUsesContextCardAndAllowsRejectedHandoffToKeepPanelOpen() async throws {
        let model = try await panel()
        defer { model.closePanel() }
        model.selectCard("one")
        var ids = [String]()
        model.onAddToStack = { cards in ids = cards.map(\.id); return false }
        model.addToStack(cardID: "three")
        #expect(ids == ["three"])
        #expect(model.focusState.isVisible)
        model.dispatch(.openModal(.renameCard(cardID: "one", currentTitle: nil)))
        model.addToStack()
        #expect(ids == ["three"])
    }

    @Test func singleAndBatchNativeMenusBothSendTheShownOrderToStack() async throws {
        _ = NSApplication.shared
        let model = try await panel()
        let deck = PastePanelController(viewModel: model)
        deck.show()
        defer { deck.hide(animated: false) }
        let root = try #require(deck.searchField.window?.contentView)
        func findSource(_ view: NSView) -> CardDragSource.SourceView? {
            if let source = view as? CardDragSource.SourceView, source.card?.card.id == "two" { return source }
            return view.subviews.lazy.compactMap(findSource).first
        }
        try await waitUntil { root.layoutSubtreeIfNeeded(); return findSource(root) != nil && model.isCurrentPageReady }
        var batches = [[String]]()
        model.onAddToStack = { cards in batches.append(cards.map(\.id)); return false }
        var shortcut = try HotkeyShortcut.parse("⇧⌘C")
        model.stackShortcut = { shortcut }
        func invokeMenu(key: String, modifiers: NSEvent.ModifierFlags) throws {
            let view = try #require(findSource(root))
            let event = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            let menu = try #require(view.menu(for: event))
            if model.multipleSelection == nil {
                let preview = try #require(menu.item(withTitle: "预览"))
                #expect(preview.keyEquivalent == " ")
                #expect(preview.keyEquivalentModifierMask.isEmpty)
            }
            let action = menu.indexOfItem(withTitle: "加入 Plio Stack")
            try #require(action >= 0)
            #expect(menu.items[action].keyEquivalent == key)
            #expect(menu.items[action].keyEquivalentModifierMask == modifiers)
            menu.performActionForItem(at: action)
        }
        try invokeMenu(key: "c", modifiers: [.shift, .command])
        shortcut = try HotkeyShortcut.parse("ctrl+opt+k")
        model.selectCard("three")
        model.selectCard("two", toggling: true)
        try invokeMenu(key: "k", modifiers: [.control, .option])
        #expect(batches == [["two"], ["three", "two"]])
    }

    @Test func orderedTogglesAnchorRangeShrinksAndEscapeCollapses() async throws {
        let model = try await panel()
        defer { model.closePanel() }
        model.selectCard("three")
        model.selectCard("one", toggling: true)
        model.selectCard("four", toggling: true)
        #expect(model.selectedCardIDs == ["three", "one", "four"])
        model.selectCard("one", toggling: true)
        #expect(model.selectedCardIDs == ["three", "four"])
        model.selectCard("one", extending: true)
        #expect(model.selectedCardIDs == four.map(\.id))
        #expect(model.focusState.selectedCardID == "one")
        model.extendSelection(delta: 1)
        #expect(model.selectedCardIDs == ["two", "three", "four"])
        #expect(model.scrollTarget?.cardID == "two")
        model.dispatch(.escape(hasMarkedText: false))
        #expect(model.selectedCardIDs == ["two"])
        #expect(model.focusState.isVisible)
        model.selectAllCards()
        model.collapseSelection()
        #expect(model.selectedCardIDs == ["four"])
        #expect(model.scrollTarget?.cardID == "four")
        model.selectAllCards()
        model.dispatch(.moveSelection(delta: -1))
        #expect(model.selectedCardIDs == ["three"])
        model.selectAllCards()
        model.dispatch(.escape(hasMarkedText: false))
        model.dispatch(.escape(hasMarkedText: false))
        #expect(!model.focusState.isVisible)
    }

    @Test(arguments: [PlainTextModifier.shift, .command])
    func plainTextDoubleClickStillTargetsJustTheClickedCard(modifier: PlainTextModifier) async throws {
        _ = NSApplication.shared
        var pasted = [[String]]()
        let model = try await panel { ids, plain, copyOnly, _, _, _ in
            #expect(plain && !copyOnly)
            pasted.append(ids)
            return .pasted
        }
        defer { model.closePanel() }
        var settings = try await source.getSettings()
        settings.plainTextKey = modifier
        model.applySettings(settings)
        let page = try #require(model.displayedPage)
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 50, height: 50),
                             styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        let view = CardDragSource.SourceView()
        view.card = CardDragSource(card: four[2], model: model, pageVersion: page.version, menu: { NSMenu() })
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func event(_ type: NSEvent.EventType, count: Int) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 25, y: 25),
                modifierFlags: modifier.eventFlag, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        }
        for count in 1...2 {
            view.mouseDown(with: try event(.leftMouseDown, count: count))
            view.mouseUp(with: try event(.leftMouseUp, count: count))
            if count == 1 { #expect(model.multipleSelection != nil) }
        }
        try await waitUntil { pasted.count == 1 }
        #expect(pasted == [["three"]])
        #expect(model.selectedCardIDs == ["three"])
    }

    @Test func captureRefreshRetainsOrderAndFilterChangeRevokesActions() async throws {
        let model = try await panel()
        defer { model.closePanel() }
        model.selectCard("four")
        model.selectCard("two", toggling: true)
        let extra = makeTestCard(id: "capture", updatedAt: 10_000)
        let refreshed = [extra] + four
        source.queryHandler = { _ in CardPage(items: refreshed, nextCursor: nil) }
        model.engineDidUpdateItem(extra, cause: .capture)
        await model.queryTask?.value
        #expect(model.selectedCardIDs == ["four", "two"])
        #expect(model.focusState.selectedCardID == "two")
        #expect(model.cards.first?.id == extra.id)
        let stale = try #require(model.batchActionGroups.flatMap { $0 }.first { $0.title == "删除" })
        let removed = refreshed.filter { $0.id != "two" }
        source.queryHandler = { _ in CardPage(items: removed, nextCursor: nil) }
        model.engineDidChangeHistory()
        await model.queryTask?.value
        #expect(model.selectedCardIDs == ["four"])
        model.selectAllCards()
        model.dispatch(.activateSearch(initialText: "sample"))
        #expect(model.multipleSelection == nil)
        await model.queryTask?.value
        model.selectAllCards()
        stale.perform()
        #expect(model.cards.count == removed.count)
        model.dispatch(.selectDeck(.pinboard(id: b.id)))
        #expect(model.multipleSelection == nil)
    }

    @Test func commandTargetSelectionIMEAndQuickPasteStayIndependent() async throws {
        var calls = [[String]]()
        var copied = [Bool]()
        let model = try await panel { ids, _, copyOnly, target, current, _ in
            #expect(current() && target == 101)
            calls.append(ids)
            copied.append(copyOnly)
            return .pasted
        }
        defer { model.closePanel() }
        model.selectCard("three")
        model.selectCard("one", toggling: true)
        model.dispatch(.confirmPrimary(plainText: false, hasMarkedText: true))
        model.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        try await waitUntil { calls.count == 1 }
        model.dispatch(.quickPaste(slot: 2, plainText: false))
        try await waitUntil { calls.count == 2 }
        model.pasteSelection(copyOnly: true)
        try await waitUntil { calls.count == 3 }
        #expect(calls == [["three", "one"], ["two"], ["three", "one"]])
        #expect(copied == [false, false, true])
    }

    @Test func searchDefersSelectAllToEditorAndCopiesExplicitCardSelection() async throws {
        _ = NSApplication.shared
        var copied = [[String]]()
        let model = try await panel { ids, _, copyOnly, _, _, _ in
            #expect(copyOnly)
            copied.append(ids)
            return .copied
        }
        defer { model.closePanel() }
        let controller = PastePanelController(viewModel: model)
        func command(_ key: Int, _ text: String) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(key)))
            return controller.handlePanelKeyDownForTesting(event)
        }
        #expect(try command(kVK_ANSI_A, "a"))
        #expect(model.selectedCardIDs == four.map(\.id))
        model.dispatch(.activateSearch(initialText: "sam"))
        await model.queryTask?.value
        try await waitUntil { controller.searchField.currentEditor() != nil }
        let editor = try #require(controller.searchField.currentEditor() as? NSTextView)
        #expect(try command(kVK_ANSI_A, "a"))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 3))
        #expect(model.selectedCardIDs == ["one"])
        model.selectCard("two", toggling: true)
        try #require(!controller.shouldCopyCards(in: editor))
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        try #require(controller.shouldCopyCards(in: editor))
        // Exercise only the card handler. The native editor's copy(_:)
        // writes to the general pasteboard, even in a hidden test window.
        model.pasteSelection(copyOnly: true)
        try await waitUntil { copied.count == 1 }
        #expect(copied == [["one", "two"]])
    }

    @Test func changedSelectionInvalidatesInFlightPaste() async throws {
        var validate: (() -> Bool)?
        let model = try await panel { _, _, _, _, current, _ in
            validate = current
            return .copied
        }
        defer { model.closePanel() }
        model.selectAllCards()
        model.pasteSelection()
        try await waitUntil { validate != nil }
        #expect(validate?() == true)
        model.selectCard("three")
        #expect(validate?() == false)
    }

    @Test func triStateChangesAreReversibleAndFailureRollsBackTheWholeBatch() async throws {
        var cards = four
        cards[0].pinboardIds = [a.id]
        let model = try await panel(cards: cards)
        defer { model.closePanel() }
        model.selectCard("two", toggling: true)
        let membership = BatchMembership(boardID: a.id, cards: cards)
        #expect(membership == .partial)
        #expect(membership.nextOverride(nil) == true)
        #expect(membership.nextOverride(true) == false)
        #expect(membership.nextOverride(false) == nil)
        #expect(BatchMembership(boardID: b.id, cards: cards) == .none)
        var sent = [[String]]()
        source.onBatch = { ids, action in
            sent.append(ids)
            #expect(action == .setPinboards(addTo: ["a", "b"], removeFrom: [], requireRetained: ids))
            throw PasteError.Storage(message: "database write failed")
        }
        model.updateMemberships(ids: ["one", "two"], add: ["a", "b"], remove: [])
        #expect(model.pinboards.map(\.itemCount) == [2, 2])
        #expect(BatchMembership(boardID: b.id, cards: Array(model.cards.prefix(2))) == .all)
        try await waitUntil { model.lastHUDNotice != nil }
        #expect(sent == [["one", "two"]])
        #expect(model.cards == cards)
        #expect(model.pinboards == [a, b])
        #expect(model.selectedCardIDs == ["one", "two"])
        #expect(model.dragCoordinator.recentlyDroppedPinboardID == nil)
    }

    @Test func lastReferenceRequiresConfirmationAndHistoryRemovalPreservesPinnedCards() async throws {
        var cards = four
        cards[0].pinboardIds = [a.id]
        cards[0].inHistory = false
        cards[1].pinboardIds = [a.id, b.id]
        let model = try await panel(cards: cards)
        defer { model.closePanel() }
        model.dispatch(.selectDeck(.pinboard(id: a.id)))
        await model.queryTask?.value
        let ids = ["one", "two"]
        model.selectCard("two", extending: true)
        model.dispatch(.deleteCard(cardID: nil))
        guard case let .modal(.batch(.confirm(confirmed, action)), _) = model.focusState else {
            Issue.record("Missing last-reference confirmation")
            return
        }
        #expect(confirmed == ids)
        #expect(action == .setPinboards(addTo: [], removeFrom: ["a"], requireRetained: ["two"]))
        model.dispatch(.closeModal)
        #expect(model.cards.count == 4)
        #expect(model.selectedCardIDs == ids)
        model.removeSelectedCards(permanently: true)
        guard case .modal(.batch(.confirm(_, .deletePermanently)), _) = model.focusState else {
            Issue.record("Permanent deletion needs confirmation")
            return
        }
        model.dispatch(.closeModal)
        model.dispatch(.selectDeck(.history))
        await model.queryTask?.value
        var submitted: CardBatchAction?
        source.onBatch = { _, action in submitted = action; return true }
        model.selectCard("two")
        model.selectCard("three", toggling: true)
        model.dispatch(.deleteCard(cardID: nil))
        #expect(model.cards.map(\.id) == ["one", "four"])
        #expect(model.focusState.selectedCardID == "four")
        #expect(model.scrollTarget?.cardID == "four")
        #expect(model.multipleSelection == nil)
        try await waitUntil { submitted != nil }
        #expect(submitted == .removeFromHistory(requireRetained: ["two"]))
    }

    @Test func explicitCardSelectionOverridesSearchSuggestionButArrowCanRefocusIt() async throws {
        var pasted = [[String]]()
        let model = try await panel { ids, _, _, _, _, _ in pasted.append(ids); return .pasted }
        defer { model.closePanel() }
        model.dispatch(.activateSearch(initialText: "蓝"))
        await model.queryTask?.value
        model.dispatch(.moveSuggestion(delta: 1))
        try #require(model.focusState.searchState?.highlightedSuggestionID != nil)
        model.selectCard("two")
        model.selectCard("four", toggling: true)
        #expect(model.focusState.searchState?.highlightedSuggestionID == nil)
        model.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        try await waitUntil { pasted == [["two", "four"]] }
        model.dispatch(.moveSuggestion(delta: 1))
        model.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        #expect(model.currentQueryFilter.scope == .pinboard(id: a.id))
        #expect(model.multipleSelection == nil)
    }

    @Test func previewTruncatesWithoutReadingTheRestOrTruncatingCopy() async throws {
        let text = String(repeating: "中文", count: MergedTextPreview.limit)
        var read = [String]()
        source.onDetail = { id in
            read.append(id)
            return .text(text: id == "one" ? text : id, rich: nil)
        }
        let ids = ["one", "two"]
        let preview = try await MergedTextPreview.load(ids: ids, from: source)
        #expect(preview?.truncated == true)
        #expect(preview?.text.count == MergedTextPreview.limit)
        #expect(read == ["one"])
        let payload = try await source.dragPayload(ids: ids)
        #expect(payload.items.first?.string(forType: .string) == text + "\ntwo")
    }

    @Test func groupPaletteIsInlineAndExposesTheCurrentSwatch() async throws {
        _ = NSApplication.shared
        let model = try await panel()
        defer { model.closePanel() }
        let menu = try #require(PinboardMenuSource(model: model, board: b).makeMenu())
        #expect(menu.items.prefix(2).map(\.title) == ["重命名", "删除分组"])
        #expect(menu.items[2].isSeparatorItem)
        let palette = try #require(menu.items.last?.submenu)
        #expect(palette.presentationStyle == .palette)
        #expect(palette.selectionMode == .selectOne)
        #expect(palette.items.count == PinboardColor.palette.count)
        let gray = try #require(palette.items.last)
        #expect(palette.selectedItems == [gray])
    }

    @Test func previewAndOptimisticReorderUseTheSameGrabOffset() async throws {
        let model = try await panel()
        defer { model.closePanel() }
        model.dispatch(.selectDeck(.pinboard(id: a.id)))
        await model.queryTask?.value
        model.selectCard("three")
        model.selectCard("one", toggling: true)
        let ids = model.selectedCardIDs
        let drag = model.dragCoordinator
        let owner = UUID()
        let sender = NSObject()
        drag.activateCardOwner(owner)
        drag.updateCardStripViewport(CGRect(x: 0, y: 0, width: 800, height: 220), owner: owner)
        for (index, card) in four.enumerated() {
            let frame = CGRect(x: index * 200, y: 0, width: 190, height: 200)
            drag.updateCardSlot(.init(slotIndex: index, frame: frame), for: card.id, owner: owner)
        }
        drag.beginDrag(cardID: "one", source: sender, cardIDs: ids)
        let target = drag.updateDrag(cardID: "one", source: sender, at: CGPoint(x: 700, y: 100),
                                     allowsPinboardDrop: true, allowsReorder: true, committedCardIDs: four.map(\.id))
        #expect(target == .reorder(toIndex: 2))
        let preview = drag.displayedCards(model.cards, id: \.id)
        model.moveCardInActivePinboard(cardID: "one", to: 2)
        #expect(model.cards == preview)
        #expect(preview.map(\.id) == ["two", "four", "three", "one"])
    }

    @Test func clipboardMergesRawValuesWithoutExtraPasteEventsAndFailsClosed() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let engine = store.engine
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: AppIconCache(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        var sends = 0
        let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { true },
                                     frontmostPID: { 101 }, sendPaste: { sends += 1 })
        var ids = [String]()
        for value in ["https://example.org/", "原文\n第二行", "#ff0000"] {
            guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "Test", text: value))
            else { Issue.record("Expected a new card"); return }
            ids.append(card.id)
        }
        _ = try engine.renameItem(id: ids[1], title: "显示名称")
        let copied = try await executor.paste(ids: ids, asPlainText: false, copyOnly: true, target: 101, isCurrent: { true }) {}
        #expect(copied == .copied && sends == 0)
        #expect(board.string(forType: .string) == "https://example.org/\n原文\n第二行\n#ff0000")
        #expect(try await monitor.poll() == nil)
        let pasted = try await executor.paste(ids: ids, asPlainText: false, copyOnly: false, target: 101, isCurrent: { true }) {}
        #expect(pasted == .pasted && sends == 1)
        #expect(try engine.queryCards(filter: .init()).items.map(\.id) == ids)
        let before = board.changeCount
        let missing = PasteExecutor(engine: engine, board: board, monitor: monitor, readDetail: { id in
            id == ids[1] ? .files(files: [.init(path: "/gone", exists: false)]) : .text(text: "valid", rich: nil)
        })
        let error = try await missing.paste(ids: ids, asPlainText: false, copyOnly: true, target: 101, isCurrent: { true }) {}
        #expect(error == .missingFiles)
        #expect(board.changeCount == before)
    }

    @Test func nativeMixedCopyKeepsOrderAndNeverWritesAnInternalImageURL() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let engine = store.engine
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: AppIconCache(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        let file = store.dir.appendingPathComponent("sample.txt")
        try Data("example".utf8).write(to: file)
        let snapshots: [RawClipboardSnapshot] = [
            .init(sourceAppId: "test", sourceAppName: "Test", files: [file.path]),
            .init(sourceAppId: "test", sourceAppName: "Test", image: pixel),
            .init(sourceAppId: "test", sourceAppName: "Test", text: "尾行")
        ]
        var ids = [String]()
        for snapshot in snapshots {
            guard case let .inserted(card) = try engine.ingest(snapshot: snapshot) else {
                Issue.record("Missing clipboard fixture")
                return
            }
            ids.append(card.id)
        }
        let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { true },
                                     sendPaste: { Issue.record("Copy must not send a paste keystroke") })
        let outcome = try await executor.paste(ids: ids, asPlainText: false, copyOnly: true, target: nil, isCurrent: { true }) {}
        #expect(outcome == .copied)
        let items = try #require(board.pasteboardItems)
        try #require(items.count == 3)
        #expect(items[0].string(forType: .fileURL) == file.absoluteString)
        #expect(items[1].data(forType: .png) == pixel)
        #expect(items[1].string(forType: .fileURL) == nil)
        #expect(items[2].string(forType: .string) == "尾行")
        #expect(items.allSatisfy { $0.types.contains(.pasteSelfOrigin) })
        #expect(try await monitor.poll() == nil)
    }

    @Test func cancelledBatchDragOnlyDisposesItsOwnTemporaryImageCopies() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let original = store.dir.appendingPathComponent("original.png")
        try Data([7, 8, 9]).write(to: original)
        let image = ItemDetail.image(path: original.path, width: 1, height: 1, format: "png")
        let files = ItemDetail.files(files: [.init(path: original.path, exists: true)])
        var payload: PasteboardPayload? = try await PasteExecutor.representations(of: [image, files, image], plain: false, forDrag: true)
        let urls = try #require(payload?.items.compactMap { $0.string(forType: .fileURL).flatMap(URL.init(string:)) })
        try #require(urls.count == 3)
        #expect(urls[1] == original)
        #expect(urls[0] != urls[2] && urls[0] != original && urls[2] != original)
        payload = nil
        try await waitUntil { !FileManager.default.fileExists(atPath: urls[0].path) && !FileManager.default.fileExists(atPath: urls[2].path) }
        #expect(FileManager.default.fileExists(atPath: original.path))
    }
}
