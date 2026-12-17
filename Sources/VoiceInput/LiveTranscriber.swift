import AVFoundation
import Speech
import Foundation

protocol LivePreviewTranscribing: AnyObject {
    func append(_ samples: [Float])
    func finish(_ completion: ((Bool) -> Void)?)
    func cancel()
}

protocol LiveTranscriptionCore: AnyObject, Sendable {
    func consume(_ samples: [Float])
    func finish(_ completion: @escaping (Bool) -> Void)
    func cancel()
}

/// 途中表示と録音内の照合候補。認識文はログ・保存・貼り付けに渡さない。
// 状態はロックで保護し、コアへの操作は直列キューで行う。
final class LiveTranscriber: LivePreviewTranscribing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ishot.voice-input.live-transcriber", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [[Float]] = []
    private var pendingFrames = 0
    private let maxPendingFrames = 16_000 * 20
    private var cancelled = false
    private var finishRequested = false
    private var finishCompletion: ((Bool) -> Void)?
    private var preparationFinished = false
    private let onText: (String) -> Void
    private var core: LiveTranscriptionCore?

    convenience init(onText: @escaping (String) -> Void) {
        self.init(prepare: Self.makeCore, onText: onText)
    }

    init(prepare: @escaping (@escaping (String) -> Void) async -> LiveTranscriptionCore?,
         onText: @escaping (String) -> Void) {
        self.onText = onText
        Task { [weak self] in
            let instance = await prepare { [weak self] in self?.deliver($0) }
            guard let self else { instance?.cancel(); return }
            self.queue.async { self.install(instance) }
        }
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !finishRequested else { return }
        if let core {
            queue.async { core.consume(samples) }
        } else if !preparationFinished {
            pending.append(samples)
            pendingFrames += samples.count
            while pendingFrames > maxPendingFrames {
                pendingFrames -= pending.removeFirst().count
            }
        }
    }

    func finish(_ completion: ((Bool) -> Void)? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !finishRequested else { return }
        finishRequested = true
        if let core {
            queue.async { core.finish { completion?($0) } }
        } else if preparationFinished {
            queue.async { completion?(false) }
        } else {
            finishCompletion = completion
        }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        pending.removeAll()
        pendingFrames = 0
        finishCompletion = nil
        let instance = core
        core = nil
        if let instance {
            queue.async { instance.cancel() }
        }
    }

    private func install(_ instance: LiveTranscriptionCore?) {
        lock.lock()
        let chunks = pending
        pending.removeAll()
        pendingFrames = 0
        let shouldFinish = finishRequested
        let completion = finishCompletion
        finishCompletion = nil
        let wasCancelled = cancelled
        if !wasCancelled { core = instance }
        preparationFinished = true
        lock.unlock()

        if wasCancelled { instance?.cancel(); return }
        // install と後から届く append / finish は同じキューで順に実行する。
        if let instance {
            for chunk in chunks { instance.consume(chunk) }
            if shouldFinish { instance.finish { completion?($0) } }
        } else if shouldFinish { completion?(false) }
    }

    private static func makeCore(onText: @escaping (String) -> Void) async -> LiveTranscriptionCore? {
        guard #available(macOS 26, *) else { return nil }
        do {
            let locale = Locale(identifier: "ja-JP")
            let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
            var assetStatus = await AssetInventory.status(forModules: [transcriber])
            if assetStatus != .installed {
                do { _ = try await AssetInventory.reserve(locale: locale) }
                catch { Log.write("途中表示の資産予約失敗: \(String(describing: type(of: error)))") }
                assetStatus = await AssetInventory.status(forModules: [transcriber])
            }
            guard assetStatus == .installed else { Log.write("途中表示の音声資産が未導入"); return nil }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { Log.write("途中表示の音声形式が未対応"); return nil }
            let instance = Core(transcriber: transcriber, format: format, onText: onText)
            try await instance.start()
            return instance
        } catch {
            Log.write("途中表示の準備失敗: \(String(describing: type(of: error)))")
            return nil
        }
    }

    private func deliver(_ text: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let active = !self.cancelled
            self.lock.unlock()
            if active { self.onText(text) }
        }
    }
}

@available(macOS 26, *)
// start の完了後に公開され、以降の操作は LiveTranscriber のキューから呼ばれる。
private final class Core: LiveTranscriptionCore, @unchecked Sendable {
    let transcriber: SpeechTranscriber
    let format: AVAudioFormat
    let analyzer: SpeechAnalyzer
    let stream: AsyncStream<AnalyzerInput>
    let continuation: AsyncStream<AnalyzerInput>.Continuation
    let onText: (String) -> Void
    var task: Task<Void, Error>?
    init(transcriber: SpeechTranscriber, format: AVAudioFormat, onText: @escaping (String) -> Void) {
        self.transcriber = transcriber; self.format = format; self.onText = onText
        (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        analyzer = SpeechAnalyzer(modules: [transcriber])
    }
    func start() async throws {
        task = Task<Void, Error> { [transcriber, onText] in
            var finalized = ""
            do {
                for try await result in transcriber.results {
                    if result.isFinal { finalized += String(result.text.characters) }
                    onText(finalized + (result.isFinal ? "" : String(result.text.characters)))
                }
            } catch {
                Log.write("途中表示の認識失敗: \(String(describing: type(of: error)))")
                throw error
            }
        }
        do { try await analyzer.start(inputSequence: stream) }
        catch { cancel(); throw error }
    }
    func consume(_ samples: [Float]) {
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = input.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: $0.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        guard let converter = AVAudioConverter(from: source, to: format) else { return }
        let capacity = AVAudioFrameCount(Double(samples.count) * format.sampleRate / 16_000) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var supplied = false; var error: NSError?
        _ = converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return input
        }
        if error == nil { continuation.yield(AnalyzerInput(buffer: output)) }
    }
    func finish(_ completion: @escaping (Bool) -> Void) {
        continuation.finish()
        Task { [analyzer, task] in
            do {
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                try await task?.value
                completion(true)
            } catch {
                Log.write("途中表示の確定失敗: \(String(describing: type(of: error)))")
                completion(false)
            }
        }
    }

    func cancel() {
        continuation.finish()
        task?.cancel()
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }
}

extension LiveTranscriber {
    static func runCancellationTest() -> Bool {
        // Hold the worker so cancellation runs only after the caller releases its reference.
        final class Probe: LiveTranscriptionCore, @unchecked Sendable {
            let consuming: DispatchSemaphore
            let release: DispatchSemaphore
            let stopped: DispatchSemaphore
            let released: DispatchSemaphore
            private var retainedUntilCancelled: Probe?

            init(consuming: DispatchSemaphore, release: DispatchSemaphore,
                 stopped: DispatchSemaphore, released: DispatchSemaphore) {
                self.consuming = consuming
                self.release = release
                self.stopped = stopped
                self.released = released
            }

            func consume(_ samples: [Float]) {
                retainedUntilCancelled = self
                consuming.signal()
                _ = release.wait(timeout: .now() + 5)
            }

            func finish(_ completion: @escaping (Bool) -> Void) { completion(true) }
            func cancel() {
                retainedUntilCancelled = nil
                stopped.signal()
            }
            deinit { released.signal() }
        }

        let consuming = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let released = DispatchSemaphore(value: 0)
        var transcriber: LiveTranscriber? = LiveTranscriber(prepare: { _ in
            Probe(consuming: consuming, release: release, stopped: stopped, released: released)
        }, onText: { _ in })
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        func isInstalled(_ session: LiveTranscriber?) -> Bool {
            guard let session else { return false }
            return session.lock.withLock { session.core != nil }
        }
        while !isInstalled(transcriber), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        transcriber?.append([1])
        let ready = consuming.wait(timeout: .now() + 5) == .success
        weak let releasedSession = transcriber
        transcriber?.cancel()
        transcriber = nil
        let sessionReleased = releasedSession == nil
        release.signal()
        let passed = ready && sessionReleased && stopped.wait(timeout: .now() + 5) == .success
            && released.wait(timeout: .now() + 5) == .success
        print((passed ? "✅ " : "❌ ") + "準備完了後に cancel して参照を手放しても認識コアを停止・解放")
        return passed
    }
}

extension LiveTranscriber {
    /// An independent, in-memory pass over the last incomplete Whisper window.
    /// No downloading, playback or waiting for the result on the paste path.
    static func suggestTail(_ pcm: Data, session: String, index: Int, suffix: Bool = false) {
        guard #available(macOS 26, *) else { return }
        Task.detached(priority: .userInitiated) {
            let locale = Locale(identifier: "ja-JP")
            let module = SpeechTranscriber(locale: locale, preset: .transcription)
            guard await AssetInventory.status(forModules: [module]) == .installed,
                  let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return }
            let box = TailText()
            let core = Core(transcriber: module, format: format, onText: { box.text = $0 })
            do { try await core.start() } catch { return }
            core.consume(pcm.withUnsafeBytes { bytes in
                bytes.bindMemory(to: Int16.self).map { Float($0) / 32768 }
            })
            let success = await withCheckedContinuation { done in core.finish { done.resume(returning: $0) } }
            guard success, !box.text.isEmpty else { return }
            ResidentTranscriber.offerHint(box.text, session: session, tailIndex: index, suffix: suffix)
        }
    }

    // The Core result task is the only writer. finish joins it before reading.
    private final class TailText { var text = "" }
}
