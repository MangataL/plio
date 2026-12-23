import AppKit
import PasteCoreBridge
import SwiftUI

struct GlassDeckView: View {
    let viewModel: PanelViewModel
    let fieldBridge: SearchFieldBridge

    init(viewModel: PanelViewModel, fieldBridge: SearchFieldBridge = SearchFieldBridge()) {
        self.viewModel = viewModel
        self.fieldBridge = fieldBridge
    }

    @State private var trailingWidth: CGFloat = 28
    @State private var showsFilterPicker = false
    @State private var tokenWidth: CGFloat = 0
    @State private var isMagnifierHovered = false
    @State private var isMoreHovered = false
    @State private var confirmClear = false
    @State private var moreMenuAnchor = TrailingMenuAnchor()
    @State private var modalOverlaySize = CGSize(width: 290, height: 150)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var isDeckRevealed: Bool {
        reduceMotion || viewModel.isDeckRevealed
    }

    var body: some View {
        VStack(spacing: 6) {
            topBar
                .padding(.horizontal, 16)
                .offset(y: isDeckRevealed ? 0 : 10)
                .opacity(isDeckRevealed ? 1 : 0)
                .animation(deckRevealAnimation, value: viewModel.isDeckRevealed)
            cardArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(deckSwitchAnimation, value: viewModel.displayedPage?.deck)
        }
        .padding(.top, 10)
        .padding(.bottom, 10)
        .overlay {
            RoundedRectangle(cornerRadius: PanelLayoutGeometry.panelCornerRadius, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.55),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            if !showsFilterPicker, case let .searching(search) = viewModel.focusState {
                let suggestions = viewModel.currentSuggestions
                if !suggestions.isEmpty { suggestionPopover(for: search, suggestions: suggestions) }
            }
        }
        .coordinateSpace(name: "deck")
        .overlayPreferenceValue(ModalAnchors.self) { anchors in
            modalOverlay(anchors)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: viewModel.focusState.searchState != nil)
        .alert("清空全部剪贴板历史？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空全部历史", role: .destructive) { viewModel.onClearHistory() }
        } message: {
            Text(SettingsViewModel.clearHistoryAlertMessage(for: nil))
        }
    }

    private var deckSwitchAnimation: Animation? {
        guard !reduceMotion, viewModel.deckTransitionDirection != 0 else { return nil }
        return .spring(duration: 0.26, bounce: 0.08)
    }

    private var cardArea: some View {
        ZStack {
            if !viewModel.isCurrentPageReady, viewModel.lastQueryError != nil {
                VStack(spacing: 10) {
                    Text("无法加载卡片").foregroundStyle(.secondary)
                    Button("重试") { viewModel.reloadCards(reason: .resetToFirst) }
                }
            } else if let page = viewModel.displayedPage {
                deckContent(page)
                    .id(page.deck)
                    // Keep the scroll view live during incremental searches.
                    // Each card validates its own page before acting.
                    .allowsHitTesting(page.deck == viewModel.activeDeck)
                    .accessibilityHidden(!viewModel.isCurrentPageReady)
                    .transition(deckContentTransition)
            }
        }
    }

    @ViewBuilder
    private func modalOverlay(_ anchors: [ModalAnchor: Anchor<CGRect>]) -> some View {
        if viewModel.focusState.cardTitleDraft != nil {
            // The card owns its field. The panel handles outside clicks before AppKit moves focus.
            EmptyView()
        } else if viewModel.focusState.pinboardDraft != nil {
            GeometryReader { geometry in
                // 仅拦截编辑框以外的点击，框内仍由原生文本编辑器处理选择和光标。
                let editor = anchors[.create].map { geometry[$0].insetBy(dx: -3, dy: -3) } ?? .zero
                let outside = Path { path in
                    path.addRect(CGRect(origin: .zero, size: geometry.size))
                    path.addRect(editor)
                }
                Color.clear.contentShape(outside, eoFill: true)
                    .onTapGesture { viewModel.submitPinboardDraft() }
            }
        } else if case .modal(.editContent, _) = viewModel.focusState {
            // The independent panel owns input until Save or Cancel.
            Color.clear.contentShape(Rectangle())
        } else if case let .modal(modal, _) = viewModel.focusState {
            GeometryReader { geometry in
                let anchor = anchors[modal.anchor].map { geometry[$0] }
                let origin = ModalOverlayPlacement.origin(
                    for: modal,
                    anchor: anchor,
                    panelSize: geometry.size,
                    overlaySize: modalOverlaySize
                )
                Color.clear.contentShape(Rectangle()).onTapGesture { point in
                    guard !CGRect(origin: origin, size: modalOverlaySize).contains(point) else { return }
                    viewModel.dispatch(.closeModal)
                }
                Group {
                    if case let .batch(batch) = modal {
                        BatchPanelView(model: viewModel, batch: batch)
                            .id(batch)
                    } else {
                        PanelModalOverlayView(model: viewModel, modal: modal)
                    }
                }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { modalOverlaySize = $0 }
                    .offset(x: origin.x, y: origin.y)
            }
        }
    }

    private func suggestionPopover(for search: SearchState, suggestions: [SearchSuggestion]) -> some View {
        GeometryReader { geometry in
            let boardsOnly = suggestions.allSatisfy { $0.token.boardID != nil }
            let characters = suggestions.map { $0.title.count }.max() ?? 0
            let preferred = boardsOnly ? max(120, CGFloat(characters) * 13 + 64) : 268
            let width = min(preferred, 268, max(0, geometry.size.width - 28))
            let left = min(max(14, fieldBridge.capsuleFrame.minX), geometry.size.width - width - 14)
            SuggestionPopoverView(
                maximumHeight: min(206, max(0, geometry.size.height - 54)),
                suggestions: suggestions,
                highlightedID: search.highlightedSuggestionID,
                model: viewModel,
                onSelect: { dispatchSearchCommand(.addToken($0.token)) }
            )
            .frame(width: width)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { fieldBridge.suggestionsFrame = $0 }
            .onDisappear { fieldBridge.suggestionsFrame = .zero }
            .offset(x: left, y: 44)
            .transaction { $0.animation = nil }
        }
    }

    private var deckRevealAnimation: Animation? {
        guard !reduceMotion, viewModel.isDeckRevealed else { return nil }
        return .spring(duration: 0.26, bounce: 0)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            // Mirror the actual actions width so the cluster stays on the panel
            // centerline even when pause or retry appears.
            Color.clear.frame(width: trailingWidth, height: 1)
            searchControl.frame(maxWidth: .infinity)
            trailingActions
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trailingWidth = $0 }
        }
        .frame(height: 32)
    }

    private var compactActions: Bool { viewModel.focusState.searchState != nil }

    private var trailingActions: some View {
        HStack(spacing: compactActions ? 3 : 8) {
            if viewModel.isCurrentPageReady, viewModel.lastQueryError != nil {
                Button("刷新失败，重试", systemImage: "arrow.clockwise") { viewModel.reloadCards() }
                    .labelStyle(.iconOnly)
                    .help("刷新失败，重试")
                    .controlSize(.small)
                    .fixedSize()
            }
            if viewModel.isPaused { pausedBanner }
            moreMenuButton
        }
    }

    @ViewBuilder
    private var searchControl: some View {
        let search = viewModel.focusState.pinboardDraft == nil ? viewModel.focusState.searchState : nil
        let isExpanded = search != nil
        let isSearching = if case .searching = viewModel.focusState { true } else { false }
        let hasHighlighted = search?.highlightedSuggestionID.map { id in
            viewModel.currentSuggestions.contains { $0.id == id }
        } ?? false

        ZStack {
            if !isExpanded {
                HStack(spacing: 18) {
                    magnifierButton
                    PinboardTabBarView(model: viewModel)
                }
                .transition(reduceMotion ? .identity : .scale(scale: 0.92).combined(with: .opacity))
            }
            persistentSearchFieldRow(
                search: search,
                isExpanded: isExpanded,
                isSearching: isSearching,
                hasHighlightedSuggestion: hasHighlighted
            )
        }
    }

    private var magnifierButton: some View {
        Button(action: activateSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.primary.opacity(isMagnifierHovered ? 1 : 0.90))
                .frame(width: 28, height: 28)
                .background(
                    Color.primary.opacity(isMagnifierHovered ? 0.09 : 0),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isMagnifierHovered && !reduceMotion ? 1.06 : 1.0)
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isMagnifierHovered)
        .onHover { isMagnifierHovered = $0 }
        .disabled(!canActivateSearch)
        .help("搜索全部记录（⌘F 或直接打字）")
        .accessibilityLabel("搜索全部记录，当前为\(viewModel.activeDeckScopeTitle)")
    }

    private var moreMenuButton: some View {
        Button {
            // A fresh snapshot per click, so a late action never applies to a different selection.
            let menu = NSHostingMenu(rootView: moreMenuItems)
            // Leave the SwiftUI button action before AppKit starts menu tracking.
            Task { @MainActor [moreMenuAnchor] in moreMenuAnchor.popUp(menu) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary.opacity(isMoreHovered ? 0.95 : 0.65))
                .frame(width: 28, height: 28)
                .background(
                    Color.primary.opacity(isMoreHovered ? 0.09 : 0),
                    in: Circle()
                )
                .background(TrailingMenuAnchorView(anchor: moreMenuAnchor))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isMoreHovered = $0 }
        .help("更多操作")
        .accessibilityLabel("更多操作")
    }

    @ViewBuilder
    private var moreMenuItems: some View {
        ForEach(viewModel.batchActionGroups, id: \.first?.title) { actions in
            ForEach(actions, id: \.title) { action in
                Button(action.title, role: action.destructive ? .destructive : nil, action: action.perform)
                    .keyboardShortcut(action.shortcut)
            }
            Divider()
        }
        if viewModel.isPaused {
            Button("恢复记录") { viewModel.resumeCapture() }
        } else {
            Button("暂停记录") { viewModel.onPauseCapture() }
        }
        Button("设置…") { viewModel.onOpenSettings() }
        Divider()
        Button("清空历史记录", role: .destructive) { confirmClear = true }
        Divider()
        Button("退出 Plio") { NSApp.terminate(nil) }
    }

    var canActivateSearch: Bool {
        if case .browsing = viewModel.focusState { return true }
        return false
    }

    func activateSearch() {
        viewModel.dispatch(.activateSearch(initialText: nil))
        if case .searching = viewModel.focusState, let window = fieldBridge.field.window {
            fieldBridge.focus(in: window)
        }
    }

    private func persistentSearchFieldRow(
        search: SearchState?,
        isExpanded: Bool,
        isSearching: Bool,
        hasHighlightedSuggestion: Bool
    ) -> some View {
        HStack(spacing: isExpanded ? 16 : 0) {
            searchCapsule(search, hasHighlightedSuggestion: hasHighlightedSuggestion)
                .padding(.horizontal, isExpanded ? 10 : 0)
                .frame(idealWidth: isExpanded ? 260 : 1, maxWidth: isExpanded ? 636 : 1)
                .frame(height: isExpanded ? 32 : 1)
                .background { if isExpanded { searchFieldBackground } }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { fieldBridge.capsuleFrame = $0 }

            if isExpanded {
                SearchShortcuts(model: viewModel, onReturn: returnToHistory)
                    .layoutPriority(1)
            }
        }
        .opacity(isExpanded ? 1 : 0)
        .allowsHitTesting(isSearching)
        .accessibilityHidden(!isExpanded)
        .onChange(of: isSearching) { showsFilterPicker = false }
    }

    @ViewBuilder
    private func searchCapsule(_ search: SearchState?, hasHighlightedSuggestion: Bool) -> some View {
        let isExpanded = search != nil
        HStack(spacing: isExpanded ? 6 : 0) {
            if let search { searchLeadingChrome(tokens: search.tokens) }
            searchFieldView(
                isExpanded: isExpanded,
                hasHighlightedSuggestion: hasHighlightedSuggestion
            )
            if let search {
                if search.hasActiveFilters { clearSearchButton }
                filterButton
            }
        }
    }

    private func returnToHistory() {
        viewModel.dispatch(.selectDeck(.history))
        if let window = fieldBridge.field.window { fieldBridge.resignFocus(in: window) }
    }

    private var filterButton: some View {
        Button {
            showsFilterPicker.toggle()
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 13))
                .foregroundStyle(showsFilterPicker ? Color.accentColor : .secondary)
                .frame(width: 20, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("搜索筛选")
        .help("搜索筛选")
        .background(FilterPanelAnchor(model: viewModel, isPresented: $showsFilterPicker))
    }

    private var searchFieldBackground: some View {
        Capsule(style: .circular)
            .fill(Color.primary.opacity(0.10))
            .overlay {
                if viewModel.focusState.isSearchFieldFocused {
                    Capsule(style: .circular).stroke(Color.accentColor.opacity(0.48), lineWidth: 3).padding(-1.5)
                }
            }
            .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
    }

    // A key can follow Return or Tab before SwiftUI applies the token row.
    private func dispatchSearchCommand(_ input: PanelInput) {
        viewModel.dispatch(input)
        if case let .searching(search) = viewModel.focusState {
            fieldBridge.synchronizeText(search.query)
        }
    }

    func searchFieldView(
        isExpanded: Bool,
        hasHighlightedSuggestion: Bool
    ) -> some View {
        let minW: CGFloat = isExpanded ? 120 : 1
        let maxW: CGFloat = isExpanded ? .infinity : 1
        let fieldH: CGFloat = isExpanded ? 20 : 1
        return SearchTokenField(
            bridge: fieldBridge,
            currentText: { viewModel.focusState.searchState?.query ?? "" },
            isFocused: viewModel.focusState.isSearchFieldFocused,
            hasHighlightedSuggestion: hasHighlightedSuggestion,
            onTextChange: {
                if showsFilterPicker { showsFilterPicker = false }
                viewModel.dispatch(.updateSearchQuery($0))
            },
            onMoveSuggestion: { viewModel.dispatch(.moveSuggestion(delta: $0)) },
            onMoveSelection: { viewModel.dispatch(.moveSelection(delta: $0)) },
            onCommitSuggestion: { dispatchSearchCommand(.commitHighlightedSuggestion(hasMarkedText: $0)) },
            onConfirmPrimary: { modifiers, marked in
                dispatchSearchCommand(.confirmPrimary(plainText: viewModel.isPlainTextShortcut(modifiers), hasMarkedText: marked))
            },
            onBackspaceWhenEmpty: { viewModel.dispatch(.backspaceInSearch(hasMarkedText: $0)) },
            onEscape: handleSearchEscape
        )
        .frame(minWidth: minW, maxWidth: maxW, minHeight: fieldH, maxHeight: fieldH)
    }

    private func handleSearchEscape(_ hasMarkedText: Bool) {
        if showsFilterPicker && !hasMarkedText {
            showsFilterPicker = false
            return
        }
        viewModel.dispatch(.escape(hasMarkedText: hasMarkedText))
        if !hasMarkedText, case .browsing = viewModel.focusState, let window = fieldBridge.field.window {
            fieldBridge.resignFocus(in: window)
        }
    }

    private var clearSearchButton: some View {
        Button {
            dispatchSearchCommand(.clearSearch)
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("清空筛选")
    }

    @ViewBuilder
    private func searchLeadingChrome(tokens: [SearchToken]) -> some View {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 13))
            .foregroundStyle(.secondary)

        if !tokens.isEmpty {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(tokens) { token in
                            SearchTokenPill(token: token, model: viewModel).id(token.id)
                        }
                    }
                }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.width } action: { _, width in
                    tokenWidth = width
                }
                .onChange(of: tokens.last?.id, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .trailing) }
                }
            }
            .frame(maxWidth: tokenWidth > 0 ? min(tokenWidth, 300) : 300)
            .frame(height: 22)
            .layoutPriority(1)
        }
    }

    private var pausedBanner: some View {
        Button {
            viewModel.resumeCapture()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 11.5))
                if !compactActions {
                    Text("已暂停记录 · 点击恢复")
                        .font(.system(size: 11.5, weight: .semibold))
                }
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, compactActions ? 4 : 10)
            .padding(.vertical, 5)
            .background { PanelGlassBackground(shape: Capsule()) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("已暂停记录 · 点击恢复")
        .help("已暂停记录 · 点击恢复")
    }

    private var deckContentTransition: AnyTransition {
        let direction = viewModel.deckTransitionDirection
        guard !reduceMotion, direction != 0 else { return .opacity }
        let sign = CGFloat(direction)
        return .asymmetric(
            insertion: .offset(x: 36 * sign).combined(with: .opacity),
            removal: .offset(x: -24 * sign).combined(with: .opacity)
        )
    }

    private func cardStrip(_ page: DeckPage) -> some View {
        GeometryReader { geometry in
            let side = max(DeckCardLayout.sides.lowerBound, geometry.size.height - 18)
            DeckCardStrip(viewModel: viewModel, page: page, layout: DeckCardLayout(side: side))
        }
    }

    @ViewBuilder
    private func deckContent(_ page: DeckPage) -> some View {
        let empty = viewModel.deckCards.isEmpty ? page.emptyState : .none
        ZStack {
            cardStrip(page)
                .allowsHitTesting(empty == .none)
                .accessibilityHidden(empty != .none)
            emptyContent(page, state: empty)
                .transition(.opacity)
                .zIndex(1)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: viewModel.arrivals.revision)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: viewModel.cardRemovalRevision)
    }

    @ViewBuilder
    private func emptyContent(_ page: DeckPage, state: PanelEmptyState) -> some View {
        switch state {
        case .noHistory:
            if case let .pinboard(id) = page.scope,
               let board = viewModel.pinboards.first(where: { $0.id == id }) {
                VStack(spacing: 10) {
                    PinboardDot(color: board.color)
                    Text("拖入卡片或右键固定到「\(board.name)」")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { emptyHistoryView }
        case .noSearchResults:
            noSearchResultsView
        case .none:
            EmptyView()
        }
    }

    private var emptyHistoryView: some View {
        VStack(spacing: 10) {
            Image(systemName: "clipboard")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text("复制任何内容，这里就会自动记录")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
            HStack(spacing: 6) {
                Text("呼出快捷键")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Text(viewModel.shortcutDisplay)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: isDeckRevealed ? 0 : 14)
        .opacity(isDeckRevealed ? 1 : 0)
        .animation(
            reduceMotion ? nil : (viewModel.isDeckRevealed ? .spring(duration: 0.28, bounce: 0.0) : nil),
            value: viewModel.isDeckRevealed
        )
    }

    private var noSearchResultsView: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            let board = viewModel.focusState.searchState?.boardToken?.board(in: viewModel)
            Text(board.map { "在「\($0.name)」中未找到匹配记录" } ?? "没有找到匹配记录")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
            Button("清空筛选") {
                dispatchSearchCommand(.clearSearch)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SearchTokenPill: View {
    let token: SearchToken
    let model: PanelViewModel

    var body: some View {
        HStack(spacing: 4) {
            SearchFilterIcon(token: token, model: model).frame(width: 13, height: 13)
            Text(token.board(in: model)?.name ?? token.displayTitle)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .frame(maxWidth: 138)
                .fixedSize(horizontal: true, vertical: false)
            Button { model.dispatch(.removeToken(token)) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .opacity(0.75)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.leading, 7)
        .padding(.trailing, 4)
        .frame(height: 22)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
    }
}

private struct SuggestionPopoverView: View {
    let maximumHeight: CGFloat
    let suggestions: [SearchSuggestion]
    let highlightedID: String?
    let model: PanelViewModel
    let onSelect: (SearchSuggestion) -> Void

    var body: some View {
        let rowHeight: CGFloat = 32
        let rowSpacing: CGFloat = 2
        let verticalPadding: CGFloat = 6
        let contentHeight = CGFloat(suggestions.count) * rowHeight
            + CGFloat(max(0, suggestions.count - 1)) * rowSpacing
            + verticalPadding * 2

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: rowSpacing) {
                    ForEach(suggestions) { item in
                        SuggestionRowView(
                            suggestion: item,
                            isHighlighted: highlightedID == item.id,
                            model: model,
                            onSelect: { onSelect(item) }
                        )
                        .id(item.id)
                    }
                }
                .padding(verticalPadding)
            }
            .scrollIndicators(.hidden)
            .onChange(of: highlightedID, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: suggestions.map(\.id)) {
                if let highlightedID { proxy.scrollTo(highlightedID) }
            }
        }
        .frame(height: min(maximumHeight, contentHeight))
        .background { PanelGlassBackground(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)) }
        .transaction { $0.animation = nil }
    }
}

private struct SuggestionRowView: View {
    let suggestion: SearchSuggestion
    let isHighlighted: Bool
    let model: PanelViewModel
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                SearchFilterIcon(token: suggestion.token, model: model)
                    .frame(width: 16, height: 16)
                    .foregroundStyle(isHighlighted ? Color.white : .primary)
                highlightedTitle
                if !suggestion.subtitle.isEmpty {
                    Spacer(minLength: 6)
                    Text(suggestion.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(isHighlighted ? .white.opacity(0.84) : .secondary)
                }
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
            .selectableRowBackground(rowBackground)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var rowBackground: Color {
        if isHighlighted { return Color.accentColor }
        if isHovered { return Color.primary.opacity(0.08) }
        return .clear
    }

    private var highlightedTitle: some View {
        let chars = Array(suggestion.title)
        let start = min(max(0, suggestion.matchedOffset), chars.count)
        let end = min(start + max(0, suggestion.matchedLength), chars.count)
        let before = String(chars[0..<start])
        let matched = String(chars[start..<end])
        let after = String(chars[end..<chars.count])

        var result = AttributedString()
        let baseColor: Color = isHighlighted ? .white : (matched.isEmpty ? .primary : .secondary)
        let matchColor: Color = isHighlighted ? .white : .primary

        if !before.isEmpty {
            var part = AttributedString(before)
            part.font = .system(size: 13, weight: .regular)
            part.foregroundColor = baseColor
            result.append(part)
        }
        if !matched.isEmpty {
            var part = AttributedString(matched)
            part.font = .system(size: 13, weight: .semibold)
            part.foregroundColor = matchColor
            result.append(part)
        }
        if !after.isEmpty {
            var part = AttributedString(after)
            part.font = .system(size: 13, weight: .regular)
            part.foregroundColor = baseColor
            result.append(part)
        }
        return Text(result).lineLimit(1)
    }
}
