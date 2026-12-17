import AppKit
import ApplicationServices
import PasteCoreBridge
import SwiftUI

struct IgnoredAppDisplay: Identifiable {
    let id: String
    let displayName: String
    let icon: NSImage?
}

@MainActor @Observable
final class SettingsViewModel {
    private let engine: PasteEngine
    private var revision: UInt64 = 0
    private var storageRevision: UInt64 = 0
    var onSave: (PasteCoreBridge.Settings) -> Void = { _ in }
    private let register: (String?) throws -> Void
    private let registerStack: (String?) throws -> Void
    private let login: (Bool) throws -> Void
    private(set) var settings: PasteCoreBridge.Settings
    private(set) var pendingImageTextSearch: Bool?
    var isSavingImageTextSearch: Bool { pendingImageTextSearch != nil }
    var imageTextSearchSubtitle: String {
        pendingImageTextSearch == false
            ? "正在移除本机的图片文字索引…"
            : "在本机识别新图片和保留中的历史图片。关闭后移除文字索引，保留原图。"
    }
    private(set) var storageStats: StorageStats?
    private let persist: (SettingsPatch) throws -> PasteCoreBridge.Settings
    private var effective: [GlobalShortcut: String]
    var shortcutRestorePoint: ((GlobalShortcut) -> () throws -> Void)?
    var shortcutWarning: String?
    var shortcutDraft: String
    var trusted = AXIsProcessTrusted()
    private var resolvedApps: [String: IgnoredAppDisplay] = [:]

    init(
        engine: PasteEngine, settings saved: PasteCoreBridge.Settings, register: @escaping (String?) throws -> Void,
        login: @escaping (Bool) throws -> Void,
        registerStack: @escaping (String?) throws -> Void = { _ in },
        persist: ((SettingsPatch) throws -> PasteCoreBridge.Settings)? = nil
    ) {
        self.engine = engine
        self.register = register
        self.registerStack = registerStack
        self.login = login
        self.persist = persist ?? engine.updateSettings
        settings = saved
        effective = Self.shortcuts(saved)
        shortcutDraft = saved.shortcut ?? "⇧⌘V"
    }

    private static func shortcuts(_ settings: PasteCoreBridge.Settings) -> [GlobalShortcut: String] {
        [GlobalShortcut.history: settings.shortcut, .stack: settings.stackShortcut].compactMapValues { $0 }
    }

    func tokens(for action: GlobalShortcut) -> [String] {
        HotkeyShortcut.displayTokens(for: action.value(in: settings))
    }

    var isDefaultShortcut: Bool { isDefault(.history) }

    func isDefault(_ action: GlobalShortcut) -> Bool {
        (try? HotkeyShortcut.parse(action.value(in: settings))) == (try? HotkeyShortcut.parse(action.defaultValue))
    }

    func save(_ patch: SettingsPatch) throws {
        didSave(try persist(patch))
    }

    func setImageTextSearch(_ enabled: Bool) async throws {
        guard pendingImageTextSearch == nil else { return }
        pendingImageTextSearch = enabled
        defer { pendingImageTextSearch = nil }
        // Disabling also removes every OCR entry from FTS in the same transaction.
        let updated = try await engine.updateImageTextSearch(enabled)
        didSave(updated)
    }

    func observeImageTextSearch(_ enabled: Bool) {
        guard pendingImageTextSearch == nil, settings.imageTextSearch != enabled else { return }
        revision &+= 1
        settings.imageTextSearch = enabled
    }

    private func didSave(_ updated: PasteCoreBridge.Settings) {
        settings = updated
        revision &+= 1
        onSave(settings)
    }

    func setShortcut(_ value: String?, for action: GlobalShortcut = .history) throws {
        let previous = effective[action]
        let install = action == .history ? register : registerStack
        defer { resetShortcutDraft() }
        try action.validate(value, against: settings)
        let restore = shortcutRestorePoint?(action) ?? { try install(previous) }
        try install(value)
        effective[action] = value
        let change = value.map { ShortcutChange.custom(value: $0) } ?? .platformDefault
        let patch = action == .history ? SettingsPatch(shortcut: change) : SettingsPatch(stackShortcut: change)
        try save(patch) {
            try restore()
            effective[action] = previous
        }
    }

    func setLogin(_ enabled: Bool) throws {
        try login(enabled)
        try save(.init(launchAtLogin: enabled)) { try login(settings.launchAtLogin) }
    }

    private func save(_ patch: SettingsPatch, rollback: () throws -> Void) throws {
        do { try save(patch) }
        catch let original {
            do { try rollback() }
            catch { throw SettingsFailure.rollback(original, error) }
            throw original
        }
    }

    func resetShortcutDraft() { shortcutDraft = effective[.history] ?? GlobalShortcut.history.defaultValue }

    var clearHistorySubtitle: String {
        Self.clearHistorySubtitle(for: storageStats)
    }

    var clearHistoryAlertMessage: String {
        Self.clearHistoryAlertMessage(for: storageStats)
    }

    var isHistoryEmpty: Bool {
        storageStats?.itemCount == 0
    }

    static func formattedStorageSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    static func clearHistorySubtitle(for stats: StorageStats?) -> String {
        guard let stats else { return "清空本地剪贴板历史" }
        guard stats.itemCount > 0 else { return "暂无本地历史记录" }
        return "共 \(stats.itemCount) 条历史记录 · 已占用 \(formattedStorageSize(stats.totalBytes))"
    }

    static func clearHistoryAlertMessage(for stats: StorageStats?) -> String {
        let detail = "本次 Plio Stack 将同时结束。已固定到分组的内容不会被删除。"
        guard let stats, stats.itemCount > 0 else { return "清空剪贴板历史后无法撤销。" + detail }
        return "将清空 \(stats.itemCount) 条历史记录，且无法撤销。" + detail
    }

    func refresh(draftOnShow: String) async throws {
        revision &+= 1
        let request = revision
        storageRevision &+= 1
        let storageRequest = storageRevision
        async let latestSettings = engine.readSettings()
        async let latestStorage = try? engine.readStorageStats()
        let latest = try await latestSettings
        let stats = await latestStorage
        guard !Task.isCancelled else { return }
        if request == revision {
            settings = latest
            effective = Self.shortcuts(latest)
            if shortcutDraft == draftOnShow { shortcutDraft = latest.shortcut ?? "⇧⌘V" }
        }
        if let stats, storageRequest == storageRevision {
            storageStats = stats
        }
    }

    func refreshStorageStats() async {
        storageRevision &+= 1
        let request = storageRevision
        guard let latest = try? await engine.readStorageStats(),
              !Task.isCancelled,
              request == storageRevision else {
            return
        }
        storageStats = latest
    }

    func addIgnoredApp(_ input: String) throws {
        let id = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.utf8.allSatisfy({ $0.isBundleIDCharacter }) else {
            throw SettingsFailure.invalidBundleID
        }
        guard !settings.ignoredApps.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame })
        else { return }
        try save(.init(ignoredApps: settings.ignoredApps + [id]))
    }

    func removeIgnoredApp(_ id: String) throws {
        try save(.init(ignoredApps: settings.ignoredApps.filter { $0 != id }))
    }

    func ignoredAppDisplay(for bundleID: String) -> IgnoredAppDisplay {
        if let cached = resolvedApps[bundleID] { return cached }
        let resolved = Self.resolveAppDisplay(bundleID: bundleID)
        resolvedApps[bundleID] = resolved
        return resolved
    }

    private static func resolveAppDisplay(bundleID: String) -> IgnoredAppDisplay {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return IgnoredAppDisplay(id: bundleID, displayName: bundleID, icon: nil)
        }
        let bundle = Bundle(url: url)
        let name = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.localizedInfoDictionary?["CFBundleName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
            ?? FileManager.default.displayName(atPath: url.path)
        let cleaned = name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        return IgnoredAppDisplay(id: bundleID, displayName: cleaned, icon: icon)
    }

    func refreshPermission(using isTrusted: () -> Bool = AXIsProcessTrusted) { trusted = isTrusted() }

    func observePermission(onCheck: (Bool) -> Void = { _ in }) async {
        while !Task.isCancelled {
            refreshPermission()
            onCheck(trusted)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}

enum SettingsFailure: LocalizedError {
    case settingsUnavailable
    case invalidBundleID
    case rollback(any Error, any Error)
    var errorDescription: String? {
        switch self {
        case .settingsUnavailable: "无法打开系统辅助功能设置。"
        case .invalidBundleID: "无法读取所选应用的 Bundle ID，请确认选择了有效的 .app 应用包。"
        case .rollback: "设置未能保存，也无法恢复原来的配置。请重新打开设置并核对。"
        }
    }
}

extension UInt8 {
    fileprivate var isBundleIDCharacter: Bool {
        switch self {
        case 45, 46, 48...57, 65...90, 97...122: true
        default: false
        }
    }
}

@MainActor final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private var permissionGuide: AccessibilityDragPanel?
    private var permissionTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var storageRefreshTask: Task<Void, Never>?
    let model: SettingsViewModel
    var isVisible: Bool { window.isVisible }

    init(model: SettingsViewModel, history: HistoryClearAction, updater: UpdateManager? = nil) {
        self.model = model
        window = NSWindow()
        super.init()
        window.contentViewController = NSHostingController(rootView: SettingsView(
            model: model, historyAction: history, authorize: { [weak self] in
                try self?.openAccessibilitySettings()
            }, updater: updater))
        window.delegate = self
        window.title = "Plio 设置"
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        if let closeButton = window.standardWindowButton(.closeButton) {
            closeButton.keyEquivalent = "w"
            closeButton.keyEquivalentModifierMask = .command
        }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.setContentSize(NSSize(width: 700, height: 520))
        window.center()
    }

    func openAccessibilitySettings(
        isTrusted: () -> Bool = AXIsProcessTrusted,
        open: (URL) -> Bool = NSWorkspace.shared.open
    ) throws {
        model.refreshPermission(using: isTrusted)
        guard !model.trusted else { return }
        guard open(HUDNotice.accessibilitySettingsURL) else {
            throw SettingsFailure.settingsUnavailable
        }
        presentPermissionGuide(for: Bundle.main.bundleURL)
    }

    private func presentPermissionGuide(for url: URL) {
        guard url.pathExtension == "app" else { return }
        let guide = permissionGuide ?? AccessibilityDragPanel(bundleURL: url)
        permissionGuide = guide
        guide.position(near: window.screen)
        guide.orderFrontRegardless()
    }

    func show() {
        permissionTask?.cancel()
        model.refreshPermission()
        permissionTask = Task { [weak self, model] in
            await model.observePermission { trusted in
                guard let self, let guide = self.permissionGuide, guide.isVisible else { return }
                if trusted { guide.orderOut(nil) }
                else { guide.position(near: self.window.screen) }
            }
        }
        refreshTask?.cancel()
        let draft = model.settings.shortcut ?? "⇧⌘V"
        model.shortcutDraft = draft
        refreshTask = Task { [model, window] in
            guard await Self.present(window) else { return }
            do { try await model.refresh(draftOnShow: draft) }
            catch {
                guard !Task.isCancelled, window.isVisible else { return }
                AppCoordinator.presentError(error, during: .readSettings)
            }
        }
    }

    private static func present(_ window: NSWindow) async -> Bool {
        guard !Task.isCancelled else { return false }
        await activateForPresentation()
        guard !Task.isCancelled else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !NSApp.isActive {
            // Keep settings reachable from an unbundled build or if activation failed.
            window.level = .floating
            window.orderFrontRegardless()
            NSApp.activate()
        }
        window.makeKeyAndOrderFront(nil)
        return true
    }

    private static func activateForPresentation() async {
        let workspace = NSWorkspace.shared
        let currentPID = NSRunningApplication.current.processIdentifier
        let bundleURL = Bundle.main.bundleURL
        // The nonactivating clipboard panel can hold keyboard focus while another app is frontmost.
        var activating = workspace.frontmostApplication?.processIdentifier == currentPID
        if !activating, bundleURL.pathExtension == "app" {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.addsToRecentItems = false
            configuration.allowsRunningApplicationSubstitution = false
            configuration.promptsUserIfNeeded = false
            let opened = try? await workspace.openApplication(at: bundleURL, configuration: configuration)
            activating = opened?.processIdentifier == currentPID
        }
        guard activating, !Task.isCancelled, !NSApp.isActive else { return }

        // Launch Services can report foreground status before AppKit delivers the activation event.
        let (activation, completion) = AsyncStream<Void>.makeStream()
        let center = NotificationCenter.default
        let observer = center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
            completion.finish()
        }
        defer { center.removeObserver(observer) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                var events = activation.makeAsyncIterator()
                _ = await events.next()
            }
            group.addTask { try? await Task.sleep(for: .milliseconds(250)) }
            await group.next()
            group.cancelAll()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        storageRefreshTask?.cancel()
        storageRefreshTask = Task { [model] in
            await model.refreshStorageStats()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        window.level = .normal
    }

    func windowWillClose(_ notification: Notification) {
        permissionTask?.cancel()
        refreshTask?.cancel()
        storageRefreshTask?.cancel()
        permissionGuide?.orderOut(nil)
    }

    func close() {
        window.close()
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    let isRecording: Bool
    let shortcutLabel: String
    let title: String
    let onRecordingChanged: (Bool) -> Void
    let onFocusChanged: (Bool) -> Void
    let reject: () -> Void
    let record: (String) -> Void

    init(
        isRecording: Bool = false,
        shortcutLabel: String,
        title: String = "录制全局呼出快捷键",
        onRecordingChanged: @escaping (Bool) -> Void = { _ in },
        onFocusChanged: @escaping (Bool) -> Void = { _ in },
        reject: @escaping () -> Void,
        record: @escaping (String) -> Void
    ) {
        self.isRecording = isRecording
        self.shortcutLabel = shortcutLabel
        self.title = title
        self.onRecordingChanged = onRecordingChanged
        self.onFocusChanged = onFocusChanged
        self.reject = reject
        self.record = record
    }

    func makeNSView(context: Context) -> RecorderButton {
        let button = RecorderButton(title: "", target: nil, action: nil)
        button.isBordered = false
        button.isTransparent = true
        button.focusRingType = .none
        button.cell?.focusRingType = .none
        button.setAccessibilityLabel(title)
        return button
    }

    func updateNSView(_ button: RecorderButton, context: Context) {
        button.target = button
        button.action = #selector(RecorderButton.toggleRecording)
        button.record = record
        button.reject = reject
        button.onRecordingChanged = onRecordingChanged
        button.onFocusChanged = onFocusChanged
        button.setAccessibilityValue(isRecording ? "正在录制" : shortcutLabel)
        if isRecording != button.isRecording {
            button.toggleRecording()
        }
    }

    final class RecorderButton: NSButton {
        var record: ((String) -> Void)?
        var reject: (() -> Void)?
        var onRecordingChanged: ((Bool) -> Void)?
        var onFocusChanged: ((Bool) -> Void)?
        private(set) var isRecording = false

        override var acceptsFirstResponder: Bool { true }

        @objc func toggleRecording() {
            if isRecording {
                cancelRecording()
            } else {
                begin()
            }
        }

        @objc func begin() {
            guard !isRecording, window?.makeFirstResponder(self) != false else { return }
            isRecording = true
            onRecordingChanged?(true)
        }

        func cancelRecording() {
            guard isRecording else { return }
            isRecording = false
            onRecordingChanged?(false)
        }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            onFocusChanged?(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            cancelRecording()
            onFocusChanged?(false)
            return true
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if isRecording {
                keyDown(with: event)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }

        override func keyDown(with event: NSEvent) {
            guard isRecording else {
                super.keyDown(with: event)
                return
            }
            if event.keyCode == 53 {
                cancelRecording()
                return
            }
            guard
                let value = HotkeyShortcut.configuration(keyCode: event.keyCode, flags: event.modifierFlags)
            else {
                reject?()
                NSSound.beep()
                return
            }
            cancelRecording()
            record?(value)
        }
    }
}
