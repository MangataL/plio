import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Darwin

struct VerificationFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct BoardItem: Codable, Equatable {
    let types: [String]
    let data: [Data]
}

@MainActor func snapshot() throws -> [BoardItem] {
    let board = NSPasteboard.general
    let version = board.changeCount
    let items = try (board.pasteboardItems ?? []).map { item in
        let data = try item.types.map { type in
            guard let bytes = item.data(forType: type) else {
                throw VerificationFailure("无法完整读取剪贴板类型 \(type.rawValue)")
            }
            return bytes
        }
        return BoardItem(types: item.types.map(\.rawValue), data: data)
    }
    guard board.changeCount == version, !items.isEmpty || board.types?.isEmpty != false else {
        throw VerificationFailure("剪贴板读取期间发生变化或未返回完整项目")
    }
    return items
}

@MainActor func writeBoard(_ items: [BoardItem]) throws {
    let objects = try items.map { saved in
        let item = NSPasteboardItem()
        for (type, bytes) in zip(saved.types, saved.data) {
            guard item.setData(bytes, forType: .init(type)) else {
                throw VerificationFailure("无法重建剪贴板类型 \(type)")
            }
        }
        return item
    }
    let board = NSPasteboard.general
    board.clearContents()
    guard objects.isEmpty || board.writeObjects(objects) else {
        throw VerificationFailure("系统拒绝写入剪贴板")
    }
}

@MainActor func waitFor(_ seconds: TimeInterval, _ condition: () throws -> Bool) throws -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds
    repeat {
        if try condition() { return true }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.002))
    } while ProcessInfo.processInfo.systemUptime < deadline
    return false
}

@MainActor func doctor(_ expectedPID: pid_t?) throws {
    let deadline = ProcessInfo.processInfo.systemUptime + 1
    repeat {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
        let app = NSWorkspace.shared.frontmostApplication
        let bundleIDs = ["io.github.mangatal.plio", "com.paste.app", "local.verify-plio.denied"]
        let instances = bundleIDs.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { !$0.isTerminated }.map(\.processIdentifier)
        print("session=\(session != nil) locked=\(session == nil ? "unknown" : locked ? "1" : "0") frontmost=\(app?.bundleIdentifier ?? "unknown") AXIsProcessTrusted=\(AXIsProcessTrusted()) CGPreflightPostEventAccess=\(CGPreflightPostEventAccess()) plio_pids=\(instances)")
        guard session != nil, !locked, let app, app.bundleIdentifier != "com.apple.loginwindow" else {
            throw VerificationFailure("无法确认桌面已解锁且可驱动")
        }
        guard instances == (expectedPID.map { [$0] } ?? []) else {
            throw VerificationFailure("桌面上的 Plio 或旧版 Paste 实例与本次运行记录不符")
        }
        Thread.sleep(forTimeInterval: 0.2)
    } while ProcessInfo.processInfo.systemUptime < deadline
}

@MainActor func windows(_ pid: pid_t) -> [[String: Any]] {
    let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return entries.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid }
}

func windowBounds(_ window: [String: Any]) -> CGRect? {
    guard let bounds = window[kCGWindowBounds as String] as? [String: Any] else { return nil }
    return CGRect(dictionaryRepresentation: bounds as CFDictionary)
}

@MainActor func panelWindow(_ pid: pid_t) -> [String: Any]? {
    windows(pid).first { window in
        guard let bounds = windowBounds(window) else { return false }
        return bounds.width >= 500 && bounds.height >= 190 && bounds.height < 420
    }
}

@MainActor @discardableResult func key(
    _ code: CGKeyCode, _ flags: CGEventFlags = [], sampleWhilePressed: (() throws -> Void)? = nil
) throws -> TimeInterval {
    guard CGPreflightPostEventAccess() else {
        throw VerificationFailure("真实 HID 投递未授权")
    }
    let source = CGEventSource(stateID: .privateState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
        throw VerificationFailure("无法构造真实键盘事件")
    }
    down.flags = flags
    up.flags = flags
    let postedAt = ProcessInfo.processInfo.systemUptime
    down.post(tap: .cghidEventTap)
    defer { up.post(tap: .cghidEventTap) }
    if let sampleWhilePressed {
        let releaseAt = postedAt + 0.018
        repeat {
            try sampleWhilePressed()
            let remaining = releaseAt - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            Thread.sleep(forTimeInterval: min(remaining, 0.002))
        } while true
    } else {
        Thread.sleep(forTimeInterval: 0.018)
    }
    return postedAt
}

@MainActor final class ForegroundTrace {
    private let target: pid_t
    private var observer: (any NSObjectProtocol)?
    private var changes: [String] = []

    init(target: pid_t) {
        self.target = target
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] message in
            MainActor.assumeIsolated {
                if let app = message.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   app.processIdentifier != target {
                    self?.changes.append("\(app.bundleIdentifier ?? "?")/\(app.processIdentifier)")
                }
            }
        }
    }

    func check() throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target, changes.isEmpty else {
            throw VerificationFailure("前景发生变化 target=\(target) changes=\(changes)")
        }
    }

    func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
}

@MainActor func openPanel(_ pid: pid_t, _ target: pid_t) throws -> Double {
    let trace = ForegroundTrace(target: target)
    defer { trace.stop() }
    try trace.check()
    guard panelWindow(pid) == nil else { throw VerificationFailure("面板起始状态应为关闭") }
    var firstVisible: TimeInterval?
    func sample() {
        if firstVisible == nil, panelWindow(pid) != nil {
            firstVisible = ProcessInfo.processInfo.systemUptime
        }
    }
    let posted = try key(CGKeyCode(kVK_ANSI_V), [.maskCommand, .maskShift], sampleWhilePressed: sample)
    guard try waitFor(2, {
        sample()
        try trace.check()
        return firstVisible != nil
    }), let firstVisible else {
        throw VerificationFailure("⇧⌘V 投递后 2 秒内未见 Plio 面板")
    }
    try trace.check()
    return (firstVisible - posted) * 1000
}

@MainActor final class ReceiverText: NSTextView {
    var record: ([String: Any]) -> Void = { _ in }

    override func keyDown(with event: NSEvent) {
        record(["event": "keyDown", "keyCode": event.keyCode, "flags": event.modifierFlags.rawValue])
        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        super.paste(sender)
        record(["event": "paste", "text": string,
                "attachment": textStorage.map { $0.length > 0 && $0.attribute(.attachment, at: 0, effectiveRange: nil) != nil } ?? false,
                "types": NSPasteboard.general.pasteboardItems?.first?.types.map(\.rawValue) ?? [],
                "bold": textStorage.flatMap { $0.length == 0 ? nil : $0.attribute(.font, at: $0.length - 1, effectiveRange: nil) as? NSFont }
                    .map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } ?? false])
    }
}

@MainActor final class DropView: NSView {
    var record: ([String: Any]) -> Void = { _ in }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let items = (sender.draggingPasteboard.pasteboardItems ?? []).map { item -> [String: Any] in
            var result: [String: Any] = ["types": item.types.map(\.rawValue)]
            if let text = item.string(forType: .string) { result["text"] = text }
            if let png = item.data(forType: .png) { result["pngBytes"] = png.base64EncodedString() }
            if let rawURL = item.string(forType: .fileURL), let url = URL(string: rawURL) {
                result["filePath"] = url.path
                result["fileBytes"] = (try? Data(contentsOf: url))?.base64EncodedString()
            }
            return result
        }
        record(["event": "drop", "items": items])
        return !items.isEmpty
    }
}

@MainActor final class Target: NSObject, NSApplicationDelegate {
    let directory: URL
    let name: String
    let text = ReceiverText(frame: .zero)
    var window: NSWindow?
    var timer: Timer?

    init(_ directory: URL, _ name: String) {
        self.directory = directory
        self.name = name
    }

    func append(_ value: [String: Any]) {
        var entry = value
        entry["app"] = name
        entry["pid"] = ProcessInfo.processInfo.processIdentifier
        entry["uptime"] = ProcessInfo.processInfo.systemUptime
        do {
            var data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            data.append(0x0A)
            let path = directory.appendingPathComponent("events.jsonl")
            if !FileManager.default.fileExists(atPath: path.path) {
                try Data().write(to: path)
            }
            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        } catch {
            fputs("无法记录目标 App 事件：\(error)\n", stderr)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let edit = NSMenuItem()
        let commands = NSMenu(title: "Edit")
        for (title, action, shortcut) in [
            ("Copy", #selector(NSText.copy(_:)), "c"),
            ("Paste", #selector(NSText.paste(_:)), "v")
        ] {
            commands.addItem(withTitle: title, action: action, keyEquivalent: shortcut)
        }
        menu.addItem(edit)
        menu.setSubmenu(commands, for: edit)
        NSApp.mainMenu = menu

        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let frame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(contentRect: NSRect(x: frame.midX - 220, y: frame.midY, width: 440, height: 220),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = name
        let content = NSView()
        let scroll = NSScrollView()
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        text.isRichText = true
        text.importsGraphics = true
        text.isEditable = true
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.frame = NSRect(x: 0, y: 0, width: 440, height: 156)
        text.record = { [weak self] in self?.append($0) }
        let drop = DropView()
        drop.registerForDraggedTypes([.string, .png, .fileURL])
        drop.wantsLayer = true
        drop.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        drop.record = { [weak self] in self?.append($0) }
        let label = NSTextField(labelWithString: "Text / Image / File drop target")
        let layout = NSStackView(views: [scroll, drop])
        layout.orientation = .vertical
        layout.alignment = .width
        layout.spacing = 4
        for view in [layout, label] { view.translatesAutoresizingMaskIntoConstraints = false }
        drop.addSubview(label)
        content.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            layout.topAnchor.constraint(equalTo: content.topAnchor),
            layout.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            drop.heightAnchor.constraint(equalToConstant: 60),
            label.centerXAnchor.constraint(equalTo: drop.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: drop.centerYAnchor)
        ])
        window.contentView = content
        self.window = window
        activate()
        append(["event": "ready", "bundle": Bundle.main.bundleIdentifier ?? "unknown"])
        timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.receiveCommand() }
        }
    }

    func activate() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(text)
    }

    func receiveCommand() {
        let path = directory.appendingPathComponent("command.json")
        guard let data = try? Data(contentsOf: path) else { return }
        do {
            try FileManager.default.removeItem(at: path)
            guard let command = try JSONSerialization.jsonObject(with: data) as? [String: String],
                  let action = command["action"], let id = command["id"] else {
                throw VerificationFailure("目标 App 收到无效指令")
            }
            activate()
            guard try waitFor(2, {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            }) else { throw VerificationFailure("目标 App 未能进入前台，当前为 \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown")") }
            let value = command["value"] ?? ""
            switch action {
            case "focus":
                text.string = ""
                text.setSelectedRange(NSRange(location: 0, length: 0))
                text.typingAttributes = [.font: NSFont.systemFont(ofSize: 13)]
            case "copy":
                text.textStorage?.setAttributedString(NSAttributedString(string: value, attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 18)
                ]))
                text.selectAll(nil)
                text.copy(nil)
            case "plain":
                try writeBoard([BoardItem(types: [NSPasteboard.PasteboardType.string.rawValue], data: [Data(value.utf8)])])
            case "image":
                let bytes = try Data(contentsOf: URL(fileURLWithPath: value))
                try writeBoard([BoardItem(types: [NSPasteboard.PasteboardType.png.rawValue], data: [bytes])])
            case "file":
                let url = URL(fileURLWithPath: value)
                try writeBoard([BoardItem(types: [NSPasteboard.PasteboardType.fileURL.rawValue], data: [Data(url.absoluteString.utf8)])])
            default:
                throw VerificationFailure("未知的目标 App 动作 \(action)")
            }
            append(["event": action, "id": id, "value": value])
        } catch {
            append(["event": "error", "message": String(describing: error)])
        }
    }
}

@MainActor func main() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else { throw VerificationFailure("缺少 Desktop 子命令") }
    switch command {
    case "gui-run":
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let report = URL(fileURLWithPath: args[2])
        var status: Int32 = 1
        defer { try? String(status).write(to: report, atomically: true, encoding: .utf8) }
        print("GUI driver AXIsProcessTrusted=\(AXIsProcessTrusted()) CGPreflightPostEventAccess=\(CGPreflightPostEventAccess())")
        if args[1] == "request" {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
            _ = CGRequestPostEventAccess()
            status = 0
        } else if args[1] == "doctor" {
            try doctor(nil)
            status = (AXIsProcessTrusted() && CGPreflightPostEventAccess()) ? 0 : 1
        } else {
            let repo = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            let process = Process()
            process.currentDirectoryURL = repo
            if args[1] == "gate" {
                process.executableURL = repo.appendingPathComponent("scripts/check.sh")
                process.arguments = ["--native-drop"]
            } else {
                guard ["capture", "paste", "fallback"].contains(args[1]) else { throw VerificationFailure("无效的桌面验收模式") }
                process.executableURL = repo.appendingPathComponent(".agents/skills/verify-plio/scripts/verify")
                process.arguments = [args[1]]
            }
            process.standardOutput = FileHandle.standardOutput
            process.standardError = FileHandle.standardError
            try process.run()
            process.waitUntilExit()
            status = process.terminationStatus
        }
    case "doctor":
        try doctor(args.count > 1 ? pid_t(args[1]) : nil)
    case "backup":
        let items = try snapshot()
        let data = try PropertyListEncoder().encode(items)
        try data.write(to: URL(fileURLWithPath: args[1]), options: .withoutOverwriting)
        print("已备份 \(items.count) 项、\(items.reduce(0) { $0 + $1.types.count }) 种表示")
    case "restore":
        let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let saved = try PropertyListDecoder().decode([BoardItem].self, from: data)
        let matching = (try? snapshot()) == saved
        if !matching { try writeBoard(saved) }
        guard try snapshot() == saved else { throw VerificationFailure("剪贴板恢复后内容、顺序或表示不一致") }
        print("clipboard_restored=true changed_during_run=\(!matching) item_count=\(saved.count)")
    case "board-types":
        print("changeCount=\(NSPasteboard.general.changeCount)")
        print("boardTypes=\(NSPasteboard.general.types?.map(\.rawValue) ?? [])")
        print((NSPasteboard.general.pasteboardItems ?? []).map { $0.types.map(\.rawValue) })
    case "launch-target", "launch-plio":
        let config = NSWorkspace.OpenConfiguration()
        config.activates = command == "launch-target"
        config.arguments = command == "launch-target" ? ["target", args[2], args[3]] : ["--data-dir", args[2]]
        config.environment = ["TMPDIR": ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()]
        var response: Result<NSRunningApplication, any Error>?
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: args[1]), configuration: config) { app, error in
            Task { @MainActor in
                if let app { response = .success(app) }
                else { response = .failure(error ?? VerificationFailure("目标 App 启动失败")) }
            }
        }
        guard try waitFor(8, { response != nil }), let response else {
            throw VerificationFailure("Launch Services 未报告目标 App PID")
        }
        print(try response.get().processIdentifier)
    case "target":
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        try pid.write(to: URL(fileURLWithPath: args[1]).appendingPathComponent("pid"), atomically: true, encoding: .utf8)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let target = Target(URL(fileURLWithPath: args[1]), args[2])
        app.delegate = target
        withExtendedLifetime(target) { app.run() }
    case "blank":
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.run()
    case "memory":
        guard let pid = pid_t(args[1]) else { throw VerificationFailure("PID 无效") }
        var usage = rusage_info_v0()
        let code = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        guard code == 0 else { throw VerificationFailure("proc_pid_rusage 失败 errno=\(errno)") }
        print(usage.ri_phys_footprint)
    case "ax", "point", "press", "increment":
        guard AXIsProcessTrusted(), let pid = pid_t(args[1]) else {
            throw VerificationFailure("无法读取应用的辅助功能树")
        }
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value
        }
        func point(_ element: AXUIElement) -> CGPoint? {
            guard let position = attribute(element, kAXPositionAttribute),
                  let size = attribute(element, kAXSizeAttribute),
                  CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var dimensions = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
                  dimensions.width > 0, dimensions.height > 0 else { return nil }
            return CGPoint(x: origin.x + dimensions.width / 2, y: origin.y + dimensions.height / 2)
        }
        var match: AXUIElement?
        var matchingRoleIndex = 0
        let expectedIndex = args.count > 3 && args[3].hasPrefix("@") ? Int(args[3].dropFirst()) : nil
        func visit(_ element: AXUIElement, depth: Int) {
            guard depth < 12, match == nil else { return }
            let fields = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute]
                .compactMap { attribute(element, $0) as? String }
            if fields.first == "AXMenuBarItem", fields.dropFirst().contains("Apple") { return }
            if command == "ax" {
                if !fields.isEmpty {
                    print(String(repeating: "  ", count: depth) + fields.joined(separator: " | "))
                }
            } else if fields.first == args[2] {
                if fields.dropFirst().contains(args[3]) || expectedIndex == matchingRoleIndex {
                    match = element
                    return
                }
                matchingRoleIndex += 1
            }
            for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        visit(AXUIElementCreateApplication(pid), depth: 0)
        if command != "ax" {
            guard let match else { throw VerificationFailure("缺少可访问性元素 \(args[2]) \(args[3])") }
            if command == "point" {
                guard var center = point(match) else { throw VerificationFailure("元素没有可点击区域") }
                // An AX node may exist while its panel or scroll view is moving.
                // Check the same node again before posting a real pointer event.
                for _ in 0..<12 {
                    Thread.sleep(forTimeInterval: 0.05)
                    guard let next = point(match) else { throw VerificationFailure("元素在定位时消失") }
                    if hypot(next.x - center.x, next.y - center.y) < 0.5 {
                        print("\(next.x) \(next.y)")
                        return
                    }
                    FileHandle.standardError.write(Data("moving \(args[2]) \(center) -> \(next)\n".utf8))
                    center = next
                }
                throw VerificationFailure("未能定位稳定的元素 \(args[2]) \(args[3])")
            } else {
                let action = command == "increment" ? kAXIncrementAction : kAXPressAction
                let result = AXUIElementPerformAction(match, action as CFString)
                guard result == .success else { throw VerificationFailure("原生 AXPress 返回 \(result.rawValue)") }
            }
        }
    case "windows":
        guard let pid = pid_t(args[1]) else { throw VerificationFailure("PID 无效") }
        let data = try JSONSerialization.data(withJSONObject: windows(pid), options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    case "input-select":
        let criteria = [kTISPropertyInputSourceID as String: args[1]]
        let list = TISCreateInputSourceList(criteria as CFDictionary, false).takeRetainedValue()
        guard CFArrayGetCount(list) == 1, let value = CFArrayGetValueAtIndex(list, 0) else {
            throw VerificationFailure("输入源未启用 \(args[1])")
        }
        let source = Unmanaged<TISInputSource>.fromOpaque(value).takeUnretainedValue()
        let status = TISSelectInputSource(source)
        guard status == noErr else { throw VerificationFailure("切换输入源失败 \(status)") }
    case "input-sources":
        func property(_ input: TISInputSource, _ key: CFString) -> String? {
            guard let raw = TISGetInputSourceProperty(input, key) else { return nil }
            return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        }
        if let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() {
            print("current=\(property(source, kTISPropertyInputSourceID) ?? "unknown")")
        }
        let enabled = TISCreateInputSourceList(nil, false).takeRetainedValue() as NSArray
        for item in enabled {
            let source = item as! TISInputSource
            if let id = property(source, kTISPropertyInputSourceID), let name = property(source, kTISPropertyLocalizedName) {
                print("\(id)\t\(name)")
            }
        }
    case "frontmost":
        let app = NSWorkspace.shared.frontmostApplication
        print("frontmost=\(app?.bundleIdentifier ?? "unknown") pid=\(app?.processIdentifier ?? 0)")
    case "visible":
        guard let pid = pid_t(args[1]), (panelWindow(pid) != nil) == (args[2] == "yes") else { exit(1) }
    case "show":
        guard let pid = pid_t(args[1]), let target = pid_t(args[2]) else { throw VerificationFailure("PID 无效") }
        let latency = try openPanel(pid, target)
        print(String(format: "panel_show_ms=%.3f target_frontmost_pid=%d", latency, target))
    case "key", "watch-key":
        guard let code = CGKeyCode(args[1]) else { throw VerificationFailure("键码无效") }
        let modifiers = Set(args.dropFirst(2))
        var flags: CGEventFlags = []
        if modifiers.contains("cmd") { flags.insert(.maskCommand) }
        if modifiers.contains("shift") { flags.insert(.maskShift) }
        if modifiers.contains("alt") { flags.insert(.maskAlternate) }
        if modifiers.contains("ctrl") { flags.insert(.maskControl) }
        let board = NSPasteboard.general
        var previous = board.changeCount
        if command == "watch-key" { print("before=\(previous)") }
        let sent = try key(code, flags)
        if command == "watch-key" {
            let end = sent + 0.85
            repeat {
                let version = board.changeCount
                if version != previous {
                    let types = board.types?.map(\.rawValue) ?? []
                    print(String(format: "%.3fms changeCount=%d", (ProcessInfo.processInfo.systemUptime - sent) * 1000, version), types)
                    previous = version
                }
                Thread.sleep(forTimeInterval: 0.002)
            } while ProcessInfo.processInfo.systemUptime < end
        }
    case "close-window":
        guard AXIsProcessTrusted(), let pid = pid_t(args[1]) else {
            throw VerificationFailure("无权关闭设置窗口")
        }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { throw VerificationFailure("找不到设置窗口") }
        for window in windows {
            var title: CFTypeRef?
            var button: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .success,
                  title as? String == args[2],
                  AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button) == .success,
                  let button, CFGetTypeID(button) == AXUIElementGetTypeID() else { continue }
            guard AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success else {
                throw VerificationFailure("未能关闭设置窗口")
            }
            return
        }
        throw VerificationFailure("未找到指定设置窗口的关闭按钮")
    case "click", "drag":
        guard CGPreflightPostEventAccess(), let x = Double(args[1]), let y = Double(args[2]) else {
            throw VerificationFailure("无法投递指针事件")
        }
        let start = CGPoint(x: x, y: y)
        let right = command == "click" && args.dropFirst(3).first == "right"
        func post(_ type: CGEventType, _ point: CGPoint, clicks: Int64 = 1) throws {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: right ? .right : .left) else {
                throw VerificationFailure("无法构造指针事件")
            }
            event.flags = []
            if command == "click", args.dropFirst(3).first == "cmd" { event.flags.insert(.maskCommand) }
            if command == "click", args.dropFirst(3).first == "shift" { event.flags.insert(.maskShift) }
            event.setIntegerValueField(.mouseEventClickState, value: clicks)
            event.post(tap: .cghidEventTap)
        }
        let original = CGEvent(source: nil)?.location
        defer { if let original { CGWarpMouseCursorPosition(original) } }
        CGWarpMouseCursorPosition(start)
        try post(.mouseMoved, start)
        Thread.sleep(forTimeInterval: 0.06)
        if let actual = CGEvent(source: nil)?.location, hypot(actual.x - x, actual.y - y) > 2 {
            throw VerificationFailure("指针未到达 \(start)，实际位置 \(actual)")
        }
        if command == "click" {
            let count = args.count > 3 && args[3] == "double" ? 2 : 1
            for clicks in 1...count {
                try post(right ? .rightMouseDown : .leftMouseDown, start, clicks: Int64(clicks))
                Thread.sleep(forTimeInterval: 0.035)
                try post(right ? .rightMouseUp : .leftMouseUp, start, clicks: Int64(clicks))
                Thread.sleep(forTimeInterval: 0.08)
            }
        } else {
            guard let endX = Double(args[3]), let endY = Double(args[4]) else { throw VerificationFailure("终点坐标无效") }
            try post(.leftMouseDown, start)
            Thread.sleep(forTimeInterval: 0.09)
            for step in 1...36 {
                let fraction = Double(step) / 36
                try post(.leftMouseDragged, CGPoint(x: x + (endX - x) * fraction, y: y + (endY - y) * fraction))
                Thread.sleep(forTimeInterval: 0.02)
            }
            try post(.leftMouseUp, CGPoint(x: endX, y: endY))
            // Let WindowServer finish the drop before restoring the pointer.
            Thread.sleep(forTimeInterval: 0.10)
        }
    default:
        throw VerificationFailure("未知 Desktop 子命令 \(command)")
    }
}

do {
    try MainActor.assumeIsolated { try main() }
} catch {
    fputs("\(error)\n", stderr)
    exit(1)
}
