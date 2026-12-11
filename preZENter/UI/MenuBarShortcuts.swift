import Cocoa

final class MenuBarShortcuts {
    
    var toggleMenuItem: NSMenuItem?
    let windowSubMenu = NSMenu()
    let deviceSubMenu = NSMenu()
    let iOSDeviceSubMenu = NSMenu()
    let screenSubMenu = NSMenu()
    let displaySubMenu = NSMenu()
    let audioOutputSubMenu = NSMenu()
    
    let menuBarItem: NSStatusItem
    private var currentPresentedContentText: NSMenuItem?
    private let recentContentsSeparator = NSMenuItem.separator()
    private var recentContentItems: [NSMenuItem] = []
    
    private var timerText = ""
    private var isPresenting = false
    
    init() {
        menuBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = menuBarItem.button {
            let icon = NSImage(named: NSImage.Name("MenuBarIcon"))
            icon?.isTemplate = true
            icon?.size = NSSize(width: 60, height: 18)
            button.image = icon
            button.imagePosition = .imageLeft
        }
        
        updateMenuBarTitle()
        setupMenu()
    }
    
    func updateMenuBarTimer(with timeString: String) {
        timerText = timeString
        updateMenuBarTitle()
    }
    
    func updatePresentationStatus(isPresenting: Bool) {
        self.isPresenting = isPresenting
        updateMenuBarTitle()
        currentPresentedContentText?.image = presentationStatusIndicator()
    }
    
    private func presentationStatusIndicator() -> NSImage? {
        return NSImage(named: isPresenting ? NSImage.statusAvailableName : NSImage.statusUnavailableName)
    }
    
    private func updateMenuBarTitle() {
        guard let button = menuBarItem.button else { return }
        let font = button.font ?? NSFont.menuBarFont(ofSize: 0)
        let statusIcon = NSTextAttachment()
        statusIcon.image = presentationStatusIndicator()
        statusIcon.bounds = NSRect(x: 0, y: (font.capHeight - 16) / 2, width: 16, height: 16)
        let title = NSMutableAttributedString(string: " ")
        title.append(NSAttributedString(attachment: statusIcon))
        if !timerText.isEmpty { title.append(NSAttributedString(string: " " + timerText)) }
        title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
        button.attributedTitle = title
    }
    
    func updatePresentingIndicator(with sourceName: String) {
        let title = sourceName.isEmpty ? "Select something to present..." : "Presenting \(sourceName)"
        currentPresentedContentText?.title = title
    }

    func updateRecentContents(_ contents: [(source: ContentSource, title: String, isAvailable: Bool)], target: AppDelegate) {
        guard let menu = menuBarItem.menu else { return }
        recentContentItems.forEach { menu.removeItem($0) }
        let insertionIndex = menu.index(of: recentContentsSeparator)

        recentContentItems = contents.map { content in
            let action = content.isAvailable ? #selector(AppDelegate.menuBarRecentContentHandler(_:)) : nil
            let item = NSMenuItem(title: content.title, action: action, keyEquivalent: "")
            item.target = target
            item.representedObject = content.source
            item.isEnabled = content.isAvailable
            return item
        }
        if recentContentItems.isEmpty {
            let emptyItem = NSMenuItem(title: "No recently presented content", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            recentContentItems = [emptyItem]
        }
        for (offset, item) in recentContentItems.enumerated() { menu.insertItem(item, at: insertionIndex + offset) }
    }
    
    private func setupMenu() {
        let menu = NSMenu()
        
        let presentingIndicator = NSMenuItem(title: "Select something to present...", action: nil, keyEquivalent: "")
        presentingIndicator.image = presentationStatusIndicator()
        presentingIndicator.isEnabled = false
        menu.addItem(presentingIndicator)
        self.currentPresentedContentText = presentingIndicator
        
        menu.addItem(NSMenuItem.separator())
        
        let recentContentsHeading = NSMenuItem(title: "Recently presented contents:", action: nil, keyEquivalent: "")
        recentContentsHeading.isEnabled = false
        menu.addItem(recentContentsHeading)
        menu.addItem(recentContentsSeparator)
        
        let windowItem = NSMenuItem(title: "Application Windows", action: nil, keyEquivalent: "")
        windowItem.submenu = windowSubMenu
        menu.addItem(windowItem)
        
        let screenItem = NSMenuItem(title: "Screens", action: nil, keyEquivalent: "")
        screenItem.submenu = screenSubMenu
        menu.addItem(screenItem)
        
        let deviceItem = NSMenuItem(title: "Video Capture Devices", action: nil, keyEquivalent: "")
        deviceItem.submenu = deviceSubMenu
        menu.addItem(deviceItem)
        
        let iOSDeviceItem = NSMenuItem(title: "iOS Device", action: nil, keyEquivalent: "")
        iOSDeviceItem.submenu = iOSDeviceSubMenu
        menu.addItem(iOSDeviceItem)
        
        menu.addItem(NSMenuItem.separator())

        let timerButton = NSMenuItem(title: "Start Timer", action: #selector(AppDelegate.menuBarPresenterTimerHandler), keyEquivalent: "")
        timerButton.target = nil
        menu.addItem(timerButton)
        self.toggleMenuItem = timerButton

        menu.addItem(NSMenuItem.separator())
        
        let displayItem = NSMenuItem(title: "Present On...", action: nil, keyEquivalent: "")
        displayItem.submenu = displaySubMenu
        menu.addItem(displayItem)
        
        let audioOutputItem = NSMenuItem(title: "Audio Output To...", action: nil, keyEquivalent: "")
        audioOutputItem.submenu = audioOutputSubMenu
        menu.addItem(audioOutputItem)
        
        menu.addItem(NSMenuItem.separator())
        
        let stopPresentingItem = NSMenuItem(title: "Stop Presenting", action: #selector(AppDelegate.menuBarStopPresentingHandler), keyEquivalent: "")
        stopPresentingItem.target = nil
        menu.addItem(stopPresentingItem)
        
        menuBarItem.menu = menu
    }
    
}
