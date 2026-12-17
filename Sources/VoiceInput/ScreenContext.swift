import AppKit
import ApplicationServices

/// One recording's bounded accessibility text, held only in memory.
struct ScreenContext {
    let appName: String
    let windowTitle: String
    let focusedText: String
    var conversation: [String] = []

    var referenceText: String {
        String("App: \(appName)\nWindow: \(windowTitle)\nNearby text: \(focusedText)".prefix(6500))
    }

    /// Extract word-shaped spelling hints only, never full screen sentences/instructions.
    var vocabulary: [String] {
        let pattern = #"[A-Za-z][A-Za-z0-9_-]{2,39}|[ァ-ヶー]{2,20}|[一-龯]{2,10}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let vocabularyText = appName + " " + windowTitle + " " + focusedText
        let source = vocabularyText as NSString
        var seen = Set<String>()
        return regex.matches(in: vocabularyText, range: NSRange(location: 0, length: source.length))
            .map { source.substring(with: $0.range) }
            .filter { seen.insert($0).inserted }
            .prefix(32).map { $0 }
    }

    /// Whisper のヒント。優先度と長さは HintPrompt で決める。
    func initialPrompt(terms: TermDictionary, learned: [String] = []) -> String {
        HintPrompt.build(screen: vocabulary, learned: learned, dictionary: terms.entries.map(\.correct), conversation: conversation)
    }

    static func capture(app: NSRunningApplication?, allowOwnProcess: Bool = false) -> ScreenContext? {
        func unavailable(_ reason: String) -> ScreenContext? {
            Log.write("画面参照不可: \(reason) app=\(app?.bundleIdentifier ?? "unknown")")
            return nil
        }
        guard AXIsProcessTrusted() else { return unavailable("アクセシビリティ未許可") }
        guard let app, (allowOwnProcess || app.processIdentifier != ProcessInfo.processInfo.processIdentifier) else { return unavailable("対象アプリなし・自アプリ") }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        let deadline = Date().addingTimeInterval(1.5)
        AXUIElementSetMessagingTimeout(application, 0.1)
        // Electron/Chromium expose their text tree only after an accessibility client requests it.
        // This enables the target's tree, not macOS permissions; never show a permission prompt.
        for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            var settable = DarwinBoolean(false)
            let supported = AXUIElementIsAttributeSettable(application, attribute as CFString, &settable) == .success && settable.boolValue
            let chromium = app.bundleIdentifier?.hasPrefix("com.google.Chrome") == true
                || app.bundleURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } == true
            if supported || chromium {
                let status = AXUIElementSetAttributeValue(application, attribute as CFString, kCFBooleanTrue)
                Log.write("画面参照 AX公開要求 \(attribute)=\(status.rawValue)")
            }
        }
        var lastAXError: AXError = .success
        func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            guard Date() < deadline else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.1)
            var result: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &result)
            guard error == .success else { lastAXError = error; return nil }
            return result
        }
        func element(_ owner: AXUIElement, _ attribute: String) -> AXUIElement? {
            guard let object = value(owner, attribute), CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
            return (object as! AXUIElement)
        }
        func focusedElement() -> AXUIElement? {
            if let local = element(application, kAXFocusedUIElementAttribute) { return local }
            // Some applications expose focus only through the system-wide accessibility object.
            if let systemFocus = element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) {
                var pid: pid_t = 0
                if AXUIElementGetPid(systemFocus, &pid) == .success, pid == app.processIdentifier { return systemFocus }
            }
            return nil
        }
        var focus = focusedElement()
        for _ in 0..<3 where focus == nil && Date() < deadline {
            guard allowOwnProcess || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return unavailable("取得中に対象が変化") }
            Thread.sleep(forTimeInterval: 0.05)
            focus = focusedElement()
        }
        guard let focused = focus else { return unavailable("フォーカス取得失敗 AX=\(lastAXError.rawValue)") }
        // Fail closed when the focused field cannot be classified; check its ancestors too.
        guard value(focused, kAXRoleAttribute) as? String != nil else { return unavailable("入力欄の種類を判別できない") }
        Log.write("画面参照 focus role=\(value(focused, kAXRoleAttribute) as? String ?? "unknown") subrole=\(value(focused, kAXSubroleAttribute) as? String ?? "none")")
        var ancestor: AXUIElement? = focused
        for _ in 0..<6 {
            guard let current = ancestor else { break }
            if (value(current, kAXSubroleAttribute) as? String) == "AXSecureTextField" { return unavailable("パスワード欄を除外") }
            ancestor = element(current, kAXParentAttribute)
        }
        let window = element(application, kAXFocusedWindowAttribute)
        let title = window.flatMap { value($0, kAXTitleAttribute) as? String } ?? ""
        // Prefer selection; avoid traversing the whole screen or unrelated windows.
        let selected = value(focused, kAXSelectedTextAttribute) as? String ?? ""
        let text = selected.isEmpty ? (value(focused, kAXValueAttribute) as? String ?? "") : selected
        // Find the nearest pane directly above this composer. Do not start
        // from the whole window: that also traverses other chats and tabs.
        func frame(_ node: AXUIElement) -> CGRect? {
            var p = CGPoint.zero, s = CGSize.zero
            guard let pos = value(node, kAXPositionAttribute), CFGetTypeID(pos) == AXValueGetTypeID(),
                  let size = value(node, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID(),
                  AXValueGetValue(pos as! AXValue, .cgPoint, &p),
                  AXValueGetValue(size as! AXValue, .cgSize, &s), s.width > 0, s.height > 0 else { return nil }
            return CGRect(origin: p, size: s)
        }
        func children(_ node: AXUIElement) -> [AXUIElement] {
            (value(node, kAXVisibleChildrenAttribute) as? [AXUIElement])
                ?? (value(node, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        func conversationPane(_ field: CGRect) -> (AXUIElement, CGRect)? {
            var branch = focused
            for _ in 0..<12 {
                guard let parent = element(branch, kAXParentAttribute),
                      value(parent, kAXRoleAttribute) as? String != kAXWindowRole,
                      value(parent, kAXSubroleAttribute) as? String != "AXSecureTextField" else { break }
                if let area = frame(parent), area.minY < field.minY - 80 {
                    for sibling in children(parent).suffix(32).reversed() where !CFEqual(sibling, branch) {
                        guard let rect = frame(sibling), ConversationHints.isPane(rect, above: field),
                              let role = value(sibling, kAXRoleAttribute) as? String,
                              ["AXGroup", "AXScrollArea", "AXList", "AXWebArea", "AXOutline"].contains(role)
                        else { continue }
                        return (sibling, rect)
                    }
                }
                branch = parent
            }
            return nil
        }
        let pane = frame(focused).flatMap(conversationPane)
        var stack: [AXUIElement] = pane.map { [$0.0] } ?? []
        var messages = [String]()
        var length = 0
        var seenLabels = Set<String>()
        var seenNodes = Set<AXUIElement>()
        // AX children are ordered top to bottom. Visit the bottom first so
        // long threads cannot exhaust the budget before the most recent turn.
        while let node = stack.popLast(), let bounds = pane?.1, seenNodes.count < 240,
              length < 4800, Date().addingTimeInterval(0.35) < deadline {
            guard seenNodes.insert(node).inserted,
                  let role = value(node, kAXRoleAttribute) as? String,
                  !["AXToolbar", "AXButton", "AXTextField", "AXTextArea", "AXMenu", "AXTabGroup"].contains(role),
                  !["AXSecureTextField", "AXLandmarkNavigation", "AXTimeGroup", "AXCodeStyleGroup"].contains(value(node, kAXSubroleAttribute) as? String ?? "")
            else { continue }
            if role == kAXStaticTextRole {
                guard let rect = frame(node), rect.intersects(bounds),
                      let label = value(node, kAXValueAttribute) as? String,
                      label.count >= 2, ConversationHints.eligible(label), seenLabels.insert(label).inserted else { continue }
                let part = String(label.suffix(min(1000, 4800 - length)))
                messages.append(part)
                length += part.count + 1
            } else {
                stack.append(contentsOf: children(node).suffix(max(0, 240 - seenNodes.count - stack.count)))
            }
        }
        guard allowOwnProcess || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              let current = focusedElement(), CFEqual(current, focused) else { return nil }
        if let window {
            guard let active = element(application, kAXFocusedWindowAttribute), CFEqual(window, active),
                  (value(active, kAXTitleAttribute) as? String ?? "") == title else { return nil }
        }
        let draft = String(text.suffix(1200))
        let topics = ConversationHints.extract(messages.reversed(), draft: draft)
        return ScreenContext(appName: String((app.localizedName ?? "").prefix(100)),
                             windowTitle: String(title.prefix(300)),
                             focusedText: draft + "\n" + messages.joined(separator: "\n"),
                             conversation: topics)
    }
}

/// A recording owns one immutable snapshot. Only background preparation
/// for early inference may wait. The stop path takes what is already ready.
final class ScreenPreparation {
    private let group = DispatchGroup()
    private var result: ScreenContext?

    convenience init(app: NSRunningApplication?) {
        self.init { ScreenContext.capture(app: app) }
    }

    init(capture: @escaping () -> ScreenContext?) {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let snapshot = capture()
            self.result = snapshot
            self.group.leave()
            Log.write("画面参照: \(snapshot?.focusedText.count ?? 0)文字取得・話題\(snapshot?.conversation.count ?? 0)件（本文非保存）")
        }
    }
    var ready: ScreenContext? { group.wait(timeout: .now()) == .success ? result : nil }
    func wait() -> ScreenContext? { group.wait(); return result }
}
