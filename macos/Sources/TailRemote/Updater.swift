import AppKit
import CommonCrypto
import Foundation

@MainActor
final class AppUpdater {
    /// Self-built app: never poll the upstream release manifest.
    static let shared = AppUpdater(checksEnabled: false)
    static let checksDisabledMessage = "Update checks are disabled in this build."
    static let didChangeNotification = Notification.Name("TailRemoteAppUpdaterDidChange")

    static let manifestURL = URL(string: "https://updates.tailremote.com/latest.json")!

    enum State: Equatable {
        case idle
        case checking
        case available(UpdateRelease)
        case downloading(version: String, progress: Double)
        case verifying
        case installing
        case error(String)
    }

    var state: State = .idle {
        didSet {
            onStateChanged?(remoteStatusPayload())
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
    var onStateChanged: (([String: Any]) -> Void)?
    private(set) var lastAvailableRelease: UpdateRelease?
    private let makeSessionConfiguration: () -> URLSessionConfiguration
    private let executableURLProvider: @Sendable () -> URL?
    private let cachedInitialVersion: String?
    /// Whether this updater may contact the release manifest at all.
    let checksEnabled: Bool

    init(
        checksEnabled: Bool = true,
        makeSessionConfiguration: @escaping () -> URLSessionConfiguration = { .ephemeral },
        executableURLProvider: @escaping @Sendable () -> URL? = { InstalledAppBundle.currentProcessExecutableURL() }
    ) {
        self.checksEnabled = checksEnabled
        self.makeSessionConfiguration = makeSessionConfiguration
        self.executableURLProvider = executableURLProvider
        self.cachedInitialVersion = InstalledAppBundle.resolve(executableURL: executableURLProvider())?.version
    }

    func remoteStatusPayload() -> [String: Any] {
        var payload: [String: Any] = ["current": currentVersion]
        switch state {
        case .idle, .checking: payload["state"] = "idle"
        case .available: payload["state"] = "available"
        case .downloading(_, let progress):
            payload["state"] = "downloading"
            payload["progress"] = min(1, max(0, progress))
        case .verifying: payload["state"] = "verifying"
        case .installing: payload["state"] = "installing"
        case .error(let error):
            payload["state"] = "error"
            payload["error"] = error
        }
        if payload["state"] as? String != "idle", let release = lastAvailableRelease {
            payload["available"] = release.version
            if !release.notes.isEmpty { payload["notes"] = release.notes }
        }
        return payload
    }

    @discardableResult
    func installAvailableForRemote() -> Bool {
        switch state {
        case .downloading, .verifying, .installing: return true
        case .available(let release): install(release: release)
        case .error:
            guard lastAvailableRelease != nil else { return false }
            retryInstall()
        default: return false
        }
        return true
    }

    private var periodicTask: Task<Void, Never>?
    private var lastCheckedAt: Date = .distantPast
    private var activeTask: Task<Void, Never>?

    private func resolveInstalledApp() -> InstalledAppBundle? {
        InstalledAppBundle.resolve(executableURL: executableURLProvider())
    }

    private func requireInstalledApp() throws -> InstalledAppBundle {
        guard let installed = resolveInstalledApp() else {
            throw NSError(domain: "TailRemoteUpdater", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Automatic updates are only available when running from TailRemote.app."
            ])
        }
        return installed
    }

    var currentVersion: String {
        cachedInitialVersion ?? "dev"
    }

    var availableRelease: UpdateRelease? {
        if case .available(let release) = state { return release }
        return nil
    }

    func startAutomaticChecks() {
        guard checksEnabled, periodicTask == nil else { return }
        periodicTask = Task { [weak self] in
            // Delay initial check so startup stays snappy.
            try? await Task.sleep(for: .seconds(6))
            while !Task.isCancelled {
                await self?.checkForUpdates(manual: false)
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    func checkIfStale(minInterval: TimeInterval = 30 * 60) {
        guard checksEnabled, Date().timeIntervalSince(lastCheckedAt) >= minInterval else { return }
        Task { [weak self] in
            await self?.checkForUpdates(manual: false)
        }
    }

    @discardableResult
    func checkForUpdates(manual: Bool, showAlerts: Bool = true) async -> String? {
        guard checksEnabled else { return manual ? Self.checksDisabledMessage : nil }
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return nil
        default:
            break
        }
        guard let installed = resolveInstalledApp() else {
            if manual {
                let message = "Automatic updates are only available when running from TailRemote.app."
                state = .idle
                if showAlerts {
                    showErrorAlert(
                        title: AppLanguage.t("update.checkFailedTitle"),
                        summary: AppLanguage.t("ai.updateFailed"),
                        rawError: message,
                        context: "App update check"
                    )
                }
                return message
            }
            return nil
        }
        lastCheckedAt = Date()
        if manual {
            state = .checking
        }

        do {
            let manifest = try await fetchManifest()
            switch state {
            case .downloading, .verifying, .installing:
                return nil
            case .checking where !manual:
                return nil
            default:
                break
            }
            guard let release = release(from: manifest, installed: installed) else {
                lastAvailableRelease = nil
                state = .idle
                if manual && showAlerts {
                    showInfoAlert(
                        title: AppLanguage.t("update.upToDateTitle"),
                        body: AppLanguage.t("update.upToDateBody", ["version": installed.version])
                    )
                }
                return nil
            }

            let skipped = SettingsStore.loadSkippedUpdateVersion()
            if !manual && skipped == release.version {
                state = .idle
                return nil
            }

            lastAvailableRelease = release
            state = .available(release)
            return nil
        } catch {
            if manual {
                if case .checking = state {
                    state = .idle
                }
                if showAlerts {
                    showErrorAlert(
                        title: AppLanguage.t("update.checkFailedTitle"),
                        summary: AppLanguage.t("ai.updateFailed"),
                        rawError: error.localizedDescription,
                        context: "App update check"
                    )
                }
            } else {
                NSLog("TailRemote update check: %@", error.localizedDescription)
            }
            return error.localizedDescription
        }
    }

    func dismissForNow() {
        if case .error = state {
            state = .idle
        }
    }

    func skipVersion(_ version: String) {
        SettingsStore.saveSkippedUpdateVersion(version)
        state = .idle
    }

    func retryInstall() {
        guard checksEnabled else { return }
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return
        default:
            break
        }
        activeTask?.cancel()
        guard let installed = resolveInstalledApp() else {
            state = .error("Automatic updates are only available when running from TailRemote.app.")
            return
        }
        lastCheckedAt = Date()
        state = .checking
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await self.fetchManifest()
                guard !Task.isCancelled else { return }
                guard let release = self.release(from: manifest, installed: installed) else {
                    self.lastAvailableRelease = nil
                    self.state = .idle
                    return
                }
                self.install(release: release)
            } catch is CancellationError {
                return
            } catch {
                self.state = .error(error.localizedDescription)
                NSLog("TailRemote update retry failed: %@", error.localizedDescription)
            }
        }
    }

    @inline(never)
    private func release(from manifest: UpdateManifest, installed: InstalledAppBundle) -> UpdateRelease? {
        guard let asset = manifest.assetForCurrentMac(),
              let version = asset.version ?? manifest.version,
              SemVer.isNewer(version, than: installed.version) else {
            return nil
        }
        let xzURLs = asset.resolvedXzURLs
        let selectedURLs: [URL]
        let selectedSha256: String
        if !xzURLs.isEmpty, let xzSha = asset.xzSha256 {
            selectedURLs = xzURLs
            selectedSha256 = xzSha.lowercased()
        } else {
            selectedURLs = asset.resolvedURLs
            selectedSha256 = asset.sha256.lowercased()
        }
        guard !selectedURLs.isEmpty else { return nil }
        return UpdateRelease(
            version: version,
            notes: manifest.localizedNotes(for: AppLanguage.shared.resolvedCode),
            urls: selectedURLs,
            sha256: selectedSha256
        )
    }

    func install(release: UpdateRelease) {
        activeTask?.cancel()
        lastAvailableRelease = release
        let target: InstalledAppBundle
        do {
            target = try requireInstalledApp()
            guard SemVer.isNewer(release.version, than: target.version) else {
                throw NSError(domain: "TailRemoteUpdater", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "Update version \(release.version) is not newer than installed version \(target.version)."
                ])
            }
            try Self.checkInstallWritable(for: target)
        } catch {
            state = .error(error.localizedDescription)
            NSLog("TailRemote update install rejected: %@", error.localizedDescription)
            return
        }
        state = .downloading(version: release.version, progress: 0)
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                self.state = .downloading(version: release.version, progress: 0)
                let zipURL = try await self.downloadWithFallback(urls: release.urls) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(version: release.version, progress: progress)
                    }
                }
                defer { try? FileManager.default.removeItem(at: zipURL) }

                self.state = .verifying
                let staged = try await Task.detached(priority: .userInitiated) {
                    try Self.verifyAndStageUpdate(zipURL: zipURL, expectedHex: release.sha256, installedApp: target)
                }.value
                var helperLaunched = false
                defer {
                    if !helperLaunched { try? FileManager.default.removeItem(at: staged.stageDir) }
                }

                let liveTarget = try self.requireInstalledApp()
                guard liveTarget.bundleURL == target.bundleURL else {
                    throw NSError(domain: "TailRemoteUpdater", code: 12, userInfo: [
                        NSLocalizedDescriptionKey: "Installed TailRemote.app location changed during update verification."
                    ])
                }
                try Self.checkInstallWritable(for: liveTarget)
                self.state = .installing
                try Self.launchSwapHelper(
                    newAppURL: staged.extractedApp,
                    targetAppURL: liveTarget.bundleURL,
                    stageDir: staged.stageDir
                )
                helperLaunched = true
                try await Task.sleep(for: .milliseconds(150))
                NSApp.terminate(nil)
            } catch is CancellationError {
                self.state = .available(release)
            } catch {
                self.state = .error(error.localizedDescription)
                NSLog("TailRemote update install failed: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Alerts

    @inline(never)
    private func showInfoAlert(title: String, body: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = body
        let okButton = alert.addButton(withTitle: AppLanguage.t("update.ok"))
        okButton.keyEquivalent = "\r"
        NonModalAlert.present(alert, tag: "update-info")
    }

    @inline(never)
    private func showErrorAlert(title: String, summary: String, rawError: String, context: String) {
        NonModalAlert.presentError(
            tag: "update-error",
            title: title,
            summary: summary,
            context: context,
            rawError: rawError,
            status: "currentVersion=\(currentVersion), manifestURL=\(Self.manifestURL.absoluteString)"
        )
    }
}

extension AppUpdater {

    // MARK: - Networking & Verification

    private func fetchManifest() async throws -> UpdateManifest {
        let config = makeSessionConfiguration()
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: Self.manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "TailRemoteUpdater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Update server returned an unexpected response."
            ])
        }
        return try UpdateManifest(data: data)
    }

    private func downloadWithFallback(
        urls: [URL],
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        var lastError: Error = NSError(domain: "TailRemoteUpdater", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "No download URL available."
        ])
        for url in urls {
            do {
                return try await downloadSingle(url: url, onProgress: onProgress)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                NSLog("TailRemote updater: download failed from %@ (%@), trying fallback…",
                      url.absoluteString, error.localizedDescription)
                lastError = error
            }
        }
        throw lastError
    }

    private func downloadSingle(
        url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        final class ProgressState: @unchecked Sendable {
            let lock = NSLock()
            var lastReport = Date.distantPast
            var observation: NSKeyValueObservation?
            var task: URLSessionDownloadTask?
            var cancelled = false
        }

        let config = makeSessionConfiguration()
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 300
        let state = ProgressState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = URLSession(configuration: config)
                let task = session.downloadTask(with: url) { location, response, error in
                    state.lock.withLock {
                        state.observation?.invalidate()
                        state.observation = nil
                        state.task = nil
                    }
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        continuation.resume(throwing: NSError(domain: "TailRemoteUpdater", code: 3, userInfo: [
                            NSLocalizedDescriptionKey: "Download failed with HTTP status \(http.statusCode)."
                        ]))
                        return
                    }
                    guard let location else {
                        continuation.resume(throwing: NSError(domain: "TailRemoteUpdater", code: 3, userInfo: [
                            NSLocalizedDescriptionKey: "Download did not produce a file."
                        ]))
                        return
                    }
                    let ext = url.lastPathComponent.hasSuffix(".tar.xz") ? "tar.xz" : "zip"
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent("TailRemote-download-\(UUID().uuidString).\(ext)")
                    do {
                        try FileManager.default.moveItem(at: location, to: dest)
                        onProgress(1.0)
                        continuation.resume(returning: dest)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                let obs = task.progress.observe(\.fractionCompleted) { progress, _ in
                    guard progress.totalUnitCount > 0 else { return }
                    let now = Date()
                    let shouldReport = state.lock.withLock { () -> Bool in
                        guard now.timeIntervalSince(state.lastReport) >= 0.12 else { return false }
                        state.lastReport = now
                        return true
                    }
                    if shouldReport {
                        onProgress(min(1.0, progress.fractionCompleted))
                    }
                }
                let alreadyCancelled = state.lock.withLock { () -> Bool in
                    state.observation = obs
                    state.task = task
                    return state.cancelled
                }
                if alreadyCancelled {
                    task.cancel()
                } else {
                    task.resume()
                }
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            let taskToCancel = state.lock.withLock { () -> URLSessionDownloadTask? in
                state.cancelled = true
                return state.task
            }
            taskToCancel?.cancel()
        }
    }

    @inline(never)
    nonisolated static func verifyAndStageUpdate(
        zipURL: URL, expectedHex: String, installedApp: InstalledAppBundle
    ) throws -> (stageDir: URL, extractedApp: URL) {
        try verifySHA256(fileURL: zipURL, expectedHex: expectedHex)
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TailRemote-Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        do {
            let extractedApp = try extractAndVerifyApp(zipURL: zipURL, into: stageDir, installedApp: installedApp)
            return (stageDir, extractedApp)
        } catch {
            try? FileManager.default.removeItem(at: stageDir)
            throw error
        }
    }

    private nonisolated static func verifySHA256(fileURL: URL, expectedHex: String) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 256 * 1024)) ?? Data()
            if chunk.isEmpty { return false }
            chunk.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = CC_SHA256_Update(&ctx, base, CC_LONG(ptr.count))
                }
            }
            return true
        }) {}
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&digest, &ctx)
        let actual = digest.map { String(format: "%02x", $0) }.joined()
        guard actual.caseInsensitiveCompare(expectedHex) == .orderedSame else {
            throw NSError(domain: "TailRemoteUpdater", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Downloaded update failed SHA-256 integrity check."
            ])
        }
    }

    private nonisolated static func extractAndVerifyApp(
        zipURL: URL, into stageDir: URL, installedApp: InstalledAppBundle
    ) throws -> URL {
        let unzip = Process()
        if zipURL.lastPathComponent.hasSuffix(".tar.xz") {
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            unzip.arguments = ["-xJf", zipURL.path, "-C", stageDir.path]
        } else {
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-xk", zipURL.path, stageDir.path]
        }
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw NSError(domain: "TailRemoteUpdater", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Could not extract update archive."
            ])
        }

        let items = try FileManager.default.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: nil)
        guard let newApp = items.first(where: { $0.pathExtension == "app" }) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive did not contain TailRemote.app."
            ])
        }
        guard let stagedBundle = InstalledAppBundle.validate(appBundleURL: newApp) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive did not contain a valid TailRemote.app bundle."
            ])
        }
        guard SemVer.isNewer(stagedBundle.version, than: installedApp.version) else {
            throw NSError(domain: "TailRemoteUpdater", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "Update archive version \(stagedBundle.version) is not newer than installed version \(installedApp.version)."
            ])
        }

        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--deep", "--strict", newApp.path]
        try verify.run()
        verify.waitUntilExit()
        guard verify.terminationStatus == 0 else {
            throw NSError(domain: "TailRemoteUpdater", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "Update package failed macOS code signature verification."
            ])
        }

        // If the running app has a real Apple Team ID, require the downloaded update to match it.
        if let currentTeam = codeSigningTeamID(for: installedApp.bundleURL), !currentTeam.isEmpty {
            let nextTeam = codeSigningTeamID(for: newApp)
            guard nextTeam == currentTeam else {
                throw NSError(domain: "TailRemoteUpdater", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "Update signature Team ID does not match the installed app."
                ])
            }
        }
        return newApp
    }

    private nonisolated static func codeSigningTeamID(for appURL: URL) -> String? {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", "--verbose=2", appURL.path]
        proc.standardError = pipe
        proc.standardOutput = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            for line in output.split(separator: "\n") {
                if line.hasPrefix("TeamIdentifier=") {
                    let value = line.dropFirst("TeamIdentifier=".count).trimmingCharacters(in: .whitespaces)
                    return value == "not set" ? nil : value
                }
            }
        } catch {}
        return nil
    }

    private nonisolated static func checkInstallWritable(for target: InstalledAppBundle) throws {
        let targetApp = target.bundleURL
        let parentDir = targetApp.deletingLastPathComponent()
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: parentDir.path) && fm.isWritableFile(atPath: targetApp.path) else {
            throw NSError(domain: "TailRemoteUpdater", code: 9, userInfo: [
                NSLocalizedDescriptionKey: "Cannot update \(targetApp.lastPathComponent) in \(parentDir.path) without write permission. Move TailRemote.app to ~/Applications or install the update manually."
            ])
        }
    }

    @discardableResult
    nonisolated static func launchSwapHelper(
        newAppURL: URL,
        targetAppURL: URL,
        stageDir: URL,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        relaunchExecutable: String = "/usr/bin/open"
    ) throws -> Process {
        let script = """
        PID="$1"
        NEW_APP="$2"
        TARGET_APP="$3"
        STAGE_DIR="$4"
        RELAUNCH_BIN="$5"

        cleanup_stage() {
          case "$STAGE_DIR" in
            /*)
              base=$(/usr/bin/basename -- "$STAGE_DIR" 2>/dev/null || true)
              case "$base" in
                TailRemote-Update-*)
                  if [ "$STAGE_DIR" != "/" ] && [ "$STAGE_DIR" != "$TARGET_APP" ] && [ -d "$STAGE_DIR" ] && [ ! -L "$STAGE_DIR" ]; then
                    /bin/rm -rf -- "$STAGE_DIR" 2>/dev/null || true
                  fi
                  ;;
              esac
              ;;
          esac
        }

        validate_app() {
          app="$1"
          case "$app" in
            /*.app) ;;
            *) return 1 ;;
          esac
          base=$(/usr/bin/basename -- "$app" 2>/dev/null || true)
          [ "$base" != ".app" ] || return 1
          [ -d "$app" ] && [ ! -L "$app" ] || return 1
          [ -d "$app/Contents" ] && [ ! -L "$app/Contents" ] || return 1
          [ -d "$app/Contents/MacOS" ] && [ ! -L "$app/Contents/MacOS" ] || return 1
          plist="$app/Contents/Info.plist"
          [ -f "$plist" ] && [ ! -L "$plist" ] || return 1
          bid=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist" 2>/dev/null) || return 1
          [ "$bid" = "com.reddawn.tailremote" ] || return 1
          ptype=$(/usr/libexec/PlistBuddy -c "Print :CFBundlePackageType" "$plist" 2>/dev/null) || return 1
          [ "$ptype" = "APPL" ] || return 1
          exec_name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist" 2>/dev/null) || return 1
          case "$exec_name" in
            ""|"."|".."|*/*) return 1 ;;
          esac
          [ -f "$app/Contents/MacOS/$exec_name" ] && [ ! -L "$app/Contents/MacOS/$exec_name" ] || return 1
          return 0
        }

        case "$PID" in
          ""|*[!0-9]*) cleanup_stage; exit 1 ;;
        esac
        if [ "$PID" -le 0 ] 2>/dev/null; then
          cleanup_stage
          exit 1
        fi

        wait_ticks=0
        while /bin/kill -0 "$PID" 2>/dev/null; do
          wait_ticks=$((wait_ticks + 1))
          if [ "$wait_ticks" -ge 150 ]; then
            cleanup_stage
            exit 1
          fi
          /bin/sleep 0.2
        done

        if ! validate_app "$TARGET_APP" || ! validate_app "$NEW_APP"; then
          cleanup_stage
          exit 1
        fi

        STAGED_NEXT="${TARGET_APP%.app}.new-$$-$(/usr/bin/uuidgen).app"
        BACKUP="${TARGET_APP}.backup-$$-$(/usr/bin/uuidgen)"
        if [ ! -e "$STAGED_NEXT" ] && [ ! -L "$STAGED_NEXT" ] && [ ! -e "$BACKUP" ] && [ ! -L "$BACKUP" ]; then
          if /usr/bin/ditto "$NEW_APP" "$STAGED_NEXT" 2>/dev/null && validate_app "$STAGED_NEXT"; then
            if /bin/mv -- "$TARGET_APP" "$BACKUP" 2>/dev/null; then
              if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ] && /bin/mv -- "$STAGED_NEXT" "$TARGET_APP" 2>/dev/null; then
                if "$RELAUNCH_BIN" "$TARGET_APP"; then
                  /bin/rm -rf -- "$BACKUP"
                  cleanup_stage
                  exit 0
                fi
                /bin/rm -rf -- "$TARGET_APP"
              fi
              if [ ! -e "$TARGET_APP" ] && [ ! -L "$TARGET_APP" ]; then
                /bin/mv -- "$BACKUP" "$TARGET_APP" 2>/dev/null || true
              fi
            fi
          fi
          /bin/rm -rf -- "$STAGED_NEXT" 2>/dev/null || true
        fi
        "$RELAUNCH_BIN" "$TARGET_APP" 2>/dev/null || true
        cleanup_stage
        exit 1
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c", script, "tailremote-updater",
            String(pid), newAppURL.path, targetAppURL.path, stageDir.path, relaunchExecutable
        ]
        try proc.run()
        return proc
    }
}
