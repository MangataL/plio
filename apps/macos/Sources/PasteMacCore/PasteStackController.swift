import AppKit
import ApplicationServices
import OSLog
import PasteCoreBridge

@MainActor @Observable
final class PasteStackController {
    let session = PasteStackSession()
    let engine: PasteEngine
    let blobURL: (String) -> URL?
    private let monitor: ClipboardMonitor
    private let executor: PasteExecutor
    private let tap = StackKeyTap()
    private let source: @MainActor () -> SourceApplication
    private let canPost: () -> Bool
    private(set) var armed = false
    private(set) var pasteAllShortcutAvailable = false
    private(set) var manualReason: String?
    @ObservationIgnored var present: () -> Bool = { false }
    @ObservationIgnored var showSettings: () -> Void = {}
    @ObservationIgnored private var completion: Task<Void, Never>?
    @ObservationIgnored private var verification: Task<Void, Never>?
    @ObservationIgnored private var historyRevision: UInt64 = 0
    @ObservationIgnored private var clearing = false
    @ObservationIgnored private var failedTarget: pid_t?
    @ObservationIgnored private(set) var dismissing = false
    @ObservationIgnored private var panelVisible = false

    init(engine: PasteEngine, monitor: ClipboardMonitor, executor: PasteExecutor,
         blobURL: @escaping (String) -> URL? = { _ in nil },
         source: @escaping @MainActor () -> SourceApplication = SourceApplication.frontmost,
         canPost: @escaping () -> Bool = { AccessibilityPermission.isTrusted() && CGPreflightPostEventAccess() }) {
        self.engine = engine
        self.blobURL = blobURL
        self.monitor = monitor
        self.executor = executor
        self.source = source
        self.canPost = canPost
        session.onChange = { [weak self] in self?.changed() }
        monitor.onActivation = { [weak self] in self?.activated() }
        tap.onPaste = { [weak self] pid in self?.deliver(to: pid) }
        tap.onCopy = { [weak monitor] in Task { monitor?.sampleStack() } }
        tap.onDisabled = { [weak self] in
            Task { [weak self] in self?.tapDisabled() }
        }
    }

    func toggle() {
        guard !clearing else { return }
        switch session.phase {
        case .running: session.pause()
        case .paused: session.start()
        case .closed, .completed: startEmpty()
        }
    }

    private func startEmpty() {
        let app = source()
        session.start()
        guard session.phase == .running else { return }
        if monitor.settings.ignoredApps.contains(where: { $0.caseInsensitiveCompare(app.id) == .orderedSame }) {
            session.pause("此应用已忽略，队列已暂停")
            return
        }
    }

    @discardableResult
    func add(_ cards: [CardSummary]) -> Bool {
        guard !clearing, !cards.isEmpty else { return false }
        session.add(cards)
        historyChanged()
        return true
    }

    func panelVisibilityChanged(_ visible: Bool) {
        panelVisible = visible
        refresh()
    }

    private func activated() {
        tap.stop()
        failedTarget = nil
        refresh()
    }

    private func tapDisabled() {
        failedTarget = source().pid
        refresh()
    }

    private func changed() {
        if session.phase == .running && monitor.wasPaused {
            session.pause("记录已暂停，请先恢复记录")
            return
        }
        monitor.collect(for: session.phase == .closed ? nil : session)
        if session.phase != .running { failedTarget = nil }
        scheduleCompletion()
        refresh()
    }

    private func scheduleCompletion() {
        if session.phase != .completed {
            completion?.cancel()
            completion = nil
        } else if completion == nil {
            completion = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.dismiss()
            }
        }
    }

    private func externalPID(_ app: SourceApplication) -> pid_t? {
        guard let pid = app.pid, pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return pid
    }

    private var manualMode: String? {
        if monitor.settings.pasteMode == .copyToClipboard { return "已设置为仅复制" }
        if !canPost() { return "需要辅助功能权限" }
        if session.copied != nil { return "请手动粘贴" }
        if let failedTarget, failedTarget == source().pid { return "无法接管 ⌘V，请手动粘贴" }
        return nil
    }

    private var automaticTarget: pid_t? {
        guard !panelVisible, manualReason == nil, session.phase == .running,
              session.entries.first?.card != nil else { return nil }
        return externalPID(source())
    }

    func refresh() {
        manualReason = session.phase == .running ? manualMode : nil
        pasteAllShortcutAvailable = manualReason == nil && GlobalShortcut.allowsStackPasteAll(in: monitor.settings)
        tap.onPasteAll = nil
        guard present(), let target = automaticTarget else {
            tap.disarm()
            armed = false
            return
        }
        armed = tap.arm(target)
        if armed && pasteAllShortcutAvailable && session.canSendAll {
            tap.onPasteAll = { [weak self] in self?.pasteAll() }
        }
        if !armed {
            pasteAllShortcutAvailable = false
            failedTarget = target
            manualReason = "无法接管 ⌘V，请手动粘贴"
            tap.disarm()
            _ = present()
        }
    }

    func copyHead() {
        guard manualReason != nil else { return }
        deliver(to: nil)
    }

    func retryHead(_ request: PasteStackSession.Delivery) {
        guard session.retryableDelivery == request else { return }
        guard armed, let pid = tap.currentTarget, pid == externalPID(source()) else { return }
        deliver(to: pid, count: request.entryIDs.count)
    }

    func pasteAll() {
        guard session.canSendAll else { return }
        if manualReason != nil {
            deliver(to: nil, count: session.entries.count)
        } else if armed, let pid = tap.currentTarget, pid == externalPID(source()) {
            deliver(to: pid, count: session.entries.count)
        }
    }

    private func deliver(to pid: pid_t?, count: Int = 1) {
        guard let request = session.beginDelivery(pid == nil ? .copy : .send, count: count) else { return }
        let revision = tap.revision
        let history = historyRevision
        let version = monitor.lastChange
        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await executor.pasteStack(
                    ids: request.cardIDs, plain: request.plain, target: pid, version: version, isCurrent: {
                        self.session.delivery == request && history == self.historyRevision
                            && self.currentTarget(pid, revision: revision)
                    }, onSent: {
                        self.tap.didPostPaste()
                        self.session.sent(request)
                    })
                finish(request, outcome)
            } catch PasteExecutor.Failure.clipboardChanged {
                session.finish(request, message: "剪贴板已变化，请检查后重试")
            } catch PasteExecutor.Failure.fileAccessDenied {
                session.finish(request, message: HUDNotice.fileAccessDenied.message)
            } catch is CancellationError {
                session.finish(request, message: "发送已取消，请检查目标后重试")
                historyChanged()
            } catch {
                session.finish(request, message: "无法发送，请重试或移除")
                historyChanged()
            }
        }
    }

    private func currentTarget(_ pid: pid_t?, revision: UInt64) -> Bool {
        if pid == nil { return manualReason != nil }
        return armed && tap.revision == revision && canPost()
    }

    private func finish(_ request: PasteStackSession.Delivery, _ outcome: PasteOutcome) {
        switch outcome {
        case .pasted: break
        case .pastedStaticPreview:
            session.notice = "无法读取 GIF 原图，已粘贴为静态 PNG"
        case .copiedStaticPreview:
            session.finish(request, message: "已复制静态 PNG，按 ⌘V 粘贴后，点「下一条」", copiedForManualPaste: true)
        case .copied:
            session.finish(request, message: "按 ⌘V 粘贴后，点「下一条」", copiedForManualPaste: true)
        case .missingFiles: session.finish(request, message: "找不到文件，请重试或移除")
        case .copiedTargetChanged, .copiedNeedsAccessibilityPermission:
            session.finish(request, message: "仅已复制，请检查目标后重试")
        case .noPlainText: session.finish(request, message: "此项没有纯文本")
        }
    }

    func historyChanged() {
        guard session.phase != .closed else { return }
        historyRevision &+= 1
        guard verification == nil else { return }
        verification = Task { [weak self] in
            guard let self else { return }
            defer { verification = nil }
            while !Task.isCancelled {
                let revision = historyRevision
                let checked = session.references
                guard !checked.isEmpty else { return }
                do {
                    let live = try await engine.readLiveIDs(Array(Set(checked.values)))
                    if !Task.isCancelled { session.reconcile(checked, live: live) }
                } catch {
                    Logger.paste.error("Could not verify Plio Stack references: \(error.localizedDescription)")
                }
                if historyRevision == revision { return }
            }
        }
    }

    // Only a user close or a completed queue fades. Clearing history and
    // changing the screen sharing policy must remove the panel immediately.
    func dismiss() {
        dismissing = true
        defer { dismissing = false }
        session.end()
    }

    func beginClear() {
        clearing = true
        session.end()
        monitor.invalidatePendingCaptures()
    }

    func endClear() async {
        _ = try? await monitor.poll()
        clearing = false
    }

    func stop() {
        verification?.cancel()
        session.end()
        tap.stop()
    }
}
