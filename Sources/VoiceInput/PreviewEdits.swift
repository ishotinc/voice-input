import AppKit
import Carbon.HIToolbox

/// Keep deletion positions in the unedited transcript, never substitute the
/// provisional speech recognizer's words for the final model's words.
struct PreviewEdits {
    // Anchor deletions at the last keystroke. A volatile result can retract
    // a whole clause for one update and then emit the same clause again.
    private var raw = [Character]()
    private var latest = [Character]()
    private var latestRemoved = IndexSet()
    private var removed = IndexSet()
    private(set) var visible = ""
    var hasEdits: Bool { !removed.isEmpty }

    mutating func update(_ text: String) {
        latest = Array(text)
        latestRemoved = hasEdits ? positions(in: latest) : IndexSet()
        visible = hasEdits ? filtering(latest, latestRemoved) : text
    }

    mutating func backspace() {
        guard !visible.isEmpty else { return }
        raw = latest
        removed = latestRemoved
        var i = raw.count
        while i > 0 {
            i -= 1
            if !removed.contains(i) {
                removed.insert(i)
                latestRemoved = removed
                visible.removeLast()
                return
            }
        }
    }

    func applying(to final: String) -> String {
        guard hasEdits else { return final }
        let chars = Array(final)
        let deleted = positions(in: chars)
        return filtering(chars, deleted)
    }

    private func filtering(_ chars: [Character], _ hidden: IndexSet) -> String {
        var out = ""
        for (i, ch) in chars.enumerated() where !hidden.contains(i) { out.append(ch) }
        return out
    }

    // Apple revises the provisional suffix and Whisper may insert punctuation.
    // Use aligned characters, not global replacement or a count off the end.
    private func positions(in next: [Character]) -> IndexSet {
        var prefix = 0
        while prefix < min(raw.count, next.count), raw[prefix] == next[prefix] { prefix += 1 }
        var hidden = removed.intersection(IndexSet(integersIn: 0..<prefix))
        if prefix < raw.count, prefix < next.count {
            let old = raw[prefix...].map { $0.lowercased() }
            let new = next[prefix...].map { $0.lowercased() }
            let diff = new.difference(from: old)
            var gone = IndexSet(), added = IndexSet()
            for change in diff {
                switch change {
                case .remove(let i, _, _): gone.insert(i + prefix)
                case .insert(let i, _, _): added.insert(i + prefix)
                }
            }
            var j = prefix
            for i in prefix..<raw.count where !gone.contains(i) {
                while added.contains(j) { j += 1 }
                if removed.contains(i) { hidden.insert(j) }
                j += 1
            }
        }
        // A comma or sentence break supplied only by the final decoder
        // belongs to the erased utterance, not to the words spoken later.
        for range in hidden.rangeView {
            var i = range.upperBound
            while i < next.count && (next[i].isWhitespace || "、。".contains(next[i])) {
                if i < raw.count && raw[i] == next[i] && !removed.contains(i) { break }
                hidden.insert(i)
                i += 1
            }
        }
        return hidden
    }
}

/// Installed only while the non-activating panel is recording. No other
/// keys are translated, saved, or dispatched to the app.
final class PreviewBackspace {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var action: (() -> Bool)?

    static func matches(_ key: Int64, _ flags: CGEventFlags) -> Bool {
        key == Int64(kVK_Delete) && flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty
    }

    func start(_ action: @escaping () -> Bool) {
        stop()
        self.action = action
        let callback: CGEventTapCallBack = { _, type, event, context in
            let pass = Unmanaged.passUnretained(event)
            guard let context else { return pass }
            let owner = Unmanaged<PreviewBackspace>.fromOpaque(context).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = owner.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return pass
            }
            guard type == .keyDown,
                  PreviewBackspace.matches(event.getIntegerValueField(.keyboardEventKeycode), event.flags),
                  owner.action?() == true else { return pass }
            return nil
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: CGEventMask(1) << CGEventType.keyDown.rawValue,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.write("録音中の削除を登録できませんでした")
            return
        }
        tap = port
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
        action = nil
    }

    deinit { stop() }
}
