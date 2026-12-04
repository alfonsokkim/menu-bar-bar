import AppKit
@preconcurrency import ApplicationServices
import ServiceManagement
import SwiftUI
import QuartzCore
import TrayCore
import os

@main
struct TrayApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = TrayController()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class TrayController: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var items: [MenuItem] = []
    @Published var isArranging = false
    @Published var screenAccess = false
    @Published var accessibilityAccess = false
    @Published var message = ""
    @Published var wallpaper: WallpaperSnapshot?
    @Published var rowHeight: CGFloat = NSStatusBar.system.thickness
    @Published var shelfJoinHeight: CGFloat = 0
    @Published var shelfPresented = false
    @Published var shelfOriginX: CGFloat = 0
    private(set) var shelfPresentationRevision = 0
    private(set) var animatesShelf = true
    @Published var isRefreshing = false
    private var trigger: NSStatusItem!
    private var divider: NSStatusItem!
    private var panel: ShelfPanel?
    private var shelfFrameTarget: CGRect?
    private let chevron = ChevronView()
    private var shelfIsAnimating = false
    private var refreshPending = false
    private var settings: NSWindow?
    private var timer: Timer?
    private var menuBarVisibilityTimer: Timer?
    private var outsideMonitor: Any?
    private var keyMonitor: Any?
    var itemFrames: [UInt32: CGRect] = [:]
    private var isPresentingBundledMenu = false
    private let bundledMenuPresenter = BundledMenuPresenter()
    private var activePopupID: UInt32?
    private var activationTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var moveTask: Task<Void, Never>?
    /// Opens a bundled item without an accessible menu from the visible menu
    /// bar, then returns it. Closing the shelf does not cancel it.
    private var borrowTask: Task<Void, Never>?
    /// Borrows still running, including one waiting for an earlier return.
    private var activeBorrows = 0
    /// A move awaited by its caller, such as a borrow or revealing a new item.
    private var awaitedMoveActive = false
    /// Apps whose popup toggles on the mouse-down that starts a native move.
    private var mouseDownToggleApps: Set<pid_t> = []
    private var isMovingNatively: Bool { moveTask != nil || awaitedMoveActive }
    @Published var movingItemID: UInt32?
    @Published var shelfDraggedItemID: UInt32?
    @Published var shelfDropIndicatorX: CGFloat?
    @Published var availableToBundle: [AvailableStatusItem] = []
    private let dragMonitor = StatusDragMonitor()
    private var savedShelfOrder = UserDefaults.standard.stringArray(forKey: "shelfItemOrder") ?? []
    private var nativeDrag: (item: StatusWindow, start: CGPoint, target: CGRect, moved: Bool, keyCount: UInt32)?
    private var shelfDropContext: (bar: CGRect, trigger: StatusWindow)?

    private var notifications: [NSObjectProtocol] = []
    private var menuOwnerObservation: NSKeyValueObservation?
    private var menuTitles: MenuBarTitleMeasurement?
    private var menuTitleTask: Task<Void, Never>?
    private var menuTitleRevision = 0
    private var menuTitleUnsupportedOwner: pid_t?
    private var scanTask: Task<Void, Never>?
    private var sources: [SourceItem] = []
    private var sourceTransitionItems: [MenuItem] = []
    private var triggerFrame = CGRect.zero
    /// Status items seen so far, so a newly launched app's icon can be moved
    /// out of the bundle instead of appearing hidden in it.
    private var newItems = NewStatusItemTracker(
        known: UserDefaults.standard.stringArray(forKey: TrayController.knownItemsKey),
        alsoKnown: UserDefaults.standard.stringArray(forKey: "shelfItemOrder") ?? [])
    private var revealTask: Task<Void, Never>?
    private var launchCheckTask: Task<Void, Never>?
    private var newItemsWaitingSince: TimeInterval?
    /// New items left in the bundle, marked in the shelf until it is next opened.
    @Published var newItemKeys: Set<String> = []
    @Published var revealsNewItems = UserDefaults.standard.object(forKey: TrayController.revealNewItemsKey) as? Bool ?? true

    func applicationDidFinishLaunching(_ notification: Notification) {
        trigger = NSStatusBar.system.statusItem(withLength: 28)
        trigger.autosaveName = "Tray.Trigger"
        if let button = trigger.button {
            chevron.frame.origin = CGPoint(x: button.bounds.midX - 9, y: button.bounds.midY - 9)
            chevron.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
            button.addSubview(chevron)
        }
        trigger.button?.toolTip = "Menu Bar Bar. Click to open, right-click for options."
        trigger.button?.target = self
        trigger.button?.action = #selector(toggle)
        trigger.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        divider = NSStatusBar.system.statusItem(withLength: 18)
        divider.autosaveName = "Tray.Divider"
        divider.button?.toolTip = "Command-drag the icons you want in Tray to the LEFT of this divider."
        divider.button?.target = self
        divider.button?.action = #selector(showSettings)

        isArranging = !UserDefaults.standard.bool(forKey: "hasFinishedSetup")
        updateDivider()
        dragMonitor.handle = { [weak self] phase, point, command in
            self?.handleNativeDrag(phase, at: point, command: command)
        }
        dragMonitor.start()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                if event.type == .leftMouseDown && event.modifierFlags.contains(.command) { return }
                guard let self, !self.isMovingNatively, self.shelfDraggedItemID == nil, !self.isPresentingBundledMenu, !self.triggerFrame.contains(NSEvent.mouseLocation),
                      !self.pointerIsInsidePopup() else { return }
                self.hideShelf()
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                if let token = event.cgEvent?.getIntegerValueField(.eventSourceUserData), StatusItemMover.isMoveEvent(token) { return event }
                if self?.isMovingNatively == true { return event }
            }
            if self?.shelfDraggedItemID != nil {
                if event.type == .keyDown && event.keyCode == 53 { self?.cancelDrag() }
                return event
            }
            if self?.isPresentingBundledMenu == true { return event }
            if event.type == .keyDown && event.keyCode == 53 &&
                self?.panel?.isVisible == true {
                self?.hideShelf(animated: false)
                return nil
            }
            if event.type != .keyDown && event.window !== self?.panel && event.window !== self?.trigger.button?.window {
                self?.hideShelf()
            }
            return event
        }
        notifications.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideShelf(animated: false); self?.refresh() }
        })
        notifications.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideShelf(animated: false) }
        })
        notifications.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleNewItemChecks() }
        })
        menuOwnerObservation = NSWorkspace.shared.observe(\.menuBarOwningApplication) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.menuTitleUnsupportedOwner = nil
                self?.invalidateMenuTitles()
            }
        }
        if isArranging { showSettings() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let borrowTask else { return .terminateNow }
        // Put a borrowed item back in the bundle before the divider collapses.
        borrowTask.cancel()
        var replied = false
        let reply = {
            guard !replied else { return }
            replied = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await borrowTask.value
            reply()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { MainActor.assumeIsolated { reply() } }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        dragMonitor.stop()
        menuOwnerObservation?.invalidate()
        menuOwnerObservation = nil
        menuTitleTask?.cancel()
        menuTitleTask = nil
        menuTitles = nil
        divider.length = 18
        activationTask?.cancel()
        commandTask?.cancel()
        moveTask?.cancel()
        revealTask?.cancel()
        launchCheckTask?.cancel()
        timer?.invalidate()
        menuBarVisibilityTimer?.invalidate()
        if let outsideMonitor { NSEvent.removeMonitor(outsideMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    private func updateDivider() {
        let length: CGFloat = isArranging ? 18 : 10000
        if divider.length != length {
            sourceTransitionItems = items
            scanTask?.cancel()
            scanTask = nil
        }
        divider.length = length
        divider.button?.image = isArranging ? NSImage(systemSymbolName: "line.diagonal", accessibilityDescription: "Tray divider") : nil
        updateChevron(animated: false)
    }

    private func invalidateMenuTitles(revision: Int? = nil) {
        if let revision, revision != menuTitleRevision { return }
        menuTitleRevision += 1
        menuTitleTask?.cancel()
        menuTitleTask = nil
        menuTitles = nil
        // Drop the overlap immediately. Re-enable it only after a monitored,
        // current measurement arrives from the background reader.
        if let panel, panel.isVisible { layoutShelf(panel, refreshWallpaper: false) }
        ensureMenuTitles()
    }

    private func ensureMenuTitles() {
        guard let owner = NSWorkspace.shared.menuBarOwningApplication,
              owner.processIdentifier != menuTitleUnsupportedOwner,
              menuTitles?.ownerPID != owner.processIdentifier, menuTitleTask == nil else { return }
        let pid = owner.processIdentifier
        let revision = menuTitleRevision
        menuTitleTask = Task { [weak self] in
            let result = await MenuBarTitleObservation.measure(ownerPID: pid) { [weak self] event in
                guard let self, revision == self.menuTitleRevision else { return }
                if case .unsupportedLayout = event { self.menuTitleUnsupportedOwner = pid }
                self.invalidateMenuTitles(revision: revision)
            }
            guard let self, !Task.isCancelled, revision == self.menuTitleRevision else { return }
            self.menuTitleTask = nil
            guard NSWorkspace.shared.menuBarOwningApplication?.processIdentifier == pid else {
                self.invalidateMenuTitles()
                return
            }
            self.menuTitles = result
            if self.shelfIsAnimating {
                self.refreshPending = true
            } else if let panel = self.panel, panel.isVisible {
                self.layoutShelf(panel, refreshWallpaper: false)
            }
        }
    }

    func refresh() {
        ensureMenuTitles()
        guard !shelfIsAnimating else { refreshPending = true; return }
        screenAccess = CGPreflightScreenCaptureAccess()
        accessibilityAccess = AXIsProcessTrusted()
        if accessibilityAccess && scanTask == nil && movingItemID == nil && shelfDraggedItemID == nil {
            isRefreshing = true
            let apps = NSWorkspace.shared.runningApplications.filter { $0.isFinishedLaunching && !$0.isTerminated && $0.activationPolicy != .prohibited }
                .map { SourceApp(pid: $0.processIdentifier, name: $0.localizedName ?? "Menu item") }
            scanTask = Task { [weak self] in
                if self?.sourceTransitionItems.isEmpty == false {
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                }
                let sources = await MenuAccessibility.scan(apps)
                guard !Task.isCancelled, let self else { return }
                self.sources = sources
                self.sourceTransitionItems = []
                self.scanTask = nil
                self.isRefreshing = false
                self.updateItems()
                self.checkForNewItems()
            }
        }
        updateItems()
    }

    private func updateItems() {
        guard !shelfIsAnimating else { refreshPending = true; return }
        guard shelfDraggedItemID == nil, movingItemID == nil else { return }
        guard let frame = MenuItems.frame(of: divider.button?.window, title: "Tray.Divider") else { return }
        availableToBundle = StatusWindow.all().compactMap { window in
            guard window.frame.width < 500, window.frame.minX >= frame.maxX - 1,
                  abs(window.frame.midY - frame.midY) < 3,
                  let source = sources.first(where: { abs($0.frame.midX - window.frame.midX) < 3 && abs($0.frame.midY - window.frame.midY) < 3 }),
                  source.pid != ProcessInfo.processInfo.processIdentifier,
                  !["Clock", "BentoBox-0", "AudioVideoModule"].contains(window.title) else { return nil }
            return AvailableStatusItem(window: window, name: source.name)
        }
        let latest = MenuItems.read(divider: frame, captureImages: screenAccess && (panel?.isVisible == true || isArranging), sources: sources, knownItems: sourceTransitionItems)
        let previousIDs = items.map(\.id)
        if !latest.isEmpty || scanTask == nil {
            items = ShelfOrder.indices(for: latest.map(\.orderKey), saved: savedShelfOrder).map { latest[$0] }
        }
        if let panel, panel.isVisible {
            layoutShelf(panel, animateResize: previousIDs != items.map(\.id))
        }
    }

    private var isGeneratedMoveClick: Bool {
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDown || event.type == .leftMouseUp,
              let mouseEvent = event.cgEvent else { return false }
        return StatusItemMover.isMoveEvent(mouseEvent.getIntegerValueField(.eventSourceUserData))
    }

    @objc private func toggle() {
        guard !isMovingNatively, !isGeneratedMoveClick else { return }
        if NSApp.currentEvent?.type == .rightMouseUp || NSEvent.modifierFlags.contains(.option) {
            showMenu()
            return
        }
        if isArranging && !items.isEmpty {
            finishSetup()
            return
        }
        if shelfPresented { hideShelf(); return }
        let shelf: ShelfPanel
        if let panel {
            shelf = panel
        } else {
            shelf = ShelfPanel()
            panel = shelf
        }
        animatesShelf = NSApp.currentEvent?.type != .keyDown && NSApp.currentEvent?.type != .keyUp
        // Capture the current space before opening, so the first frame follows
        // fullscreen backdrops as well as the desktop. Reuse the icon cache.
        WallpaperBackdrop.invalidateScrim()
        layoutShelf(shelf)
        // Layout can synchronously update a retained SwiftUI host. Publish the
        // new revision only once that work is finished and opening can begin.
        shelfPresentationRevision += 1
        shelfIsAnimating = true
        refreshPending = true
        shelfPresented = true
        let needsContent = !(shelf.contentView is ShelfHostingView)
        // Mount only after opening state is established. An initial closed
        // SwiftUI callback must never dismiss the host being opened.
        if needsContent { shelf.contentView = ShelfHostingView(controller: self) }
        shelf.makeKeyAndOrderFront(nil)
        // Fullscreen can retract its menu bar without changing spaces. Watch
        // only while open, including during native menu tracking.
        menuBarVisibilityTimer?.invalidate()
        let visibilityTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shelfPresented, let screen = self.panel?.screen else { return }
                if MenuBarGeometry.window(for: screen) == nil { self.hideShelf(animated: false) }
            }
        }
        menuBarVisibilityTimer = visibilityTimer
        RunLoop.main.add(visibilityTimer, forMode: .common)
        updateChevron(animated: animatesShelf)
    }

    private func layoutShelf(_ shelf: ShelfPanel, animateResize: Bool = false, refreshWallpaper: Bool = true) {
        guard let window = trigger.button?.window,
              var screen = window.screen ?? NSScreen.main else { return }
        var anchor = window.frame
        // Synthetic native movement can briefly reveal another display's menu
        // bar. Keep an open shelf on its original display through that handoff.
        let retainedAnchor = shelf.isVisible && shelfPresented && !triggerFrame.isEmpty ? triggerFrame : nil
        if let retainedAnchor {
            anchor = retainedAnchor
            screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) }) ?? screen
        }
        if let hostedFrame = MenuItems.frame(of: window, title: "Tray.Trigger", preferVisible: true), let main = NSScreen.screens.first {
            let candidate = CGRect(x: hostedFrame.minX, y: main.frame.maxY - hostedFrame.maxY, width: hostedFrame.width, height: hostedFrame.height)
            if retainedAnchor == nil || screen.frame.contains(CGPoint(x: candidate.midX, y: candidate.midY)) {
                anchor = candidate
                screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) }) ?? screen
            }
        }
        let barFrame = MenuBarGeometry.frame(for: screen)
        rowHeight = barFrame?.height ?? max(NSStatusBar.system.thickness, anchor.height)
        let width: CGFloat = items.isEmpty ? rowHeight * 8 : items.reduce(0) {
            $0 + ShelfSurface.cellWidth(itemWidth: $1.frame.width)
        }
        let menuBarBottom = barFrame.flatMap { value in NSScreen.screens.first.map { $0.frame.maxY - value.maxY } } ?? anchor.minY
        triggerFrame = anchor
        var layoutScreen = screen.frame
        shelfJoinHeight = 0
        if let barFrame, let menuTitles,
           menuTitles.ownerPID == NSWorkspace.shared.menuBarOwningApplication?.processIdentifier,
           let area = MenuBarGeometry.statusArea(menuBar: menuTitles.menuBar, titles: menuTitles.titles, targetBar: barFrame),
           area.width >= 2 * ShelfSurface.flare + rowHeight + 16 {
            layoutScreen = CGRect(x: area.minX, y: screen.frame.minY,
                                  width: area.width, height: screen.frame.height)
            shelfJoinHeight = ShelfSurface.joinHeight(rowHeight: rowHeight)
        }
        let frame = ShelfSurface.frame(anchor: anchor, screen: layoutScreen, menuBarBottom: menuBarBottom,
                                       bodyWidth: width, height: rowHeight, scale: screen.backingScaleFactor)
        // Keep the body flush. The extra area above it fades out the native
        // background shadow behind status windows, without moving the icon row.
        let panelFrame = ShelfSurface.panelFrame(body: frame, joinHeight: shelfJoinHeight)
        let targetChanged = shelfFrameTarget != panelFrame
        let shouldAnimate = animateResize && shelfPresented && shelf.isVisible &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if targetChanged || !shelf.isVisible {
            shelfFrameTarget = panelFrame
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                    shelf.animator().setFrame(panelFrame, display: true)
                }
            } else {
                shelf.setFrame(panelFrame, display: true)
            }
        }
        shelfOriginX = anchor.midX - frame.minX
        if !screenAccess {
            wallpaper = nil
        } else if refreshWallpaper || wallpaper?.frame.contains(panelFrame) != true {
            wallpaper = WallpaperBackdrop.snapshot(for: panelFrame, screen: screen,
                                                   panel: shelf.isVisible ? CGWindowID(shelf.windowNumber) : nil)
        }
    }

    func hideShelf(animated: Bool = true) {
        menuBarVisibilityTimer?.invalidate()
        menuBarVisibilityTimer = nil
        cancelDrag()
        moveTask?.cancel()
        activationTask?.cancel()
        bundledMenuPresenter.cancel()
        activePopupID = nil
        guard panel?.isVisible == true || shelfPresented else { return }
        guard shelfPresented || !animated else { return }
        if shelfPresented && !newItemKeys.isEmpty {
            // The user has now seen the new icons in the shelf.
            newItemKeys.subtract(items.map(\.orderKey))
            updateNewItemBadge()
        }
        shelfPresentationRevision += 1
        animatesShelf = animated
        shelfIsAnimating = animated
        shelfPresented = false
        updateChevron(animated: animated)
        if !animated { finishShelfTransition(revision: shelfPresentationRevision) }
    }

    func finishShelfTransition(revision: Int) {
        guard revision == shelfPresentationRevision else { return }
        shelfIsAnimating = false
        if !shelfPresented { panel?.orderOut(nil) }
        if refreshPending {
            refreshPending = false
            refresh()
        }
    }

    private func updateChevron(animated: Bool) {
        chevron.setOpen(shelfPresented, animated: animated)
        trigger.button?.setAccessibilityLabel(shelfPresented ? "Close Menu Bar Bar" : "Open Menu Bar Bar")
    }

    func arrange() {
        activationTask?.cancel()
        isArranging = true
        updateDivider()
        hideShelf(animated: false)
        showSettings()
    }

    func finishSetup() {
        let wasArranging = isArranging
        UserDefaults.standard.set(true, forKey: "hasFinishedSetup")
        isArranging = false
        updateDivider()
        settings?.orderOut(nil)
        message = ""
        if wasArranging {
            hideShelf(animated: false)
            toggle()
        }
    }

    func previewShelf() { toggle() }

    private func pointerIsInsidePopup() -> Bool {
        guard let id = activePopupID, let primary = NSScreen.screens.first,
              let info = MenuItems.windowInfo(onScreenOnly: true).first(where: { ($0[kCGWindowNumber as String] as? UInt32) == id }),
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return false }
        let point = NSEvent.mouseLocation
        return frame.contains(CGPoint(x: point.x, y: primary.frame.maxY - point.y))
    }

    private func quartzPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
    }

    private func visibleTrigger() -> StatusWindow? {
        guard let frame = MenuItems.frame(of: trigger.button?.window, title: "Tray.Trigger", preferVisible: true) else { return nil }
        return StatusWindow.all().first { $0.frame == frame }
    }

    private func cancelDrag() {
        nativeDrag = nil
        shelfDropContext = nil
        shelfDraggedItemID = nil
        shelfDropIndicatorX = nil
        trigger.button?.highlight(false)
    }

    private func handleNativeDrag(_ phase: StatusDragMonitor.Phase, at point: CGPoint, command: Bool) {
        if phase == .cancelled { cancelDrag(); moveTask?.cancel(); return }
        guard !isMovingNatively, shelfDraggedItemID == nil else { return }
        let point = quartzPoint(point)
        // A keypress during the native drag cancels our drop handling. Reading
        // the aggregate counter catches Escape without observing typed keys.
        if let drag = nativeDrag, phase != .began,
           drag.keyCount != CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown) {
            cancelDrag()
            return
        }
        switch phase {
        case .began:
            nativeDrag = nil
            guard command, let trigger = visibleTrigger(),
                  let item = StatusWindow.all().first(where: { $0.frame.contains(point) && $0.frame.height <= 64 && $0.frame.width < 500 }),
                  item.id != trigger.id, item.title != "Tray.Divider", item.title != Bundle.main.bundleIdentifier,
                  abs(item.frame.midY - trigger.frame.midY) < 3,
                  !["Clock", "BentoBox-0", "AudioVideoModule"].contains(item.title) else { return }
            nativeDrag = (item, point, trigger.frame, false, CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown))
        case .moved:
            guard var drag = nativeDrag else { return }
            drag.moved = drag.moved || StatusDragGeometry.isDrag(from: drag.start, to: point)
            if let trigger = visibleTrigger() { drag.target = trigger.frame }
            nativeDrag = drag
            self.trigger.button?.highlight(drag.moved && drag.target.contains(point))
        case .ended:
            guard let drag = nativeDrag else { return }
            nativeDrag = nil
            self.trigger.button?.highlight(false)
            guard drag.moved, drag.target.insetBy(dx: -2, dy: 0).contains(point) else { return }
            self.trigger.button?.highlight(true)
            // Let the user's native mouse-up finish before starting our move.
            moveTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch {
                    self?.moveTask = nil
                    self?.trigger.button?.highlight(false)
                    return
                }
                guard let self else { return }
                self.moveTask = nil
                self.bundleStatusItem(drag.item)
                if self.moveTask == nil { self.trigger.button?.highlight(false) }
            }
        case .cancelled: break
        }
    }

    func beginShelfDrag(_ id: UInt32) -> Bool {
        guard accessibilityAccess, shelfPresented, movingItemID == nil, shelfDraggedItemID == nil,
              items.contains(where: { $0.id == id }) else { return false }
        activationTask?.cancel()
        bundledMenuPresenter.cancel()
        nativeDrag = nil
        shelfDropContext = currentShelfDropContext()
        shelfDraggedItemID = id
        return true
    }

    private func shelfReorderSlot(_ id: UInt32, at point: CGPoint) -> ShelfReorderSlot? {
        guard shelfPresented, let panel, panel.isVisible else { return nil }
        let local = CGPoint(x: point.x - panel.frame.minX, y: panel.frame.maxY - point.y)
        let viewport = CGRect(x: ShelfSurface.flare, y: shelfJoinHeight,
                              width: max(0, panel.frame.width - 2 * ShelfSurface.flare), height: rowHeight)
        let cells = items.compactMap { item in
            itemFrames[item.id].map { ShelfDragCell(id: item.id, frame: $0) }
        }
        return StatusDragGeometry.reorderSlot(for: id, at: local, viewport: viewport, cells: cells)
    }

    @discardableResult
    func updateShelfDrag(at point: CGPoint, imageFrame: CGRect? = nil) -> Bool {
        guard let id = shelfDraggedItemID else { shelfDropIndicatorX = nil; return false }
        if menuBarDropTarget(at: point, imageFrame: imageFrame) != nil {
            shelfDropIndicatorX = nil
            return false
        }
        let slot = shelfReorderSlot(id, at: point)
        shelfDropIndicatorX = slot?.indicatorX
        return slot != nil
    }

    func finishShelfDrag(_ id: UInt32, at point: CGPoint, imageFrame: CGRect?, mouseReleased: Bool) {
        guard shelfDraggedItemID == id else { return }
        defer { shelfDropContext = nil }
        shelfDraggedItemID = nil
        shelfDropIndicatorX = nil
        guard mouseReleased, shelfPresented, items.contains(where: { $0.id == id }) else { return }
        shelfDropContext = currentShelfDropContext()
        let dropTarget = menuBarDropTarget(at: point, imageFrame: imageFrame)
        shelfDropContext = nil
        if dropTarget == nil, let slot = shelfReorderSlot(id, at: point) {
            reorderShelfItem(id, beside: slot.targetID, before: slot.onLeft)
            return
        }
        guard let source = StatusWindow.current(id),
              items.contains(where: { $0.id == id && $0.pid == source.pid }) else { return }
        guard let (drop, bar, trigger) = dropTarget else { return }
        let target: StatusWindow
        let side: StatusItemMover.Side
        if drop.x < trigger.frame.minX {
            target = trigger
            side = .left
        } else {
            let candidates = StatusWindow.all().filter {
                $0.id != id && $0.title != "Tray.Divider" && $0.frame.width < 500 &&
                abs($0.frame.midY - bar.midY) < 3 && $0.frame.minX >= trigger.frame.minX &&
                $0.frame.maxX <= bar.maxX
            }
            guard let nearest = candidates.min(by: { abs($0.frame.midX - drop.x) < abs($1.frame.midX - drop.x) }) else { return }
            target = nearest
            side = drop.x < nearest.frame.midX ? .left : .right
        }
        guard let nativeTarget = counterpart(of: target, beside: source) else { return }
        moveItem(source, beside: nativeTarget, side: side)
    }

    private func menuBarDropTarget(at point: CGPoint, imageFrame: CGRect?) -> (CGPoint, CGRect, StatusWindow)? {
        guard let context = shelfDropContext else { return nil }
        let pointer = quartzPoint(point)
        let image = imageFrame.map {
            CGRect(x: $0.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - $0.maxY,
                   width: $0.width, height: $0.height)
        }
        let shelf = panel.map {
            CGRect(x: $0.frame.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - $0.frame.maxY + shelfJoinHeight,
                   width: $0.frame.width, height: rowHeight)
        }
        guard let drop = StatusDragGeometry.menuBarDropPoint(pointer: pointer, image: image,
                                                            bar: context.bar, trigger: context.trigger.frame, shelf: shelf) else { return nil }
        return (drop, context.bar, context.trigger)
    }

    private func currentShelfDropContext() -> (bar: CGRect, trigger: StatusWindow)? {
        guard let trigger = visibleTrigger(),
              let bar = NSScreen.screens.compactMap({ MenuBarGeometry.frame(for: $0) }).first(where: {
                  $0.contains(CGPoint(x: trigger.frame.midX, y: trigger.frame.midY))
              }) else { return nil }
        return (bar, trigger)
    }

    private func reorderShelfItem(_ id: UInt32, beside target: UInt32, before: Bool) {
        let reordered = ShelfOrder.moving(id, beside: target, before: before, in: items.map(\.id))
        guard reordered != items.map(\.id) else { return }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        items = reordered.compactMap { byID[$0] }
        let currentKeys = items.map(\.orderKey).filter { !$0.isEmpty }
        let currentSet = Set(currentKeys)
        savedShelfOrder = currentKeys + savedShelfOrder.filter { !currentSet.contains($0) }
        UserDefaults.standard.set(savedShelfOrder.filter { !$0.hasPrefix("session:") }, forKey: "shelfItemOrder")
        message = ""
        trigger.button?.toolTip = "Menu Bar Bar. Click to open, right-click for options."
    }

    private func controlOnRow(of source: StatusWindow, divider: Bool) -> StatusWindow? {
        let title = divider ? "Tray.Divider" : "Tray.Trigger"
        let control = divider ? self.divider : self.trigger
        let expectedWidth = MenuItems.frame(of: control?.button?.window, title: title)?.width
        let candidates = StatusWindow.all().filter {
            abs($0.frame.midY - source.frame.midY) < 3 &&
            ($0.title == title || ($0.title == Bundle.main.bundleIdentifier &&
                abs($0.frame.width - (expectedWidth ?? -1)) < 1))
        }
        return candidates.first(where: { $0.title == title }) ?? (candidates.count == 1 ? candidates.first : nil)
    }

    private func counterpart(of target: StatusWindow, beside source: StatusWindow) -> StatusWindow? {
        if abs(target.frame.midY - source.frame.midY) < 3 { return target }
        if target.id == visibleTrigger()?.id { return controlOnRow(of: source, divider: false) }
        let sourceApp = sources.first { abs($0.frame.midX - target.frame.midX) < 3 && abs($0.frame.midY - target.frame.midY) < 3 }
        let bundleID = sourceApp.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier }
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: target.title).first?.bundleIdentifier
        guard let bundleID else { return nil }
        let matches = StatusWindow.all().filter {
            $0.title == bundleID && abs($0.frame.midY - source.frame.midY) < 3 && abs($0.frame.width - target.frame.width) < 1
        }
        // Multiple identical extras from one app are ambiguous. Leave the item
        // in its original location instead of selecting the wrong neighbor.
        return matches.count == 1 ? matches.first : nil
    }

    func bundleStatusItem(_ original: StatusWindow) {
        guard let item = StatusWindow.current(original.id), item.pid == original.pid,
              let target = controlOnRow(of: item, divider: true) else { return }
        moveItem(item, beside: target, side: .left) { [weak self] in
            guard let self else { return }
            if self.isArranging {
                UserDefaults.standard.set(true, forKey: "hasFinishedSetup")
                self.isArranging = false
                self.updateDivider()
            }
            self.message = ""
        }
    }

    func moveToMenuBar(_ item: MenuItem) {
        guard !isMovingNatively, let source = StatusWindow.current(item.id),
              let target = controlOnRow(of: source, divider: false) else { return }
        moveItem(source, beside: target, side: .right)
    }

    private func moveItem(_ item: StatusWindow, beside target: StatusWindow, side: StatusItemMover.Side,
                          afterMove: (() -> Void)? = nil) {
        guard !isMovingNatively else { return }
        movingItemID = item.id
        trigger.button?.highlight(true)
        scanTask?.cancel()
        scanTask = nil
        sourceTransitionItems = items
        if !items.contains(where: { $0.id == item.id }),
           let source = sources.first(where: { abs($0.frame.midX - item.frame.midX) < 3 && abs($0.frame.midY - item.frame.midY) < 3 }) {
            sourceTransitionItems.append(MenuItem(id: item.id, pid: item.pid,
                sourcePID: source.pid, name: source.name, frame: item.frame, image: nil, isLiveImage: false))
        }
        moveTask = Task { [weak self] in
            var succeeded = false
            var failure: String?
            do {
                try await StatusItemMover.move(item, beside: target, side: side)
                succeeded = !Task.isCancelled
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }
            guard let self else { return }
            self.movingItemID = nil
            self.moveTask = nil
            self.trigger.button?.highlight(false)
            self.refresh()
            if succeeded {
                self.message = ""
                self.trigger.button?.toolTip = "Menu Bar Bar. Click to open, right-click for options."
                afterMove?()
            }
            else if let failure {
                self.message = failure
                self.trigger.button?.toolTip = failure
                Logger(subsystem: "com.alfonsokim.tray", category: "StatusMove").error("Move failed: \(failure, privacy: .public)")
            }
        }
    }

    func activate(_ item: MenuItem) {
        guard movingItemID == nil, shelfDraggedItemID == nil else { return }
        guard accessibilityAccess else {
            message = "Enable Accessibility so Menu Bar Bar can open this app’s menu."
            showSettings()
            return
        }
        guard let panel, let content = panel.contentView, shelfPresented else { return }
        activationTask?.cancel()
        let revision = shelfPresentationRevision
        let local = itemFrames[item.id] ?? CGRect(x: panel.frame.width / 2 - rowHeight / 2,
                                                  y: shelfJoinHeight, width: rowHeight, height: rowHeight)
        let anchor = CGRect(x: panel.frame.minX + local.minX, y: panel.frame.maxY - local.maxY,
                            width: local.width, height: local.height)
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let screenFrame = panel.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? panel.frame
        let quartzAnchor = CGRect(x: anchor.minX, y: primaryTop - anchor.maxY, width: anchor.width, height: anchor.height)
        let quartzDisplay = CGRect(x: screenFrame.minX, y: primaryTop - screenFrame.maxY,
                                   width: screenFrame.width, height: screenFrame.height)
        activationTask = Task { [weak self] in
            let entries = await BundledMenuAccess.menu(pid: item.sourcePID, frame: item.frame)
            guard let self, !Task.isCancelled, self.shelfPresented,
                  revision == self.shelfPresentationRevision else { return }
            if case .menu(let entries) = entries {
                // Becoming active while the menu starts tracking cancels it at
                // once, so a first click only flashed the menu. Finish
                // activating before the menu opens.
                if !NSApp.isActive {
                    NSApp.activate(ignoringOtherApps: true)
                    for _ in 0..<30 where !NSApp.isActive {
                        do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                    }
                    guard self.shelfPresented, revision == self.shelfPresentationRevision else { return }
                }
                self.isPresentingBundledMenu = true
                let selected = self.bundledMenuPresenter.show(entries, at: anchor, in: content) { [weak self] entry in
                    guard let self else { return }
                    self.commandTask?.cancel()
                    self.commandTask = Task { [weak self] in
                        let performed = await BundledMenuAccess.perform(pid: item.sourcePID, frame: item.frame, entry: entry)
                        guard !Task.isCancelled, let self else { return }
                        if !performed {
                            self.message = "This menu changed or the app did not accept the command. Open its menu again."
                            self.showSettings()
                        }
                    }
                }
                self.isPresentingBundledMenu = false
                guard !Task.isCancelled else { return }
                if !selected && !panel.frame.contains(NSEvent.mouseLocation) {
                    self.hideShelf()
                }
            } else if case .noMenu = entries {
                self.borrow(item, anchor: quartzAnchor, display: quartzDisplay)
            } else {
                self.message = "This app’s menu is not available yet. Its icon has stayed bundled. Try opening it again."
                self.showSettings()
            }
        }
    }

    /// Apps without an accessible menu, such as Electron context menus and
    /// custom popovers, open next to their off-screen item. Move the real item
    /// beside the chevron, open it there, and return it once its popup closes.
    private func borrow(_ item: MenuItem, anchor: CGRect, display: CGRect) {
        let previous = borrowTask
        // Stops waiting on an earlier borrowed item; its return still runs.
        previous?.cancel()
        hideShelf()
        activeBorrows += 1
        borrowTask = Task { [weak self] in
            defer { self?.activeBorrows -= 1 }
            if let previous {
                await previous.value
                // Let the native row finish reflowing after that return.
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            await self.openBorrowed(item, anchor: anchor, display: display)
        }
    }

    private func openBorrowed(_ item: MenuItem, anchor: CGRect, display: CGRect) async {
        let logger = Logger(subsystem: "com.alfonsokim.tray", category: "Borrow")
        guard let source = StatusWindow.current(item.id), source.pid == item.pid,
              let chevron = controlOnRow(of: source, divider: false),
              let divider = controlOnRow(of: source, divider: true) else {
            await pressInPlace(item, anchor: anchor, display: display)
            return
        }
        let row = StatusWindow.all().map { (id: $0.id, frame: $0.frame) }
        let home = BorrowedItemPlacement.itemsRight(of: source.id, divider: divider.id, in: row)
        // Popups already open before borrowing are not this activation's.
        var popups = PopupBaseline(pid: item.sourcePID)
        var movedOut = await moveAndWait(source, beside: chevron, side: .right)
        if !movedOut, !Task.isCancelled {
            // A move can fail while the row is still settling. Try once more.
            try? await Task.sleep(for: .milliseconds(300))
            if let retry = StatusWindow.current(item.id), let chevron = controlOnRow(of: retry, divider: false) {
                movedOut = await moveAndWait(retry, beside: chevron, side: .right)
            }
        }
        guard movedOut else {
            // A failed move rolls back, but confirm the item is bundled before
            // falling back to opening it where it is.
            await returnBorrowed(item, home: home)
            if !Task.isCancelled { await pressInPlace(item, anchor: anchor, display: display) }
            return
        }
        // Some apps open or close their popup on any mouse-down, including the
        // one that starts a native move. Remember them for the return trip.
        let afterMove = popups.read()
        if afterMove.any > 0 || afterMove.closedEarlier { mouseDownToggleApps.insert(item.sourcePID) }
        var closed = false
        let toggles = mouseDownToggleApps.contains(item.sourcePID)
        if await openInPlace(item, popups: &popups, openedHidden: afterMove.any > 0 && afterMove.visible == 0,
                             preferClick: toggles) {
            var lifecycle = BorrowedPopupLifecycle()
            while !Task.isCancelled {
                let state = lifecycle.observe(popups: popups.read().visible, at: ProcessInfo.processInfo.systemUptime)
                if state == .closed || state == .neverOpened {
                    closed = state == .closed
                    break
                }
                if NSRunningApplication(processIdentifier: item.sourcePID)?.isTerminated != false { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
            }
        } else {
            logger.notice("Borrowed item showed nothing visible")
        }
        if let shown = StatusWindow.current(item.id) {
            if closed, toggles {
                // The return move's mouse-down would reopen a toggling app's
                // popup and leave it at the hidden position. Reopen it here
                // instead, so the move closes it again.
                try? await StatusItemMover.click(shown)
            } else if !toggles, popups.read().visible > 0 {
                // Interrupted while open, such as by opening another bundled
                // item. Close it before it is stranded with the hidden item.
                if !(await BundledMenuAccess.pressItem(pid: item.sourcePID, frame: shown.frame, within: 0.2)) {
                    try? await StatusItemMover.click(shown)
                }
                for _ in 0..<12 where popups.read().visible > 0 { try? await Task.sleep(for: .milliseconds(50)) }
            }
        }
        await returnBorrowed(item, home: home)
        let left = popups.read().any
        logger.notice("Borrow finished: closed=\(closed, privacy: .public) toggles=\(toggles, privacy: .public) popups left=\(left, privacy: .public)")
    }

    /// Opens a borrowed item at its visible position. AXPress first; apps that
    /// only respond to the mouse get a click. If the move opened the popup at
    /// the item's hidden position, a first click closes it and a second one
    /// opens it where the user can see it.
    private func openInPlace(_ item: MenuItem, popups: inout PopupBaseline, openedHidden: Bool,
                             preferClick: Bool) async -> Bool {
        func waitForVisible(_ seconds: Double, _ popups: inout PopupBaseline) async -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + seconds
            while ProcessInfo.processInfo.systemUptime < deadline {
                if popups.read().visible > 0 { return true }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            }
            return false
        }
        guard !Task.isCancelled, let shown = StatusWindow.current(item.id) else { return false }
        if !openedHidden, !preferClick, await BundledMenuAccess.pressItem(pid: item.sourcePID, frame: shown.frame),
           await waitForVisible(0.8, &popups) { return true }
        for attempt in 0..<(openedHidden ? 2 : 1) {
            guard !Task.isCancelled, let current = StatusWindow.current(item.id) else { return false }
            do { try await StatusItemMover.click(current) } catch { return false }
            if await waitForVisible(attempt == 0 && openedHidden ? 0.4 : 0.8, &popups) { return true }
        }
        return false
    }

    /// Returns a borrowed item to its original slot: as far left of the
    /// divider as the bundled items that were to its right. Hidden neighbours
    /// report unreliable frames while dragging, while the divider stays partly
    /// on screen, so the slot is measured from the divider.
    private func returnBorrowed(_ item: MenuItem, home: [UInt32]) async {
        // Runs in its own task, so cancelling the borrow never strands the item.
        let returned = await Task { @MainActor [weak self] () -> Bool in
            for attempt in 0..<2 {
                guard let self else { return false }
                guard let current = StatusWindow.current(item.id), current.pid == item.pid else { return true }
                guard let divider = self.controlOnRow(of: current, divider: true) else { return false }
                let row = StatusWindow.all().map { (id: $0.id, frame: $0.frame) }
                let gap = BorrowedItemPlacement.gap(for: home, divider: divider.frame, in: row)
                if StatusDragGeometry.isLeft(source: current.frame, of: divider.frame, gap: gap) { return true }
                if await self.moveAndWait(current, beside: divider, side: .left, leftGap: gap) { return true }
                // An unconfirmed drop can still land inside the bundle, only
                // in another hidden slot. That is better than moving it again.
                if let moved = StatusWindow.current(item.id), moved.frame.maxX <= divider.frame.minX + 1,
                   abs(moved.frame.midY - divider.frame.midY) < 3 {
                    Logger(subsystem: "com.alfonsokim.tray", category: "Borrow")
                        .notice("Borrowed item returned to a different hidden slot")
                    return true
                }
                if attempt == 0 { try? await Task.sleep(for: .milliseconds(300)) }
            }
            return false
        }.value
        if !returned {
            message = "Couldn’t return \(item.name) to the bundle. Use Arrange to put it back."
            trigger.button?.toolTip = message
        }
    }

    private func moveAndWait(_ item: StatusWindow, beside target: StatusWindow, side: StatusItemMover.Side,
                             leftGap: CGFloat? = nil, category: String = "Borrow") async -> Bool {
        awaitedMoveActive = true
        movingItemID = item.id
        scanTask?.cancel()
        scanTask = nil
        defer {
            awaitedMoveActive = false
            movingItemID = nil
            refresh()
        }
        do {
            try await StatusItemMover.move(item, beside: target, side: side, leftGap: leftGap)
            return true
        } catch {
            Logger(subsystem: "com.alfonsokim.tray", category: category)
                .error("Move failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Fallback when the item cannot be moved: open it where it is and move a
    /// custom popover under the shelf when the app allows it.
    private func pressInPlace(_ item: MenuItem, anchor: CGRect, display: CGRect) async {
        // Earlier moves can shift bundled items, so look the item up again.
        let frame = StatusWindow.current(item.id)?.frame ?? item.frame
        let activation = await BundledMenuAccess.press(pid: item.sourcePID, frame: frame,
                                                       anchor: anchor, display: display)
        activePopupID = activation.windowID
        if !activation.performed {
            message = "This app does not expose a menu or action that Menu Bar Bar can open while its icon is bundled."
            showSettings()
        }
    }

    @objc func showSettings() {
        guard !isMovingNatively, !isGeneratedMoveClick else { return }
        refresh()
        if settings == nil {
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 500), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Menu Bar Bar"
            window.isReleasedWhenClosed = false
            let content = NSHostingView(rootView: SetupView(controller: self))
            window.contentView = content
            window.setContentSize(content.fittingSize)
            window.center()
            settings = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        MenuItems.openPrivacy("Privacy_Accessibility")
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            objectWillChange.send()
        } catch { message = error.localizedDescription }
    }

    private func showMenu() {
        let menu = NSMenu()
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let arrange = NSMenuItem(title: "Arrange Icons…", action: #selector(arrangeFromMenu), keyEquivalent: "")
        arrange.target = self
        menu.addItem(arrange)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Menu Bar Bar (restore all icons)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        if let button = trigger.button { menu.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.minY), in: button) }
    }

    @objc private func arrangeFromMenu() { arrange() }
}

// MARK: - New status items

/// macOS adds a new status item at the left end of the menu bar, inside the
/// hidden bundle. Move such items beside the chevron, so a new app's icon is
/// visible and the user decides whether to bundle it.
extension TrayController {
    static let knownItemsKey = "knownStatusItems"
    static let revealNewItemsKey = "revealNewStatusItems"

    private enum NewItemReveal { case revealed, failed, gone }

    func setRevealsNewItems(_ enabled: Bool) {
        revealsNewItems = enabled
        UserDefaults.standard.set(enabled, forKey: Self.revealNewItemsKey)
    }

    /// Apps often create their status item a little after launching. Look
    /// again over the next few seconds instead of waiting for the next scan.
    private func scheduleNewItemChecks() {
        launchCheckTask?.cancel()
        launchCheckTask = Task { [weak self] in
            for delay in [600, 900, 1500, 2000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                self?.refresh()
            }
        }
    }

    /// Moving now would disturb the user or another move. Check again later.
    private var newItemsMustWait: Bool {
        shelfPresented || shelfIsAnimating || panel?.isVisible == true || isMovingNatively ||
            shelfDraggedItemID != nil || nativeDrag != nil || isPresentingBundledMenu || activeBorrows > 0 ||
            NSEvent.pressedMouseButtons != 0
    }

    /// Runs after each Accessibility scan: learns the row's items and
    /// reveals the new ones that macOS placed in the bundle.
    private func checkForNewItems() {
        guard accessibilityAccess, revealTask == nil, !newItemsMustWait,
              let frame = MenuItems.frame(of: divider.button?.window, title: "Tray.Divider") else { return }
        let sightings = MenuItems.rowItems(divider: frame, sources: sources).map { item in
            // Arrange shows the whole row, so nothing there is hidden.
            let bundled = item.isBundled && !isArranging
            let saved = bundled && !newItems.isKnown(item.key) &&
                MenuItems.hasSavedPosition(bundle: item.bundle, title: item.window.title)
            return StatusItemSighting(key: item.key, windowID: item.window.id, isBundled: bundled, hasSavedPosition: saved)
        }
        let ready = newItems.observe(sightings, at: ProcessInfo.processInfo.systemUptime)
        defer { saveKnownItems() }
        guard !ready.isEmpty else { newItemsWaitingSince = nil; return }
        guard revealsNewItems else {
            for item in ready {
                newItems.markKnown(item.key)
                newItemKeys.insert(item.key)
            }
            updateNewItemBadge()
            return
        }
        // Moving borrows the pointer for a moment. Prefer a pause in the
        // user's mouse movement, without postponing it indefinitely.
        let now = ProcessInfo.processInfo.systemUptime
        let waitingSince = newItemsWaitingSince ?? now
        newItemsWaitingSince = waitingSince
        let idle = min(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved),
                       CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .scrollWheel))
        guard idle >= 0.3 || now - waitingSince >= 6 else { return }
        newItemsWaitingSince = nil
        revealNewItems(ready)
    }

    private func revealNewItems(_ ready: [StatusItemSighting]) {
        let logger = Logger(subsystem: "com.alfonsokim.tray", category: "NewItems")
        revealTask = Task { [weak self] in
            defer { self?.revealTask = nil }
            for (index, item) in ready.enumerated() {
                guard let self, !Task.isCancelled else { return }
                if index > 0 { try? await Task.sleep(for: .milliseconds(250)) }
                // Anything still waiting is found again by the next scan.
                if index > 0, self.newItemsMustWait || self.isArranging { break }
                switch await self.reveal(item.windowID) {
                case .revealed:
                    self.newItems.markKnown(item.key)
                    logger.notice("Revealed new menu bar item \(item.key, privacy: .public)")
                case .failed:
                    // Never leave a new icon both hidden and unmarked.
                    self.newItems.markKnown(item.key)
                    self.newItemKeys.insert(item.key)
                    self.updateNewItemBadge()
                    logger.error("Couldn't reveal new menu bar item \(item.key, privacy: .public); marked new in the bundle")
                case .gone:
                    break
                }
                self.saveKnownItems()
            }
        }
    }

    /// Moves a bundled item beside the chevron, trying once more if the row
    /// was still settling.
    private func reveal(_ id: CGWindowID) async -> NewItemReveal {
        for attempt in 0..<2 {
            guard let item = StatusWindow.current(id) else { return .gone }
            guard let divider = controlOnRow(of: item, divider: true),
                  let target = controlOnRow(of: item, divider: false) else { break }
            if item.frame.minX >= divider.frame.maxX - 1 { return .revealed }
            if await moveAndWait(item, beside: target, side: .right, category: "NewItems") { return .revealed }
            // An unconfirmed drop can still land on the visible side.
            if let moved = StatusWindow.current(id), let divider = controlOnRow(of: moved, divider: true),
               moved.frame.minX >= divider.frame.maxX - 1 { return .revealed }
            if attempt == 0 { try? await Task.sleep(for: .milliseconds(300)) }
        }
        return StatusWindow.current(id) == nil ? .gone : .failed
    }

    private func saveKnownItems() {
        guard newItems.needsSave else { return }
        UserDefaults.standard.set(newItems.known, forKey: Self.knownItemsKey)
        newItems.didSave()
    }

    private func updateNewItemBadge() {
        chevron.setBadge(!newItemKeys.isEmpty)
        trigger.button?.toolTip = newItemKeys.isEmpty
            ? "Menu Bar Bar. Click to open, right-click for options."
            : "Menu Bar Bar. New menu bar icons are in the bundle. Click to open, right-click for options."
    }
}

final class ShelfPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        backgroundColor = .clear
        title = "Menu Bar Bar Shelf"
        isOpaque = false
        // A separate window shadow creates a horizontal seam across the join.
        hasShadow = false
        // Above the native background, below status icons and their highlights.
        level = .mainMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        isReleasedWhenClosed = false
    }
}
