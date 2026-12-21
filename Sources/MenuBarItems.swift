import Cocoa

/// 選單列上的一個圖示
struct MenuBarItem {
    let windowID: CGWindowID
    let pid: pid_t
    let frame: CGRect      // 左上角為原點的螢幕座標
    let key: String        // 重開後用來認出同一個圖示
    let name: String
    let icon: NSImage?
    let hidden: Bool       // 在分隔線左邊，也就是已收合
    let missing: Int?      // 設定為顯示，但空間不夠被擋住時，還差多少寬度
}

enum MenuBarItems {
    private static func windows(_ option: CGWindowListOption) -> [[String: Any]] {
        CGWindowListCopyWindowInfo(option, kCGNullWindowID) as? [[String: Any]] ?? []
    }

    private static func frame(_ w: [String: Any]) -> CGRect? {
        (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }

    private static func frame(of id: CGWindowID) -> CGRect? {
        windows(.optionAll).first { $0[kCGWindowNumber as String] as? CGWindowID == id }.flatMap(frame)
    }

    /// 所有可以移動的圖示，由左到右。要在收合狀態下讀取。
    static func list(separatorID: CGWindowID, visibleLeft: CGFloat) -> [MenuBarItem] {
        let all = windows(.optionAll)
        guard let sepFrame = frame(of: separatorID) else { return [] }
        var extras: [pid_t: [(midX: CGFloat, id: String, desc: String)]] = [:]
        let found = all.compactMap { w -> MenuBarItem? in
            guard w[kCGWindowLayer as String] as? Int == 25,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let r = frame(w), abs(r.minY - sepFrame.minY) < 5, r.height < 60, r.width > 1 else { return nil }
            let hidden = r.midX < sepFrame.minX + 2
            let onScreen = w[kCGWindowIsOnscreen as String] as? Bool ?? false
            let app = NSRunningApplication(processIdentifier: pid)
            var name = app?.localizedName ?? w[kCGWindowOwnerName as String] as? String ?? "未知"
            var icon = app?.icon
            var itemKey = app?.bundleIdentifier ?? name

            if app?.bundleIdentifier == "com.apple.controlcenter" {
                // 系統圖示都屬於控制中心，用位置對出是哪一個；沒有對應的是沒在用的空殼
                if extras[pid] == nil { extras[pid] = systemExtras(pid: pid) }
                guard let e = extras[pid]?.first(where: { abs($0.midX - r.midX) < 12 }) else { return nil }
                let key = e.id.replacingOccurrences(of: "com.apple.menuextra.", with: "")
                // 時鐘和控制中心由系統固定，不能移動
                if key == "clock" || key == "controlcenter" { return nil }
                itemKey += "#" + key
                let known = systemNames[key]
                name = known?.0 ?? e.desc
                icon = NSImage(systemSymbolName: known?.1 ?? "switch.2", accessibilityDescription: nil)
            } else if app?.bundleIdentifier == "com.apple.TextInputMenuAgent" {
                name = "輸入法"
                icon = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
            }
            return MenuBarItem(windowID: id, pid: pid, frame: r, key: itemKey, name: name, icon: icon,
                               hidden: hidden,
                               missing: !hidden && !onScreen ? max(1, Int((visibleLeft + clearance - r.minX).rounded(.up))) : nil)
        }.sorted { $0.frame.minX < $1.frame.minX }
        // 空殼視窗剛好和真的系統圖示重疊時，只留看得見的那個
        return found.filter { i in
            !(i.missing != nil && i.key.contains("#") && found.contains { $0.key == i.key && $0.windowID != i.windowID && $0.missing == nil })
        }
    }

    /// 圖示左緣要離瀏海這麼遠，macOS 才會顯示（在 macOS 15 實測約 20 點）
    static let clearance: CGFloat = 20

    private static let systemNames: [String: (String, String)] = [
        "wifi": ("Wi‑Fi", "wifi"), "battery": ("電池", "battery.75percent"), "sound": ("聲音", "speaker.wave.2.fill"),
        "bluetooth": ("藍牙", "antenna.radiowaves.left.and.right"), "display": ("顯示器", "display"),
        "screen-mirroring": ("螢幕鏡像輸出", "rectangle.on.rectangle"), "focusmode": ("專注模式", "moon.fill"),
        "now-playing": ("播放中", "play.circle"), "airdrop": ("AirDrop", "dot.radiowaves.up.forward"),
    ]

    private static func attribute(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
    }

    private static func extrasElements(pid: pid_t, timeout: Float) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let bar = attribute(app, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return [] }
        return attribute(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func midX(_ e: AXUIElement) -> CGFloat? {
        guard let p = attribute(e, kAXPositionAttribute), let s = attribute(e, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return point.x + size.width / 2
    }

    private static func systemExtras(pid: pid_t) -> [(midX: CGFloat, id: String, desc: String)] {
        extrasElements(pid: pid, timeout: 0.5).compactMap { e in
            midX(e).map { ($0, attribute(e, "AXIdentifier") as? String ?? "",
                           attribute(e, kAXDescriptionAttribute) as? String ?? "系統圖示") }
        }
    }

    // MARK: 搬動

    /// 要搬到哪個視窗的哪一側
    struct Destination {
        let anchor: CGWindowID
        let leftSide: Bool
    }

    static func position(of id: CGWindowID) -> CGRect? { frame(of: id) }

    /// 把圖示搬到指定位置。目標要先在畫面內，並在背景執行。
    /// 做法是送出「按住 ⌘ 拖曳」的滑鼠事件，並指定圖示的視窗編號，所以被瀏海擋住的也搬得動。
    static func move(_ item: MenuBarItem, to destination: Destination, visibleLeft: CGFloat, screen: CGRect) -> Bool {
        // 離螢幕角落遠一點，避免觸發使用者設定的「熱點」
        let safe = (screen.minX + 60)...(screen.maxX - 60)
        func state() -> (adjacent: Bool, side: Bool, target: CGRect, item: CGRect)? {
            guard let f = frame(of: item.windowID), let t = frame(of: destination.anchor) else { return nil }
            let gap = destination.leftSide ? t.minX - f.maxX : f.minX - t.maxX
            return (abs(gap) < 3, (f.midX < t.midX) == destination.leftSide, t, f)
        }
        for attempt in 0..<3 {
            // 使用者正按著滑鼠時先等一下
            var waited = 0
            while CGEventSource.buttonState(.hidSystemState, button: .left) {
                waited += 1
                if waited > 20 { return false }
                usleep(50_000)
            }
            guard let now = state() else { return false }
            if now.adjacent { return true }
            let f = now.item, target = now.target
            let y = target.minY + 16
            let empty = visibleLeft + (attempt == 1 ? 6 : 22)
            let start = CGPoint(x: attempt == 2 ? f.midX : empty, y: y)
            let end = CGPoint(x: destination.leftSide ? target.minX : target.maxX, y: y)
            guard safe.contains(start.x), safe.contains(end.x),
                  let source = CGEventSource(stateID: .hidSystemState),
                  let cursor = CGEvent(source: nil)?.location else { return false }
            source.localEventsSuppressionInterval = 0

            func event(_ type: CGEventType, _ point: CGPoint, window: CGWindowID, command: Bool) -> CGEvent? {
                guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return nil }
                e.flags = command ? .maskCommand : []
                e.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(item.pid))
                e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
                e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
                e.setIntegerValueField(CGEventField(rawValue: 0x33)!, value: Int64(window))   // 事件所屬的視窗編號
                return e
            }
            // 兩個事件都建立成功才送，避免只按下、沒放開
            guard let down = event(.leftMouseDown, start, window: item.windowID, command: true),
                  let up = event(.leftMouseUp, end, window: destination.anchor, command: false) else { return false }
            for (e, pause) in [(down, 50_000), (up, 30_000)] as [(CGEvent, useconds_t)] {
                e.postToPid(item.pid)
                e.post(tap: .cgSessionEventTap)
                usleep(pause)
            }
            // 使用者這時若自己移動了滑鼠，就不要把游標拉回去
            if let p = CGEvent(source: nil)?.location, hypot(p.x - end.x, p.y - end.y) < 60 { CGWarpMouseCursorPosition(cursor) }
            usleep(350_000)
        }
        return state()?.side ?? false
    }

    /// 圖示目前的實際畫面，需要「螢幕錄製」權限
    static func capture(_ item: MenuBarItem) -> NSImage? {
        guard CGPreflightScreenCaptureAccess(),
              let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, item.windowID,
                                               [.boundsIgnoreFraming, .bestResolution]) else { return nil }
        return NSImage(cgImage: cg, size: item.frame.size)
    }

    /// 替使用者按下圖示，需要「輔助使用」權限。選單開著時會等待，所以要在背景執行。
    static func press(_ item: MenuBarItem) -> Bool {
        guard let target = frame(of: item.windowID) else { return false }
        let items = extrasElements(pid: item.pid, timeout: 2)
        // 同一個程式可能有好幾個圖示，用位置找出正確的那個
        let match = items.first { e in midX(e).map { abs($0 - target.midX) < 12 } ?? false }
        guard let match else { return false }
        let result = AXUIElementPerformAction(match, kAXPressAction as CFString)
        // 選單開著時對方不會馬上回覆，逾時也算成功
        return result == .success || result == .cannotComplete
    }

    /// 該程式是否開著選單或小視窗
    static func hasOpenWindow(pid: pid_t, ignoring old: Set<CGWindowID>) -> Bool {
        !openWindows(pid: pid).subtracting(old).isEmpty
    }

    static func openWindows(pid: pid_t) -> Set<CGWindowID> {
        Set(windows(.optionOnScreenOnly).filter { w in
            guard w[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = w[kCGWindowLayer as String] as? Int, layer > 0, let r = frame(w) else { return false }
            return r.height > 60
        }.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
    }
}
