import Foundation

/// A recording-local suggestion, never a transcript. Revisions may shrink it.
struct StableDraft {
    private var previous = ""
    private var latest = ""
    private(set) var stable = ""
    private var reviewed = ""
    private var source = ""

    mutating func update(_ text: String) {
        let next = String(text.prefix(600))
        guard next != latest else { return }
        stable = previous.commonPrefix(with: latest).commonPrefix(with: next)
        previous = latest
        latest = next
        if !latest.hasPrefix(source) { source = ""; reviewed = "" }
    }

    mutating func review(_ text: String, snapshot: String) {
        guard !snapshot.isEmpty, stable.hasPrefix(snapshot), !text.isEmpty else { return }
        // Match at an unambiguous anchor. Ignore Whisper's unfinished tail.
        let checked = String(text.prefix(600))
        for size in [8, 5, 3] where snapshot.count >= size {
            for offset in 0...min(12, snapshot.count - size) {
                let prefix = snapshot.dropLast(offset)
                let anchor = String(prefix.suffix(size))
                guard let hit = checked.range(of: anchor, options: .backwards),
                      checked.distance(from: hit.upperBound, to: checked.endIndex) <= 32,
                      checked[..<hit.lowerBound].range(of: anchor) == nil,
                      prefix.dropLast(size).range(of: anchor) == nil else { continue }
                reviewed = String(checked[..<hit.upperBound])
                source = String(prefix)
                return
            }
        }
    }

    var proposal: String {
        reviewed + latest.dropFirst(source.count)
    }
}
