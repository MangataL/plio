import AppKit
import OSLog
import PasteCoreBridge

@MainActor @Observable
final class HistoryClearAction {
    struct PinFailure: LocalizedError {
        var errorDescription: String? { "有卡片未能固定到分组，已取消清空历史记录。请检查分组后再试。" }
    }

    private(set) var isRunning = false
    private let panel: PanelViewModel?
    private let clear: @Sendable () async throws -> Void
    private let onBegin: @MainActor () -> Void
    private let onFinish: @MainActor () async -> Void
    private let onError: @MainActor (any Error) -> Void

    init(panel: PanelViewModel? = nil, clear: @escaping @Sendable () async throws -> Void,
         onBegin: @escaping @MainActor () -> Void = {}, onFinish: @escaping @MainActor () async -> Void = {},
         onError: @escaping @MainActor (any Error) -> Void) {
        self.panel = panel
        self.clear = clear
        self.onBegin = onBegin
        self.onFinish = onFinish
        self.onError = onError
    }

    func run() {
        guard !isRunning else { return }
        isRunning = true
        onBegin()
        let pending = panel?.beginHistoryClear()
        Task {
            defer {
                panel?.endHistoryClear()
                isRunning = false
            }
            do {
                if let pending, await !pending.value { throw PinFailure() }
                try await clear()
            } catch { onError(error) }
            await onFinish()
        }
    }
}

enum DefaultIgnoredApps {
    static let candidates: [String] = [
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword4",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.bitwarden.desktop.mas",
        "org.keepassxc.keepassxc"
    ]

    @MainActor
    static func installed(
        isInstalled: (String) -> Bool = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
    ) -> [String] {
        candidates.filter(isInstalled)
    }

    @MainActor
    static func seedIfNeeded(
        engine: PasteEngine,
        current: Settings,
        isInstalled: (String) -> Bool = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
    ) throws -> Settings {
        guard !current.ignoredAppsInitialized else { return current }
        var merged = current.ignoredApps
        for id in installed(isInstalled: isInstalled) {
            if !merged.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
                merged.append(id)
            }
        }
        return try engine.updateSettings(
            patch: .init(ignoredApps: merged, ignoredAppsInitialized: true)
        )
    }
}

@MainActor
public final class AppCoordinator: EngineEventReceiver {
    public let engine: PasteEngine
    public let icons: AppIconCache
    public let executor: PasteExecutor
    public let panelViewModel: PanelViewModel
    let stack: PasteStackController
    private let stackPositionURL: URL
    private var stackWindow: PasteStackWindow?
    public private(set) var panel: PastePanelController?
    lazy var clearHistory = HistoryClearAction(panel: panelViewModel, clear: { [engine] in
        try await engine.clearHistoryOffMain()
    }, onBegin: stack.beginClear, onFinish: stack.endClear, onError: { Self.presentError($0, during: .clearHistory) })
    private let imageTextWorker: ImageTextWorker
    private let monitor: ClipboardMonitor
    private let eventForwarder: EngineEventForwarder
    public var onShowPanel: () -> Void = {}
    public var onShowSettings: () -> Void = {}
    public var onOpenSettings: () -> Void {
        get { onShowSettings }
        set { onShowSettings = newValue }
    }
    public var onRequestPreview: (CardSummary) -> Void = { _ in }
    public var onPauseChanged: (Bool) -> Void = { _ in }
    public private(set) lazy var hotkeys = GlobalHotkeyManager { [weak self] in self?.invokeShortcut(.history) }
    private lazy var stackKeys = GlobalHotkeyManager { [weak self] in self?.invokeShortcut(.stack) }
    private var shortcutWarning: String?
    private var settingsWindow: SettingsWindowController?
    private var updateWindow: UpdateWindowController?
    private var status: StatusBarController?
    private var maintenance: Task<Void, Never>?
    private var pauseExpiry: Task<Void, Never>?
    let updater: UpdateManager

    public init(dataDirectory: URL, eventListener: (any EngineEventListener)? = nil,
                board: NSPasteboard = .general) throws {
        stackPositionURL = dataDirectory.appendingPathComponent("stack-position.json")
        let forwarder = EngineEventForwarder(passthrough: eventListener)
        eventForwarder = forwarder
        engine = try PasteEngine.open(dataDir: dataDirectory.path, deviceId: DataDirectory.deviceID(in: dataDirectory),
                                      eventListener: forwarder)
        icons = AppIconCache(dataDirectory: dataDirectory)
        let initial = try engine.monitorState()
        monitor = ClipboardMonitor(board: board, engine: engine, icons: icons,
                                   settings: initial.settings, paused: initial.paused, clearGeneration: initial.clearGeneration)
        executor = PasteExecutor(engine: engine, board: board, monitor: monitor)
        var backend = PasteEngineBackend(engine: engine, dataDirectory: dataDirectory)
        stack = PasteStackController(engine: engine, monitor: monitor, executor: executor, blobURL: backend.blobURL)
        backend.onEdited = { [weak stack] card in stack?.session.applyEdit(card) }
        let pasteExecutor = executor
        panelViewModel = PanelViewModel(dataSource: backend, appIcons: icons) {
            ids, plainText, copyOnly, target, isCurrent, dismiss in
            try await pasteExecutor.paste(ids: ids, asPlainText: plainText, copyOnly: copyOnly,
                                          target: target, isCurrent: isCurrent, dismiss: dismiss)
        }
        imageTextWorker = ImageTextWorker(initialRevision: initial.imageTextRevision, indexBatch: backend.indexImageTextBatch,
                                          onIndexChanged: panelViewModel.imageTextIndexChanged)
        updater = UpdateManager(
            autoCheckEnabled: initial.settings.autoCheckUpdates,
            skippedVersion: initial.settings.skippedUpdateVersion,
            persistSkippedVersion: { [engine] version in
                let change: SkippedUpdateChange = version.map { .version(value: $0) } ?? .clear
                _ = try engine.updateSettings(patch: .init(skippedUpdateVersion: change))
            }
        )
        forwarder.attach(self)
        updater.onAvailabilityChanged = { [weak self] release in
            self?.status?.update(availableUpdate: release)
        }
        updater.onPresentUpdateWindow = { [weak self] in
            self?.showUpdateWindow()
        }
        updater.onInteractiveCheckFinished = { [weak self] state in
            self?.presentInteractiveCheckResult(state)
        }
        updater.onConfirmInstall = { [weak self] in
            self?.confirmInstallIfNeeded() ?? true
        }
        updater.onPrepareForRelaunch = { [weak self] in
            self?.stop()
        }
        stack.present = { [weak self] in self?.presentStack() == true }
        stack.showSettings = { [weak self] in self?.onShowSettings() }
        panelViewModel.stackShortcut = { [stackKeys] in stackKeys.shortcut }
        panelViewModel.onAddToStack = { [weak stack] cards in stack?.add(cards) == true }
        panelViewModel.onVisibilityChanged = { [weak stack] in stack?.panelVisibilityChanged($0) }
        onShowSettings = { [weak self] in self?.showSettings() }
        onShowPanel = { [weak self] in self?.togglePanel() }
        panelViewModel.onResumeCapture = { [weak self] in self?.setPaused(until: nil) }
        panelViewModel.onPauseCapture = { [weak self] in self?.setPaused(until: .max) }
        panelViewModel.onOpenSettings = { [weak self] in self?.onShowSettings() }
        panelViewModel.onClearHistory = { [weak self] in self?.clearHistory.run() }
        panelViewModel.onCopyText = { [weak self] text in
            guard let self else { return }
            do { try executor.copyText(text) }
            catch { panelViewModel.presentHUD(.init(message: "无法写入剪贴板")) }
        }
        monitor.onStateRead = { [weak self] state in
            self?.settingsWindow?.model.observeImageTextSearch(state.settings.imageTextSearch)
            self?.imageTextWorker.poll(state)
            if let stack = self?.stack, stack.session.isOpen { stack.refresh() }
        }
        monitor.onItemCaptured = { [weak panelViewModel] _, bundleID in
            panelViewModel?.notifyAppIconCached(bundleID: bundleID)
        }
    }

    public func start() throws {
        guard status == nil else { return }
        let saved = try engine.getSettings()
        let settings = (try? DefaultIgnoredApps.seedIfNeeded(engine: engine, current: saved)) ?? saved
        let paused = try engine.isCapturePaused()
        NSApp.setActivationPolicy(.accessory)
        status = StatusBarController(coordinator: self)
        applySettings(settings)
        reflectPause(paused)
        status?.update(availableUpdate: updater.availableRelease)
        _ = preparePanel()
        registerShortcuts(settings)
        do { try LaunchAtLoginManager.apply(enabled: settings.launchAtLogin) }
        catch { Logger.paste.error("Login item unavailable: \(error.localizedDescription)") }
        monitor.start()
        updater.startScheduledChecks()
        maintenance = Task.detached(priority: .background) { [engine] in
            var interval = Duration.seconds(5)
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                DragImageExports.shared.removeExpired()
                FilePasteExports.shared.removeExpired()
                do { try engine.runMaintenanceGc() }
                catch { Logger.paste.error("History maintenance failed: \(error.localizedDescription)") }
                interval = .seconds(3600)
            }
        }
    }

    private func presentStack() -> Bool {
        guard stack.session.phase != .closed else {
            stackWindow?.hide(animated: stack.dismissing)
            stackWindow = nil
            return false
        }
        if stackWindow == nil {
            stackWindow = PasteStackWindow(controller: stack, images: panelViewModel.imageCache,
                                           positionURL: stackPositionURL)
        }
        return stackWindow?.show(shared: monitor.settings.showDuringScreenSharing) == true
    }

    public func engineDidUpdateItem(_ card: CardSummary, cause: ItemUpdateCause) {
        panelViewModel.engineDidUpdateItem(card, cause: cause)
        if cause == .linkMetadata { stack.session.updateLink(card) }
    }

    public func engineDidChangeHistory() {
        panelViewModel.engineDidChangeHistory()
        stack.historyChanged()
    }

    func invokeShortcut(_ shortcut: GlobalShortcut) {
        if let recorder = NSApp.keyWindow?.firstResponder as? ShortcutRecorder.RecorderButton, recorder.isRecording {
            recorder.cancelRecording()
            recorder.record?(shortcut.value(in: monitor.settings))
            return
        }
        switch shortcut {
        case .history: onShowPanel()
        case .stack:
            if panelViewModel.focusState.isVisible {
                panelViewModel.addToStack()
            } else if !NSApp.isActive {
                stack.toggle()
            }
        }
    }

    private func registerStack(_ value: String?) throws {
        try stackKeys.register(value ?? GlobalShortcut.stack.defaultValue)
    }

    private func registerShortcuts(_ settings: Settings) {
        var warnings = [String]()
        for action in GlobalShortcut.allCases {
            do {
                let value = action.value(in: settings)
                switch action {
                case .history: try hotkeys.register(value)
                case .stack:
                    try action.validate(value, against: settings)
                    try registerStack(value)
                }
            } catch {
                warnings.append("\(action.title) 快捷键不可用。\(error.localizedDescription)")
            }
        }
        shortcutWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        settingsWindow?.model.shortcutWarning = shortcutWarning
        if let shortcutWarning { Logger.paste.error("\(shortcutWarning)") }
    }

    public func togglePanel() {
        preparePanel().toggle()
    }

    private func preparePanel() -> PastePanelController {
        if let panel { return panel }
        let controller = PastePanelController(viewModel: panelViewModel) { [weak self] card in
            self?.onRequestPreview(card)
        }
        controller.applySettings(monitor.settings)
        panel = controller
        return controller
    }

    private func applySettings(_ settings: Settings) {
        if !settings.imageTextSearch { imageTextWorker.cancel() }
        monitor.updateSettings(settings)
        updater.applySettings(autoCheck: settings.autoCheckUpdates, skippedVersion: settings.skippedUpdateVersion)
        panelViewModel.applySettings(settings)
        panel?.applySettings(settings)
        if stack.session.isOpen { stack.refresh() }
    }

    func showUpdateWindow() {
        panel?.dismissForMenu()
        if updateWindow == nil {
            updateWindow = UpdateWindowController(updater: updater)
        }
        updateWindow?.show()
    }

    func checkForUpdates() {
        if updater.availableRelease != nil {
            showUpdateWindow()
            return
        }
        updater.checkNow(interactive: true)
    }

    private func presentInteractiveCheckResult(_ state: UpdateState) {
        guard settingsWindow?.isVisible != true else { return }
        switch state {
        case .upToDate:
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "当前已是最新版本"
            let versionLabel = updater.currentVersion == "0.0.0" ? "开发版" : "v\(updater.currentVersion)"
            alert.informativeText = "Plio \(versionLabel) 已是最新正式版。"
            alert.addButton(withTitle: "好")
            NSApp.activate()
            alert.runModal()
        case let .failed(nil, message):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "无法检查更新"
            alert.informativeText = message
            alert.addButton(withTitle: "好")
            NSApp.activate()
            alert.runModal()
        default:
            break
        }
    }

    private func confirmInstallIfNeeded() -> Bool {
        guard stack.session.isOpen else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "安装更新并重启 Plio？"
        alert.informativeText = "当前正在使用 Plio Stack，安装更新将结束本次队列并重启应用。"
        alert.addButton(withTitle: "下载并安装")
        alert.addButton(withTitle: "取消")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showSettings() {
        panel?.dismissForMenu()
        let current = (try? DefaultIgnoredApps.seedIfNeeded(engine: engine, current: monitor.settings)) ?? monitor.settings
        applySettings(current)
        if settingsWindow == nil {
            let model = SettingsViewModel(engine: engine, settings: current,
                                          register: hotkeys.register, login: LaunchAtLoginManager.apply,
                                          registerStack: { [weak self] in try self?.registerStack($0) })
            model.shortcutRestorePoint = { [hotkeys, stackKeys] action in
                (action == .history ? hotkeys : stackKeys).restorePoint()
            }
            model.shortcutWarning = shortcutWarning
            model.onSave = { [weak self] updated in
                guard let self else { return }
                applySettings(updated)
                if shortcutWarning != nil { registerShortcuts(updated) }
            }
            settingsWindow = SettingsWindowController(model: model, history: clearHistory, updater: updater)
        }
        settingsWindow?.show()
    }

    public static func reportStartupFailure(_ error: any Error) {
        guard error is PasteError else {
            FileHandle.standardError.write(Data("Plio 启动失败：\(error)\n".utf8))
            return
        }
        presentError(error, during: .openDatabase)
    }

    static func presentError(_ error: any Error, during operation: PresentationError.Operation) {
        guard !(error is CancellationError) else { return }
        let presented = PresentationError(error, during: operation)
        NSApp.activate()
        NSApp.presentError(presented)
    }

    public func setPaused(until: Int64?) {
        do {
            try engine.setCapturePaused(untilEpochMs: until)
            reflectPause(try engine.isCapturePaused())
        } catch { Self.presentError(error, during: .capture) }
    }

    private func reflectPause(_ paused: Bool) {
        if paused { imageTextWorker.cancel() }
        monitor.observePause(paused)
        status?.update(paused: paused)
        panelViewModel.setPaused(paused)
        onPauseChanged(paused)
        pauseExpiry?.cancel()
        guard paused else { return }
        // The database owns the deadline, including pauses restored after a restart.
        pauseExpiry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200)) } catch { return }
                guard let self else { return }
                let paused = try? await engine.readCapturePaused()
                guard !Task.isCancelled else { return }
                if paused == false { reflectPause(false); return }
            }
        }
    }

    public func stop() {
        updater.stop()
        updateWindow?.close()
        updateWindow = nil
        imageTextWorker.cancel()
        stack.stop()
        monitor.stop()
        settingsWindow?.close()
        settingsWindow = nil
        hotkeys.stop()
        stackKeys.stop()
        maintenance?.cancel()
        pauseExpiry?.cancel()
        panel?.hide(animated: false)
        panel = nil
        status?.remove()
        status = nil
    }
}
