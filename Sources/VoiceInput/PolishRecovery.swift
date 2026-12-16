import Foundation

/// AI 接続で扱う失敗の種類を判定する。
enum PolishRecovery {
    enum Kind { case cancelled, login, transient, stop }

    static func kind(of error: Error) -> Kind {
        if let polish = error as? Polisher.PolishError {
            switch polish {
            case .cancelled: return .cancelled
            case .maxLoginRequired, .codexLoginRequired: return .login
            case .badResponse, .timedOut, .codexFailed: return .transient
            case .cliMissing, .openAIKeyMissing, .codexMissing, .codexAPIKeyLogin, .usageLimit: return .stop
            }
        }
        if let api = error as? AnthropicAPI.Failure {
            switch api {
            case .http(let code, _): return httpKind(code)
            case .truncated: return .transient
            case .invalidKey, .keychain, .refusal: return .stop
            }
        }
        if let api = error as? OpenAIAPI.Failure {
            switch api {
            case .http(let code, _): return httpKind(code)
            case .truncated, .failed: return .transient
            case .invalidKey, .keychain, .refusal: return .stop
            }
        }
        return .transient   // 接続切れ（URLError）、更新中のコマンドを起動できないときなど
    }

    private static func httpKind(_ code: Int) -> Kind {
        code == 401 || code == 403 ? .stop : .transient
    }

}

/// メニューの「前回の録音からやり直す」の対象を選ぶ。
enum UnresolvedRecording {
    /// 復旧フォルダの録音のうち、resolvedThrough より新しいものの最新を返す。1秒未満の切れ端は対象にしない。
    /// resolvedThrough は初回起動の時刻で、それより前の録音は出さない。後の録音の成功では進めない。
    /// handled は扱い終えた録音の名前（ファイルを残す設定のときと、やり直しても文字が取れないとき）。
    static func latest(in folder: URL, resolvedThrough: Date?, handled: Set<String> = []) -> (url: URL, date: Date)? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return nil }
        return files.compactMap { url -> (url: URL, date: Date)? in
            guard url.lastPathComponent.hasPrefix("rec-"), url.pathExtension == "wav",
                  let values = try? url.resourceValues(forKeys: Set(keys)), let date = values.contentModificationDate,
                  (values.fileSize ?? 0) >= 32_000 else { return nil }
            if let resolvedThrough, date <= resolvedThrough { return nil }
            if handled.contains(url.lastPathComponent) { return nil }
            return (url, date)
        }.max { $0.date < $1.date }
    }
}

/// 「会議用AIに再接続」の中身。認証を確かめ直し、短い文で実際に応答が返るかまで見る。
enum AIConnection {
    enum Outcome {
        case connected(String)
        case needsLogin(tool: String, executable: String, arguments: [String])
        case needsKey(AIProvider)
        case failed(String)
    }

    static func reconnect(provider: AIProvider, probe: ((AIProvider) throws -> Void)? = nil) -> Outcome {
        Polisher.resetAuthentication(provider)
        do {
            if let missing = Polisher.missingRequirement(provider) { throw missing }
            try Polisher.ensureSubscription(provider)
            try (probe ?? defaultProbe)(provider)
            Log.write("AIに再接続: 接続できた (\(provider.rawValue))")
            return .connected(provider.shortName)
        } catch {
            Log.write("AIに再接続: 失敗 (\(provider.rawValue)) \(error.localizedDescription)")
            return outcome(for: error, provider: provider)
        }
    }

    static func defaultProbe(_ provider: AIProvider) throws {
        let settings = Settings.load(readOnly: true)
        var route = AIRoute(settings: settings)
        route.provider = provider
        _ = try Polisher(model: settings.polishModel, effort: settings.polishEffort, route: route)
            .polish("接続確認のテストです", timeout: 30)
    }

    static func outcome(for error: Error, provider: AIProvider) -> Outcome {
        if let polish = error as? Polisher.PolishError {
            switch polish {
            case .maxLoginRequired:
                if let path = Polisher.cliPath { return .needsLogin(tool: "Claude Code", executable: path, arguments: ["auth", "login"]) }
            case .codexLoginRequired, .codexAPIKeyLogin:
                if let path = CodexCLI.path { return .needsLogin(tool: "Codex", executable: path, arguments: ["login"]) }
            case .cliMissing: return .needsKey(.claude)
            case .openAIKeyMissing: return .needsKey(.openAIAPI)
            default: break
            }
        }
        if case AnthropicAPI.Failure.http(let code, _) = error, code == 401 || code == 403 { return .needsKey(.claude) }
        if case OpenAIAPI.Failure.http(let code, _) = error, code == 401 || code == 403 { return .needsKey(.openAIAPI) }
        return .failed(error.localizedDescription)
    }

    /// ターミナルで開くログイン用の .command を作る。Apple Events の許可が要らない開き方。
    static func writeLoginScript(tool: String, executable: String, arguments: [String], folder: URL = Paths.tmp) throws -> URL {
        func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let url = folder.appendingPathComponent("login-\(UUID().uuidString).command")
        let command = ([executable] + arguments).map(quoted).joined(separator: " ")
        let script = "#!/bin/zsh\nrm -f -- \"$0\"\n\(command)\necho\necho '\(tool) のログインが済むと、VoiceInputが会議用AIへの接続を確認します。このウィンドウは閉じてかまいません。'\n"
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}
