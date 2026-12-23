import AppKit
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor
struct PasteStackWindowTests {
    @Test func consecutiveStackShortcutsKeepBothWindowsAndAdvanceWithinPinboard() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let settings = try store.engine.updateSettings(patch: .init(keepPanelOpenAfterAddingToStack: true))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        var ids = [String]()
        for text in ["first", "second", "third"] {
            let snapshot = RawClipboardSnapshot(sourceAppId: "editor", sourceAppName: "E", text: text)
            guard case let .inserted(card) = try app.engine.ingest(snapshot: snapshot) else {
                Issue.record("缺少测试卡片")
                return
            }
            ids.append(card.id)
        }
        let group = try app.engine.createPinboardWithItems(name: "Stack", color: .blue, itemIds: ids)
        let model = app.panelViewModel
        model.applySettings(settings)
        app.togglePanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.contains { $0.id == group.id } }
        model.dispatch(.selectDeck(.pinboard(id: group.id)))
        try await waitUntil { model.isCurrentPageReady && model.cards.count == 3 }
        let order = model.cards.map(\.id)
        model.selectCard(order[0])
        let version = board.changeCount
        app.invokeShortcut(.stack)
        app.invokeShortcut(.stack)
        try await waitUntil { NSApp.windows.contains { $0.title == "Plio Stack" && $0.isVisible } }
        #expect(app.panel?.isVisible == true && model.focusState.isVisible)
        #expect(model.activeDeck == .pinboard(id: group.id))
        #expect(model.selectedCardIDs == [order[2]])
        #expect(app.stack.session.entries.compactMap { $0.card?.id } == Array(order.prefix(2)))
        #expect(!app.stack.session.plain && !app.stack.armed && board.changeCount == version)
    }

    @Test func openStackLoadsPersistedFaviconWhenHistoryIsHidden() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(linkPreviews: false, pasteMode: .copyToClipboard))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        let snapshot = RawClipboardSnapshot(sourceAppId: "browser", sourceAppName: "Browser", text: "https://www.bilibili.com/")
        guard case let .inserted(card) = try app.engine.ingest(snapshot: snapshot) else {
            Issue.record("缺少测试链接")
            return
        }
        app.stack.add([card])
        let hash = String(repeating: "a", count: 64)
        let url = try #require(app.panelViewModel.dataSource.blobURL(for: hash))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pixel.write(to: url)
        try app.engine.updateLinkMetadata(id: card.id, title: "哔哩哔哩", faviconBlobHash: hash)
        try await waitUntil { app.panelViewModel.imageCache.cachedImage(forKey: url.path) != nil }
        #expect(app.stack.session.entries.first?.card?.metadata ==
                .link(domain: "www.bilibili.com", path: "/", title: "哔哩哔哩", faviconBlobHash: hash))
        #expect(app.stack.session.entries.first?.card?.previewText == snapshot.text)
    }

    @Test func insertionUsesActualRowMidpointsAndExcludesTheSource() {
        let frames = [CGRect(x: 0, y: 0, width: 296, height: 42),
                      CGRect(x: 0, y: 42, width: 296, height: 150),
                      CGRect(x: 0, y: 192, width: 296, height: 52)]
        #expect(StackMotion.destination(at: 90, frames: frames, source: 0) == 0)
        #expect(StackMotion.destination(at: 130, frames: frames, source: 0) == 1)
        #expect(StackMotion.destination(at: 300, frames: frames, source: 0) == 2)
        #expect(StackMotion.destination(at: -5, frames: frames, source: 2) == 0)
    }

    @Test func staysNonactivatingCapsHeightAndRespectsSharingPreference() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard, showDuringScreenSharing: false))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        guard case let .inserted(card) = try app.engine.ingest(snapshot: .init(sourceAppId: "editor", sourceAppName: "E", text: "hello"))
        else { Issue.record("缺少测试卡片"); return }
        let previous = NSApp.keyWindow
        let session = app.stack.session
        app.stack.add([card])
        let panel = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        #expect(!panel.canBecomeKey && !panel.canBecomeMain && NSApp.keyWindow === previous)
        #expect(panel.sharingType == .none)
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        let initial = panel.frame
        panel.setFrameOrigin(initial.origin.applying(.init(translationX: -40, y: -10)))
        let moved = panel.frame
        app.stack.add(Array(repeating: card, count: 9))
        try await waitUntil { panel.frame.height == StackLayout.header + StackLayout.maxRowsHeight + StackLayout.inset + StackLayout.controls }
        let full = panel.frame
        #expect(full.height > initial.height && full.maxY == moved.maxY && full.minX == moved.minX)
        app.stack.add([card, card])
        #expect(panel.frame == full)
        try await waitUntil { !app.stack.armed }
        session.pause()
        #expect(panel.isVisible)
        #expect(!panel.isKeyWindow)
        session.end()
        #expect(!panel.isVisible)
    }

    @Test func positionUsesVisibleScreenOffsetsAndClampsWhenTheScreenShrinks() {
        let original = CGRect(x: -1600, y: 40, width: 1600, height: 1000)
        let size = CGSize(width: 300, height: 140)
        let initial = StackLayout.frame(size: size, in: original, position: nil)
        #expect(initial.origin == CGPoint(x: -320, y: 880))

        let moved = CGRect(x: -500, y: 80, width: 300, height: 140)
        let position = StackWindowPosition(frame: moved, in: original, displayID: 12)
        let shifted = original.offsetBy(dx: 1600, dy: -40)
        #expect(StackLayout.frame(size: size, in: shifted, position: position).origin == CGPoint(x: 1100, y: 40))
        let small = CGRect(x: 30, y: 50, width: 900, height: 600)
        #expect(StackLayout.frame(size: size, in: small, position: position).origin == CGPoint(x: 630, y: 50))
        let outside = StackWindowPosition(frame: CGRect(x: 0, y: 540, width: 300, height: 140),
                                          in: small, displayID: nil)
        #expect(StackLayout.frame(size: size, in: small, position: outside).origin == CGPoint(x: 30, y: 510))
    }

    @Test func draggedPositionSurvivesReopeningAndRelaunchWithoutSavingAutomaticShifts() throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "editor", sourceAppName: "E", text: "hello"))
        else { Issue.record("缺少测试卡片"); return }
        func open(_ app: AppCoordinator) throws -> NSWindow {
            #expect(app.stack.session.entries.isEmpty)
            app.stack.add([card])
            return try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        }

        let last: CGRect
        do {
            let app = try AppCoordinator(dataDirectory: store.dir, board: board)
            defer { app.stop() }
            let panel = try open(app)
            let bounds = try #require(panel.screen).visibleFrame
            let origin = CGPoint(x: bounds.minX + 50, y: bounds.minY + 12)
            panel.setFrameOrigin(origin)
            let moved = panel.frame
            app.stack.add(Array(repeating: card, count: 9))
            #expect(panel.frame.maxY > moved.maxY)
            app.stack.session.end()

            let reopened = try open(app)
            #expect(reopened.frame == moved)
            reopened.setFrameOrigin(CGPoint(x: origin.x + 25, y: origin.y + 30))
            last = reopened.frame
        }

        let relaunched = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { relaunched.stop() }
        let restored = try open(relaunched)
        #expect(restored.frame == last)
        #expect(relaunched.stack.session.entries.count == 1)
    }

    @Test func lastItemOffersRestoreUntilExplicitEnd() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard, showDuringScreenSharing: true))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        guard case let .inserted(card) = try app.engine.ingest(snapshot: .init(sourceAppId: "editor", sourceAppName: "E", text: "hello"))
        else { Issue.record("缺少测试卡片"); return }
        let session = app.stack.session
        app.stack.add([card])
        let panel = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        #expect(panel.sharingType == .readOnly)
        let full = panel.frame
        app.stack.copyHead()
        try await waitUntil { session.copied != nil }
        session.advanceManually()
        #expect(session.phase == .completed)
        try await waitUntil { panel.frame.height == 104 }
        #expect(!app.stack.armed && panel.isVisible && panel.frame.height < full.height)
        session.restore()
        #expect(session.phase == .running && session.entries.first?.card == card)
        try await waitUntil { panel.frame == full }
        session.end()
        #expect(!panel.isVisible)
    }
}

extension PasteStackWindowTests {
    @Test func scrollPositionAndRowIdentitySurviveReversalAndClicks() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let settings = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: settings)
        let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor)
        let stack = PasteStackController(engine: store.engine, monitor: monitor, executor: executor)
        let list = StackList(controller: stack, images: ImageMemoryCache())
        let session = stack.session
        let doc = try #require(list.documentView as? StackDocument)
        stack.present = { _ = list.updateRows(); return false }
        defer { stack.present = { false }; stack.stop() }
        let cards = (1...12).map { makeTestCard(id: String($0), text: String(repeating: "第\($0)行 ", count: $0)) }
        session.add(cards)
        let rows = doc.rows
        #expect(rows.last!.measuredHeight > rows.first!.measuredHeight)
        for offset in [CGFloat(0), 91, doc.frame.height - list.contentView.bounds.height] {
            list.contentView.scroll(to: CGPoint(x: 0, y: offset))
            let at = list.contentView.bounds.origin
            session.reverse()
            #expect(list.contentView.bounds.origin == at)
            #expect(doc.rows.first === rows.last)
            session.reverse()
            #expect(list.contentView.bounds.origin == at)
            #expect(doc.rows.first === rows.first)
        }
        let row = try #require(rows.first)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        row.mouseDown(with: click)
        row.mouseUp(with: click)
        doc.mouseExited(with: click)
        let remove = try #require(doc.subviews.first { $0 is NSButton })
        #expect(remove.isHidden)
        #expect(session.entries.map(\.id) == rows.map(\.id) && !session.canRestore)
    }

    @Test func realWindowDisplaysTextBeyondTheHistoryPreview() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        let text = String(repeating: "春天的风很温柔。\n", count: 120)
        guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: text))
        else { Issue.record("缺少长文本卡片"); return }
        #expect(card.previewText.count < text.count)
        app.stack.add([card])
        let panel = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        func find(_ view: NSView) -> StackList? {
            if let list = view as? StackList { return list }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let root = try #require(panel.contentView)
        try await waitUntil { (find(root)?.documentView?.frame.height ?? 0) > 1900 }
        let list = try #require(find(root))
        #expect(list.frame.width == StackLayout.listWidth)
        #expect(list.frame.height == StackLayout.maxRowsHeight)
        #expect(list.contentView.bounds.minY == 0)
        #expect(list.documentView?.frame.width == list.frame.width)
    }
}

extension PasteStackWindowTests {
    @Test func duplicatesShareOneRemoveButtonThatFollowsThePointerAndNotTheCard() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(
            sourceAppId: "editor", sourceAppName: "E", text: "重复的多行项目\n第二行"))
        else { Issue.record("缺少测试卡片"); return }
        let session = app.stack.session
        session.start()
        let panel = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        #expect(panel.frame.height == 104)
        app.stack.add(Array(repeating: card, count: 9))
        func find(_ view: NSView) -> StackDocument? {
            if let document = view as? StackDocument { return document }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let root = try #require(panel.contentView)
        try await waitUntil { find(root)?.visibleRect.height == StackLayout.maxRowsHeight }
        let doc = try #require(find(root))
        let ids = session.entries.map(\.id)
        let buttons = doc.subviews.compactMap { $0 as? NSButton }
        let remove = try #require(buttons.first)
        #expect(buttons.count == 1)
        #expect(doc.rows.allSatisfy { !$0.subviews.contains { $0 is NSButton } })
        let visible = doc.rows.filter { doc.visibleRect.contains($0.frame) }
        #expect(visible.count >= 2)
        for row in visible {
            doc.hover(at: CGPoint(x: 44, y: row.frame.midY))
            #expect(doc.hoveredID == row.id && !remove.isHidden)
            #expect(row.frame.contains(remove.frame))
            #expect(doc.hitTest(doc.convert(CGPoint(x: remove.frame.midX, y: remove.frame.midY),
                                             to: doc.superview)) === remove)
        }
        let first = try #require(visible.first)
        doc.hover(at: CGPoint(x: 40, y: first.frame.maxY + StackLayout.gap / 2))
        #expect(remove.isHidden && doc.hoveredID == nil)
        for (a, b) in zip(doc.rows, doc.rows.dropFirst()) {
            #expect(b.frame.minY - a.frame.maxY == StackLayout.gap)
        }
        doc.hover(at: CGPoint(x: 44, y: first.frame.midY))
        #expect(remove.sendAction(remove.action, to: remove.target))
        #expect(session.entries.map(\.id) == ids.filter { $0 != first.id })
        session.restore()
        #expect(session.entries.map(\.id) == ids)
        doc.hover(at: nil)
        #expect(remove.isHidden && doc.hoveredID == nil)
        app.stack.dismiss()
        #expect(session.phase == .closed && !app.stack.armed)
        session.start()
        try await waitUntil { !panel.isVisible }
        #expect(session.phase == .running && session.entries.isEmpty)
        let reopened = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        #expect(reopened.frame.height == 104)
    }
}

extension PasteStackWindowTests {
    @Test func fullQueueFollowsBurstsWithoutJumpingOrReplayingTheEntrance() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(
            sourceAppId: "editor", sourceAppName: "E", text: "周六下午四点半在码头见"))
        else { Issue.record("缺少测试卡片"); return }
        let session = app.stack.session
        session.add(Array(repeating: card, count: 10))
        let panel = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        func find(_ view: NSView) -> StackList? {
            if let list = view as? StackList { return list }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let root = try #require(panel.contentView)
        let list = try #require(find(root))
        let doc = try #require(list.documentView as? StackDocument)
        let frame = panel.frame
        list.contentView.scroll(to: CGPoint(x: 0, y: doc.frame.height - StackLayout.maxRowsHeight))
        let start = list.contentView.bounds.minY
        let id = try #require(session.reserve())
        let row = try #require(doc.rows.last)
        #expect(row.id == id)
        #expect(row.layer?.animation(forKey: "stackEntrance") == nil)
        session.resolve(id, result: .bumped(card))
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if motion {
            #expect(list.contentView.bounds.minY == start)
            let entrance = try #require(row.layer?.animation(forKey: "stackEntrance") as? CAKeyframeAnimation)
            #expect(entrance.duration == 0.278)
            #expect(entrance.values?.count == 4)
            row.layer?.removeAnimation(forKey: "stackEntrance")
            _ = list.updateRows()
            #expect(row.layer?.animation(forKey: "stackEntrance") == nil)
            try await waitUntil { list.contentView.bounds.minY > start }
        }
        for _ in 0..<3 {
            let position = list.contentView.bounds.minY
            session.add([card])
            if motion {
                #expect(abs(list.contentView.bounds.minY - position) < 0.01)
                #expect(doc.rows.last?.layer?.animation(forKey: "stackEntrance") != nil)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        try await waitUntil { abs(doc.visibleRect.maxY - doc.frame.maxY) < 1 }
        #expect(doc.rows.count == 14 && panel.frame == frame)
        session.add([card])
        session.reverse()
        let position = list.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(250))
        #expect(abs(list.contentView.bounds.minY - position) < 0.01)
    }
}

extension PasteStackWindowTests {
    @Test func deletionShrinksInPlaceAndReflowsAtBothScrollLimits() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(
            sourceAppId: "test", sourceAppName: "Test", text: "海岸线拍摄计划"))
        else { Issue.record("缺少测试卡片"); return }
        let session = app.stack.session
        session.add(Array(repeating: card, count: 12))
        let panel = try #require(NSApp.windows.first { $0.title == "Plio Stack" && $0.isVisible })
        func find(_ view: NSView) -> StackList? {
            if let list = view as? StackList { return list }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let root = try #require(panel.contentView)
        let list = try #require(find(root))
        let doc = try #require(list.documentView as? StackDocument)
        let motion = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let initial = panel.frame
        for tail in [false, true] {
            if tail { list.contentView.scroll(to: CGPoint(x: 0, y: doc.frame.height - list.contentSize.height)) }
            let index = tail ? doc.rows.count - 1 : 2
            let removed = doc.rows[index]
            let neighbor = doc.rows[index + (tail ? -1 : 1)]
            let before = removed.convert(removed.bounds, to: list)
            session.remove(removed.id)
            #expect(!doc.rows.contains(removed))
            #expect(panel.frame == initial)
            if motion {
                let exit = try #require(removed.layer?.animation(forKey: "stackExit") as? CAKeyframeAnimation)
                #expect(exit.duration == 0.145)
                #expect(removed.convert(removed.bounds, to: list) == before)
                let reflow = try #require(neighbor.layer?.animation(forKey: "stackReflow") as? CABasicAnimation)
                #expect(reflow.duration == 0.195)
                doc.hover(at: CGPoint(x: 50, y: neighbor.frame.midY))
                #expect(doc.hoveredID == nil)
                #expect((reflow.fromValue as? CGFloat) == (tail ? -49 : 49))
            }
            if tail {
                session.restore()
                #expect(doc.rows.last?.id == removed.id)
                #expect(removed.superview == nil)
                #expect(!neighbor.isReflowing)
            }
            try await waitUntil { removed.superview == nil && !neighbor.isReflowing }
        }
        #expect(doc.rows.count == 11)
    }
}

extension PasteStackWindowTests {
    @Test func emptyQueueDistinguishesRemovalPauseAndCompletedDelivery() throws {
        let session = PasteStackSession()
        session.start()
        #expect(session.emptyMessage == "按 ⌘C 开始收集")
        session.pause()
        #expect(session.emptyMessage == "已暂停收集和粘贴")
        session.start()
        session.add([makeTestCard(id: "a", text: "A")])
        #expect(session.emptyMessage == nil)
        let first = try #require(session.entries.first)
        session.remove(first.id)
        #expect(session.emptyMessage == "按 ⌘C 开始收集")
        session.restore()
        let delivery = try #require(session.beginDelivery())
        session.sent(delivery)
        #expect(session.emptyMessage == "已发送")
        session.restore()
        #expect(session.emptyMessage == nil)
        session.end()
        #expect(session.emptyMessage == nil)
    }
}
