import Foundation

/// 貼り付けを終えた通常録音から、自動の語だけを更新する。
final class TermLearning {
    typealias Polish = (Polisher, String, TimeInterval, @escaping () -> Bool) throws -> String

    private let queue = DispatchQueue(label: "com.ishot.voice-input.term-learning", qos: .utility)
    private let lock = NSLock()
    private var outstanding = 0
    private var stopped = false
    private let store: LearnedTermsStore
    private let currentSettings: (() -> Settings)?
    private let polish: Polish
    private let log: (String) -> Void

    init(store: LearnedTermsStore = .shared, currentSettings: (() -> Settings)? = nil,
         polish: @escaping Polish = TermLearning.polishForLearning,
         log: @escaping (String) -> Void = Log.write) {
        self.store = store
        self.currentSettings = currentSettings
        self.polish = polish
        self.log = log
    }

    static func polishForLearning(_ polisher: Polisher, _ text: String, _ timeout: TimeInterval,
                                  _ cancelled: @escaping () -> Bool) throws -> String {
        try Log.$suppressed.withValue(true) {
            let started = ProcessInfo.processInfo.systemUptime
            let authorization = try Polisher.authorizeLearning(polisher.route.provider, cancelled: cancelled)
            let remaining = timeout - (ProcessInfo.processInfo.systemUptime - started)
            guard remaining > 0 else { throw Polisher.PolishError.timedOut }
            return try polisher.polish(text, context: nil, client: nil, aliases: [:], instructions: "",
                                       timeout: remaining, neighboringSpeech: "", cancelled: cancelled,
                                       learningAuthorization: authorization)
        }
    }

    func enqueue(_ paste: DictationPipeline.PasteResult, settings: Settings) {
        guard settings.learnTerms else { return }
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        guard outstanding < 3 else {
            lock.unlock()
            log("自動の語: 上限のため破棄1件")
            return
        }
        outstanding += 1
        queue.async { self.learn(paste, settings: settings) }
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func shutdown() {
        lock.lock()
        stopped = true
        lock.unlock()
        // CLI/HTTP の取消を待ってからアプリを終了し、子プロセスを残さない。
        waitUntilIdle()
    }

    func waitUntilIdle() { queue.sync {} }

    private func learn(_ paste: DictationPipeline.PasteResult, settings: Settings) {
        defer {
            lock.lock()
            outstanding -= 1
            lock.unlock()
        }
        guard !isStopped else { return }
        let current = currentSettings?() ?? settings
        guard current.learnTerms, current.aiProvider == settings.aiProvider else { return }
        let timeout: TimeInterval = 120
        let deadline = Polisher.waitDeadline(timeout: timeout)
        // Term checks have their own model, independent of meeting minutes.
        let polisher = Polisher(model: "claude-haiku-5-5", effort: "low", route: AIRoute(settings: settings))
        let text = paste.formatted.text
        do {
            let corrected = try polish(polisher, text, timeout) { self.isStopped || DispatchTime.now() >= deadline }
            guard !isStopped else { return }
            guard DispatchTime.now() < deadline else { throw Polisher.PolishError.timedOut }
            store.record(before: text, after: corrected, raw: paste.recognized,
                         screen: paste.screen, client: paste.client, manual: paste.manualTerms)
        } catch {
            guard !isStopped, let kind = Self.failureKind(error, deadline: deadline) else { return }
            log("自動の語: \(kind)1件")
        }
    }

    private static func failureKind(_ error: Error, deadline: DispatchTime) -> String? {
        if DispatchTime.now() >= deadline { return "時間切れ" }
        switch error as? Polisher.PolishError {
        case .cliMissing, .maxLoginRequired, .openAIKeyMissing, .codexMissing, .codexLoginRequired, .codexAPIKeyLogin:
            return nil
        case .timedOut: return "時間切れ"
        case .cancelled: return "中止"
        case .badResponse: return "応答不正"
        case .usageLimit: return "利用上限"
        default:
            if error is URLError { return "通信失敗" }
            if error is OpenAIAPI.Failure || error is AnthropicAPI.Failure { return "API失敗" }
            return "AI処理失敗"
        }
    }
}
