import Cocoa
import Carbon.HIToolbox
import ServiceManagement

// 原理：選單列圖示由右往左排。把「分隔線」撐得很寬，它左邊的圖示就會被推出畫面。
// 平常一直收合。點箭頭會往下開清單，列出所有圖示，按按鈕就能收合或顯示。
// 搬動和打開圖示要「輔助使用」權限；清單裡的即時畫面要「螢幕錄製」權限。

// 重建圖示時要換新名稱，否則系統會沿用舊位置
private var generation: Int {
    get { UserDefaults.standard.integer(forKey: "generation") }
    set { UserDefaults.standard.set(newValue, forKey: "generation") }
}
private var suffix: String { generation == 0 ? "" : "\(generation)" }
private var toggleName: String { "MenuFoldToggle" + suffix }
private var separatorName: String { "MenuFoldSeparator" + suffix }
private let separatorWidth: CGFloat = 14

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private var toggleItem: NSStatusItem!
    private var separatorItem: NSStatusItem!
    private var collapsed = false
    private var timer: Timer?
    private var hotKey: EventHotKeyRef?
    private var popover: NSPopover?
    private var panel: ItemPanel?
    private var pressedPID: pid_t?
    private var oldWindows: Set<CGWindowID> = []
    /// 每次開始新操作就加一，較早的代按完成時才不會蓋掉後來的操作
    private var operation = 0
    private var hotKeyWorks = false
    private var pendingURLs: [URL] = []
    /// 正在搬動圖示，這段時間不改變分隔線寬度，也不接受其他操作
    private var moving = false
    private var watcher: Timer?
    private var knownWindows: Set<CGWindowID> = []

    private var autoSeconds: Int {
        get { defaults.object(forKey: "autoCollapseSeconds") as? Int ?? 10 }
        set { defaults.set(newValue, forKey: "autoCollapseSeconds") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        let firstLaunch = defaults.object(forKey: "NSStatusItem Preferred Position \(toggleName)") == nil
        if !firstLaunch { createItems() }
        registerHotKey()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        // 等系統排好圖示位置後，再還原狀態或顯示說明
        let ready = { [self] in
            setCollapsed(true, quiet: !firstLaunch)
            if firstLaunch { togglePanel() }
            startWatching()
            let urls = pendingURLs
            pendingURLs = []
            if !urls.isEmpty { application(NSApp, open: urls) }
        }
        if firstLaunch { rebuildItems(distance: defaultDistance, then: ready) }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: ready) }
    }

    private func createItems() {
        toggleItem = NSStatusBar.system.statusItem(withLength: 18)
        toggleItem.autosaveName = toggleName
        separatorItem = NSStatusBar.system.statusItem(withLength: separatorWidth)
        separatorItem.autosaveName = separatorName
        if let b = toggleItem.button {
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        if let b = separatorItem.button {
            b.target = self
            b.action = #selector(clicked)
            b.sendAction(on: [.rightMouseUp])
            b.toolTip = "按住 ⌘ 把圖示拖到這條線的左邊，就會被收合"
        }
        render()
    }

    // 新圖示預設排在最左邊，在有瀏海的 Mac 上可能完全看不到，所以第一次先指定位置。
    // 數值是離螢幕右緣的距離，越大越靠左。
    /// 箭頭所在的螢幕（接外接螢幕時不一定是主螢幕）
    private var barScreen: NSScreen? { toggleItem?.button?.window?.screen ?? NSScreen.screens.first }

    /// 同一個螢幕，換成左上角為原點的座標
    private var screenBounds: CGRect {
        let id = barScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return CGDisplayBounds(id ?? CGMainDisplayID())
    }

    private var visibleLeftEdge: CGFloat {
        guard let screen = barScreen else { return 0 }
        return screen.auxiliaryTopRightArea?.minX ?? screen.frame.midX
    }

    private func setPreferredPosition(_ distance: CGFloat) {
        defaults.set(Double(distance), forKey: "NSStatusItem Preferred Position \(toggleName)")
        defaults.set(Double(distance + 1), forKey: "NSStatusItem Preferred Position \(separatorName)")
    }

    // 重新建立箭頭和分隔線。箭頭若還是被瀏海擋住，就逐步往右移，直到看得見
    private func rebuildItems(distance: CGFloat, then done: @escaping () -> Void) {
        if toggleItem != nil {
            NSStatusBar.system.removeStatusItem(toggleItem)
            NSStatusBar.system.removeStatusItem(separatorItem)
            generation += 1
        }
        setPreferredPosition(distance)
        createItems()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            if (separatorItem.button?.window?.frame.minX ?? 0) >= visibleLeftEdge + MenuBarItems.clearance || distance <= 200 { done() }
            else { rebuildItems(distance: distance - 80, then: done) }
        }
    }

    private var defaultDistance: CGFloat { screenBounds.width - (visibleLeftEdge - (barScreen?.frame.minX ?? 0)) }

    // 箭頭不見或順序錯亂時，排回看得見的位置，再把其他圖示放回記住的區域
    private func repair(quiet: Bool) {
        guard !repairing else { return }
        repairing = true
        collapsed = false
        didShowInline = false
        rebuildItems(distance: defaultDistance) { [self] in
            repairing = false
            knownWindows = []
            if orderIsValid { setCollapsed(true, quiet: true) }
            else if !quiet { showPopover("沒辦法收合", "箭頭和分隔線的順序不對，請結束「收合列」再重新打開。") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in restoreNewItems() }
        }
    }

    // MARK: 收合

    @objc private func clicked() {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true { showMenu() }
        else { togglePanel() }
    }

    // 搬動到一半先做完再結束，避免留下沒放開的拖曳
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard moving else { return .terminateNow }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
        return .terminateCancel
    }

    // 點箭頭只做一件事：打開或關閉清單
    @objc private func togglePanel() {
        if moving || repairing { return }
        operation += 1
        if let panel {
            panel.close()
        } else if collapsed && !toggleIsReachable {
            repair(quiet: false)
        } else if collapsed {
            showPanel()
        } else {
            setCollapsed(true)
            guard collapsed else { return }
            // 等圖示就定位，清單才讀得到正確位置
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.showPanel() }
        }
    }

    @objc private func expandInline() { setCollapsed(false) }
    @objc private func collapseInline() { setCollapsed(true) }

    // MARK: 清單

    private var separatorID: CGWindowID { CGWindowID(separatorItem.button?.window?.windowNumber ?? 0) }

    private func showPanel() {
        guard panel == nil, collapsed, let button = toggleItem.button else { return }
        popover?.close()
        let p = ItemPanel(actions: .init(
            open: { [weak self] in self?.open($0) },
            move: { [weak self] in self?.move($0) },
            drop: { [weak self] in self?.drop($0, $1) },
            refresh: { [weak self] in self?.currentItems() ?? [] },
            allowAccess: { [weak self] in _ = self?.hasAccess() },
            allowCapture: { CGRequestScreenCaptureAccess() }))
        p.onClose = { [weak self] in
            self?.panel = nil
            self?.render()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.restoreNewItems() }
        }
        panel = p
        render()
        p.show(below: button, items: currentItems())
    }

    private func hasAccess() -> Bool {
        if AXIsProcessTrusted() { return true }
        panel?.close()
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private func currentItems() -> [MenuBarItem] {
        MenuBarItems.list(separatorID: separatorID, visibleLeft: visibleLeftEdge)
    }

    // 搬動時目標必須在畫面內。只讓目標剛好露在螢幕最左邊，
    // 其他收合的圖示仍留在畫面外，不會跟著冒出來。
    private func park(for destination: MenuBarItems.Destination) {
        let screen = screenBounds
        guard let sep = MenuBarItems.position(of: separatorID),
              let target = MenuBarItems.position(of: destination.anchor) else { return }
        let edge = destination.leftSide ? target.minX : target.maxX
        if edge >= screen.minX + 60 { return }      // 已經在畫面內
        let left = screen.minX + 80 + (sep.minX - edge)
        separatorItem.length = max(separatorWidth, sep.maxX - left - 16)   // 16 是系統加在圖示兩側的留白
    }

    private func perform(_ item: MenuBarItem, to destination: MenuBarItems.Destination, then done: @escaping (Bool) -> Void) {
        moving = true
        park(for: destination)
        let left = visibleLeftEdge, bounds = screenBounds
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) {
            let ok = MenuBarItems.move(item, to: destination, visibleLeft: left, screen: bounds)
            DispatchQueue.main.async { [self] in
                setLength(collapsed: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [self] in
                    moving = false
                    render()
                    done(ok)
                }
            }
        }
    }

    // 收合 ↔ 顯示
    private func move(_ item: MenuBarItem) {
        moveFromPanel(item, to: .init(anchor: separatorID, leftSide: !item.hidden))
    }

    private func drop(_ item: MenuBarItem, _ place: ItemPanel.Drop) {
        switch place {
        case .before(let other): moveFromPanel(item, to: .init(anchor: other.windowID, leftSide: true))
        case .after(let other): moveFromPanel(item, to: .init(anchor: other.windowID, leftSide: false))
        case .hiddenEnd: moveFromPanel(item, to: .init(anchor: separatorID, leftSide: true))
        case .visibleStart: moveFromPanel(item, to: .init(anchor: separatorID, leftSide: false))
        }
    }

    // 搬動後清單留在原地更新
    private func moveFromPanel(_ item: MenuBarItem, to destination: MenuBarItems.Destination) {
        guard !moving, collapsed, hasAccess(), let panel else { return }
        panel.busy = true
        perform(item, to: destination) { [self] ok in
            let items = currentItems()
            if ok, let now = items.first(where: { $0.windowID == item.windowID }) { remember([now]) }
            panel.busy = false
            if ok {
                panel.reload(items)
            } else {
                panel.close()
                showPopover("「\(item.name)」沒有搬成功", "請再試一次。搬動時先不要按滑鼠。\n有些系統圖示不允許移動。")
            }
        }
    }

    // MARK: 記住收合狀態

    // 有些程式不會記住自己的圖示位置，重開後會跑到另一區，所以由這裡記住並搬回去
    private var remembered: [String: Bool] {
        get { defaults.dictionary(forKey: "hiddenItems") as? [String: Bool] ?? [:] }
        set { defaults.set(newValue, forKey: "hiddenItems") }
    }

    private func remember(_ items: [MenuBarItem]) {
        var all = remembered
        for i in items { all[i.key] = i.hidden }
        remembered = all
    }

    private func startWatching() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            rescueToggle()
            restoreNewItems()
        }
        watcher = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.rescueToggle()
            self?.restoreNewItems()
        }
    }

    // 只處理新出現的圖示，不會和使用者自己的搬動互相拉扯
    private func restoreNewItems() {
        guard collapsed, !moving, !repairing, panel == nil, AXIsProcessTrusted() else { return }
        let items = currentItems()
        let fresh = items.filter { !knownWindows.contains($0.windowID) }
        if fresh.isEmpty { return }
        let saved = remembered
        let wrong = fresh.filter { i in
            // 同一個程式有好幾個圖示時分不出誰是誰，就不動它
            saved[i.key].map { $0 != i.hidden } ?? false && items.filter { $0.key == i.key }.count == 1
        }
        guard let first = wrong.first else {
            knownWindows = Set(items.map(\.windowID))
            return
        }
        // 使用者正在用滑鼠時先等一下，下次再處理
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        guard idle > 1 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.restoreNewItems() }
            return
        }
        knownWindows.insert(first.windowID)
        perform(first, to: .init(anchor: separatorID, leftSide: !first.hidden)) { [self] _ in restoreNewItems() }
    }

    // 圖示要先回到選單列上，它的選單才會開在畫面裡，所以暫時展開再按
    private func open(_ item: MenuBarItem) {
        guard !moving, hasAccess() else { return }
        if item.hidden { setCollapsed(false) }
        timer?.invalidate()
        pressedPID = item.pid
        oldWindows = MenuBarItems.openWindows(pid: item.pid)
        operation += 1
        let mine = operation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = MenuBarItems.press(item)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.operation == mine else { return }
                    if ok { self.scheduleAutoCollapse(after: 2); return }
                    // 有些程式（例如防火牆）不接受別的程式代按
                    self.setCollapsed(true, quiet: true)
                    self.showPopover("「\(item.name)」不接受代按", "請在清單按「顯示」，把它放回選單列後再點。")
                }
            }
        }
    }

    private func setCollapsed(_ value: Bool, quiet: Bool = false) {
        if moving || repairing { return }
        if value && !collapsed && !orderIsValid {
            // 分隔線跑到箭頭右邊時收合，箭頭自己也會不見，所以先排回正確順序
            repair(quiet: quiet)
            return
        }
        let wasExpanded = value && !collapsed && didShowInline
        if !value { didShowInline = true }
        popover?.close()
        panel?.close()
        if value { pressedPID = nil }
        collapsed = value
        render()
        scheduleAutoCollapse()
        if wasExpanded {
            // 使用者可能在展開時自己搬過圖示，記下新的狀態
            didShowInline = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                if collapsed && !moving { remember(currentItems()) }
            }
        }
    }

    private var repairing = false
    private var didShowInline = false

    private var toggleIsReachable: Bool {
        orderIsValid && (toggleItem.button?.window?.frame.minX ?? 0) >= visibleLeftEdge + MenuBarItems.clearance - 1
    }

    private var orderIsValid: Bool {
        guard let s = separatorItem.button?.window?.frame, let t = toggleItem.button?.window?.frame else { return false }
        return s.minX < t.minX
    }

    private func setLength(collapsed: Bool) {
        let widest = NSScreen.screens.map(\.frame.width).max() ?? 2000
        separatorItem.length = collapsed ? min(widest * 2, 10000) : separatorWidth
        separatorItem.button?.image = collapsed ? nil : Self.separatorImage
    }

    private func render() {
        guard toggleItem != nil else { return }
        if !moving { setLength(collapsed: collapsed) }
        toggleItem.button?.image = NSImage(systemSymbolName: panel == nil ? "chevron.down" : "chevron.up",
                                           accessibilityDescription: "選單列圖示清單")
        toggleItem.button?.toolTip = "管理選單列圖示\(hotKeyWorks ? "（⌃⌥⌘B）" : "")；按右鍵開啟設定"
    }

    private static let separatorImage: NSImage = {
        let i = NSImage(size: NSSize(width: 6, height: 16), flipped: false) { _ in
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(rect: NSRect(x: 2.5, y: 1, width: 1, height: 14)).fill()
            return true
        }
        i.isTemplate = true
        return i
    }()

    @objc private func screensChanged() {
        if !moving { panel?.close() }
        render()
    }

    // 箭頭被拖到分隔線左邊或被瀏海擋住時，使用者就沒有入口了，所以自動排回來
    private func rescueToggle() {
        guard collapsed, !moving, !repairing, panel == nil, NSEvent.pressedMouseButtons == 0,
              !toggleIsReachable else { return }
        repair(quiet: true)
    }

    // MARK: 自動收合

    private func scheduleAutoCollapse(after delay: Double? = nil) {
        timer?.invalidate()
        guard !collapsed, delay != nil || autoSeconds > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: delay ?? Double(autoSeconds), repeats: false) { [weak self] _ in
            guard let self else { return }
            // 還在操作選單列時先不收，稍後再看
            if self.isMenuBarInUse { self.scheduleAutoCollapse(after: 2) }
            else { self.setCollapsed(true, quiet: true) }
        }
    }

    private var isMenuBarInUse: Bool {
        // 正按著滑鼠（例如拖曳圖示）時不能收合
        if popover?.isShown == true || NSEvent.pressedMouseButtons != 0 { return true }
        if let pressedPID, MenuBarItems.hasOpenWindow(pid: pressedPID, ignoring: oldWindows) { return true }
        let p = NSEvent.mouseLocation
        if let s = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }),
           p.y >= s.frame.maxY - max(NSStatusBar.system.thickness, s.safeAreaInsets.top) - 2 { return true }
        let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.contains { $0[kCGWindowLayer as String] as? Int == menuLayer }
    }

    // MARK: 選單

    private func showMenu() {
        if moving { return }
        panel?.close()
        let m = NSMenu()
        func add(_ title: String, _ action: Selector, to menu: NSMenu, on: Bool = false, tag: Int = 0) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self; i.state = on ? .on : .off; i.tag = tag
            menu.addItem(i)
        }
        add("開啟圖示清單", #selector(togglePanel), to: m)
        if collapsed { add("在選單列暫時展開", #selector(expandInline), to: m) }
        else { add("收合", #selector(collapseInline), to: m) }
        m.addItem(.separator())
        let sub = NSMenu()
        for s in [0, 5, 10, 30, 60] {
            add(s == 0 ? "不自動收合" : "\(s) 秒後", #selector(setAuto(_:)), to: sub, on: s == autoSeconds, tag: s)
        }
        let parent = NSMenuItem(title: "暫時展開後自動收合", action: nil, keyEquivalent: "")
        parent.submenu = sub
        m.addItem(parent)
        add(SMAppService.mainApp.status == .requiresApproval ? "登入時自動開啟（請到系統設定允許）" : "登入時自動開啟", #selector(toggleLogin), to: m, on: SMAppService.mainApp.status == .enabled)
        add("使用說明…", #selector(showGuide), to: m)
        m.addItem(.separator())
        add("結束（圖示全部恢復）", #selector(quit), to: m)
        guard let b = toggleItem.button else { return }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.maxY + 5), in: b)
    }

    @objc private func setAuto(_ i: NSMenuItem) { autoSeconds = i.tag; scheduleAutoCollapse() }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            else if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            showPopover("無法更改登入設定", error.localizedDescription)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: 說明

    @objc private func showGuide() {
        panel?.close()
        showPopover("怎麼使用", """
        1. 點箭頭，打開圖示清單。
        2. 按「收合」把圖示收起來，按「顯示」放回選單列。
        3. 直接拖動每一列，可以換順序，或在兩區之間搬動。
        4. 點圖示名稱，直接打開它的選單。

        快速鍵：\(hotKeyWorks ? "⌃⌥⌘B" : "⌃⌥⌘B 已被其他程式占用")
        時鐘和控制中心由系統固定，不能收合。
        """)
    }

    private func showPopover(_ title: String, _ body: String) {
        popover?.close()
        let t = NSTextField(labelWithString: title)
        t.font = .boldSystemFont(ofSize: 14)
        let b = NSTextField(wrappingLabelWithString: body)
        b.preferredMaxLayoutWidth = 290
        let stack = NSStackView(views: [t, b])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.widthAnchor.constraint(equalToConstant: 322).isActive = true
        let vc = NSViewController()
        vc.view = stack
        let p = NSPopover()
        p.contentViewController = vc
        stack.layoutSubtreeIfNeeded()
        p.contentSize = stack.fittingSize
        p.behavior = .semitransient
        popover = p
        if let button = toggleItem.button { p.show(relativeTo: button.bounds, of: button, preferredEdge: .minY) }
    }

    // MARK: 快速鍵與網址

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.togglePanel() }
            return noErr
        }, 1, &spec, nil, nil)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey | cmdKey),
                            EventHotKeyID(signature: 0x4D464C44, id: 1), GetApplicationEventTarget(), 0, &hotKey)
        hotKeyWorks = status == noErr
        render()
    }

    // menufold://toggle、menufold://collapse、menufold://expand（可接「捷徑」App）
    func application(_ application: NSApplication, open urls: [URL]) {
        // 用網址啟動時，網址會比圖示更早準備好，先記著
        guard watcher != nil else { pendingURLs += urls; return }
        for u in urls {
            switch u.host {
            case "toggle": togglePanel()
            case "collapse": setCollapsed(true)
            case "expand": setCollapsed(false)
            default: break
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
