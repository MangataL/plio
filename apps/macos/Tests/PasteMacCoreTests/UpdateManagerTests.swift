import Foundation
import PasteCoreBridge
import Synchronization
import Testing
@testable import PasteMacCore

private final class MockUpdateBackend: UpdateBackend, @unchecked Sendable {
    var checkResult: Result<UpdateCheckResult, any Error> = .success(.upToDate)
    var downloadPayload = Data("zip-content".utf8)
    var downloadDelay: Duration = .zero

    func checkForUpdate(currentVersion: String, manifestURL: String?) async throws -> UpdateCheckResult {
        try checkResult.get()
    }

    func downloadUpdate(
        release: UpdateRelease,
        destination: URL,
        cancellation: UpdateCancellation,
        onProgress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> URL {
        onProgress(0, release.assetSize)
        if downloadDelay > .zero {
            try await Task.sleep(for: downloadDelay)
        }
        try Task.checkCancellation()
        try downloadPayload.write(to: destination)
        onProgress(release.assetSize, release.assetSize)
        return destination
    }
}

private func sampleRelease(version: String = "1.2.0") -> UpdateRelease {
    UpdateRelease(
        version: version,
        tag: "v\(version)",
        publishedAt: "2026-12-17T00:00:00Z",
        releaseUrl: "https://github.com/mangatal/plio/releases/tag/v\(version)",
        notes: "### 新功能\n\n- 支持更新提示与一键安装",
        assetName: "Plio-\(version)-macOS-arm64.zip",
        assetUrl: "https://github.com/mangatal/plio/releases/download/v\(version)/Plio-\(version)-macOS-arm64.zip",
        assetSha256: String(repeating: "a", count: 64),
        assetSize: 11
    )
}

@Suite("UpdateManager")
struct UpdateManagerTests {
    @Test("Install eligibility rejects non-app, translocated and read-only locations")
    func installEligibility() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validApp = dir.appendingPathComponent("Plio.app", isDirectory: true)
        try FileManager.default.createDirectory(at: validApp, withIntermediateDirectories: true)
        #expect(UpdateInstallEligibility.evaluate(bundleURL: validApp) == .canInstallInPlace)

        let binary = dir.appendingPathComponent("Plio")
        #expect(UpdateInstallEligibility.evaluate(bundleURL: binary) != .canInstallInPlace)

        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/UUID/d/Plio.app")
        #expect(UpdateInstallEligibility.evaluate(bundleURL: translocated) != .canInstallInPlace)
    }

    @Test("Skipped version suppresses background alerts but still appears on manual check")
    @MainActor
    func skipAndManualRecheck() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let appURL = dir.appendingPathComponent("Plio.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        let backend = MockUpdateBackend()
        let release = sampleRelease(version: "1.2.0")
        backend.checkResult = .success(.updateAvailable(release: release))

        var persistedSkip: String?
        var presentedCount = 0
        var availabilityChanges: [String?] = []

        let manager = UpdateManager(
            currentVersion: "1.0.0",
            bundleURL: appURL,
            autoCheckEnabled: true,
            skippedVersion: nil,
            backend: backend,
            persistSkippedVersion: { persistedSkip = $0 }
        )
        manager.onAvailabilityChanged = { availabilityChanges.append($0?.version) }
        manager.onPresentUpdateWindow = { presentedCount += 1 }

        await manager.performCheck(interactive: false)
        #expect(manager.availableRelease?.version == "1.2.0")
        #expect(presentedCount == 0)
        #expect(availabilityChanges == ["1.2.0"])

        manager.skipCurrentUpdate()
        #expect(persistedSkip == "1.2.0")
        #expect(manager.availableRelease == nil)

        // Background check ignores skipped version.
        await manager.performCheck(interactive: false)
        #expect(manager.availableRelease == nil)
        #expect(presentedCount == 0)

        // Manual check still presents the skipped release.
        await manager.performCheck(interactive: true)
        #expect(manager.availableRelease?.version == "1.2.0")
        #expect(presentedCount == 1)
    }

    @Test("Download and install triggers prepare, relaunch hook and terminate in order")
    @MainActor
    func downloadAndInstallLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let appURL = dir.appendingPathComponent("Plio.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        let backend = MockUpdateBackend()
        let release = sampleRelease(version: "1.3.0")
        backend.checkResult = .success(.updateAvailable(release: release))

        var events: [String] = []
        let manager = UpdateManager(
            currentVersion: "1.0.0",
            bundleURL: appURL,
            backend: backend,
            prepareApp: { zip, version, target in
                #expect(version == "1.3.0")
                #expect(FileManager.default.fileExists(atPath: zip.path))
                let stageDir = target.deletingLastPathComponent().appendingPathComponent(".stage-test", isDirectory: true)
                let stagedApp = stageDir.appendingPathComponent("Plio.app", isDirectory: true)
                try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
                return StagedMacApp(stageDir: stageDir, appURL: stagedApp)
            },
            launchInstaller: { staged, zip in
                events.append("launch")
                #expect(FileManager.default.fileExists(atPath: staged.appURL.path))
                #expect(FileManager.default.fileExists(atPath: zip.path))
                try? FileManager.default.removeItem(at: staged.stageDir)
                try? FileManager.default.removeItem(at: zip)
            }
        )
        manager.onPrepareForRelaunch = { events.append("prepare") }
        manager.onTerminateForUpdate = { events.append("terminate") }

        await manager.performCheck(interactive: false)
        manager.downloadAndInstall()

        for _ in 0..<100 where events.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(events == ["prepare", "launch", "terminate"])
    }

    @Test("MacAppInstaller verifies unpacked bundle identifier, version and ad-hoc signature")
    func installerUnpackAndVerify() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sourceApp = root.appendingPathComponent("src/Plio.app", isDirectory: true)
        let macosDir = sourceApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)

        // Copy /bin/echo as a real Mach-O executable so ad-hoc codesign verification succeeds.
        let exec = macosDir.appendingPathComponent("Plio")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: exec)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>io.github.mangatal.plio</string>
            <key>CFBundleExecutable</key><string>Plio</string>
            <key>CFBundlePackageType</key><string>APPL</string>
            <key>CFBundleShortVersionString</key><string>1.4.0</string>
            <key>CFBundleVersion</key><string>1.4.0</string>
            <key>PlioVersion</key><string>1.4.0</string>
        </dict></plist>
        """
        try plist.write(to: sourceApp.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", sourceApp.path]
        try sign.run()
        sign.waitUntilExit()
        #expect(sign.terminationStatus == 0)

        let zipURL = root.appendingPathComponent("Plio-1.4.0-macOS-arm64.zip")
        let pack = Process()
        pack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        pack.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", sourceApp.path, zipURL.path]
        try pack.run()
        pack.waitUntilExit()
        #expect(pack.terminationStatus == 0)

        let targetDir = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let targetApp = targetDir.appendingPathComponent("Plio.app", isDirectory: true)

        let staged = try MacAppInstaller.prepareStagedApp(zipURL: zipURL, expectedVersion: "1.4.0", targetAppURL: targetApp)
        #expect(FileManager.default.fileExists(atPath: staged.appURL.path))
        try? FileManager.default.removeItem(at: staged.stageDir)

        #expect(throws: MacAppInstallError.self) {
            _ = try MacAppInstaller.prepareStagedApp(zipURL: zipURL, expectedVersion: "9.9.9", targetAppURL: targetApp)
        }
    }

    @Test("End-to-end real download, verification, atomic replace and relaunch (env-gated)")
    @MainActor
    func realEndToEndDownloadReplaceAndRelaunch() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let manifestURL = env["PLIO_E2E_UPDATE_MANIFEST_URL"],
              let targetPath = env["PLIO_E2E_TARGET_APP"],
              let dataDir = env["PLIO_E2E_DATA_DIR"],
              let targetPIDString = env["PLIO_E2E_OLD_PID"],
              let targetPID = Int32(targetPIDString) else {
            return
        }

        let targetApp = URL(fileURLWithPath: targetPath, isDirectory: true)
        var terminated = false
        let manager = UpdateManager(
            currentVersion: "1.0.0",
            bundleURL: targetApp,
            autoCheckEnabled: true,
            skippedVersion: nil,
            manifestURLOverride: manifestURL,
            backend: PasteUpdateBackend(),
            launchInstaller: { staged, zipURL in
                try MacAppInstaller.launchReplaceHelper(
                    currentPID: targetPID,
                    staged: staged,
                    targetAppURL: targetApp,
                    zipURL: zipURL,
                    dataDirArg: dataDir
                )
            }
        )
        manager.onTerminateForUpdate = {
            terminated = true
            kill(targetPID, SIGTERM)
        }

        await manager.performCheck(interactive: false)
        let release = try #require(manager.availableRelease)
        #expect(release.version == "1.1.0")

        manager.downloadAndInstall()
        for _ in 0..<600 where !terminated {
            if case let .failed(_, msg) = manager.state {
                Issue.record("E2E update failed: \(msg)")
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(terminated)
    }
}
