import AppKit
import AVFoundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    nonisolated(unsafe) static var settingsReadOnlyForChecks = false

    enum State {
        case idle, recording, processing
    }

    private var statusItem: NSStatusItem!
    private let hotKey = HotKeyManager()
    private let historyShortcut = HistoryShortcut()
    private var historyPasteTarget: NSRunningApplication?
    private var historyPopupOpen = false
    private let recorder = Recorder()
    private let meeting = MeetingController()
    private var meetingStartPanel: NSPanel?
    private var meetWatchTimer: Timer?
    private let textReplacementRunner = TextReplacementRunner()
    private var textReplacementTimer: Timer?
    private var textReplacementIssue: String?
    private var automaticMeetingCode: String?
    private var meetingContinuity = MeetingContinuity()
    private var suppressedMeetingCode: String?
    private var dictationQueue = DictationQueue()
    private var termLearning = TermLearning(currentSettings: { Settings.load(readOnly: true) })
    private let menuProgress = MenuProgress()
    private var queuedRecognition: [Int: MenuProgress.Recognition] = [:]
    private var pendingDraft: String?
    private var recoveryFolder = Paths.root.appendingPathComponent("recovery", isDirectory: true)
    private lazy var linkMonitor = AILinkMonitor(activeProvider: { [weak self] in self?.activeMeetingAIProvider })
    private var lastMeetingAIContext: (MeetingController.State, Bool)?
    /// 自己テストでは録音せず会議の状態を差し替える。
    private var meetingActivityForCheck: (state: MeetingController.State, isBusy: Bool, status: String)?
    private var loginPanelOpen = false
    /// 復旧テストでは実環境の解決履歴を使わない。
    private var ignoreRecoveryResolution = false
    /// 自己テストだけ true。
    private var avoidKeychainForCheck = false
    private let aiPanel = AIStatusPanel()
    private var earlyRecognition: EarlyRecognition?
    private var recordingPipeline: RecordingPipeline?
    private var previewEdits = PreviewEdits()
    private let previewBackspace = PreviewBackspace()
    private let livePreviewPanel = LivePreviewPanel()
    private var livePreviewToken: UUID?
    private var liveTranscriber: LivePreviewTranscribing?
    private var liveTranscriberForCheck: ((@escaping (String) -> Void) -> LivePreviewTranscribing)?
    private let recoveryNoticePanel = AIStatusPanel()
    private let modelGuidePanel = AIStatusPanel()
    private var settings = Settings.load(readOnly: AppDelegate.settingsReadOnlyForChecks)
    private var permissionsWindow: PermissionsWindowController?

    private var state: State = .idle {
        didSet { updateStatusIcon() }
    }
    private var history: [String] = []          // 直近5件。メモリだけ。ディスクに残さない
    private var lastWarnings: [String] = []
    private var polishStatus: String?
    private var contextStatus = "端末内のみ・次の録音開始時に取得"
    private var clientStatus = "顧客資料: フォルダ未選択"
    private var recordingClient: ClientContext?
    private var recordingScreenPreparation: ScreenPreparation?
    /// セルフテストで録音・設定・認識・貼り付けを差し替える境界。
    private var settingsLoaderForCheck: (() -> Settings)?
    private var microphoneAuthorizedForCheck: Bool?
    private var recorderStartForCheck: (() throws -> Void)?
    private var recordingForCheck: (() -> Recorder.Recording?)?
    private var recognitionForCheck: ((URL) throws -> Transcriber.Recognition)?
    private var pasteForCheck: ((FormatResult, Bool, ((Date) -> Void)?) -> Bool)?
    private var timingLogForCheck: ((String) -> Void)?
    private var targetApp: NSRunningApplication?
    private var blinkTimer: Timer?
    private var blinkOn = false
    private var hotKeyRegistered = false
    private var lastError: String?
    private var lastErrorGoogleFailureKind: MeetingGoogleDrive.FailureKind?
    /// メニューから開始したときの貼り付け先。ホットキー起動では使わない。
    private var pendingTargetOverride: NSRunningApplication?
    /// 権限画面は1起動につき1回だけ自動で出す。毎回出すと邪魔になる。
    private var permissionsShownOnce = false

    private let work = DispatchQueue(label: "com.ishot.voice-input.work", qos: .userInitiated)

    // MARK: - 起動

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Paths.bootstrap()
        Log.rotateIfNeeded()
        Log.write("起動 v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
        // 起動時の権限を必ず残す。「許可したのに動かない」の切り分けはここから始まる。
        // 確認起動はターミナルの許可で動くので、常駐の権限の記録を上書きしない。
        let menuPreview = CommandLine.arguments.first { $0.hasPrefix("--menu-preview-") }
        if menuPreview == nil {
            Log.write("権限 " + Permission.allCases
                .map { "\($0.title)=\($0.isGranted ? "○" : "×")" }.joined(separator: " "))
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        menuProgress.onChange = { [weak self] in self?.updateStatusIcon() }
        meeting.onRecordingFailure = { [weak self] message in
            guard let self else { return }
            self.setLastError(message)
            self.suppressedMeetingCode = self.automaticMeetingCode
            self.automaticMeetingCode = nil
        }
        meeting.canStartBackground = { [weak self] in self?.state != .recording }
        meeting.onChange = { [weak self] in
            guard let self else { return }
            if self.meeting.isBusy { self.earlyRecognition?.cancel(); self.earlyRecognition = nil; self.recordingPipeline = nil }
            if !self.meeting.isBusy && self.meeting.status.hasPrefix("要確認:") {
                self.setLastError(self.meeting.status, googleFailureKind: self.meeting.statusFailureKind)
                Log.write(self.meeting.status)
            }
            self.refreshMeetingAILink()
            self.updateStatusIcon()
        }
        meetWatchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkMeetBridge() }
        updateStatusIcon()
        if let menuPreview { startMenuPreview(menuPreview); return }
        if recoveryResolvedThrough == nil { markRecordingsResolved(through: Date()) }
        textReplacementIssue = settings.syncTextReplacements ? TextReplacementSync.loadState().lastError : nil
        textReplacementRunner.onIssue = { [weak self] issue in
            guard let self else { return }
            self.textReplacementIssue = self.settings.syncTextReplacements ? issue : nil
            self.updateStatusIcon()
        }
        // 5分以上のアイドル状態を取りこぼさないよう、1分ごとに確認する。
        textReplacementTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.settings.syncTextReplacements else { return }
            self.textReplacementRunner.tick(busy: self.textReplacementBusyCheck)
        }
        updateStatusIcon()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(showJevSettings), name: Notification.Name("com.ishot.voice-input.show-jev"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(receiveSharedScreen(_:)), name: Notification.Name("com.ishot.voice-input.shared-screen"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(diagnoseScreenContext), name: Notification.Name("com.ishot.voice-input.context-diagnostic"), object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(testTextReplacements), name: Notification.Name("com.ishot.voice-input.text-replacement-selftest"), object: nil)
        MeetingTranscriptOutbox.shared.start()
        prepareSelectedDictionary()
        ResidentTranscriber.warm(modelPath: settings.resolvedModel, useMLX: settings.mlxForDictation)

        if CommandLine.arguments.contains("--app-capture-selftest") {
            meetWatchTimer?.invalidate()
            if CommandLine.arguments.contains("--silent-start-test") { settings.startSound = "" }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.beginRecording()
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    let recording = self.recorder.stop()
                    self.state = .idle
                    print("GUI capture seconds=\(recording?.duration ?? 0)")
                    if let recording { try? FileManager.default.removeItem(at: recording.url) }
                    ResidentTranscriber.shutdown()
                    exit((recording?.duration ?? 0) > 1 ? 0 : 1)
                }
            }
            return
        }

        historyShortcut.onOpen = { [weak self] point, target in
            self?.showHistoryPopup(at: point, target: target)
        }
        historyShortcut.start()
        hotKeyRegistered = hotKey.register { [weak self] in self?.toggleRecording() }
        if !hotKeyRegistered {
            setLastError("⌥Space を登録できませんでした。他のアプリが同じキーを使っています。")
        }

        Permissions.requestMicrophone { granted in
            if !granted { Log.write("マイクが未許可") }
            let missing = Permissions.missingRequired
            if !missing.isEmpty {
                Log.write("権限が足りない: " + missing.map(\.title).joined(separator: "・"))
            }
        }
        linkMonitor.onChange = { [weak self] _, status in self?.linkStatusChanged(to: status) }
        linkMonitor.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard meeting.isBusy else { return .terminateNow }
        meeting.prepareForTermination { DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) } }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        termLearning.shutdown()
        textReplacementTimer?.invalidate()
        closeLivePreview()
        recorder.discard()
        // 未完了の録音は終了時に削除しない。変換完了時だけ片付ける。
        ResidentTranscriber.shutdown()
        hotKey.unregister()
        historyShortcut.stop()
        Log.write("終了")
    }

    /// /System/Library/Sounds の音を鳴らす。名前が空なら何もしない。
    private let recordingCue = RecordingCue()
    private func play(_ name: String) { recordingCue.play(name) }

    // MARK: - 状態表示

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        if meeting.blocksRecording || (meeting.processingCount > 0 && state == .idle) {
            blinkTimer?.invalidate(); blinkTimer = nil
            let connection = meetingAIConnectionNotice
            let tooltip = [meeting.status, connection?.detail].compactMap { $0 }.joined(separator: "\n")
            let activitySymbol = meeting.state == .recording ? "record.circle.fill" : "hourglass"
            button.image = symbol(connection == nil ? activitySymbol : "exclamationmark.triangle.fill", tooltip)
            button.contentTintColor = meeting.state == .recording ? .systemRed : .systemOrange
            button.title = meeting.elapsed
            button.toolTip = tooltip
            return
        }
        switch state {
        case .idle:
            blinkTimer?.invalidate(); blinkTimer = nil
            button.title = ""
            let recordingWarning = lastError
            if lastErrorGoogleFailureKind != .needsReconnect, let connection = meetingAIConnectionNotice {
                button.image = symbol("exclamationmark.triangle.fill", connection.detail)
                button.contentTintColor = .systemOrange
                button.toolTip = connection.detail
                return
            }
            let warning = recordingWarning ?? textReplacementIssue
            button.image = symbol(warning == nil ? "mic" : "exclamationmark.circle", warning ?? "待機中")
            button.contentTintColor = warning == nil ? nil : .systemOrange
            button.toolTip = recordingWarning.map { "録音は停止しています。\n" + $0 } ?? textReplacementIssue ?? "音声入力・待機中"
        case .recording:
            button.contentTintColor = .systemRed
            button.title = ""
            button.toolTip = "録音中"
            startBlinking()
        case .processing:
            blinkTimer?.invalidate(); blinkTimer = nil
            let display = menuProgress.recognition?.display()
            let tooltip = display?.tooltip ?? "認識中"
            button.image = symbol(display?.symbol ?? "waveform", tooltip)
            button.toolTip = tooltip
            button.contentTintColor = .systemOrange
            button.title = display?.title ?? "認識中"
        }
    }

    private func startBlinking() {
        blinkTimer?.invalidate()
        blinkOn = true
        statusItem.button?.image = symbol("record.circle.fill", "録音中")
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self, self.state == .recording else { return }
            self.blinkOn.toggle()
            self.statusItem.button?.image = self.symbol(
                self.blinkOn ? "record.circle.fill" : "record.circle", "録音中")
        }
    }

    private func symbol(_ name: String, _ description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        image?.isTemplate = (name == "mic")
        return image
    }

    // MARK: - メニュー

    private var preferencesWindow: SettingsWindowController?
    @objc private func showPreferences() {
        if preferencesWindow == nil {
            preferencesWindow = SettingsWindowController(snapshot: { [unowned self] in self.settingsSnapshot() },
                                                         perform: { [unowned self] in self.performSettings($0) })
        }
        preferencesWindow?.show()
    }

    private func settingsSnapshot() -> SettingsSnapshot {
        SettingsSnapshot(
            idle: state == .idle,
            useScreenContext: settings.useScreenContext,
            livePreview: settings.livePreview,
            contextStatus: settings.useScreenContext ? contextStatus : "オフ",
            hasClientFolder: !settings.selectedClientFolder.isEmpty,
            provider: settings.aiProvider,
            providerTitles: AIProvider.allCases.map(\.menuTitle),
            aiStatus: meetingAIStatus,
            claudeKeyTitle: !avoidKeychainForCheck && AnthropicAPI.hasKey ? "Claude APIキー: 設定済み…" : "Claude APIキーを設定…",
            openAIKeyTitle: !avoidKeychainForCheck && OpenAIAPI.hasKey ? "OpenAI APIキー: 設定済み…" : "OpenAI APIキーを設定…",
            clientFolder: settings.selectedClientFolder.isEmpty ? "未選択" : settings.selectedClientFolder,
            clientStatus: clientStatus,
            meetingStatus: meeting.status,
            googleTitle: googleDrive?.isAuthenticated == true ? "Google連携を変更…" : "Googleドライブを連携…",
            googleEnabled: !meeting.isBusy && state == .idle,
            modelTitle: Settings.load(readOnly: true).dictationModelState.title,
            learnTerms: settings.learnTerms,
            syncTextReplacements: settings.syncTextReplacements,
            learnedTitle: "自動で足した語（\(LearnedTermsStore.shared.registered.count)件）…")
    }

    private func performSettings(_ command: SettingsCommand) {
        switch command {
        case .toggleScreenContext: toggleContext()
        case .toggleLivePreview:
            settings.livePreview.toggle(); settings.save()
        case .registerName: registerClientName()
        case .openTerms: openTerms()
        case .showPermissions: showPermissions(nil)
        case .revealApp: revealApp()
        case .openLog: openLog()
        case .selectProvider(let provider): applyAIProvider(provider)
        case .reconnectAI: reconnectAI()
        case .setClaudeKey: showAPIKeySettings()
        case .setOpenAIKey: showOpenAIKeySettings()
        case .showJev: showJevSettings()
        case .chooseClientFolder: selectClientFolder()
        case .clearClientFolder: clearClientFolder()
        case .connectGoogle: connectMeetingGoogle()
        case .openMeetingData: openMeetingData()
        case .toggleLearnTerms: settings.learnTerms.toggle(); settings.save()
        case .showLearnedTerms: showLearnedTerms()
        case .openModelHelp: openModelHelp()
        case .toggleTextReplacements:
            settings.syncTextReplacements.toggle(); settings.save()
            if !settings.syncTextReplacements { textReplacementIssue = nil }
            updateStatusIcon()
        }
    }

    private func openModelHelp() {
        NSWorkspace.shared.open(DictationModelState.helpURL)
    }

    @objc private func showModelGuide() {
        guard state == .idle, !meeting.blocksRecording, Settings.load(readOnly: true).showsModelGuide else { return }
        modelGuidePanel.show(
            message: "聞き間違いの少ないモデル（large-v3、約1.1GB）を使えるようになりました。文字になるまでの時間は、今のモデルより長くなります。今のモデルのままでもお使いいただけます。",
            actions: [
                .init(title: "入れ方を開く") { [weak self] in
                    self?.modelGuidePanel.close()
                    self?.openModelHelp()
                },
                .init(title: "このまま使う") { [weak self] in
                    guard let self else { return }
                    var current = Settings.load(readOnly: true)
                    current.modelGuideDismissed = true
                    current.save()
                    self.settings.modelGuideDismissed = true
                    self.modelGuidePanel.close()
                },
            ])
    }

    private var learnedWindow: LearnedTermsWindowController?
    private func showLearnedTerms() {
        if learnedWindow == nil { learnedWindow = LearnedTermsWindowController() }
        learnedWindow?.show()
    }

    private var jevWindow: JevSettingsWindow?
    @objc private func showJevSettings() {
        jevWindow = JevSettingsWindow(settings: settings) { [weak self] in self?.settings = $0 }
        jevWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        // 知らせる必要があるときだけ、最上部に出す
        if let connection = meetingAIConnectionNotice {
            let item = plainItem(connection.title, connection.action)
            item.toolTip = connection.detail
            menu.addItem(item)
        }
        var hasContext = !menu.items.isEmpty
        if let line = headline {
            let item = plainItem(line.title, line.action, enabled: line.enabled)
            item.toolTip = line.detail
            menu.addItem(item)
            hasContext = true
        }
        if meeting.state == .recording {
            menu.addItem(plainItem("会議録音を停止して議事録を作成", #selector(toggleMeeting)))
            hasContext = true
        }
        hasContext = addRecoveryMenu(to: menu) || hasContext
        if hasContext { menu.addItem(.separator()) }

        // ⌥Space が他アプリに取られている・届かないときの逃げ道
        let toggle = plainItem(state == .recording ? "録音を止める" : "録音を始める", #selector(toggleFromMenu), enabled: !meeting.blocksRecording)
        if hotKeyRegistered {
            toggle.keyEquivalent = " "
            toggle.keyEquivalentModifierMask = [.option]
        }
        menu.addItem(toggle)
        menu.addItem(historyMenuItem())

        menu.addItem(.separator())
        menu.addItem(meetingMenuItem())

        menu.addItem(.separator())
        let preferences = plainItem("設定…", #selector(showPreferences))
        preferences.keyEquivalent = ","
        menu.addItem(preferences)
        if Settings.load(readOnly: true).showsModelGuide {
            menu.addItem(plainItem("より正確な音声認識モデルの案内…", #selector(showModelGuide),
                                   enabled: state == .idle && !meeting.blocksRecording))
        }
        let quit = plainItem("音声入力を終了", #selector(quit))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
    }

    private func plainItem(_ title: String, _ action: Selector?, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        return item
    }

    private func setLastError(_ message: String?, googleFailureKind: MeetingGoogleDrive.FailureKind? = nil) {
        lastError = message
        lastErrorGoogleFailureKind = googleFailureKind
    }

    /// 最上部に出す1行。普段（待機中で問題なし）は nil。
    private var headline: (title: String, action: Selector?, detail: String?, enabled: Bool)? {
        if meeting.blocksRecording {
            return Self.meetingStatusHeadline(meeting.status, failureKind: meeting.statusFailureKind, busyReason: "録音・会議の処理中は再連携できません")
        }
        switch state {
        case .recording:
            return ("録音中", nil, lastErrorGoogleFailureKind == .needsReconnect ? "録音中は再連携できません" : nil, false)
        case .processing:
            return (menuProgress.recognition?.headline ?? "認識中", nil,
                    lastErrorGoogleFailureKind == .needsReconnect ? "変換中は再連携できません" : nil, false)
        case .idle: break
        }
        if meeting.processingCount > 0 {
            return Self.meetingStatusHeadline(meeting.status, failureKind: meeting.statusFailureKind, busyReason: "会議データの処理中は再連携できません")
        }
        if let error = lastError, let action = Self.reconnectAction(for: lastErrorGoogleFailureKind) {
            let canReconnect = Self.canReconnectGoogle(state: state, meetingBusy: meeting.isBusy)
            return ("⚠️ " + Self.shortLine(error), action,
                    canReconnect ? "クリックで再連携の画面を開きます" : "録音・会議の処理中は再連携できません", canReconnect)
        }
        if let lastError {
            return ("⚠️ " + Self.shortLine(lastError), #selector(copyLastError), lastError + "\n（クリックでコピー）", true)
        }
        let missing = Permissions.missingRequired
        if !missing.isEmpty { return ("⚠️ 権限が足りません: " + missing.map(\.title).joined(separator: "・"), #selector(showPermissions(_:)), nil, true) }
        if !hotKeyRegistered { return ("⚠️ ⌥Space を登録できていません", nil, nil, false) }
        if let issue = textReplacementIssue { return ("⚠️ " + Self.shortLine(issue), #selector(retryTextReplacements), issue + "\n（クリックでもう一度試す）", true) }
        if !lastWarnings.isEmpty { return ("⚠️ 禁止語: " + lastWarnings.joined(separator: "・"), nil, nil, false) }
        return nil
    }

    /// Googleエラーの型情報から、再接続画面を開くか決める。
    static func reconnectAction(for failureKind: MeetingGoogleDrive.FailureKind?) -> Selector? {
        guard failureKind == .needsReconnect else { return nil }
        return #selector(connectMeetingGoogle)
    }

    private static func meetingStatusHeadline(_ message: String, failureKind: MeetingGoogleDrive.FailureKind?, busyReason: String) -> (title: String, action: Selector?, detail: String?, enabled: Bool) {
        let reconnectBlocked = failureKind == .needsReconnect
        return (Self.shortLine(message), nil, reconnectBlocked ? busyReason : message, false)
    }

    private static func canReconnectGoogle(state: State, meetingBusy: Bool) -> Bool {
        state == .idle && !meetingBusy
    }

    /// ワーカーからも呼ぶので、録音・会議の状態は必ずメインスレッドで読む。
    private var textReplacementBusyCheck: () -> Bool {
        { [weak self] in
            let read = { [weak self] in
                guard let self else { return true }
                return !self.settings.syncTextReplacements || self.state != .idle || self.meeting.isBusy || self.meeting.state == .recording
            }
            return Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        }
    }

    @objc private func retryTextReplacements() {
        guard settings.syncTextReplacements else { return }
        textReplacementRunner.tick(busy: textReplacementBusyCheck, force: true)
    }

    @objc private func testTextReplacements() {
        guard settings.syncTextReplacements else { return }
        textReplacementRunner.liveTest(busy: textReplacementBusyCheck)
    }

    /// 長い知らせの最初の1文だけをメニューに出す。全文はツールチップとコピーで見られる。
    private static func shortLine(_ text: String) -> String {
        let first = text.components(separatedBy: "。").first ?? text
        return first.count > 34 ? String(first.prefix(34)) + "…" : first
    }

    private func historyMenuItem() -> NSMenuItem {
        let historyItem = NSMenuItem(title: "履歴", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        // 変換の途中など、履歴の先頭にまだ入っていない文字起こしだけ別に出す
        if pendingDraft != nil, pendingDraft != history.first {
            submenu.addItem(plainItem("直前の文字起こし結果をコピー", #selector(copyPendingDraft)))
            submenu.addItem(.separator())
        }
        if history.isEmpty {
            submenu.addItem(plainItem("（まだありません）", nil, enabled: false))
        } else {
            for (index, text) in history.enumerated() {
                let oneLine = text.replacingOccurrences(of: "\n", with: " ⏎ ")
                let item = plainItem(oneLine.count > 48 ? String(oneLine.prefix(48)) + "…" : oneLine, #selector(copyHistory(_:)))
                item.tag = index
                item.representedObject = text
                item.toolTip = text
                submenu.addItem(item)
            }
        }
        historyItem.submenu = submenu
        return historyItem
    }

    /// メニューから開始したときは、前面が自分になっている。
    /// 貼り付け先は「自分の1つ前に前面だったアプリ」を選ぶ。
    @objc private func toggleFromMenu() {
        if state == .idle {
            let others = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier
            }
            pendingTargetOverride = others.first { $0.isActive } ?? NSWorkspace.shared.frontmostApplication
        }
        toggleRecording()
    }

    private func showHistoryPopup(at point: NSPoint, target: NSRunningApplication?) {
        guard !historyPopupOpen else { return }
        historyPopupOpen = true
        historyPasteTarget = target
        defer { historyPopupOpen = false }
        let menu = NSMenu(title: "音声入力の履歴")
        let heading = NSMenuItem(title: "音声入力の履歴 · 選んで貼り付け", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        menu.addItem(.separator())
        if history.isEmpty {
            let empty = NSMenuItem(title: "まだ履歴がありません", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for text in history.prefix(5) {
            let line = text.replacingOccurrences(of: "\n", with: " ⏎ ")
            let item = NSMenuItem(title: String(line.prefix(60)) + (line.count > 60 ? "…" : ""),
                                  action: #selector(pasteHistory(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            item.toolTip = text
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: point, in: nil)
    }

    @objc private func pasteHistory(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let target = historyPasteTarget
        // Let menu tracking finish before restoring the input application's focus.
        DispatchQueue.main.async {
            Inserter.insert(text, into: target) { [weak self] error in
                if let error { self?.setLastError(error.localizedDescription) }
                Log.write(error == nil ? "履歴から貼り付けを実行" : "履歴はクリップボードへ保存（自動貼り付け不可）")
            }
        }
    }

    @objc private func copyHistory(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc private func copyLastError() {
        guard let lastError else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lastError, forType: .string)
    }

    @objc private func copyPendingDraft() {
        guard let text = pendingDraft else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func toggleContext() {
        settings.useScreenContext.toggle()
        contextStatus = "端末内のみ・次の録音開始時に取得"
        settings.save()
    }

    private func prepareSelectedDictionary() {
        let folder = settings.selectedClientFolder
        guard !folder.isEmpty else { return }
        clientStatus = "顧客辞書: 作成中"
        DispatchQueue.global(qos: .utility).async {
            let prepared = ClientDictionary.prepare(folder: folder)
            DispatchQueue.main.async {
                guard self.settings.selectedClientFolder == folder else { return }
                self.clientStatus = prepared.unavailable ? "顧客辞書: 作成できませんでした" : "顧客辞書: 準備済み" + (prepared.truncated ? "（資料の一部）" : "")
            }
        }
    }

    @objc private func selectClientFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.init(filenameExtension: "md")!, .init(filenameExtension: "markdown")!]
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "選んだMarkdownまたはフォルダから会社名・人物名・住所などの辞書JSONを作ります。"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            settings.selectedClientFolder = url.standardizedFileURL.path
            settings.save()
            prepareSelectedDictionary()
        }
    }

    @objc private func clearClientFolder() {
        settings.selectedClientFolder = ""
        settings.save()
        recordingClient = nil
        clientStatus = "顧客資料: フォルダ未選択"
    }

    @objc private func registerClientName() {
        guard !settings.selectedClientFolder.isEmpty else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "この顧客の人名の読みを登録"
        alert.informativeText = "上: 読み（例 たかはしゆうすけ）／下: 資料内の正確な表記（例 髙橋祐介）。同じ読みの登録は上書きします。"
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 70))
        let reading = NSTextField(frame: NSRect(x: 0, y: 40, width: 420, height: 24))
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        view.addSubview(reading); view.addSubview(name)
        alert.accessoryView = view
        alert.addButton(withTitle: "登録"); alert.addButton(withTitle: "キャンセル")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let pair = [reading.stringValue.trimmingCharacters(in: .whitespacesAndNewlines): name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)]
        let client = ClientContext.load(folderPath: settings.selectedClientFolder)
        guard !client.validatedAliases(pair).isEmpty else {
            let error = NSAlert(); error.messageText = "読みと、読み込める資料内にある正確な人名を入力してください。"; error.runModal(); return
        }
        settings.clientNameAliases[settings.selectedClientFolder, default: [:]].merge(pair) { _, new in new }
        settings.save()
    }

    /// API キーはキーチェーンにだけ保存する。設定ファイル・ログには書かない。
    @objc private func showAPIKeySettings() {
        let alert = NSAlert()
        alert.messageText = "Claude APIキー"
        alert.informativeText = "Anthropic Console（console.anthropic.com）で発行したキー（sk-ant- で始まる）を貼り付けてください。接続先が Claude のとき、会議の議事録にこのキーを使います（従量課金）。キーがない場合は Claude Code Max を使います。貼り付け後の語の確認は Max の Haiku 5.5 だけを使います。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = AnthropicAPI.hasKey ? "保存済み（変えるときだけ貼り付け）" : "sk-ant-..."
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "キャンセル")
        if AnthropicAPI.hasKey { alert.addButton(withTitle: "キーを削除") }
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let key = field.stringValue
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            do {
                try AnthropicKeychain.store(key)
                polishStatus = nil
                linkMonitor.noteKeyChanged()
                Log.write("Claude APIキーを保存")
            } catch {
                let failed = NSAlert(); failed.messageText = error.localizedDescription; failed.runModal()
            }
        case .alertThirdButtonReturn:
            AnthropicKeychain.remove()
            polishStatus = nil
            linkMonitor.noteKeyChanged()
            Log.write("Claude APIキーを削除")
        default: break
        }
    }

    private func applyAIProvider(_ provider: AIProvider) {
        guard state == .idle, provider != settings.aiProvider else { return }
        settings.aiProvider = provider
        settings.save()
        Log.write("AI の接続先: \(provider.rawValue)")
        polishStatus = nil
        aiPanel.close()
        loginPanelOpen = false
        linkMonitor.checkNow()
    }

    /// OpenAI の API キーもキーチェーンにだけ保存する（Claude のキーとは別の場所）。設定ファイル・ログには書かない。
    @objc private func showOpenAIKeySettings() {
        let alert = NSAlert()
        alert.messageText = "OpenAI APIキー"
        alert.informativeText = "OpenAI の管理画面（platform.openai.com の API keys）で発行したキー（sk- で始まる）を貼り付けてください。接続先が「OpenAI（APIキー）」のとき、会議の議事録と自動の語の確認にこのキーを使います（使った分だけ OpenAI から請求されます）。ChatGPT のプランで使うときはキーは不要で、「OpenAI（Codex CLI・ChatGPTログイン）」を選びます。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = OpenAIAPI.hasKey ? "保存済み（変えるときだけ貼り付け）" : "sk-..."
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "キャンセル")
        if OpenAIAPI.hasKey { alert.addButton(withTitle: "キーを削除") }
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let key = field.stringValue
            guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            do {
                try OpenAIKeychain.store(key)
                polishStatus = nil
                linkMonitor.noteKeyChanged()
                Log.write("OpenAI APIキーを保存")
            } catch {
                let failed = NSAlert(); failed.messageText = error.localizedDescription; failed.runModal()
            }
        case .alertThirdButtonReturn:
            OpenAIKeychain.remove()
            polishStatus = nil
            linkMonitor.noteKeyChanged()
            Log.write("OpenAI APIキーを削除")
        default: break
        }
    }

    @objc private func showPermissions(_ sender: Any?) {
        if permissionsWindow == nil { permissionsWindow = PermissionsWindowController() }
        permissionsWindow?.show()
    }

    @objc private func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    @objc private func openTerms() {
        Paths.bootstrap()
        NSWorkspace.shared.open(Paths.terms)
    }

    @objc private func openLog() {
        if !FileManager.default.fileExists(atPath: Paths.log.path) {
            try? "".write(to: Paths.log, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(Paths.log)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - 本体

    private func toggleRecording() {
        guard !meeting.blocksRecording else { return }
        switch state {
        case .idle: beginRecording()
        case .recording: endRecording()
        case .processing: beginRecording()
        }
    }

    private func beginRecording() {
        guard !meeting.blocksRecording else { return }
        recordingCue.cancelStart()
        settings = settingsLoaderForCheck?() ?? Settings.load()
        menuProgress.reset()
        recoveryNoticePanel.close()
        recordingClient = nil
        setLastError(nil)
        lastWarnings = []

        let microphoneAuthorized = microphoneAuthorizedForCheck
            ?? (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        guard microphoneAuthorized else {
            Permissions.requestMicrophone { granted in
                if granted { self.beginRecording() } else { self.showPermissions(nil) }
            }
            return
        }
        dictationQueue.beginRecording()
        // 貼り付け先は「録音を始めたとき最前面だったアプリ」。途中で切り替えても戻せる。
        targetApp = pendingTargetOverride ?? NSWorkspace.shared.frontmostApplication
        pendingTargetOverride = nil
        let clientFolder = settings.selectedClientFolder
        recordingClient = clientFolder.isEmpty ? nil : ClientDictionary.cached(folder: clientFolder)
        clientStatus = clientFolder.isEmpty ? "顧客資料: 未選択" : (recordingClient?.status ?? "顧客辞書: キャッシュなし")
        prepareSelectedDictionary()
        recordingScreenPreparation = settings.useScreenContext ? ScreenPreparation(app: targetApp) : nil
        contextStatus = settings.useScreenContext ? "端末内のみ・画面の文字を取得中" : "オフ"
        closeLivePreview()
        if settings.livePreview {
            let token = livePreviewPanel.show(cancel: { [weak self] in
                guard let self, self.state == .recording else { return }
                self.recordingCue.cancelStart()
                self.closeLivePreview()
                self.recorder.discard()
                self.recordingScreenPreparation = nil
                self.recordingClient = nil
                self.restoreDictationState()
            }, finish: { [weak self] in
                guard let self, self.state == .recording else { return }
                self.endRecording()
            })
            recorder.onLevel = { [weak self] value in self?.livePreviewPanel.level(value, token: token) }
            livePreviewToken = token
            if recorderStartForCheck == nil {
                let destination = NSWorkspace.shared.frontmostApplication?.processIdentifier
                previewBackspace.start { [weak self] in
                    guard let self, self.state == .recording, self.livePreviewToken == token,
                          let destination, NSWorkspace.shared.frontmostApplication?.processIdentifier == destination else { return false }
                    self.erasePreview()
                    return true
                }
            }
            let onText: (String) -> Void = { [weak self] text in
                guard let self, self.livePreviewToken == token else { return }
                let status = self.state == .recording ? "録音中" : "仕上げ中…"
                self.earlyRecognition?.updateDraft(text)
                self.previewEdits.update(text)
                self.livePreviewPanel.update(status: status, text: self.previewEdits.visible, for: token)
            }
            let transcriber = liveTranscriberForCheck?(onText) ?? LiveTranscriber(onText: onText)
            liveTranscriber = transcriber
        }
        if settings.mlxForDictation && !meeting.isBusy && ResidentTranscriber.earlyAvailable {
            let early = EarlyRecognition()
            earlyRecognition = early
            recordingPipeline = RecordingPipeline(settings: settings, screen: recordingScreenPreparation,
                                                  client: recordingClient, early: early)
        }
        recorder.onSamples = { [weak liveTranscriber, weak earlyRecognition] samples in
            liveTranscriber?.append(samples)
            earlyRecognition?.append(samples)
        }
        recorder.onReady = { [weak self] in
            guard let self, self.state == .recording else { return }
            self.recordingCue.playStart(self.settings.startSound) { [weak self] in
                self?.state == .recording
            }
        }
        recorder.onFailure = { [weak self] message in
            guard let self, self.state == .recording else { return }
            self.recordingCue.cancelStart()
            if self.recorder.writtenFrames > 0 {
                Log.write(message + " 取得済み音声の変換へ進みます。")
                self.endRecording()
                return
            }
            self.recorder.discard()
            self.closeLivePreview()
            self.setLastError(message); self.state = .idle; self.restoreDictationState()
            Log.write(message)
        }
        do {
            if let recorderStartForCheck { try recorderStartForCheck() }
            else { try recorder.start() }
            state = .recording
            // 録音が始まったことを耳でも分かるようにする。切り忘れ防止のアイコン点滅と対にする。
            // The cue is emitted by onReady after the capture worker supplies audio.
        } catch {
            recordingClient = nil
            closeLivePreview()
            setLastError(error.localizedDescription)
            recorder.discard()
            Log.write("録音を開始できない: \(error.localizedDescription)")
            state = .idle
            restoreDictationState()
        }
    }

    private func erasePreview() {
        guard state == .recording, let token = livePreviewToken else { return }
        previewEdits.backspace()
        livePreviewPanel.update(status: "録音中", text: previewEdits.visible, for: token)
    }

    private func closeLivePreview(for token: UUID? = nil) {
        if let token, token != livePreviewToken { return }
        previewBackspace.stop()
        previewEdits = PreviewEdits()
        recordingPipeline = nil
        earlyRecognition?.cancel(); earlyRecognition = nil
        liveTranscriber?.cancel()
        liveTranscriber = nil
        recorder.onLevel = nil
        recorder.onSamples = nil
        if let current = livePreviewToken { livePreviewPanel.close(for: current) }
        livePreviewToken = nil
    }

    private func restoreDictationState() {
        if let job = queuedRecognition.keys.min(), var recognition = queuedRecognition[job] {
            if !dictationQueue.mayAutoPaste(job) {
                recognition.destination = "履歴へ保存（残り\(dictationQueue.pendingCount)件）"
            }
            state = .processing
            menuProgress.begin(recognition)
        } else {
            menuProgress.reset()
            state = .idle
        }
    }

    private func enqueueDictation(duration: TimeInterval?, destination: String?, started: Date = Date()) -> Int {
        let job = dictationQueue.enqueue()
        let recognition = MenuProgress.Recognition(duration: duration, destination: destination ?? "入力先", started: started)
        queuedRecognition[job] = recognition
        restoreDictationState()
        return job
    }

    private func endRecording() {
        let stoppedAt = Date()
        previewBackspace.stop()
        let edits = previewEdits
        recordingCue.cancelStart()
        let stopped = recordingForCheck.map { $0() } ?? recorder.stop()
        guard let recording = stopped else {
            closeLivePreview()
            state = .idle
            restoreDictationState()
            return
        }
        let early = earlyRecognition
        earlyRecognition = nil
        let previewToken = livePreviewToken
        recorder.onLevel = nil
        recorder.onSamples = nil
        liveTranscriber?.finish { [weak self, weak early] ok in
            guard ok else { return }
            DispatchQueue.main.async {
                guard let self, let previewToken, self.livePreviewToken == previewToken,
                      !self.previewEdits.hasEdits else { return }
                early?.offerFinalDraft(self.previewEdits.visible)
            }
        }
        if let previewToken { livePreviewPanel.update(status: "仕上げ中…", for: previewToken) }
        let job = enqueueDictation(duration: recording.duration, destination: targetApp?.localizedName, started: stoppedAt)
        play(settings.stopSound)

        let settings = self.settings
        let target = targetApp
        let client = recordingClient
        recordingClient = nil
        let preparedPipeline = recordingPipeline?.ready
        recordingPipeline = nil
        let context = recordingScreenPreparation?.ready
        recordingScreenPreparation = nil
        work.async { [weak self] in
            guard let self else { return }
            defer {
                early?.cancel()
                if let previewToken { DispatchQueue.main.async { self.closeLivePreview(for: previewToken) } }
            }
            DispatchQueue.main.async {
                self.contextStatus = context.map { "端末内のみ・\($0.focusedText.count)文字を取得" }
                    ?? "端末内のみ・画面の文字を取得できませんでした"
            }
            var completedSuccessfully = false
            var savedForRecovery = false
            /// 無音・短すぎ・文字が取れない録音。やり直しの候補に出さない（ファイルは残す）。
            var notWorthRetrying = false
            func saveForRecovery() {
                guard !savedForRecovery else { return }
                savedForRecovery = true
                let recovery = self.recoveryFolder
                do {
                    try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let destination = recovery.appendingPathComponent(recording.url.lastPathComponent)
                    try FileManager.default.moveItem(at: recording.url, to: destination)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                    Log.write("未完了の録音を復旧用に保存: " + destination.lastPathComponent)
                } catch { Log.write("復旧用音声の移動に失敗: 元ファイルを保持") }
            }
            defer {
                if completedSuccessfully && !settings.keepAudioForDebug {
                    try? FileManager.default.removeItem(at: recording.url)
                } else if !completedSuccessfully {
                    saveForRecovery()
                    if notWorthRetrying { self.markRecordingHandled(recording.url.lastPathComponent) }
                }
            }

            let audioMetrics = DictationPipeline.AudioMetrics(recording: recording)
            if let rejection = DictationPipeline.audioRejection(metrics: audioMetrics) {
                guard case .noPaste(let reason, let noRetry, _, _) = rejection else { return }
                notWorthRetrying = noRetry
                self.finish(nil, warning: reason, target: target, job: job)
                return
            }

            let clientMessage = client?.status ?? (settings.selectedClientFolder.isEmpty ? "顧客資料: 未選択" : "顧客辞書: 今回は未使用")
            DispatchQueue.main.async { self.clientStatus = clientMessage }
            let pipeline = preparedPipeline ?? DictationPipeline.production(settings: settings, screen: context, client: client, early: early)
            let recognize = recognitionForCheck ?? pipeline.recognize
            let processed = pipeline.run(
                audio: recording.url,
                metrics: audioMetrics,
                recognize: { url in
                    let final = try recognize(url)
                    return Transcriber.Recognition(text: edits.applying(to: final.text), method: final.method)
                }
            )
            let paste: DictationPipeline.PasteResult
            switch processed {
            case .paste(let value):
                paste = value
            case .noPaste(let reason, let noRetry, let recognized, _):
                notWorthRetrying = noRetry
                if let recognized, !recognized.isEmpty { Log.write("認識結果を貼り付けずに終了: \(reason)") }
                self.finish(nil, warning: reason, target: target, job: job)
                return
            }
            let result = paste.formatted
            let draft = result.text
            DispatchQueue.main.async { self.pendingDraft = draft }

            Log.write("整形 \(paste.recognized.count)文字 → \(result.text.count)文字")
            guard !Transcriber.hasRunawayRepetition(result.text) else {
                self.finish(nil, warning: "異常な反復を検出したため貼り付けを止めました。録音はMacの復旧用フォルダに保持します。", target: target, job: job)
                return
            }
            let delivered = self.finish(result, warning: nil, target: target, job: job, onPasteSent: { sentAt in
                if let message = DictationTimingLog.message(
                    stoppedAt: stoppedAt,
                    pasteSentAt: sentAt,
                    recordingDuration: recording.duration,
                    recognitionDuration: paste.recognitionSeconds
                ) {
                    (self.timingLogForCheck ?? Log.write)(message)
                }
            })
            completedSuccessfully = delivered
            if delivered { self.termLearning.enqueue(paste, settings: settings) }
        }
    }

    private func rememberTranscript(_ text: String) {
        if history.first == text { return }
        history.insert(text, at: 0)
        if history.count > 5 { history.removeLast(history.count - 5) }
    }

    /// requireFrontmost: 元のアプリが前面に無ければ、前面を奪わずクリップボードへ入れる（やり直しのとき）。
    /// 文章を渡せたら true（貼り付けか、クリップボードと履歴への保存）。
    @discardableResult
    private func finish(
        _ result: FormatResult?,
        warning: String?,
        target: NSRunningApplication?,
        job: Int,
        requireFrontmost: Bool = false,
        onPasteSent: ((Date) -> Void)? = nil
    ) -> Bool {
        // Keep delivery in recording order, including the asynchronous paste callback.
        let delivered = DispatchSemaphore(value: 0)
        var succeeded = false
        DispatchQueue.main.async {
            let complete: (String?) -> Void = { error in
                succeeded = error == nil && warning == nil && result != nil
                self.dictationQueue.complete(job)
                self.queuedRecognition.removeValue(forKey: job)
                if let error { self.setLastError(error); Log.write("変換結果: " + error) }
                if self.state != .recording { self.restoreDictationState() }
                delivered.signal()
            }
            if let warning { complete(warning); return }
            guard let result, !result.text.isEmpty else {
                complete("入力できる文章がありませんでした。")
                return
            }
            if let pasteForCheck = self.pasteForCheck {
                let sent = pasteForCheck(result, requireFrontmost, onPasteSent)
                complete(sent ? nil : "貼り付け失敗（テスト）")
                return
            }
            self.lastWarnings = result.styleWarnings
            self.rememberTranscript(result.text)
            self.pendingDraft = result.text
            if requireFrontmost, target == nil || NSWorkspace.shared.frontmostApplication?.processIdentifier != target?.processIdentifier {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(result.text, forType: .string)
                Log.write("元のアプリが前面に無いのでクリップボードへ保存")
                complete(nil)
                self.recoveryNoticePanel.show(
                    message: "元のアプリが前面に無いのでクリップボードへ入れました。⌘Vで貼り付けてください。",
                    actions: [.init(title: "閉じる") { [weak self] in self?.recoveryNoticePanel.close() }]
                )
                return
            }
            guard self.dictationQueue.mayAutoPaste(job), self.state != .recording,
                  !self.meeting.blocksRecording else {
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(result.text, forType: .string) else {
                    complete(Inserter.InsertError.clipboardWriteFailed.localizedDescription)
                    return
                }
                Log.write("次の録音を優先: 変換結果をクリップボードと履歴へ保存")
                complete(nil)
                return
            }
            Inserter.insert(result.text, into: target, shouldPaste: {
                self.dictationQueue.mayAutoPaste(job) && self.state != .recording && !self.meeting.blocksRecording
            }, onPasteSent: { sentAt in
                onPasteSent?(sentAt)
            }) { error in complete(error?.localizedDescription) }
        }
        delivered.wait()
        return succeeded
    }

    private final class PreviewForCheck: LivePreviewTranscribing {
        let emit: (String) -> Void
        var cancelled = false
        var finishing = false

        init(_ emit: @escaping (String) -> Void) { self.emit = emit }
        func append(_ samples: [Float]) {}
        func finish(_ completion: ((Bool) -> Void)?) { finishing = true }
        func cancel() { cancelled = true }
    }

    static func runDictationRouteTests() -> Bool {
        var passed = true
        func check(_ name: String, _ good: Bool) {
            print((good ? "✅ " : "❌ ") + name)
            passed = passed && good
        }

        let previousLogSetting = Log.testSkipsFile
        let previousSettingsReadOnly = Self.settingsReadOnlyForChecks
        Self.settingsReadOnlyForChecks = true
        Log.testSkipsFile = true
        defer {
            Log.testSkipsFile = previousLogSetting
            Self.settingsReadOnlyForChecks = previousSettingsReadOnly
        }

        let fileManager = FileManager.default
        let folder = fileManager.temporaryDirectory
            .appendingPathComponent("voice-input-dictation-route-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            check("通常入力・やり直しのテスト用フォルダ", false)
            return false
        }
        defer { try? fileManager.removeItem(at: folder) }

        func makeSettings(learnTerms: Bool) -> Settings {
            var value = Settings()
            value.learnTerms = learnTerms
            value.aiProvider = .claude
            value.useScreenContext = false
            value.styleWordsPath = "/dev/null"
            value.startSound = ""
            value.stopSound = ""
            return value
        }

        func writeSampleWav(to url: URL) throws {
            let sampleRate = 16_000.0
            let audioSettings: [String: Any] = [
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
                settings: audioSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let frames = AVAudioFrameCount(sampleRate)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)!
            buffer.frameLength = frames
            guard let channel = buffer.floatChannelData?[0] else {
                throw NSError(domain: "VoiceInput.DictationRouteTests", code: 1)
            }
            for frame in 0..<Int(frames) { channel[frame] = 0.1 }
            try file.write(from: buffer)
        }

        func runCase(_ name: String, redo: Bool = false, learnTerms: Bool = true,
                     delivered: Bool = true, silent: Bool = false, previewFails: Bool = false, edit: Bool = false) {
            let audio = folder.appendingPathComponent("rec-\(UUID().uuidString).wav")
            do { try writeSampleWav(to: audio) }
            catch {
                check("\(name): テスト音声", false)
                return
            }

            let app = AppDelegate()
            app.meeting.suspendBackgroundRetry()
            app.recoveryFolder = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            app.ignoreRecoveryResolution = true
            app.settingsLoaderForCheck = { makeSettings(learnTerms: learnTerms) }
            var activePreview: PreviewForCheck?
            app.liveTranscriberForCheck = { emit in
                if previewFails { return LiveTranscriber(prepare: { _ in nil }, onText: emit) }
                let instance = PreviewForCheck(emit)
                activePreview = instance
                return instance
            }
            var recognitionCalls = 0
            app.recognitionForCheck = { _ in
                recognitionCalls += 1
                return Transcriber.Recognition(text: edit ? "差し替え認識の誤文です。" : "差し替え認識の文です。", method: .cli)
            }
            var pasted: [String] = []
            var timingMessages: [String] = []
            var requested: [String] = []
            var beforePaste = false
            var frontmostRequirement: Bool?
            let store = LearnedTermsStore(url: app.recoveryFolder.appendingPathComponent("learned-terms.json"))
            app.termLearning = TermLearning(store: store, polish: { _, text, _, _ in
                beforePaste = pasted.isEmpty
                requested.append(text)
                return text
            })
            app.pasteForCheck = { result, requireFrontmost, onPasteSent in
                pasted.append(result.text)
                frontmostRequirement = requireFrontmost
                if delivered { onPasteSent?(Date()) }
                return delivered
            }
            app.timingLogForCheck = { timingMessages.append($0) }

            if redo {
                let recoveryAudio = app.recoveryFolder.appendingPathComponent(audio.lastPathComponent)
                do {
                    try fileManager.createDirectory(at: app.recoveryFolder, withIntermediateDirectories: true)
                    try fileManager.moveItem(at: audio, to: recoveryAudio)
                } catch {
                    check("\(name): 復旧音声", false)
                    return
                }
                app.redoLatestRecording()
            } else {
                app.microphoneAuthorizedForCheck = true
                app.recorderStartForCheck = {}
                app.recordingForCheck = {
                    if !silent { Thread.sleep(forTimeInterval: 0.35) }
                    return Recorder.Recording(url: audio, duration: 1, peak: silent ? 0 : 0.1, rms: silent ? 0 : 0.05)
                }
                app.beginRecording()
                guard app.state == .recording else {
                    check("\(name): 録音開始", false)
                    return
                }
                check("通常録音中のメニューは「録音中」", app.headline?.title == "録音中")
                check("\(name): 文字がない間は状態だけの小窓", app.livePreviewPanel.isStatusOnly)
                activePreview?.emit("途中表示だけの文です。")
                check("\(name): 録音中の小窓", app.livePreviewPanel.isVisible &&
                      app.livePreviewPanel.displayedText == (previewFails ? "" : "途中表示だけの文です。"))
                if edit {
                    activePreview?.emit("差し替え認識の誤")
                    app.erasePreview()
                    check("Backspaceで小窓の末尾を削除", app.livePreviewPanel.displayedText == "差し替え認識の")
                    activePreview?.emit("差し替え認識の誤文です")
                    check("言い直しても削除済みの文字は出ない", app.livePreviewPanel.displayedText == "差し替え認識の文です")
                }
                // A silent fixture can finish while AppKit services events
                // during the click. Observe the queued state before releasing it.
                if silent { app.work.suspend() }
                app.livePreviewPanel.clickForTest(finish: true)
                check("\(name): 仕上げ中の小窓", app.livePreviewPanel.isVisible &&
                      (previewFails || activePreview?.finishing == true))
            }
            check("\(name): 認識中のメニューに録音の長さを表示",
                  app.headline?.title == "認識中（1秒の録音）")
            if silent && !redo { app.work.resume() }

            guard waitForWork(app) else {
                check("\(name): 録音処理が完了", false)
                return
            }
            app.termLearning.waitUntilIdle()
            if !redo {
                check("\(name): 小窓を閉じる", !app.livePreviewPanel.isVisible && app.livePreviewToken == nil)
                if !silent { check("\(name): 本認識の文字を貼る", pasted == ["差し替え認識の文です"]) }
            }

            check("\(name): 認識と貼り付けの回数", recognitionCalls == (silent ? 0 : 1)
                  && pasted.count == (silent ? 0 : 1))
            if !silent {
                check("\(name): 貼り付け先の条件を維持",
                      frontmostRequirement == redo && pasted.first?.isEmpty == false)
            }
            let expected = !redo && delivered && learnTerms && !silent ? pasted : []
            check("\(name): 学習の送信回数と本文", requested == expected && !beforePaste)
            if !redo && delivered && !silent {
                let elapsedText = timingMessages.first?
                    .components(separatedBy: " ").dropFirst().first?
                    .components(separatedBy: "秒").first
                check("停止処理の待ち時間を記録値に含める",
                      timingMessages.count == 1 && (Double(elapsedText ?? "") ?? 0) >= 0.30)
            }
        }

        func waitForWork(_ app: AppDelegate) -> Bool {
            var finished = false
            app.work.async { DispatchQueue.main.async { finished = true } }
            let deadline = Date().addingTimeInterval(5)
            while !finished && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            return finished
        }

        let app = AppDelegate()
        app.meeting.suspendBackgroundRetry()
        app.recoveryFolder = folder.appendingPathComponent("overlap-recovery", isDirectory: true)
        app.ignoreRecoveryResolution = true
        app.microphoneAuthorizedForCheck = true
        app.settingsLoaderForCheck = { makeSettings(learnTerms: false) }
        app.recorderStartForCheck = {}
        var previews: [PreviewForCheck] = []
        app.liveTranscriberForCheck = { emit in
            let preview = PreviewForCheck(emit)
            previews.append(preview)
            return preview
        }

        app.recordingForCheck = { nil }
        app.beginRecording()
        app.livePreviewPanel.clickForTest(finish: false)
        check("×で録音を取り消して待機に戻る", !app.livePreviewPanel.isVisible && app.state == .idle)
        app.beginRecording()
        app.endRecording()
        check("録音を取り消したら小窓を閉じる", !app.livePreviewPanel.isVisible && previews.last?.cancelled == true)

        app.beginRecording()
        app.recorder.onFailure?("録音プロセスの停止（テスト）")
        check("音声が届く前の録音失敗で小窓を閉じる", !app.livePreviewPanel.isVisible && previews.last?.cancelled == true)

        app.recorderStartForCheck = { throw CocoaError(.fileWriteUnknown) }
        app.beginRecording()
        check("録音開始に失敗したら小窓を閉じる", !app.livePreviewPanel.isVisible && previews.last?.cancelled == true)

        app.recorderStartForCheck = {}
        let firstAudio = folder.appendingPathComponent("overlap-first.wav")
        let secondAudio = folder.appendingPathComponent("overlap-second.wav")
        do {
            try writeSampleWav(to: firstAudio)
            try writeSampleWav(to: secondAudio)
            var audio = firstAudio
            app.recordingForCheck = { Recorder.Recording(url: audio, duration: 1, peak: 0.1, rms: 0.05) }
            let releaseFirst = DispatchSemaphore(value: 0)
            app.recognitionForCheck = { url in
                if url == firstAudio, releaseFirst.wait(timeout: .now() + 5) != .success { throw CocoaError(.fileReadUnknown) }
                return Transcriber.Recognition(text: "本認識の文です。", method: .cli)
            }
            app.pasteForCheck = { _, _, _ in true }
            app.beginRecording()
            let first = previews.last
            first?.emit("前の録音の文字")
            app.endRecording()
            audio = secondAudio
            app.beginRecording()
            let second = previews.last
            first?.emit("遅れて届いた前の録音の文字")
            check("前の録音の文字が次の小窓に出ない",
                  first?.cancelled == true && app.livePreviewPanel.displayedText.isEmpty)
            second?.emit("次の録音の文字")
            releaseFirst.signal()
            check("最初の仕上げが完了しても次の小窓が開いている",
                  waitForWork(app) && app.livePreviewPanel.isVisible && app.livePreviewPanel.displayedText == "次の録音の文字")
            app.endRecording()
            check("次の仕上げが完了すると小窓が閉じる",
                  waitForWork(app) && !app.livePreviewPanel.isVisible && second?.cancelled == true)
        } catch {
            check("続けて録音するテスト用の音声", false)
        }

        runCase("途中表示が終わる前の貼り付け成功")
        runCase("録音中の削除を最終入力にも反映", edit: true)
        runCase("途中表示の準備失敗時", previewFails: true)
        runCase("貼り付け失敗時", delivered: false)
        runCase("無音時", silent: true)
        runCase("前回の録音からやり直す", redo: true)
        runCase("自動の語がオフ", learnTerms: false)
        return passed
    }

}

// MARK: - 録音のやり直しと AI 接続
extension AppDelegate {
    private static let resolvedThroughKey = "recoveryResolvedThrough"
    private static let handledNamesKey = "recoveryHandledNames"

    /// 初回起動の時刻。これより前の録音はメニューに出さない。
    private var recoveryResolvedThrough: Date? { UserDefaults.standard.object(forKey: Self.resolvedThroughKey) as? Date }

    private func markRecordingsResolved(through date: Date) {
        if let current = recoveryResolvedThrough, current >= date { return }
        UserDefaults.standard.set(date, forKey: Self.resolvedThroughKey)
    }

    private var handledRecordings: Set<String> { Set(UserDefaults.standard.stringArray(forKey: Self.handledNamesKey) ?? []) }

    /// 1つの録音だけを扱い終えた印にする。ほかの録音の解決には影響させない。
    private func markRecordingHandled(_ name: String) {
        guard !ignoreRecoveryResolution else { return }
        var names = handledRecordings
        names.insert(name)
        UserDefaults.standard.set(Array(names), forKey: Self.handledNamesKey)
    }

    /// まだ解決していない録音のうち、いちばん新しいもの。
    private var latestRecovery: (url: URL, date: Date)? {
        UnresolvedRecording.latest(in: recoveryFolder, resolvedThrough: ignoreRecoveryResolution ? nil : recoveryResolvedThrough,
                                   handled: ignoreRecoveryResolution ? [] : handledRecordings)
    }

    private func recoveryTitle(_ recovery: (url: URL, date: Date)) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d HH:mm"
        return "前回の録音からやり直す（\(formatter.string(from: recovery.date))）"
    }

    private func addRecoveryMenu(to menu: NSMenu) -> Bool {
        guard let recovery = latestRecovery else { return false }
        menu.addItem(plainItem(recoveryTitle(recovery), #selector(redoLatestRecording), enabled: state == .idle))
        return true
    }

    private var shouldShowAIWarnings: Bool {
        let busy = meetingActivityForCheck?.isBusy ?? meeting.isBusy
        let status = meetingActivityForCheck?.status ?? meeting.status
        return busy || status.hasPrefix("要確認:")
    }

    private var activeMeetingAIProvider: AIProvider? {
        shouldShowAIWarnings ? settings.aiProvider : nil
    }

    private func refreshMeetingAILink() {
        let context = (meetingActivityForCheck?.state ?? meeting.state, shouldShowAIWarnings)
        // 録音中の経過通知では状態が変わらないので、認証確認は繰り返さない。
        if let lastMeetingAIContext, lastMeetingAIContext == context { return }
        lastMeetingAIContext = context
        if !shouldShowAIWarnings {
            polishStatus = nil
            aiPanel.close()
            loginPanelOpen = false
        }
        linkMonitor.checkNow()
    }

    private var meetingAIStatus: String? {
        guard shouldShowAIWarnings else { return nil }
        if let polishStatus { return polishStatus }
        if let notice = meetingAIConnectionNotice { return notice.detail }
        return linkMonitor.status == .connected ? "会議用AIに接続済み" : "会議用AIの接続を確認中"
    }

    /// 会議の議事録・校正に使うAIの接続を案内する。
    private var meetingAIConnectionNotice: (title: String, action: Selector, detail: String)? {
        guard shouldShowAIWarnings else { return nil }
        let status = linkMonitor.status
        switch status {
        case .down(.login(let tool, _, _)):
            return ("AIにログイン…", #selector(repairMeetingAILink),
                    "会議の議事録に使う \(tool) のログインが必要です。")
        case .down(.key(let provider)):
            return ("会議用AIのAPIキーを設定…", #selector(repairMeetingAILink),
                    "会議の議事録に使う \(provider.shortName) のAPIキーを確認してください。")
        case .blocked(let reason, _):
            return ("⚠️ 会議用AI: " + Self.shortLine(reason), #selector(showPreferences), reason)
        case .unknown, .connected:
            return nil
        }
    }

    @objc private func repairMeetingAILink() {
        guard shouldShowAIWarnings, let fix = linkMonitor.status.fix else { return }
        switch fix {
        case .login(let tool, let executable, let arguments):
            openLogin(tool: tool, executable: executable, arguments: arguments)
        case .key(let provider):
            showAIKeySettings(for: provider)
        }
    }

    private func showAIKeySettings(for provider: AIProvider) {
        if provider == .claude {
            showAPIKeySettings()
        } else {
            showOpenAIKeySettings()
        }
    }

    private func linkStatusChanged(to status: AILinkStatus) {
        defer { updateStatusIcon() }
        polishStatus = nil
        guard shouldShowAIWarnings, status == .connected, loginPanelOpen else { return }
        aiPanel.close()
        loginPanelOpen = false
    }

    private func beginManualJob(duration: TimeInterval?, destination: String?) -> Int {
        recoveryNoticePanel.close()
        dictationQueue.beginRecording()
        setLastError(nil)
        return enqueueDictation(duration: duration, destination: destination)
    }

    private func removeRecovered(_ name: String?, keepAudio: Bool) {
        guard let name else { return }
        if keepAudio { markRecordingHandled(name); return }
        try? FileManager.default.removeItem(at: recoveryFolder.appendingPathComponent(name))
    }

    @objc private func redoLatestRecording() {
        guard state == .idle, let recovery = latestRecovery else { NSSound.beep(); return }
        let target = NSWorkspace.shared.frontmostApplication
        let audio = try? AVAudioFile(forReading: recovery.url)
        let duration = audio.map { Double($0.length) / $0.fileFormat.sampleRate }
        let job = beginManualJob(duration: duration, destination: target?.localizedName)
        let settings = settingsLoaderForCheck?() ?? Settings.load()
        self.settings = settings
        let name = recovery.url.lastPathComponent
        work.async {
            let folder = settings.selectedClientFolder
            let client = folder.isEmpty ? nil : ClientDictionary.cached(folder: folder)
            if !folder.isEmpty {
                DispatchQueue.global(qos: .utility).async {
                    _ = ClientDictionary.prepare(folder: folder)
                }
            }
            let pipeline = DictationPipeline.production(settings: settings, client: client)
            switch pipeline.run(
                audio: recovery.url,
                recognize: self.recognitionForCheck ?? pipeline.recognize
            ) {
            case .noPaste(let reason, let noRetry, _, _):
                if noRetry { self.markRecordingHandled(name) }
                self.finish(nil, warning: reason, target: target, job: job)
            case .paste(let paste):
                guard self.finish(paste.formatted, warning: nil, target: target, job: job, requireFrontmost: true) else { return }
                self.removeRecovered(name, keepAudio: settings.keepAudioForDebug)
            }
        }
    }

    @objc private func reconnectAI() {
        guard shouldShowAIWarnings, state == .idle else { return }
        let provider = settings.aiProvider
        polishStatus = "会議用AIの接続を確認中（\(provider.shortName)）"
        aiPanel.show(message: "会議用AI（\(provider.shortName)）への接続を確認しています。", actions: [])
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = AIConnection.reconnect(provider: provider)
            DispatchQueue.main.async { self.present(outcome, provider: provider) }
        }
    }

    private func present(_ outcome: AIConnection.Outcome, provider: AIProvider) {
        guard shouldShowAIWarnings, provider == settings.aiProvider else { return }
        linkMonitor.reportReconnect(outcome, provider: provider)
        loginPanelOpen = false
        let close = AIStatusPanel.Action(title: "閉じる") { [weak self] in self?.aiPanel.close() }
        let again = AIStatusPanel.Action(title: SettingsWindowController.reconnectTitle) { [weak self] in self?.reconnectAI() }
        switch outcome {
        case .connected(let name):
            polishStatus = "会議用AIに接続済み（\(name)）"
            updateStatusIcon()
            aiPanel.show(message: "会議用AI（\(name)）に接続できました。", actions: [close])
        case .needsLogin(let tool, let executable, let arguments):
            polishStatus = "会議用AIには \(tool) のログインが必要です。"
            let login = AIStatusPanel.Action(title: "ターミナルで \(tool) にログイン") { [weak self] in
                self?.openLogin(tool: tool, executable: executable, arguments: arguments)
            }
            loginPanelOpen = true
            aiPanel.show(message: "会議用AIに接続するには、\(tool) にログインしてください。ターミナルでログインすると自動で接続を確認します。", actions: [login, again, close])
        case .needsKey(let keyProvider):
            polishStatus = "会議用AIのAPIキーを確認してください。"
            let setKey = AIStatusPanel.Action(title: "APIキーを設定…") { [weak self] in
                self?.aiPanel.close()
                self?.showAIKeySettings(for: keyProvider)
            }
            aiPanel.show(message: "会議用AIのAPIキーが未設定か無効です。キーを設定し、「\(SettingsWindowController.reconnectTitle)」を押してください。", actions: [setKey, again, close])
        case .failed(let reason):
            polishStatus = "会議用AIに接続できません（\(provider.shortName)）"
            aiPanel.show(message: "会議用AI（\(provider.shortName)）に接続できませんでした。\(reason)", actions: [again, close])
        }
    }

    private func openLogin(tool: String, executable: String, arguments: [String]) {
        guard shouldShowAIWarnings else { return }
        do {
            NSWorkspace.shared.open(try AIConnection.writeLoginScript(tool: tool, executable: executable, arguments: arguments))
            linkMonitor.noteLoginOpened()
            Log.write("\(tool) のログインをターミナルで開いた")
        } catch {
            aiPanel.show(message: "ターミナルを開けませんでした。\(error.localizedDescription)", actions: [])
        }
    }
}

extension AppDelegate {
    /// キーチェーンを読むので、自己テスト中は触らない（許可のダイアログを出さない）。
    private var googleDrive: MeetingGoogleDrive? { avoidKeychainForCheck ? nil : MeetingGoogleDrive.shared }

    private func meetingMenuItem() -> NSMenuItem {
        let root = NSMenuItem(title: "会議", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        if meeting.status != "会議モード・待機中" {
            submenu.addItem(plainItem(meeting.status, nil, enabled: false))
            submenu.addItem(.separator())
        }
        submenu.addItem(plainItem("最新の議事録を開く", #selector(openMeetingDocument), enabled: meeting.latestURL != nil))
        submenu.addItem(plainItem("議事録一覧を開く", #selector(openMeetingList), enabled: googleDrive?.folderURL != nil))
        submenu.addItem(.separator())
        submenu.addItem(plainItem("未保存の会議を再処理", #selector(retryMeeting), enabled: state == .idle && !meeting.isBusy && MeetingRecord.recent().contains { $0.status != "saved" }))
        submenu.addItem(plainItem("会議データを Finder で開く", #selector(openMeetingData)))
        submenu.addItem(.separator())
        submenu.addItem(plainItem(googleDrive?.isAuthenticated == true ? "Google連携を変更…" : "Googleドライブを連携…", #selector(connectMeetingGoogle), enabled: !meeting.isBusy && state == .idle))
        root.submenu = submenu
        return root
    }
    @objc private func connectMeetingGoogle() {
        guard state == .idle, !meeting.isBusy else { return }
        MeetingGoogleDrive.shared.connect { [weak self] result in
            switch result {
            case .success: self?.googleConnectionSucceeded()
            case .failure(let error):
                self?.setLastError(error.localizedDescription, googleFailureKind: (error as? MeetingGoogleDrive.Failure)?.kind)
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Google連携を完了できませんでした"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "閉じる")
                alert.runModal()
            }
            self?.updateStatusIcon()
        }
    }
    private func googleConnectionSucceeded() {
        setLastError(nil)
        meeting.clearConnectionWarning()
    }
    @objc private func diagnoseScreenContext() {
        guard Settings.load().useScreenContext else { return }
        let target = NSWorkspace.shared.frontmostApplication
        DispatchQueue.global(qos: .userInitiated).async {
            let context = ScreenContext.capture(app: target)
            Log.write("常駐画面診断 app=\(target?.bundleIdentifier ?? "unknown") chars=\(context?.focusedText.count ?? 0)（本文非保存）")
        }
    }
    @objc private func openMeetingList() { if let url = MeetingGoogleDrive.shared.folderURL { NSWorkspace.shared.open(url) } }
    @objc private func openMeetingDocument() { if let url = meeting.latestURL { NSWorkspace.shared.open(url) } }
    @objc private func openMeetingData() {
        try? FileManager.default.createDirectory(at: MeetingRecord.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.open(MeetingRecord.root)
    }
    @objc private func retryMeeting() { guard state == .idle else { return }; meeting.retryLatest() }
    @objc private func receiveSharedScreen(_ notification: Notification) {
        guard let code = notification.userInfo?["code"] as? String, let text = notification.userInfo?["text"] as? String,
              text.count <= 6000, let at = notification.userInfo?["at"] as? Double,
              Date().timeIntervalSince1970 - at >= 0, Date().timeIntervalSince1970 - at < 15 else { return }
        DispatchQueue.main.async {
            guard self.automaticMeetingCode == code, self.meeting.state == .recording else { return }
            self.meeting.observeSharedScreen(text: text, at: at)
            Log.write("Meet共有資料: OCR \(text.count)文字（本文非保存）")
        }
    }
    private func checkMeetBridge() {
        struct Signal: Decodable { let joined: Bool; let code: String; let timestamp: Double; let title: String?; let selfName: String?; let observations: [MeetingPresence]? }
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".voice-input/meet-bridge/state.json")
        let signal = (try? Data(contentsOf: path)).flatMap { try? JSONDecoder().decode(Signal.self, from: $0) }
        let active = signal.flatMap { value -> String? in
            let age = Date().timeIntervalSince1970 - value.timestamp
            return value.joined && age >= 0 && age < 12 && value.code.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: .regularExpression) != nil ? value.code : nil
        }
        if active != nil, active == automaticMeetingCode, let frames = signal?.observations { meeting.observeParticipants(frames) }
        if active != nil, active == automaticMeetingCode, let ownName = signal?.selfName, !ownName.isEmpty { meeting.setSelfDisplayName(ownName) }
        if let current = automaticMeetingCode,
           meetingContinuity.shouldStop(current: current, active: active, now: Date().timeIntervalSince1970) {
            if meeting.state == .recording { meeting.stop(); Log.write("Meet退出検知: 会議録音停止") }
            if meeting.state != .starting { automaticMeetingCode = nil }
            return
        }
        if active == nil { suppressedMeetingCode = nil }
        guard let code = active, code != suppressedMeetingCode, automaticMeetingCode == nil, state == .idle, !meeting.blocksRecording,
              let chrome = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.google.Chrome" }), MeetingRecognition.isAvailable else { return }
        automaticMeetingCode = code
        meetingContinuity.reset()
        setLastError(nil)
        Log.write("Meet参加検知: 会議録音開始")
        menuProgress.reset()
        meeting.begin(title: signal?.title ?? "", meetingCode: code, browserPID: chrome.processIdentifier, settings: Settings.load())
    }

    @objc private func toggleMeeting() {
        guard meeting.state == .recording else { return }
        suppressedMeetingCode = automaticMeetingCode
        automaticMeetingCode = nil
        meeting.stop()
    }
}

// MARK: - メニューの確認
extension AppDelegate {
    /// メニューと設定を実物で見るための起動。録音も通信もせず、3分で終わる。
    /// --menu-preview-normal はメニューを開き、--menu-preview-settings は設定を開く。
    private func startMenuPreview(_ kind: String) {
        meetWatchTimer?.invalidate()
        meeting.suspendBackgroundRetry()
        hotKeyRegistered = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if kind == "--menu-preview-settings" { self.showPreferences() } else { self.statusItem.button?.performClick(nil) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) { exit(0) }
    }

    static func runMenuLayoutTests() -> Bool {
        let previousSettingsReadOnly = Self.settingsReadOnlyForChecks
        Self.settingsReadOnlyForChecks = true
        defer { Self.settingsReadOnlyForChecks = previousSettingsReadOnly }
        var passed = true
        func check(_ name: String, _ good: Bool) { print((good ? "PASS: " : "FAIL: ") + name); passed = passed && good }
        let googleAuthFailure = "Googleの認証更新に失敗しました。VoiceInputのメニューからGoogleドライブへ再接続してください。"
        let refreshFailure = MeetingGoogleDrive.Failure(message: googleAuthFailure, kind: .needsReconnect)
        check("Google認証更新の Failure はGoogle連携へ進む", Self.reconnectAction(for: refreshFailure.kind) == #selector(connectMeetingGoogle))
        let unrelatedFailure = MeetingGoogleDrive.Failure(message: "音声入力の変換に失敗しました")
        check("関係ない Failure はコピー扱いのまま", Self.reconnectAction(for: unrelatedFailure.kind) == nil)
        check("Google再連携は録音中に無効", !Self.canReconnectGoogle(state: .recording, meetingBusy: false))
        check("Google再連携は会議処理中に無効", !Self.canReconnectGoogle(state: .idle, meetingBusy: true))
        check("Google再連携は待機中だけ有効", Self.canReconnectGoogle(state: .idle, meetingBusy: false))
        let genericGoogleFailure = MeetingGoogleDrive.Failure(message: "Google接続エラー（HTTP 500）。APIの有効化を確認してください。")
        check("一般的なGoogle接続エラーは誤って再接続扱いにしない", Self.reconnectAction(for: genericGoogleFailure.kind) == nil)
        let browserFailure = MeetingGoogleDrive.Failure(message: "Google認証画面を開けませんでした。Chromeを起動して、もう一度Google連携を押してください。", kind: .needsReconnect)
        check("実際のChrome起動失敗文言は再接続へ進む", Self.reconnectAction(for: browserFailure.kind) == #selector(connectMeetingGoogle))
        let reconnectFailures = [
            MeetingGoogleDrive.Failure(message: "Googleドライブに再接続して保存先を確認してください。", kind: .needsReconnect),
            MeetingGoogleDrive.Failure(message: "Googleから継続接続の許可を取得できませんでした。再接続してください。", kind: .needsReconnect),
            MeetingGoogleDrive.Failure(message: "Google接続の待ち時間が終了しました。メニューから再接続できます。", kind: .needsReconnect),
            MeetingGoogleDrive.Failure(message: "Google認証用のブラウザーを開けませんでした。Chromeを起動して再接続してください。", kind: .needsReconnect),
        ]
        check("再接続が必要な各 Google Failure は型で連携へ進む", reconnectFailures.allSatisfy { Self.reconnectAction(for: $0.kind) == #selector(connectMeetingGoogle) })
        let busyStatus = Self.meetingStatusHeadline("要確認: Googleの認証更新に失敗しました", failureKind: .needsReconnect, busyReason: "会議データの処理中は再連携できません")
        check("会議処理中のGoogle status行は無効で理由を表示", busyStatus.action == nil && !busyStatus.enabled && busyStatus.detail == "会議データの処理中は再連携できません")
        let app = AppDelegate()
        app.meeting.suspendBackgroundRetry()
        app.avoidKeychainForCheck = true
        app.hotKeyRegistered = true
        app.setLastError(googleAuthFailure, googleFailureKind: .needsReconnect)
        check("Google認証失敗の行は再連携ツールチップ", app.headline?.action == #selector(connectMeetingGoogle) && app.headline?.detail == "クリックで再連携の画面を開きます")
        app.state = .recording
        check("録音中表示は維持しGoogle警告の理由を添える", app.headline?.title == "録音中" && app.headline?.enabled == false && app.headline?.detail == "録音中は再連携できません")
        app.state = .idle
        app.setLastError("音声入力の変換に失敗しました")
        check("関係ないエラー行は従来どおりコピー", app.headline?.action == #selector(copyLastError))
        app.setLastError(nil)
        app.setLastError(googleAuthFailure, googleFailureKind: .needsReconnect)
        app.googleConnectionSucceeded()
        check("Google連携成功で通知と認証切れ状態を消す", app.lastError == nil && app.lastErrorGoogleFailureKind == nil)
        func titles() -> (top: [String], all: [String]) {
            let menu = NSMenu()
            app.menuNeedsUpdate(menu)
            let top = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
            let inner = menu.items.compactMap(\.submenu).flatMap(\.items).filter { !$0.isSeparatorItem }.map(\.title)
            return (top, top + inner)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voice-input-recovery-menu-\(UUID().uuidString)")
        app.recoveryFolder = folder
        app.ignoreRecoveryResolution = true
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = folder.appendingPathComponent("unpolished-legacy.json")
        let contents = Data(#"{"text":"旧版で保存した補正前の文章です。"}"#.utf8)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try contents.write(to: legacy)
        } catch {
            check("復旧メニューのテスト用ファイルを作成", false)
            return false
        }
        let normal = titles()
        check("普段のメニューは10項目以内", normal.top.count <= 10)
        check("普段のメニューに主要な操作がある", ["録音を始める", "履歴", "会議", "設定…", "音声入力を終了"].allSatisfy(normal.top.contains))
        check("旧入力モードと補正の復旧操作を出さない",
              ["通常モード", "高速入力モード", SettingsWindowController.reconnectTitle, "AI補正をやり直す", "未補正のまま貼り付け"].allSatisfy { !normal.all.contains($0) })
        check("普段のメニューに内部の情報を出さない", !normal.all.contains { $0.hasPrefix("画面参照") || $0.hasPrefix("顧客") || $0.hasPrefix("仕上げ:") || $0.contains("⌥Space") })
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        check("録音の項目に ⌥Space を出す", menu.items.first { $0.title == "録音を始める" }?.keyEquivalent == " ")

        app.settings.aiProvider = .claude
        let login = AIConnection.Outcome.needsLogin(tool: "Claude Code", executable: "/bin/false", arguments: ["auth", "login"])
        var linkError: Error? = Polisher.PolishError.maxLoginRequired
        var lightChecks = 0
        let monitor = AILinkMonitor(activeProvider: { [weak app] in app?.activeMeetingAIProvider }, light: { _ in
            lightChecks += 1
            if let linkError { throw linkError }
        }, probe: { _ in }, inline: true)
        app.linkMonitor = monitor
        app.refreshMeetingAILink()
        check("会議の待機中はAIを監視しない", app.activeMeetingAIProvider == nil && lightChecks == 0)

        app.meetingActivityForCheck = (.recording, true, "会議を録音中")
        app.refreshMeetingAILink()
        app.menuNeedsUpdate(menu)
        check("会議録音中のAI切断をメニューとアイコン用の案内に表示",
              menu.items.first?.title == "AIにログイン…"
                  && menu.items.first?.action == #selector(repairMeetingAILink)
                  && app.meetingAIStatus?.contains("会議の議事録") == true)
        app.refreshMeetingAILink()
        app.refreshMeetingAILink()
        check("会議の経過通知でAI認証確認を繰り返さない", lightChecks == 1)

        app.meetingActivityForCheck = (.finishing, true, "議事録を処理中")
        app.refreshMeetingAILink()
        check("会議処理中も警告を表示し、状態が変わった時にAIを確認",
              titles().top.contains("AIにログイン…") && lightChecks == 2)
        app.meetingActivityForCheck = (.idle, false, "要確認: 議事録を作成できませんでした")
        app.refreshMeetingAILink()
        check("会議の要確認ではAI切断の警告と再接続を表示",
              titles().top.contains("AIにログイン…") && app.meetingAIStatus != nil
                  && app.activeMeetingAIProvider == .claude)

        app.meetingActivityForCheck = nil
        // 切断が監視側に残っている瞬間にも、待機中の表示を抑える。
        check("会議の待機中はAI未接続でもメニューと設定に警告を出さない",
              monitor.status.fix != nil && !titles().top.contains("AIにログイン…")
                  && app.meetingAIConnectionNotice == nil && app.meetingAIStatus == nil)
        let windowsBefore = NSApplication.shared.windows.count
        app.present(login, provider: .claude)
        check("待機中にAI認証結果が届いても小窓を出さない",
              NSApplication.shared.windows.count == windowsBefore && !app.loginPanelOpen)
        app.state = .recording
        check("通常の録音中は会議用AIの警告を出さない", !titles().top.contains("AIにログイン…"))
        app.state = .idle
        app.refreshMeetingAILink()
        check("会議が待機中に戻るとAI監視の状態を解除", monitor.tracker.provider == nil && monitor.status == .unknown)

        app.meetingActivityForCheck = (.idle, false, "要確認: 議事録を作成できませんでした")
        app.refreshMeetingAILink()
        monitor.reportReconnect(.connected("Claude"), provider: .claude)
        check("会議用AIへの接続が戻るとログイン案内を消す",
              !titles().top.contains("AIにログイン…") && app.meetingAIConnectionNotice == nil)

        monitor.reportReconnect(.needsKey(.claude), provider: .claude)
        app.menuNeedsUpdate(menu)
        check("会議用AIのキー設定を案内する",
              menu.items.first?.title == "会議用AIのAPIキーを設定…"
                  && menu.items.first?.action == #selector(repairMeetingAILink))

        linkError = Polisher.PolishError.codexMissing
        monitor.checkNow()
        app.menuNeedsUpdate(menu)
        check("会議用AIの準備不足は理由と設定を案内する",
              menu.items.first?.toolTip?.contains("Codex CLI") == true
                  && menu.items.first?.action == #selector(showPreferences)
                  && !titles().top.contains("AIにログイン…"))
        monitor.reportPolish(Polisher.PolishError.usageLimit, provider: .claude)
        check("会議の要確認ではAIの利用上限を表示", titles().top.first?.hasPrefix("⚠️ 会議用AI: ") == true
              && app.meetingAIConnectionNotice?.detail == monitor.status.blockedMessage
              && monitor.status.blockedMessage != nil)
        app.meetingActivityForCheck = nil
        check("会議の待機中はAIの利用上限や準備不足を表示しない",
              app.meetingAIConnectionNotice == nil && app.meetingAIStatus == nil)
        check("旧補正ファイルだけでは復旧の項目を出さない", !normal.top.contains { $0.hasPrefix("前回の録音からやり直す") })
        let wav = folder.appendingPathComponent("rec-recovery.wav")
        do {
            try SpeechSegments.wav(Array(repeating: 0.1, count: 16_000)).write(to: wav)
        } catch {
            check("復旧メニューのテスト用録音を作成", false)
            return false
        }
        check("前回の録音からやり直す項目を出す", titles().top.contains { $0.hasPrefix("前回の録音からやり直す") })
        check("復旧メニューで旧補正ファイルの中身が保持される", (try? Data(contentsOf: legacy)) == contents)
        app.pendingDraft = "変換の途中の文"
        check("履歴の先頭に無い文字起こしは履歴から取れる", titles().all.contains("直前の文字起こし結果をコピー"))
        app.rememberTranscript("変換の途中の文")
        check("履歴と同じなら直前のコピーを重ねない", !titles().all.contains("直前の文字起こし結果をコピー"))
        return passed
    }

}
