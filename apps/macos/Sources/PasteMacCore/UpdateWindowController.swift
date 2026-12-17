import AppKit
import PasteCoreBridge
import SwiftUI

struct UpdateDialogView: View {
    @Bindable var updater: UpdateManager
    let close: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            notesBox
            statusNotice
            footer
        }
        .padding(22)
        .frame(width: 470, height: 390)
        .background(colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.965))
    }

    private var release: UpdateRelease? { updater.currentRelease }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(release.map { "发现新版本 Plio v\($0.version)" } ?? "软件更新")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)

                if let release {
                    let current = updater.currentVersion == "0.0.0" ? "开发版" : "v\(updater.currentVersion)"
                    let size = SettingsViewModel.formattedStorageSize(release.assetSize)
                    Text("当前版本 \(current) · 更新包 \(size)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private var notesBox: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                let notes = release?.notes.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if notes.isEmpty {
                    Text("此版本包含体验改进与问题修复。")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(notes.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                        noteLine(line)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.05) : Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func noteLine(_ raw: String) -> some View {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            Color.clear.frame(height: 2)
        } else if trimmed.hasPrefix("### ") {
            Text(String(trimmed.dropFirst(4)))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.top, 4)
        } else if trimmed.hasPrefix("## ") {
            Text(String(trimmed.dropFirst(3)))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.top, 4)
        } else if trimmed.hasPrefix("- ") {
            HStack(alignment: .top, spacing: 6) {
                Text("•")
                    .foregroundStyle(.secondary)
                Text(localizedMarkdown(String(trimmed.dropFirst(2))))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(localizedMarkdown(trimmed))
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func localizedMarkdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }

    @ViewBuilder
    private var statusNotice: some View {
        switch updater.state {
        case let .downloading(_, downloaded, total):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: total > 0 ? Double(downloaded) / Double(total) : 0)
                    .progressViewStyle(.linear)
                HStack {
                    Text("正在下载更新…")
                    Spacer()
                    Text("\(SettingsViewModel.formattedStorageSize(downloaded)) / \(SettingsViewModel.formattedStorageSize(total))")
                        .monospacedDigit()
                }
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在校验并安装更新，完成后将自动重启 Plio…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        case let .failed(_, message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)
        default:
            if case let .manualOnly(reason) = updater.eligibility {
                Label(reason, systemImage: "info.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            switch updater.state {
            case .downloading:
                Spacer()
                Button("取消下载") { updater.cancelDownload() }
            case .installing:
                Spacer()
                Button("正在安装…") {}
                    .disabled(true)
            default:
                Button("跳过此版本") {
                    updater.skipCurrentUpdate()
                    close()
                }
                .disabled(release == nil)

                Button("查看发布页") {
                    updater.openReleasePage()
                }
                .buttonStyle(.link)
                .disabled(release == nil)

                Spacer()

                Button("稍后") { close() }
                    .keyboardShortcut(.cancelAction)

                if updater.eligibility == .canInstallInPlace {
                    Button("下载并安装") { updater.downloadAndInstall() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(release == nil)
                } else {
                    Button("前往下载页") {
                        updater.openReleasePage()
                        close()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(release == nil)
                }
            }
        }
    }
}

@MainActor
final class UpdateWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let updater: UpdateManager

    init(updater: UpdateManager) {
        self.updater = updater
        window = NSWindow()
        super.init()
        window.contentViewController = NSHostingController(rootView: UpdateDialogView(updater: updater) { [weak self] in
            self?.close()
        })
        window.delegate = self
        window.title = "软件更新"
        window.styleMask = [.titled, .closable]
        if let closeButton = window.standardWindowButton(.closeButton) {
            closeButton.keyEquivalent = "w"
            closeButton.keyEquivalentModifierMask = .command
        }
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.setContentSize(NSSize(width: 470, height: 390))
        window.center()
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if case .installing = updater.state { return false }
        return true
    }
}
