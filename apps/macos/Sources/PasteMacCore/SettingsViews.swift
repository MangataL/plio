import AppKit
import PasteCoreBridge
import SwiftUI
import UniformTypeIdentifiers

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case shortcuts
    case privacy
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "通用"
        case .shortcuts: "快捷键"
        case .privacy: "隐私"
        case .permissions: "权限"
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape.fill"
        case .shortcuts: "command"
        case .privacy: "hand.raised.fill"
        case .permissions: "checkmark.shield.fill"
        }
    }
}

struct SettingsView: View {
    @Bindable var model: SettingsViewModel
    let historyAction: HistoryClearAction
    let authorize: () throws -> Void
    var updater: UpdateManager? = nil

    @State var selectedSection: SettingsSection = .general
    @State private var errorMessage: String?
    @State private var confirmClear = false
    @State private var recordingShortcut: GlobalShortcut?
    @State private var shortcutFeedback: ShortcutFeedback?
    @State private var feedbackResetTask: Task<Void, Never>?
    @State private var storageRefreshTask: Task<Void, Never>?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum ShortcutFeedback: Equatable {
        case success(String)
        case error(String)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
                .frame(width: 0.5)
                .ignoresSafeArea()
            detailPane
                .disabled(model.isSavingImageTextSearch)
        }
        .frame(width: 700, height: 520)
        .background(detailCanvasBackground)
        .alert(
            "无法应用设置",
            isPresented: .init(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("清空全部剪贴板历史？", isPresented: $confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空全部历史", role: .destructive) { historyAction.run() }
        } message: {
            Text(model.clearHistoryAlertMessage)
        }
        .task {
            await model.refreshStorageStats()
        }
        .onChange(of: selectedSection) {
            recordingShortcut = nil
            shortcutFeedback = nil
            if selectedSection == .general {
                scheduleStorageRefresh()
            }
        }
        .onChange(of: historyAction.isRunning) { wasRunning, isRunning in
            if wasRunning && !isRunning {
                scheduleStorageRefresh()
            }
        }
        .onDisappear {
            feedbackResetTask?.cancel()
            storageRefreshTask?.cancel()
            recordingShortcut = nil
        }
    }

    private func scheduleStorageRefresh() {
        storageRefreshTask?.cancel()
        storageRefreshTask = Task {
            await model.refreshStorageStats()
        }
    }

    private var detailCanvasBackground: Color {
        colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.965)
    }

    private var sidebarBackground: some View {
        Rectangle()
            .fill(.regularMaterial)
            .overlay(colorScheme == .dark ? Color.black.opacity(0.14) : Color.black.opacity(0.025))
            .ignoresSafeArea()
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 36)

            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                    .resizable()
                    .scaledToFit()
                    // The system icon includes transparent padding.
                    .frame(width: 36, height: 36)
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Plio")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("剪贴板偏好设置")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.07))
                .frame(height: 0.5)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)

            VStack(spacing: 3) {
                ForEach(SettingsSection.allCases) { section in
                    SidebarNavRow(
                        section: section,
                        isSelected: selectedSection == section,
                        trusted: model.trusted
                    ) {
                        selectedSection = section
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            HStack {
                Text("本地存储")
                Spacer()
                if let updater, let release = updater.availableRelease {
                    Button {
                        updater.onPresentUpdateWindow()
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                            Text("v\(release.version)")
                        }
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("有新版本 v\(release.version) 可用，点击查看更新")
                } else {
                    Text(appVersionLabel)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .frame(width: 196)
        .background(sidebarBackground)
    }

    private var appVersionLabel: String {
        if let version = Bundle.main.infoDictionary?["PlioVersion"] as? String, version != "0.0.0" {
            return "v\(version)"
        }
        return "macOS"
    }

    private var detailPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(selectedSection.title)
                    .font(.system(size: 18, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(.primary)
                    .padding(.top, 22)
                    .padding(.bottom, 2)

                switch selectedSection {
                case .general:
                    generalContent
                case .shortcuts:
                    shortcutsContent
                case .privacy:
                    privacyContent
                case .permissions:
                    permissionsContent
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 1. 通用

    private var generalContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroupCard(title: "登录与反馈") {
                SettingsRow(
                    title: "登录时打开",
                    subtitle: Bundle.main.bundleURL.pathExtension == "app"
                        ? "随 macOS 启动并在菜单栏静默运行"
                        : "从 Plio.app 启动后可设置开机自启"
                ) {
                    Toggle("", isOn: binding(\.launchAtLogin, model.setLogin))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(Bundle.main.bundleURL.pathExtension != "app")
                        .accessibilityLabel("登录时打开")
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "提示音",
                    subtitle: "复制或粘贴内容时播放轻柔提示音"
                ) {
                    Toggle("", isOn: binding(\.soundEnabled) { try model.save(.init(soundEnabled: $0)) })
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("提示音")
                }
            }

            SettingsGroupCard(title: "粘贴方式") {
                SettingsRow(
                    title: "选中卡片后",
                    subtitle: model.settings.pasteMode == .pasteToActiveApp
                        ? "自动将内容粘贴到当前活跃应用"
                        : "仅将内容复制到系统剪贴板，不自动粘贴"
                ) {
                    Picker(
                        "选中卡片后",
                        selection: binding(\.pasteMode) { mode in
                            if mode == .pasteToActiveApp { model.refreshPermission() }
                            try model.save(.init(pasteMode: mode))
                        }
                    ) {
                        Text("粘贴到当前应用").tag(PasteMode.pasteToActiveApp)
                        Text("复制到剪贴板").tag(PasteMode.copyToClipboard)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 212)
                }

                if model.settings.pasteMode == .pasteToActiveApp && !model.trusted {
                    HStack {
                        Label("需要辅助功能权限", systemImage: "hand.raised")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("去授权…") { attempt(authorize) }
                            .buttonStyle(.link)
                    }
                    .font(.callout)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "始终以纯文本粘贴",
                    subtitle: "粘贴富文本或链接时默认去除格式"
                ) {
                    Toggle(
                        "",
                        isOn: binding(\.alwaysPastePlainText) { try model.save(.init(alwaysPastePlainText: $0)) }
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("始终以纯文本粘贴")
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "加入 Plio Stack 后保持历史面板打开",
                    subtitle: "自动选中下一张卡片，方便连续加入"
                ) {
                    Toggle("", isOn: binding(\.keepPanelOpenAfterAddingToStack) {
                        try model.save(.init(keepPanelOpenAfterAddingToStack: $0))
                    })
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("加入 Plio Stack 后保持历史面板打开")
                }
            }

            SettingsGroupCard(title: "历史记录") {
                RetentionSlider(policy: binding(\.retentionPolicy) {
                    try model.save(.init(retentionPolicy: $0))
                })

                SettingsRowDivider()

                SettingsRow(
                    title: "单条体积上限",
                    subtitle: "超过上限的大图片或长文本将被跳过"
                ) {
                    Picker(
                        "单条体积上限",
                        selection: binding(\.maxItemBytes) { try model.save(.init(maxItemBytes: $0)) }
                    ) {
                        ForEach([10, 25, 50, 100], id: \.self) { mb in
                            Text("\(mb) MB").tag(UInt64(mb) * 1024 * 1024)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 118)
                }

                SettingsRowDivider()

                let clearDisabled = historyAction.isRunning || model.isHistoryEmpty
                SettingsRow(
                    title: "清空历史记录",
                    subtitle: model.clearHistorySubtitle
                ) {
                    Button(role: .destructive) {
                        confirmClear = true
                    } label: {
                        Text("清空全部历史…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(clearDisabled ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.red))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                clearDisabled
                                    ? Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)
                                    : Color.red.opacity(colorScheme == .dark ? 0.18 : 0.10),
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(
                                        clearDisabled
                                            ? Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08)
                                            : Color.red.opacity(0.24),
                                        lineWidth: 0.5
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(clearDisabled)
                }
            }

            if let updater {
                updateGroupCard(updater: updater)
            }
        }
    }

    @ViewBuilder
    private func updateGroupCard(updater: UpdateManager) -> some View {
        SettingsGroupCard(title: "软件更新") {
            SettingsRow(
                title: "自动检查正式版更新",
                subtitle: "定期检查是否有新正式版，发现后在菜单栏与设置中提示"
            ) {
                Toggle("", isOn: binding(\.autoCheckUpdates) {
                    try model.save(.init(autoCheckUpdates: $0))
                })
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel("自动检查正式版更新")
            }

            SettingsRowDivider()

            SettingsRow(
                title: updater.currentVersion == "0.0.0" ? "当前版本：开发版" : "当前版本：v\(updater.currentVersion)",
                subtitle: updateStatusSubtitle(for: updater)
            ) {
                if updater.availableRelease != nil {
                    Button("查看更新…") {
                        updater.onPresentUpdateWindow()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                } else if case .checking = updater.state {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("检查更新") {
                        updater.checkNow(interactive: true)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func updateStatusSubtitle(for updater: UpdateManager) -> String {
        switch updater.state {
        case .checking:
            return "正在检查正式版更新…"
        case .upToDate:
            return "当前已是最新正式版"
        case let .available(release):
            return "发现新版本 v\(release.version)，点击查看更新并安装"
        case let .downloading(release, downloaded, total):
            let got = SettingsViewModel.formattedStorageSize(downloaded)
            let all = SettingsViewModel.formattedStorageSize(total)
            return "正在下载 v\(release.version)（\(got) / \(all)）…"
        case let .installing(release):
            return "正在准备安装 v\(release.version)…"
        case let .failed(_, message):
            return message
        case .idle:
            if let release = updater.availableRelease {
                return "发现新版本 v\(release.version)，点击查看更新并安装"
            }
            return "仅检查正式版发布，不上报设备信息"
        }
    }

    // MARK: - 2. 快捷键

    private func saveShortcut(_ value: String?, for action: GlobalShortcut) {
        recordingShortcut = nil
        do {
            try model.setShortcut(value, for: action)
            let keys = model.tokens(for: action).joined()
            let result = value == nil ? "已恢复默认快捷键" : "已更新快捷键"
            setTransientFeedback(.success("\(result) \(keys)"), autoClear: true)
        } catch {
            setTransientFeedback(.error(PresentationError(error, during: .shortcut).message), autoClear: false)
        }
    }

    private var stackShortcutHint: String {
        let batch = GlobalShortcut.allowsStackPasteAll(in: model.settings) ? "，⌃⌥⌘V 全部粘贴" : ""
        return "面板内加入选中卡片，面板外启动、暂停或继续。⌘V 逐条粘贴\(batch)"
    }

    private func shortcutRow(_ action: GlobalShortcut) -> some View {
        SettingsRow(
            title: action.title,
            subtitle: action == .history ? "在任意应用中呼出剪贴板历史面板" : stackShortcutHint
        ) {
            HStack(spacing: 6) {
                ShortcutKeycapRecorder(
                    title: action == .history ? "录制全局呼出快捷键" : "录制 Plio Stack 快捷键",
                    tokens: model.tokens(for: action),
                    isRecording: Binding(get: { recordingShortcut == action }, set: { enabled in
                        if enabled { recordingShortcut = action }
                        else if recordingShortcut == action { recordingShortcut = nil }
                    }),
                    hasError: isErrorFeedback,
                    onReject: {
                        setTransientFeedback(.error("须包含 ⌘、⌃ 或 ⌥，请重新录制"), autoClear: false)
                    },
                    onRecord: { saveShortcut($0, for: action) }
                )
                if !model.isDefault(action) {
                    Button { saveShortcut(nil, for: action) } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(controlSurfaceColor, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(controlBorderColor, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .help("恢复默认快捷键 (\(action.defaultValue))")
                    .accessibilityLabel("恢复\(action.title)默认快捷键")
                }
            }
        }
    }

    private var shortcutsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroupCard(title: "全局唤起") {
                VStack(alignment: .leading, spacing: 0) {
                    shortcutRow(.history)
                    SettingsRowDivider()
                    shortcutRow(.stack)

                    if let feedback = activeShortcutFeedback {
                        HStack(spacing: 6) {
                            Image(systemName: feedback.iconName)
                                .font(.system(size: 11, weight: .semibold))
                            Text(feedback.text)
                                .font(.system(size: 11.5))
                        }
                        .foregroundStyle(feedback.color)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                    }
                }
            }

            SettingsGroupCard(title: "面板内粘贴") {
                SettingsRow(
                    title: "快速粘贴",
                    subtitle: "按住控制键并按数字键 1…9 快速粘贴前 9 条记录"
                ) {
                    HStack(spacing: 6) {
                        Picker(
                            "快速粘贴控制键",
                            selection: binding(\.quickPasteModifier) { try model.save(.init(quickPasteModifier: $0)) }
                        ) {
                            ForEach(QuickPasteModifier.allOptions, id: \.self) { option in
                                Text(option.displayName).tag(option)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 116)

                        Text("+")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)

                        KeycapChip(label: "1…9")
                    }
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "纯文本模式",
                    subtitle: "按住所选修饰键，再按回车或双击卡片以纯文本粘贴"
                ) {
                    Picker("纯文本模式控制键",
                           selection: binding(\.plainTextKey) { try model.save(.init(plainTextKey: $0)) }) {
                        ForEach(PlainTextModifier.allOptions, id: \.self) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 116)
                }
            }
        }
    }

    private var isErrorFeedback: Bool {
        if case .error = shortcutFeedback { return true }
        return false
    }

    private var activeShortcutFeedback: (iconName: String, text: String, color: Color)? {
        if let shortcutFeedback {
            switch shortcutFeedback {
            case let .success(text): return ("checkmark.circle.fill", text, .green)
            case let .error(text): return ("exclamationmark.circle.fill", text, .red)
            }
        }
        if recordingShortcut != nil {
            return ("keyboard", "须包含 ⌘、⌃ 或 ⌥，按 Esc 取消", .secondary)
        }
        if let warning = model.shortcutWarning { return ("exclamationmark.circle", warning, .orange) }
        return nil
    }

    private func setTransientFeedback(_ feedback: ShortcutFeedback, autoClear: Bool) {
        feedbackResetTask?.cancel()
        shortcutFeedback = feedback
        guard autoClear else { return }
        feedbackResetTask = Task {
            do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
            if shortcutFeedback == feedback {
                shortcutFeedback = nil
            }
        }
    }

    // MARK: - 3. 隐私

    private var privacyContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            SettingsGroupCard(title: "采集与展示") {
                SettingsRow(
                    title: "忽略机密内容",
                    subtitle: "跳过密码管理器或系统标记为机密的剪贴板内容"
                ) {
                    Toggle("", isOn: binding(\.ignoreConcealed) { try model.save(.init(ignoreConcealed: $0)) })
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("忽略机密内容")
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "忽略临时内容",
                    subtitle: "不保留其他 App 生成的临时数据"
                ) {
                    Toggle("", isOn: binding(\.ignoreTransient) { try model.save(.init(ignoreTransient: $0)) })
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("忽略临时内容")
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "在屏幕共享期间显示",
                    subtitle: "关闭后，在会议共享屏幕或系统录屏中自动隐藏剪贴板面板"
                ) {
                    Toggle(
                        "",
                        isOn: binding(\.showDuringScreenSharing) {
                            try model.save(.init(showDuringScreenSharing: $0))
                        }
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("在屏幕共享期间显示")
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "搜索图片中的文字",
                    subtitle: model.imageTextSearchSubtitle
                ) {
                    Toggle("搜索图片中的文字", isOn: Binding(
                        get: { model.settings.imageTextSearch },
                        set: { enabled in
                            Task {
                                do { try await model.setImageTextSearch(enabled) }
                                catch is CancellationError { return }
                                catch { errorMessage = PresentationError(error, during: .imageSearch).message }
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel("搜索图片中的文字")
                }

                SettingsRowDivider()

                SettingsRow(
                    title: "生成链接预览",
                    subtitle: "联网获取复制链接的网页标题、站点图标和预览图"
                ) {
                    Toggle("", isOn: binding(\.linkPreviews) { try model.save(.init(linkPreviews: $0)) })
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("生成链接预览")
                }
            }

            SettingsGroupCard(title: "忽略的应用程序") {
                if model.settings.ignoredApps.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 18, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("未忽略任何应用程序")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("点击右上角「选择 App…」添加不希望被记录的应用")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                    .padding(.horizontal, 16)
                } else {
                    ForEach(Array(model.settings.ignoredApps.enumerated()), id: \.element) { index, id in
                        if index > 0 { SettingsRowDivider() }
                        let info = model.ignoredAppDisplay(for: id)
                        IgnoredAppRow(info: info) {
                            attempt { try model.removeIgnoredApp(id) }
                        }
                    }
                }
            } headerTrailing: {
                Button(action: chooseApp) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("选择 App…")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - 4. 权限

    private var permissionsContent: some View {
        SettingsGroupCard(title: nil) {
            SettingsRow(
                title: "辅助功能",
                subtitle: "用于将选中的历史记录自动粘贴到当前应用"
            ) {
                if model.trusted {
                    Label("已授权", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Button("授权…") { attempt(authorize) }
                        .buttonStyle(.glassProminent)
                        .accessibilityHint("辅助功能未授权")
                }
            }

            if !model.trusted {
                SettingsRowDivider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("授权步骤")
                        .font(.callout.weight(.medium))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. 点击上方「授权…」打开系统设置。")
                        Text("2. 点击列表左下角「+」，选择 Plio.app；若提示选择权限范围，选择「覆盖系统保护」。")
                        Text("3. 在弹出的确认页中，将所有项目右侧的「好」全部点完，再点击左下角「允许系统与 App 保护覆盖」。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Text("Plio 仅使用此权限向当前应用发送 ⌘V 完成自动粘贴，不会访问照片、信息或浏览记录。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: - Helpers

    private var controlSurfaceColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.white
    }

    private var controlBorderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.13)
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() }
        catch { errorMessage = PresentationError(error, during: .saveSettings).message }
    }

    private func binding<T>(
        _ key: KeyPath<PasteCoreBridge.Settings, T>, _ set: @escaping (T) throws -> Void
    ) -> Binding<T> {
        Binding(get: { model.settings[keyPath: key] }, set: { value in attempt { try set(value) } })
    }

    private func chooseApp() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowsMultipleSelection = true
        if picker.runModal() == .OK {
            picker.urls.forEach { url in
                attempt {
                    try model.addIgnoredApp(Bundle(url: url)?.bundleIdentifier ?? "")
                }
            }
        }
    }
}

extension View {
    func selectableRowBackground(_ color: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return background(color, in: shape).contentShape(shape)
    }
}

// MARK: - Sidebar Navigation Row

private struct SidebarNavRow: View {
    let section: SettingsSection
    let isSelected: Bool
    let trusted: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var badgeSymbol: String {
        section == .permissions && !trusted ? "exclamationmark.shield.fill" : section.symbolName
    }

    private var badgeGradient: [Color] {
        switch section {
        case .general: [Color(red: 0.44, green: 0.49, blue: 0.56), Color(red: 0.31, green: 0.36, blue: 0.43)]
        case .shortcuts: [Color(red: 0.25, green: 0.56, blue: 0.98), Color(red: 0.13, green: 0.40, blue: 0.88)]
        case .privacy: [Color(red: 0.44, green: 0.42, blue: 0.95), Color(red: 0.32, green: 0.29, blue: 0.86)]
        case .permissions:
            trusted
                ? [Color(red: 0.14, green: 0.76, blue: 0.44), Color(red: 0.06, green: 0.60, blue: 0.34)]
                : [Color(red: 0.96, green: 0.62, blue: 0.08), Color(red: 0.86, green: 0.47, blue: 0.04)]
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isSelected
                            ? AnyShapeStyle(Color.white.opacity(0.24))
                            : AnyShapeStyle(LinearGradient(colors: badgeGradient, startPoint: .top, endPoint: .bottom))
                    )
                    .frame(width: 22, height: 22)
                    .overlay {
                        Image(systemName: badgeSymbol)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                Text(section.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .white : .primary)

                Spacer()

                if section == .permissions {
                    Circle()
                        .fill(trusted ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                        .overlay {
                            if isSelected {
                                Circle().strokeBorder(Color.white.opacity(0.8), lineWidth: 1.2)
                            }
                        }
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .selectableRowBackground(rowBackground)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private var rowBackground: Color {
        if isSelected { return Color.accentColor }
        if isHovered { return Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05) }
        return .clear
    }
}

// MARK: - Grouped Card & Row Primitives

private struct SettingsGroupCard<Content: View, HeaderTrailing: View>: View {
    let title: String?
    @ViewBuilder let content: Content
    @ViewBuilder let headerTrailing: HeaderTrailing

    @Environment(\.colorScheme) private var colorScheme

    init(
        title: String?,
        @ViewBuilder content: () -> Content,
        @ViewBuilder headerTrailing: () -> HeaderTrailing = { EmptyView() }
    ) {
        self.title = title
        self.content = content()
        self.headerTrailing = headerTrailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                HStack(alignment: .center) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    headerTrailing
                }
                .padding(.horizontal, 4)
            }

            VStack(spacing: 0) {
                content
            }
            .background(
                colorScheme == .dark ? Color.white.opacity(0.055) : Color.white.opacity(0.88),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07),
                        lineWidth: 0.5
                    )
            )
            .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.03), radius: 2, y: 1)
        }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let control: Control

    init(title: String, subtitle: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.subtitle = subtitle
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }
}

private struct SettingsRowDivider: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.065))
            .frame(height: 0.5)
    }
}

// MARK: - Inline Keycap Shortcut Recorder

private struct ShortcutKeycapRecorder: View {
    let title: String
    let tokens: [String]
    @Binding var isRecording: Bool
    let hasError: Bool
    let onReject: () -> Void
    let onRecord: (String) -> Void

    @State private var isHovered = false
    @State private var isFocused = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                    KeycapChip(label: token)
                }
            }
            Image(systemName: "pencil")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .opacity(isRecording ? 0 : 1)
        .padding(.horizontal, 9)
        .frame(minWidth: 116, minHeight: 30, maxHeight: 30)
        .background(Color.primary.opacity(isRecording ? 0.10 : isHovered ? 0.07 : 0.035),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(borderColor, lineWidth: isFocused || isRecording || hasError ? 1 : 0.5)
        }
        .overlay {
            if isRecording {
                Label("按下组合键…", systemImage: "keyboard")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
            }
        }
        .accessibilityHidden(true)
        .overlay {
            ShortcutRecorder(
                isRecording: isRecording,
                shortcutLabel: tokens.joined(),
                title: title,
                onRecordingChanged: { isRecording = $0 },
                onFocusChanged: { isFocused = $0 },
                reject: onReject,
                record: onRecord
            )
        }
        .fixedSize()
        .onHover { isHovered = $0 }
    }

    private var borderColor: Color {
        if hasError { return .red.opacity(0.75) }
        if isRecording || isFocused { return .primary.opacity(contrast == .increased ? 0.85 : 0.42) }
        return .primary.opacity(isHovered ? 0.24 : 0.13)
    }
}

private struct KeycapChip: View {
    let label: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(label)
            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
            .padding(.horizontal, 6)
            .frame(minWidth: 21, minHeight: 20, maxHeight: 20)
            .background(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.15), Color.white.opacity(0.08)]
                        : [Color.white, Color(white: 0.94)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.14), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 0.5, y: 1)
    }
}

// MARK: - Ignored App Row

private struct IgnoredAppRow: View {
    let info: IgnoredAppDisplay
    let onRemove: () -> Void

    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            if let icon = info.icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.secondary.opacity(0.16))
                    .frame(width: 26, height: 26)
                    .overlay {
                        Image(systemName: "app.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
            }

            Text(info.displayName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isHovered ? Color.red : Color.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        isHovered ? Color.red.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .help("移除 \(info.displayName)")
            .accessibilityLabel("移除 \(info.displayName)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(isHovered ? Color.primary.opacity(colorScheme == .dark ? 0.04 : 0.025) : .clear)
        .onHover { isHovered = $0 }
    }
}

enum RetentionSliderScale {
    struct Stop {
        let days: UInt16
        let position: Double
        let label: String
    }

    static let forever: UInt16 = 366
    private static let sections: [(mark: String, unit: String, daysPerStep: UInt16, steps: Int)] = [
        ("天", "天", 1, 6),
        ("周", "周", 7, 4),
        ("月", "个月", 30, 11),
        ("年", "年", 365, 1),
        ("永久", "", forever, 1)
    ]
    static let marks = sections.map { $0.mark }
    static let end = Double(marks.count - 1)
    static let stops = sections.enumerated().flatMap { index, section in
        (1...section.steps).map { count in
            Stop(
                days: UInt16(count) * section.daysPerStep,
                position: Double(index) + Double(count - 1) / Double(section.steps),
                label: section.unit.isEmpty ? section.mark : "\(count) \(section.unit)"
            )
        }
    }

    static func stop(for days: UInt16) -> Stop {
        stops.last { $0.days <= days } ?? stops[0]
    }

    static func stop(at position: Double) -> Stop {
        stops.min { abs($0.position - position) < abs($1.position - position) } ?? stops[0]
    }
}

private struct RetentionSlider: View {
    @Binding var policy: RetentionPolicy
    @State private var draftStop: RetentionSliderScale.Stop?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var savedDays: UInt16 {
        switch policy {
        case .hours24: 1
        case .days7: 7
        case .days30: 30
        case .days365: 365
        case .customDays(let days): days
        case .forever: RetentionSliderScale.forever
        }
    }

    private var savedStop: RetentionSliderScale.Stop {
        RetentionSliderScale.stop(for: savedDays)
    }

    private var position: Binding<Double> {
        Binding(
            get: { (draftStop ?? savedStop).position },
            set: { value in
                let stop = RetentionSliderScale.stop(at: value)
                if draftStop != nil {
                    draftStop = stop
                } else {
                    save(stop.days)
                }
            }
        )
    }

    var body: some View {
        let stop = draftStop ?? savedStop
        let isEditing = draftStop != nil
        let labelAnimation: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.12)

        VStack(spacing: 5) {
            HStack {
                Text("保留时长")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Text(savedStop.label)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .opacity(isEditing ? 0 : 1)
                    .animation(labelAnimation, value: isEditing)
            }
            .accessibilityHidden(true)

            Slider(value: position, in: 0...RetentionSliderScale.end, onEditingChanged: edit)
            .focusable()
            .focused($focused)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                adjust(forward: press.key == .rightArrow || press.key == .upArrow)
                return .handled
            }
            .accessibilityLabel("保留时长")
            .accessibilityValue(stop.label)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjust(forward: true)
                case .decrement: adjust(forward: false)
                @unknown default: break
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .glassEffect(.regular, in: .capsule)

            HStack(spacing: 0) {
                ForEach(RetentionSliderScale.marks.indices, id: \.self) { i in
                    if i > 0 { Spacer(minLength: 0) }
                    VStack(spacing: 3) {
                        Circle()
                            .fill(.tertiary)
                            .frame(width: 3, height: 3)
                        Text(RetentionSliderScale.marks[i])
                            .foregroundStyle(stop.position == Double(i) ? .primary : .secondary)
                            .opacity(isEditing ? 0 : 1)
                    }
                    .frame(width: 26)
                }
            }
            .overlay(alignment: .bottom) {
                Text(stop.label)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .opacity(isEditing ? 1 : 0)
            }
            .font(.caption)
            .padding(.horizontal, 3)
            .animation(labelAnimation, value: isEditing)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func edit(_ editing: Bool) {
        if editing {
            draftStop = savedStop
        } else if let draftStop {
            self.draftStop = nil
            save(draftStop.days)
            focused = true
        }
    }

    private func adjust(forward: Bool) {
        let stop = forward
            ? RetentionSliderScale.stops.first { $0.days > savedDays }
            : RetentionSliderScale.stops.last { $0.days < savedDays }
        if let stop { save(stop.days) }
    }

    private func save(_ days: UInt16) {
        guard days != savedDays else { return }
        policy = days == RetentionSliderScale.forever ? .forever : .customDays(days: days)
    }
}
