import PasteCoreBridge
import SwiftUI

@MainActor
struct BatchAction {
    let title: String
    let destructive: Bool
    let shortcut: KeyboardShortcut?
    let perform: () -> Void
}

extension PanelViewModel {
    /// Both native card menus and the top-bar menu use a snapshot. A late
    /// action must never apply to a different set of cards.
    var batchActionGroups: [[BatchAction]] {
        guard let selection = multipleSelection, let page = displayedPage,
              let cards = selectedCards(matching: selection.ids) else { return [] }
        let ids = selection.ids
        let isCurrent = cardInteractionCheck(id: selection.focus, version: page.version)
        func action(_ title: String, destructive: Bool = false, shortcut: KeyboardShortcut? = nil,
                    _ body: @escaping (PanelViewModel) -> Void) -> BatchAction {
            BatchAction(title: title, destructive: destructive, shortcut: shortcut) { [weak self] in
                guard let self, isCurrent(), selectedCards(matching: ids) != nil else { return }
                body(self)
            }
        }

        let textual = cards.allSatisfy { $0.kind != .image && $0.kind != .files }
        var clipboard = [
            action(textual ? "合并粘贴" : "批量粘贴") { $0.pasteSelection() },
            action("复制") { $0.pasteSelection(copyOnly: true) },
            action("加入 Plio Stack", shortcut: stackShortcut()?.menuShortcut) { $0.addToStack() }
        ]
        if textual {
            clipboard.append(action("合并预览…") { $0.dispatch(.openModal(.batch(.preview(ids: ids)))) })
        }
        var organize = [BatchAction]()
        if !pinboards.isEmpty {
            organize.append(action("批量分组…") { $0.dispatch(.openModal(.batch(.organize(ids: ids)))) })
        }
        organize.append(action("新建分组并固定…") { $0.openBatchPinboardDraft() })

        let remove = removalOptions.map { option in
            action(option.title, destructive: true) { $0.removeSelectedCards(permanently: option.permanent) }
        }
        return [clipboard, organize, remove, [
            action("全选") { $0.selectAllCards() },
            action("取消多选") { $0.collapseSelection() }
        ]]
    }

    var removalOptions: [(title: String, permanent: Bool)] {
        let permanent = ("彻底删除…", true)
        switch currentQueryFilter.scope {
        case .history: return [("删除", false)]
        case .pinboard: return [("从分组移出", false), permanent]
        case .all: return [permanent]
        }
    }
}

enum BatchMembership: Equatable {
    case none, partial, all

    init(boardID: String, cards: [CardSummary]) {
        let count = cards.count { $0.pinboardIds.contains(boardID) }
        self = count == 0 ? .none : (count == cards.count ? .all : .partial)
    }

    func nextOverride(_ value: Bool?) -> Bool? {
        switch (self, value) {
        case (.all, nil): false
        case (_, nil): true
        case (.partial, true): false
        default: nil
        }
    }

    var label: String {
        switch self {
        case .none: "未加入"
        case .partial: "部分加入"
        case .all: "全部加入"
        }
    }
}

/// Bound the text rendered by SwiftUI. Copy and paste always load the
/// complete, ordered selection independently of this preview.
struct MergedTextPreview {
    static let limit = 16_384
    private(set) var text = ""
    private(set) var truncated = false

    @MainActor
    static func load(ids: [String], from source: any PanelDataSource) async throws -> Self? {
        var result = Self()
        var remaining = limit
        for (offset, id) in ids.enumerated() {
            try Task.checkCancellation()
            if offset > 0 {
                guard remaining > 0 else {
                    result.truncated = true
                    break
                }
                result.text.append("\n")
                remaining -= 1
            }
            guard let value = try await source.loadItemDetail(id: id).mergeText else { return nil }
            let prefix = value.prefix(remaining)
            result.text.append(contentsOf: prefix)
            if prefix.endIndex != value.endIndex {
                result.truncated = true
                break
            }
            remaining -= prefix.count
        }
        return result
    }
}

struct BatchPanelView: View {
    let model: PanelViewModel
    let batch: BatchModal
    @State private var overrides: [String: Bool] = [:]
    @State private var preview: MergedTextPreview?
    @State private var readFailed = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch batch {
            case let .organize(ids):
                organize(ids)
            case let .preview(ids):
                mergePreview(ids)
            case let .confirm(ids, action):
                confirmation(ids, action)
            }
        }
        .padding(16)
        .frame(width: 420)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            PanelGlassBackground(shape: shape)
                .background(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.93), in: shape)
        }
        .onChange(of: model.selectedCardIDs) { _, ids in
            if ids != batch.ids { close() }
        }
    }

    @ViewBuilder private func organize(_ ids: [String]) -> some View {
        let selected = Set(ids)
        let cards = model.cards.filter { selected.contains($0.id) }
        Text("批量分组").font(.headline)
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 8) {
                ForEach(model.pinboards, id: \.id) { board in
                    membershipButton(board, cards)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: CGFloat(min(3, max(1, (model.pinboards.count + 2) / 3))) * 38 - 8)
        HStack {
            Spacer()
            Button("取消", action: close)
            Button("完成") {
                let boards = model.pinboards.map(\.id)
                let add = boards.filter { overrides[$0] == true }
                let remove = boards.filter { overrides[$0] == false }
                close()
                model.updateMemberships(ids: ids, add: add, remove: remove)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(overrides.isEmpty || cards.count != ids.count)
        }
    }

    private func membershipButton(_ board: Pinboard, _ cards: [CardSummary]) -> some View {
        let original = BatchMembership(boardID: board.id, cards: cards)
        let state = overrides[board.id].map { $0 ? BatchMembership.all : .none } ?? original
        return Button {
            overrides[board.id] = original.nextOverride(overrides[board.id])
        } label: {
            HStack(spacing: 6) {
                PinboardDot(color: board.color)
                Text(board.name).lineLimit(1)
                Spacer(minLength: 0)
                if state != .none {
                    Image(systemName: state == .all ? "checkmark" : "minus")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(state == .all ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("分组 \(board.name)")
        .accessibilityValue(state.label)
        .help(board.name)
    }

    @ViewBuilder private func mergePreview(_ ids: [String]) -> some View {
        Text("合并预览").font(.headline)
        ScrollView {
            if let preview {
                Text(verbatim: preview.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            } else if readFailed {
                Text("无法读取选中的卡片")
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(height: 108)
        .task(id: ids) {
            do {
                let result = try await MergedTextPreview.load(ids: ids, from: model.dataSource)
                try Task.checkCancellation()
                preview = result
                readFailed = result == nil
            } catch is CancellationError {
            } catch {
                readFailed = true
            }
        }
        HStack {
            if preview?.truncated == true {
                Text("仅预览开头，复制和粘贴会保留全文").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("关闭", action: close)
            Button("复制") { finishPreview(ids, copyOnly: true) }.disabled(preview == nil)
            Button("粘贴") { finishPreview(ids, copyOnly: false) }
                .keyboardShortcut(.defaultAction).disabled(preview == nil)
        }
    }

    private func finishPreview(_ ids: [String], copyOnly: Bool) {
        close()
        guard model.selectedCardIDs == ids else { return }
        model.pasteSelection(copyOnly: copyOnly)
    }

    @ViewBuilder private func confirmation(_ ids: [String], _ action: CardBatchAction) -> some View {
        let permanent = action == .deletePermanently
        Text(permanent ? "彻底删除所选卡片？" : "移出分组？").font(.headline)
        Text(permanent ? "所选卡片将从历史和所有分组中删除，此操作无法撤销。"
             : "移出后不再保存在历史或其他分组的卡片会被彻底删除，此操作无法撤销。")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("取消", action: close)
            Button(permanent ? "彻底删除" : "移出", role: .destructive) {
                close()
                model.submitBatch(ids: ids, action: action)
            }
        }
    }

    private func close() { model.dispatch(.closeModal) }
}
