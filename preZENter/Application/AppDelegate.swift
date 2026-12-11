import Cocoa
import CoreAudio
import CoreGraphics

@NSApplicationMain
final class AppDelegate: NSObject {

    private enum BackgroundCapturePermissionRequest {
        case notRequested
        case requesting
        case finished
    }

    @IBOutlet private weak var window: NSWindow!
    @IBOutlet private weak var liveContentIndicator: NSTextField!
    @IBOutlet private weak var presentationStatusIndicator: NSButton!
    @IBOutlet private weak var timerText: NSTextField!
    @IBOutlet private weak var deviceTimeText: NSTextField!
    @IBOutlet private weak var contentChooser: NSTabView!

    private var catalog = ContentSourceCatalog()
    private var selectedSource: ContentSource?
    private var recentlyPresentedSources: [(source: ContentSource, title: String)] = []
    private static let recentSourceLimit = 4
    private let sourceDiscovery = ContentSourceDiscovery()

    private lazy var presentationCoordinator: PresentationCoordinator = {
        let coordinator = PresentationCoordinator()
        coordinator.onSourceLost = { [weak self] source in
            self?.handleSourceLost(source)
        }
        coordinator.onPresentedSourceChanged = { [weak self] source in
            guard let self = self else { return }
            self.updatePresentationStatus(isPresenting: source != nil)
            if let source = source { self.recordRecentlyPresentedSource(source) }
        }
        return coordinator
    }()
    private var nextLiveWindowCascadePoint = NSPoint.zero
    private let systemSwitcher = SystemSwitcher()
    private let presenterTimer = PresenterTimer()
    private let menuBarShortcuts = MenuBarShortcuts()
    private let appEnvironmentController = AppEnvironmentController()
    private let permissionCoordinator = PermissionCoordinator()
    private var backgroundCapturePermissionRequest = BackgroundCapturePermissionRequest.notRequested
    private lazy var settingsWindowController = SettingsWindowController()
    private var isTimerRunning = false
    private var deviceTimeRefreshTimer: Timer?

    private let deviceTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var contentAutoRefreshTimer: Timer?
    private static let autoRefreshInterval: TimeInterval = 2.0
    private var gridRefreshID: UInt64 = 0

    private var windowGridView: ContentGridView?
    private var screenGridView: ContentGridView?
    private var videoGridView: ContentGridView?
    private var iOSDeviceGridView: ContentGridView?

}

private extension AppDelegate {

    // MARK: - Control Panel actions

    @IBAction func getLatestRelease(_ sender: AnyObject) {
        guard let url = URL(string: "https://github.com/homeofhx/preZENter/releases/latest") else { return }
        NSWorkspace.shared.open(url)
    }

    @IBAction func presenterTimerButtonPressed(_ sender: Any) {
        startOrStopPresenterTimer()
    }

    @IBAction func showScreenList(_ sender: NSButton) {
        let menu = NSMenu(title: "Select a Display")
        let items = NSScreen.screens.enumerated().map { (systemSwitcher.displayName(for: $0.element), $0.offset) }
        updateSubMenuItems(menu, from: items, emptyMessage: "No displays found", action: #selector(menuBarScreenSwitcherHandler(_:)))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.frame.height), in: sender)
    }

    @IBAction func showAudioOutputDeviceList(_ sender: NSButton) {
        let menu = NSMenu(title: "Select an Audio Output Device")
        let items = systemSwitcher.audioOutputDeviceIDs().map { (systemSwitcher.audioOutputDeviceName(deviceID: $0), Int($0)) }
        updateSubMenuItems(menu, from: items, emptyMessage: "No audio output devices found", action: #selector(menuBarAudioOutputDeviceHandler(_:)))

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.frame.height), in: sender)
    }

    @IBAction func showSettings(_ sender: Any) {
        presentSettings()
    }

    @IBAction func stopPresenting(_ sender: Any) {
        transitionToSource(nil)
    }

}

private extension AppDelegate {

    // MARK: - Content discovery

    func reloadContentSources(forceUIRefresh: Bool = false) {
        let sourceBeforeRefresh = selectedSource
        let catalogChanged = catalog.merge(sourceDiscovery.discover())
        if catalogChanged || forceUIRefresh {
            refreshMenuBarItems()
            refreshAllGrids()
        }

        updateConnectedCaptureDeviceActivity()
        if let source = sourceBeforeRefresh, !catalog.contains(source) { handleSourceLost(source) }
    }

    @objc func captureDeviceActivitySettingChanged(_ notification: Notification) {
        if !ApplicationSettings.shared.keepsCaptureDevicesActive,
           backgroundCapturePermissionRequest == .finished {
            backgroundCapturePermissionRequest = .notRequested
        }
        updateConnectedCaptureDeviceActivity()
    }

    func updateConnectedCaptureDeviceActivity() {
        let keepsActive = ApplicationSettings.shared.keepsCaptureDevicesActive
        let canKeepActive = keepsActive && backgroundCapturePermissionRequest == .finished
            && permissionCoordinator.hasCameraPermission
        presentationCoordinator.updateConnectedCaptureDevices(in: catalog, keepsActive: canKeepActive)

        guard keepsActive, backgroundCapturePermissionRequest == .notRequested,
              !catalog.videoDevices.isEmpty || !catalog.iOSDevices.isEmpty else { return }

        backgroundCapturePermissionRequest = .requesting
        permissionCoordinator.ensureCaptureDevicePermissions { [weak self] _ in
            guard let self = self else { return }
            self.backgroundCapturePermissionRequest = ApplicationSettings.shared.keepsCaptureDevicesActive ? .finished : .notRequested
            self.updateConnectedCaptureDeviceActivity()
        }
    }

}

private extension AppDelegate {

    // MARK: - Source selection

    func selectSource(_ source: ContentSource) {
        permissionCoordinator.ensurePermissions(for: source) { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.syncAllGridsToSelection()
                return
            }
            self.selectPermittedSource(source)
        }
    }

    func selectPermittedSource(_ source: ContentSource) {
        guard catalog.contains(source), catalog.title(for: source) != nil else {
            handleSourceLost(source)
            return
        }

        transitionToSource(source)
    }

    func handleSourceLost(_ source: ContentSource) {
        guard selectedSource == source else { return }
        transitionToSource(nil)
    }

    func transitionToSource(_ source: ContentSource?) {
        selectedSource = source
        syncAllGridsToSelection()
        if source != nil && liveWindows.isEmpty { createLiveWindow() }

        let title = source.flatMap { catalog.title(for: $0) } ?? ""
        let presentationName = source.flatMap { catalog.presentationName(for: $0) }
        liveContentIndicator.stringValue = title.isEmpty ? "Nothing" : AppDelegate.truncatedContentName(title)
        menuBarShortcuts.updatePresentingIndicator(with: presentationName ?? "")
        presentationCoordinator.transition(to: source, sourceName: presentationName)
    }

}

extension AppDelegate {

    // MARK: - Menu bar actions

    @objc func menuBarPresenterTimerHandler() {
        startOrStopPresenterTimer()
    }

    @objc func menuBarWindowHandler(_ sender: NSMenuItem) {
        guard let source = sourceFromMenu(sender, kind: .applicationWindow) else { return }
        selectSourceFromMenu(source)
    }

    @objc func menuBarRecentContentHandler(_ sender: NSMenuItem) {
        guard let source = sender.representedObject as? ContentSource, catalog.contains(source) else { return }
        selectSourceFromMenu(source)
    }

    private func selectSourceFromMenu(_ source: ContentSource) {
        guard source.kind == .applicationWindow else {
            selectSource(source)
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if #available(macOS 14.0, *) {
                NSApp.activate()
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
            self.selectSource(source)
        }
    }

    @objc func menuBarDevHandler(_ sender: NSMenuItem) {
        if let source = sourceFromMenu(sender, kind: .videoDevice) { selectSource(source) }
    }

    @objc func menuBarIOSDeviceHandler(_ sender: NSMenuItem) {
        if let source = sourceFromMenu(sender, kind: .iOSDevice) { selectSource(source) }
    }

    @objc func menuBarScreenHandler(_ sender: NSMenuItem) {
        if let source = sourceFromMenu(sender, kind: .screen) { selectSource(source) }
    }

    @objc func menuBarScreenSwitcherHandler(_ sender: NSMenuItem) {
        if let liveWindow = liveWindowForDisplayMove() { systemSwitcher.moveLiveWindow(liveWindow, toScreenAt: sender.tag) }
    }

    @objc func menuBarAudioOutputDeviceHandler(_ sender: NSMenuItem) {
        systemSwitcher.setAudioOutputDevice(AudioDeviceID(sender.tag))
    }

    @objc func menuBarStopPresentingHandler() {
        stopPresenting(self)
    }

    @IBAction func newLiveWindow(_ sender: Any?) {
        createLiveWindow()
    }

    @IBAction func showAllLiveWindows(_ sender: Any?) {
        guard let frontmostWindow = frontmostLiveWindow else { return }

        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }

        for liveWindow in liveWindows {
            if liveWindow.isMiniaturized { liveWindow.deminiaturize(sender) }
            liveWindow.orderFront(sender)
        }
        frontmostWindow.makeKeyAndOrderFront(sender)
    }

    @IBAction func closeAllLiveWindows(_ sender: Any?) {
        for liveWindow in liveWindows { liveWindow.close() }
    }

    private func sourceFromMenu(_ item: NSMenuItem, kind: ContentSourceKind) -> ContentSource? {
        guard item.tag > 0 else { return nil }
        return catalog.source(kind: kind, at: item.tag - 1)
    }

}

private extension AppDelegate {

    // MARK: - Presentation UI

    var liveWindows: [NSWindow] {
        return presentationCoordinator.liveWindows.compactMap { $0.window }
    }

    var frontmostLiveWindow: NSWindow? {
        let windows = liveWindows
        return NSApp.orderedWindows.first { windows.contains($0) } ?? windows.last
    }

    @discardableResult
    func createLiveWindow() -> NSWindow? {
        let controller = LiveWindow()
        guard let liveWindow = controller.window else { return nil }
        let cascadePoint = liveWindows.isEmpty ? .zero : nextLiveWindowCascadePoint
        nextLiveWindowCascadePoint = liveWindow.cascadeTopLeft(from: cascadePoint)
        liveWindow.delegate = self
        presentationCoordinator.addLiveWindow(controller)
        controller.showWindow(nil)
        return liveWindow
    }

    func liveWindowForDisplayMove() -> NSWindow? {
        let liveWindow = frontmostLiveWindow ?? createLiveWindow()
        if liveWindow?.isMiniaturized == true { liveWindow?.deminiaturize(nil) }
        return liveWindow
    }

    func presentSettings() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        settingsWindowController.show()
    }

    func promptToMoveLiveWindow(to displayID: CGDirectDisplayID) {
        guard let targetScreen = NSScreen.screens.first(where: { $0.displayID == displayID }) else { return }

        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        window.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.messageText = "Move Live Window to \(systemSwitcher.displayName(for: targetScreen))?"
        alert.addButton(withTitle: "Move")
        alert.addButton(withTitle: "Not Now")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn,
                  let self = self,
                  let screen = NSScreen.screens.first(where: { $0.displayID == displayID }) else { return }
            if let liveWindow = self.liveWindowForDisplayMove() { self.systemSwitcher.moveLiveWindow(liveWindow, to: screen) }
        }
    }

    func handleExternalDisplayConnected(_ displayID: CGDirectDisplayID) {
        guard let targetScreen = NSScreen.screens.first(where: { $0.displayID == displayID }) else { return }
        if ApplicationSettings.shared.automaticallyMovesLiveWindow {
            if let liveWindow = liveWindowForDisplayMove() {
                systemSwitcher.moveLiveWindowToFullScreen(liveWindow, to: targetScreen)
            }
        } else if ApplicationSettings.shared.promptsForExternalDisplay {
            promptToMoveLiveWindow(to: displayID)
        }
    }

    func updatePresentationStatus(isPresenting: Bool) {
        presentationStatusIndicator.image = NSImage(named: isPresenting ? NSImage.statusAvailableName : NSImage.statusUnavailableName)
        presentationStatusIndicator.toolTip = isPresenting ? "Presenting content" : "Not presenting content"
        menuBarShortcuts.updatePresentationStatus(isPresenting: isPresenting)
    }

    static func truncatedContentName(_ name: String) -> String {
        guard name.count > 50 else { return name }
        return String(name.prefix(50)) + "..."
    }

}

private extension AppDelegate {

    // MARK: - Content menus

    func recordRecentlyPresentedSource(_ source: ContentSource) {
        guard let title = catalog.title(for: source) else { return }
        recentlyPresentedSources.removeAll { $0.source == source }
        recentlyPresentedSources.insert((source, title), at: 0)
        if recentlyPresentedSources.count > AppDelegate.recentSourceLimit { recentlyPresentedSources.removeLast() }
    }

    func refreshMenuBarItems() {
        updateSubMenuItems(menuBarShortcuts.windowSubMenu,
                           from: catalog.windows.enumerated().map { ($0.element.title, $0.offset + 1) },
                           emptyMessage: ContentSourceKind.applicationWindow.emptyStateMessage,
                           action: #selector(menuBarWindowHandler(_:)))
        updateSubMenuItems(menuBarShortcuts.screenSubMenu,
                           from: catalog.screens.enumerated().map { ($0.element.title, $0.offset + 1) },
                           emptyMessage: ContentSourceKind.screen.emptyStateMessage,
                           action: #selector(menuBarScreenHandler(_:)))
        updateSubMenuItems(menuBarShortcuts.deviceSubMenu,
                           from: catalog.videoDevices.enumerated().map { ($0.element.name, $0.offset + 1) },
                           emptyMessage: ContentSourceKind.videoDevice.emptyStateMessage,
                           action: #selector(menuBarDevHandler(_:)))
        updateSubMenuItems(menuBarShortcuts.iOSDeviceSubMenu,
                           from: catalog.iOSDevices.enumerated().map { ($0.element.name, $0.offset + 1) },
                           emptyMessage: ContentSourceKind.iOSDevice.emptyStateMessage,
                           action: #selector(menuBarIOSDeviceHandler(_:)))

        let displays = NSScreen.screens.enumerated().map { (systemSwitcher.displayName(for: $0.element), $0.offset) }
        updateSubMenuItems(menuBarShortcuts.displaySubMenu,
                           from: displays,
                           emptyMessage: "No displays found",
                           action: #selector(menuBarScreenSwitcherHandler(_:)))

        let audioDevices = systemSwitcher.audioOutputDeviceIDs().map { (systemSwitcher.audioOutputDeviceName(deviceID: $0), Int($0)) }
        updateSubMenuItems(menuBarShortcuts.audioOutputSubMenu,
                           from: audioDevices,
                           emptyMessage: "No audio output devices found",
                           action: #selector(menuBarAudioOutputDeviceHandler(_:)))
    }

    func updateSubMenuItems(_ menu: NSMenu, from items: [(title: String, tag: Int)], emptyMessage: String, action: Selector) {
        menu.removeAllItems()

        guard !items.isEmpty else {
            let emptyItem = NSMenuItem(title: emptyMessage, action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return
        }

        for item in items {
            let menuItem = NSMenuItem(title: item.title, action: action, keyEquivalent: "")
            menuItem.target = self
            menuItem.tag = item.tag
            menu.addItem(menuItem)
        }
    }

}

private extension AppDelegate {

    // MARK: - Content grids

    func setupContentGrids() {
        for tabItem in contentChooser.tabViewItems {
            guard let contentView = tabItem.view else { continue }
            let scrollView = NSScrollView(frame: contentView.bounds)
            scrollView.autoresizingMask = [.width, .height]
            scrollView.hasVerticalScroller = false
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder

            let gridView = ContentGridView(frame: NSRect(origin: .zero, size: contentView.bounds.size))
            scrollView.documentView = gridView
            contentView.addSubview(scrollView)

            switch tabItem.label {
            case "App Window": windowGridView = gridView
            case "Screen": screenGridView = gridView
            case "Video Device": videoGridView = gridView
            case "iOS Device": iOSDeviceGridView = gridView
            default: break
            }
        }
    }

    func refreshAllGrids() {
        gridRefreshID &+= 1
        let refreshID = gridRefreshID
        let snapshot = catalog
        refreshWindowGrid(snapshot: snapshot, refreshID: refreshID)
        refreshScreenGrid(snapshot: snapshot, refreshID: refreshID)
        refreshVideoDeviceGrid(snapshot: snapshot)
        refreshIOSDeviceGrid(snapshot: snapshot)
    }

    func refreshWindowGrid(snapshot: ContentSourceCatalog, refreshID: UInt64) {
        guard let grid = windowGridView else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak grid] in
            let thumbnails = snapshot.windows.map { window in
                CGWindowListCreateImage(.null,
                                        .optionIncludingWindow,
                                        window.windowID,
                                        [.bestResolution, .boundsIgnoreFraming]).map { NSImage(cgImage: $0, size: .zero) }
            }
            DispatchQueue.main.async {
                guard let self = self,
                      let grid = grid,
                      self.gridRefreshID == refreshID else { return }
                let items = zip(snapshot.windows, thumbnails).map { window, thumbnail in
                    let appIcon = window.ownerPID.flatMap { NSRunningApplication(processIdentifier: $0)?.icon }
                    return ContentGridView.Item(name: window.title, thumbnail: thumbnail, appIcon: appIcon)
                }
                grid.populateGridItems(items: items,
                                       selectedIndex: self.selectedIndex(in: snapshot, kind: .applicationWindow),
                                       emptyMessage: ContentSourceKind.applicationWindow.emptyStateMessage) {
                    [weak self] index in
                    guard let source = snapshot.source(kind: .applicationWindow, at: index) else { return }
                    self?.selectSource(source)
                }
            }
        }
    }

    func refreshScreenGrid(snapshot: ContentSourceCatalog, refreshID: UInt64) {
        guard let grid = screenGridView else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak grid] in
            let items = snapshot.screens.map { screen in
                let thumbnail = CGDisplayCreateImage(screen.displayID).map { NSImage(cgImage: $0, size: .zero) }
                return ContentGridView.Item(name: screen.title, thumbnail: thumbnail)
            }
            DispatchQueue.main.async {
                guard let self = self,
                      let grid = grid,
                      self.gridRefreshID == refreshID else { return }
                grid.populateGridItems(items: items,
                                       selectedIndex: self.selectedIndex(in: snapshot, kind: .screen),
                                       emptyMessage: ContentSourceKind.screen.emptyStateMessage) {
                    [weak self] index in
                    guard let source = snapshot.source(kind: .screen, at: index) else { return }
                    self?.selectSource(source)
                }
            }
        }
    }

    func refreshVideoDeviceGrid(snapshot: ContentSourceCatalog) {
        guard let grid = videoGridView else { return }
        let thumbnail = ContentSourceCardView.videoDevThumbnail(size: NSSize(width: 160, height: 90))
        let items = snapshot.videoDevices.map { ContentGridView.Item(name: $0.name, thumbnail: thumbnail) }
        grid.populateGridItems(items: items,
                               selectedIndex: selectedIndex(in: snapshot, kind: .videoDevice),
                               emptyMessage: ContentSourceKind.videoDevice.emptyStateMessage) {
            [weak self] index in
            guard let source = snapshot.source(kind: .videoDevice, at: index) else { return }
            self?.selectSource(source)
        }
    }

    func refreshIOSDeviceGrid(snapshot: ContentSourceCatalog) {
        guard let grid = iOSDeviceGridView else { return }
        let thumbnail = ContentSourceCardView.iOSDeviceThumbnail(size: NSSize(width: 160, height: 90))
        let items = snapshot.iOSDevices.map { ContentGridView.Item(name: $0.name, thumbnail: thumbnail) }
        grid.populateGridItems(items: items,
                               selectedIndex: selectedIndex(in: snapshot, kind: .iOSDevice),
                               emptyMessage: ContentSourceKind.iOSDevice.emptyStateMessage) {
            [weak self] index in
            guard let source = snapshot.source(kind: .iOSDevice, at: index) else { return }
            self?.selectSource(source)
        }
    }

    func selectedIndex(in snapshot: ContentSourceCatalog, kind: ContentSourceKind) -> Int? {
        guard let selectedSource = selectedSource,
              selectedSource.kind == kind else { return nil }
        return snapshot.index(of: selectedSource)
    }

    func syncAllGridsToSelection() {
        windowGridView?.deselectAll()
        screenGridView?.deselectAll()
        videoGridView?.deselectAll()
        iOSDeviceGridView?.deselectAll()
        guard let source = selectedSource,
              let index = catalog.index(of: source) else { return }

        switch source.kind {
        case .applicationWindow: windowGridView?.selectContentCard(at: index)
        case .screen: screenGridView?.selectContentCard(at: index)
        case .videoDevice: videoGridView?.selectContentCard(at: index)
        case .iOSDevice: iOSDeviceGridView?.selectContentCard(at: index)
        }
    }

}

private extension AppDelegate {

    // MARK: - Timer

    func setupDeviceClock() {
        updateDeviceTime()
        deviceTimeRefreshTimer?.invalidate()

        let now = Date().timeIntervalSinceReferenceDate
        let nextSecond = Date(timeIntervalSinceReferenceDate: now.rounded(.down) + 1.0)
        let timer = Timer(fire: nextSecond, interval: 1.0, repeats: true) { [weak self] _ in
            self?.updateDeviceTime()
        }

        deviceTimeRefreshTimer = timer
        RunLoop.current.add(timer, forMode: .common)
    }

    func updateDeviceTime() {
        deviceTimeText.stringValue = deviceTimeFormatter.string(from: Date())
    }

    func setupPresenterTimer() {
        presenterTimer.onTick = { [weak self] timeString in
            DispatchQueue.main.async {
                self?.timerText.stringValue = timeString
                self?.menuBarShortcuts.updateMenuBarTimer(with: timeString)
            }
        }
    }

    func startOrStopPresenterTimer() {
        isTimerRunning.toggle()
        timerText.font = .systemFont(ofSize: 20.0, weight: isTimerRunning ? .bold : .regular)
        isTimerRunning ? presenterTimer.startTimer() : presenterTimer.pauseTimer()
    }

}

// MARK: - App lifecycle

extension AppDelegate: NSApplicationDelegate {

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.delegate = self
        permissionCoordinator.presentingWindow = window
        NotificationCenter.default.addObserver(self,
                                               selector: #selector(captureDeviceActivitySettingChanged(_:)),
                                               name: .captureDeviceActivityDidChange,
                                               object: ApplicationSettings.shared)
        presentationStatusIndicator.isEnabled = false
        (presentationStatusIndicator.cell as? NSButtonCell)?.imageDimsWhenDisabled = false
        updatePresentationStatus(isPresenting: false)
        menuBarShortcuts.menuBarItem.menu?.delegate = self

        setupDeviceClock()
        setupPresenterTimer()
        setupContentGrids()
        reloadContentSources(forceUIRefresh: true)
        startContentAutoRefresh()
        appEnvironmentController.onExternalDisplayConnected = { [weak self] displayID in
            self?.handleExternalDisplayConnected(displayID)
        }
        appEnvironmentController.start()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.permissionCoordinator.ensureScreenCapturePermission { [weak self] granted in
                guard let self = self, granted else { return }
                self.reloadContentSources(forceUIRefresh: true)
            }
        }
    }

    private func startContentAutoRefresh() {
        contentAutoRefreshTimer?.invalidate()
        contentAutoRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: AppDelegate.autoRefreshInterval,
            repeats: true) { [weak self] _ in
                self?.reloadContentSources()
        }
        if let timer = contentAutoRefreshTimer { RunLoop.current.add(timer, forMode: .common) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard presentationCoordinator.isPresenting else { return .terminateNow }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Do you really want to quit preZENter?"
        alert.addButton(withTitle: "Quit!")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: .captureDeviceActivityDidChange, object: ApplicationSettings.shared)
        contentAutoRefreshTimer?.invalidate()
        deviceTimeRefreshTimer?.invalidate()
        presenterTimer.pauseTimer()
        appEnvironmentController.stop()
        presentationCoordinator.shutdown()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard liveWindows.contains(where: { $0.isMiniaturized }) else { return true }
        showAllLiveWindows(sender)
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard liveWindows.contains(where: { $0.isMiniaturized }) else { return nil }

        let menu = NSMenu()
        let liveWindowItem = NSMenuItem(title: "Show all Live Windows", action: #selector(showAllLiveWindows(_:)), keyEquivalent: "")
        liveWindowItem.target = self
        menu.addItem(liveWindowItem)
        return menu
    }

}

extension AppDelegate: NSMenuDelegate {

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenuBarItems()
        let recentItems = recentlyPresentedSources.map { entry in
            let currentTitle = catalog.title(for: entry.source)
            return (source: entry.source, title: currentTitle ?? entry.title, isAvailable: currentTitle != nil)
        }
        menuBarShortcuts.updateRecentContents(recentItems, target: self)
        menuBarShortcuts.toggleMenuItem?.title = isTimerRunning ? "Pause Timer" : (presenterTimer.totalSeconds > 0 ? "Resume Timer" : "Start Timer")
    }

}

extension AppDelegate: NSWindowDelegate {

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        NSApp.terminate(sender)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow,
              closingWindow !== window else { return }
        presentationCoordinator.removeLiveWindow(closingWindow)
    }

}
