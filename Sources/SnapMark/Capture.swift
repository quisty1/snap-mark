import AppKit
import ScreenCaptureKit
import SnapMarkCore

private let minimumSelectionSize: CGFloat = 4

struct DisplaySnapshot {
    let screen: NSScreen
    let image: CGImage
}

enum CaptureExport { case copy, save }

class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    var keyHandler: ((NSEvent) -> Bool)?
    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true { return }
        super.keyDown(with: event)
    }
}

final class ScreenOverlayPanel: KeyPanel {
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        hidesOnDeactivate = false
        isOpaque = true
        backgroundColor = .black
        isReleasedWhenClosed = false
        setFrame(screen.frame, display: false)
    }

    required init?(coder: NSCoder) { nil }
}

final class CaptureCoordinator {
    var panels: [KeyPanel] = []
    var snapshots: [DisplaySnapshot] = []
    var windows: [SCWindow] = []
    var windowMode = false
    var fullDisplay = false
    var onImage: ((CGImage, CGRect, DisplaySnapshot, Tool?) -> Void)?
    var onExport: ((CGImage, CaptureExport) -> Bool)?
    var onCancel: (() -> Void)?
    var onError: ((Error) -> Void)?
    var selectionTask: Task<Void,Never>?
    var capturing = false
    static func imageConfiguration(pointSize: CGSize,pixelScale: CGFloat) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(1,Int((pointSize.width*max(1,pixelScale)).rounded()))
        config.height = max(1,Int((pointSize.height*max(1,pixelScale)).rounded()))
        config.showsCursor = false; config.captureResolution = .best
        config.pixelFormat = kCVPixelFormatType_32BGRA; config.colorSpaceName = CGColorSpace.sRGB
        return config
    }
    func start(fullDisplay: Bool = false, windowMode: Bool = false) async throws {
        guard !capturing else { return }
        capturing = true
        defer { capturing = false }
        self.fullDisplay = fullDisplay; self.windowMode = windowMode
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        windows = content.windows.filter { $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier && $0.windowLayer == 0 && $0.frame.width > 40 && $0.frame.height > 30 }
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        var result: [DisplaySnapshot] = []
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            let config = Self.imageConfiguration(pointSize: filter.contentRect.size,pixelScale: CGFloat(filter.pointPixelScale))
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            result.append(DisplaySnapshot(screen: screen,image: image))
        }
        guard !result.isEmpty else { throw CocoaError(.fileReadUnknown) }
        snapshots = result
        for snapshot in snapshots {
            let panel = ScreenOverlayPanel(screen: snapshot.screen)
            panel.contentView = CaptureView(snapshot: snapshot, coordinator: self)
            panels.append(panel)
        }
        showPanels()
    }
    func refocus() {
        guard !capturing else { return }
        showPanels()
    }
    private func showPanels() {
        let pointer = NSEvent.mouseLocation
        let panel = panels.first { ($0.contentView as? CaptureView)?.selection != nil && !windowMode }
            ?? panels.first { $0.frame.contains(pointer) } ?? panels.first
        panels.forEach { $0.orderFrontRegardless() }
        if let panel {
            panel.makeKey()
            panel.makeFirstResponder(panel.contentView)
        }
    }
    func clearSelections(except activeView: CaptureView? = nil) {
        for case let view as CaptureView in panels.compactMap(\.contentView) where view !== activeView {
            view.clearSelection()
        }
    }
    func cancel() { selectionTask?.cancel(); close(); onCancel?() }
    func close() { panels.forEach { $0.close() }; panels.removeAll(); snapshots.removeAll(); windows.removeAll() }
    func chosen(_ rect: CGRect, snapshot: DisplaySnapshot, tool: Tool? = nil) {
        guard let (image, placement) = crop(rect, snapshot: snapshot) else { return }
        close()
        onImage?(image, placement, snapshot, tool)
    }

    func export(_ action: CaptureExport, rect: CGRect, snapshot: DisplaySnapshot) {
        guard !capturing, let onExport, let (image, _) = crop(rect, snapshot: snapshot) else { return }
        capturing = true
        panels.forEach { $0.orderOut(nil) }
        let completed = onExport(image, action)
        capturing = false
        if completed { close() }
        else { showPanels() }
    }

    private func crop(_ rect: CGRect, snapshot: DisplaySnapshot) -> (CGImage, CGRect)? {
        let full = CGRect(origin: .zero,size: snapshot.screen.frame.size)
        let local = rect.intersection(full)
        guard local.width >= minimumSelectionSize, local.height >= minimumSelectionSize else { return nil }
        let global = CGRect(x: snapshot.screen.frame.minX+local.minX,y: snapshot.screen.frame.maxY-local.maxY,width: local.width,height: local.height)
        let pixels = Geometry.pixelRect(screenRect: global,displayFrame: snapshot.screen.frame,pixelSize: CGSize(width: snapshot.image.width,height: snapshot.image.height))
        guard let image = snapshot.image.cropping(to: pixels) else { return nil }
        return (image, local)
    }
    func window(at point: CGPoint, snapshot: DisplaySnapshot) -> SCWindow? {
        guard let main = NSScreen.screens.first else { return nil }
        let global = CGPoint(x: snapshot.screen.frame.minX+point.x,y: main.frame.maxY-snapshot.screen.frame.maxY+point.y)
        return windows.first { $0.frame.contains(global) }
    }
    func windowRect(at point: CGPoint, snapshot: DisplaySnapshot) -> CGRect? {
        guard let w = window(at: point,snapshot: snapshot), let main = NSScreen.screens.first else { return nil }
        return CGRect(x: w.frame.minX-snapshot.screen.frame.minX,y: w.frame.minY-(main.frame.maxY-snapshot.screen.frame.maxY),width: w.frame.width,height: w.frame.height)
    }
    func chooseWindow(at point: CGPoint, snapshot: DisplaySnapshot) {
        guard !capturing, let selected = window(at: point,snapshot: snapshot) else { return }
        capturing = true
        panels.forEach { $0.orderOut(nil) }
        selectionTask = Task { [weak self] in
            guard let self else { return }
            defer { capturing = false; selectionTask = nil }
            do {
                let filter = SCContentFilter(desktopIndependentWindow: selected)
                let config = Self.imageConfiguration(pointSize: filter.contentRect.size,pixelScale: CGFloat(filter.pointPixelScale))
                config.ignoreShadowsSingleWindow = true
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter,configuration: config)
                try Task.checkCancellation()
                let factor = min(1,min((snapshot.screen.frame.width-80)/selected.frame.width,(snapshot.screen.frame.height-200)/selected.frame.height))
                let size = CGSize(width: selected.frame.width*factor,height: selected.frame.height*factor)
                let placement = CGRect(x: (snapshot.screen.frame.width-size.width)/2,y: (snapshot.screen.frame.height-size.height)/2,width: size.width,height: size.height)
                close(); onImage?(image,placement,snapshot,nil)
            } catch is CancellationError { close() }
            catch { close(); onError?(error) }
        }
    }

}
final class CaptureView: NSView {
    private enum DragAction {
        case select
        case move(CGRect)
        case resize(CGRect, ResizeHandle)
    }

    let snapshot: DisplaySnapshot
    unowned let coordinator: CaptureCoordinator
    private let background: NSImage
    private lazy var actions = CaptureActions(
        copy: { [weak self] in self?.export(.copy) },
        save: { [weak self] in self?.export(.save) },
        edit: { [weak self] tool in self?.editSelection(with: tool) }
    )
    private var drag: (origin: CGPoint, action: DragAction)?
    private(set) var selection: CGRect?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    init(snapshot: DisplaySnapshot, coordinator: CaptureCoordinator) {
        self.snapshot = snapshot; self.coordinator = coordinator
        background = NSImage(cgImage: snapshot.image, size: snapshot.screen.frame.size)
        super.init(frame: CGRect(origin: .zero,size: snapshot.screen.frame.size))
        actions.isHidden = true
        addSubview(actions)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds,cursor: .crosshair) }
    override func draw(_ dirtyRect: NSRect) {
        background.draw(in: bounds)
        NSColor.black.withAlphaComponent(0.35).setFill(); bounds.fill()
        let hintY = max(18, snapshot.screen.safeAreaInsets.top + 10)
        let selected = coordinator.fullDisplay ? bounds : selection
        if let r = selected, !r.isEmpty {
            NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: r).addClip()
            background.draw(in: bounds); NSGraphicsContext.restoreGraphicsState()
            NSColor.white.setStroke(); let border = NSBezierPath(rect: r); border.lineWidth = 1.5; border.stroke()
            let label = "\(Int(r.width*snapshot.imageSizeScale)) × \(Int(r.height*snapshot.imageSizeScale))"
            drawLabel(label, centeredAt: min(bounds.maxX - 80, max(80, r.midX)), y: max(hintY + 30, r.minY - 28))
            if isAreaMode, drag == nil {
                for handle in ResizeHandle.all {
                    let p = handle.point(on: r)
                    let marker = NSBezierPath(ovalIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6))
                    NSColor.white.setFill(); marker.fill()
                    NSColor.black.withAlphaComponent(0.65).setStroke(); marker.stroke()
                }
            }
        }
        let hint: String
        if coordinator.fullDisplay {
            hint = tr("Click to capture display · Esc: cancel", "Щелчок: снять экран · Esc: отменить")
        } else if coordinator.windowMode {
            hint = tr("Click a window · Space: area · Esc: cancel", "Щёлкните по окну · Пробел: область · Esc: отменить")
        } else if selection != nil && drag == nil {
            hint = tr("⌘C: copy · ⌘S: save · Esc: cancel", "⌘C: копировать · ⌘S: сохранить · Esc: отменить")
        } else {
            hint = tr("Drag to select an area · Space: window · Esc: cancel", "Выделите область · Пробел: окно · Esc: отменить")
        }
        drawLabel(hint, centeredAt: bounds.midX, y: hintY)
    }
    private func drawLabel(_ value: String, centeredAt x: CGFloat, y: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13,weight: .medium),.foregroundColor: NSColor.white]
        let size = (value as NSString).size(withAttributes: attrs)
        let point = CGPoint(x: x - size.width / 2, y: y)
        let r = CGRect(x: point.x-10,y: point.y-6,width: size.width+20,height: size.height+12)
        NSColor.black.withAlphaComponent(0.7).setFill(); NSBezierPath(roundedRect: r,xRadius: 8,yRadius: 8).fill()
        (value as NSString).draw(at: point,withAttributes: attrs)
    }
    private var isAreaMode: Bool { !coordinator.fullDisplay && !coordinator.windowMode }
    private var readySelection: CGRect? { isAreaMode && drag == nil ? selection : nil }

    private func updateActions() {
        guard let selection = readySelection else { actions.isHidden = true; return }
        let visible = bounds.insetBy(dx: 14, dy: 14)
        let top = max(visible.minY, snapshot.screen.safeAreaInsets.top + 8)
        let size = actions.frame.size
        let below = max(top, selection.maxY + 10)
        let above = selection.minY - size.height - 10
        let x = max(visible.minX, min(selection.maxX - size.width, visible.maxX - size.width))
        let y = below + size.height <= visible.maxY ? below : max(top, above)
        actions.setFrameOrigin(CGPoint(x: x, y: y))
        actions.isHidden = false
    }

    func clearSelection() {
        drag = nil
        selection = nil
        updateActions()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    private func updateHover(at point: CGPoint) {
        if coordinator.windowMode {
            selection = coordinator.windowRect(at: point, snapshot: snapshot)
            needsDisplay = true
        }
        updateCursor(at: point)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey(); window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if coordinator.fullDisplay { coordinator.chosen(bounds,snapshot: snapshot); return }
        if coordinator.windowMode {
            coordinator.chooseWindow(at: point, snapshot: snapshot); return
        }
        if let selection, selection.contains(point), event.clickCount == 2 {
            coordinator.chosen(selection, snapshot: snapshot)
            return
        }

        if let selection, let handle = ResizeHandle(at: point, on: selection) {
            drag = (point, .resize(selection, handle))
            handle.cursor.set()
        } else if let selection, selection.contains(point) {
            drag = (point, .move(selection))
            NSCursor.closedHand.set()
        } else {
            coordinator.clearSelections(except: self)
            clearSelection()
            drag = (point, .select)
            NSCursor.crosshair.set()
        }
        updateActions()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        updateSelection(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        updateSelection(at: point)
        drag = nil
        if let selection, selection.width < minimumSelectionSize || selection.height < minimumSelectionSize {
            self.selection = nil
        }
        updateCursor(at: point)
        updateActions()
        needsDisplay = true
    }

    private func updateSelection(at point: CGPoint) {
        guard let drag else { return }
        let delta = CGPoint(x: point.x - drag.origin.x, y: point.y - drag.origin.y)
        switch drag.action {
        case .select:
            selection = Geometry.rect(drag.origin, point).intersection(bounds)
        case .move(let rect):
            let x = min(max(rect.minX + delta.x, bounds.minX), bounds.maxX - rect.width)
            let y = min(max(rect.minY + delta.y, bounds.minY), bounds.maxY - rect.height)
            selection = CGRect(origin: CGPoint(x: x, y: y), size: rect.size)
        case .resize(let rect, let handle):
            selection = handle.resize(rect, by: delta, within: bounds)
        }
        needsDisplay = true
    }

    private func updateCursor(at point: CGPoint) {
        guard drag == nil else { return }
        guard isAreaMode, let selection else { NSCursor.crosshair.set(); return }
        if !actions.isHidden, actions.frame.contains(point) { NSCursor.arrow.set() }
        else if let handle = ResizeHandle(at: point, on: selection) { handle.cursor.set() }
        else if selection.contains(point) { NSCursor.openHand.set() }
        else { NSCursor.crosshair.set() }
    }

    private func editSelection(with tool: Tool? = nil) {
        if let selection = readySelection { coordinator.chosen(selection, snapshot: snapshot, tool: tool) }
    }

    private func export(_ action: CaptureExport) {
        if let selection = readySelection { coordinator.export(action, rect: selection, snapshot: snapshot) }
    }

    @objc func copy(_ sender: Any?) { export(.copy) }
    @objc func saveDocument(_ sender: Any?) { export(.save) }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard readySelection != nil, modifiers == .command else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": export(.copy)
        case "s": export(.save)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53:
            coordinator.cancel()
        case 49:
            coordinator.windowMode.toggle()
            coordinator.fullDisplay = false
            coordinator.clearSelections()
            if let window { updateHover(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
        case 36, 76:
            editSelection()
        default:
            super.keyDown(with: event)
        }
    }
}

private final class CaptureActions: NSVisualEffectView {
    private let copy: () -> Void
    private let save: () -> Void
    private let edit: (Tool) -> Void

    init(copy: @escaping () -> Void, save: @escaping () -> Void, edit: @escaping (Tool) -> Void) {
        self.copy = copy
        self.save = save
        self.edit = edit
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        for tool in [Tool.pen, .arrow, .rectangle, .text] {
            let button = makeButton(tool.title, symbol: tool.symbol, action: #selector(editPressed(_:)), showsTitle: false)
            button.identifier = NSUserInterfaceItemIdentifier(tool.rawValue)
            row.addArrangedSubview(button)
        }
        let saveButton = makeButton(tr("Save", "Сохранить"), symbol: "square.and.arrow.down", action: #selector(savePressed))
        saveButton.toolTip = tr("Save selected area (⌘S)", "Сохранить выделенную область (⌘S)")
        row.addArrangedSubview(saveButton)
        let copyButton = makeButton(tr("Copy", "Копировать"), symbol: "doc.on.doc", action: #selector(copyPressed))
        copyButton.toolTip = tr("Copy selected area (⌘C)", "Копировать выделенную область (⌘C)")
        row.addArrangedSubview(copyButton)
        row.frame.size = row.fittingSize
        frame.size = row.frame.size
        addSubview(row)
    }

    required init?(coder: NSCoder) { nil }

    private func makeButton(_ title: String, symbol: String, action: Selector, showsTitle: Bool = true) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.imagePosition = showsTitle ? .imageLeading : .imageOnly
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityLabel(title)
        button.toolTip = title
        return button
    }

    @objc private func copyPressed() { copy() }
    @objc private func savePressed() { save() }
    @objc private func editPressed(_ sender: NSButton) {
        if let id = sender.identifier, let tool = Tool(rawValue: id.rawValue) { edit(tool) }
    }
}

private struct ResizeHandle {
    private enum Axis: CaseIterable {
        case min, middle, max

        func position(_ low: CGFloat, _ high: CGFloat) -> CGFloat {
            switch self {
            case .min: low
            case .middle: (low + high) / 2
            case .max: high
            }
        }

        static func nearestEdge(to value: CGFloat, minimum: CGFloat, maximum: CGFloat) -> Self {
            let tolerance = Swift.min(7, (maximum - minimum) / 3)
            if abs(value - minimum) <= tolerance { return .min }
            if abs(value - maximum) <= tolerance { return .max }
            return .middle
        }

        func resize(_ range: ClosedRange<CGFloat>, by delta: CGFloat, within limits: ClosedRange<CGFloat>) -> ClosedRange<CGFloat> {
            switch self {
            case .min:
                Swift.min(Swift.max(range.lowerBound + delta, limits.lowerBound), range.upperBound - minimumSelectionSize)...range.upperBound
            case .middle:
                range
            case .max:
                range.lowerBound...Swift.max(Swift.min(range.upperBound + delta, limits.upperBound), range.lowerBound + minimumSelectionSize)
            }
        }
    }

    private let x: Axis
    private let y: Axis

    static let all = Axis.allCases.flatMap { x in
        Axis.allCases.filter { x != .middle || $0 != .middle }.map { ResizeHandle(x: x, y: $0) }
    }

    private init(x: Axis, y: Axis) { self.x = x; self.y = y }

    init?(at point: CGPoint, on rect: CGRect) {
        guard rect.insetBy(dx: -7, dy: -7).contains(point) else { return nil }
        let x = Axis.nearestEdge(to: point.x, minimum: rect.minX, maximum: rect.maxX)
        let y = Axis.nearestEdge(to: point.y, minimum: rect.minY, maximum: rect.maxY)
        guard x != .middle || y != .middle else { return nil }
        // The hit area extends outside an edge, but not past a corner in only one axis.
        if x == .middle && !(rect.minX...rect.maxX).contains(point.x) { return nil }
        if y == .middle && !(rect.minY...rect.maxY).contains(point.y) { return nil }
        self.init(x: x, y: y)
    }

    func point(on rect: CGRect) -> CGPoint {
        CGPoint(x: x.position(rect.minX, rect.maxX), y: y.position(rect.minY, rect.maxY))
    }

    func resize(_ rect: CGRect, by delta: CGPoint, within bounds: CGRect) -> CGRect {
        let horizontal = x.resize(rect.minX...rect.maxX, by: delta.x, within: bounds.minX...bounds.maxX)
        let vertical = y.resize(rect.minY...rect.maxY, by: delta.y, within: bounds.minY...bounds.maxY)
        return CGRect(x: horizontal.lowerBound, y: vertical.lowerBound,
                      width: horizontal.upperBound - horizontal.lowerBound, height: vertical.upperBound - vertical.lowerBound)
    }

    var cursor: NSCursor {
        if #available(macOS 15, *) {
            let position: NSCursor.FrameResizePosition? = switch (x, y) {
            case (.min, .min): .topLeft
            case (.middle, .min): .top
            case (.max, .min): .topRight
            case (.min, .middle): .left
            case (.max, .middle): .right
            case (.min, .max): .bottomLeft
            case (.middle, .max): .bottom
            case (.max, .max): .bottomRight
            case (.middle, .middle): nil
            }
            if let position { return .frameResize(position: position, directions: .all) }
        }
        return .crosshair
    }
}

extension DisplaySnapshot { var imageSizeScale: CGFloat { CGFloat(image.width)/screen.frame.width } }
