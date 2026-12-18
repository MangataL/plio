import AppKit
import SwiftUI
import PasteCoreBridge
import Testing

@testable import PasteMacCore

@MainActor @Test func fileAvailabilityAndDragPayloadTrackDeletion() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let file = store.dir.appendingPathComponent("附件.txt")
    try Data().write(to: file)
    let result = try store.engine.ingest(
        snapshot: .init(sourceAppId: "test", sourceAppName: "Test", files: [file.path]))
    guard case .inserted(let card) = result else {
        Issue.record("缺少测试卡片")
        return
    }
    let status = FileAvailability(id: card.id, source: source)
    try await status.refresh()
    #expect(!status.hasMissingFiles)
    let payload = try await source.dragPayload(id: card.id).items
    #expect(payload.first?.string(forType: .fileURL) == file.absoluteString)
    try FileManager.default.removeItem(at: file)
    try await status.refresh(maxAge: .zero)
    #expect(status.hasMissingFiles)
    #expect(try await source.dragPayload(id: card.id).items.isEmpty)
}

@MainActor @Test func settingsPersistAndApplyAcceptedShortcutOnly() throws {
    let store = try TestStore()
    defer { try? store.remove() }
    var registered: [String?] = []
    let model = SettingsViewModel(
        engine: store.engine, settings: try store.engine.getSettings(), register: { registered.append($0) }, login: { _ in })
    try model.setShortcut("cmd+opt+k")
    #expect(throws: HotkeyShortcut.Failure.self) { try model.setShortcut("shift+k") }
    #expect(registered == ["cmd+opt+k"])
    try model.addIgnoredApp("  com.example.Editor  ")
    try model.addIgnoredApp("com.example.editor")
    try model.save(
        .init(
            retentionPolicy: .hours24, maxItemBytes: 10 * 1024 * 1024, linkPreviews: false,
            soundEnabled: true))
    let reopened = try PasteEngine.open(dataDir: store.dir.path, deviceId: "test", eventListener: nil)
    let settings = try reopened.getSettings()
    #expect(settings == model.settings)
    #expect(settings.shortcut == "cmd+opt+k" && !settings.linkPreviews && settings.soundEnabled)
    #expect(settings.ignoredApps == ["com.example.Editor"])
    #expect(
        try reopened.ingest(
            snapshot: .init(sourceAppId: "com.example.Editor", sourceAppName: "Editor", text: "private"))
            == .ignored(.ignoredApp))
    try model.removeIgnoredApp("com.example.Editor")
    #expect(try reopened.getSettings().ignoredApps.isEmpty)
}

@MainActor @Test func dragPreservesOriginalTextImageURLAndColor() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    _ = try engine.updateSettings(patch: .init(linkPreviews: false))
    let source = PasteEngineBackend(engine: engine, dataDirectory: store.dir)
    let long = String(repeating: "abc🙂", count: 5000)
    for string in [long, "https://example.org/a?q=a", "#12ABCDEF"] {
        let result = try engine.ingest(
            snapshot: .init(sourceAppId: "test", sourceAppName: "Test", text: string))
        guard case .inserted(let card) = result else {
            Issue.record("缺少卡片")
            return
        }
        let items = try await source.dragPayload(id: card.id).items
        #expect(items.count == 1)
        #expect(items[0].string(forType: .string) == string)
        if card.kind == .link { #expect(items[0].string(forType: .URL) == string) }
    }
    let result = try engine.ingest(
        snapshot: .init(sourceAppId: "test", sourceAppName: "Test", image: pixel))
    guard case .inserted(let card) = result else {
        Issue.record("缺少图片")
        return
    }
    let path: URL
    do {
        let prepared = try await source.dragPayload(id: card.id)
        defer { withExtendedLifetime(prepared) {} }
        #expect(prepared.items.first?.data(forType: .png) == pixel)
        path = try #require(prepared.items.first?.string(forType: .fileURL).flatMap(URL.init(string:)))
        #expect(try Data(contentsOf: path) == pixel)
    }
    // A cancelled preparation never reached an external receiver.
    try await waitUntil { !FileManager.default.fileExists(atPath: path.path) }
    guard case let .image(original, _, _, _) = try engine.loadItemDetail(id: card.id) else {
        Issue.record("缺少原图")
        return
    }
    #expect(try Data(contentsOf: URL(fileURLWithPath: original)) == pixel)
}

@MainActor @Test func settingsEntryOpensAndReusesNativeWindow() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let coordinator = try AppCoordinator(
        dataDirectory: dir, board: .init(name: .init(UUID().uuidString)))
    defer { coordinator.stop() }
    let existingWindows = NSApp.windows
    coordinator.onShowSettings()
    let first = try #require(NSApp.windows.first { $0.title == "Plio 设置" && !existingWindows.contains($0) })
    try await waitUntil { first.isVisible }
    first.contentView?.layoutSubtreeIfNeeded()
    func pressW(_ modifiers: NSEvent.ModifierFlags, characters: String) throws -> Bool {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: first.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 13))
        return first.performKeyEquivalent(with: event)
    }
    _ = try pressW([.command, .shift], characters: "W")
    try #require(first.isVisible)
    let handled = try pressW(.command, characters: "w")
    #expect(handled)
    try #require(!first.isVisible)
    coordinator.onShowSettings()
    try await waitUntil { first.isVisible }
    first.miniaturize(nil)
    try await waitUntil { first.isMiniaturized }
    coordinator.panelViewModel.onOpenSettings()
    try await waitUntil { !first.isMiniaturized && first.isVisible }
}

@MainActor @Test func recorderConfigurationRejectsShiftOnlyAndSupportsHardwareKeys() throws {
    let key = try HotkeyShortcut.parse("cmd+opt+k")
    let recorded = try #require(
        HotkeyShortcut.configuration(keyCode: UInt16(key.keyCode), flags: [.option, .command]))
    #expect(try HotkeyShortcut.parse(recorded) == key)
    #expect(HotkeyShortcut.configuration(keyCode: UInt16(key.keyCode), flags: []) == nil)
    #expect(HotkeyShortcut.configuration(keyCode: UInt16(key.keyCode), flags: [.shift]) == nil)
    #expect(HotkeyShortcut.configuration(keyCode: .max, flags: [.command]) == nil)
    #expect(throws: HotkeyShortcut.Failure.self) { try HotkeyShortcut.parse("shift+v") }
    #expect(HotkeyShortcut.Failure.invalidShortcut.localizedDescription.contains("⌘"))
}

@MainActor @Test func recordingButtonAcceptsShortcutAndEscapeCancels() throws {
    _ = NSApplication.shared
    let recorder = ShortcutRecorder.RecorderButton()
    var values: [String] = []
    recorder.record = { values.append($0) }
    let key = try HotkeyShortcut.parse("cmd+k")
    func event(code: UInt16, flags: NSEvent.ModifierFlags = [.command]) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
    }
    var rejected = 0
    recorder.reject = { rejected += 1 }
    recorder.begin()
    for flags: NSEvent.ModifierFlags in [[], [.shift]] {
        #expect(recorder.performKeyEquivalent(with: try event(code: UInt16(key.keyCode), flags: flags)))
    }
    #expect(values.isEmpty && rejected == 2)
    #expect(recorder.performKeyEquivalent(with: try event(code: UInt16(key.keyCode))))
    #expect(values == ["cmd+k"])
    recorder.begin()
    recorder.keyDown(with: try event(code: 53))
    #expect(values == ["cmd+k"])
}

@MainActor @Test func permissionsRefreshAndLoginApply() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    var loginValues: [Bool] = []
    let model = SettingsViewModel(
        engine: store.engine, settings: try store.engine.getSettings(), register: { _ in }, login: { loginValues.append($0) })
    try model.setLogin(true)
    #expect(loginValues == [true])
    #expect(try store.engine.getSettings().launchAtLogin)
    model.trusted = !AXIsProcessTrusted()
    let observer = Task { await model.observePermission() }
    await Task.yield()
    observer.cancel()
    await observer.value
    #expect(model.trusted == AXIsProcessTrusted())
}

@MainActor @Test func dragExportIsAnIndependentImageAndSurvivesHistoryGC() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", image: pixel)),
          case let .image(path, _, _, _) = try store.engine.loadItemDetail(id: card.id)
    else { Issue.record("缺少原图"); return }
    let hash = URL(fileURLWithPath: path).lastPathComponent
    let payload = try await source.dragPayload(id: card.id)
    let items = payload.items
    payload.handedToReceiver()
    let export = try #require(items.first?.string(forType: .fileURL).flatMap(URL.init(string:)))
    try #require(!export.resolvingSymlinksInPath().path.hasPrefix(store.dir.resolvingSymlinksInPath().appendingPathComponent("blobs").path + "/"))
    defer { try? FileManager.default.removeItem(at: export) }
    #expect(export.pathExtension == "png")
    #expect(try Data(contentsOf: export) == pixel)
    #expect(items.first?.data(forType: .png) == pixel)
    let edited = Data("external save".utf8)
    try edited.write(to: export)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == pixel)
    guard case let .image(after, _, _, _) = try store.engine.loadItemDetail(id: card.id) else { Issue.record("缺少原图"); return }
    #expect(URL(fileURLWithPath: after).lastPathComponent == hash)
    try store.engine.clearHistory()
    try store.engine.runMaintenanceGc()
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(try Data(contentsOf: export) == edited)
}

@MainActor @Test func filePreviewAndCardShareResultsAndKeepLastKnownStatusOnError() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let file = store.dir.appendingPathComponent("shared-status.txt")
    guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", files: [file.path])) else { Issue.record("缺少文件"); return }
    let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: store.dir)) { _,_,_ in .missingFiles }
    let status = model.fileStatus(for: card.id)
    let missing = [FileReference(path: file.path, exists: false)]
    #expect(try await status.refresh() == missing)
    try Data().write(to: file)
    #expect(try await model.fileStatus(for: card.id).refresh() == missing)
    #expect(status.hasMissingFiles)
    _ = NSApplication.shared
    let preview = PreviewPanelController()
    let parent = NSPanel(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: .nonactivatingPanel, backing: .buffered, defer: false)
    preview.show(card, parent: parent, model: model)
    defer { preview.hide() }
    let deadline = ContinuousClock.now + .seconds(1)
    while preview.detail == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(preview.detail == .files(files: missing))
    #expect(try await source.dragPayload(id: card.id).items.count == 1)
    try store.engine.deleteItem(id: card.id)
    #expect(try await status.refresh(maxAge: .zero) == missing)
    #expect(model.fileStatus(for: card.id).hasMissingFiles)
}

@Test func dragExportCleanupExpiresOnlyOldExports() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let exports = DragImageExports(directory: dir)
    let fresh = try exports.write(pixel, fileExtension: "png")
    let start = Date()
    exports.removeExpired(now: start)
    #expect(FileManager.default.fileExists(atPath: fresh.path))
    exports.removeExpired(now: start.addingTimeInterval(8 * 86400))
    #expect(!FileManager.default.fileExists(atPath: fresh.path))
}

@MainActor @Test func settingsSaveFailureRestoresEffectiveShortcutAndLogin() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let original = NSError(domain: "persist", code: 1)
    let rollback = NSError(domain: "restore", code: 2)
    var rejectRollback = false
    var shortcuts: [String?] = []
    var loginStates: [Bool] = []
    let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(), register: { value in
        shortcuts.append(value)
        if value == nil && rejectRollback { throw rollback }
    }, login: { value in
        loginStates.append(value)
        if !value && rejectRollback { throw rollback }
    }, persist: { _ in throw original })
    model.shortcutDraft = "cmd+k"
    #expect(throws: original) { try model.setShortcut(model.shortcutDraft) }
    #expect(shortcuts == ["cmd+k", nil] && model.shortcutDraft == "⇧⌘V")
    #expect(throws: original) { try model.setLogin(true) }
    #expect(loginStates == [true, false])
    rejectRollback = true
    for change in [{ try model.setShortcut("cmd+b") }, { try model.setLogin(true) }] {
        do {
            try change()
            Issue.record("应报告保存及回滚错误")
        } catch {
            guard case let SettingsFailure.rollback(save, restore) = error else {
                Issue.record("应保留保存和回滚错误供诊断")
                return
            }
            #expect(save as NSError == original)
            #expect(restore as NSError == rollback)
            #expect(!error.localizedDescription.contains(original.localizedDescription))
            #expect(!error.localizedDescription.contains(rollback.localizedDescription))
            #expect(error.localizedDescription.contains("无法恢复"))
        }
    }
    #expect(model.shortcutDraft == "cmd+b")
    _ = try store.engine.updateSettings(patch: .init(shortcut: .custom(value: "opt+k")))
    try await model.refresh(draftOnShow: model.shortcutDraft)
    #expect(model.shortcutDraft == "opt+k")
}

@MainActor @Test func clearActionRejectsDuplicateAndAllowsRetryAfterFailure() async throws {
    var failures = 0
    let action = HistoryClearAction(clear: { throw CocoaError(.fileWriteNoPermission) }, onError: { _ in failures += 1 })
    action.run()
    action.run()
    #expect(action.isRunning)
    try await waitUntil { !action.isRunning }
    #expect(failures == 1)
    action.run()
    try await waitUntil { !action.isRunning }
    #expect(failures == 2)
}

@MainActor @Test func statusMenuDismissesDeckAndClearUpdatesVisibleHistory() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    defer { try? FileManager.default.removeItem(at: dir); board.releaseGlobally() }
    let coordinator = try AppCoordinator(dataDirectory: dir, board: board)
    defer { coordinator.stop() }
    _ = try coordinator.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "clear"))
    coordinator.togglePanel()
    try await waitUntil { coordinator.panelViewModel.isCurrentPageReady && coordinator.panelViewModel.cards.count == 1 }
    #expect(coordinator.panelViewModel.cards.count == 1)
    let menuBar = StatusBarController(coordinator: coordinator)
    defer { menuBar.remove() }
    menuBar.menuWillOpen(NSMenu())
    #expect(coordinator.panel?.isVisible == false)
    coordinator.togglePanel()
    try await waitUntil { coordinator.panelViewModel.isCurrentPageReady && coordinator.panelViewModel.cards.count == 1 }
    coordinator.clearHistory.run()
    coordinator.clearHistory.run()
    try await waitUntil { !coordinator.clearHistory.isRunning && coordinator.panelViewModel.emptyState == .noHistory }
    #expect(try coordinator.engine.queryCards(filter: .init()).items.isEmpty)
}

@MainActor @Test func copyModeAndAlwaysPlainTextControlPasteExecution() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let icons = AppIconCache(dataDirectory: store.dir)
    let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: icons, settings: try store.engine.getSettings())
    let rich = RichPayload(format: .html, data: Data("<b>Styled</b>".utf8))
    guard case let .inserted(card) = try store.engine.ingest(
        snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "Styled", rich: rich)
    ) else { Issue.record("expected card"); return }

    var sentEvents = 0
    let executor = PasteExecutor(
        engine: store.engine, board: board, monitor: monitor,
        isTrusted: { false }, frontmostPID: { 101 }, sendPaste: { sentEvents += 1 }
    )
    _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard, alwaysPastePlainText: true))

    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: icons) { id, plain, target, isCurrent, dismiss in
        try await executor.paste(id: id, asPlainText: plain, target: target, isCurrent: isCurrent, dismiss: dismiss)
    }
    vm.openPanel(targetPID: 101)
    await vm.queryTask?.value
    let outcome = await vm.executePaste(id: card.id, plainText: false)
    #expect(outcome == .copied)
    #expect(sentEvents == 0)
    #expect(board.string(forType: .string) == "Styled")
    #expect(board.data(forType: .html) == nil)
    #expect(vm.lastHUDNotice == nil)
}

@MainActor @Test func defaultIgnoredAppsSeedOnceAndRespectUserDeletion() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let installed: Set<String> = ["com.apple.Passwords", "com.apple.keychainaccess", "com.bitwarden.desktop"]
    let first = try DefaultIgnoredApps.seedIfNeeded(
        engine: store.engine,
        current: try store.engine.getSettings(),
        isInstalled: { installed.contains($0) }
    )
    #expect(first.ignoredAppsInitialized)
    #expect(first.ignoredApps == ["com.apple.Passwords", "com.apple.keychainaccess", "com.bitwarden.desktop"])

    let model = SettingsViewModel(engine: store.engine, settings: first, register: { _ in }, login: { _ in })
    try model.removeIgnoredApp("com.bitwarden.desktop")
    #expect(model.settings.ignoredApps == ["com.apple.Passwords", "com.apple.keychainaccess"])

    // Re-running seed after user deletion must not re-add the removed password manager.
    let afterRestart = try DefaultIgnoredApps.seedIfNeeded(
        engine: store.engine,
        current: try store.engine.getSettings(),
        isInstalled: { installed.contains($0) }
    )
    #expect(afterRestart.ignoredApps == ["com.apple.Passwords", "com.apple.keychainaccess"])
    #expect(
        try store.engine.ingest(
            snapshot: .init(sourceAppId: "com.bitwarden.desktop", sourceAppName: "Bitwarden", text: "allowed")
        ) != .ignored(.ignoredApp)
    )
}

@MainActor @Test func privacyTogglesAllowCapturingConcealedAndTransientDataWhenDisabled() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let icons = AppIconCache(dataDirectory: store.dir)
    let monitor = ClipboardMonitor(
        board: board, engine: store.engine, icons: icons,
        settings: try store.engine.getSettings(),
        source: { .init(id: "com.example.App", name: "App", icon: { nil }) }
    )

    func write(_ types: [(NSPasteboard.PasteboardType, Data)]) throws {
        let item = NSPasteboardItem()
        for (type, data) in types { #expect(item.setData(data, forType: type)) }
        board.clearContents()
        try #require(board.writeObjects([item]))
    }

    _ = try store.engine.updateSettings(patch: .init(ignoreConcealed: false, ignoreTransient: false))
    try write([(.string, Data("secret-ok".utf8)), (.init("org.nspasteboard.ConcealedType"), Data())])
    guard case let .inserted(first) = try await monitor.poll() else { Issue.record("expected concealed capture"); return }
    #expect(first.previewText == "secret-ok")

    try write([(.string, Data("temp-ok".utf8)), (.init("org.nspasteboard.TransientType"), Data())])
    guard case let .inserted(second) = try await monitor.poll() else { Issue.record("expected transient capture"); return }
    #expect(second.previewText == "temp-ok")
}

@MainActor @Test func quickPasteModifierAndScreenSharingApplyToPanel() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "card-1"))
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    var pasted: [(String, Bool)] = []
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { id, plain, dismiss in
        pasted.append((id, plain))
        dismiss()
        return .copied
    }
    let controller = PastePanelController(viewModel: vm, frontmostPID: { 101 })
    defer { controller.hide(animated: false) }

    // Default hides from screen sharing.
    #expect(controller.panelSharingType == .none)
    #expect(controller.hudSharingType == .none)

    let updated = try store.engine.updateSettings(
        patch: .init(quickPasteModifier: .option, plainTextKey: .control, showDuringScreenSharing: true)
    )
    vm.applySettings(updated)
    #expect(controller.panelSharingType == .readOnly)
    #expect(controller.hudSharingType == .readOnly)

    controller.show()
    await vm.queryTask?.value
    controller.handleFlagsChangedForTesting([.option])
    #expect(vm.isCommandPressed && !vm.isPlainTextModifierPressed)
    controller.handleFlagsChangedForTesting([.shift])
    #expect(!vm.isPlainTextModifierPressed)
    controller.handleFlagsChangedForTesting([.option, .control])
    #expect(vm.isCommandPressed && vm.isPlainTextModifierPressed)

    func oneKey(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
                             isARepeat: false, keyCode: 18)
        )
    }
    #expect(controller.handlePanelKeyDownForTesting(try oneKey([.option, .control])))
    try await waitUntil { pasted.count == 1 }
    #expect(pasted.first?.1 == true)

    vm.applySettings(try store.engine.updateSettings(patch: .init(plainTextKey: .option)))
    controller.show()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 1 }
    #expect(controller.handlePanelKeyDownForTesting(try oneKey(.option)))
    try await waitUntil { pasted.map { $0.1 } == [true, false] }
    #expect(HotkeyShortcut.displayTokens(for: "cmd+opt+k") == ["⌥", "⌘", "K"])
}

@MainActor @Test func configuredPlainTextShortcutReachesBrowsingAndSearch() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "sample"))
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    var pasted: [Bool] = []
    let model = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, plain, dismiss in
        pasted.append(plain)
        dismiss()
        return .copied
    }
    model.applySettings(try store.engine.updateSettings(patch: .init(plainTextKey: .control)))
    let panel = PastePanelController(viewModel: model, frontmostPID: { 101 }, reduceMotion: { true })
    defer { panel.hide(animated: false) }

    func returnEvent(_ flags: NSEvent.ModifierFlags, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                     characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    }

    panel.show()
    try await waitUntil { model.isCurrentPageReady && model.cards.count == 1 }
    let window = try #require(panel.searchField.window)
    #expect(panel.handlePanelKeyDownForTesting(try returnEvent([.control, .shift], in: window)))
    try await waitUntil { pasted == [false] }

    panel.show()
    model.dispatch(.activateSearch(initialText: "sample"))
    try await waitUntil { model.isCurrentPageReady && model.cards.count == 1 }
    window.sendEvent(try returnEvent(.control, in: window))
    try await waitUntil { pasted == [false, true] }
}

@MainActor @Test func shortcutPreferencesRecordAndPersistFromTheRenderedPane() throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(),
                                  register: { _ in }, login: { _ in })
    let clear = HistoryClearAction(clear: {}, onError: { _ in Issue.record("意外的历史清除错误") })
    let host = NSHostingView(rootView: SettingsView(model: model, historyAction: clear, authorize: {},
                                                    selectedSection: .shortcuts))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 520),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    func recorder(in view: NSView) -> ShortcutRecorder.RecorderButton? {
        if let button = view as? ShortcutRecorder.RecorderButton { return button }
        return view.subviews.lazy.compactMap { recorder(in: $0) }.first
    }
    let button = try #require(recorder(in: host))
    #expect(model.isDefaultShortcut)
    #expect(button.focusRingType == .none && button.cell?.focusRingType == .some(.none))
    button.performClick(nil)
    #expect(button.isRecording)
    let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40))
    button.keyDown(with: key)
    #expect(try store.engine.getSettings().shortcut == "cmd+k")
    #expect(!model.isDefaultShortcut)
    #expect(!button.isRecording)
}

@MainActor @Test func privacyPreferencesResolveInstalledAndMissingApps() throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(),
                                  register: { _ in }, login: { _ in })
    let ids = ["com.apple.finder", "org.example.missing-paste-test"]
    for id in ids { try model.addIgnoredApp(id) }
    let host = NSHostingView(rootView: SettingsView(
        model: model, historyAction: HistoryClearAction(clear: {}, onError: { _ in }), authorize: {},
        selectedSection: .privacy))
    host.frame = CGRect(x: 0, y: 0, width: 700, height: 520)
    host.layoutSubtreeIfNeeded()
    let finder = model.ignoredAppDisplay(for: ids[0])
    #expect(!finder.displayName.isEmpty && finder.icon != nil)
    #expect(model.ignoredAppDisplay(for: ids[1]).icon == nil)
    try model.removeIgnoredApp(ids[0])
    #expect(try store.engine.getSettings().ignoredApps == [ids[1]])
}

@MainActor @Test func previewSharingCanBeDisabledAndEnabledAgain() {
    let preview = PreviewPanelController()
    preview.applySharingType(.none)
    #expect(preview.panelForTesting.sharingType == .none)
    preview.applySharingType(.readOnly)
    #expect(preview.panelForTesting.sharingType == .readOnly)
    #expect(!preview.isVisible)
}

@MainActor @Test func unsupportedWebLinkRendersFallbackAndClicksDismissOnlyWithoutDragging() throws {
    let host = NSHostingView(rootView: LinkWebPreviewView(urlString: "file:///missing", domain: "本地",
                                                          title: "本地链接", faviconURL: nil, onDismiss: {}))
    host.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
    host.layoutSubtreeIfNeeded()
    #expect(LinkWebPreviewView.previewableURL(from: "file:///missing") == nil)
    #expect(LinkWebPreviewView.previewableURL(from: "https://example.org")?.host == "example.org")
    var dismissals = 0
    let web = PreviewClickWebView(frame: host.bounds)
    web.onClickDismiss = { dismissals += 1 }
    func mouse(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 4), modifierFlags: [],
                                        timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                        clickCount: 1, pressure: 1))
    }
    web.mouseDown(with: try mouse(.leftMouseDown, x: 0))
    web.mouseUp(with: try mouse(.leftMouseUp, x: 12))
    #expect(dismissals == 0)
    web.mouseDown(with: try mouse(.leftMouseDown, x: 0))
    web.mouseUp(with: try mouse(.leftMouseUp, x: 2))
    #expect(dismissals == 1)
}

@MainActor @Test func commandFindRoutesToSearchAndEscapeReturnsToBrowsing() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let vm = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                            appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .copied }
    let controller = PastePanelController(viewModel: vm, frontmostPID: { nil })
    controller.show()
    defer { controller.hide(animated: false) }
    await vm.queryTask?.value
    let panel = try #require(controller.searchField.window as? PasteNonActivatingPanel)
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ text: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: panel.windowNumber, context: nil, characters: text,
                                      charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    let find = try key(3, [.command], "f")
    #expect(panel.performKeyEquivalent(with: find))
    #expect(vm.focusState.searchState != nil)
    #expect(!controller.handlePanelKeyDownForTesting(try key(40, [], "k")))
    #expect(controller.handlePanelKeyDownForTesting(try key(53, [], "\u{1b}")))
    #expect(vm.focusState.searchState == nil)
    for arrow in [UInt16(123), 124] {
        #expect(controller.handlePanelKeyDownForTesting(try key(arrow, [], "")))
    }
}

@MainActor @Test func accessibilityShortcutChecksTrustBeforeOpeningSystemSettings() throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(),
                                  register: { _ in }, login: { _ in })
    let settings = SettingsWindowController(model: model, history: HistoryClearAction(clear: {}, onError: { _ in }))
    var events: [String] = []
    var opened: [URL] = []
    let open: (URL) -> Bool = {
        events.append("open")
        opened.append($0)
        return false
    }

    try settings.openAccessibilitySettings(
        isTrusted: { true },
        requestPrompt: {
            events.append("prompt")
            return false
        },
        open: open
    )
    #expect(events.isEmpty && opened.isEmpty && model.trusted)

    try settings.openAccessibilitySettings(
        isTrusted: { false },
        requestPrompt: {
            events.append("prompt")
            return true
        },
        open: open
    )
    #expect(events == ["prompt"] && opened.isEmpty && model.trusted)

    events.removeAll()
    #expect(throws: (any Error).self) {
        try settings.openAccessibilitySettings(
            isTrusted: { false },
            requestPrompt: {
                events.append("prompt")
                return false
            },
            open: open
        )
    }
    #expect(events == ["prompt", "open"])
    #expect(opened == [HUDNotice.accessibilitySettingsURL])
    #expect(!model.trusted)
}

@MainActor @Test func settingsStorageStatsReflectsItemsAndClearHistory() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(),
                                  register: { _ in }, login: { _ in })

    #expect(model.storageStats == nil)
    #expect(!model.isHistoryEmpty)
    #expect(model.clearHistorySubtitle == "清空本地剪贴板历史")

    await model.refreshStorageStats()
    #expect(model.storageStats?.itemCount == 0)
    #expect(model.isHistoryEmpty)
    #expect(model.clearHistorySubtitle == "暂无本地历史记录")

    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Notes", sourceAppName: "Notes", text: "第一条测试记录"))
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Notes", sourceAppName: "Notes", text: "第二条测试记录"))
    await model.refreshStorageStats()
    let populated = try #require(model.storageStats)
    #expect(populated.itemCount == 2)
    #expect(populated.totalBytes > 0)
    #expect(!model.isHistoryEmpty)
    #expect(model.clearHistorySubtitle == "共 2 条历史记录 · 已占用 \(SettingsViewModel.formattedStorageSize(populated.totalBytes))")
    #expect(model.clearHistoryAlertMessage.contains("2 条历史记录"))
    #expect(model.clearHistoryAlertMessage.contains("已固定到分组的内容不会被删除"))

    try await store.engine.clearHistoryOffMain()
    await model.refreshStorageStats()
    #expect(model.storageStats?.itemCount == 0)
    #expect(model.isHistoryEmpty)
    #expect(model.clearHistorySubtitle == "暂无本地历史记录")
}
