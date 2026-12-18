import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog
import PasteCoreBridge
import UniformTypeIdentifiers

public enum PasteOutcome: Equatable, Sendable {
    case pastedStaticPreview, copiedStaticPreview
    case pasted, copied, copiedTargetChanged, copiedNeedsAccessibilityPermission, missingFiles, noPlainText
}

extension ItemDetail {
    var mergeText: String? {
        switch self {
        case let .text(value, _), let .link(value, _, _, _, _), let .color(value, _): value
        case .image, .files: nil
        }
    }
}

/// Own temporary exports until a clipboard write or drag hands them off.
@MainActor
final class PasteboardPayload {
    let items: [NSPasteboardItem]
    let hasStaticPreview: Bool
    private var exports: [URL]
    private let components: [PasteboardPayload]

    fileprivate init(_ items: [NSPasteboardItem], exports: [URL] = [], hasStaticPreview: Bool = false) {
        self.hasStaticPreview = hasStaticPreview
        self.items = items
        self.exports = exports
        self.components = []
    }

    fileprivate init(combining components: [PasteboardPayload]) {
        exports = []
        self.components = components
        hasStaticPreview = components.contains(where: \.hasStaticPreview)
        items = components.flatMap(\.items)
    }

    func handedToReceiver() {
        exports = []
        for component in components { component.handedToReceiver() }
    }

    deinit {
        let exports = self.exports
        guard !exports.isEmpty else { return }
        Task.detached(priority: .utility) {
            for url in exports { try? FileManager.default.removeItem(at: url) }
        }
    }
}

struct StackFocus: Equatable {
    let element: CFTypeRef

    // Called from the delivery task, never in the event tap. Retain only an
    // opaque element identity for this request, without reading its contents.
    @MainActor static func read(_ pid: pid_t) -> Self? {
        guard pid == SourceApplication.frontmostPID() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.025) == .success else { return nil }
        return resolve { attribute, value in
            AXUIElementCopyAttributeValue(app, attribute as CFString, &value)
        }
    }

    static func resolve(read: (String, inout CFTypeRef?) -> AXError) -> Self? {
        var element: CFTypeRef?
        let status = read(kAXFocusedUIElementAttribute, &element)
        if status == .attributeUnsupported || status == .noValue {
            // Some applications expose only their active window.
            guard read(kAXFocusedWindowAttribute, &element) == .success else { return nil }
        } else if status != .success { return nil }
        guard let element, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        return Self(element: element)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }
}

@MainActor
public final class PasteExecutor {
    enum Failure: Error { case writeFailed, eventUnavailable, clipboardChanged, fileAccessDenied }
    private let engine: PasteEngine
    private let board: NSPasteboard
    private let monitor: ClipboardMonitor
    private let readDetail: (String) async throws -> ItemDetail
    private let frontmostPID: @MainActor () -> pid_t?
    private let readStackFocus: @MainActor (pid_t) -> StackFocus?
    private struct StackTarget {
        let pid: pid_t
        let focus: StackFocus?
    }
    private var isPasting = false
    private let isTrusted: () -> Bool
    private let sendPaste: @MainActor () throws -> Void
    private let sendToTarget: @MainActor (pid_t) throws -> Void

    init(engine: PasteEngine, board: NSPasteboard, monitor: ClipboardMonitor,
         isTrusted: @escaping () -> Bool = AccessibilityPermission.isTrusted,
         frontmostPID: @escaping @MainActor () -> pid_t? = SourceApplication.frontmostPID,
         readDetail: ((String) async throws -> ItemDetail)? = nil,
         sendPaste: @escaping @MainActor () throws -> Void = PasteExecutor.sendCommandV,
         readStackFocus: @escaping @MainActor (pid_t) -> StackFocus? = StackFocus.read,
         sendToTarget: @escaping @MainActor (pid_t) throws -> Void = { try PasteCommand.send(kVK_ANSI_V, to: $0) }) {
        self.engine = engine
        self.board = board
        self.monitor = monitor
        self.frontmostPID = frontmostPID
        self.readStackFocus = readStackFocus
        self.readDetail = readDetail ?? engine.readDetail
        self.isTrusted = isTrusted
        self.sendPaste = sendPaste
        self.sendToTarget = sendToTarget
    }

    public func paste(id: String, asPlainText: Bool = false, dismiss: () -> Void) async throws -> PasteOutcome {
        try await paste(id: id, asPlainText: asPlainText, target: frontmostPID(), isCurrent: { true }, dismiss: dismiss)
    }

    func paste(id: String, asPlainText: Bool, target: pid_t?, isCurrent: () -> Bool,
               dismiss: () -> Void) async throws -> PasteOutcome {
        try await paste(ids: [id], asPlainText: asPlainText, copyOnly: false, target: target, isCurrent: isCurrent, dismiss: dismiss)
    }

    func paste(ids: [String], asPlainText: Bool, copyOnly: Bool, target: pid_t?, isCurrent: () -> Bool,
               dismiss: () -> Void) async throws -> PasteOutcome {
        guard !ids.isEmpty, !isPasting else { throw CancellationError() }
        isPasting = true
        defer { isPasting = false }
        let settings = try await engine.readSettings()
        let plain = asPlainText || settings.alwaysPastePlainText
        let payload = try await prepare(ids, plain: plain, isCurrent: isCurrent)
        guard !payload.items.isEmpty else { return .missingFiles }
        // An unchanged source clipboard can still carry formats and file
        // access that we cannot reproduce from a cached still frame.
        let version: Int
        let usedPreview: Bool
        if payload.hasStaticPreview, ids.count == 1, let original = monitor.originalGIF,
           original.id == ids[0], original.version == board.changeCount {
            version = original.version
            usedPreview = false
        } else {
            version = try write(payload)
            usedPreview = payload.hasStaticPreview
        }
        dismiss()
        if copyOnly || settings.pasteMode == .copyToClipboard {
            if settings.soundEnabled { SoundFeedback.copy.play() }
            return usedPreview ? .copiedStaticPreview : .copied
        }
        let outcome = try await pasteIfTargetUnchanged(
            ids: ids, version: version, target: target, isCurrent: isCurrent, soundEnabled: settings.soundEnabled
        )
        return usedPreview && outcome == .pasted ? .pastedStaticPreview : outcome
    }

    private func prepare(_ ids: [String], plain: Bool, isCurrent: () -> Bool) async throws -> PasteboardPayload {
        var details = [ItemDetail]()
        for id in ids {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            details.append(try await readDetail(id))
        }
        let payload = try await Self.representations(of: details, plain: plain)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return payload
    }

    /// The Stack panel never takes focus. Validate before writing, then post and
    /// commit synchronously. A nil target is an explicit manual copy.
    func pasteStack(id: String, target: pid_t?, version: Int, isCurrent: () -> Bool,
                    onSent: () -> Void) async throws -> PasteOutcome {
        try await pasteStack(ids: [id], plain: false, target: target, version: version, isCurrent: isCurrent, onSent: onSent)
    }

    func pasteStack(ids: [String], plain: Bool, target: pid_t?, version: Int, isCurrent: () -> Bool,
                    onSent: () -> Void) async throws -> PasteOutcome {
        guard !ids.isEmpty, !isPasting else { throw CancellationError() }
        isPasting = true
        defer { isPasting = false }
        guard isCurrent() else { throw CancellationError() }
        let destination = target.map { StackTarget(pid: $0, focus: readStackFocus($0)) }
        monitor.sampleStack()
        let defaultPlain = monitor.settings.alwaysPastePlainText
        let payload = try await prepare(ids, plain: plain || defaultPlain, isCurrent: isCurrent)
        guard !payload.items.isEmpty else { return .missingFiles }
        let settings = try await validatedStackSettings(for: ids, plain: defaultPlain)
        try validateTarget(destination, settings: settings)
        guard isCurrent() else { throw CancellationError() }
        let outcome = try sendStack(payload, target: destination, version: version, settings: settings, isCurrent: isCurrent)
        if outcome == .pasted {
            onSent()
            if settings.soundEnabled { SoundFeedback.paste.play() }
            await recordPaste(ids)
            if payload.hasStaticPreview { return .pastedStaticPreview }
        }
        return outcome == .copied && payload.hasStaticPreview ? .copiedStaticPreview : outcome
    }

    private func validatedStackSettings(for ids: [String], plain: Bool) async throws -> Settings {
        // Loading a promised file or decoding an image can outlive the original card.
        let live = try await engine.readLiveIDs(ids)
        let state = try await engine.readMonitorState()
        try Task.checkCancellation()
        guard ids.allSatisfy(live.contains), !state.paused, state.clearGeneration == monitor.clearGeneration,
              state.settings.alwaysPastePlainText == plain else { throw CancellationError() }
        return state.settings
    }

    private func sendStack(_ payload: PasteboardPayload, target: StackTarget?, version: Int,
                           settings: Settings, isCurrent: () -> Bool) throws -> PasteOutcome {
        guard board.changeCount == version, monitor.canReplaceCurrentCopy else { throw Failure.clipboardChanged }
        guard let target else {
            _ = try write(payload)
            if settings.soundEnabled { SoundFeedback.copy.play() }
            return .copied
        }
        let written = try write(payload)
        guard stillFocused(target), isCurrent() else { return .copiedTargetChanged }
        guard board.changeCount == written else { throw Failure.clipboardChanged }
        do { try sendToTarget(target.pid) }
        catch { return .copied }
        return .pasted
    }

    private func validateTarget(_ target: StackTarget?, settings: Settings) throws {
        guard let target else { return }
        guard settings.pasteMode == .pasteToActiveApp, stillFocused(target) else { throw CancellationError() }
    }

    private func stillFocused(_ target: StackTarget) -> Bool {
        isTrusted() && readStackFocus(target.pid) == target.focus && frontmostPID() == target.pid
    }

    private func pasteIfTargetUnchanged(
        ids: [String], version: Int, target: pid_t?, isCurrent: () -> Bool, soundEnabled: Bool
    ) async throws -> PasteOutcome {
        guard isTrusted() else { return .copiedNeedsAccessibilityPermission }
        try await Task.sleep(for: .milliseconds(30))
        guard board.changeCount == version else { throw Failure.clipboardChanged }
        guard isCurrent(), let target, frontmostPID() == target else { return .copiedTargetChanged }
        try sendPaste()
        if soundEnabled { SoundFeedback.paste.play() }
        await recordPaste(ids)
        return .pasted
    }

    private func recordPaste(_ ids: [String]) async {
        do { try await engine.recordItemsPastedOffMain(ids: ids) }
        catch { Logger.paste.error("Could not update pasted item recency: \(error.localizedDescription)") }
    }

    func copyText(_ text: String) throws {
        _ = try write(PasteboardPayload([Self.textItem(text, rich: nil)]))
    }

    private func write(_ payload: PasteboardPayload) throws -> Int {
        let items = payload.items
        let fileURLs = items.map { $0.string(forType: .fileURL) }
        for item in items {
            guard item.setData(Data(), forType: .pasteSelfOrigin) else { throw Failure.writeFailed }
        }
        board.clearContents()
        guard board.writeObjects(items) else { throw Failure.writeFailed }
        let version = board.changeCount
        monitor.recordInternalWrite(version)
        // macOS may accept our marker but reject public.file-url and still return true.
        if fileURLs.contains(where: { $0 != nil }) {
            let written = board.pasteboardItems?.map { $0.string(forType: .fileURL) }
            guard board.changeCount == version else { throw Failure.clipboardChanged }
            guard written == fileURLs else { throw Failure.fileAccessDenied }
        }
        payload.handedToReceiver()
        return version
    }

    static func representations(of details: [ItemDetail], plain: Bool, forDrag: Bool = false) async throws -> PasteboardPayload {
        if details.count == 1, let detail = details.first {
            return try await representations(of: detail, plain: plain, forDrag: forDrag)
        }
        let strings = details.compactMap(\.mergeText)
        if !strings.isEmpty, strings.count == details.count {
            return PasteboardPayload([textItem(strings.joined(separator: "\n"), rich: nil)])
        }
        var parts = [PasteboardPayload]()
        for detail in details {
            try Task.checkCancellation()
            let part = try await representations(of: detail, plain: plain, forDrag: forDrag)
            // Never hand off a partial batch, even if just one path disappeared.
            guard !part.items.isEmpty else { return PasteboardPayload([]) }
            parts.append(part)
        }
        if plain, !parts.isEmpty {
            let values = parts.flatMap(\.items).compactMap { $0.string(forType: .string) }
            if values.count == parts.count {
                return PasteboardPayload([textItem(values.joined(separator: "\n"), rich: nil)])
            }
        }
        return PasteboardPayload(combining: parts)
    }

    static func representations(of detail: ItemDetail, plain: Bool, forDrag: Bool = false) async throws -> PasteboardPayload {
        let item = NSPasteboardItem()
        switch detail {
        case let .text(text, rich):
            return PasteboardPayload([textItem(text, rich: plain ? nil : rich)])
        case let .link(url, _, _, _, _):
            item.setString(url, forType: .string)
            if !plain { item.setString(url, forType: .URL) }
        case let .color(text, _):
            item.setString(text, forType: .string)
        case let .image(path, _, _, format):
            return try await imageItem(path: path, format: format, includeURL: forDrag)
        case let .files(files):
            return try await fileItems(files, plain: plain, forDrag: forDrag)
        }
        return PasteboardPayload([item])
    }

    private static func textItem(_ text: String, rich: RichPayload?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let rich { item.setData(rich.data, forType: rich.format == .rtf ? .rtf : .html) }
        return item
    }

    private static func imageItem(path: String, format: String, includeURL: Bool) async throws -> PasteboardPayload {
        guard let type = UTType(filenameExtension: format, conformingTo: .image) else { throw Failure.writeFailed }
        let item = NSPasteboardItem()
        let (bytes, export) = try await imageData(at: URL(fileURLWithPath: path), exportExtension: includeURL ? format : nil)
        item.setData(bytes, forType: .init(type.identifier))
        if let export { item.setString(export.absoluteString, forType: .fileURL) }
        return PasteboardPayload([item], exports: export.map { [$0] } ?? [])
    }

    @concurrent
    private static func imageData(at url: URL, exportExtension: String?) async throws -> (Data, URL?) {
        let bytes = try Data(contentsOf: url)
        try Task.checkCancellation()
        let export = try exportExtension.map { try DragImageExports.shared.write(bytes, fileExtension: $0) }
        return (bytes, export)
    }

    private static func fileItems(_ files: [FileReference], plain: Bool, forDrag: Bool) async throws -> PasteboardPayload {
        guard !files.isEmpty, files.allSatisfy({ $0.exists || (!plain && $0.image != nil) }) else {
            return PasteboardPayload([])
        }
        if plain {
            return PasteboardPayload([textItem(files.compactMap(\.path).joined(separator: "\n"), rich: nil)])
        }
        let prepared = try await FilePasteExports.shared.prepare(files, forDrag: forDrag)
        let payload = PasteboardPayload(files.map { _ in NSPasteboardItem() }, exports: prepared.directories,
                                        hasStaticPreview: prepared.items.contains(where: \.isStaticPreview))
        for (index, item) in payload.items.enumerated() {
            let representation = prepared.items[index]
            guard item.setString(representation.url.absoluteString, forType: .fileURL) else { throw Failure.writeFailed }
            if let image = representation.image {
                guard item.setData(image.data, forType: .init(image.type.identifier)) else { throw Failure.writeFailed }
            }
        }
        return payload
    }

    private static func sendCommandV() throws {
        for event in try commandVEvents() { event.post(tap: .cghidEventTap) }
    }

    static func commandVEvents() throws -> [CGEvent] {
        try PasteCommand.events(kVK_ANSI_V)
    }
}
