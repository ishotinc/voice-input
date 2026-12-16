import Foundation

/// Bounded parallel correction. Nothing is returned until every sentence succeeds.
enum SentencePolisher {
    static func map(_ sentences: [String], concurrency: Int = 3,
                    transform: @escaping (Int, String) throws -> String) throws -> [String] {
        guard !sentences.isEmpty else { return [] }
        final class State {
            let lock = NSLock()
            var next = 0
            var results: [String?]
            var error: Error?
            init(count: Int) { results = Array(repeating: nil, count: count) }
        }
        let state = State(count: sentences.count), group = DispatchGroup()
        for _ in 0..<min(max(1, concurrency), sentences.count) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                while true {
                    state.lock.lock()
                    guard state.error == nil, state.next < sentences.count else { state.lock.unlock(); return }
                    let index = state.next; state.next += 1
                    state.lock.unlock()
                    do {
                        let value = try transform(index, sentences[index])
                        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Polisher.rejected("文ごとの補正", "空の結果 文\(index + 1)") }
                        state.lock.lock(); state.results[index] = value; state.lock.unlock()
                    } catch {
                        state.lock.lock(); if state.error == nil { state.error = error }; state.lock.unlock()
                        return
                    }
                }
            }
        }
        group.wait()
        if let error = state.error { throw error }
        guard state.results.allSatisfy({ $0 != nil }) else { throw Polisher.rejected("文ごとの補正", "結果の抜け") }
        return state.results.map { $0! }
    }
}
