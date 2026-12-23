import AppKit
import PasteCoreBridge
import SwiftUI
import UniformTypeIdentifiers

struct GlassCardView: View {
    let layout: DeckCardLayout
    static let selectedLift: CGFloat = 4
    let card: CardSummary
    let pageVersion: UInt64
    let model: PanelViewModel
    let arrival: LiveCardArrival?
    let shortcutNumber: Int?
    let revealDelay: Double
    let fileStatus: FileAvailability?

    private var isSelected: Bool { model.isSelected(card.id) }
    private var showsSelection: Bool { isSelected && titleDraft == nil }
    private var isDragging: Bool { model.dragCoordinator.draggingCardIDs.contains(card.id) }
    private var isPlainTextMode: Bool { model.isPlainTextModifierPressed }
    private var isRevealed: Bool { model.isDeckRevealed }
    private var visible: Bool { model.focusState.isVisible }

    @State private var appIcon: NSImage?
    @State private var thumbnailImage: NSImage?
    @State private var richPreview: AttributedString?
    private var isHovered: Bool { model.membershipHover == .card(card.id) }
    private var isDimmed: Bool {
        guard case let .board(id) = model.membershipFocus else { return false }
        return !card.pinboardIds.contains(id)
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    private var isCardRevealed: Bool {
        reduceMotion || isRevealed
    }

    private var cardSurfaceColor: Color {
        colorScheme == .dark ? Color(white: 0.16) : Color.white
    }

    var body: some View {
        let pulses = !reduceMotion && arrival?.kind == .bumped
        cardSurface
            .keyframeAnimator(initialValue: CGFloat(1), trigger: card.updatedAt) { content, scale in
                content.scaleEffect(pulses ? scale : 1)
            } keyframes: { _ in
                CubicKeyframe(0.96, duration: 0.055)
                SpringKeyframe(1, duration: 0.30, spring: .snappy)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlayPreferenceValue(ModalAnchors.self) { anchors in
                if titleDraft == nil {
                    GeometryReader { geometry in
                        CardDragSource(card: card, model: model, pageVersion: pageVersion, menu: contextMenu,
                                       titleFrame: anchors[.cardTitle(card.id)].map { geometry[$0] } ?? .zero)
                    }
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .onHover { model.trackMembership(.card(card.id), inside: $0) }
            .opacity(isDimmed ? 0.52 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isDimmed)
            .task(id: visible && card.kind == .files ? card.id : nil) {
                guard visible, let fileStatus else { return }
                while !Task.isCancelled {
                    _ = try? await fileStatus.refresh()
                    do { try await Task.sleep(for: FileAvailability.freshness) } catch { return }
                }
            }
            .task(id: "\(card.sourceAppId)-\(model.iconRevision)") {
                appIcon = await model.imageCache.loadAppIcon(bundleID: card.sourceAppId, diskCache: model.appIcons)
            }
            .task(id: card.thumbnailPath) {
                await loadThumbnail()
            }
    }

    private var header: DeckCardLayout.Header { layout.header(for: card.kind) }
    private var titleDraft: CardTitleDraft? {
        guard let draft = model.focusState.cardTitleDraft, draft.id == card.id else { return nil }
        return draft
    }

    private var cardContents: some View {
        VStack(spacing: 0) {
            if !header.overlaysImage { headerBand }
            cardBody
                .padding(layout.bodyInsets(for: card.kind))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if !layout.compact {
                footerBar.padding(.top, card.kind == .link ? 0 : 4).padding(.bottom, card.kind == .link ? 6 : 8)
            }
        }
        .overlay(alignment: .top) {
            if header.overlaysImage { headerBand }
        }
        .overlay(alignment: .bottom) {
            if layout.compact { footerBar.padding(.bottom, 1) }
        }
    }

    private var cardSurface: some View {
        cardContents
            .frame(width: layout.side, height: layout.side)
            .background(cardSurfaceColor)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                if !reduceMotion, let arrival {
                    CardArrivalSheenOverlay(arrival: arrival)
                        .transition(.identity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(selectionOverlay)
            .shadow(color: cardShadowColor, radius: cardShadowRadius, y: cardShadowOffset)
            .offset(y: cardVerticalOffset)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.12), value: isSelected)
            .animation(reduceMotion ? nil : .snappy(duration: 0.14), value: isHovered)
            .offset(y: isCardRevealed ? 0 : 24)
            .scaleEffect(isDragging && !reduceMotion ? 0.94 : 1.0)
            .opacity(cardOpacity)
            .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.10), value: isDragging)
            .animation(revealAnimation, value: isRevealed)
        }

    private var cardOpacity: Double {
        guard isCardRevealed else { return 0 }
        if isDragging { return 0.34 }
        return 1
    }

    private var revealAnimation: Animation? {
        guard isRevealed, !reduceMotion else { return nil }
        return .spring(duration: 0.28, bounce: 0.12).delay(revealDelay)
    }

    private var cardShadowColor: Color {
        if showsSelection { return Color.accentColor.opacity(0.24) }
        return Color.black.opacity(isHovered ? 0.14 : 0.08)
    }

    private var cardShadowOffset: CGFloat {
        if isSelected { return 6 }
        return isHovered ? 4 : 2
    }

    private var cardShadowRadius: CGFloat {
        if isSelected { return 12 }
        return isHovered ? 9 : 5
    }

    private var cardVerticalOffset: CGFloat {
        guard !reduceMotion else { return 0 }
        if isSelected { return -Self.selectedLift }
        return isHovered ? -2 : 0
    }

    private func loadThumbnail() async {
        guard let path = card.thumbnailPath else {
            thumbnailImage = nil
            return
        }
        let image = await model.imageCache.loadImage(at: URL(fileURLWithPath: path))
        if !Task.isCancelled { thumbnailImage = image }
    }

    private var headerBand: some View {
        HStack(spacing: 4) {
            if layout.compact {
                HStack(spacing: 6) { labels }
            } else {
                VStack(alignment: .leading, spacing: 2) { labels }
            }
            Spacer(minLength: 0)
            appIconBadge
                .frame(width: layout.iconSide, height: layout.iconSide)
                .offset(y: layout.iconOffset)
        }
        .padding(.leading, 13)
        .padding(.trailing, 8)
        .frame(height: layout.headerHeight)
        .foregroundStyle(header.foreground)
        .background {
            switch header {
            case .overImage:
                LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
            case .band:
                let colors = CardAccentPalette.gradient(sourceAppID: card.sourceAppId, kind: card.kind)
                LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
            case .inline:
                Color.clear
            }
        }
    }

    @ViewBuilder private var labels: some View {
        if let draft = titleDraft {
            ModalTextField(
                text: Binding(get: { draft.title ?? card.kind.localizedLabel },
                              set: { model.dispatch(.updateCardTitleDraft(id: card.id, title: $0)) }),
                placeholder: card.kind.localizedLabel,
                submit: model.submitCardTitleDraft, cancel: { model.dispatch(.closeModal) },
                inline: .cardTitle(size: layout.bodySize + 1, header: header)
            )
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(card.customTitle ?? card.kind.localizedLabel)
                .font(.system(size: layout.bodySize + 1, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
                .modalAnchor(.cardTitle(card.id))
                .help("点击以重命名")
        }
        if !layout.compact || titleDraft == nil {
            Text(RelativeTimeFormatter.format(epochMs: card.updatedAt))
                .font(.system(size: 11))
                .opacity(header.timeOpacity)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var appIconBadge: some View {
        if let appIcon {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .shadow(color: .black.opacity(0.16), radius: 4, y: 2)
        } else {
            Image(systemName: card.kind.symbolName)
                .font(.system(size: layout.symbolSize, weight: .semibold))
                .frame(width: layout.iconSide - 6, height: layout.iconSide - 6)
                .background(.white.opacity(0.20), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        switch card.metadata {
        case .text:
            textBody
        case .image:
            imageBody
        case let .link(domain, _, title, hash):
            linkBody(domain: domain, title: title, hash: hash)
        case let .files(count, firstName):
            filesBody(count: count, firstName: firstName)
        case let .color(color):
            colorBody(color)
        }
    }

    private struct RichPreviewKey: Equatable {
        let revision: Int64
        let bodySize: CGFloat
    }

    private var textBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(richPreview ?? AttributedString(card.previewText))
                .font(.system(size: layout.bodySize))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .task(id: RichPreviewKey(revision: card.contentRevision, bodySize: layout.bodySize)) {
            richPreview = nil
            guard case .text(_, _, .rtf) = card.metadata,
                  case let .text(text, rich) = try? await model.dataSource.loadItemDetail(id: card.id),
                  !Task.isCancelled else { return }
            let formatted = TextFormat.decode(text, rich: rich, size: layout.bodySize)
            let range = NSRange(location: 0, length: min(formatted.length, card.previewText.utf16.count))
            richPreview = AttributedString(formatted.attributedSubstring(from: range))
        }
    }

    private var imageBody: some View {
        CheckerboardBackground(isDark: colorScheme == .dark)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if let thumbnailImage {
                    Image(nsImage: thumbnailImage)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: layout.imageMode)
                        .transition(.opacity)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: thumbnailImage != nil)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07), lineWidth: 0.5)
            )
    }

    private func linkBody(domain: String, title: String?, hash: String?) -> some View {
        VStack(alignment: .leading, spacing: layout.compact ? 5 : 10) {
            LinearGradient(colors: [cardSurfaceColor, Color.primary.opacity(0.055)],
                           startPoint: .top, endPoint: .bottom)
                .overlay {
                    if let thumbnailImage {
                        Image(nsImage: thumbnailImage)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .accessibilityHidden(true)
                    } else {
                        LinkFavicon(url: hash.flatMap(model.dataSource.blobURL), images: model.imageCache,
                                    side: layout.linkIconSide)
                    }
                }
                .clipped()
            Text(verbatim: LinkLabel.headline(title, domain: domain, fallback: card.previewText))
                .font(.system(size: layout.bodySize + 0.5, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .layoutPriority(1)
        }
    }

    private func filesBody(count: UInt64, firstName: String) -> some View {
        let missing = fileStatus?.hasMissingFiles == true
        let displayName = firstName.isEmpty ? card.previewText : firstName
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                fileTypeIcon(for: displayName, count: count)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName)
                        .font(.system(size: layout.fileNameSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    if count > 1 {
                        Text("+\(count - 1) 个文件")
                            .font(.system(size: layout.detailSize, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                }
            }
            .saturation(missing ? 0 : 1)
            .opacity(missing ? 0.55 : 1)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func fileTypeIcon(for fileName: String, count: UInt64) -> some View {
        let ext = (fileName as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            Image(nsImage: NSWorkspace.shared.icon(for: type))
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)
        } else {
            Image(systemName: count > 1 ? "doc.on.doc.fill" : "doc.fill")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func colorBody(_ color: ColorMetadata) -> some View {
        let swatch = ColorSwatchFormatter(color: color)
        return VStack(alignment: .leading, spacing: 4) {
            Text(swatch.hexLabel)
                .font(.system(size: layout.colorValueSize, weight: .bold, design: .monospaced))
            if !layout.compact {
                Spacer(minLength: 2)
                Text(swatch.rgbLabel)
                    .font(.system(size: layout.detailSize, weight: .medium, design: .monospaced))
                    .opacity(0.9)
                Text(swatch.hslLabel)
                    .font(.system(size: layout.detailSize, weight: .medium, design: .monospaced))
                    .opacity(0.84)
            }
        }
        .foregroundStyle(swatch.foregroundColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: layout.colorAlignment)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(swatch.swiftUIColor)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
        )
    }

    private var footerSummaryText: String {
        switch card.metadata {
        case let .files(count, _):
            return fileSummary(count: count)
        case let .link(domain, _, _, _):
            return LinkLabel.domain(domain)
        case _ where layout.compact:
            return ""
        case let .text(characters, _, _):
            return "\(characters) 个字符"
        case let .image(width, height, format):
            return "\(width) × \(height) · \(format.uppercased())"
        case .color:
            return card.sourceAppName.isEmpty ? "颜色" : card.sourceAppName
        }
    }

    private func fileSummary(count: UInt64) -> String {
        if fileStatus?.hasMissingFiles == true { return "文件已失效" }
        if isPlainTextMode { return "纯文本路径" }
        if layout.compact { return "" }
        return count > 1 ? "共 \(count) 个项目" : "本地文件"
    }

    private var footerBar: some View {
        let showsPlainTextIcon = isPlainTextMode && card.kind != .image
        let number = model.isCommandPressed ? shortcutNumber : nil
        let showsShortcut = number != nil
        let showsCornerBadge = showsPlainTextIcon || showsShortcut
        let isMergedBadge = showsPlainTextIcon && showsShortcut
        let animation: Animation? = reduceMotion ? nil : .easeOut(duration: 0.12)
        return ZStack {
            CardMembershipFooter(
                boards: model.memberships(for: card),
                expanded: model.membershipFocus == .card(card.id),
                summary: footerSummaryText,
                badgeWidth: isMergedBadge ? 44 : (showsCornerBadge ? 26 : 0),
                surface: cardSurfaceColor,
                leadingSummary: card.kind == .link
            )
            if showsCornerBadge {
                HStack {
                    Spacer()
                    footerBadge(plain: showsPlainTextIcon, number: number)
                }
            }
        }
        .frame(height: 22)
        .animation(animation, value: showsShortcut)
        .animation(animation, value: showsPlainTextIcon)
        .padding(.horizontal, 12)
    }

    private func footerBadge(plain: Bool, number: Int?) -> some View {
        HStack(spacing: 4) {
            if plain {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 10, weight: .bold))
            }
            if let number {
                Text("\(number)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
            }
        }
        .padding(.horizontal, plain && number != nil ? 7 : 0)
        .frame(minWidth: 20, minHeight: 20)
        .background(
            isSelected ? Color.accentColor : Color.primary.opacity(0.10),
            in: Capsule()
        )
        .foregroundStyle(isSelected ? .white : .primary.opacity(0.82))
        .transition(.opacity)
    }

    private var selectionOverlay: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(
                showsSelection
                    ? Color.accentColor
                    : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                lineWidth: showsSelection ? 3 : 0.75
            )
    }

    private func menuItem(_ title: String, shortcut: KeyboardShortcut? = nil, action: @escaping () -> Void) -> NSMenuItem {
        let isCurrent = model.cardInteractionCheck(id: card.id, version: pageVersion)
        let item = CardMenuItem(title) { if isCurrent() { action() } }
        if let shortcut {
            item.keyEquivalent = String(shortcut.key.character)
            var flags: NSEvent.ModifierFlags = []
            if shortcut.modifiers.contains(.control) { flags.insert(.control) }
            if shortcut.modifiers.contains(.option) { flags.insert(.option) }
            if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
            if shortcut.modifiers.contains(.command) { flags.insert(.command) }
            item.keyEquivalentModifierMask = flags
        }
        return item
    }

    private func pinMenuItem() -> NSMenuItem {
        let pinMenu = NSMenu()
        for board in model.pinboards {
            let pinned = card.pinboardIds.contains(board.id)
            let action = menuItem(board.name) { model.setPinned(!pinned, boardID: board.id, cardID: card.id) }
            let dot = ImageRenderer(content: PinboardDot(color: board.color).environment(\.colorScheme, colorScheme))
            dot.scale = displayScale
            action.image = dot.nsImage
            action.state = pinned ? .on : .off
            pinMenu.addItem(action)
        }
        if !model.pinboards.isEmpty { pinMenu.addItem(.separator()) }
        pinMenu.addItem(menuItem("新建分组并固定…") {
            model.dispatch(.openModal(.createPinboard(pinCardID: card.id)))
        })
        let pin = NSMenuItem(title: "固定到", action: nil, keyEquivalent: "")
        pin.submenu = pinMenu
        return pin
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        if let selection = model.multipleSelection, selection.members.contains(card.id) {
            for actions in model.batchActionGroups {
                if menu.items.count > 0 { menu.addItem(.separator()) }
                for action in actions {
                    menu.addItem(menuItem(action.title, shortcut: action.shortcut, action: action.perform))
                }
            }
            return menu
        }
        addClipboardActions(to: menu)
        menu.addItem(.separator())
        if card.kind.supportsEditing {
            let edit = menuItem("编辑") { model.requestEdit(cardID: card.id) }
            edit.keyEquivalent = "e"
            menu.addItem(edit)
        }
        menu.addItem(pinMenuItem())
        menu.addItem(menuItem("重命名") { model.beginCardRename(id: card.id) })
        for option in model.removalOptions {
            menu.addItem(menuItem(option.title) {
                model.dispatch(option.permanent ? .deletePermanently(id: card.id) : .deleteCard(cardID: card.id))
            })
        }
        return menu
    }

    private func addClipboardActions(to menu: NSMenu) {
        menu.addItem(menuItem("粘贴") { model.pasteCard(id: card.id) })
        if card.kind != .image {
            menu.addItem(menuItem("粘贴为纯文本") { model.pasteCard(id: card.id, plainText: true) })
        }
        menu.addItem(menuItem("加入 Plio Stack", shortcut: model.stackShortcut()?.menuShortcut) {
            model.addToStack(cardID: card.id)
        })
        menu.addItem(menuItem("预览", shortcut: KeyboardShortcut(.space, modifiers: [])) {
            model.dispatch(.requestPreview(cardID: card.id))
        })
        if card.kind == .link { menu.addItem(menuItem("在浏览器中打开") { model.openLink(cardID: card.id) }) }
        if card.kind == .files { menu.addItem(menuItem("在 Finder 中显示") { model.revealInFinder(cardID: card.id) }) }
    }
}

private struct CardArrivalSheenOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    let arrival: LiveCardArrival

    var body: some View {
        TimelineView(.animation) { _ in
            let progress = arrival.progress(at: .now)
            sheen(progress: progress)
        }
    }

    private func sheen(progress: Double) -> some View {
        let remaining = 1 - progress
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return GeometryReader { geometry in
            let size = geometry.size
            LinearGradient(colors: [.clear, .accentColor.opacity(0.08),
                                    .white.opacity(colorScheme == .dark ? 0.22 : 0.36), .clear],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: size.width * 0.45, height: size.height * 1.5)
                .rotationEffect(.degrees(22))
                .position(x: size.width / 2, y: size.height / 2)
                .offset(x: size.width * (2 * progress - 1))
                .opacity(remaining)
        }
        .clipShape(shape)
        .overlay {
            shape.inset(by: 3)
                .strokeBorder(LinearGradient(colors: [.white, .accentColor.opacity(0.55)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.5)
                .opacity(0.5 * remaining * remaining)
        }
    }
}

struct CheckerboardBackground: View {
    let isDark: Bool
    var translucent: Bool = false

    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 8
            let lightFill: Color
            let darkFill: Color
            if translucent {
                lightFill = isDark ? Color.white.opacity(0.02) : Color.white.opacity(0.20)
                darkFill = isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.065)
            } else {
                lightFill = isDark ? Color.white.opacity(0.05) : Color.white
                darkFill = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.055)
            }
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(lightFill))
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            var path = Path()
            for row in 0..<rows {
                for col in 0..<cols where (row + col).isMultiple(of: 2) {
                    path.addRect(CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile))
                }
            }
            context.fill(path, with: .color(darkFill))
        }
    }
}

enum CardAccentPalette {
    private static let knownApps: [String: (Color, Color)] = [
        "com.apple.Safari": (Color(red: 0.24, green: 0.54, blue: 0.88), Color(red: 0.19, green: 0.46, blue: 0.80)),
        "com.apple.Terminal": (Color(red: 0.26, green: 0.29, blue: 0.35), Color(red: 0.20, green: 0.23, blue: 0.28)),
        "com.apple.dt.Xcode": (Color(red: 0.22, green: 0.49, blue: 0.86), Color(red: 0.17, green: 0.40, blue: 0.76)),
        "com.apple.mail": (Color(red: 0.24, green: 0.56, blue: 0.88), Color(red: 0.18, green: 0.47, blue: 0.79)),
        "com.apple.Notes": (Color(red: 0.85, green: 0.63, blue: 0.18), Color(red: 0.77, green: 0.54, blue: 0.13)),
        "com.apple.finder": (Color(red: 0.25, green: 0.56, blue: 0.89), Color(red: 0.19, green: 0.47, blue: 0.80)),
        "com.apple.MobileSMS": (Color(red: 0.23, green: 0.69, blue: 0.40), Color(red: 0.17, green: 0.59, blue: 0.33)),
        "com.microsoft.VSCode": (Color(red: 0.20, green: 0.50, blue: 0.82), Color(red: 0.15, green: 0.41, blue: 0.72)),
        "com.google.Chrome": (Color(red: 0.50, green: 0.53, blue: 0.57), Color(red: 0.44, green: 0.47, blue: 0.51)),
        "company.thebrowser.Browser": (Color(red: 0.43, green: 0.40, blue: 0.78), Color(red: 0.35, green: 0.32, blue: 0.68)),
        "com.tinyspeck.slackmacgap": (Color(red: 0.44, green: 0.28, blue: 0.48), Color(red: 0.36, green: 0.21, blue: 0.40)),
        "com.figma.Desktop": (Color(red: 0.46, green: 0.38, blue: 0.76), Color(red: 0.38, green: 0.30, blue: 0.66))
    ]

    static func gradient(sourceAppID: String, kind: ItemKind) -> [Color] {
        if let pair = knownApps[sourceAppID] {
            return [pair.0, pair.1]
        }
        switch kind {
        case .text:
            return [Color(red: 0.52, green: 0.54, blue: 0.58), Color(red: 0.46, green: 0.48, blue: 0.52)]
        case .image:
            return [Color(red: 0.43, green: 0.42, blue: 0.66), Color(red: 0.36, green: 0.35, blue: 0.58)]
        case .link:
            return [Color(red: 0.25, green: 0.53, blue: 0.78), Color(red: 0.19, green: 0.45, blue: 0.70)]
        case .files:
            return [Color(red: 0.78, green: 0.54, blue: 0.22), Color(red: 0.69, green: 0.45, blue: 0.17)]
        case .color:
            return [Color(red: 0.62, green: 0.38, blue: 0.50), Color(red: 0.53, green: 0.31, blue: 0.42)]
        }
    }
}

struct ColorSwatchFormatter {
    let copyValues: [String]
    let hexLabel: String
    let rgbLabel: String
    let hslLabel: String
    let swiftUIColor: Color
    let foregroundColor: Color

    init(color: ColorMetadata) {
        let (r, g, b, a) = Self.rgba(from: color.rgba)
        hexLabel = color.hex.uppercased()
        rgbLabel = Self.formatRGB(r: r, g: g, b: b, a: a)
        hslLabel = Self.formatHSL(color.hsl)
        copyValues = [hexLabel, "RGB(\(r), \(g), \(b))",
                      String(format: "RGBA(%d, %d, %d, %.3f)", r, g, b, Double(a) / 255),
                      hslLabel.replacingOccurrences(of: "°", with: "")]
        swiftUIColor = Color(
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
        let luminance = 0.2126 * Self.linearize(r) + 0.7152 * Self.linearize(g) + 0.0722 * Self.linearize(b)
        foregroundColor = luminance > 0.42 ? Color(red: 0.06, green: 0.09, blue: 0.16) : .white
    }

    private static func rgba(from data: Data) -> (Int, Int, Int, Int) {
        let bytes = Array(data)
        return (
            bytes.indices.contains(0) ? Int(bytes[0]) : 0,
            bytes.indices.contains(1) ? Int(bytes[1]) : 0,
            bytes.indices.contains(2) ? Int(bytes[2]) : 0,
            bytes.indices.contains(3) ? Int(bytes[3]) : 255
        )
    }

    private static func formatRGB(r: Int, g: Int, b: Int, a: Int) -> String {
        guard a < 255 else { return "RGB(\(r), \(g), \(b))" }
        return String(format: "RGBA(%d, %d, %d, %.2f)", r, g, b, Double(a) / 255.0)
    }

    private static func formatHSL(_ hsl: [Float]) -> String {
        let h = hsl.indices.contains(0) ? Int(hsl[0].rounded()) : 0
        let s = hsl.indices.contains(1) ? Int((hsl[1] * 100).rounded()) : 0
        let l = hsl.indices.contains(2) ? Int((hsl[2] * 100).rounded()) : 0
        return "HSL(\(h)°, \(s)%, \(l)%)"
    }

    private static func linearize(_ channel: Int) -> Double {
        let srgb = Double(channel) / 255.0
        return srgb <= 0.03928 ? srgb / 12.92 : pow((srgb + 0.055) / 1.055, 2.4)
    }
}

enum RelativeTimeFormatter {
    static func format(epochMs: Int64, now: Date = .now) -> String {
        let seconds = max(0, Int(now.timeIntervalSince1970) - Int(epochMs / 1000))
        switch seconds {
        case ..<45: return "刚刚"
        case 45..<3600: return "\(max(1, seconds / 60)) 分钟前"
        case 3600..<86_400: return "\(seconds / 3600) 小时前"
        case 86_400..<172_800: return "昨天"
        default: return "\(seconds / 86_400) 天前"
        }
    }
}
