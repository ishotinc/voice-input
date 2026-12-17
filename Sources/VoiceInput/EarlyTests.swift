import Foundation

enum EarlyTests {
    static func run() -> Bool {
        let key = EarlyKey(language: "ja", prompt: "test", model: "/model")
        let voice = [Float](repeating: 0.1, count: 3200)
        let input = voice + [Float](repeating: 0, count: 6400)
        let pcm = EarlyRecognition.pcm(input)
        var ok = true
        func check(_ condition: Bool, _ label: String) {
            if !condition { print("FAIL: " + label); ok = false }
        }
        check(EarlyRecognition.tailRange(16 * 32000) == nil, "短縮できる最初の窓は追加処理なし")
        check(EarlyRecognition.tailRange(614400) == (0..<614400), "19.2秒の発話も並行照合")
        check(EarlyRecognition.tailRange(45 * 32000) == (960000..<1440000), "45秒の末尾だけ")
        check(EarlyRecognition.tailRange(70 * 32000) == (1920000..<2240000), "70秒の末尾だけ")
        check([0, 960000, 960001, 1920000, 65000000].allSatisfy {
            EarlyRecognition.tailRange($0) == nil
        }, "端数なし・不正な末尾は使わない")
        func trial(_ data: Data, _ expected: String?, other: EarlyKey? = nil,
                   fail: Bool = false, abort: Bool = false, delay: Double = 0, meeting: Bool = false) {
            let started = DispatchSemaphore(value: 0)
            let cancelled = DispatchSemaphore(value: 0)
            let early = EarlyRecognition(key: key, meeting: meeting, send: { _,_,_,_,_,draft in
                guard draft.count == 600 else { return nil }
                started.signal()
                Thread.sleep(forTimeInterval: delay)
                return fail ? nil : "先行"
            }, cancel: { _ in cancelled.signal() })
            early.updateDraft(String(repeating: "仮", count: 700))
            early.append(input)
            let fired = started.wait(timeout: .now() + 0.1) == .success
            check(fired != meeting, "会議中は起動しない")
            if abort { early.cancel() }
            let start = Date()
            let result = early.finish(data, key: other ?? key)
            let pipeline = DictationPipeline(formatter: Formatter(terms: TermDictionary(), forbiddenWords: []),
                aliases: [:], manualTerms: TermDictionary(),
                recognize: { _ in Transcriber.Recognition(text: result ?? "全体", method: .mlx) })
            let outcome = pipeline.run(audio: URL(fileURLWithPath: "/unused"),
                metrics: .init(duration: 1, peak: 0.2, rms: 0.05))
            if case .paste(let paste) = outcome {
                check(paste.recognized == (expected ?? "全体"), "照合と通常認識への復帰")
            } else { check(false, "貼り付けに進む") }
            if delay > 0 && expected == nil {
                check(Date().timeIntervalSince(start) < 0.1 && cancelled.wait(timeout: .now()+0.1) == .success, "破棄を待たない")
            }
        }
        trial(pcm, "先行", delay: 0.03)
        trial(pcm + EarlyRecognition.pcm(voice), nil, delay: 0.5)
        trial(Data([1]) + pcm.dropFirst(), nil)
        trial(pcm, nil, other: EarlyKey(language: "ja", prompt: "", model: key.model))
        trial(pcm, nil, other: EarlyKey(language: "en", prompt: key.prompt, model: key.model))
        trial(pcm, nil, other: EarlyKey(language: "ja", prompt: key.prompt, model: "other"))
        trial(pcm, nil, fail: true)
        trial(pcm, nil, abort: true, delay: 0.5)
        trial(pcm, nil, meeting: true)
        // A pause may arrive while the 30-second decoder is still running.
        let window = EarlyRecognition(key: key, send: { _,_,_,_,full,_ in
            if full { Thread.sleep(forTimeInterval: 0.25) }
            return full ? "途中" : "全文"
        }, cancel: { _ in })
        let long = [Float](repeating: 0.1, count: 480320)
        window.append(long)
        window.append(input)
        check(window.finish(EarlyRecognition.pcm(long + input), key: key) == "全文", "30秒窓の処理中に来た切れ目")
        let moreSilence = EarlyRecognition.pcm(long + input + [Float](repeating: 0, count: 3200))
        let recheckedEnd = EarlyRecognition(key: key, send: { bytes,_,_,id,_,_ in
            id.isEmpty && bytes == moreSilence ? "再照合済み" : "仮の候補"
        }, cancel: { _ in })
        recheckedEnd.append(long)
        recheckedEnd.append(input)
        check(recheckedEnd.finish(moreSilence, key: key) == "再照合済み", "無音が増えた長文を再照合")
        // A stop at 40 s must not cancel a still-useful first window.
        let underway = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let aborted = DispatchSemaphore(value: 0)
        let rechecked = DispatchSemaphore(value: 0)
        let running = EarlyRecognition(key: key, send: { _,_,_,_,_,_ in
            underway.signal()
            _ = release.wait(timeout: .now() + 2)
            return "先頭"
        }, recheck: { _,_,_,_ in rechecked.signal() }, cancel: { _ in aborted.signal() })
        running.append(long)
        check(underway.wait(timeout: .now()+1) == .success, "30秒分を先に開始")
        let tail = [Float](repeating: 0.05, count: 160000)
        running.append(tail)
        check(rechecked.wait(timeout: .now()+1) == .success, "録音中に未完了の窓を再照合")
        let partial = running.finish(EarlyRecognition.pcm(long + tail), key: key)
        check(partial == nil && aborted.wait(timeout: .now()) == .timedOut, "停止時に有効な30秒窓を取り消さない")
        release.signal()
        check(EarlyRecognition.suggestionRange(57 * 32000, hasDraft: true) == (1600000..<1824000), "長文の最後の7秒を照合")
        check(EarlyRecognition.suggestionRange(19 * 32000, hasDraft: false) == (0..<608000), "候補のない冒頭を保持")
        check(EarlyRecognition.suggestionRange(65 * 32000, hasDraft: true) == (1920000..<2080000), "次の区間を越えない")
        var stream = StableDraft()
        stream.update("明日の打ち合わせは午後")
        stream.update("明日の打ち合わせは午後三")
        check(stream.stable.isEmpty, "2回の一致は未確定")
        stream.update("明日の打ち合わせは午後3時")
        check(stream.stable == "明日の打ち合わせは午後", "変化した語尾を除外")
        stream.review("明日の打合せは午後", snapshot: stream.stable)
        check(stream.proposal == "明日の打合せは午後3時", "確認した候補と後続の語を接続")
        stream.update("来週に変更します")
        check(stream.proposal == "来週に変更します", "言い直しで古い候補を破棄")
        let began = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let hold = DispatchSemaphore(value: 0)
        let provisional = EarlyRecognition(key: key, send: { _,_,_,_,_,_ in
            began.signal()
            _ = hold.wait(timeout: .now() + 2)
            return "仮の文章"
        }, cancel: { _ in cancelled.signal() })
        for suffix in ["い","いで","いです"] {
            provisional.updateDraft("明日の打ち合わせについてお願" + suffix)
        }
        let continuous = [Float](repeating: 0.1, count: 112000)
        provisional.append(continuous)
        check(began.wait(timeout: .now()+1) == .success, "安定した途中表示から確認を開始")
        check(provisional.finish(EarlyRecognition.pcm(continuous), key: key) == nil &&
              cancelled.wait(timeout: .now()) == .success, "未完了の確認を待たず確定文に使わない")
        hold.signal()
        let fresh = EarlyRecognition(key: key)
        check(fresh.finish(pcm, key: key) == nil, "別録音の結果は使わない")
        if ok { print("PASS: 先行認識の照合・取消・会議除外") }
        return ok
    }
}

extension EarlyTests {
    static func benchmark(_ url: URL) throws -> Bool {
        Log.testSkipsFile = true
        defer { ResidentTranscriber.shutdown() }
        let settings = Settings.load(readOnly: true)
        var config: EarlyKey?
        _ = DictationPipeline.production(settings: settings, prepared: { config = $0 })
        guard let key = config else { return false }
        let data = try EarlyRecognition.read(url)
        var samples = data.withUnsafeBytes { raw in
            raw.bindMemory(to: Int16.self).map { Float($0) / 32768 }
        }
        while let last = samples.last, abs(last) < 0.002 { samples.removeLast() }
        guard !samples.isEmpty else { print("発話なし"); return false }
        _ = try ResidentTranscriber.prepare(modelPath: settings.resolvedModel, useMLX: true)
        var ok = true
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        for pause in [0.0, 0.5, 1.5] {
            let input = samples + [Float](repeating: 0, count: Int(pause * 16000))
            let pcm = EarlyRecognition.pcm(input)
            let early = EarlyRecognition(key: key)
            let start = now()
            for i in stride(from: 0, to: input.count, by: 320) {
                let end = min(i+320, input.count)
                Thread.sleep(forTimeInterval: max(0, start + Double(end)/16000 - now()))
                early.append(Array(input[i..<end]))
            }
            let stop = now()
            let hit = early.finish(pcm, key: key)
            func recognize(_ session: String) throws -> String {
                guard let text = ResidentTranscriber.early(pcm, key, session, "", false, session.isEmpty ? "" : early.draft) else {
                    throw ResidentTranscriber.ResidentError.response
                }
                return text
            }
            let actual = try hit ?? recognize(early.session)
            let elapsed = now() - stop
            let base = now()
            let reference = try recognize("")
            let same = actual == reference && !reference.isEmpty
            let used = hit == nil ? "不使用" : "使用"
            print(String(format: "無音%.1f秒 停止からの待ち %.2f秒・先行認識=%@（%@）・丸ごとの結果と%@（丸ごと %.2f秒）",
                         pause, elapsed, used, early.reason, same ? "一致" : "不一致", now()-base))
            if !same {
                let common = zip(actual, reference).prefix { $0 == $1 }.count
                print("差分位置 \(common) 先行「\(actual.dropFirst(common).prefix(24))」全体「\(reference.dropFirst(common).prefix(24))」")
            }
            fflush(stdout)
            ok = ok && same && (pause != 1.5 || hit != nil)
        }
        print(ok ? "PASS: 先行認識" : "FAIL: 先行認識（不一致または1.5秒で未使用）")
        return ok
    }
}
