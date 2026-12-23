import AppKit
import Carbon.HIToolbox
import SwiftUI
import PasteCoreBridge

public enum PanelLayoutGeometry {
    static let verticalInsets: CGFloat = 76 // toolbar, outer insets and card shadows
    public static let panelHeight: CGFloat = verticalInsets + DeckCardLayout.defaultSide

    static func clampedHeight(_ proposed: CGFloat, screenHeight: CGFloat) -> CGFloat {
        let maximum = min(verticalInsets + DeckCardLayout.sides.upperBound, floor(screenHeight * 0.6))
        return max(verticalInsets + DeckCardLayout.sides.lowerBound, min(maximum, proposed.rounded()))
    }

    public static let horizontalInset: CGFloat = 10
    public static let bottomMargin: CGFloat = 10
    public static let panelCornerRadius: CGFloat = 24
    public static let hudGapAbovePanel: CGFloat = 12
    public static let hudWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)

    public static func screen(containing point: CGPoint, screens: [NSScreen]) -> NSScreen? {
        screens.first { $0.frame.contains(point) } ?? screens.first
    }

    public static func panelFrame(for screenFrame: CGRect) -> CGRect {
        panelFrame(for: screenFrame, height: panelHeight)
    }

    static func panelFrame(for screenFrame: CGRect, height: CGFloat) -> CGRect {
        let width = max(320, screenFrame.width - horizontalInset * 2)
        let originX = screenFrame.minX + (screenFrame.width - width) / 2
        let originY = screenFrame.minY + bottomMargin
        return CGRect(x: originX.rounded(), y: originY.rounded(), width: width.rounded(),
                      height: clampedHeight(height, screenHeight: screenFrame.height))
    }

    public static func hasScreenBelow(_ screenFrame: CGRect, among allFrames: [CGRect]) -> Bool {
        allFrames.contains { other in
            other != screenFrame
                && other.maxY <= screenFrame.minY + 1
                && other.maxX > screenFrame.minX
                && other.minX < screenFrame.maxX
        }
    }

    public static func slideOffset(for targetFrame: CGRect, hasScreenBelow: Bool) -> CGFloat {
        hasScreenBelow ? 28 : (targetFrame.height * 0.72).rounded()
    }

    public static func hudFrame(
        for visibleFrame: CGRect,
        size: CGSize,
        avoidingPanelFrame panelFrame: CGRect? = nil
    ) -> CGRect {
        let centerX = panelFrame?.midX ?? visibleFrame.midX
        let minX = visibleFrame.minX + 12
        let maxX = max(minX, visibleFrame.maxX - size.width - 12)
        let originX = min(max(centerX - size.width / 2, minX), maxX)
        let originY: CGFloat
        if let panelFrame {
            originY = min(panelFrame.maxY + hudGapAbovePanel, visibleFrame.maxY - size.height - 12)
        } else {
            originY = visibleFrame.minY + 42
        }
        return CGRect(x: originX.rounded(), y: originY.rounded(), width: size.width, height: size.height)
    }
}

@MainActor
public final class PastePanelController {
    public let viewModel: PanelViewModel
    private(set) var editor: ContentEditor?
    private var previewController: PreviewPanelController?
    var preview: PreviewPanelController {
        if let previewController { return previewController }
        let controller = PreviewPanelController()
        previewController = controller
        return controller
    }
    private let frontmostPID: () -> pid_t?
    private var panel: PasteNonActivatingPanel
    private let searchFieldBridge = SearchFieldBridge()
    private let hudController = PasteHUDController()
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var hideGeneration: UInt64 = 0
    private var restingPanelFrame: CGRect?
    private let resizeHandle = PanelResizeHandle()
    private let preferences: UserDefaults
    private static let heightKey = "PastePanelHeight"
    private var suppressedQuickPasteUntilRelease = false
    private var suppressedPlainTextUntilRelease = false
    private let reduceMotion: @MainActor () -> Bool
    private let initialModifierFlags: @MainActor () -> NSEvent.ModifierFlags
    private let waitForFade: @MainActor () async throws -> Void
    private(set) var finishHiding: Task<Void, Never>?
    private var revealTask: Task<Void, Never>?

    public convenience init(viewModel: PanelViewModel, previewOpened: @escaping (CardSummary) -> Void = { _ in }) {
        self.init(viewModel: viewModel, frontmostPID: SourceApplication.frontmostPID, previewOpened: previewOpened)
    }

    init(viewModel: PanelViewModel, frontmostPID: @escaping () -> pid_t?,
         preferences: UserDefaults = .standard,
         reduceMotion: @escaping @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         initialModifierFlags: @escaping @MainActor () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
         waitForFade: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(160)) },
         previewOpened: @escaping (CardSummary) -> Void = { _ in }) {
        self.viewModel = viewModel
        self.frontmostPID = frontmostPID
        self.preferences = preferences
        self.reduceMotion = reduceMotion
        self.initialModifierFlags = initialModifierFlags
        self.waitForFade = waitForFade
        let initialSharingType: NSWindow.SharingType = viewModel.showDuringScreenSharing ? .readOnly : .none
        panel = Self.makeDeckPanel(
            frame: PanelLayoutGeometry.panelFrame(for: NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)),
            sharingType: initialSharingType,
            viewModel: viewModel,
            fieldBridge: searchFieldBridge,
            resizeHandle: resizeHandle
        )
        resizeHandle.onResize = { [weak self] height, finished in
            self?.resize(to: height, finished: finished)
        }
        hudController.setSharingType(initialSharingType)
        attachPanelCallbacks(to: panel)
        viewModel.onSettingsUpdated = { [weak self] settings in
            self?.applySettings(settings)
        }
        viewModel.onRequestEdit = { [weak self] card in
            self?.showEditor(card)
        }
        viewModel.onRequestPreview = { [weak self] card in
            guard let self else { return }
            searchFieldBridge.resignFocus(in: panel)
            preview.show(card, parent: panel, model: self.viewModel, reduceMotion: self.reduceMotion())
            previewOpened(card)
        }
        viewModel.onClosePreview = { [weak self] in
            guard let self else { return }
            previewController?.hide(animated: !self.reduceMotion())
            panel.makeKey()
            if self.viewModel.focusState.isSearchFieldFocused { searchFieldBridge.focus(in: panel) }
        }
        viewModel.onDragOutside = { [weak self] in self?.hide() }
        viewModel.onDismissPanel = { [weak self] in
            self?.hide(animated: false)
        }
        viewModel.onShowHUD = { [weak self] notice in
            self?.showHUD(notice)
        }
    }

    public var isVisible: Bool { panel.isVisible }
    var isHUDVisible: Bool { hudController.isVisible }
    var panelWindowLevel: NSWindow.Level { panel.level }
    var panelSharingType: NSWindow.SharingType { panel.sharingType }
    var hudWindowLevel: NSWindow.Level { hudController.windowLevel }
    var hudSharingType: NSWindow.SharingType { hudController.sharingType }
    var panelFrame: CGRect { panel.frame }
    var hudFrame: CGRect { hudController.frame }
    var searchField: FocusableSearchTextField { searchFieldBridge.field }
    var dropContainerForTesting: DeckDropContainerView? { dropContainer }
    private var dropContainer: DeckDropContainerView? {
        (panel.contentView as? NSGlassEffectView)?.contentView as? DeckDropContainerView
    }

    func applySettings(_ settings: PasteCoreBridge.Settings) {
        let sharingType: NSWindow.SharingType = settings.showDuringScreenSharing ? .readOnly : .none
        applySharingType(sharingType)
        previewController?.applySharingType(sharingType)
        editor?.syncSharing(with: panel)
        hudController.setSharingType(sharingType)
    }

    private func applySharingType(_ sharingType: NSWindow.SharingType) {
        guard panel.sharingType != sharingType else { return }
        panel.sharingType = sharingType
        // AppKit permanently locks NSWindow.sharingType once lowered to .none; rebuild the panel to re-enable sharing.
        guard panel.sharingType != sharingType else { return }
        previewController?.hide(animated: false)
        let wasVisible = panel.isVisible
        let currentFrame = panel.frame
        let oldContent = panel.contentView
        panel.contentView = nil
        panel.orderOut(nil)
        let replacement = PasteNonActivatingPanel(contentRect: currentFrame)
        replacement.sharingType = sharingType
        replacement.contentView = oldContent
        attachPanelCallbacks(to: replacement)
        panel = replacement
        if wasVisible {
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }

    private static func makeDeckPanel(
        frame: NSRect,
        sharingType: NSWindow.SharingType,
        viewModel: PanelViewModel,
        fieldBridge: SearchFieldBridge,
        resizeHandle: PanelResizeHandle
    ) -> PasteNonActivatingPanel {
        let panel = PasteNonActivatingPanel(contentRect: frame)
        panel.sharingType = sharingType
        let glassView = NSGlassEffectView()
        glassView.style = .regular
        glassView.cornerRadius = PanelLayoutGeometry.panelCornerRadius
        let dropContainer = DeckDropContainerView(viewModel: viewModel)
        let hosting = NSHostingView(rootView: GlassDeckView(viewModel: viewModel, fieldBridge: fieldBridge))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = PanelLayoutGeometry.panelCornerRadius
        hosting.layer?.masksToBounds = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        dropContainer.addSubview(hosting)
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        dropContainer.addSubview(resizeHandle)
        NSLayoutConstraint.activate([
            resizeHandle.leadingAnchor.constraint(equalTo: dropContainer.leadingAnchor, constant: PanelLayoutGeometry.panelCornerRadius),
            resizeHandle.trailingAnchor.constraint(equalTo: dropContainer.trailingAnchor, constant: -PanelLayoutGeometry.panelCornerRadius),
            resizeHandle.topAnchor.constraint(equalTo: dropContainer.topAnchor),
            resizeHandle.heightAnchor.constraint(equalToConstant: 10),
            hosting.leadingAnchor.constraint(equalTo: dropContainer.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: dropContainer.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: dropContainer.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: dropContainer.bottomAnchor)
        ])
        glassView.contentView = dropContainer
        panel.contentView = glassView
        // Resolve the initial SwiftUI layout while the panel is still offscreen.
        glassView.layoutSubtreeIfNeeded()
        return panel
    }

    private func attachPanelCallbacks(to target: PasteNonActivatingPanel) {
        target.onBeforeMouseEvent = { [weak self] event in
            guard let self, event.type != .leftMouseUp else { return false }
            if viewModel.focusState.cardTitleDraft != nil {
                if let field = (panel.firstResponder as? NSTextView)?.delegate as? NSTextField,
                   field !== searchField, field.convert(field.bounds, to: nil).contains(event.locationInWindow) {
                    return false
                }
                viewModel.submitCardTitleDraft()
                return true
            }
            updateSearchFocus(for: event)
            return false
        }
        target.interceptKey = { [weak self] event in
            guard let self else { return false }
            return self.handleShortcut(event) || self.handlePlainTextSearchReturn(event)
        }
        target.onCommandKey = { [weak self] event in
            self?.handleCommandKey(event) ?? false
        }
        target.onKeyDown = { [weak self] event in
            self?.handlePanelKeyDown(event) ?? false
        }
        target.onFlagsChanged = { [weak self] flags in
            self?.syncModifierFlags(flags)
        }
    }

    private func updateSearchFocus(for event: NSEvent) {
        guard case let .searching(search) = viewModel.focusState,
              let point = dropContainer?.deckPoint(fromWindowPoint: event.locationInWindow) else { return }
        // Keep suggestion buttons mounted until their mouse-up action runs.
        guard !searchFieldBridge.suggestionsFrame.contains(point) else { return }
        if searchFieldBridge.capsuleFrame.contains(point) {
            focusSearch()
        } else if search.isEditing {
            viewModel.dispatch(.resignSearchFocus)
            searchFieldBridge.resignFocus(in: panel)
        }
    }

    private func focusSearch() {
        guard viewModel.focusState.acceptsDeckSwitch, !viewModel.focusState.isSearchFieldFocused else { return }
        viewModel.dispatch(.activateSearch(initialText: nil))
        searchFieldBridge.focus(in: panel)
    }

    private func showEditor(_ card: CardSummary) {
        guard let source = viewModel.dataSource as? any ContentEditing else {
            previewController?.hide()
            viewModel.finishEditing(saved: nil)
            viewModel.presentHUD(.readFailed)
            return
        }
        searchFieldBridge.resignFocus(in: panel)
        let currentPreview = previewController?.isVisible == true ? previewController : nil
        editor = ContentEditor(card: card, source: source, parent: panel, preview: currentPreview) { [weak self] sender, event in
            guard let self, self.editor === sender else { return }
            switch event {
            case .invalidatedTarget:
                // A second engine can change the same store without notifying our listener.
                viewModel.editorDidInvalidateTarget()
            case let .finished(saved):
                sender.dismiss()
                self.editor = nil
                panel.makeKey()
                viewModel.finishEditing(saved: saved)
                if viewModel.focusState.isSearchFieldFocused { searchFieldBridge.focus(in: panel) }
            }
        }
        // Order the replacement above the bubble before removing it, without a dismiss animation.
        previewController?.hide()
    }

    public func toggle() {
        if let editor {
            editor.window.makeKeyAndOrderFront(nil)
            return
        }
        if viewModel.focusState.isVisible {
            viewModel.dispatch(.close)
        } else {
            show()
        }
    }

    private func invalidatePendingHide() {
        hideGeneration &+= 1
        finishHiding?.cancel()
        finishHiding = nil
        revealTask?.cancel()
        revealTask = nil
    }

    private func scheduleCardReveal() {
        let revealGeneration = viewModel.revealGeneration
        revealTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard let self, !Task.isCancelled,
                  self.viewModel.revealGeneration == revealGeneration,
                  self.viewModel.focusState.isVisible else { return }
            self.viewModel.commitRevealAnimation()
            self.revealTask = nil
        }
    }

    public func show() {
        let wasVisible = panel.isVisible
        invalidatePendingHide()
        let activeScreen = PanelLayoutGeometry.screen(containing: NSEvent.mouseLocation, screens: NSScreen.screens)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let screenFrame = activeScreen?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let saved = preferences.object(forKey: Self.heightKey) as? Int
        let height = saved.map { CGFloat($0) } ?? PanelLayoutGeometry.panelHeight
        let targetFrame = PanelLayoutGeometry.panelFrame(for: screenFrame, height: height)
        restingPanelFrame = targetFrame

        let targetPID = frontmostPID()
        let heldModifiers = initialModifierFlags()

        if reduceMotion() {
            viewModel.completeRevealImmediately()
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 1
            presentPanel(on: activeScreen, frame: targetFrame, targetPID: targetPID, heldModifiers: heldModifiers)
            return
        }

        let isInterruptingHide = wasVisible && panel.frame.width == targetFrame.width && panel.frame.minX == targetFrame.minX
        if isInterruptingHide {
            viewModel.completeRevealImmediately()
        } else {
            viewModel.prepareRevealAnimation()
            let hasScreenBelow = PanelLayoutGeometry.hasScreenBelow(
                screenFrame,
                among: NSScreen.screens.map(\.frame)
            )
            let slideDistance = PanelLayoutGeometry.slideOffset(for: targetFrame, hasScreenBelow: hasScreenBelow)
            let startFrame = targetFrame.offsetBy(dx: 0, dy: -slideDistance)
            panel.setFrame(startFrame, display: false)
            panel.alphaValue = 0.85
        }

        presentPanel(on: activeScreen, frame: targetFrame, targetPID: targetPID, heldModifiers: heldModifiers)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1
        }

        if !isInterruptingHide {
            scheduleCardReveal()
        }
    }

    private func presentPanel(
        on screen: NSScreen?, frame: CGRect, targetPID: pid_t?, heldModifiers: NSEvent.ModifierFlags
    ) {
        panel.orderFrontRegardless()
        panel.makeKey()
        // Present the panel chrome before laying out a new session’s card list.
        CATransaction.flush()
        viewModel.openPanel(targetPID: targetPID)
        latchHeldSummonModifiers(heldModifiers)
        installOutsideClickMonitor()
        repositionLiveHUDIfNeeded(on: screen, panelFrame: frame)
    }

    private func repositionLiveHUDIfNeeded(on screen: NSScreen?, panelFrame: CGRect) {
        guard hudController.isVisible else { return }
        hudController.reposition(on: screen, avoidingPanelFrame: panelFrame)
    }

    private func resize(to height: CGFloat, finished: Bool) {
        guard var frame = restingPanelFrame else { return }
        let screen = panel.screen
        frame.size.height = PanelLayoutGeometry.clampedHeight(height, screenHeight: screen?.frame.height ?? 800)
        if frame != restingPanelFrame {
            restingPanelFrame = frame
            panel.setFrame(frame, display: true)
            repositionLiveHUDIfNeeded(on: screen, panelFrame: frame)
        }
        if finished { preferences.set(Int(frame.height), forKey: Self.heightKey) }
    }

    func dismissForMenu() {
        guard isVisible, editor == nil else { return }
        hide(animated: false)
    }

    public func hide(animated: Bool = true) {
        editor?.dismiss()
        editor = nil
        resizeHandle.cancel()
        invalidatePendingHide()
        suppressedQuickPasteUntilRelease = false
        suppressedPlainTextUntilRelease = false
        removeOutsideClickMonitor()
        previewController?.hide(animated: false)
        searchFieldBridge.resignFocus(in: panel)
        viewModel.closePanel()
        guard panel.isVisible else {
            restingPanelFrame = nil
            viewModel.completeRevealImmediately()
            return
        }

        guard animated, !reduceMotion() else {
            panel.orderOut(nil)
            panel.alphaValue = 1
            restingPanelFrame = nil
            viewModel.completeRevealImmediately()
            return
        }

        let target = restingPanelFrame ?? panel.frame
        let activeScreen = panel.screen ?? PanelLayoutGeometry.screen(containing: target.origin, screens: NSScreen.screens)
        let hasScreenBelow = activeScreen.map { screen in
            PanelLayoutGeometry.hasScreenBelow(screen.frame, among: NSScreen.screens.map(\.frame))
        } ?? false
        let slideDistance = PanelLayoutGeometry.slideOffset(for: target, hasScreenBelow: hasScreenBelow)
        let endFrame = target.offsetBy(dx: 0, dy: -slideDistance)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }
        // Native drag tracking can interrupt the AppKit animation completion handler.
        let generation = hideGeneration
        finishHiding = Task { [weak self, waitForFade] in
            do { try await waitForFade() } catch { return }
            guard let self, !Task.isCancelled, self.hideGeneration == generation,
                  !self.viewModel.focusState.isVisible else { return }
            self.panel.orderOut(nil)
            self.panel.alphaValue = 1
            self.restingPanelFrame = nil
            self.viewModel.completeRevealImmediately()
            self.finishHiding = nil
        }
    }

    public func showHUD(_ notice: HUDNotice) {
        let activeScreen = panel.isVisible
            ? (panel.screen ?? PanelLayoutGeometry.screen(containing: (restingPanelFrame ?? panel.frame).origin, screens: NSScreen.screens))
            : PanelLayoutGeometry.screen(containing: NSEvent.mouseLocation, screens: NSScreen.screens)
        let targetScreen = activeScreen ?? NSScreen.main ?? NSScreen.screens.first
        let avoidingFrame = panel.isVisible ? (restingPanelFrame ?? panel.frame) : nil
        hudController.show(notice, deck: panel, on: targetScreen, avoidingPanelFrame: avoidingFrame, reduceMotion: reduceMotion())
    }

    func handlePanelKeyDownForTesting(_ event: NSEvent) -> Bool {
        handlePanelKeyDown(event)
    }

    func handleFlagsChangedForTesting(_ flags: NSEvent.ModifierFlags) {
        syncModifierFlags(flags)
    }

    private func latchHeldSummonModifiers(_ rawFlags: NSEvent.ModifierFlags) {
        let flags = rawFlags.shortcutFlags
        suppressedQuickPasteUntilRelease = flags.contains(viewModel.quickPasteModifier.eventFlag)
        suppressedPlainTextUntilRelease = flags.contains(viewModel.plainTextKey.eventFlag)
        viewModel.updateModifiers(command: false, plainText: false)
    }

    private func syncModifierFlags(_ rawFlags: NSEvent.ModifierFlags) {
        let flags = rawFlags.shortcutFlags
        let quick = viewModel.quickPasteModifier.eventFlag
        if !flags.contains(quick) { suppressedQuickPasteUntilRelease = false }
        if !flags.contains(viewModel.plainTextKey.eventFlag) { suppressedPlainTextUntilRelease = false }
        let plainQuickPaste = isPlainTextQuickPaste(flags)
        let plain = viewModel.isPlainTextShortcut(flags) || plainQuickPaste
        let quickPaste = flags == quick || plainQuickPaste
        viewModel.updateModifiers(command: quickPaste && !suppressedQuickPasteUntilRelease,
                                  plainText: plain && !suppressedPlainTextUntilRelease)
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .otherMouseDown]
        // Global monitors only receive clicks delivered to other processes.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] event in
            MainActor.assumeIsolated { self?.handleOutsideClick(windowNumber: event.windowNumber) }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleLocalClick(in: event.window) ?? false }
            return consumed ? nil : event
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.syncModifierFlags(event.modifierFlags) }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.syncModifierFlags(event.modifierFlags) }
            return event
        }
    }

    func handleLocalClick(in window: NSWindow?) -> Bool {
        if window === panel {
            if let editor {
                editor.window.makeKeyAndOrderFront(nil)
                return true
            }
            if case .previewing = viewModel.focusState { viewModel.dispatch(.closePreview) }
        } else if window?.level == .normal {
            dismissForOutsideClick()
        }
        return false
    }

    func handleOutsideClick(windowNumber: Int) {
        // Dismiss only when the click reaches the desktop or an application content window.
        guard let id = CGWindowID(exactly: windowNumber), id != kCGNullWindowID,
              let window = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              let level = window[kCGWindowLayer as String] as? Int,
              level <= NSWindow.Level.modalPanel.rawValue else { return }
        dismissForOutsideClick()
    }

    private func dismissForOutsideClick() {
        guard editor == nil else { return }
        if viewModel.focusState.cardTitleDraft != nil { viewModel.submitCardTitleDraft() }
        else if viewModel.focusState.pinboardDraft != nil { viewModel.submitPinboardDraft() }
        else if case .modal = viewModel.focusState { viewModel.dispatch(.closeModal) }
        else { hide() }
    }

    private func removeOutsideClickMonitor() {
        for monitor in [outsideClickMonitor, localClickMonitor, globalFlagsMonitor, localFlagsMonitor].compactMap({ $0 }) {
            NSEvent.removeMonitor(monitor)
        }
        outsideClickMonitor = nil
        localClickMonitor = nil
        globalFlagsMonitor = nil
        localFlagsMonitor = nil
    }

    func shouldCopyCards(in editor: NSTextView?) -> Bool {
        guard viewModel.focusState.acceptsDeckSwitch, editor?.hasMarkedText() != true else { return false }
        if !viewModel.focusState.isSearchFieldFocused { return true }
        return viewModel.multipleSelection != nil && (editor?.selectedRange().length ?? 0) == 0
    }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        if let editor {
            editor.window.makeKey()
            return true
        }
        if handleCardCommand(event) || handleFieldEditing(event) { return true }
        // A key the modal declines belongs to its field editor (e.g. ⌥2).
        if case .modal = viewModel.focusState { return handleModalKey(event) }
        return handleDeckShortcut(event) || handleQuickPasteKey(event)
    }

    private func handleCardCommand(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.shortcutFlags == .command else { return false }
        let field = panel.firstResponder as? NSTextView
        switch Int(event.keyCode) {
        case kVK_ANSI_E where field?.hasMarkedText() != true: viewModel.requestEdit()
        case kVK_ANSI_C where shouldCopyCards(in: field): viewModel.pasteSelection(copyOnly: true)
        default: return false
        }
        return true
    }

    // The nonactivating panel has no Edit menu to route these equivalents.
    // Restrict them to our own first responder and leave composition to the IME.
    private func handleFieldEditing(_ event: NSEvent) -> Bool {
        guard let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
        return Self.handleTextEditing(event, editor: editor)
    }

    static func handleTextEditing(_ event: NSEvent, editor: NSTextView) -> Bool {
        let flags = event.modifierFlags.shortcutFlags
        guard editor.isEditable, !editor.hasMarkedText() else { return false }
        switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "a"): editor.selectAll(nil)
        case (.command, "c"): editor.copy(nil)
        case (.command, "x"): editor.cut(nil)
        case (.command, "v"): editor.paste(nil)
        case (.command, "z"): editor.undoManager?.undo()
        case ([.command, .shift], "z"): editor.undoManager?.redo()
        default: return false
        }
        return true
    }

    private func handleDeckShortcut(_ event: NSEvent) -> Bool {
        guard viewModel.focusState.acceptsDeckSwitch else { return false }
        let flags = event.modifierFlags.shortcutFlags
        switch (Int(event.keyCode), flags) {
        case (kVK_ANSI_A, .command):
            guard !viewModel.focusState.isSearchFieldFocused else { return false }
            viewModel.selectAllCards()
        case (kVK_ANSI_LeftBracket, .command): viewModel.stepDeck(-1, wraps: false)
        case (kVK_ANSI_RightBracket, .command): viewModel.stepDeck(1, wraps: false)
        case (kVK_Tab, .control): viewModel.stepDeck(1, wraps: true)
        case (kVK_Tab, [.control, .shift]): viewModel.stepDeck(-1, wraps: true)
        default: return false
        }
        return true
    }

    private func handleModalKey(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_Escape) {
            guard (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            viewModel.dispatch(.closeModal)
            return true
        }
        return event.modifierFlags.shortcutFlags == .command &&
            (event.keyCode == UInt16(kVK_ANSI_F) || Self.quickPasteSlot(for: event.keyCode) != nil)
    }

    private func handleQuickPasteKey(_ event: NSEvent) -> Bool {
        guard viewModel.focusState.isVisible else { return false }
        let flags = event.modifierFlags.shortcutFlags
        let quick = viewModel.quickPasteModifier.eventFlag
        let plain = isPlainTextQuickPaste(flags)
        guard flags == quick || plain,
              let slot = Self.quickPasteSlot(for: event.keyCode) else {
            return false
        }
        viewModel.dispatch(.quickPaste(slot: slot, plainText: plain))
        return true
    }

    private func isPlainTextQuickPaste(_ flags: NSEvent.ModifierFlags) -> Bool {
        let quick = viewModel.quickPasteModifier.eventFlag
        return flags != quick && flags == quick.union(viewModel.plainTextKey.eventFlag)
    }

    private func handlePlainTextSearchReturn(_ event: NSEvent) -> Bool {
        guard case .searching = viewModel.focusState,
              event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter),
              viewModel.isPlainTextShortcut(event.modifierFlags),
              (searchFieldBridge.field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return false }
        viewModel.dispatch(.confirmPrimary(plainText: true, hasMarkedText: false))
        return true
    }

    private func handleCommandKey(_ event: NSEvent) -> Bool {
        if handleShortcut(event) { return true }
        guard event.modifierFlags.shortcutFlags == .command, event.keyCode == UInt16(kVK_ANSI_F) else { return false }
        focusSearch()
        return true
    }

    private func handlePanelKeyDown(_ event: NSEvent) -> Bool {
        if handleShortcut(event) { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch viewModel.focusState {
        case .previewing:
            if [UInt16(kVK_Escape), UInt16(kVK_Space)].contains(event.keyCode) {
                viewModel.dispatch(.closePreview)
                return true
            }
            return false
        case .browsing:
            return handleBrowsingKey(event, flags: flags)
        case let .searching(search):
            if event.keyCode == UInt16(kVK_Escape) {
                viewModel.dispatch(.escape(hasMarkedText: false))
                return true
            }
            guard !search.isEditing else { return false }
            return handleBrowsingKey(event, flags: flags)
        case .hidden, .modal:
            return false
        }
    }

    private func handleBrowsingKey(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        switch event.keyCode {
        case UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow):
            let delta = event.keyCode == UInt16(kVK_LeftArrow) ? -1 : 1
            if flags.shortcutFlags == .shift { viewModel.extendSelection(delta: delta) }
            else { viewModel.dispatch(.moveSelection(delta: delta)) }
            return true
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter):
            let plain = viewModel.isPlainTextShortcut(flags)
            viewModel.dispatch(.confirmPrimary(plainText: plain, hasMarkedText: false))
            return true
        case UInt16(kVK_Space):
            viewModel.dispatch(.requestPreview(cardID: nil))
            return true
        case UInt16(kVK_Delete), UInt16(kVK_ForwardDelete):
            viewModel.dispatch(.deleteCard(cardID: nil))
            return true
        case UInt16(kVK_Escape):
            if viewModel.multipleSelection != nil { viewModel.collapseSelection() }
            else { hide(animated: true) }
            return true
        default:
            if Self.printableSearchCharacter(from: event, flags: flags) != nil {
                viewModel.dispatch(.activateSearch(initialText: nil))
                let query = viewModel.focusState.searchState?.query ?? ""
                return searchFieldBridge.focusAndForward(event: event, in: panel, query: query)
            }
            return false
        }
    }

    nonisolated private static let digitKeySlots: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3,
        kVK_ANSI_4: 4, kVK_ANSI_5: 5, kVK_ANSI_6: 6,
        kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9
    ]

    nonisolated static func quickPasteSlot(for keyCode: UInt16) -> Int? {
        digitKeySlots[Int(keyCode)]
    }

    static func printableSearchCharacter(from event: NSEvent, flags: NSEvent.ModifierFlags) -> String? {
        guard !flags.contains(.command), !flags.contains(.control),
              let chars = event.characters, !chars.isEmpty else { return nil }
        let scalars = chars.unicodeScalars
        guard scalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        return chars
    }

    isolated deinit {
        revealTask?.cancel()
        finishHiding?.cancel()
        editor?.dismiss()
        previewController?.hide()
        removeOutsideClickMonitor()
    }
}

@MainActor
final class PasteNonActivatingPanel: NSPanel {
    var interceptKey: ((NSEvent) -> Bool)?
    var onBeforeMouseEvent: ((NSEvent) -> Bool)?
    var onAfterMouseEvent: ((NSEvent) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, interceptKey?(event) == true { return }
        if event.type == .scrollWheel, handleHorizontalWheelScroll(event) { return }
        let isMouseClickEvent = event.type == .leftMouseDown || event.type == .leftMouseUp ||
            event.type == .rightMouseDown || event.type == .otherMouseDown
        if isMouseClickEvent, onBeforeMouseEvent?(event) == true { return }
        super.sendEvent(event)
        if isMouseClickEvent { onAfterMouseEvent?(event) }
    }

    private func handleHorizontalWheelScroll(_ event: NSEvent) -> Bool {
        guard shouldRedirectWheel(event), let contentView else { return false }
        let verticalDelta = event.scrollingDeltaY
        guard let scrollView = scrollView(at: event, in: contentView),
              let documentView = scrollView.documentView else { return false }
        let clipView = scrollView.contentView
        guard documentView.bounds.width > clipView.bounds.width,
              documentView.bounds.height <= clipView.bounds.height + 1 else { return false }

        // Re-dispatching a synthesized wheel event can lose the AppKit scroll target.
        var proposedBounds = clipView.bounds
        proposedBounds.origin.x -= event.hasPreciseScrollingDeltas ? verticalDelta : verticalDelta * 32
        clipView.scroll(to: clipView.constrainBoundsRect(proposedBounds).origin)
        scrollView.reflectScrolledClipView(clipView)
        return true
    }

    private func shouldRedirectWheel(_ event: NSEvent) -> Bool {
        let horizontal = event.scrollingDeltaX
        guard abs(event.scrollingDeltaY) > abs(horizontal) else { return false }
        // Keep diagonal trackpad gestures and momentum on their native AppKit path.
        return horizontal == 0 || (event.phase.isEmpty && event.momentumPhase.isEmpty)
    }

    private func scrollView(at event: NSEvent, in contentView: NSView) -> NSScrollView? {
        let windowPoint = event.window == nil ? convertPoint(fromScreen: event.locationInWindow) : event.locationInWindow
        let hitPoint = contentView.superview?.convert(windowPoint, from: nil) ?? windowPoint
        let hitView = contentView.hitTest(hitPoint)
        return (hitView as? NSScrollView) ?? hitView?.enclosingScrollView
    }

    var onCommandKey: ((NSEvent) -> Bool)?
    var onKeyDown: ((NSEvent) -> Bool)?
    var onFlagsChanged: ((NSEvent.ModifierFlags) -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onCommandKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) == true { return }
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        onFlagsChanged?(event.modifierFlags)
        super.flagsChanged(with: event)
    }
}

@MainActor
private final class PasteHUDController {
    private var panel: NSPanel
    private var dismissTask: Task<Void, Never>?

    init() {
        panel = Self.makePanel(frame: NSRect(x: 0, y: 0, width: 340, height: 42), sharingType: .none)
    }

    private static func makePanel(frame: NSRect, sharingType: NSWindow.SharingType) -> NSPanel {
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = PanelLayoutGeometry.hudWindowLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.sharingType = sharingType
        return panel
    }

    var isVisible: Bool { panel.isVisible }
    var windowLevel: NSWindow.Level { panel.level }
    var sharingType: NSWindow.SharingType { panel.sharingType }
    var frame: CGRect { panel.frame }

    func setSharingType(_ sharingType: NSWindow.SharingType) {
        guard panel.sharingType != sharingType else { return }
        panel.sharingType = sharingType
        guard panel.sharingType != sharingType else { return }
        let wasVisible = panel.isVisible
        let currentFrame = panel.frame
        let oldContent = panel.contentView
        panel.contentView = nil
        panel.orderOut(nil)
        panel = Self.makePanel(frame: currentFrame, sharingType: sharingType)
        panel.contentView = oldContent
        if wasVisible {
            panel.orderFrontRegardless()
        }
    }

    func reposition(on screen: NSScreen?, avoidingPanelFrame panelFrame: CGRect?) {
        guard panel.isVisible else { return }
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        panel.setFrame(
            PanelLayoutGeometry.hudFrame(for: visibleFrame, size: panel.frame.size, avoidingPanelFrame: panelFrame),
            display: true
        )
        panel.orderFrontRegardless()
    }

    func show(
        _ notice: HUDNotice,
        deck: NSWindow,
        on screen: NSScreen?,
        avoidingPanelFrame panelFrame: CGRect? = nil,
        reduceMotion: Bool = false
    ) {
        dismissTask?.cancel()
        let content = HUDToastView(notice: notice) { [weak self] in
            if let url = notice.actionURL {
                NSWorkspace.shared.open(url)
            }
            self?.dismiss()
        }
        let hosting = NSHostingView(rootView: content.modifier(PanelGlassWindowAppearance(window: panel, deck: deck)))
        let fittingSize = hosting.fittingSize
        // Preserve the 520-point content cap plus the shadow margin on each side.
        let size = CGSize(width: min(532, fittingSize.width), height: fittingSize.height)
        panel.contentView = hosting

        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        panel.setFrame(
            PanelLayoutGeometry.hudFrame(for: visibleFrame, size: size, avoidingPanelFrame: panelFrame),
            display: true
        )
        if reduceMotion {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
                panel.animator().alphaValue = 1
            }
        }

        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4.5)) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        panel.orderOut(nil)
    }
}

private struct HUDToastView: View {
    let notice: HUDNotice
    let onAction: () -> Void

    private var hudIconName: String {
        if notice.actionURL != nil { return "hand.raised.circle.fill" }
        if notice == .alreadyInPinboard { return "pin.circle.fill" }
        return "exclamationmark.triangle.fill"
    }

    private var hudIconColor: Color {
        if notice.actionURL != nil || notice == .alreadyInPinboard { return Color.accentColor }
        return .orange
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: hudIconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(hudIconColor)

            Text(notice.message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let actionTitle = notice.actionTitle {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .frame(minWidth: 220, minHeight: 38)
        .background { PanelGlassBackground(shape: Capsule()) }
        .contentShape(Capsule())
        .onTapGesture {
            if notice.actionURL != nil { onAction() }
        }
        .padding(6)
    }
}
