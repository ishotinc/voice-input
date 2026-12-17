import Foundation

enum TermLearningTests {
    static func run() -> Bool {
        var passed = true
        func check(_ name: String, _ good: Bool) {
            print((good ? "✅ " : "❌ ") + "貼り付け後の自動の語: " + name)
            passed = passed && good
        }

        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("voice-term-learning-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: folder) }
        let cli = folder.appendingPathComponent("fake-claude")
        let ready = folder.appendingPathComponent("connected")
        let fail = folder.appendingPathComponent("fail")
        let payload = folder.appendingPathComponent("payload")
        let system = folder.appendingPathComponent("system")
        let calls = folder.appendingPathComponent("calls")
        let auth = folder.appendingPathComponent("auth-calls")
        let store = LearnedTermsStore(url: folder.appendingPathComponent("learned-terms.json"))

        let spoken = "ユーテージのファネルを見て。タカハシに送って。"
        let corrected = "UTAGEのファネルを見て。髙橋に送って。"
        let screen = ScreenContext(appName: "PrivateApp", windowTitle: "UTAGE", focusedText: "PrivateScreen")
        let person = ClientDictionary.Entry(kind: "person", name: "髙橋", source: "PrivateClient", company: "")
        let clientJSON = String(decoding: try! JSONEncoder().encode([person]), as: UTF8.self)
        let client = ClientContext(referenceText: clientJSON, fileCount: 1, truncated: false, unavailable: false)
        let paste = DictationPipeline.PasteResult(
            formatted: FormatResult(text: spoken), recognized: "私用の整形前テキスト", method: .cli,
            recognitionSeconds: 0, client: client, screen: screen, manualTerms: TermDictionary()
        )
        var settings = Settings()
        settings.aiProvider = .claude
        settings.learnTerms = true
        settings.customPolishInstructions = "PrivateStyle"
        settings.selectedClientFolder = "PrivateFolder"
        settings.clientNameAliases = ["PrivateFolder": ["たかはしゆきの": "髙橋"]]
        settings.shareScreenContextWithClaude = true
        let script = """
        #!/bin/bash
        D="$(dirname "$0")"
        if [ "$2" = "auth" ]; then
          echo x >> "$D/auth-calls"
          if [ -f "$D/connected" ]; then
            echo '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'
          else
            echo '{"loggedIn":false,"authMethod":"none"}'
            exit 1
          fi
          exit 0
        fi
        echo x >> "$D/calls"
        cat > "$D/payload"
        printf '%s\\n' "$@" > "$D/arguments"
        while [ "$#" -gt 1 ]; do
          if [ "$1" = "--system-prompt" ]; then
            printf '%s' "$2" > "$D/system"
            break
          fi
          shift
        done
        if [ -f "$D/fail" ]; then
          echo '{"type":"result","subtype":"PrivateFailureText","is_error":true}'
          exit 1
        fi
        echo '{"type":"result","subtype":"success","is_error":false,"result":"\(corrected)","stop_reason":"end_turn"}'
        """
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try script.write(to: cli, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        } catch {
            check("一時フォルダと差し替えAIの準備", false)
            return false
        }

        let previousCLI = Polisher.testCLIPath
        let previousHiddenKey = AnthropicAPI.testHidesKey
        let previousLogSetting = Log.testSkipsFile
        Polisher.testCLIPath = cli.path
        AnthropicAPI.testHidesKey = true
        Log.testSkipsFile = true
        defer {
            Polisher.testCLIPath = previousCLI
            AnthropicAPI.testHidesKey = previousHiddenKey
            Log.testSkipsFile = previousLogSetting
        }
        func count(_ file: URL) -> Int {
            ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).count
        }

        var logs: [String] = []
        let learning = TermLearning(store: store, log: { logs.append($0) })
        learning.enqueue(paste, settings: settings)
        learning.waitUntilIdle()
        check("未ログインなら本文送信も保存も行わない",
              count(calls) == 0 && !fm.fileExists(atPath: store.url.path) && logs.isEmpty)

        guard fm.createFile(atPath: ready.path, contents: nil),
              fm.createFile(atPath: fail.path, contents: nil) else {
            check("差し替えAIの状態変更", false)
            return false
        }
        var disabled = settings
        disabled.learnTerms = false
        learning.enqueue(paste, settings: disabled)
        learning.waitUntilIdle()
        let laterDisabled = TermLearning(store: store, currentSettings: { disabled })
        laterDisabled.enqueue(paste, settings: settings)
        laterDisabled.waitUntilIdle()
        check("オフなら接続済みでも認証・本文送信を行わない",
              count(calls) == 0 && count(auth) == 1)

        learning.enqueue(paste, settings: settings)
        learning.waitUntilIdle()
        check("AI失敗は再試行せず種類と件数だけを記録",
              count(calls) == 1 && logs == ["自動の語: 応答不正1件"] && !fm.fileExists(atPath: store.url.path))
        try? fm.removeItem(at: fail)
        learning.enqueue(paste, settings: settings)
        learning.waitUntilIdle()
        let sent = (try? Data(contentsOf: payload)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        let prompt = (try? String(contentsOf: system, encoding: .utf8)) ?? ""
        let args = (try? String(contentsOf: folder.appendingPathComponent("arguments"), encoding: .utf8)) ?? ""
        check("自動の語だけHaiku 5.5・lowで短い指示を使う",
              args.contains("--model\nclaude-haiku-5-5\n") && args.contains("--effort\nlow\n")
              && settings.polishModel == "claude-sonnet-5" && prompt.count < 250)
        check("送信は貼り付け文だけ（画面・顧客資料・文体・人名の読み・前後の発話なし）",
              count(calls) == 2 && sent == ["spoken_text": spoken] && !prompt.isEmpty
              && ["PrivateScreen", "PrivateClient", "PrivateStyle", "たかはしゆきの"].allSatisfy { !prompt.contains($0) })
        let pair = store.load().pairs.first
        check("成功時は一時辞書に組を保存し、画面の語と顧客の人名は端末内で判定",
              store.load().pairs.count == 1 && pair?.wrong == "ユーテージ" && pair?.correct == "UTAGE"
              && pair?.registered == true && pair?.seenOnScreen == true)

        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let returned = DispatchSemaphore(value: 0)
        let overflowStore = LearnedTermsStore(url: folder.appendingPathComponent("overflow.json"))
        var timeouts: [TimeInterval] = []
        var drops: [String] = []
        let limited = TermLearning(store: overflowStore, polish: { _, text, timeout, _ in
            timeouts.append(timeout)
            if timeouts.count == 1 {
                started.signal()
                _ = release.wait(timeout: .now() + 5)
            }
            return text
        }, log: { drops.append($0) })
        let activeSettings = settings
        DispatchQueue.global().async {
            limited.enqueue(paste, settings: activeSettings)
            returned.signal()
        }
        let running = started.wait(timeout: .now() + 2) == .success
        check("AIの完了前に呼び出し元へ戻る", running && returned.wait(timeout: .now() + 2) == .success)
        for _ in 0..<3 { limited.enqueue(paste, settings: settings) }
        release.signal()
        limited.waitUntilIdle()
        check("実行中を含めて最大3件・超過は破棄件数だけ・制限120秒",
              timeouts == [120, 120, 120] && drops == ["自動の語: 上限のため破棄1件"])

        let began = DispatchSemaphore(value: 0)
        var cancelled = false
        var beganCount = 0
        let cancelledStore = LearnedTermsStore(url: folder.appendingPathComponent("cancelled.json"))
        let terminating = TermLearning(store: cancelledStore, polish: { _, _, _, isCancelled in
            beganCount += 1
            began.signal()
            let deadline = Date().addingTimeInterval(2)
            while !isCancelled() && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            cancelled = isCancelled()
            return corrected
        })
        terminating.enqueue(paste, settings: settings)
        let beganInTime = began.wait(timeout: .now() + 2) == .success
        terminating.enqueue(paste, settings: settings)
        terminating.shutdown()
        check("終了時は実行中のAIを中止し、待機中の処理と保存を行わない",
              beganInTime && beganCount == 1 && cancelled && !fm.fileExists(atPath: cancelledStore.url.path))
        return passed
    }
}
