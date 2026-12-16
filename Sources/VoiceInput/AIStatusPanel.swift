import AppKit

/// 前面のアプリの操作を妨げずに、AI 再接続や録音のやり直しの結果を知らせる。
final class AIStatusPanel {
    struct Action {
        let title: String
        let handler: () -> Void
    }

    private final class Target: NSObject {
        let handler: () -> Void
        init(_ handler: @escaping () -> Void) { self.handler = handler }
        @objc func fire() { handler() }
    }

    private var panel: NSPanel?
    private var targets: [Target] = []

    func show(message: String, actions: [Action]) {
        close()
        let label = NSTextField(wrappingLabelWithString: message)
        label.preferredMaxLayoutWidth = 320
        label.widthAnchor.constraint(equalToConstant: 320).isActive = true
        let stack = NSStackView(views: [label])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        for action in actions {
            let target = Target(action.handler)
            targets.append(target)
            let button = NSButton(title: action.title, target: target, action: #selector(Target.fire))
            button.bezelStyle = .rounded
            button.widthAnchor.constraint(equalToConstant: 320).isActive = true
            stack.addArrangedSubview(button)
        }
        let size = stack.fittingSize
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "音声入力"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentView = stack
        if let frame = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: frame.maxX - window.frame.width - 16, y: frame.maxY - 8))
        }
        panel = window
        window.orderFrontRegardless()
    }

    func close() {
        panel?.close()
        panel = nil
        targets = []
    }
}
