import Cocoa

/// 箭頭下方的清單：列出所有圖示，按右邊的按鈕就能收合或顯示
final class ItemPanel: NSPanel {
    /// 拖曳放下的位置
    enum Drop {
        case before(MenuBarItem)
        case after(MenuBarItem)
        case hiddenEnd        // 已收合區的最後面
        case visibleStart     // 顯示區是空的
    }

    struct Actions {
        let open: (MenuBarItem) -> Void
        let move: (MenuBarItem) -> Void
        let drop: (MenuBarItem, Drop) -> Void
        let refresh: () -> [MenuBarItem]
        let allowAccess: () -> Void
        let allowCapture: () -> Void
    }

    private let actions: Actions
    private let background = NSVisualEffectView()
    private var rows: [(row: PanelRow, item: MenuBarItem)] = []
    private var slots: [(y: CGFloat, drop: Drop)] = []
    private var emptyViews: [(view: NSView, drop: Drop)] = []
    private let insertionLine = NSBox()
    private var ghost: NSImageView?
    private var refresher: Timer?
    private var permissions: [Bool] = []
    private static func currentPermissions() -> [Bool] { [AXIsProcessTrusted(), CGPreflightScreenCaptureAccess()] }
    private var monitor: Any?
    private weak var button: NSStatusBarButton?
    var onClose: (() -> Void)?
    /// 搬動圖示時會送出滑鼠事件，這段時間不能把它當成「點了別的地方」
    var busy = false { didSet { rows.forEach { $0.row.isEnabled = !busy } } }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { if !busy { close() } }

    init(actions: Actions) {
        self.actions = actions
        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .statusBar
        // 用沒有標題列的標準視窗，圓角、陰影和邊線都由系統畫，會跟著 macOS 的樣式
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovable = false
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { standardWindowButton(b)?.isHidden = true }
        standardWindowButton(.closeButton)?.superview?.superview?.isHidden = true   // 整條標題列，免得擋住點擊
        animationBehavior = .utilityWindow
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        background.material = .menu
        background.state = .active
        contentView = background
    }

    func reload(_ items: [MenuBarItem]) {
        permissions = Self.currentPermissions()
        rows = []
        emptyViews = []
        endDrag()
        background.subviews.forEach { $0.removeFromSuperview() }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 8, right: 6)

        func separator() {
            if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(5, after: last) }
            let line = NSBox()
            line.boxType = .separator
            stack.addArrangedSubview(line)
            stack.setCustomSpacing(5, after: line)
        }
        func text(_ s: String, size: CGFloat = 11, bold: Bool = false) {
            let t = NSTextField(labelWithString: s)
            t.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
            t.textColor = .secondaryLabelColor
            let box = NSStackView(views: [t])
            box.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 4, right: 8)
            stack.addArrangedSubview(box)
        }
        func section(_ title: String, _ list: [MenuBarItem], hidden: Bool, empty: String) {
            text(title, bold: true)
            if list.isEmpty {
                text(empty, size: 12)
                emptyViews.append((stack.arrangedSubviews.last!, hidden ? .hiddenEnd : .visibleStart))
            }
            for item in list {
                let row = PanelRow(title: item.name, note: item.missing.map { "空間還差 \($0) 點，請再收合一個圖示" }, warning: item.missing != nil, image: item.icon,
                                   buttonTitle: item.hidden ? "顯示" : "收合",
                                   onButton: { [actions] in actions.move(item) }) { [weak self] in
                    self?.close()
                    self?.actions.open(item)
                }
                row.onDrag = { [weak self, weak row] phase, point in
                    guard let self, let row else { return }
                    self.drag(row, item: item, phase: phase, at: point)
                }
                row.live = MenuBarItems.capture(item)
                rows.append((row, item))
                stack.addArrangedSubview(row)
            }
        }

        if !AXIsProcessTrusted() {
            stack.addArrangedSubview(PanelRow(title: "請先允許「輔助使用」權限", note: "點這裡設定，之後才能收合、顯示和打開圖示",
                                              image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)) { [weak self] in
                self?.close()
                self?.actions.allowAccess()
            })
            separator()
        }
        section("已收合", items.filter(\.hidden), hidden: true, empty: "沒有收合的圖示")
        separator()
        section("顯示在選單列", items.filter { !$0.hidden }, hidden: false, empty: "沒有其他圖示")
        text("直接拖動每一列，可以換順序或換區")
        if !CGPreflightScreenCaptureAccess() {
            separator()
            stack.addArrangedSubview(PanelRow(title: "顯示圖示的即時畫面…",
                                              image: NSImage(systemSymbolName: "eye", accessibilityDescription: nil)) { [weak self] in
                self?.close()
                self?.actions.allowCapture()
            })
        }

        for v in stack.arrangedSubviews { v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -12).isActive = true }
        stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        // 圖示很多、超出螢幕時，改成可以捲動
        let size = stack.fittingSize
        let height = min(size.height, maxHeight)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = size.height > height
        scroll.verticalScrollElasticity = size.height > height ? .automatic : .none
        scroll.contentView = TopClipView()
        scroll.contentView.drawsBackground = false
        scroll.documentView = stack
        scroll.frame = NSRect(x: 0, y: 0, width: size.width, height: height)
        scroll.autoresizingMask = [.width, .height]
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.widthAnchor.constraint(equalToConstant: size.width),
        ])
        setFrame(NSRect(origin: frame.origin, size: NSSize(width: size.width, height: height)), display: true)
        scroll.frame = background.bounds
        background.addSubview(scroll)
        if isVisible { place() }
    }

    private var maxHeight: CGFloat {
        let screen = button?.window?.screen ?? NSScreen.screens.first
        return (screen?.visibleFrame.height ?? 800) - 24
    }

    // MARK: 拖曳

    private func drag(_ row: PanelRow, item: MenuBarItem, phase: PanelRow.DragPhase, at point: NSPoint) {
        guard !busy else { endDrag(); return }
        let p = background.convert(point, from: nil)
        switch phase {
        case .began:
            slots = makeSlots()
            let view = NSImageView(frame: row.convert(row.bounds, to: background))
            view.image = row.snapshot()
            view.alphaValue = 0.95
            background.addSubview(view)
            ghost = view
            insertionLine.boxType = .custom
            insertionLine.borderWidth = 0
            insertionLine.fillColor = .controlAccentColor
            background.addSubview(insertionLine)
            row.alphaValue = 0.3
            fallthrough
        case .moved:
            ghost?.frame.origin.y = p.y - (ghost?.frame.height ?? 0) / 2
            let y = nearestSlot(p.y)?.y ?? p.y
            insertionLine.isHidden = !background.bounds.insetBy(dx: -40, dy: -40).contains(p)
            insertionLine.frame = NSRect(x: 12, y: y - 1, width: background.bounds.width - 24, height: 2)
        case .ended:
            let slot = insertionLine.isHidden ? nil : nearestSlot(p.y)
            row.alphaValue = 1
            endDrag()
            if let slot, !isSamePlace(item, slot.drop) { actions.drop(item, slot.drop) }
        }
    }

    private func endDrag() {
        ghost?.removeFromSuperview()
        ghost = nil
        insertionLine.removeFromSuperview()
    }

    private func makeSlots() -> [(y: CGFloat, drop: Drop)] {
        var result = emptyViews.map { (y: $0.view.convert($0.view.bounds, to: background).midY, drop: $0.drop) }
        for hidden in [true, false] {
            let list = rows.filter { $0.item.hidden == hidden }
            for r in list { result.append((r.row.convert(r.row.bounds, to: background).maxY, .before(r.item))) }
            if let last = list.last {
                result.append((last.row.convert(last.row.bounds, to: background).minY, hidden ? .hiddenEnd : .after(last.item)))
            }
        }
        return result
    }

    private func nearestSlot(_ y: CGFloat) -> (y: CGFloat, drop: Drop)? {
        slots.min { abs($0.y - y) < abs($1.y - y) }
    }

    private func isSamePlace(_ item: MenuBarItem, _ drop: Drop) -> Bool {
        let list = rows.map(\.item).filter { $0.hidden == item.hidden }
        guard let i = list.firstIndex(where: { $0.windowID == item.windowID }) else { return false }
        switch drop {
        case .before(let other):
            return other.windowID == item.windowID || (i + 1 < list.count && list[i + 1].windowID == other.windowID)
        case .after(let other): return other.windowID == item.windowID
        case .hiddenEnd: return item.hidden && i == list.count - 1
        case .visibleStart: return false
        }
    }

    private func place() {
        guard let anchor = button?.window?.frame, let screen = button?.window?.screen ?? NSScreen.screens.first else { return }
        let x = min(max(anchor.midX - frame.width / 2, screen.frame.minX + 8), screen.frame.maxX - frame.width - 8)
        setFrameOrigin(NSPoint(x: x, y: anchor.minY - frame.height - 4))
        invalidateShadow()
    }

    func show(below button: NSStatusBarButton, items: [MenuBarItem]) {
        self.button = button
        reload(items)
        // 圖示畫面是照選單列的深淺畫的，清單底色跟著一致才看得清楚
        appearance = button.effectiveAppearance
        place()
        makeKeyAndOrderFront(nil)
        // 點清單以外的地方就關閉；點箭頭本身時交給箭頭處理，免得關掉又馬上打開
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, !self.busy else { return }
            if self.button?.window?.frame.contains(NSEvent.mouseLocation) != true { self.close() }
        }
        refresher = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !self.busy, self.ghost == nil else { return }
            // 清單開著時權限改變了，就重新整理
            if self.permissions != Self.currentPermissions() { self.reload(self.actions.refresh()) }
            else if CGPreflightScreenCaptureAccess() { self.rows.forEach { $0.row.live = MenuBarItems.capture($0.item) } }
        }
    }

    override func close() {
        guard isVisible else { return }
        refresher?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        super.close()
        onClose?()
    }
}

/// 讓內容從上往下排
private final class TopClipView: NSClipView {
    override var isFlipped: Bool { true }
}

/// 清單的一列：圖示、名稱、即時畫面，以及「收合／顯示」按鈕
final class PanelRow: NSView {
    enum DragPhase { case began, moved, ended }
    var onDrag: ((DragPhase, NSPoint) -> Void)?
    private var pressPoint: NSPoint?
    private var dragging = false

    private let action: () -> Void
    private let onButton: (() -> Void)?
    private var button: NSButton?
    private let liveView = NSImageView()
    private var hovering = false { didSet { needsDisplay = true } }

    var live: NSImage? { didSet { liveView.image = live; liveView.isHidden = live == nil } }
    var isEnabled = true { didSet { button?.isEnabled = isEnabled; alphaValue = isEnabled ? 1 : 0.5 } }

    init(title: String, note: String? = nil, warning: Bool = false, image: NSImage?, buttonTitle: String? = nil,
         onButton: (() -> Void)? = nil, action: @escaping () -> Void) {
        self.action = action
        self.onButton = onButton
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let texts = NSStackView(views: [label])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 0
        if let note {
            let n = NSTextField(labelWithString: note)
            n.font = .systemFont(ofSize: 10)
            n.textColor = warning ? .systemOrange : .secondaryLabelColor
            texts.addArrangedSubview(n)
        }
        let icon = NSImageView()
        icon.image = image
        icon.imageScaling = .scaleProportionallyUpOrDown
        liveView.imageScaling = .scaleProportionallyDown
        liveView.isHidden = true
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [icon, texts, gap, liveView])
        if buttonTitle != nil {
            let handle = NSImageView()
            handle.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
            handle.contentTintColor = .tertiaryLabelColor
            stack.insertArrangedSubview(handle, at: 0)
        }
        if let buttonTitle {
            let b = NSButton(title: buttonTitle, target: self, action: #selector(buttonClicked))
            b.controlSize = .small
            b.bezelStyle = .rounded
            b.setAccessibilityLabel("\(buttonTitle) \(title)")
            stack.addArrangedSubview(b)
            button = b
        }
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20),
            liveView.heightAnchor.constraint(lessThanOrEqualToConstant: 26),
            liveView.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
            heightAnchor.constraint(equalToConstant: note == nil ? 32 : 38),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func buttonClicked() { onButton?() }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering, isEnabled else { return }
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
    // 除了按鈕以外，整列都可以點
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if let button, hit === button || hit.isDescendant(of: button) { return button }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {
        pressPoint = event.locationInWindow
        dragging = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, let onDrag, let start = pressPoint else { return }
        let p = event.locationInWindow
        if dragging {
            onDrag(.moved, p)
        } else if hypot(p.x - start.x, p.y - start.y) > 4 {
            dragging = true
            hovering = false
            onDrag(.began, p)
        }
    }
    func snapshot() -> NSImage? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        let content = NSImage(size: bounds.size)
        content.addRepresentation(rep)
        // 加上底色，拖動時才不會和下面的字疊在一起
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSImage(size: bounds.size, flipped: false) { r in
            NSColor(white: dark ? 0.35 : 0.9, alpha: 1).setFill()
            NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
            content.draw(in: r)
            return true
        }
    }
    override func mouseUp(with event: NSEvent) {
        defer { pressPoint = nil; dragging = false }
        if dragging { onDrag?(.ended, event.locationInWindow); return }
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
}
