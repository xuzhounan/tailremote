import AppKit
import Carbon
import Network
import ServiceManagement

@main
@MainActor
enum TailRemoteApp {
    static func main() {
        if CommandLine.arguments.contains("--daemon") {
            PrivilegedInputDaemon.run()
        }
        if TailRemoteCLI.shouldHandle(CommandLine.arguments) {
            TailRemoteCLI.run(CommandLine.arguments)
        }
        if CommandLine.arguments.count == 1 {
            TailRemoteCLI.activateExistingIfRunning()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let host = HostController()
    private let updater: AppUpdater
    var statusItem: NSStatusItem!

    init(updater: AppUpdater? = nil) {
        self.updater = updater ?? .shared
        super.init()
    }
    private var server: HostHTTPServer!
    private var startupError: String?
    private var peers: [DesktopPeer] = []
    private var discoveryMessage: String = AppLanguage.t("menu.looking")
    private var discoveryTask: Task<Void, Never>?
    var mainWindow: MainWindowController?
    private var recent: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "RecentDesktopNames") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "RecentDesktopNames") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if !TAILREMOTE_RELEASE_APP || TAILREMOTE_UI_TEST
        let uiTestMode = UITestHarness.isEnabled(CommandLine.arguments)
        #else
        let uiTestMode = false
        #endif
        let headlessLaunch = CommandLine.arguments.contains("--headless")
        let loginLaunch = headlessLaunch || NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == AEKeyword(keyAELaunchedAsLogInItem)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.makeStatusBarIcon()
        statusItem.button?.toolTip = "TailRemote"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let defaults = UserDefaults.standard
        if !uiTestMode && !defaults.bool(forKey: "ConfiguredLoginItem") {
            let loginItem = SMAppService.mainApp
            do {
                if loginItem.status != .enabled && loginItem.status != .requiresApproval {
                    try loginItem.register()
                }
                defaults.set(true, forKey: "ConfiguredLoginItem")
            } catch {
                NSLog("TailRemote login item: %@", error.localizedDescription)
            }
        }

        let resources = Bundle.main.resourceURL!.appendingPathComponent("Web")
        server = HostHTTPServer(
            webRoot: resources,
            port: uiTestMode ? 0 : TSAccess.localPort,
            handler: { [host] request in
                await host.handle(request)
            },
            createUpload: { [host] filename, destination, relativePath, transferId, isDirectory, destinationPath in
                try await MainActor.run {
                    try host.transfer.createUploadFileWithLease(
                        filename: filename,
                        destination: destination,
                        relativePath: relativePath,
                        transferId: transferId,
                        isDirectory: isDirectory,
                        destinationPath: destinationPath
                    )
                }
            },
            downloadLookup: { [host] token in
                await MainActor.run {
                    guard let entry = host.transfer.download(for: token) else { return nil }
                    return (entry.url, entry.name)
                }
            }
        )
        host.onDirectConfigChanged = { [server] config in
            guard let server else { return }
            try await server.configureDirect(config)
        }
        Task {
            do { try await server.run() }
            catch {
                startupError = error.localizedDescription
                NSLog("TailRemote HTTP: %@", error.localizedDescription)
            }
        }
        if !loginLaunch { showMainWindow(refreshPeers: false) }
        #if !TAILREMOTE_RELEASE_APP || TAILREMOTE_UI_TEST
        if uiTestMode {
            Task { @MainActor [weak self] in
                guard let self else { return }
                do { try await self.server.waitUntilListening() }
                catch {
                    fputs("[ui-test] server failed\n", stderr)
                    exit(1)
                }
                UITestHarness.run(delegate: self, args: CommandLine.arguments)
            }
            return
        }
        #endif
        Task {
            do {
                try await server.waitUntilListening()
                if host.directConfig.enabled {
                    do {
                        _ = try await host.updateDirect(enabled: true)
                        mainWindow?.model.refreshLocal()
                    } catch {
                        NSLog("TailRemote Direct Network: %@", error.localizedDescription)
                    }
                }
                Task {
                    do { try await host.displays.restoreVirtual() }
                    catch { host.displayError = error.localizedDescription }
                    mainWindow?.model.refreshLocal()
                }
                updater.startAutomaticChecks()
                startTailnetObservers()
                await connectTailnet()
            } catch {
                startupError = error.localizedDescription
            }
        }
    }

    private var logTailnetErrors = false
    private lazy var tailnetRecovery = TailnetRecoveryController(
        sync: { [weak self] in
            guard let self else { return true }
            return await self.executeTailnetSync(logErrors: self.logTailnetErrors)
        }
    )
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.reddawn.tailremote.path-monitor", qos: .utility)
    private var lastNetworkPathStatus: NWPath.Status?

    private func startTailnetObservers() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tailnetRecovery.handleWake()
                }
            }
        }
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let status = path.status
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let hadInitialSnapshot = self.lastNetworkPathStatus != nil
                    self.lastNetworkPathStatus = status
                    if hadInitialSnapshot && status == .satisfied {
                        self.tailnetRecovery.handleNetworkSatisfied(isConnected: self.host.access != nil)
                    }
                }
            }
            monitor.start(queue: pathMonitorQueue)
            pathMonitor = monitor
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        tailnetRecovery.stop()
        discoveryTask?.cancel()
        discoveryTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func connectTailnet() async {
        await syncTailnetStatus(logErrors: true)
        if let model = mainWindow?.model {
            await model.refreshPeers(skipSync: true)
        }
    }

    private func syncTailnetStatus(logErrors: Bool = false) async {
        #if !TAILREMOTE_RELEASE_APP || TAILREMOTE_UI_TEST
        if UITestHarness.isEnabled(CommandLine.arguments) { return }
        #endif
        if logErrors { logTailnetErrors = true }
        await tailnetRecovery.performSync()
    }

    private func executeTailnetSync(logErrors: Bool) async -> Bool {
        let wasConnected = host.access != nil
        do {
            let access = try await TSAccess.connectWithGrace(wasConnected: wasConnected)
            guard !Task.isCancelled else { return host.access != nil }
            await server.setRemoteURL(access.url)
            await server.setTailnetHostName(access.hostName)
            host.access = access
            host.networkError = nil
        } catch is CancellationError {
            return host.access != nil
        } catch {
            guard !Task.isCancelled else { return host.access != nil }
            await server.setRemoteURL(nil)
            await server.setTailnetHostName(nil)
            host.access = nil
            host.networkError = error.localizedDescription
            if logErrors {
                NSLog("TailRemote Tailscale: %@", error.localizedDescription)
            }
        }
        mainWindow?.model.refreshLocal()
        return host.access != nil
    }

    private static let peerItemTag = 100

    private func makePeerItems() -> [NSMenuItem] {
        if peers.isEmpty {
            let item = NSMenuItem(title: discoveryMessage, action: nil, keyEquivalent: "")
            item.tag = Self.peerItemTag
            return [item]
        }
        return peers.map { peer in
            let incoming = host.media.isControlled(by: peer.id)
            let title: String
            if incoming { title = AppLanguage.t("menu.controlling", ["name": peer.name]) }
            else if peer.available { title = peer.name }
            else { title = AppLanguage.t("menu.unavailable", ["name": peer.name]) }
            let item = NSMenuItem(title: title,
                                  action: peer.available ? #selector(openDesktop(_:)) : nil,
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = peer.id
            item.tag = Self.peerItemTag
            return item
        }
    }

    private func updatePeerItemsInPlace(in menu: NSMenu) {
        let desired = makePeerItems()
        let existingIndices = menu.items.indices.filter { menu.items[$0].tag == Self.peerItemTag }
        guard let firstIndex = existingIndices.first else { return }

        if existingIndices.count == desired.count {
            for (idx, next) in zip(existingIndices, desired) {
                let current = menu.items[idx]
                if current.title != next.title { current.title = next.title }
                if current.action != next.action { current.action = next.action }
                current.target = next.target
                current.representedObject = next.representedObject
            }
            return
        }

        for idx in existingIndices.reversed() {
            menu.removeItem(at: idx)
        }
        for (offset, item) in desired.enumerated() {
            menu.insertItem(item, at: firstIndex + offset)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let title = startupError ?? (host.access == nil
            ? AppLanguage.t("menu.local")
            : AppLanguage.t("menu.connected", ["count": "\(host.media.sessionCount)"]))
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        for item in makePeerItems() {
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: AppLanguage.t("menu.open"), action: #selector(openMainWindow), keyEquivalent: ",").target = self
        if host.networkError != nil {
            menu.addItem(withTitle: AppLanguage.t("menu.connectTailscale"), action: #selector(connectAgain), keyEquivalent: "").target = self
        }
        let updateTitle: String?
        switch updater.state {
        case .available(let release):
            updateTitle = AppLanguage.t("menu.updateAvailable", ["version": release.version])
        case .downloading(let version, let progress):
            updateTitle = AppLanguage.t("update.downloading", ["version": version, "pct": "\(Int(progress * 100))"])
        case .verifying:
            updateTitle = AppLanguage.t("update.verifying")
        case .installing:
            updateTitle = AppLanguage.t("update.installing")
        case .idle, .checking, .error:
            updateTitle = nil
        }
        if let updateTitle {
            menu.addItem(withTitle: updateTitle, action: #selector(checkForUpdates), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: AppLanguage.t("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    @objc private func checkForUpdates() {
        switch updater.state {
        case .available(let release):
            updater.install(release: release)
        case .idle, .error:
            Task { await updater.checkForUpdates(manual: true) }
        case .checking, .downloading, .verifying, .installing:
            break
        }
        showMainWindow(refreshPeers: false)
    }

    func menuWillOpen(_ menu: NSMenu) {
        discoveryTask?.cancel()
        discoveryTask = Task {
            do {
                let found = try await PeerDiscovery.discover(recent: recent)
                guard !Task.isCancelled else { return }
                peers = found
                discoveryMessage = AppLanguage.t("menu.noPeers")
            } catch {
                guard !Task.isCancelled else { return }
                peers = []
                discoveryMessage = error.localizedDescription
            }
            updatePeerItemsInPlace(in: menu)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        discoveryTask?.cancel()
        discoveryTask = nil
    }

    @objc private func openDesktop(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let title = sender.title
        Task { await openPeer(id: id, fallbackTitle: title) }
    }

    nonisolated static let preferredChromeBundleIDs: [String] = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.canary"
    ]

    nonisolated static let chromiumAppModeBundleIDs: [String] = [
        "com.google.Chrome",
        "com.google.Chrome.beta",
        "com.google.Chrome.canary",
        "com.microsoft.edgemac",
        "com.brave.Browser"
    ]

    nonisolated static func resolveViewerAppModeTarget(
        for url: URL,
        appURLForBundleID: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        defaultAppURL: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) },
        bundleIDForAppURL: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> (appURL: URL, bundleID: String)? {
        let defaultTarget: (appURL: URL, bundleID: String)? = {
            guard let appURL = defaultAppURL(url),
                  let bundleID = bundleIDForAppURL(appURL) else { return nil }
            return (appURL, bundleID)
        }()

        // 1. If the user's default browser is already Google Chrome (any channel), use it.
        if let defaultTarget, preferredChromeBundleIDs.contains(defaultTarget.bundleID) {
            return defaultTarget
        }
        // 2. Otherwise prioritize Google Chrome (stable, then beta/canary) when installed.
        for candidateID in preferredChromeBundleIDs {
            if let chromeURL = appURLForBundleID(candidateID),
               let resolvedID = bundleIDForAppURL(chromeURL),
               chromiumAppModeBundleIDs.contains(resolvedID) {
                return (chromeURL, resolvedID)
            }
        }
        // 3. Fall back to the system default browser if it is Chromium-based.
        if let defaultTarget, chromiumAppModeBundleIDs.contains(defaultTarget.bundleID) {
            return defaultTarget
        }
        return nil
    }

    private static let windowMenuTitles = [
        "Window", "窗口", "視窗", "ウィンドウ", "윈도우",
        "Fenster", "Fenêtre", "Ventana", "Finestra", "Janela",
        "Окно", "Okno", "Venster", "Fönster", "Vindue", "Ikkuna", "Pencere"
    ]

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func axElements(_ el: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? [AXUIElement]
    }

    private static func matchesViewerTitle(_ title: String, prefixes: [String]) -> Bool {
        let lower = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.contains("tailremote") else { return false }
        return prefixes.contains { lower.hasPrefix($0) }
    }

    private func focusViewerWindowViaWindowMenu(axApp: AXUIElement, app: NSRunningApplication, prefixes: [String]) -> Bool {
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBarRef,
              let barItems = Self.axElements(menuBarRef as! AXUIElement, kAXChildrenAttribute),
              !barItems.isEmpty else { return false }

        let windowBarItem = barItems.first { item in
            Self.axString(item, kAXTitleAttribute).map { Self.windowMenuTitles.contains($0) } ?? false
        } ?? (barItems.count >= 2 ? barItems[barItems.count - 2] : nil)
        guard let windowBarItem,
              let windowMenu = Self.axElements(windowBarItem, kAXChildrenAttribute)?.first,
              let menuItems = Self.axElements(windowMenu, kAXChildrenAttribute) else { return false }

        for item in menuItems {
            guard let title = Self.axString(item, kAXTitleAttribute),
                  Self.matchesViewerTitle(title, prefixes: prefixes) else { continue }
            if let children = Self.axElements(item, kAXChildrenAttribute), !children.isEmpty { continue }
            if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                app.activate(options: [.activateIgnoringOtherApps])
                return true
            }
        }
        return false
    }

    private func focusExistingViewerWindow(peerName: String, host: String?) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let prefixes = [peerName, host]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.lowercased() + " \u{00B7}" }
        guard !prefixes.isEmpty else { return false }
        let bundleIDs = Self.chromiumAppModeBundleIDs + ["com.apple.Safari"]
        for app in NSWorkspace.shared.runningApplications {
            guard let bid = app.bundleIdentifier, bundleIDs.contains(bid) else { continue }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            if let windows = Self.axElements(axApp, kAXWindowsAttribute) {
                for window in windows {
                    guard let title = Self.axString(window, kAXTitleAttribute),
                          Self.matchesViewerTitle(title, prefixes: prefixes) else { continue }
                    var minRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success,
                       (minRef as? Bool) == true {
                        _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    }
                    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    app.activate(options: [.activateIgnoringOtherApps])
                    return true
                }
            }
            // Check the app's Window menu for windows in fullscreen Spaces.
            if focusViewerWindowViaWindowMenu(axApp: axApp, app: app, prefixes: prefixes) {
                return true
            }
        }
        return false
    }

    private var openingPeerIDs: [String] = [] {
        didSet { hubModel?.connectingPeerIDs = openingPeerIDs }
    }
    private weak var hubModel: HubViewModel?

    private func openViewerURL(_ url: URL, peerName: String) async -> (opened: Bool, focusedExisting: Bool) {
        if focusExistingViewerWindow(peerName: peerName, host: url.host) {
            return (true, true)
        }
        if let target = Self.resolveViewerAppModeTarget(for: url),
           let bundle = Bundle(url: target.appURL) {
            // Launch Chromium's executable directly when running; otherwise open via LaunchServices.
            let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).isEmpty
            if isRunning, let executable = bundle.executableURL {
                let proc = Process()
                proc.executableURL = executable
                proc.arguments = ["--app=\(url.absoluteString)"]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                if (try? proc.run()) != nil {
                    return (true, false)
                }
            } else {
                let config = NSWorkspace.OpenConfiguration()
                config.arguments = ["--app=\(url.absoluteString)"]
                config.activates = true
                if (try? await NSWorkspace.shared.openApplication(at: target.appURL, configuration: config)) != nil {
                    return (true, false)
                }
            }
        }
        return (NSWorkspace.shared.open(url), false)
    }

    private func openPeer(id: String, fallbackTitle: String) async {
        guard !openingPeerIDs.contains(id) else { return }
        openingPeerIDs.append(id)
        defer { openingPeerIDs.removeAll { $0 == id } }
        do {
            // Discovery already probed the reachable URL (HTTPS Serve or Direct on the tailnet IP).
            guard let peer = peers.first(where: { $0.id == id && $0.available }),
                  let url = peer.url else { throw CocoaError(.fileNoSuchFile) }
            let peerName = peer.name
            let result = await openViewerURL(url, peerName: peerName)
            if result.opened {
                recent[id] = peerName
                hubModel?.setPeerViewing(id: id, viewing: true)
                let cooldownNs: UInt64 = result.focusedExisting ? 500_000_000 : 3_000_000_000
                try? await Task.sleep(nanoseconds: cooldownNs)
                if let actual = await PeerDiscovery.probeViewing(url: url) {
                    hubModel?.setPeerViewing(id: id, viewing: actual)
                }
            }
        } catch {
            NonModalAlert.presentError(
                tag: "open-peer-failed",
                title: AppLanguage.t("alert.openFailed", ["name": fallbackTitle]),
                summary: AppLanguage.t("alert.checkTailscale"),
                context: "Open remote desktop (\(fallbackTitle))",
                rawError: error.localizedDescription,
                status: "peer=\(fallbackTitle), tailscaleConnected=\(host.access != nil), networkError=\(host.networkError ?? "none")"
            )
        }
    }

    @objc func openMainWindow() {
        showMainWindow(refreshPeers: true)
    }

    func showMainWindow(refreshPeers: Bool) {
        if mainWindow == nil {
            let model = HubViewModel(
                host: host,
                updater: updater,
                onSyncTailnet: { [weak self] in await self?.syncTailnetStatus() },
                onOpenPeer: { [weak self] peer in await self?.openPeer(id: peer.id, fallbackTitle: peer.name) },
                onPeersUpdated: { [weak self] found in
                    self?.peers = found
                    self?.discoveryMessage = AppLanguage.t("menu.noPeers")
                },
                readRecent: { [weak self] in self?.recent ?? [:] }
            )
            model.connectingPeerIDs = openingPeerIDs
            hubModel = model
            mainWindow = MainWindowController(model: model)
        }
        mainWindow?.show(refreshPeers: refreshPeers)
    }

    @objc private func connectAgain() { Task { await connectTailnet() } }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return false
    }

    private static func makeStatusBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            NSColor.black.setFill()
            NSColor.black.setStroke()
            // Map official TailRemote icon geometry (combined bbox x:245.2..799, y:294.4..785)
            // cleanly into an 18x18pt monochrome menu bar template icon.
            let scale: CGFloat = 16.0 / 554.0
            let tx: CGFloat = 1.0 - 245.2 * scale
            let ty: CGFloat = (18.0 - 491.0 * scale) * 0.5 - 294.4 * scale

            // Open screen bezel
            ctx.saveGState()
            ctx.translateBy(x: tx, y: ty)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: 40.96, y: 39.56)
            ctx.scaleBy(x: 0.92, y: 0.92)
            let bezel = CGMutablePath()
            bezel.move(to: CGPoint(x: 326, y: 277))
            bezel.addLine(to: CGPoint(x: 698, y: 277))
            bezel.addCurve(to: CGPoint(x: 802, y: 380), control1: CGPoint(x: 766, y: 277), control2: CGPoint(x: 802, y: 312))
            bezel.addLine(to: CGPoint(x: 802, y: 564.2))
            bezel.addCurve(to: CGPoint(x: 777, y: 589.14), control1: CGPoint(x: 802, y: 582.8), control2: CGPoint(x: 792.2, y: 594.6))
            bezel.addCurve(to: CGPoint(x: 754, y: 562.2), control1: CGPoint(x: 761.7, y: 583.65), control2: CGPoint(x: 754, y: 578.8))
            bezel.addLine(to: CGPoint(x: 754, y: 382))
            bezel.addCurve(to: CGPoint(x: 697, y: 325), control1: CGPoint(x: 754, y: 347), control2: CGPoint(x: 733, y: 325))
            bezel.addLine(to: CGPoint(x: 327, y: 325))
            bezel.addCurve(to: CGPoint(x: 270, y: 382), control1: CGPoint(x: 291, y: 325), control2: CGPoint(x: 270, y: 347))
            bezel.addLine(to: CGPoint(x: 270, y: 607))
            bezel.addCurve(to: CGPoint(x: 327, y: 664), control1: CGPoint(x: 270, y: 642), control2: CGPoint(x: 291, y: 664))
            bezel.addLine(to: CGPoint(x: 534.8, y: 664))
            bezel.addCurve(to: CGPoint(x: 557.6, y: 687), control1: CGPoint(x: 547.5, y: 664), control2: CGPoint(x: 553.4, y: 671.9))
            bezel.addCurve(to: CGPoint(x: 536.6, y: 712), control1: CGPoint(x: 561.7, y: 701.75), control2: CGPoint(x: 552.7, y: 712))
            bezel.addLine(to: CGPoint(x: 326, y: 712))
            bezel.addCurve(to: CGPoint(x: 222, y: 607), control1: CGPoint(x: 255, y: 712), control2: CGPoint(x: 222, y: 678))
            bezel.addLine(to: CGPoint(x: 222, y: 382))
            bezel.addCurve(to: CGPoint(x: 326, y: 277), control1: CGPoint(x: 222, y: 312), control2: CGPoint(x: 256, y: 277))
            bezel.closeSubpath()
            ctx.addPath(bezel)
            ctx.fillPath()

            // Minimalist smiling face inside screen
            ctx.setLineCap(.round)
            let eyes = CGMutablePath()
            eyes.move(to: CGPoint(x: 374, y: 474))
            eyes.addLine(to: CGPoint(x: 374, y: 482))
            eyes.move(to: CGPoint(x: 634, y: 474))
            eyes.addLine(to: CGPoint(x: 634, y: 482))
            ctx.setLineWidth(38)
            ctx.addPath(eyes)
            ctx.strokePath()

            let smile = CGMutablePath()
            smile.move(to: CGPoint(x: 468, y: 506))
            smile.addQuadCurve(to: CGPoint(x: 540, y: 506), control: CGPoint(x: 504, y: 548))
            ctx.setLineWidth(28)
            ctx.addPath(smile)
            ctx.strokePath()
            ctx.restoreGState()

            // Angled pointer
            ctx.saveGState()
            ctx.translateBy(x: tx, y: ty)
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: 10, y: 9)
            let pointer = CGMutablePath()
            pointer.move(to: CGPoint(x: 566, y: 580))
            pointer.addCurve(to: CGPoint(x: 588, y: 559), control1: CGPoint(x: 559, y: 559), control2: CGPoint(x: 569, y: 552))
            pointer.addLine(to: CGPoint(x: 772, y: 625))
            pointer.addCurve(to: CGPoint(x: 772, y: 656), control1: CGPoint(x: 793, y: 632), control2: CGPoint(x: 789, y: 652))
            pointer.addLine(to: CGPoint(x: 723, y: 669))
            pointer.addLine(to: CGPoint(x: 766, y: 718))
            pointer.addCurve(to: CGPoint(x: 762, y: 766), control1: CGPoint(x: 781, y: 735), control2: CGPoint(x: 779, y: 753))
            pointer.addCurve(to: CGPoint(x: 715, y: 763), control1: CGPoint(x: 747, y: 778), control2: CGPoint(x: 726, y: 776))
            pointer.addLine(to: CGPoint(x: 666, y: 706))
            pointer.addLine(to: CGPoint(x: 642, y: 747))
            pointer.addCurve(to: CGPoint(x: 612, y: 745), control1: CGPoint(x: 633, y: 763), control2: CGPoint(x: 617, y: 761))
            pointer.closeSubpath()
            ctx.addPath(pointer)
            ctx.fillPath()
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "TailRemote"
        return image
    }
}
