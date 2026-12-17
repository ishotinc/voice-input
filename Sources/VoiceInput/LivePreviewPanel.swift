import AppKit

/// 入力フォーカスを奪わず録音状態と暫定文字を表示する小窓。
final class LivePreviewPanel {
    private static let statusSize = NSSize(width: 436, height: 40)
    private static let textWidth: CGFloat = 436
    private static let horizontalPadding: CGFloat = 18
    private let panel: NSPanel
    private let content = ContentView(frame: NSRect(origin: .zero, size: statusSize))
    private var generation: UUID?
    private var movedOrigin: NSPoint?

    private func bounded(_ origin: NSPoint, size: NSSize, on screen: NSScreen) -> NSPoint {
        let area = screen.visibleFrame
        return NSPoint(x: max(area.minX, min(origin.x, area.maxX - size.width)),
                       y: max(area.minY, min(origin.y, area.maxY - size.height)))
    }

    private func move(to point: NSPoint, offset: NSPoint) {
        guard generation != nil,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(point) })
                ?? panel.screen ?? NSScreen.main else { return }
        let proposed = NSPoint(x: point.x - offset.x, y: point.y - offset.y)
        panel.setFrameOrigin(bounded(proposed, size: panel.frame.size, on: screen))
        movedOrigin = panel.frame.origin
    }
    var isVisible: Bool { panel.isVisible }
    var displayedText: String { content.text }
    var isStatusOnly: Bool { panel.frame.size == Self.statusSize }

    init() {
        panel = NSPanel(contentRect: content.bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = content
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        content.movePanel = { [weak self] point, offset in self?.move(to: point, offset: offset) }
    }

    func level(_ peak: Float, token: UUID) {
        guard generation == token else { return }
        content.push(peak)
    }

    @discardableResult func show(cancel: @escaping () -> Void = {}, finish: @escaping () -> Void = {}) -> UUID {
        let token = UUID()
        generation = token
        content.begin(cancel: cancel, finish: finish)
        render(status: "録音中", text: "")
        if let movedOrigin, let screen = NSScreen.screens.first(where: { $0.frame.contains(movedOrigin) }) {
            panel.setFrameOrigin(bounded(movedOrigin, size: panel.frame.size, on: screen))
        } else if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            movedOrigin = nil
            panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - panel.frame.width / 2,
                                         y: screen.visibleFrame.minY + 70))
        }
        panel.orderFrontRegardless()
        return token
    }

    func update(status: String, text: String? = nil, for token: UUID) {
        guard token == generation else { return }
        render(status: status, text: text ?? content.text)
    }

    func close(for token: UUID) {
        guard token == generation else { return }
        generation = nil
        content.end()
        panel.orderOut(nil)
        render(status: "", text: "")
    }

    private func render(status: String, text: String) {
        let size = content.update(status: status, text: text)
        var frame = panel.frame
        if frame.size != size {
            frame.origin.x = frame.midX - size.width / 2
            frame.size = size
            if let screen = panel.screen {
                frame.origin = bounded(frame.origin, size: size, on: screen)
            }
            panel.setFrame(frame, display: panel.isVisible)
            panel.invalidateShadow()
        }
    }

    private final class ContentView: NSView {
        var movePanel: ((NSPoint, NSPoint) -> Void)?
        private var dragOffset: NSPoint?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            dragOffset = event.locationInWindow
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let dragOffset else { return }
            movePanel?(window.convertPoint(toScreen: event.locationInWindow), dragOffset)
        }

        override func mouseUp(with event: NSEvent) { dragOffset = nil }

        override func resetCursorRects() {
            super.resetCursorRects()
            if doneButton.isHidden {
                addCursorRect(bounds, cursor: .openHand)
            } else {
                addCursorRect(NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - 40)), cursor: .openHand)
                addCursorRect(NSRect(x: 36, y: bounds.height - 40, width: bounds.width - 76, height: 40), cursor: .openHand)
            }
        }

        private let cancelButton = NSButton()
        private let doneButton = NSButton()
        private var onCancel: (() -> Void)?
        private var onFinish: (() -> Void)?
        private var timer: Timer?
        private var started = 0.0
        private var elapsed = 0
        private var peak: CGFloat = 0
        private var wave = Array(repeating: CGFloat(0), count: 9)

        func begin(cancel: @escaping () -> Void, finish: @escaping () -> Void) {
            end()
            dragOffset = nil
            onCancel = cancel
            onFinish = finish
            elapsed = 0
            started = ProcessInfo.processInfo.systemUptime
            timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.elapsed = Int(ProcessInfo.processInfo.systemUptime - self.started)
                self.wave.removeFirst()
                self.wave.append(self.peak)
                self.peak *= 0.45
                self.needsDisplay = true
            }
        }

        func push(_ value: Float) { peak = max(peak, min(1, CGFloat(value) * 5)) }

        func end() {
            timer?.invalidate()
            timer = nil
            onCancel = nil
            onFinish = nil
            peak = 0
            wave = Array(repeating: 0, count: 9)
        }

        func press(finish: Bool) {
            let button = finish ? doneButton : cancelButton
            if !button.isHidden { button.performClick(nil) }
        }

        @objc private func cancelInput() { onCancel?() }
        @objc private func finishInput() { onFinish?() }

        private let storage = NSTextStorage()
        private let textLayout = NSLayoutManager()
        private let container = NSTextContainer(containerSize: NSSize(
            width: textWidth - 2 * horizontalPadding, height: CGFloat.greatestFiniteMagnitude
        ))
        private var visibleGlyphs = NSRange()
        private var textTop: CGFloat = 0
        private var status = ""
        private(set) var text = ""
        override var isFlipped: Bool { true }

        override init(frame: NSRect) {
            super.init(frame: frame)
            for (button, symbol, title, action) in [
                (cancelButton, "xmark", "録音を取り消す", #selector(cancelInput)),
                (doneButton, "checkmark.circle.fill", "録音を止めて入力する", #selector(finishInput))
            ] {
                button.isBordered = false
                button.title = ""
                button.imagePosition = .imageOnly
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
                    .withSymbolConfiguration(.init(pointSize: button === doneButton ? 23 : 11, weight: .medium))
                button.contentTintColor = .labelColor
                button.toolTip = title
                button.target = self
                button.action = action
                button.setAccessibilityLabel(title)
                addSubview(button)
            }
            container.lineFragmentPadding = 0
            textLayout.addTextContainer(container)
            storage.addLayoutManager(textLayout)
        }

        required init?(coder: NSCoder) { nil }

        func update(status: String, text: String) -> NSSize {
            let recording = status == "録音中"
            if !recording { end() }
            let changed = doneButton.isHidden == recording
            cancelButton.isHidden = !recording
            doneButton.isHidden = !recording
            if changed { window?.invalidateCursorRects(for: self) }
            self.status = recording ? "聞き取り中…" : status
            self.text = text
            needsDisplay = true
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                storage.setAttributedString(NSAttributedString(string: ""))
                visibleGlyphs = NSRange()
                return statusSize
            }

            storage.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor
            ]))
            let glyphs = textLayout.glyphRange(for: container)
            var lastLines: [(rect: NSRect, range: NSRange)] = []
            textLayout.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, range, _ in
                lastLines.append((rect, range))
                if lastLines.count > 5 { lastLines.removeFirst() }
            }
            guard let first = lastLines.first, let last = lastLines.last else { return statusSize }
            visibleGlyphs = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
            textTop = first.rect.minY
            return NSSize(width: textWidth, height: 58 + ceil(last.rect.maxY - textTop))
        }

        override func layout() {
            super.layout()
            cancelButton.frame = NSRect(x: 0, y: bounds.height - 40, width: 36, height: 40)
            doneButton.frame = NSRect(x: bounds.width - 40, y: bounds.height - 40, width: 40, height: 40)
        }

        override func draw(_ dirtyRect: NSRect) {
            let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 20, yRadius: 20)
            NSColor.textBackgroundColor.setFill()
            shape.fill()
            NSColor.separatorColor.setStroke()
            shape.lineWidth = 0.5
            shape.stroke()
            let y = bounds.height - 20
            NSColor.labelColor.withAlphaComponent(0.84).setFill()
            for (i, value) in wave.enumerated() {
                let h = 3 + value * 17
                NSBezierPath(roundedRect: NSRect(x: 39 + CGFloat(i)*5, y: y-h/2, width: 3, height: h),
                             xRadius: 1.5, yRadius: 1.5).fill()
            }
            (status as NSString).draw(at: NSPoint(x: 90, y: y-9), withAttributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor
            ])
            let time = String(format: "%d:%02d", elapsed/60, elapsed%60) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
            time.draw(at: NSPoint(x: bounds.width - 42 - time.size(withAttributes: attrs).width, y: y-8),
                      withAttributes: attrs)
            if visibleGlyphs.length > 0 {
                textLayout.drawGlyphs(forGlyphRange: visibleGlyphs, at: NSPoint(x: horizontalPadding, y: 13 - textTop))
            }
        }
    }

    func clickForTest(finish: Bool) {
        content.press(finish: finish)
    }

    static func testDrag() -> Bool {
        guard let screen = NSScreen.main else { return false }
        let preview = LivePreviewPanel()
        let token = UUID()
        preview.generation = token
        let area = screen.visibleFrame
        let original = NSPoint(x: area.midX - statusSize.width / 2, y: area.minY + 70)
        preview.panel.setFrameOrigin(original)
        preview.render(status: "録音中", text: "")
        let view = preview.content
        view.layoutSubtreeIfNeeded()
        guard view.hitTest(NSPoint(x: 15, y: 20)) is NSButton,
              view.hitTest(NSPoint(x: 415, y: 20)) is NSButton else { return false }
        func drag(_ delta: CGFloat) {
            func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 20), modifierFlags: [],
                    timestamp: 0, windowNumber: preview.panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1)!
            }
            view.mouseDown(with: event(.leftMouseDown, 100))
            view.mouseDragged(with: event(.leftMouseDragged, 100 + delta))
            view.mouseUp(with: event(.leftMouseUp, 100))
        }
        drag(40)
        let moved = preview.panel.frame.origin
        guard abs(moved.x - original.x - 40) <= 1 else { return false }
        preview.update(status: "録音中", text: String(repeating: "移動", count: 120), for: token)
        guard preview.panel.frame.origin == moved else { return false }
        preview.update(status: "仕上げ中…", for: token)
        drag(-30)
        guard abs(preview.panel.frame.minX - moved.x + 30) <= 1 else { return false }
        drag(100000)
        guard area.contains(preview.panel.frame) else { return false }
        preview.close(for: token)
        print("PASS: 録音・仕上げ中のドラッグ、ボタン、文字更新、画面端")
        return true
    }

    static func renderSamples(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let preview = LivePreviewPanel()
        let short = "来週の打ち合わせは木曜日の午前に変更します。"
        let long = (1...9).map { "議題\($0)の資料と進捗を共有します。" }.joined(separator: "\n")
            + "\n最後に担当者と次回の予定を確認します。"
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let theme = NSAppearance(named: appearance)
            preview.panel.appearance = theme
            preview.content.appearance = theme
            for (phase, status) in [("recording", "録音中"), ("finishing", "仕上げ中…")] {
                for (length, sample) in [("idle", ""), ("short", short), ("long", long)] {
                    preview.render(status: status, text: sample)
                    let view = preview.content
                    view.layoutSubtreeIfNeeded()
                    guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    view.cacheDisplay(in: view.bounds, to: image)
                    guard let png = image.representation(using: .png, properties: [:]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    try png.write(to: folder.appendingPathComponent("\(phase)-\(mode)-\(length).png"), options: .atomic)
                }
            }
        }
    }
}
