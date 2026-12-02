import AppKit
import SnapMarkCore

struct NativeFailure: Error, CustomStringConvertible { let description: String }
@MainActor func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw NativeFailure(description: message) }
}
actor PausedRecognition {
    var requests: [CheckedContinuation<OCRResult,any Error>] = []
    func run() async throws -> OCRResult { try await withCheckedThrowingContinuation { requests.append($0) } }
    var count: Int { requests.count }
    func complete(_ index: Int) { requests[index].resume(returning: OCRResult(text: "Test",russianAvailable: true)) }
}
@MainActor @main struct NativeChecks {
    static func editor() -> EditorController {
        let screen = NSScreen.main!
        return EditorController(image: DemoImage.make(),placement: CGRect(x: 40,y: 60,width: 800,height: 500),screen: screen,background: nil)
    }
    static func main() async {
        _ = NSApplication.shared; NSApp.finishLaunching()
        var failures = 0
        func run(_ name: String,_ body: () throws -> Void) {
            do { try body(); print("PASS \(name)") } catch { failures += 1; print("FAIL \(name): \(error)") }
        }
        run("capture configuration preserves Retina pixels") {
            let config = CaptureCoordinator.imageConfiguration(pointSize: CGSize(width: 1920,height: 1243),pixelScale: 2)
            try check(config.width == 3840 && config.height == 2486,"Capture configuration downsampled the Retina display")
        }
        run("capture selection stays adjustable and exports directly from the top edge") {
            let screen = NSScreen.main!, coordinator = CaptureCoordinator()
            let snapshot = DisplaySnapshot(screen: screen, image: DemoImage.make())
            let panel = ScreenOverlayPanel(screen: screen)
            let view = CaptureView(snapshot: snapshot, coordinator: coordinator)
            panel.contentView = view
            coordinator.panels = [panel]
            coordinator.refocus()
            defer { coordinator.close() }

            var captured: CGRect?
            coordinator.onImage = { _, rect, _, _ in captured = rect }
            @MainActor func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: view.convert(CGPoint(x: x, y: y), to: nil),
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: clicks, pressure: 1)!
            }
            @MainActor func drag(from: CGPoint, to: CGPoint) {
                view.mouseDown(with: mouse(.leftMouseDown, from.x, from.y))
                view.mouseDragged(with: mouse(.leftMouseDragged, to.x, to.y))
                view.mouseUp(with: mouse(.leftMouseUp, to.x, to.y))
            }

            drag(from: CGPoint(x: 100, y: 50), to: CGPoint(x: 300, y: 150))
            try check(captured == nil, "Releasing the mouse confirmed the selection too soon")
            drag(from: CGPoint(x: 200, y: 100), to: CGPoint(x: 225, y: -20))
            try check(view.selection == CGRect(x: 125, y: 0, width: 200, height: 100),
                      "Moving past the top edge did not preserve the selection size")
            drag(from: CGPoint(x: 325, y: 100), to: CGPoint(x: 400, y: 140))
            drag(from: CGPoint(x: 125, y: 70), to: CGPoint(x: 75, y: 80))
            let expected = CGRect(x: 75, y: 0, width: 325, height: 140)
            try check(view.selection == expected && captured == nil, "Resizing an edge or corner changed the wrong sides")

            var exports: [CaptureExport] = []
            var imageSize = CGSize.zero
            coordinator.onExport = { image, action in
                exports.append(action)
                imageSize = CGSize(width: image.width, height: image.height)
                return action == .copy
            }
            @MainActor func shortcut(_ character: String, keyCode: UInt16) {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, characters: character,
                    charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode)!
                NSApp.sendEvent(event)
            }
            shortcut("s", keyCode: 1)
            try check(exports == [.save] && view.selection == expected && panel.isVisible,
                      "Cancelling save did not return to the same selection")
            shortcut("c", keyCode: 8)
            let pixels = Geometry.pixelRect(screenRect: CGRect(x: screen.frame.minX + expected.minX,
                y: screen.frame.maxY - expected.maxY, width: expected.width, height: expected.height),
                displayFrame: screen.frame, pixelSize: CGSize(width: snapshot.image.width, height: snapshot.image.height))
            try check(exports == [.save, .copy] && captured == nil && imageSize == pixels.size && coordinator.panels.isEmpty,
                      "Copy did not export the adjusted selection directly")
        }
        run("capture actions appear beside the selection and open the chosen tool") {
            let delegate = AppDelegate(), coordinator = delegate.capture
            let screen = NSScreen.main!, snapshot = DisplaySnapshot(screen: screen, image: DemoImage.make())
            let panel = ScreenOverlayPanel(screen: screen)
            let view = CaptureView(snapshot: snapshot, coordinator: coordinator)
            panel.contentView = view
            coordinator.panels = [panel]
            coordinator.refocus()
            defer { coordinator.close(); delegate.closeEditor() }
            coordinator.onImage = { image, placement, snapshot, tool in
                delegate.openEditor(image: image, placement: placement, screen: snapshot.screen, background: snapshot, tool: tool)
            }
            let top = CGPoint(x: 100, y: 100), bottom = CGPoint(x: 400, y: 300)
            @MainActor func send(_ type: NSEvent.EventType, at point: CGPoint) {
                let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                    timestamp: 0, windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
                panel.sendEvent(event)
            }
            send(.leftMouseDown, at: top)
            send(.leftMouseDragged, at: bottom)
            send(.leftMouseUp, at: bottom)
            guard let bar = view.subviews.first(where: { !$0.isHidden }),
                  let row = bar.subviews.first as? NSStackView,
                  let text = row.arrangedSubviews.compactMap({ $0 as? NSButton }).first(where: { $0.identifier?.rawValue == Tool.text.rawValue }) else {
                throw NativeFailure(description: "The text tool was unavailable after selecting the area")
            }
            try check(view.bounds.contains(bar.frame) && bar.frame.minY > bottom.y, "The action bar covers or overflows the selection")
            text.performClick(nil)
            try check(delegate.editor?.model.tool == .text && coordinator.panels.isEmpty, "The selected tool did not open the editor directly")
        }
        run("the capture editor can take keyboard focus without activating another Space") {
            let screen = NSScreen.main!, image = DemoImage.make()
            let snapshot = DisplaySnapshot(screen: screen, image: image)
            let editor = EditorController(image: image, placement: CGRect(x: 40, y: 0, width: 300, height: 100),
                                          screen: screen, background: snapshot)
            defer { editor.close() }
            editor.show()
            try check(editor.window.styleMask.contains(.nonactivatingPanel) && !editor.window.hidesOnDeactivate,
                      "The capture editor can hide or switch Spaces when the foreground app changes")
            try check(editor.window.isKeyWindow && editor.window.firstResponder === editor.canvas,
                      "The capture editor did not give the keyboard to the canvas")
        }
        run("reopening app preserves the active editor") {
            let delegate = AppDelegate(), e = editor(); delegate.editor = e
            defer { delegate.closeEditor(); delegate.welcomeWindow?.close() }
            _ = delegate.applicationShouldHandleReopen(NSApp,hasVisibleWindows: true)
            try check(delegate.welcomeWindow == nil,"Reopen replaced an active editor with the welcome window")
        }
        run("closed editor releases screenshot session") {
            weak var released: EditorController?
            autoreleasepool { var e: EditorController? = editor(); released = e; e?.close(); e = nil }
            try check(released == nil,"Editor retain cycle keeps original screenshot in memory")
        }
        run("editor color palette opens above the canvas and applies the selected color") {
            let e = editor()
            let panel = NSColorPanel.shared
            defer { e.close(); panel.orderOut(nil) }
            e.show()
            let annotation = Annotation(tool: .rectangle, points: [.zero, CGPoint(x: 50, y: 50)])
            e.model.session.add(annotation)
            e.model.select(annotation)

            e.showColorPicker()
            try check(panel.isVisible && panel.level >= e.window.level && panel.parent === e.window,
                      "The color palette is hidden behind the editor")

            panel.color = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
            let red = RGBA(red: 1, green: 0, blue: 0, alpha: 1)
            try check(e.model.session.state.annotations.first?.color == red, "The palette did not recolor the selected annotation")
            try check(e.model.annotation(at: .zero).color == red, "New annotations did not inherit the selected color")

            e.close()
            try check(!panel.isVisible, "The color palette remained visible after the editor closed")
        }
        run("visible resize handle starts resize") {
            let e = editor(); defer { e.close() }
            let a = Annotation(tool: .rectangle,points: [CGPoint(x: 20,y: 20),CGPoint(x: 120,y: 120)])
            e.model.session.add(a); e.model.tool = .select; e.model.selectedID = a.id; e.canvas.refresh()
            let r = e.canvas.rectOnView(a.bounds), p = CGPoint(x: r.maxX+4,y: r.maxY+4)
            let event = NSEvent.mouseEvent(with: .leftMouseDown,location: e.canvas.convert(p,to: nil),modifierFlags: [],timestamp: 0,windowNumber: e.window.windowNumber,context: nil,eventNumber: 1,clickCount: 1,pressure: 1)!
            e.canvas.mouseDown(with: event)
            try check(e.canvas.resize,"Visible handle selected move instead of resize")
        }
        run("clearing existing text removes object") {
            let e = editor(); defer { e.close() }
            let a = Annotation(tool: .text,points: [CGPoint(x: 20,y: 20)],text: "Remove me")
            e.show(); e.model.session.add(a); e.canvas.beginText(a)
            guard let live = e.canvas.textField?.currentEditor() else { throw NativeFailure(description: "Text editor inactive; field=\(String(describing: e.canvas.textField)), responder=\(String(describing: e.window.firstResponder)), key=\(e.window.isKeyWindow)") }
            live.string = ""; e.canvas.finishText()
            try check(e.model.session.state.annotations.isEmpty,"Empty text retained old annotation")
        }
        run("live Cyrillic text is committed before export") {
            let e = editor(); defer { e.close() }; e.show()
            let a = Annotation(tool: .text,points: [CGPoint(x: 20,y: 20)],text: "")
            e.canvas.beginText(a)
            guard let live = e.canvas.textField?.currentEditor() else { throw NativeFailure(description: "Text editor inactive; field=\(String(describing: e.canvas.textField)), responder=\(String(describing: e.window.firstResponder)), key=\(e.window.isKeyWindow)") }
            live.string = "Новый WWW"; _ = try e.rendered()
            try check(e.model.session.state.annotations.first?.text == "Новый WWW","Export discarded uncommitted input")
        }
        run("menu selectors request copy and save directly") {
            let e = editor(); defer { e.close() }; var copies = 0, saves = 0
            e.onCopy = { copies += 1 }; e.onSave = { saves += 1 }
            e.canvas.copy(nil); e.canvas.saveDocument(nil)
            try check(copies == 1 && saves == 1,"Native menu command was ignored")
        }
        run("native OCR close cancels the request lifecycle") {
            let delegate = AppDelegate(); let e = editor(); delegate.editor = e
            defer { delegate.closeEditor() }
            delegate.ocrGeneration = UUID(); e.model.ocrBusy = true
            delegate.showOCR(text: "Pending",busy: true)
            let originalWindow = delegate.ocrWindow
            delegate.showOCR(text: "Result",busy: false,copyText: "Result")
            try check(delegate.ocrWindow === originalWindow,"OCR result replaced its native window")
            delegate.ocrWindow?.close()
            try check(delegate.ocrGeneration == nil && !e.model.ocrBusy && delegate.ocrWindow == nil,"Native close did not cancel OCR")
        }
        do {
            let gate = PausedRecognition(), delegate = AppDelegate(), e = editor()
            delegate.editor = e
            delegate.recognizeImage = { _ in try await gate.run() }
            delegate.recognizeText(); let first = delegate.ocrTask
            for _ in 0..<1000 { if await gate.count >= 1 { break }; await Task.yield() }
            let firstCount = await gate.count; try check(firstCount == 1,"First recognition did not start")
            delegate.dismissOCR(); delegate.recognizeText(); let second = delegate.ocrTask
            let generation = delegate.ocrGeneration
            for _ in 0..<1000 { if await gate.count >= 2 { break }; await Task.yield() }
            let secondCount = await gate.count; try check(secondCount == 2,"Second recognition did not start")
            await gate.complete(0); await first?.value
            try check(delegate.ocrGeneration == generation && delegate.ocrTask != nil && e.model.ocrBusy,"Cancelled task cleared a newer recognition")
            await gate.complete(1); await second?.value
            try check(!e.model.ocrBusy,"Completed recognition stayed busy")
            delegate.closeEditor(); print("PASS cancelled OCR cannot clear a newer request")
        } catch { failures += 1; print("FAIL OCR generation lifecycle: \(error)") }
        do {
            let result = try await OCRService.recognize(DemoImage.make())
            try check(result.text.contains("clearer") && result.text.contains("Get started"),"Vision did not recognize the English fixture")
            if result.russianAvailable { try check(result.text.contains("Скриншоты"),"Vision did not recognize Cyrillic fixture") }
            print("PASS real Vision OCR (Russian supported: \(result.russianAvailable))")
        } catch { failures += 1; print("FAIL real Vision OCR: \(error)") }
        print("Native failures: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
