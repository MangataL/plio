import AppKit
import Foundation
import OSLog
import PasteCoreBridge

enum UpdateInstallEligibility: Equatable, Sendable {
    case canInstallInPlace
    case manualOnly(reason: String)

    static func evaluate(bundleURL: URL) -> Self {
        guard bundleURL.pathExtension == "app" else {
            return .manualOnly(reason: "当前并非从 Plio.app 运行，暂不支持自动安装，请前往发布页手动下载。")
        }
        let path = bundleURL.path
        if path.contains("/AppTranslocation/") {
            return .manualOnly(reason: "Plio 当前在系统临时隔离路径中运行。请先将其拖入「应用程序」文件夹后再使用自动安装。")
        }
        if let values = try? bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true {
            return .manualOnly(reason: "Plio 当前位于只读磁盘映像中。请先将其拖入「应用程序」文件夹后再使用自动安装。")
        }
        let parent = bundleURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            return .manualOnly(reason: "当前应用所在目录没有写入权限，请前往发布页手动下载并替换。")
        }
        return .canInstallInPlace
    }
}

enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available(UpdateRelease)
    case downloading(UpdateRelease, downloaded: UInt64, total: UInt64)
    case installing(UpdateRelease)
    case failed(UpdateRelease?, String)
}

protocol UpdateBackend: Sendable {
    func checkForUpdate(currentVersion: String, manifestURL: String?) async throws -> UpdateCheckResult
    func downloadUpdate(
        release: UpdateRelease,
        destination: URL,
        cancellation: UpdateCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> URL
}

private final class ProgressBridge: UpdateDownloadObserver, Sendable {
    private let handler: @Sendable (UInt64, UInt64) -> Void
    init(_ handler: @escaping @Sendable (UInt64, UInt64) -> Void) { self.handler = handler }
    func onProgress(downloadedBytes: UInt64, totalBytes: UInt64) {
        handler(downloadedBytes, totalBytes)
    }
}

struct PasteUpdateBackend: UpdateBackend {
    @concurrent
    func checkForUpdate(currentVersion: String, manifestURL: String?) async throws -> UpdateCheckResult {
        try PasteCoreBridge.checkForUpdate(
            currentVersion: currentVersion,
            platform: .macosArm64,
            manifestUrl: manifestURL
        )
    }

    @concurrent
    func downloadUpdate(
        release: UpdateRelease,
        destination: URL,
        cancellation: UpdateCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> URL {
        let saved = try PasteCoreBridge.downloadUpdate(
            release: release,
            destinationPath: destination.path,
            cancellation: cancellation,
            observer: ProgressBridge(onProgress)
        )
        return URL(fileURLWithPath: saved)
    }
}

enum MacAppInstallError: LocalizedError {
    case unpackFailed
    case missingAppBundle
    case invalidBundleIdentifier
    case versionMismatch(expected: String, actual: String?)
    case invalidCodeSignature
    case helperLaunchFailed

    var errorDescription: String? {
        switch self {
        case .unpackFailed: "无法解压更新包，请重试或手动下载。"
        case .missingAppBundle: "更新包内未找到 Plio.app，已取消安装。"
        case .invalidBundleIdentifier: "更新包的应用标识不匹配，已取消安装。"
        case let .versionMismatch(expected, actual):
            "更新包版本（\(actual ?? "未知")）与目标版本（\(expected)）不一致，已取消安装。"
        case .invalidCodeSignature: "更新包签名完整性校验失败，已取消安装。"
        case .helperLaunchFailed: "无法启动安装程序，请重试或前往发布页手动更新。"
        }
    }
}

struct StagedMacApp: Sendable {
    let stageDir: URL
    let appURL: URL
}

struct MacAppInstaller: Sendable {
    static let expectedBundleID = "io.github.mangatal.plio"

    static func prepareStagedApp(
        zipURL: URL,
        expectedVersion: String,
        targetAppURL: URL
    ) throws -> StagedMacApp {
        let fm = FileManager.default
        let parent = targetAppURL.deletingLastPathComponent()
        let stageDir = parent.appendingPathComponent(".Plio-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        var keepStage = false
        defer {
            if !keepStage { try? fm.removeItem(at: stageDir) }
        }

        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipURL.path, stageDir.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else {
            throw MacAppInstallError.unpackFailed
        }

        let stagedApp = stageDir.appendingPathComponent("Plio.app", isDirectory: true)
        guard fm.fileExists(atPath: stagedApp.path) else {
            throw MacAppInstallError.missingAppBundle
        }

        let plistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
        guard let plist = NSDictionary(contentsOf: plistURL) else {
            throw MacAppInstallError.missingAppBundle
        }
        guard (plist["CFBundleIdentifier"] as? String) == expectedBundleID else {
            throw MacAppInstallError.invalidBundleIdentifier
        }
        let actualVersion = plist["PlioVersion"] as? String
        guard actualVersion == expectedVersion else {
            throw MacAppInstallError.versionMismatch(expected: expectedVersion, actual: actualVersion)
        }

        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--strict", stagedApp.path]
        verify.standardOutput = FileHandle.nullDevice
        verify.standardError = FileHandle.nullDevice
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else {
            throw MacAppInstallError.invalidCodeSignature
        }

        // The archive was downloaded and verified by Plio itself; strip quarantine if set.
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", stagedApp.path]
        xattr.standardOutput = FileHandle.nullDevice
        xattr.standardError = FileHandle.nullDevice
        try? xattr.run()
        xattr.waitUntilExit()

        keepStage = true
        return StagedMacApp(stageDir: stageDir, appURL: stagedApp)
    }

    static func dataDirArgument(from arguments: [String]) -> String? {
        guard let idx = arguments.firstIndex(of: "--data-dir"), idx + 1 < arguments.count else {
            return nil
        }
        let value = arguments[idx + 1]
        return value.isEmpty ? nil : value
    }

    static func launchReplaceHelper(
        currentPID: Int32,
        staged: StagedMacApp,
        targetAppURL: URL,
        zipURL: URL,
        dataDirArg: String?
    ) throws {
        let script = """
        trap '' HUP
        pid="$1"
        staged="$2"
        target="$3"
        stage_dir="$4"
        zip_path="$5"
        data_dir="$6"
        backup="$stage_dir/Plio.previous.app"

        i=0
        while kill -0 "$pid" 2>/dev/null; do
            i=$((i + 1))
            if [ "$i" -ge 150 ]; then
                exit 1
            fi
            /bin/sleep 0.1
        done

        if /bin/mv -f "$target" "$backup"; then
            if ! /bin/mv -f "$staged" "$target"; then
                /bin/mv -f "$backup" "$target" || true
                exit 1
            fi
        else
            exit 1
        fi

        if [ -n "$data_dir" ]; then
            /usr/bin/open -n "$target" --args --data-dir "$data_dir"
        else
            /usr/bin/open -n "$target"
        fi
        /bin/rm -rf "$stage_dir" "$zip_path"
        """

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c",
            script,
            "plio-updater",
            String(currentPID),
            staged.appURL.path,
            targetAppURL.path,
            staged.stageDir.path,
            zipURL.path,
            dataDirArg ?? ""
        ]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do {
            try helper.run()
        } catch {
            throw MacAppInstallError.helperLaunchFailed
        }
    }
}

@MainActor @Observable
final class UpdateManager {
    private let backend: any UpdateBackend
    let currentVersion: String
    private let bundleURL: URL
    private let manifestURLOverride: String?
    private let persistSkippedVersion: (String?) throws -> Void
    private let openExternalURL: (URL) -> Bool
    private let prepareApp: @Sendable (URL, String, URL) throws -> StagedMacApp
    private let launchInstaller: (StagedMacApp, URL) throws -> Void

    private(set) var state: UpdateState = .idle
    private(set) var availableRelease: UpdateRelease?
    private(set) var autoCheckEnabled: Bool
    private(set) var skippedVersion: String?

    var onAvailabilityChanged: (UpdateRelease?) -> Void = { _ in }
    var onPresentUpdateWindow: () -> Void = {}
    var onInteractiveCheckFinished: (UpdateState) -> Void = { _ in }
    var onConfirmInstall: () -> Bool = { true }
    var onPrepareForRelaunch: () -> Void = {}
    var onTerminateForUpdate: () -> Void = { NSApp.terminate(nil) }

    private var scheduleTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var activeCancellation: UpdateCancellation?
    private var lastDownloadedZip: URL?

    var eligibility: UpdateInstallEligibility {
        UpdateInstallEligibility.evaluate(bundleURL: bundleURL)
    }

    init(
        currentVersion: String = UpdateManager.bundledVersion(),
        bundleURL: URL = Bundle.main.bundleURL,
        autoCheckEnabled: Bool = true,
        skippedVersion: String? = nil,
        manifestURLOverride: String? = nil,
        backend: any UpdateBackend = PasteUpdateBackend(),
        persistSkippedVersion: @escaping (String?) throws -> Void = { _ in },
        openExternalURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        prepareApp: @escaping @Sendable (URL, String, URL) throws -> StagedMacApp = { zip, version, target in
            try MacAppInstaller.prepareStagedApp(zipURL: zip, expectedVersion: version, targetAppURL: target)
        },
        launchInstaller: ((StagedMacApp, URL) throws -> Void)? = nil
    ) {
        self.currentVersion = currentVersion
        self.bundleURL = bundleURL
        self.autoCheckEnabled = autoCheckEnabled
        self.skippedVersion = skippedVersion
        self.manifestURLOverride = manifestURLOverride
        self.backend = backend
        self.persistSkippedVersion = persistSkippedVersion
        self.openExternalURL = openExternalURL
        self.prepareApp = prepareApp
        self.launchInstaller = launchInstaller ?? { staged, zipURL in
            try MacAppInstaller.launchReplaceHelper(
                currentPID: ProcessInfo.processInfo.processIdentifier,
                staged: staged,
                targetAppURL: bundleURL,
                zipURL: zipURL,
                dataDirArg: MacAppInstaller.dataDirArgument(from: CommandLine.arguments)
            )
        }
    }

    static func bundledVersion(from info: [String: Any]? = Bundle.main.infoDictionary) -> String {
        if let version = info?["PlioVersion"] as? String, !version.isEmpty {
            return version
        }
        return "0.0.0"
    }

    func applySettings(autoCheck: Bool, skippedVersion: String?) {
        self.skippedVersion = skippedVersion
        if let release = availableRelease, release.version == skippedVersion {
            setAvailableRelease(nil)
            if case .available = state { state = .idle }
        }
        guard autoCheckEnabled != autoCheck else { return }
        autoCheckEnabled = autoCheck
        if autoCheck {
            startScheduledChecks()
        } else {
            scheduleTask?.cancel()
            scheduleTask = nil
        }
    }

    private var shouldRunAutomaticChecks: Bool {
        guard autoCheckEnabled else { return false }
        if manifestURLOverride != nil { return true }
        if let env = ProcessInfo.processInfo.environment["PLIO_UPDATE_MANIFEST_URL"], !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return currentVersion != "0.0.0"
    }

    func startScheduledChecks(initialDelay: Duration = .seconds(15), interval: Duration = .seconds(86_400)) {
        scheduleTask?.cancel()
        guard shouldRunAutomaticChecks else { return }
        scheduleTask = Task { [weak self] in
            do { try await Task.sleep(for: initialDelay) } catch { return }
            while !Task.isCancelled {
                await self?.performCheck(interactive: false)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func checkNow(interactive: Bool = true) {
        if case .downloading = state {
            if interactive { onPresentUpdateWindow() }
            return
        }
        if case .installing = state {
            if interactive { onPresentUpdateWindow() }
            return
        }
        checkTask?.cancel()
        checkTask = Task { [weak self] in
            await self?.performCheck(interactive: interactive)
        }
    }

    func performCheck(interactive: Bool) async {
        if case .downloading = state { return }
        if case .installing = state { return }

        state = .checking
        do {
            let result = try await backend.checkForUpdate(
                currentVersion: currentVersion,
                manifestURL: manifestURLOverride
            )
            guard !Task.isCancelled else { return }
            switch result {
            case .upToDate:
                setAvailableRelease(nil)
                state = interactive ? .upToDate : .idle
                if interactive {
                    onInteractiveCheckFinished(state)
                }
            case let .updateAvailable(release):
                if !interactive && release.version == skippedVersion {
                    setAvailableRelease(nil)
                    state = .idle
                    return
                }
                setAvailableRelease(release)
                state = .available(release)
                if interactive {
                    onPresentUpdateWindow()
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            Logger.paste.error("Update check failed: \(String(reflecting: error), privacy: .private)")
            if interactive {
                state = .failed(availableRelease, Self.userMessage(for: error, duringDownload: false))
                onInteractiveCheckFinished(state)
            } else {
                state = availableRelease.map { .available($0) } ?? .idle
            }
        }
    }

    func downloadAndInstall() {
        guard let release = currentRelease else { return }
        guard eligibility == .canInstallInPlace else {
            openReleasePage(for: release)
            return
        }
        guard onConfirmInstall() else { return }

        downloadTask?.cancel()
        activeCancellation?.cancel()
        let cancellation = UpdateCancellation()
        activeCancellation = cancellation
        state = .downloading(release, downloaded: 0, total: release.assetSize)

        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("Plio-update-\(release.version)-\(UUID().uuidString).zip")
        lastDownloadedZip = destination

        let reportProgress: @Sendable (UInt64, UInt64) -> Void = { [weak self] downloaded, total in
            Task { @MainActor [weak self] in
                guard let self, case .downloading(let active, _, _) = self.state,
                      active.version == release.version else { return }
                self.state = .downloading(active, downloaded: downloaded, total: total)
            }
        }
        downloadTask = Task { [weak self, backend, prepareApp, bundleURL] in
            do {
                let savedZip = try await backend.downloadUpdate(
                    release: release,
                    destination: destination,
                    cancellation: cancellation,
                    onProgress: reportProgress
                )
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: savedZip)
                    return
                }
                await MainActor.run { [weak self] in
                    self?.state = .installing(release)
                }
                let staged = try await Task.detached(priority: .userInitiated) {
                    try prepareApp(savedZip, release.version, bundleURL)
                }.value
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: staged.stageDir)
                    try? FileManager.default.removeItem(at: savedZip)
                    return
                }
                await MainActor.run { [weak self] in
                    guard let self else {
                        try? FileManager.default.removeItem(at: staged.stageDir)
                        try? FileManager.default.removeItem(at: savedZip)
                        return
                    }
                    do {
                        self.onPrepareForRelaunch()
                        try self.launchInstaller(staged, savedZip)
                        self.onTerminateForUpdate()
                    } catch {
                        try? FileManager.default.removeItem(at: staged.stageDir)
                        try? FileManager.default.removeItem(at: savedZip)
                        self.state = .failed(release, UpdateManager.userMessage(for: error, duringDownload: true))
                    }
                }
            } catch {
                try? FileManager.default.removeItem(at: destination)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if case PasteError.UpdateCancelled = error {
                        self.state = .available(release)
                    } else if error is CancellationError {
                        self.state = .available(release)
                    } else {
                        Logger.paste.error("Update install failed: \(String(reflecting: error), privacy: .private)")
                        self.state = .failed(release, UpdateManager.userMessage(for: error, duringDownload: true))
                    }
                }
            }
        }
    }

    func cancelDownload() {
        activeCancellation?.cancel()
        activeCancellation = nil
        downloadTask?.cancel()
        downloadTask = nil
        if let zip = lastDownloadedZip {
            try? FileManager.default.removeItem(at: zip)
            lastDownloadedZip = nil
        }
        if let release = currentRelease {
            state = .available(release)
        } else {
            state = .idle
        }
    }

    func skipCurrentUpdate() {
        guard let release = currentRelease else { return }
        do {
            try persistSkippedVersion(release.version)
            skippedVersion = release.version
            setAvailableRelease(nil)
            state = .idle
        } catch {
            Logger.paste.error("Failed to persist skipped version: \(String(reflecting: error), privacy: .private)")
        }
    }

    func openReleasePage(for release: UpdateRelease? = nil) {
        let target = release ?? currentRelease
        guard let raw = target?.releaseUrl, let url = URL(string: raw) else { return }
        _ = openExternalURL(url)
    }

    func stop() {
        scheduleTask?.cancel()
        scheduleTask = nil
        checkTask?.cancel()
        checkTask = nil
        activeCancellation?.cancel()
        activeCancellation = nil
        downloadTask?.cancel()
        downloadTask = nil
    }

    var currentRelease: UpdateRelease? {
        switch state {
        case let .available(r), let .downloading(r, _, _), let .installing(r):
            return r
        case let .failed(r, _):
            return r ?? availableRelease
        case .idle, .checking, .upToDate:
            return availableRelease
        }
    }

    private func setAvailableRelease(_ release: UpdateRelease?) {
        guard availableRelease != release else { return }
        availableRelease = release
        onAvailabilityChanged(release)
    }

    static func userMessage(for error: any Error, duringDownload: Bool) -> String {
        if let installError = error as? MacAppInstallError {
            return installError.errorDescription ?? "安装更新失败，请重试。"
        }
        if case let PasteError.Update(detail) = error {
            let lower = detail.lowercased()
            if lower.contains("signature") {
                return "更新清单签名校验失败，已取消更新。"
            }
            if lower.contains("sha-256") || lower.contains("size mismatch") || lower.contains("incomplete") {
                return "安装包完整性校验失败，请重新下载。"
            }
            if lower.contains("http 404") {
                return "暂未找到正式版更新清单，请稍后再试。"
            }
        }
        return duringDownload
            ? "下载更新失败，请检查网络连接后重试。"
            : "检查更新失败，请检查网络连接后稍后重试。"
    }
}
