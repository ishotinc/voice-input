import AVFoundation
import Foundation

/// One recording passes through audio checks, one recognition, cleanup, formatting,
/// registered name readings, and a final runaway-repetition check.
struct DictationPipeline {
    struct AudioMetrics {
        let duration: TimeInterval
        let peak: Float
        let rms: Float

        var tooShort: Bool { duration < Recorder.minimumRecordingDuration }
        var looksSilent: Bool {
            peak < Recorder.silentPeakThreshold || rms < Recorder.silentRMSThreshold
        }

        init(duration: TimeInterval, peak: Float, rms: Float) {
            self.duration = duration
            self.peak = peak
            self.rms = rms
        }

        init(recording: Recorder.Recording) {
            self.init(duration: recording.duration, peak: recording.peak, rms: recording.rms)
        }
    }

    struct PasteResult {
        let formatted: FormatResult
        let recognized: String
        let method: Transcriber.Method
        let recognitionSeconds: TimeInterval
        let client: ClientContext?
        let screen: ScreenContext?
        let manualTerms: TermDictionary
    }

    enum Outcome {
        case paste(PasteResult)
        case noPaste(reason: String, notWorthRetrying: Bool, recognized: String?, method: Transcriber.Method?)
    }

    let formatter: Formatter
    let aliases: [String: String]
    let manualTerms: TermDictionary
    let client: ClientContext?
    let screen: ScreenContext?
    let recognize: (URL) throws -> Transcriber.Recognition

    init(
        formatter: Formatter,
        aliases: [String: String],
        manualTerms: TermDictionary,
        client: ClientContext? = nil,
        screen: ScreenContext? = nil,
        recognize: @escaping (URL) throws -> Transcriber.Recognition
    ) {
        self.formatter = formatter
        self.aliases = aliases
        self.manualTerms = manualTerms
        self.client = client
        self.screen = screen
        self.recognize = recognize
    }

    /// Build all production recognition and formatting dependencies in one place.
    static func production(
        settings: Settings,
        screen: ScreenContext? = nil,
        client: ClientContext? = nil,
        early: EarlyRecognition? = nil,
        prepared: ((EarlyKey) -> Void)? = nil
    ) -> DictationPipeline {
        let dictionary = TermDictionary.loadForDictation()
        let aliases = settings.clientNameAliases[settings.selectedClientFolder] ?? [:]
        let prompt = HintPrompt.make(
            terms: dictionary.manual,
            learned: dictionary.learned,
            screen: screen,
            client: client,
            aliases: aliases
        )
        let transcriber = Transcriber(
            whisperPath: settings.resolvedWhisper ?? "",
            modelPath: settings.resolvedModel,
            language: settings.language,
            initialPrompt: prompt,
            fastMode: false,
            useMLX: settings.mlxForDictation, early: early
        )
        prepared?(transcriber.earlyKey)
        let formatter = Formatter(
            terms: dictionary.merged,
            forbiddenWords: StyleWords.load(from: settings.styleWordsPath),
            dropSelfCorrections: settings.dropSelfCorrections,
            spaceAroundLatin: settings.spaceAroundLatin,
            trimTrailingPeriod: settings.trimTrailingPeriod
        )
        return DictationPipeline(
            formatter: formatter,
            aliases: aliases,
            manualTerms: dictionary.manual,
            client: client,
            screen: screen,
            recognize: { try transcriber.transcribeDetailed($0) }
        )
    }

    static func metrics(wav url: URL) throws -> AudioMetrics {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioMetricsError.invalidFormat
        }

        let channelCount = Int(format.channelCount)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var peak: Float = 0
        var sumSquares = 0.0
        var sampleCount = 0

        while file.framePosition < file.length {
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            for channel in 0..<channelCount {
                for frame in 0..<Int(buffer.frameLength) {
                    let sample = channels[channel][frame]
                    peak = max(peak, abs(sample))
                    sumSquares += Double(sample) * Double(sample)
                    sampleCount += 1
                }
            }
        }

        let duration = Double(file.length) / format.sampleRate
        let rms = sampleCount > 0 ? Float(sqrt(sumSquares / Double(sampleCount))) : 0
        return AudioMetrics(duration: duration, peak: peak, rms: rms)
    }

    static func audioRejection(metrics: AudioMetrics) -> Outcome? {
        if metrics.tooShort {
            return .noPaste(
                reason: "短すぎて拾えませんでした（\(String(format: "%.1f", metrics.duration))秒）",
                notWorthRetrying: true,
                recognized: nil,
                method: nil
            )
        }
        if metrics.looksSilent {
            let reason = String(
                format: "音が入っていません（peak %.3f / rms %.4f）。入力デバイスと距離を確認してください。",
                metrics.peak,
                metrics.rms
            )
            return .noPaste(reason: reason, notWorthRetrying: true, recognized: nil, method: nil)
        }
        return nil
    }

    func run(audio: URL, metrics suppliedMetrics: AudioMetrics? = nil) -> Outcome {
        run(audio: audio, metrics: suppliedMetrics, recognize: recognize)
    }

    func run(
        audio: URL,
        metrics suppliedMetrics: AudioMetrics? = nil,
        recognize recognition: (URL) throws -> Transcriber.Recognition
    ) -> Outcome {
        let metrics: AudioMetrics
        do {
            metrics = try suppliedMetrics ?? Self.metrics(wav: audio)
        } catch {
            return .noPaste(reason: "録音を読み取れませんでした。", notWorthRetrying: false, recognized: nil, method: nil)
        }

        if let rejection = Self.audioRejection(metrics: metrics) { return rejection }

        let result: Transcriber.Recognition
        let recognitionStartedAt = Date()
        do {
            result = try recognition(audio)
        } catch {
            return .noPaste(
                reason: error.localizedDescription,
                notWorthRetrying: false,
                recognized: nil,
                method: nil
            )
        }
        let recognitionSeconds = Date().timeIntervalSince(recognitionStartedAt)

        let untrimmedRecognition = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if untrimmedRecognition.isEmpty {
            return .noPaste(
                reason: "文字が取れませんでした。",
                notWorthRetrying: true,
                recognized: untrimmedRecognition,
                method: result.method
            )
        }
        let cleaned = Hallucination.clean(result.text)
        if cleaned.isEmpty || Hallucination.isOnly(cleaned) {
            return .noPaste(
                reason: "音声を拾えませんでした。もう少し近くで話してください。",
                notWorthRetrying: true,
                recognized: cleaned,
                method: result.method
            )
        }

        let formatted = formatter.format(cleaned)
        let named = NameReadings.apply(formatted.text, aliases: aliases)
        guard !Transcriber.hasRunawayRepetition(named) else {
            return .noPaste(
                reason: "異常な反復を検出したため貼り付けを止めました。録音はMacの復旧用フォルダに保持します。",
                notWorthRetrying: false,
                recognized: cleaned,
                method: result.method
            )
        }

        return .paste(PasteResult(
            formatted: FormatResult(text: named, styleWarnings: formatted.styleWarnings),
            recognized: cleaned,
            method: result.method,
            recognitionSeconds: recognitionSeconds,
            client: client,
            screen: screen,
            manualTerms: manualTerms
        ))
    }

    private enum AudioMetricsError: Error {
        case invalidFormat
    }
}

enum DictationTimingLog {
    static func message(
        stoppedAt: Date,
        pasteSentAt: Date?,
        recordingDuration: TimeInterval,
        recognitionDuration: TimeInterval
    ) -> String? {
        guard let pasteSentAt else { return nil }
        return String(
            format: "停止→貼り付け %.2f秒（録音%.1f秒・認識%.2f秒）",
            locale: Locale(identifier: "en_US_POSIX"),
            arguments: [
                pasteSentAt.timeIntervalSince(stoppedAt) as CVarArg,
                recordingDuration as CVarArg,
                recognitionDuration as CVarArg
            ]
        )
    }
}


/// Freeze the hint and dictionary for this recording. A learning update
/// from a previous paste must not invalidate a window already decoded.
final class RecordingPipeline {
    private let prepared = DispatchGroup()
    private var result: DictationPipeline?

    init(settings: Settings, screen: ScreenPreparation?, client: ClientContext?, early: EarlyRecognition) {
        prepared.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var key: EarlyKey?
            self.result = DictationPipeline.production(settings: settings, screen: screen?.wait(),
                client: client, early: early, prepared: { key = $0 })
            self.prepared.leave()
            if let key { early.configure(key) }
        }
    }

    var ready: DictationPipeline? { prepared.wait(timeout: .now()) == .success ? result : nil }
}
