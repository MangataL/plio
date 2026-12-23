import AppKit
import Observation
import OSLog
import PasteCoreBridge

public struct HUDNotice: Equatable, Sendable {
    public let message: String
    public let actionTitle: String?
    public let actionURL: URL?

    public init(message: String, actionTitle: String? = nil, actionURL: URL? = nil) {
        self.message = message
        self.actionTitle = actionTitle
        self.actionURL = actionURL
    }

    public static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    public static let accessibilityFallback = HUDNotice(
        message: "已复制，按 ⌘V 粘贴",
        actionTitle: "开启自动粘贴",
        actionURL: accessibilitySettingsURL
    )

    public static let missingFiles = HUDNotice(message: "文件已失效，无法粘贴")
    static let fileAccessDenied = HUDNotice(message: "无法访问文件，请先在原应用中另存后再复制")
    static let missingDragFiles = HUDNotice(message: "文件已失效")
    public static let readFailed = HUDNotice(message: "无法读取该条记录")
    public static let noPlainText = HUDNotice(message: "当前项目不支持纯文本粘贴")
    public static let alreadyInPinboard = HUDNotice(message: "已在此分组中")
    static let lastReferenceProtected = HUDNotice(message: "卡片没有其他保留位置，已取消移出")
}

public enum PanelEmptyState: Equatable, Sendable {
    case none
    case noHistory
    case noSearchResults
}

public struct ScrollTarget: Equatable, Sendable {
    public let cardID: String
    public let nonce: UInt64
}

@MainActor
@Observable
public final class PanelViewModel: EngineEventReceiver {
    public typealias PasteHandler = @MainActor (_ id: String, _ plainText: Bool, _ dismiss: @escaping () -> Void) async throws -> PasteOutcome

    private let fileStatuses: NSCache<NSString, FileAvailability> = {
        let cache = NSCache<NSString, FileAvailability>()
        cache.countLimit = 256
        return cache
    }()

    func fileStatus(for id: String) -> FileAvailability {
        if let status = fileStatuses.object(forKey: id as NSString) { return status }
        let status = FileAvailability(id: id, source: dataSource)
        fileStatuses.setObject(status, forKey: id as NSString)
        return status
    }

    public let dataSource: any PanelDataSource
    public let appIcons: AppIconCache
    public let imageCache: ImageMemoryCache
    public let dragCoordinator: DeckDragCoordinator

    public private(set) var focusState: PanelFocusState = .hidden
    var multipleSelection: CardSelection?
    public private(set) var activeDeck: DeckSelection = .history
    public private(set) var deckTransitionDirection = 0
    private struct PendingWrite {
        let edit: PanelEdit
        let panelSession: UInt64
        let interaction: UInt64
        let filterVersion: UInt64
        let dropID: UUID?
    }

    // The last confirmed snapshot never contains speculative edits. After a
    // failure we replay only later writes, even if the next database read fails.
    private var committed = PanelContent()
    private var projected: PanelContent?
    @ObservationIgnored private var writes: [PendingWrite] = []
    @ObservationIgnored private var writeTask: Task<Bool, Never>?
    @ObservationIgnored private var clearingHistory = false
    @ObservationIgnored private var latestDrop: UUID?
    private var content: PanelContent { projected ?? committed }
    private var pinboardRefresh: Task<Void, Never>?
    public var pinboards: [Pinboard] { content.pinboards }
    var displayedPage: DeckPage? { content.page }
    public var cards: [CardSummary] {
        guard let page = displayedPage, page.deck == activeDeck else { return [] }
        return page.cards
    }
    // The preview can outlive its bubble while the editor owns keyboard focus.
    // Its target may differ from the selection to restore on dismissal.
    private struct PreviewSession {
        let targetID: String
        var cards: [CardSummary]
        var latestCaptureID: String?
        var pendingPresentation = true
    }
    private var preview: PreviewSession?
    var deckCards: [CardSummary] { preview?.cards ?? cards }
    let arrivals = LiveCardArrivals()
    private(set) var cardRemovalRevision: UInt64 = 0
    public private(set) var sourceApps: [SourceAppSummary] = []
    public var nextCursor: CardCursor? { isCurrentPageReady ? displayedPage?.cursor : nil }
    public private(set) var isPaused: Bool = false
    public private(set) var shortcutDisplay: String = "⇧⌘V"
    public private(set) var quickPasteModifier: QuickPasteModifier = .command
    private var keepPanelOpenAfterAddingToStack = false
    private(set) var plainTextKey: PlainTextModifier = .shift
    public private(set) var showDuringScreenSharing: Bool = false
    public var hasLoadedOnce: Bool { displayedPage != nil }
    public private(set) var scrollTarget: ScrollTarget?
    public private(set) var iconRevision: UInt64 = 0
    public private(set) var lastHUDNotice: HUDNotice?
    public private(set) var lastQueryError: String?
    public private(set) var isDeckRevealed: Bool = true
    public private(set) var revealGeneration: UInt64 = 0
    public private(set) var isCommandPressed: Bool = false
    public private(set) var isPlainTextModifierPressed = false

    public var onDismissPanel: () -> Void = {}
    var onVisibilityChanged: (Bool) -> Void = { _ in }
    var stackShortcut: () -> HotkeyShortcut? = { nil }
    var onAddToStack: ([CardSummary]) -> Bool = { _ in false }
    var onDragOutside: () -> Void = {}
    public var onShowHUD: (HUDNotice) -> Void = { _ in }
    var onRequestEdit: (CardSummary) -> Void = { _ in }
    public var onRequestPreview: (CardSummary) -> Void = { _ in }
    public var onClosePreview: () -> Void = {}
    public var onResumeCapture: () -> Void = {}
    public var onPauseCapture: () -> Void = {}
    public var onOpenSettings: () -> Void = {}
    public var onClearHistory: () -> Void = {}
    var onCopyText: (String) -> Void = { _ in }
    public var onOpenURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    public var onRevealFiles: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    var onSettingsUpdated: (Settings) -> Void = { _ in }

    typealias SessionPasteHandler = @MainActor (String, Bool, pid_t?, @escaping () -> Bool, @escaping () -> Void) async throws -> PasteOutcome
    typealias SelectionPasteHandler = @MainActor ([String], Bool, Bool, pid_t?, @escaping () -> Bool, @escaping () -> Void) async throws -> PasteOutcome
    private let pasteHandler: SelectionPasteHandler
    private var targetPID: pid_t?
    private var pasting = false
    private var panelSession: UInt64 = 0
    private var interactionGeneration: UInt64 = 0
    private var currentFilterVersion: UInt64 = 0
    @ObservationIgnored private var mountedCardIDs: Set<String> = []
    private var pendingResetToFirst = false
    private var scrollNonce: UInt64 = 0
    @ObservationIgnored private var pendingUpdates = PanelCardUpdates()
    private(set) var queryTask: Task<Void, Never>?
    private(set) var loadMoreTask: Task<Void, Never>?
    private var sourceAppsTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?

    public convenience init(
        dataSource: any PanelDataSource,
        appIcons: AppIconCache,
        imageCache: ImageMemoryCache = ImageMemoryCache(),
        pasteHandler: @escaping PasteHandler
    ) {
        self.init(dataSource: dataSource, appIcons: appIcons, imageCache: imageCache) { id, plain, _, _, dismiss in
            try await pasteHandler(id, plain, dismiss)
        }
    }

    convenience init(dataSource: any PanelDataSource, appIcons: AppIconCache, imageCache: ImageMemoryCache = ImageMemoryCache(),
         dragCoordinator: DeckDragCoordinator = DeckDragCoordinator(),
         pasteHandler: @escaping SessionPasteHandler) {
        self.init(dataSource: dataSource, appIcons: appIcons, imageCache: imageCache, dragCoordinator: dragCoordinator) {
            ids, plain, copyOnly, target, current, dismiss in
            guard let id = ids.first, ids.count == 1, !copyOnly else { throw CancellationError() }
            return try await pasteHandler(id, plain, target, current, dismiss)
        }
    }

    init(dataSource: any PanelDataSource, appIcons: AppIconCache, imageCache: ImageMemoryCache = ImageMemoryCache(),
         dragCoordinator: DeckDragCoordinator = DeckDragCoordinator(),
         pasteHandler: @escaping SelectionPasteHandler) {
        self.dataSource = dataSource
        self.appIcons = appIcons
        self.imageCache = imageCache
        self.dragCoordinator = dragCoordinator
        self.pasteHandler = pasteHandler
    }

    private var pageMatchesFilter: Bool {
        displayedPage?.version == currentFilterVersion
    }

    public var isCurrentPageReady: Bool {
        // A cancelled conflict leaves a visible page whose selection is unsafe until revalidated.
        pageMatchesFilter && pendingUpdates.historyChange != .invalidatedDraft
    }

    public var canReorderActivePinboard: Bool {
        guard case let .pinboard(boardID) = activeDeck,
              !focusState.hasModalFocus,
              focusState.searchState?.hasActiveFilters != true,
              isCurrentPageReady,
              displayedPage?.scope == .pinboard(id: boardID) else {
            return false
        }
        return true
    }

    public var currentQueryFilter: QueryFilter {
        focusState.searchState?.queryFilter() ?? QueryFilter(scope: activeDeck.queryScope, limit: 40)
    }

    // Hover is transient. It must never change the target of Return or quick paste.
    private(set) var membershipHover: MembershipTarget?

    func trackMembership(_ target: MembershipTarget, inside: Bool) {
        if inside {
            guard focusState.acceptsDeckSwitch, dragCoordinator.draggingCardID == nil else { return }
            membershipHover = target
        } else if membershipHover == target {
            membershipHover = nil
        }
    }

    var membershipFocus: MembershipTarget? {
        guard isCurrentPageReady, focusState.acceptsDeckSwitch, dragCoordinator.draggingCardID == nil else { return nil }
        return membershipHover ?? focusState.selectedCardID.map(MembershipTarget.card)
    }

    var highlightedBoardIDs: Set<String> {
        guard case let .card(id) = membershipFocus, let card = deckCards.first(where: { $0.id == id }) else { return [] }
        return Set(memberships(for: card).map(\.id))
    }

    func memberships(for card: CardSummary) -> [Pinboard] {
        guard !card.pinboardIds.isEmpty else { return [] }
        let ids = Set(card.pinboardIds)
        let scope = displayedPage?.scope
        return pinboards.filter { ids.contains($0.id) && scope != .pinboard(id: $0.id) }
    }

    private var usesRecentOrder: Bool {
        if case .pinboard = currentQueryFilter.scope { return false }
        return true
    }

    var activeDeckScopeTitle: String {
        switch activeDeck {
        case .history: "剪贴板历史"
        case let .pinboard(id): pinboards.first { $0.id == id }?.name ?? "当前分组"
        }
    }

    public var currentSuggestions: [SearchSuggestion] {
        guard case let .searching(search) = focusState, search.isEditing else { return [] }
        return SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps, pinboards: pinboards)
    }

    public var emptyState: PanelEmptyState {
        isCurrentPageReady && deckCards.isEmpty ? displayedPage?.emptyState ?? .none : .none
    }

    public func openPanel(targetPID: pid_t? = nil) {
        onVisibilityChanged(true)
        self.targetPID = targetPID
        panelSession &+= 1
        interactionGeneration &+= 1
        dragCoordinator.endCardDrag()
        dragCoordinator.cancelDropPulse()
        multipleSelection = nil
        membershipHover = nil
        latestDrop = nil
        committed.page = nil
        projectWrites()
        activeDeck = .history
        deckTransitionDirection = 0
        refreshPinboards()
        preview = nil
        dispatch(.open(firstCardID: nil))
        refreshSourceApps()
        refreshMetadata()
    }

    public func closePanel() {
        panelSession &+= 1
        interactionGeneration &+= 1
        dragCoordinator.endCardDrag()
        dragCoordinator.cancelDropPulse()
        multipleSelection = nil
        membershipHover = nil
        latestDrop = nil
        cancelPageReads()
        pinboardRefresh?.cancel()
        sourceAppsTask?.cancel()
        metadataTask?.cancel()
        preview = nil
        resetLiveArrivals()
        pendingResetToFirst = false
        isCommandPressed = false
        isPlainTextModifierPressed = false
        focusState = .hidden
        onVisibilityChanged(false)
    }

    func updateModifiers(command: Bool, plainText: Bool) {
        if isCommandPressed != command { isCommandPressed = command }
        if isPlainTextModifierPressed != plainText { isPlainTextModifierPressed = plainText }
    }

    func isPlainTextShortcut(_ rawFlags: NSEvent.ModifierFlags) -> Bool {
        rawFlags.shortcutFlags == plainTextKey.eventFlag
    }

    public func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    public func applySettings(_ settings: Settings) {
        shortcutDisplay = HotkeyShortcut.displayString(for: settings.shortcut)
        keepPanelOpenAfterAddingToStack = settings.keepPanelOpenAfterAddingToStack
        quickPasteModifier = settings.quickPasteModifier
        plainTextKey = settings.plainTextKey
        showDuringScreenSharing = settings.showDuringScreenSharing
        onSettingsUpdated(settings)
    }

    public func prepareRevealAnimation() {
        revealGeneration &+= 1
        isDeckRevealed = false
    }

    public func commitRevealAnimation() {
        isDeckRevealed = true
    }

    public func completeRevealImmediately() {
        revealGeneration &+= 1
        isDeckRevealed = true
    }

    public func resumeCapture() {
        onResumeCapture()
    }

    public func notifyAppIconCached(bundleID: String) {
        imageCache.invalidateAppIcon(bundleID: bundleID)
        iconRevision &+= 1
    }

    public func dispatch(_ input: PanelInput) {
        var input = input
        if let selection = multipleSelection {
            switch input {
            case .escape(hasMarkedText: false) where focusState.acceptsDeckSwitch:
                collapseSelection()
                return
            case .deleteCard(nil) where focusState.acceptsDeckSwitch:
                removeSelectedCards()
                return
            case .reconcileCards:
                // A passive refresh must not steal the selection or scroll away.
                let kept = selection.retaining(Set(cards.map(\.id)))
                multipleSelection = (kept?.ids.count ?? 0) > 1 ? kept : nil
                PanelFocusMachine.setSelection(state: &focusState, id: kept?.focus)
                if kept != nil { input = .reconcileCards(resetToFirst: false) }
            case .selectCard, .moveSelection:
                if focusState.acceptsDeckSwitch { multipleSelection = nil }
            default: break
            }
        }
        trackManualSelectionOverride(for: input)
        let hadModalFocus = focusState.hasModalFocus
        let effects = PanelFocusMachine.reduce(
            state: &focusState,
            input: input,
            cards: cardsForInput(input),
            sourceApps: sourceApps, activeDeck: activeDeck, pinboards: pinboards
        )
        // Crossing a modal boundary revokes work already preparing a clipboard write.
        if hadModalFocus != focusState.hasModalFocus {
            membershipHover = nil
            interactionGeneration &+= 1
            dragCoordinator.endCardDrag()
        }
        for effect in effects {
            if case .confirmPrimary = input, case let .paste(_, plain) = effect, multipleSelection != nil {
                pasteSelection(plainText: plain)
            } else {
                perform(effect)
            }
        }
    }

    private func trackManualSelectionOverride(for input: PanelInput) {
        switch input {
        case .selectCard, .moveSelection:
            membershipHover = nil
            if !cards.isEmpty {
                pendingResetToFirst = false
            }
        default:
            break
        }
    }

    private func cardsForInput(_ input: PanelInput) -> [CardSummary] {
        switch input {
        case .reconcileCards, .moveSelection:
            return cards
        case .open:
            return []
        default:
            return isCurrentPageReady ? deckCards : []
        }
    }

    private func cancelPageReads() {
        queryTask?.cancel()
        queryTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
    }

    public func reloadCards(reason: CardReloadReason = .preserveSelection) {
        cancelPageReads()
        if reason == .resetToFirst {
            multipleSelection = nil
            membershipHover = nil
            currentFilterVersion &+= 1
            pendingResetToFirst = true
            resetLiveArrivals()
            dragCoordinator.endCardDrag()
            lastQueryError = nil
        }
        // Draining the queue always requests the latest filter once. Reads
        // started before a write are cancelled when that write is enqueued.
        guard writeTask == nil else { return }
        let (request, windowLimit) = reloadWindow()
        let previewID = previewToVerify
        queryTask = Task { [weak self, dataSource] in
            var filter = request
            while !Task.isCancelled {
                let result = await PanelCardUpdates.fetch(filter, from: dataSource, previewID: previewID)
                guard !Task.isCancelled, let self else { return }
                // OCR can displace the selection without an item event. Check it
                // again after each await, including changes made during a search.
                if case let .success(snapshot) = result, needsLargerWindow(snapshot.page, limit: filter.limit) {
                    filter.limit = UInt32(clamping: snapshot.page.items.count * 2)
                    continue
                }
                finishReload(result, windowLimit: windowLimit)
                return
            }
        }
    }

    private func reloadWindow() -> (QueryFilter, Int) {
        var filter = currentQueryFilter
        let loaded = pageMatchesFilter ? displayedPage?.loadedCount ?? 0 : 0
        // A failed reorder refresh can leave the tail without a usable cursor.
        let extra = lastQueryError != nil && !usesRecentOrder ? Int(filter.limit) : 0
        let windowLimit = max(Int(filter.limit), loaded + extra)
        filter.limit = UInt32(clamping: windowLimit)
        // Only recent-order queries need lookahead for newly captured rows.
        if usesRecentOrder {
            filter.limit = pendingUpdates.queryLimit(loaded: loaded, minimum: filter.limit)
        }
        return (filter, windowLimit)
    }

    private func finishReload(_ result: Result<PanelCardUpdates.Snapshot, Error>, windowLimit: Int) {
        queryTask = nil
        let resumeTail = pageMatchesFilter && hasMountedTail
        switch result {
        case let .success(snapshot):
            applyLoadedPage(snapshot, windowLimit: windowLimit)
        case let .failure(error):
            pendingUpdates.silenceCaptures()
            lastQueryError = "无法加载卡片，请重试"
            Logger.paste.error("Card query failed: \(error.localizedDescription)")
        }
        loadMountedTailIfNeeded(resuming: resumeTail)
    }

    private func needsLargerWindow(_ page: CardPage, limit: UInt32) -> Bool {
        guard pageMatchesFilter, page.items.count >= limit, let cursor = page.nextCursor else { return false }
        let retained = retainedSelectionIDs
        let received = Set(page.items.map(\.id))
        return cards.contains { card in
            retained.contains(card.id) && cursor.mayPrecede(card) && !received.contains(card.id)
        }
    }

    private var retainedSelectionIDs: Set<String> {
        let selection = switch focusState {
        case let .previewing(_, .browsing(id)): id
        case let .previewing(_, .searching(search)): search.selectedCardID
        default: focusState.selectedCardID
        }
        var retained = multipleSelection?.members ?? []
        if let selection { retained.insert(selection) }
        if let preview { retained.insert(preview.targetID) }
        return retained
    }

    private var previewToVerify: String? {
        guard pendingUpdates.historyChanged, let id = preview?.targetID else { return nil }
        let filter = currentQueryFilter
        guard filter.query != nil || !filter.sourceAppIds.isEmpty || !filter.kinds.isEmpty else { return nil }
        return id
    }

    private func applyLoadedPage(_ snapshot: PanelCardUpdates.Snapshot, windowLimit: Int) {
        let captures = pageMatchesFilter && usesRecentOrder
            ? pendingUpdates.captures(in: snapshot.page, previous: cards, limit: windowLimit) : []
        let page = retainingWindow(in: snapshot.page, windowLimit: windowLimit, captures: captures)
        let selectFirst = pendingResetToFirst || cards.isEmpty
        let historyChanged = pendingUpdates.historyChanged
        pendingUpdates = PanelCardUpdates()
        showArrivals(captures, on: page)
        commitPage(page)
        if preview != nil {
            if multipleSelection == nil, let latest = captures.first { preview?.latestCaptureID = latest.id }
            if historyChanged { reconcilePreview(verifiedID: snapshot.verifiedPreviewID) }
        } else {
            dispatch(.reconcileCards(resetToFirst: selectFirst, capturedID: captures.first?.id))
        }
        pendingResetToFirst = false
    }

    private func retainingWindow(in page: CardPage, windowLimit: Int, captures: [MatchedCapture]) -> CardPage {
        // A live capture directs the strip back to the front. Only a passive
        // refresh, open preview, inline rename or multi-selection retains displaced rows.
        let preserveWindow = captures.isEmpty || preview != nil || multipleSelection != nil || focusState.cardTitleDraft != nil
        return page.keepingWindow(
            scope: currentQueryFilter.scope, limit: windowLimit, retaining: preserveWindow ? Set(cards.map(\.id)) : []
        )
    }

    private func commitPage(_ page: CardPage) {
        lastQueryError = nil
        if let previous = displayedPage?.deck, previous != activeDeck {
            let choices = decks
            if let old = choices.firstIndex(of: previous), let new = choices.firstIndex(of: activeDeck) {
                deckTransitionDirection = (new - old).signum()
            }
        }
        committed.page = DeckPage(deck: activeDeck, scope: currentQueryFilter.scope, version: currentFilterVersion,
                                  filtered: focusState.searchState?.hasActiveFilters == true, result: page)
        dragCoordinator.pruneCardFrames(keeping: Set(page.items.map(\.id)))
    }

    private func showArrivals(_ captures: [MatchedCapture], on page: CardPage) {
        if isDeckRevealed && preview == nil {
            arrivals.present(captures, in: page.items.map(\.id))
        } else {
            arrivals.clear()
        }
    }

    private func reconcilePreview(verifiedID: String?) {
        guard let id = preview?.targetID else { return }
        var liveIDs = Set(cards.map(\.id))
        if let verifiedID { liveIDs.insert(verifiedID) }
        guard liveIDs.contains(id) else {
            invalidatePreview()
            return
        }
        preview?.cards.removeAll { !liveIDs.contains($0.id) }
        presentPreviewIfReady()
    }

    private func resetLiveArrivals() {
        pendingUpdates = PanelCardUpdates()
        arrivals.clear()
    }

    public func loadMoreIfNeeded(nearCardID id: String) {
        mountedCardIDs.insert(id)
        loadMountedTailIfNeeded()
    }

    func cardDisappeared(id: String) {
        trackMembership(.card(id), inside: false)
        mountedCardIDs.remove(id)
    }

    private var hasMountedTail: Bool {
        cards.suffix(6).contains { mountedCardIDs.contains($0.id) }
    }

    private var availableCursor: CardCursor? {
        // An old cursor cannot repair a failed refresh. Keep the retry visible.
        guard lastQueryError == nil, writeTask == nil, queryTask == nil, loadMoreTask == nil else { return nil }
        return nextCursor
    }

    // A refresh can introduce a cursor or interrupt pagination without remounting the tail.
    private func loadMountedTailIfNeeded(resuming: Bool = false) {
        guard focusState.isVisible, resuming || hasMountedTail,
              let cursor = availableCursor else { return }
        var filter = currentQueryFilter
        filter.cursor = cursor
        loadMoreTask = Task { [weak self, dataSource, filter] in
            let result = await PanelCardUpdates.fetch(filter, from: dataSource, previewID: nil)
            guard !Task.isCancelled, let self else { return }
            loadMoreTask = nil
            guard nextCursor == cursor else { return }
            appendPage(result)
        }
    }

    private func appendPage(_ result: Result<PanelCardUpdates.Snapshot, Error>) {
        switch result {
        case let .success(snapshot):
            committed.page?.append(snapshot.page)
            lastQueryError = nil
        case let .failure(error):
            lastQueryError = "无法加载更多卡片，请重试"
            Logger.paste.error("Pagination query failed: \(error.localizedDescription)")
        }
    }

    public func refreshSourceApps() {
        sourceAppsTask?.cancel()
        sourceAppsTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            do {
                let apps = try await self.dataSource.listSourceApps()
                guard !Task.isCancelled else { return }
                self.sourceApps = apps
            } catch {
                guard !Task.isCancelled else { return }
                Logger.paste.error("Source app query failed: \(error.localizedDescription)")
            }
        }
    }

    public func pasteCard(id: String, plainText: Bool = false) {
        guard canAct(on: id) else { return }
        let generation = interactionGeneration
        let filter = currentFilterVersion
        Task { [weak self] in
            guard let self, isContextActionStillValid(cardID: id, session: generation, filterVersion: filter) else { return }
            _ = await executePaste(id: id, plainText: plainText)
        }
    }

    func addToStack(cardID: String? = nil) {
        guard !pasting, !clearingHistory, focusState.acceptsDeckSwitch, isCurrentPageReady else { return }
        let selection: [CardSummary]?
        if let cardID {
            selection = cards.first(where: { $0.id == cardID }).map { [$0] }
        } else {
            selection = selectedCards(matching: selectedCardIDs)
        }
        guard let selection, onAddToStack(selection) else { return }
        guard keepPanelOpenAfterAddingToStack else {
            focusState = .hidden
            onDismissPanel()
            return
        }
        // A context menu can target a different card from the keyboard selection.
        advanceAfterStackAddition(from: cardID ?? focusState.selectedCardID)
    }

    private func advanceAfterStackAddition(from id: String?) {
        guard let id, let index = cards.firstIndex(where: { $0.id == id }) else { return }
        let next = cards[min(index + 1, cards.count - 1)].id
        dispatch(.selectCard(id: next))
        if let frame = dragCoordinator.cardSlots[next]?.frame, let viewport = dragCoordinator.cardStripViewport,
           frame.minX >= viewport.minX, frame.maxX <= viewport.maxX { return }
        scrollToSelection(next)
    }

    func pasteSelection(plainText: Bool = false, copyOnly: Bool = false) {
        let ids = selectedCardIDs
        let generation = interactionGeneration
        let filter = currentFilterVersion
        Task { [weak self] in
            guard let self, generation == interactionGeneration, filter == currentFilterVersion,
                  selectedCards(matching: ids) != nil else { return }
            _ = await executePaste(ids: ids, plainText: plainText, copyOnly: copyOnly, requireSelection: true)
        }
    }

    @discardableResult
    public func executePaste(id: String, plainText: Bool = false) async -> PasteOutcome? {
        await executePaste(ids: [id], plainText: plainText, copyOnly: false, requireSelection: false)
    }

    private func executePaste(ids: [String], plainText: Bool, copyOnly: Bool, requireSelection: Bool) async -> PasteOutcome? {
        guard !pasting, let id = ids.first, canAct(on: id) else { return nil }
        pasting = true
        defer { pasting = false }
        var generation = interactionGeneration
        let filter = currentFilterVersion
        do {
            let outcome = try await pasteHandler(ids, plainText, copyOnly, targetPID, {
                guard self.interactionGeneration == generation, self.currentFilterVersion == filter else { return false }
                if !self.focusState.isVisible { return true }
                if !requireSelection { return self.canAct(on: id) }
                // Reconciliation prunes removed IDs. Compare the selection
                // snapshot without rebuilding the whole page on every read.
                return self.isCurrentPageReady && self.focusState.acceptsDeckSwitch && self.selectedCardIDs == ids
            }, {
                self.focusState = .hidden
                self.onDismissPanel()
                generation = self.interactionGeneration
            })
            handlePasteOutcome(outcome)
            return outcome
        } catch PasteExecutor.Failure.fileAccessDenied {
            if interactionGeneration == generation { presentHUD(.fileAccessDenied) }
            return nil
        } catch PasteExecutor.Failure.clipboardChanged {
            if interactionGeneration == generation { presentHUD(.init(message: "剪贴板已变化，请重试")) }
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            Logger.paste.error("Paste failed: \(error.localizedDescription)")
            if interactionGeneration == generation, focusState.isVisible { presentHUD(.readFailed) }
            return nil
        }
    }

    func requestEdit(cardID: String? = nil) {
        guard !pasting, !clearingHistory, multipleSelection == nil,
              let id = cardID ?? focusState.selectedCardID, canAct(on: id),
              let card = deckCards.first(where: { $0.id == id }), card.kind.supportsEditing else { return }
        dispatch(.openModal(.editContent))
        onRequestEdit(card)
    }

    func finishEditing(saved: CardSummary?) {
        dispatch(.closeModal)
        if preview != nil { endPreview() }
        guard let saved else { return }
        committed.page?.cards.applyEditedCard(saved)
        pendingUpdates.historyChange = .refresh
        reloadCards()
    }

    public func openLink(cardID: String) {
        loadDetailForAction(cardID: cardID, label: "Open link") { detail in
            guard case let .link(urlString, _, _, _, _) = detail,
                  let url = URL(string: urlString) else { return }
            self.dismissAndRun { self.onOpenURL(url) }
        }
    }

    public func revealInFinder(cardID: String) {
        loadDetailForAction(cardID: cardID, label: "Reveal in Finder") { detail in
            guard case let .files(files) = detail else { return }
            let existing = files.filter(\.exists).compactMap(\.path).map { URL(fileURLWithPath: $0) }
            guard !existing.isEmpty else {
                self.presentHUD(.missingFiles)
                return
            }
            self.dismissAndRun { self.onRevealFiles(existing) }
        }
    }

    // An AppKit menu or a drag preparation can outlive the view that created it.
    func cardInteractionCheck(id: String, version: UInt64) -> @MainActor () -> Bool {
        let session = interactionGeneration
        return { [weak self] in
            guard let self, self.focusState.acceptsDeckSwitch else { return false }
            return self.isContextActionStillValid(cardID: id, session: session, filterVersion: version)
        }
    }

    private func canAct(on cardID: String) -> Bool {
        guard focusState.isVisible, preview?.pendingPresentation != true else { return false }
        if case .modal = focusState { return false }
        return isCurrentPageReady && deckCards.contains(where: { $0.id == cardID })
    }

    private func dismissAndRun(_ action: () -> Void) {
        focusState = .hidden
        onDismissPanel()
        action()
    }

    private func loadDetailForAction(cardID: String, label: String, handle: @escaping @MainActor (ItemDetail) -> Void) {
        guard canAct(on: cardID) else { return }
        let capturedSession = interactionGeneration
        let capturedFilter = currentFilterVersion
        Task { [weak self] in
            guard let self else { return }
            do {
                let detail = try await self.dataSource.loadItemDetail(id: cardID)
                guard self.isContextActionStillValid(cardID: cardID, session: capturedSession, filterVersion: capturedFilter) else {
                    return
                }
                handle(detail)
            } catch {
                guard self.isContextActionStillValid(cardID: cardID, session: capturedSession,
                                                     filterVersion: capturedFilter) else { return }
                Logger.paste.error("\(label) failed: \(error.localizedDescription)")
                self.presentHUD(.readFailed)
            }
        }
    }

    private func isContextActionStillValid(cardID: String, session: UInt64, filterVersion: UInt64) -> Bool {
        focusState.isVisible
            && interactionGeneration == session
            && currentFilterVersion == filterVersion
            && canAct(on: cardID)
    }

    // A title can add or remove a search hit. An in-flight query may also
    // contain the old title. Both cases need a fresh snapshot.
    private func applyMetadataIfPossible(_ card: CardSummary, at index: Int?) -> Bool {
        guard currentQueryFilter.query == nil,
              isCurrentPageReady, writeTask == nil, queryTask == nil, loadMoreTask == nil else { return false }
        if let index, cards[index].freshness == card.freshness {
            committed.page?.cards[index].metadata = card.metadata
            committed.page?.cards[index].thumbnailPath = card.thumbnailPath
        }
        return true
    }

    public func engineDidUpdateItem(_ card: CardSummary, cause: ItemUpdateCause = .linkMetadata) {
        guard focusState.isVisible else { return }
        let index = cards.firstIndex { $0.id == card.id }
        if let index, cards[index].freshness > card.freshness { return }
        if cause == .linkMetadata, applyMetadataIfPossible(card, at: index) { return }

        pendingUpdates.record(card, cause: cause, query: currentQueryFilter.query)
        reloadCards(reason: .preserveSelection)
        if cause == .capture { refreshSourceApps() }
    }

    func imageTextIndexChanged() {
        guard focusState.isVisible else { return }
        let filter = currentQueryFilter
        guard filter.query != nil, filter.kinds.isEmpty || filter.kinds.contains(.image) else { return }
        reloadCards(reason: .preserveSelection)
    }

    func editorDidInvalidateTarget() {
        pendingUpdates.historyChange = .invalidatedDraft
        engineDidChangeHistory()
    }

    public func engineDidChangeHistory() {
        guard focusState.isVisible, !clearingHistory else { return }
        // A history change can invalidate the target even while writes are draining.
        if !pendingUpdates.historyChanged { pendingUpdates.historyChange = .refresh }
        guard writeTask == nil else { return }
        refreshPinboards()
        reloadCards(reason: .preserveSelection)
        refreshSourceApps()
    }

    func scrollToSelection(_ id: String) { perform(.scrollToCard(id: id)) }

    private func perform(_ effect: PanelEffect) {
        switch effect {
        case let .reloadCards(reason):
            reloadCards(reason: reason)
        case .dismissPanel, .openPreview, .closePreview:
            updatePresentation(effect)
        case let .scrollToCard(id):
            scrollNonce &+= 1
            scrollTarget = ScrollTarget(cardID: id, nonce: scrollNonce)
        case let .paste(id, plainText):
            pasteCard(id: id, plainText: plainText)
        case let .switchDeck(deck):
            switchDeck(deck)
        case let .unpinItem(boardID, id):
            setPinned(false, boardID: boardID, cardID: id)
        case let .deletePermanently(id):
            enqueue(.deletePermanently(id: id))
        case let .deleteItem(id):
            removeReference(id: id, boardID: nil)
        }
    }

    private func updatePresentation(_ effect: PanelEffect) {
        if case .dismissPanel = effect {
            closePanel()
            onDismissPanel()
        } else if case let .openPreview(id) = effect {
            arrivals.clear()
            preview = PreviewSession(targetID: id, cards: cards)
            // A pending read was scoped to the previous session's target.
            if pendingUpdates.historyChanged { reloadCards() }
            presentPreviewIfReady()
        } else {
            endPreview()
            onClosePreview()
        }
    }

    // A new Space request can arrive before the previous refresh validates its target.
    private func presentPreviewIfReady() {
        guard let preview, preview.pendingPresentation, !clearingHistory, !pendingUpdates.historyChanged,
              case .previewing = focusState,
              let target = preview.cards.first(where: { $0.id == preview.targetID }) else { return }
        self.preview?.pendingPresentation = false
        onRequestPreview(target)
    }

    private func invalidatePreview() {
        if case .previewing = focusState { dispatch(.closePreview) }
        else { endPreview() }
    }

    private func endPreview() {
        let latest = preview?.latestCaptureID
        preview = nil
        dispatch(.reconcileCards(resetToFirst: false, capturedID: latest))
    }

    private var decks: [DeckSelection] { [.history] + pinboards.map { .pinboard(id: $0.id) } }

    func stepDeck(_ delta: Int, wraps: Bool) {
        let choices = decks
        guard focusState.acceptsDeckSwitch, let index = choices.firstIndex(of: activeDeck) else { return }
        let next = wraps ? (index + delta + choices.count) % choices.count : index + delta
        guard choices.indices.contains(next), next != index else { return }
        dispatch(.selectDeck(choices[next]))
    }

    private func switchDeck(_ deck: DeckSelection) {
        activeDeck = deck
        reloadCards(reason: .resetToFirst)
    }

    private func refreshPinboards() {
        pinboardRefresh?.cancel()
        guard writeTask == nil else { return }
        pinboardRefresh = Task { [weak self, dataSource] in
            do {
                let fresh = try await dataSource.listPinboards()
                guard !Task.isCancelled, let self, self.focusState.isVisible else { return }
                let previous = self.pinboards
                self.committed.pinboards = fresh
                self.reconcilePinboards(previous: previous)
            } catch {
                guard !Task.isCancelled, let self, self.focusState.isVisible else { return }
                guard !(error is CancellationError) else { return }
                Logger.paste.error("Pinboard query failed: \(String(reflecting: error), privacy: .private)")
                self.presentHUD(.init(message: "无法读取分组，请稍后重试"))
            }
        }
    }

    private func reconcilePinboards(previous: [Pinboard]) {
        let fresh = pinboards
        dragCoordinator.prunePinboardFrames(keeping: Set(fresh.map(\.id)))
        // A delayed deletion may change the destination of Escape. Only an
        // explicit deck switch should discard a search started in the meantime.
        let fallback = replacementDeck(afterRemovingFrom: previous)
        if let fallback {
            if focusState.searchState == nil {
                replaceScope(.selectDeck(fallback))
                return
            }
            activeDeck = fallback
        }
        if let token = focusState.searchState?.boardToken, !fresh.contains(where: { $0.id == token.boardID }) {
            replaceScope(.removeToken(token))
        } else if fallback != nil {
            reloadCards(reason: .preserveSelection)
        }
    }

    private func replacementDeck(afterRemovingFrom previous: [Pinboard]) -> DeckSelection? {
        guard case let .pinboard(id) = activeDeck, !pinboards.contains(where: { $0.id == id }) else { return nil }
        let oldIndex = previous.firstIndex { $0.id == id } ?? 0
        deckTransitionDirection = oldIndex < pinboards.count ? 1 : -1
        guard !pinboards.isEmpty else { return .history }
        return .pinboard(id: pinboards[min(oldIndex, pinboards.count - 1)].id)
    }

    private func replaceScope(_ input: PanelInput) {
        if preview != nil { invalidatePreview() }
        if case .modal(.editContent, _) = focusState {
            // Change the editor's return destination without closing its window.
            dispatch(.closeModal)
            dispatch(input)
            dispatch(.openModal(.editContent))
        } else {
            if case .modal = focusState { dispatch(.closeModal) }
            dispatch(input)
        }
    }

    // Take the barrier synchronously with the user's confirmation. Captures stay
    // independent, while no new panel edit may slip between the drain and clear.
    func beginHistoryClear() -> Task<Bool, Never>? {
        clearingHistory = true
        return writeTask
    }

    func endHistoryClear() {
        clearingHistory = false
        engineDidChangeHistory()
    }

    private func enqueue(_ edit: PanelEdit, dropID: UUID? = nil) {
        guard !clearingHistory else {
            if dropID != nil { dragCoordinator.cancelDropPulse() }
            presentHUD(.init(message: "正在清空历史记录，请稍后再试"))
            return
        }
        cancelPageReads()
        pinboardRefresh?.cancel()
        writes.append(PendingWrite(edit: edit, panelSession: panelSession, interaction: interactionGeneration,
                                   filterVersion: currentFilterVersion, dropID: dropID))
        if writeTask == nil {
            // A single FIFO drain survives panel dismissal. UI feedback does not.
            writeTask = Task { await drainWrites() }
        }
        // Animate the immediate removal once, independent of the write receipt,
        // passive history refreshes and changes to the search results.
        let previousCount = cards.count
        projectWrites()
        if cards.count < previousCount { cardRemovalRevision &+= 1 }
    }

    private func projectWrites() {
        let selected = focusState.selectedCardID
        let previous = multipleSelection == nil ? [] : cards
        if writes.isEmpty {
            projected = nil
        } else {
            var result = committed
            for write in writes { result.apply(write.edit) }
            projected = result
        }
        if isCurrentPageReady {
            // Local edits can remove the selection deliberately. Passive
            // refreshes must never retarget Return to a different search hit.
            let removed = selected.map { id in !cards.contains { $0.id == id } } ?? false
            if removed, let selection = multipleSelection,
               !cards.contains(where: { selection.members.contains($0.id) }),
               let neighbor = PanelFocusMachine.nextSelectionAfterDeleting(
                   id: selection.focus, in: previous, excluding: selection.members
               ), cards.contains(where: { $0.id == neighbor }) {
                multipleSelection = nil
                PanelFocusMachine.setSelection(state: &focusState, id: neighbor)
                scrollToSelection(neighbor)
            } else {
                dispatch(.reconcileCards(resetToFirst: removed))
            }
        }
    }

    private func drainWrites() async -> Bool {
        var pinsSaved = true
        while let write = writes.first {
            let result: Result<PanelEdit.Receipt, Error>
            do { result = .success(try await write.edit.save(using: dataSource)) }
            catch {
                if write.edit.addsReference { pinsSaved = false }
                Logger.paste.error("Panel edit failed: \(error.localizedDescription)")
                result = .failure(error)
            }
            let previous = pinboards
            writes.removeFirst()
            if case let .success(receipt) = result {
                committed.apply(write.edit, receipt: receipt)
            }
            projectWrites()
            guard focusState.isVisible else { continue }
            if previous.map(\.id) != pinboards.map(\.id) { reconcilePinboards(previous: previous) }
            guard write.panelSession == panelSession else { continue }
            // A preview invalidates navigation side effects, but an edit that
            // failed during that preview still needs an explanation.
            if case .success = result, write.interaction != interactionGeneration { continue }
            handleReceipt(result, for: write)
        }
        writeTask = nil
        if !clearingHistory { engineDidChangeHistory() }
        return pinsSaved
    }

    private func handleReceipt(_ result: Result<PanelEdit.Receipt, Error>, for write: PendingWrite) {
        let currentDrop = write.dropID != nil && write.dropID == latestDrop
        switch result {
        case let .success(.board(board)) where write.filterVersion == currentFilterVersion:
            if case let .create(_, _, ids) = write.edit {
                dispatch(.selectDeck(.pinboard(id: board.id)))
                if !ids.isEmpty { dragCoordinator.triggerDropPulse(pinboardID: board.id) }
            }
        case let .success(.needsConfirmation(board)) where write.filterVersion == currentFilterVersion:
            dispatch(.openModal(.confirmDeletePinboard(board)))
        case .success(.pinned(added: false)) where currentDrop:
            dragCoordinator.cancelDropPulse()
            presentHUD(.alreadyInPinboard)
        case let .failure(error):
            if currentDrop { dragCoordinator.cancelDropPulse() }
            guard !(error is CancellationError) else { return }
            presentHUD(write.edit.failureNotice(for: error))
        default: break
        }
    }

    func submitPinboardDraft() {
        guard case let .modal(.createPinboard(cardID, draft), _) = focusState else { return }
        guard !draft.exceedsLimit else {
            presentHUD(.init(message: "分组名称最多 24 字"))
            return
        }
        dispatch(.closeModal)
        if draft.pinCardIDs.isEmpty {
            createPinboard(name: draft.resolvedName, color: draft.color, pinCardID: cardID)
        } else if selectedCards(matching: draft.pinCardIDs) != nil {
            enqueue(.create(name: draft.resolvedName, color: draft.color, pinCardIDs: draft.pinCardIDs))
        }
    }

    func createPinboard(name: String, color: PinboardColor, pinCardID: String?) {
        enqueue(.create(name: name, color: color, pinCardIDs: pinCardID.map { [$0] } ?? []))
    }

    func updatePinboard(_ board: Pinboard, name: String?, color: PinboardColor?) {
        enqueue(.update(id: board.id, name: name, color: color))
    }

    func requestDeletePinboard(id: String) {
        enqueue(.deleteBoard(id: id, confirmed: false))
    }

    func deletePinboard(_ board: Pinboard) {
        enqueue(.deleteBoard(id: board.id, confirmed: true))
    }

    func reorderPinboards(ids: [String]) {
        guard ids.count == pinboards.count, Set(ids) == Set(pinboards.map(\.id)) else { return }
        enqueue(.orderBoards(ids))
    }

    public func pinCardFromDrag(cardID: String, to boardID: String) {
        if let selection = multipleSelection, selection.members.contains(cardID) {
            updateMemberships(ids: selection.ids, add: [boardID], remove: [])
        } else {
            setPinned(true, boardID: boardID, cardID: cardID)
        }
    }

    func submitBatch(ids: [String], action: CardBatchAction) {
        guard let selected = selectedCards(matching: ids), ids.count > 1 else { return }
        var dropID: UUID?
        if case let .setPinboards(add, _, _) = action, !add.isEmpty {
            dropID = UUID()
            latestDrop = dropID
            if let boardID = add.first(where: { id in selected.contains { !$0.pinboardIds.contains(id) } }) {
                dragCoordinator.triggerDropPulse(pinboardID: boardID)
            }
        }
        enqueue(.batch(ids: ids, action: action), dropID: dropID)
        let remaining = Set(cards.map(\.id))
        for id in ids where !remaining.contains(id) {
            pendingUpdates.remove(id: id)
            arrivals.remove(id: id)
        }
    }

    func setPinned(_ pinned: Bool, boardID: String, cardID: String) {
        guard canAct(on: cardID), pinboards.contains(where: { $0.id == boardID }) else { return }
        guard pinned else {
            removeReference(id: cardID, boardID: boardID)
            return
        }
        let dropID = UUID()
        latestDrop = dropID
        if cards.first(where: { $0.id == cardID })?.pinboardIds.contains(boardID) != true {
            dragCoordinator.triggerDropPulse(pinboardID: boardID)
        }
        enqueue(.pin(boardID: boardID, cardID: cardID), dropID: dropID)
    }

    public func moveCardInActivePinboard(cardID: String, to index: Int) {
        guard canReorderActivePinboard,
              case let .pinboard(boardID) = activeDeck,
              let from = cards.firstIndex(where: { $0.id == cardID }) else { return }
        if let selection = multipleSelection, selection.members.contains(cardID) {
            let target = min(max(0, index), cards.count - selection.ids.count)
            submitBatch(ids: selection.ids, action: .move(pinboardId: boardID, toIndex: UInt32(target)))
            return
        }
        let target = min(max(0, index), cards.count - 1)
        guard target != from else { return }
        enqueue(.move(boardID: boardID, cardID: cardID, toIndex: UInt32(target)))
    }

    private func removeReference(id: String, boardID: String?) {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        let retained = (boardID != nil && card.inHistory) || card.pinboardIds.contains { $0 != boardID }
        enqueue(.removeReference(id: id, boardID: boardID, requireRetained: retained))
        if !cards.contains(where: { $0.id == id }) {
            pendingUpdates.remove(id: id)
            arrivals.remove(id: id)
        }
    }

    func beginCardRename(id: String) {
        guard focusState.acceptsDeckSwitch, multipleSelection == nil, isCurrentPageReady,
              let card = deckCards.first(where: { $0.id == id }) else { return }
        dispatch(.openModal(.renameCard(cardID: id, currentTitle: card.customTitle)))
        if let viewport = dragCoordinator.cardStripViewport, let frame = dragCoordinator.cardFrames[id],
           frame.minX < viewport.minX || frame.maxX > viewport.maxX {
            scrollToSelection(id)
        }
    }

    func submitCardTitleDraft() {
        guard let draft = focusState.cardTitleDraft else { return }
        guard !draft.exceedsLimit else {
            presentHUD(.init(message: "卡片标题最多 120 字"))
            return
        }
        dispatch(.closeModal)
        let title = draft.trimmed.isEmpty ? nil : draft.trimmed
        guard let card = deckCards.first(where: { $0.id == draft.id }),
              card.customTitle != title else { return }
        renameCard(id: draft.id, title: title)
    }

    func renameCard(id: String, title: String?) {
        guard canAct(on: id) else { return }
        enqueue(.rename(id: id, title: title))
    }

    private func refreshMetadata() {
        metadataTask?.cancel()
        metadataTask = Task { [weak self] in
            guard let self else { return }
            do {
                async let paused = self.dataSource.isCapturePaused()
                async let settings = self.dataSource.getSettings()
                let (isPausedNow, currentSettings) = try await (paused, settings)
                guard !Task.isCancelled else { return }
                self.isPaused = isPausedNow
                self.applySettings(currentSettings)
            } catch {
                guard !Task.isCancelled else { return }
                Logger.paste.error("Refresh panel metadata failed: \(error.localizedDescription)")
            }
        }
    }

    private func handlePasteOutcome(_ outcome: PasteOutcome) {
        switch outcome {
        case .pasted, .copied:
            break
        case .pastedStaticPreview:
            presentHUD(.init(message: "无法读取 GIF 原图，已粘贴为静态 PNG"))
        case .copiedStaticPreview:
            presentHUD(.init(message: "无法读取 GIF 原图，已复制为静态 PNG"))
        case .copiedTargetChanged:
            presentHUD(.init(message: "已复制，按 ⌘V 粘贴"))
        case .copiedNeedsAccessibilityPermission:
            presentHUD(.accessibilityFallback)
        case .missingFiles:
            presentHUD(.missingFiles)
        case .noPlainText:
            presentHUD(.noPlainText)
        }
    }

    func presentHUD(_ notice: HUDNotice) {
        lastHUDNotice = notice
        onShowHUD(notice)
    }
}
