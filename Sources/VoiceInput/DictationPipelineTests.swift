import AVFoundation
import Foundation

enum DictationPipelineTests {
    static func run() -> Bool {
        let previousLogSetting = Log.testSkipsFile
        Log.testSkipsFile = true
        defer { Log.testSkipsFile = previousLogSetting }

        var failures = 0
        func check(_ name: String, _ passed: Bool) {
            if passed {
                print("✅ 共有認識: \(name)")
            } else {
                failures += 1
                print("❌ 共有認識: \(name)")
            }
        }

        let formatter = Formatter(terms: TermDictionary(), forbiddenWords: [])
        let ordinaryMetrics = DictationPipeline.AudioMetrics(duration: 1, peak: 0.2, rms: 0.05)
        let audio = URL(fileURLWithPath: "/tmp/voice-input-pipeline-test.wav")
        let noAliases = DictationPipeline(
            formatter: formatter,
            aliases: [:],
            manualTerms: TermDictionary(),
            recognize: { _ in Transcriber.Recognition(text: "テスト", method: .cli) }
        )

        var recognitionCalls = 0
        let shortOutcome = noAliases.run(
            audio: audio,
            metrics: DictationPipeline.AudioMetrics(duration: 0.2, peak: 0.2, rms: 0.05),
            recognize: { _ in
                recognitionCalls += 1
                return Transcriber.Recognition(text: "呼ばれてはいけない", method: .cli)
            }
        )
        let shortRejected: Bool
        if case .noPaste(let reason, let noRetry, _, _) = shortOutcome {
            shortRejected = reason.contains("短すぎ") && noRetry
        } else {
            shortRejected = false
        }

        let silentOutcome = noAliases.run(
            audio: audio,
            metrics: DictationPipeline.AudioMetrics(duration: 1, peak: 0.01, rms: 0.001),
            recognize: { _ in
                recognitionCalls += 1
                return Transcriber.Recognition(text: "呼ばれてはいけない", method: .cli)
            }
        )
        let silentRejected: Bool
        if case .noPaste(let reason, let noRetry, _, _) = silentOutcome {
            silentRejected = reason.contains("音が入っていません") && noRetry
        } else {
            silentRejected = false
        }
        check("無音・短すぎでは認識しない", shortRejected && silentRejected && recognitionCalls == 0)

        recognitionCalls = 0
        let once = noAliases.run(
            audio: audio,
            metrics: ordinaryMetrics,
            recognize: { _ in
                recognitionCalls += 1
                return Transcriber.Recognition(text: "明日の予定を確認してください。", method: .resident)
            }
        )
        let recognizedOnce: Bool
        if case .paste(let paste) = once {
            recognizedOnce = paste.recognized == "明日の予定を確認してください。" && paste.method == .resident
        } else {
            recognizedOnce = false
        }
        check("全音声の認識は1回", recognitionCalls == 1 && recognizedOnce)

        let runaway = "固有名詞・" + String(repeating: "小野、", count: 70) + "だと思った"
        check("固有名詞の異常な連続反復を検知", Transcriber.hasRunawayRepetition(runaway))
        check("通常の名前の繰返しは維持", !Transcriber.hasRunawayRepetition("小野さんと小野さんに確認します。"))

        for (name, input, expectedReason) in [
            ("決まり文句だけは貼らない", "ご視聴ありがとうございました。", "音声を拾えませんでした。もう少し近くで話してください。"),
            ("空の認識文は貼らない", "", "文字が取れませんでした。")
        ] {
            let outcome = noAliases.run(
                audio: audio,
                metrics: ordinaryMetrics,
                recognize: { _ in Transcriber.Recognition(text: input, method: .cli) }
            )
            if case .noPaste(let reason, let noRetry, _, _) = outcome {
                check(name, reason == expectedReason && noRetry)
            } else {
                check(name, false)
            }
        }

        var settings = Settings()
        settings.selectedClientFolder = "/customers/selected"
        settings.clientNameAliases = [
            "/customers/selected": ["たかはしゆうすけ": "髙橋祐介"],
            "/customers/other": ["さいとう": "齋藤"]
        ]
        settings.styleWordsPath = "/dev/null"
        let withName = DictationPipeline.production(settings: settings, client: nil)
        let nameOutcome = withName.run(
            audio: audio,
            metrics: ordinaryMetrics,
            recognize: { _ in Transcriber.Recognition(text: "高橋祐介に確認して", method: .mlx) }
        )
        if case .paste(let paste) = nameOutcome {
            check("顧客資料なしで選択中の人名を直す",
                  paste.formatted.text == "髙橋祐介に確認して" && paste.method == .mlx)
        } else {
            check("顧客資料なしで選択中の人名を直す", false)
        }

        for polishEnabled in [true, false] {
            var modeSettings = Settings()
            modeSettings.polishWithClaude = polishEnabled
            modeSettings.selectedClientFolder = "/voice-input-test/no-client-cache"
            modeSettings.styleWordsPath = "/dev/null"
            let screen = ScreenContext(appName: "Test", windowTitle: "入力欄", focusedText: "参照語")
            var modeRecognitionCalls = 0
            let modePipeline = DictationPipeline.production(settings: modeSettings, screen: screen, client: nil)
            let modeOutcome = modePipeline.run(
                audio: audio,
                metrics: ordinaryMetrics,
                recognize: { _ in
                    modeRecognitionCalls += 1
                    return Transcriber.Recognition(text: "貼り付けまで進む文です。", method: .cli)
                }
            )
            if case .paste(let paste) = modeOutcome {
                check("polishWithClaude=\(polishEnabled) でも1回認識して貼付結果へ進む",
                      modeRecognitionCalls == 1
                          && !paste.formatted.text.isEmpty
                          && paste.recognized == "貼り付けまで進む文です。"
                          && paste.recognitionSeconds >= 0
                          && paste.client.map(\.referenceText) == nil)
            } else {
                check("polishWithClaude=\(polishEnabled) でも1回認識して貼付結果へ進む", false)
            }
        }

        var manualTerms = TermDictionary()
        manualTerms.entries = [TermEntry(correct: "Notion", wrong: ["ノー ション"])]
        let savedScreen = ScreenContext(appName: "Test", windowTitle: "入力欄", focusedText: "参照語")
        let savedClient = ClientContext(referenceText: "顧客辞書のテスト", fileCount: 1, truncated: false, unavailable: false)
        let contextPipeline = DictationPipeline(
            formatter: formatter,
            aliases: [:],
            manualTerms: manualTerms,
            client: savedClient,
            screen: savedScreen,
            recognize: { _ in Transcriber.Recognition(text: "認識文", method: .cli) }
        )
        let contextOutcome = contextPipeline.run(audio: audio, metrics: ordinaryMetrics)
        if case .paste(let paste) = contextOutcome {
            check("共有結果に認識文・顧客・画面・手書き辞書を保持",
                  paste.recognized == "認識文"
                      && paste.client?.referenceText == savedClient.referenceText
                      && paste.screen?.focusedText == savedScreen.focusedText
                      && paste.manualTerms.entries.first?.correct == "Notion")
        } else {
            check("共有結果に認識文・顧客・画面・手書き辞書を保持", false)
        }

        let stoppedAt = Date(timeIntervalSince1970: 100)
        let sentAt = Date(timeIntervalSince1970: 101.2)
        let timingMessage = DictationTimingLog.message(
            stoppedAt: stoppedAt,
            pasteSentAt: sentAt,
            recordingDuration: 3.4,
            recognitionDuration: 0.56
        )
        check("⌘V送信時刻で貼り付けログを作る",
              timingMessage == "停止→貼り付け 1.20秒（録音3.4秒・認識0.56秒）")

        var successfulEventCalls = 0
        let automaticPaste = Inserter.attemptPaste(
            shouldPaste: { true },
            send: {
                successfulEventCalls += 1
                return sentAt
            }
        )
        if case .sent(let actualSentAt) = automaticPaste {
            check("貼り付け時刻は送信イベントから返す", successfulEventCalls == 1 && actualSentAt == sentAt)
        } else {
            check("貼り付け時刻は送信イベントから返す", false)
        }

        var eventSendCalls = 0
        let clipboardOnly = Inserter.attemptPaste(
            shouldPaste: { false },
            send: {
                eventSendCalls += 1
                return sentAt
            }
        )
        let clipboardLog = DictationTimingLog.message(
            stoppedAt: stoppedAt,
            pasteSentAt: nil,
            recordingDuration: 3.4,
            recognitionDuration: 0.56
        )
        if case .skipped = clipboardOnly {
            check("クリップボード保存だけなら貼り付けログなし", eventSendCalls == 0 && clipboardLog == nil)
        } else {
            check("クリップボード保存だけなら貼り付けログなし", false)
        }

        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-input-metrics-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            try writeSampleWav(to: url, duration: 1, value: 0.1)
            let metrics = try DictationPipeline.metrics(wav: url)
            check("AVAudioFileで長さ・peak・rmsを測る",
                  abs(metrics.duration - 1) < 0.01 && abs(metrics.peak - 0.1) < 0.01 && abs(metrics.rms - 0.1) < 0.01)
        } catch {
            check("AVAudioFileで長さ・peak・rmsを測る", false)
        }

        return failures == 0
    }

    private static func writeSampleWav(to url: URL, duration: TimeInterval, value: Float) throws {
        let sampleRate = 16_000.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let frameCount = AVAudioFrameCount(duration * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        guard let channel = buffer.floatChannelData?[0] else { throw DictationPipelineTestError.audioBufferUnavailable }
        for frame in 0..<Int(frameCount) { channel[frame] = value }
        try file.write(from: buffer)
    }

    private enum DictationPipelineTestError: Error {
        case audioBufferUnavailable
    }
}
