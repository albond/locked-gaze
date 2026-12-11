import AppKit
import AVFoundation
import CoreVideo
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var modeItems: [NSMenuItem] = []
    private var loggedStatus: String?
    private let cameraMenu = NSMenu(title: String(localized: "Source Camera"))
    private var gazeStyle: GazeStyle {
        get { UserDefaults.standard.string(forKey: GazeStyle.defaultsKey).flatMap(GazeStyle.init) ?? .straight }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: GazeStyle.defaultsKey); applyGaze() }
    }
    /// Defaults to the direction of the first preferred language.
    private var writingDirection: WritingDirection {
        get {
            if let saved = UserDefaults.standard.string(forKey: WritingDirection.defaultsKey).flatMap(WritingDirection.init) { return saved }
            let language = Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
            return language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: WritingDirection.defaultsKey); applyGaze() }
    }
    /// Shows Browser in the menu and the panel on a Mac whose virtual camera works too.
    private var browserModeEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "browserModeEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "browserModeEnabled"); refresh() }
    }
    private let settings = SettingsWindow()
    private let whatsNew = WhatsNewWindow()
    private var selectedCameraID: String? { UserDefaults.standard.string(forKey: "sourceCameraID") }
    private let previewFeed = PreviewFeed(width: CameraContract.width, height: CameraContract.height)
    /// Frames for the browser extensions. Open in every mode but Off; it encodes
    /// only while a browser holds the Locked Gaze camera.
    private let browserFeed = BrowserFeed()
    private var browserFeedOpen = false
    private var retryItem: NSMenuItem!
    private var chromeItem: NSMenuItem!
    /// Browser and its Chrome setup appear only where they are needed: on a Mac whose device
    /// management blocks the virtual camera (or while Browser is still selected).
    /// Device management refused the camera extension (error 10). Pass-through and Locked Gaze
    /// stay unavailable until a retry succeeds; Browser and Preview keep working.
    private var virtualCameraBlocked: Bool {
        get { UserDefaults.standard.bool(forKey: "virtualCameraBlocked") }
        set { UserDefaults.standard.set(newValue, forKey: "virtualCameraBlocked"); rebuildRetryItem(); refresh() }
    }
    private lazy var camera = CameraSession(preview: previewFeed, browser: browserFeed)
    /// Runs for an open preview, or for a browser holding the camera, while Locked Gaze is off;
    /// it never publishes to the virtual camera.
    private lazy var previewCamera = CameraSession(preview: previewFeed, browser: browserFeed)
    private lazy var preview = PreviewWindow(feed: previewFeed)
    private let modePanel = ModePanel()
    /// How Away looks and moves.
    private var awaySettings = AwaySettings()
    private let centrePoint = CentrePointOverlay()
    /// The avatar of the moment Away shows, being made while the call already sees the photo.
    private var avatarBuild: (session: CameraSession, task: Task<AwayAvatar, Error>)?
    private struct PreviewRun { let sourceID: String?; var playsAway = false }
    private var previewRun: PreviewRun?
    /// Away from Browser: the preview session plays Away to browsers and the preview.
    private var browserAway = false
    private var previewSync: Task<Void, Never>?
    private let installer = ExtensionInstaller()
    private let permissions = PermissionPrompt()
    private lazy var lifecycle = CameraLifecycle(prepare: { [unowned self] in
        try PlatformRequirements.requireSupported()
        try await permissions.ensureCamera()
        try Task.checkCancellation()
        do { try await permissions.ensureExtension(installer) }
        catch let error as ExtensionInstaller.PolicyError { virtualCameraBlocked = true; throw error }
        virtualCameraBlocked = false
    }, start: { [unowned self] in
        // Activation owns the camera: the preview session stops first (see syncPreview).
        await previewSync?.value
        guard let resources = Bundle.main.resourceURL else { throw GazeError.message(String(localized: "Application resources are missing.")) }
        try await camera.start(models: resources.appendingPathComponent("Models"), sourceID: selectedCameraID)
    }, stop: { [unowned self] in await camera.stop() })
    // From Browser, Away plays in the session that feeds browsers; otherwise in the virtual
    // camera session, which feeds browsers too.
    private lazy var modes: GazeModeController = GazeModeController(lifecycle: lifecycle, enterAway: { [unowned self] in
        if modes.browsing { try await enterBrowserAway() } else { try await startAway(in: camera) }
    }, leaveAway: { [unowned self] in
        if modes.browsing { try await leaveBrowserAway() } else { try await camera.leaveAway() }
    }, endAway: { [unowned self] in await endBrowserAway() }) { [unowned self] on in camera.setCorrection(on) }
    private var state: CameraLifecycle.State { lifecycle.state }
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.applicationIconImage = AppArtwork.icon
        if CommandLine.arguments.contains("--check-extension-status") {
            Task {
                do {
                    let enabled = try await installer.currentExtensionEnabled()
                    print("Current camera extension enabled: \(enabled)")
                    exit(enabled ? 0 : 1)
                } catch { print("Extension status query failed: \(error)"); exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--watch-camera-publisher") {
            // Start from a host whose camera registry is already initialized.
            _ = CameraSession.availableCameras()
            Task {
                let publisher = CameraPublisherClient()
                var previous = ""
                for _ in 0..<600 {
                    let result: String
                    do {
                        try await installer.activate()
                        try await publisher.start()
                        result = "ready"
                    } catch {
                        publisher.stop()
                        result = "unavailable: \(error.localizedDescription)"
                    }
                    if result != previous {
                        print("Publisher host pid=\(getpid()): \(result)"); fflush(stdout)
                        previous = result
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                publisher.stop(); exit(0)
            }
            return
        }
        if CommandLine.arguments.contains("--check-camera-publisher") {
            Task {
                do {
                    try await installer.activate()
                    let publisher = CameraPublisherClient()
                    try await StartupRetry.run { try await publisher.start() }
                    var frame: CVPixelBuffer?
                    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
                    guard CVPixelBufferCreate(nil, CameraContract.width, CameraContract.height,
                        kCVPixelFormatType_32BGRA, attrs, &frame) == kCVReturnSuccess, let frame else {
                        throw GazeError.technical("Cannot allocate synthetic diagnostic frame")
                    }
                    CVPixelBufferLockBaseAddress(frame, [])
                    memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
                    CVPixelBufferUnlockBaseAddress(frame, [])
                    try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
                        do {
                            try publisher.send(frame) { error in
                                if let error { reply.resume(throwing: GazeError.message(error)) }
                                else { reply.resume() }
                            }
                        } catch { reply.resume(throwing: error) }
                    }
                    publisher.stop()
                    print("Camera publisher XPC start / synthetic IOSurface transfer / stop: OK")
                    exit(0)
                } catch {
                    print("Camera publisher check failed: \(error)")
                    exit(1)
                }
            }
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu(); menu.autoenablesItems = false
        menu.delegate = self
        for mode in GazeMode.allCases {
            let item = menu.addItem(withTitle: mode.title, action: #selector(chooseMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            modeItems.append(item)
        }
        menu.addItem(.separator())
        let source = menu.addItem(withTitle: String(localized: "Source Camera"), action: nil, keyEquivalent: "")
        source.image = NSImage(systemSymbolName: "video", accessibilityDescription: nil)
        cameraMenu.delegate = self
        source.submenu = cameraMenu
        let previewItem = menu.addItem(withTitle: String(localized: "Preview…"), action: #selector(showPreview), keyEquivalent: "")
        previewItem.image = NSImage(systemSymbolName: "rectangle.split.2x1", accessibilityDescription: nil)
        chromeItem = menu.addItem(withTitle: String(localized: "Set Up Google Chrome…"), action: #selector(setUpChrome), keyEquivalent: "")
        chromeItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        retryItem = menu.addItem(withTitle: String(localized: "Set Up Virtual Camera Again…"), action: #selector(retryVirtualCamera), keyEquivalent: "")
        retryItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        menu.addItem(.separator())
        let settingsItem = menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(.separator())
        let rateItem = menu.addItem(withTitle: String(localized: "🙏 Please Rate Our App"), action: #selector(rateApp), keyEquivalent: "")
        let quit = menu.addItem(withTitle: String(localized: "Quit Locked Gaze"), action: #selector(quit), keyEquivalent: "q")
        for item in modeItems + [previewItem, chromeItem!, retryItem!, settingsItem, rateItem, quit] { item.target = self }
        statusItem.menu = menu
        rebuildCameras()
        settings.model.setGazeStyle = { [weak self] in self?.gazeStyle = $0 }
        settings.model.setWritingDirection = { [weak self] in self?.writingDirection = $0 }
        settings.model.setBrowserEnabled = { [weak self] in self?.browserModeEnabled = $0 }
        applyGaze()
        GazeControlState.setMode = { [weak self] mode in
            guard let self else { throw GazeError.message(String(localized: "Locked Gaze is closing.")) }
            try await self.setMode(mode)
        }
        modes.onChange = { [weak self] in self?.refresh() }
        lifecycle.onChange = { [weak self] in
            guard let self else { return }
            modes.lifecycleChanged()
            refresh()
            if state == .starting || state == .stopping { preview.reset() }
            syncPreview()
        }
        camera.onFailure = { [weak self] error in
            guard let self else { return }
            Task { if await self.lifecycle.failed(error) { self.show(error) } }
        }
        previewCamera.onFailure = { [weak self] error in self?.previewFailed(error) }
        browserFeed.onDemandChange = { [weak self] _ in self?.syncPreview() }
        rebuildRetryItem()
        ChromeConnector.refreshSavedExtension()
        UserDefaults.standard.removeObject(forKey: "browserCameraEnabled")
        // IT may allow the extension later: a blocked Mac checks once per launch, without prompts.
        if virtualCameraBlocked {
            Task { if (try? await installer.currentExtensionEnabled()) == true { virtualCameraBlocked = false } }
        }
        preview.model.select = { [weak self] id in self?.chooseCamera(id) }
        preview.onOpen = { [weak self] in self?.updatePreviewCameras(); self?.syncPreview() }
        preview.onClose = { [weak self] in
            guard let self else { return }
            if preview.model.makingAway { centrePoint.close() }
            syncPreview()
        }
        preview.model.makeAway = { [weak self] in self?.makePreviewAway() }
        modePanel.model.choose = { [weak self] in self?.requestMode($0) }
        setAwayPreview(sound: nil)
        modePanel.model.select = { [weak self] id in self?.chooseCamera(id) }
        modePanel.onOpen = { [weak self] in self?.updatePanelCameras() }
        GazeControlState.showPanel = { [weak self] in self?.modePanel.show() }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updatePreviewCameras()
                    if self?.modePanel.isOpen == true { self?.updatePanelCameras() }
                }
            }
        }
        let launchedBefore = GazeControlState.hasPublishedState
        refresh()
        showWhatsNewAfterUpdate(launchedBefore: launchedBefore)
        // Browser needs no camera until a site asks, so it is restored at launch; the camera
        // modes start Off.
        if UserDefaults.standard.string(forKey: "restoredMode") == GazeMode.browser.rawValue {
            Task { try? await setMode(.browser) }
        }
        if CommandLine.arguments.contains("--show-about") { settings.show(tab: .about) }
    }
    private func refresh() {
        guard statusItem != nil else { return }
        syncSettings()
        let presentation = currentPresentation
        // Modes that need the virtual camera disappear where it is blocked, rather than stay grey.
        let blocked: [GazeMode] = virtualCameraBlocked ? GazeMode.allCases.filter { $0.usesVirtualCamera && $0 != presentation.mode } : []
        // Holding Option while opening the menu shows Browser on any Mac.
        let showsBrowser = virtualCameraBlocked || browserModeEnabled || presentation.mode == .browser || NSEvent.modifierFlags.contains(.option)
        let hidden = Set(blocked + (showsBrowser ? [] : [.browser]))
        for item in modeItems {
            let mode = (item.representedObject as? String).flatMap(GazeMode.init(rawValue:))
            item.state = mode == presentation.mode ? .on : .off
            item.isEnabled = presentation.canSwitch
            item.isHidden = mode.map(hidden.contains) ?? false
        }
        chromeItem?.isHidden = !showsBrowser
        // Browsers can use Locked Gaze in every mode but Off.
        let feedWanted = presentation.mode != .off && !terminating
        if feedWanted != browserFeedOpen {
            browserFeedOpen = feedWanted
            if feedWanted { browserFeed.start() } else { browserFeed.stop() }
        }
        statusItem.button?.image = MenuIcon.image(mode: presentation.iconMode)
        statusItem.button?.toolTip = "Locked Gaze — \(presentation.status)"
        statusItem.button?.setAccessibilityLabel("Locked Gaze — \(presentation.status)")
        // Accessory apps do not normally appear in the Dock. If macOS shows a
        // Dock tile, keep its badge in sync without changing activation policy.
        NSApp.dockTile.badgeLabel = presentation.dockBadge
        for item in cameraMenu.items where item.action == #selector(selectCamera(_:)) {
            item.isEnabled = presentation.canSwitch
        }
        preview.model.mode = presentation.iconMode
        preview.model.canSelect = presentation.canSwitch
        modePanel.model.mode = presentation.mode
        modePanel.model.canSwitch = presentation.canSwitch
        modePanel.model.hidden = hidden
        preview.model.browserOnly = virtualCameraBlocked
        modePanel.model.transition = presentation.canSwitch ? nil : presentation.status
        // Not the displayed status: the log reads the same in every language.
        let status = "\(presentation.mode.rawValue), \(state)"
        if loggedStatus != status {
            loggedStatus = status
            Logger(subsystem: CameraContract.appID, category: "Mode").notice("Status: \(status, privacy: .public)")
        }
        // Publish completed states; a request from the menu is published as it
        // is made (see chooseMode), so transitions in between add nothing.
        if (state == .idle || state == .active) && !modes.awayChanging || terminating {
            GazeControlState.publish(presentation.iconMode, virtualCameraBlocked: virtualCameraBlocked)
        }
    }
    func menuNeedsUpdate(_ menu: NSMenu) { rebuildCameras(); if menu === statusItem.menu { refresh() } }
    private func cameraChoices() -> [CameraChoice] {
        CameraSession.availableCameras().map {
            CameraChoice(id: $0.uniqueID, name: $0.localizedName, connected: $0.isConnected)
        }
    }
    private func rebuildCameras() {
        SourceCameraMenu.populate(cameraMenu, devices: cameraChoices(), selectedID: selectedCameraID,
                                  enabled: state == .idle || state == .active,
                                  target: self, action: #selector(selectCamera(_:)))
    }
    private func updatePreviewCameras() {
        guard preview.isOpen else { return }
        preview.model.cameras = cameraChoices()
        preview.model.selectedID = selectedCameraID
    }
    /// Also runs just before the panel opens, so it does not wait for the panel to be visible.
    private func updatePanelCameras() {
        let devices = CameraSession.availableCameras()
        let symbols = Dictionary(devices.map { ($0.uniqueID, PanelCameraList.symbol(for: $0.deviceType)) },
                                 uniquingKeysWith: { first, _ in first })
        modePanel.model.cameras = PanelCameraList.rows(
            cameras: devices.map { CameraChoice(id: $0.uniqueID, name: $0.localizedName, connected: $0.isConnected) },
            symbols: symbols, selectedID: selectedCameraID)
    }
    @objc private func selectCamera(_ item: NSMenuItem) { chooseCamera(item.representedObject as? String) }
    /// One source camera setting serves the menu, the panel, the preview and the virtual camera.
    private func chooseCamera(_ id: String?) {
        defer {
            updatePreviewCameras()
            if modePanel.isOpen { updatePanelCameras() }
        }
        guard state == .idle || state == .active, id != selectedCameraID else { return }
        UserDefaults.standard.set(id, forKey: "sourceCameraID")
        rebuildCameras()
        guard state == .active else { syncPreview(); return }
        Task { do { try await lifecycle.restart() } catch { show(error) } }
    }
    /// While Locked Gaze is off, an open preview runs its own camera session without the
    /// virtual camera. Steps run one at a time; activation waits for them to finish.
    private func syncPreview() {
        let previous = previewSync
        previewSync = Task { [weak self] in
            await previous?.value
            await self?.reconcilePreview()
        }
    }
    private func reconcilePreview() async {
        let wanted = (preview.isOpen || browserFeed.isWanted || browserAway) && state == .idle && !terminating
        // A session that played Away restarts live when Away ends.
        if let run = previewRun, !wanted || run.sourceID != selectedCameraID || (run.playsAway && !browserAway) {
            previewRun = nil
            await previewCamera.stop()
            // Stopped for another reason, such as a new source camera: Away ends with it.
            if run.playsAway && browserAway { endedBrowserAway(); return syncPreview() }
        }
        guard wanted, previewRun == nil else { return }
        previewRun = PreviewRun(sourceID: selectedCameraID)
        preview.reset()
        do {
            try PlatformRequirements.requireSupported()
            guard let resources = Bundle.main.resourceURL else { throw GazeError.message(String(localized: "Application resources are missing.")) }
            try await previewCamera.start(models: resources.appendingPathComponent("Models"),
                                          sourceID: selectedCameraID, publishing: false)
        } catch {
            previewRun = nil
            if !(error is CancellationError) { preview.fail(error) }
        }
    }
    private func previewFailed(_ error: Error) {
        preview.fail(error)
        let previous = previewSync
        previewSync = Task { [weak self] in
            await previous?.value
            guard let self, let run = previewRun else { return }
            previewRun = nil
            await previewCamera.stop()
            if run.playsAway && browserAway { endedBrowserAway() }
        }
    }
    /// The session playing Away to browsers stopped on its own; Browser shows again.
    private func endedBrowserAway() {
        browserAway = false
        modes.awayEnded()
    }
    @objc private func showPreview() { preview.show() }
    private func applyGaze() {
        for session in [camera, previewCamera] { session.setGaze(gazeStyle, direction: writingDirection) }
        syncSettings()
    }
    private func syncSettings() {
        let model = settings.model
        model.gazeStyle = gazeStyle; model.writingDirection = writingDirection
        model.browserEnabled = browserModeEnabled; model.browserRequired = virtualCameraBlocked
    }
    private func rebuildRetryItem() { retryItem?.isHidden = !virtualCameraBlocked }
    /// Right after device management refuses the virtual camera, offer the browser route.
    private func offerBrowser(_ error: ExtensionInstaller.PolicyError) {
        let alert = NSAlert(); alert.messageText = String(localized: "This Mac blocks the Locked Gaze camera")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "Use Locked Gaze in the Browser")); alert.addButton(withTitle: String(localized: "Not Now"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { do { try await setMode(.browser) } catch { show(error) } }
    }
    /// Asks macOS to install the camera extension again; it stays blocked while the policy does.
    @objc private func retryVirtualCamera() {
        Task {
            do {
                try await permissions.ensureExtension(installer)
                virtualCameraBlocked = false
                let alert = NSAlert(); alert.messageText = "Locked Gaze"
                alert.informativeText = String(localized: "The virtual camera is ready. Choose Pass-through or Locked Gaze to use it in other apps.")
                NSApp.activate(ignoringOtherApps: true); alert.runModal()
            } catch let error as ExtensionInstaller.PolicyError {
                virtualCameraBlocked = true; show(error)
            } catch { show(error) }
        }
    }
    @objc private func showSettings() { syncSettings(); settings.show() }
    @objc private func rateApp() { NSWorkspace.shared.open(AppStoreLinks.writeReview) }
    private func showWhatsNewAfterUpdate(launchedBefore: Bool) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let defaults = UserDefaults.standard
        if ReleaseNotes.shouldShow(lastLaunched: defaults.string(forKey: "lastLaunchedVersion"), current: version,
                                   launchedBefore: launchedBefore) {
            whatsNew.show(version: version)
        }
        defaults.set(version, forKey: "lastLaunchedVersion")
    }
    private var currentPresentation: CameraPresentation {
        CameraPresentation(state: state, correcting: modes.correcting, browsing: modes.browsing, away: modes.away,
                           awayChanging: modes.awayChanging || preview.model.makingAway, closing: terminating)
    }
    /// The preview plays the avatar with its own player. It hears the call only while Away does.
    private func setAwayPreview(sound: CallSound?) {
        preview.makeAwayPlayer = { [weak sound, settings = awaySettings, direction = writingDirection] avatar in
            guard let resources = Bundle.main.resourceURL else { throw GazeError.message(String(localized: "Application resources are missing.")) }
            return try AwayPlayer(moment: avatar.moment, models: ModelStore(directory: resources.appendingPathComponent("Models")),
                                  direction: direction, settings: settings, hearing: { [weak sound] in sound?.hearing ?? .init() }, avatar: avatar)
        }
    }
    /// Away begins: after a notice about the picture the person looks at the dot and blinks once, and
    /// the call sees that photo at once. The avatar, which makes the photo move, is made meanwhile.
    private func startAway(in session: CameraSession) async throws {
        let settings = awaySettings
        // Started first, so that the one-time question from macOS comes while the person is here.
        let sound = CallSound(settings: settings.speech)
        setAwayPreview(sound: sound)
        do {
            let (moment, build) = try await takeAwayMoment(in: session)
            avatarBuild?.task.cancel()
            avatarBuild = (session, build)
            try await session.enterAway(moment, direction: writingDirection, settings: settings, sound: sound)
        } catch {
            centrePoint.close()
            avatarBuild?.task.cancel(); avatarBuild = nil
            throw error
        }
    }
    /// Shows the notice and the dot, and returns the photo with the avatar being made from it.
    private func takeAwayMoment(in session: CameraSession) async throws -> (AwayMoment, Task<AwayAvatar, Error>) {
        guard let resources = Bundle.main.resourceURL else { throw GazeError.message(String(localized: "Application resources are missing.")) }
        let models = resources.appendingPathComponent("Models")
        // The models load while the person looks at the dot.
        let store = Task.detached(priority: .userInitiated) { try ModelStore(directory: models, models: ModelStore.avatarModels) }
        guard await centrePoint.askToGetReady() else { throw CancellationError() }
        centrePoint.showDot()
        let moment = try await session.captureAwayMoment(settings: awaySettings.picker)
        centrePoint.finish()
        return (moment, Task.detached(priority: .userInitiated) {
            let avatar = try AwayAvatar.build(from: moment, store: try await store.value)
            try Task.checkCancellation()
            return avatar
        })
    }
    /// Away was chosen in the preview before there is an avatar: makes one for the preview only.
    /// The mode, and with it what calls see, stays as it is.
    private func makePreviewAway() {
        guard !preview.model.makingAway, currentPresentation.canSwitch else { return }
        // Away is on and its avatar is nearly ready: the preview plays that one.
        guard !modes.away else { return preview.showAway(photo: nil) }
        let session = state == .active ? camera : previewCamera
        preview.model.makingAway = true; refresh()
        Task {
            do {
                defer { preview.model.makingAway = false; refresh() }
                let (moment, build) = try await takeAwayMoment(in: session)
                // Closing the preview meanwhile is a Cancel: the photo is dropped.
                guard preview.isOpen else { return build.cancel() }
                preview.showAway(photo: moment.photo)
                preview.awayAvatar = try await build.value
            } catch {
                centrePoint.close()
                if preview.awayAvatar == nil { preview.model.showsAway = false }
                if preview.isOpen { show(error) }
            }
        }
    }
    /// Away is on: its photo begins to move as soon as the avatar is ready. Without an avatar a
    /// still photo would stay in the call, so Away ends and says why.
    private func animateAway() {
        guard let (session, build) = avatarBuild else { return }
        Task.detached { [weak self] in
            do {
                let avatar = try await build.value
                try await session.showAvatar(avatar)
                await MainActor.run { [weak self] in self?.preview.awayAvatar = avatar }
            } catch {
                await self?.awayFailed(error, build: build)
            }
        }
    }
    private func awayFailed(_ error: Error, build: Task<AwayAvatar, Error>) async {
        guard let current = avatarBuild, current.task == build, modes.away, !build.isCancelled else { return }
        do { try await setMode(modes.browsing ? .browser : modes.correcting ? .lockedGaze : .passThrough) } catch { show(error) }
        show(error)
    }
    /// Away from Browser: the preview session starts (if no browser holds it yet), shows Away and
    /// rests the camera; it keeps running for browsers until Away ends.
    private func enterBrowserAway() async throws {
        browserAway = true
        syncPreview(); await previewSync?.value
        do {
            guard previewRun != nil else { throw GazeError.message(String(localized: "The camera did not start. Check the source camera, then choose Away again.")) }
            try await startAway(in: previewCamera)
            previewRun?.playsAway = true
        } catch {
            browserAway = false; syncPreview()
            throw error
        }
    }
    private func leaveBrowserAway() async throws {
        try await previewCamera.leaveAway()
        previewRun?.playsAway = false
        browserAway = false; syncPreview()
    }
    private func endBrowserAway() async {
        browserAway = false
        syncPreview(); await previewSync?.value
    }
    /// Away replaces only the video. macOS does not say whether the user is muted inside the
    /// call, so while a microphone is in use, ask the user to check.
    private func warnAboutMicrophone() {
        guard MicrophoneActivity.inUse() else { return }
        let alert = NSAlert(); alert.messageText = String(localized: "Your microphone is in use")
        alert.informativeText = String(localized: "Make sure you have muted it in the call, to avoid awkward situations. Away replaces only your video.")
        // macOS draws a critical alert as a large warning sign with this icon as its badge, so the
        // reminder does not look like an ordinary message.
        alert.alertStyle = .critical
        if let microphone = NSImage(systemSymbolName: "mic.circle.fill", accessibilityDescription: String(localized: "Microphone"))?
            .withSymbolConfiguration(.init(pointSize: 56, weight: .semibold).applying(.init(paletteColors: [.white, .systemRed]))) {
            alert.icon = microphone
        }
        alert.addButton(withTitle: String(localized: "OK")); NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
    @objc private func chooseMode(_ item: NSMenuItem) {
        guard let mode = (item.representedObject as? String).flatMap(GazeMode.init(rawValue:)) else { return }
        requestMode(mode)
    }
    /// A mode chosen in the menu or the panel.
    private func requestMode(_ mode: GazeMode) {
        guard currentPresentation.canSwitch else { return }
        // Show the request in Control Center while the menu or panel is still in use: macOS
        // applies a menu bar app's control reloads at once only while it is in the
        // foreground. The outcome is published again when the transition completes.
        GazeControlState.publish(mode, virtualCameraBlocked: virtualCameraBlocked)
        Task {
            do { try await setMode(mode) }
            catch let error as ExtensionInstaller.PolicyError { if !terminating { offerBrowser(error) } }
            catch { if !terminating { show(error) } }
        }
    }
    /// A rejected request republishes the current mode, so Control Center does not keep
    /// showing the mode that was asked for.
    private func setMode(_ mode: GazeMode) async throws {
        do { try await applyMode(mode) } catch { refresh(); throw error }
    }
    private func applyMode(_ mode: GazeMode) async throws {
        guard !terminating else { throw GazeError.message(String(localized: "Locked Gaze is closing.")) }
        guard !preview.model.makingAway else { throw GazeError.message(String(localized: "The camera is changing state. Try again in a moment.")) }
        if mode.usesVirtualCamera && virtualCameraBlocked {
            refresh()
            throw GazeError.message(String(localized: "This Mac blocks the Locked Gaze virtual camera, so \(mode.title) is unavailable. Choose Browser to use Locked Gaze in meetings in your web browser, or choose Set Up Virtual Camera Again in the menu after your IT administrator allows it."))
        }
        if mode == .away && !modes.away {
            if virtualCameraBlocked {
                // Without the virtual camera, Away plays to browsers only, from Browser.
                if !modes.browsing { try await modes.set(.browser) }
            } else {
                guard state == .active && !modes.browsing else {
                    throw GazeError.message(String(localized: "Away starts from Pass-through or Locked Gaze. Choose one of them first, then Away."))
                }
            }
            try await modes.set(.away)
            animateAway()
            // From the run loop, not from this task: the main queue keeps running under the alert.
            RunLoop.main.perform { [weak self] in MainActor.assumeIsolated { self?.warnAboutMicrophone() } }
            return
        }
        try await modes.set(mode)
        UserDefaults.standard.set(mode == .browser ? mode.rawValue : nil, forKey: "restoredMode")
        // The first time Browser is chosen in this copy of the app, offer to connect Chrome.
        if mode == .browser && !ChromeConnector.isConnected && !UserDefaults.standard.bool(forKey: "chromeConnectDeclined") {
            let alert = NSAlert(); alert.messageText = String(localized: "Set Up Google Chrome?")
            alert.informativeText = String(localized: "To use Locked Gaze in web meetings in Chrome (Google Meet, Microsoft Teams, Zoom and others), add the Locked Gaze extension to Chrome. In Safari, turn on Locked Gaze Camera in Safari Settings > Extensions instead. You can do this later from the menu.")
            alert.addButton(withTitle: String(localized: "Set Up Chrome…")); alert.addButton(withTitle: String(localized: "Not Now"))
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn { ChromeConnector.setUp() }
            else { UserDefaults.standard.set(true, forKey: "chromeConnectDeclined") }
        }
    }
    @objc private func setUpChrome() { ChromeConnector.setUp() }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationDidBecomeActive(_ notification: Notification) {
        // Alerts and permission windows bring the app forward; resynchronize the
        // control then, e.g. after an activation requested from the menu failed.
        GazeControlState.reload()
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        refresh()
        permissions.cancel()
        centrePoint.close()
        NSApp.abortModal()
        Task {
            await lifecycle.shutdown()
            syncPreview()
            await previewSync?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    private func show(_ error: Error) {
        guard !(error is CancellationError), !terminating else { return }
        let alert = NSAlert(); alert.messageText = "Locked Gaze"; alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK")); NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
