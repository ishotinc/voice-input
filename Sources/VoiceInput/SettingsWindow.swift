import AppKit

/// 設定ウィンドウが表示する今の値。AppDelegate が組み立てる。
struct SettingsSnapshot {
    var idle: Bool
    var useScreenContext: Bool
    var livePreview: Bool = true
    var contextStatus: String
    var hasClientFolder: Bool
    var provider: AIProvider
    var providerTitles: [String]
    var aiStatus: String?
    var claudeKeyTitle: String
    var openAIKeyTitle: String
    var clientFolder: String
    var clientStatus: String
    var meetingStatus: String
    var googleTitle: String
    var googleEnabled: Bool
    var modelTitle: String
    var learnTerms: Bool = true
    var syncTextReplacements: Bool = true
    var learnedTitle: String = "自動で足した語…"
}

/// 設定ウィンドウから頼む操作。中身は AppDelegate の既存の処理を呼ぶ。
enum SettingsCommand {
    case toggleScreenContext, toggleLivePreview, registerName, openTerms, showPermissions, revealApp, openLog
    case selectProvider(AIProvider), reconnectAI, setClaudeKey, setOpenAIKey, showJev
    case chooseClientFolder, clearClientFolder
    case connectGoogle, openMeetingData
    case toggleLearnTerms, showLearnedTerms, toggleTextReplacements
    case openModelHelp
}

/// メニューバーのアプリには「ファイル」メニューが無いので、⌘W をここで受ける。
private final class SettingsNSWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class SettingsPane: NSViewController {
    private let content: NSView
    init(title: String, content: NSView) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func loadView() { view = content }
}

/// ⌘, で開く設定。チェックと選択はその場で保存する（適用ボタンは置かない）。
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private final class Handler: NSObject {
        let run: (Any?) -> Void
        init(_ run: @escaping (Any?) -> Void) { self.run = run }
        @objc func fire(_ sender: Any?) { run(sender) }
    }

    private static let paneSize = NSSize(width: 580, height: 360)
    static let reconnectTitle = "会議用AIに再接続"

    private let snapshot: () -> SettingsSnapshot
    private let perform: (SettingsCommand) -> Void
    private var handlers: [Handler] = []
    private var refreshers: [(SettingsSnapshot) -> Void] = []
    private var timer: Timer?

    init(snapshot: @escaping () -> SettingsSnapshot, perform: @escaping (SettingsCommand) -> Void) {
        self.snapshot = snapshot
        self.perform = perform
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        let window = SettingsNSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        for (title, symbol, rows) in [("一般", "gearshape", generalRows()), ("AI", "sparkles", aiRows()),
                                      ("顧客資料", "folder", clientRows()), ("会議", "person.2", meetingRows())] {
            let item = NSTabViewItem(viewController: SettingsPane(title: title, content: pane(rows)))
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            tabs.addTabViewItem(item)
        }
        window.setContentSize(Self.paneSize)
        window.center()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show() {
        refresh()
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        // 再接続・Google連携・辞書の準備は裏で終わるので、開いているあいだだけ表示を追う。
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        let now = snapshot()
        refreshers.forEach { $0(now) }
    }

    private func run(_ command: SettingsCommand) {
        perform(command)
        refresh()
    }

    // MARK: - タブの中身

    private func generalRows() -> [[NSView]] {
        let model = NSTextField(labelWithString: "")
        model.textColor = .secondaryLabelColor
        refreshers.append { model.stringValue = $0.modelTitle }
        return [
            [caption("音声認識モデル"), row(model, button("入れ方を開く…", .openModelHelp))],
            [caption("入力画面"), checkbox("入力画面を参考にする（端末内）", .toggleScreenContext, on: \.useScreenContext, enabled: \.idle)],
            [caption(""), value(\.contextStatus)],
            [caption("音声入力"), checkbox("話している途中に文字を出す", .toggleLivePreview, on: \.livePreview, enabled: \.idle)],
            [caption("言葉"), row(button("用語辞書を開く", .openTerms), button("人名の読みを登録…", .registerName, enabled: { $0.idle && $0.hasClientFolder }))],
            [caption("自動の語"),
             row(checkbox("貼り付け後にAIで語を確認し辞書に追加", .toggleLearnTerms, on: \.learnTerms, enabled: \.idle),
                 button(titled: \.learnedTitle, .showLearnedTerms))],
            [caption(""), secondaryLabel("認識した文章を選んだAIに送ります。貼った文章は変わりません。",
                                         fontSize: NSFont.smallSystemFontSize)],
            [caption("ユーザ辞書"), checkbox("英字の語を Mac のユーザ辞書へ写す（週1回・システム設定を自動で操作）", .toggleTextReplacements, on: \.syncTextReplacements, enabled: \.idle)],
            [caption("権限"), button("権限を確認…", .showPermissions)],
            [caption("アプリ"), row(button("Finder で表示", .revealApp), button("ログを開く", .openLog))],
        ]
    }

    private func aiRows() -> [[NSView]] {
        let statusCaption = caption("接続状態")
        let status = secondaryLabel("")
        let reconnect = button(Self.reconnectTitle, .reconnectAI, enabled: \.idle)
        refreshers.append { snapshot in
            let visible = snapshot.aiStatus != nil
            status.stringValue = snapshot.aiStatus ?? ""
            statusCaption.isHidden = !visible
            status.isHidden = !visible
            reconnect.isHidden = !visible
        }
        return [
            [caption("接続先"), providerPopup()],
            [caption(""), secondaryLabel("会議の議事録と、自動の語の確認にだけ使います。\n音声入力の貼り付けには使いません。")],
            [statusCaption, status],
            [caption(""), reconnect],
            [caption("APIキー"), row(button(titled: \.claudeKeyTitle, .setClaudeKey, enabled: \.idle), button(titled: \.openAIKeyTitle, .setOpenAIKey, enabled: \.idle))],
            [caption("Jev"), button("会議用のJevの設定…", .showJev)],
        ]
    }

    private func clientRows() -> [[NSView]] {
        [
            [caption("フォルダ"), value(\.clientFolder, truncatesMiddle: true)],
            [caption("状態"), value(\.clientStatus)],
            [caption(""), row(button("顧客資料フォルダを選ぶ…", .chooseClientFolder, enabled: \.idle),
                              button("選択を解除", .clearClientFolder, enabled: { $0.idle && $0.hasClientFolder }))],
        ]
    }

    private func meetingRows() -> [[NSView]] {
        [
            [caption("状態"), value(\.meetingStatus)],
            [caption("Google"), button(titled: \.googleTitle, .connectGoogle, enabled: \.googleEnabled)],
            [caption("会議データ"), button("Finder で開く", .openMeetingData)],
        ]
    }

    // MARK: - 部品

    private func pane(_ rows: [[NSView]]) -> NSView {
        let grid = NSGridView(views: rows)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 12
        grid.columnSpacing = 10
        let container = NSView(frame: NSRect(origin: .zero, size: Self.paneSize))
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: Self.paneSize.width),
            container.heightAnchor.constraint(equalToConstant: Self.paneSize.height),
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24),
            grid.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -24),
        ])
        return container
    }

    private func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text.isEmpty ? "" : text + ":")
        label.alignment = .right
        return label
    }

    private func row(_ views: NSView...) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.spacing = 8
        return stack
    }

    private func secondaryLabel(_ text: String, fontSize: CGFloat = NSFont.systemFontSize) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: fontSize)
        label.textColor = .secondaryLabelColor
        label.preferredMaxLayoutWidth = 400
        label.widthAnchor.constraint(equalToConstant: 400).isActive = true
        return label
    }

    private func value(_ text: KeyPath<SettingsSnapshot, String>, truncatesMiddle: Bool = false) -> NSTextField {
        let label = secondaryLabel("")
        if truncatesMiddle {
            label.maximumNumberOfLines = 1
            label.cell?.lineBreakMode = .byTruncatingMiddle
        }
        refreshers.append { label.stringValue = $0[keyPath: text]; label.toolTip = truncatesMiddle ? $0[keyPath: text] : nil }
        return label
    }

    private func handler(_ run: @escaping (Any?) -> Void) -> Handler {
        let handler = Handler(run)
        handlers.append(handler)
        return handler
    }

    private func button(_ title: String, _ command: SettingsCommand, enabled: ((SettingsSnapshot) -> Bool)? = nil) -> NSButton {
        let target = handler { [weak self] _ in self?.run(command) }
        let button = NSButton(title: title, target: target, action: #selector(Handler.fire(_:)))
        button.bezelStyle = .rounded
        if let enabled { refreshers.append { button.isEnabled = enabled($0) } }
        return button
    }

    private func button(titled title: KeyPath<SettingsSnapshot, String>, _ command: SettingsCommand, enabled: ((SettingsSnapshot) -> Bool)? = nil) -> NSButton {
        let view = button("", command, enabled: enabled)
        refreshers.append { view.title = $0[keyPath: title] }
        return view
    }

    private func checkbox(_ title: String, _ command: SettingsCommand, on: KeyPath<SettingsSnapshot, Bool>, enabled: ((SettingsSnapshot) -> Bool)? = nil) -> NSButton {
        let target = handler { [weak self] _ in self?.run(command) }
        let box = NSButton(checkboxWithTitle: title, target: target, action: #selector(Handler.fire(_:)))
        refreshers.append { box.state = $0[keyPath: on] ? .on : .off; if let enabled { box.isEnabled = enabled($0) } }
        return box
    }

    private func providerPopup() -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        let target = handler { [weak self] sender in
            guard let index = (sender as? NSPopUpButton)?.indexOfSelectedItem, AIProvider.allCases.indices.contains(index) else { return }
            self?.run(.selectProvider(AIProvider.allCases[index]))
        }
        popup.target = target
        popup.action = #selector(Handler.fire(_:))
        refreshers.append { now in
            if popup.itemTitles != now.providerTitles {
                popup.removeAllItems()
                popup.addItems(withTitles: now.providerTitles)
            }
            if let index = AIProvider.allCases.firstIndex(of: now.provider), popup.indexOfSelectedItem != index { popup.selectItem(at: index) }
            popup.isEnabled = now.idle
        }
        return popup
    }

    private static func sampleSnapshot() -> SettingsSnapshot {
        SettingsSnapshot(
            idle: true, useScreenContext: true, contextStatus: "端末内のみ・128文字を取得",
            hasClientFolder: true, provider: .codexCLI,
            providerTitles: AIProvider.allCases.map(\.menuTitle),
            aiStatus: "会議の議事録に使う Codex のログインが必要です。",
            claudeKeyTitle: "Claude APIキーを設定…", openAIKeyTitle: "OpenAI APIキーを設定…",
            clientFolder: "~/Documents/company/clients/very-long-client-folder-name/documents/minutes",
            clientStatus: "顧客辞書: 準備済み", meetingStatus: "会議モード・待機中", googleTitle: "Googleドライブを連携…",
            googleEnabled: true, modelTitle: DictationModelState.largeV3.title, learnedTitle: "自動で足した語（200件）…")
    }

    /// 見た目の確認用。架空の値で各タブの中身を PNG に書き出す（キーチェーンも画面も使わない）。
    static func renderSample(to folder: URL) -> Bool {
        let sample = sampleSnapshot()
        let controller = SettingsWindowController(snapshot: { sample }, perform: { _ in })
        guard let tabs = controller.window?.contentViewController as? NSTabViewController else { return false }
        var saved = true
        for (index, item) in tabs.tabViewItems.enumerated() {
            tabs.selectedTabViewItemIndex = index
            guard let view = item.viewController?.view else { return false }
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = folder.appendingPathComponent("settings-\(index)-\(item.label).png")
            saved = saved && (rep.representation(using: .png, properties: [:]).map { (try? $0.write(to: url)) != nil } ?? false)
        }
        return saved
    }
}

extension SettingsWindowController {
    static func runSelfTests() -> Bool {
        _ = NSApplication.shared
        var sample = sampleSnapshot()
        var toggledLearning = false
        var openedModelHelp = false
        let controller = SettingsWindowController(snapshot: { sample }) { command in
            if case .toggleLearnTerms = command {
                sample.learnTerms.toggle()
                toggledLearning = true
            }
            if case .openModelHelp = command { openedModelHelp = true }
        }
        guard let tabs = controller.window?.contentViewController as? NSTabViewController,
              tabs.tabViewItems.count == 4,
              let general = tabs.tabViewItems[0].viewController?.view,
              let ai = tabs.tabViewItems[1].viewController?.view else {
            print("FAIL: 設定の4タブを開く")
            return false
        }

        func descendants(of view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }

        let generalViews = descendants(of: general)
        let generalLabels = generalViews.compactMap { ($0 as? NSTextField)?.stringValue }
        let generalButtons = generalViews.compactMap { $0 as? NSButton }
        let learning = generalButtons.first { $0.title == "貼り付け後にAIで語を確認し辞書に追加" }
        learning?.performClick(nil)
        generalButtons.first { $0.title == "入れ方を開く…" }?.performClick(nil)
        let modelPassed = generalLabels.contains("音声認識モデル:")
            && generalLabels.contains("large-v3（正確さ優先）") && openedModelHelp
        let generalPassed = generalLabels.contains("認識した文章を選んだAIに送ります。貼った文章は変わりません。")
            && generalLabels.contains("端末内のみ・128文字を取得")
            && !generalButtons.contains { $0.title.contains("文体") }
            && toggledLearning && learning?.state == .off

        let contextIndex = generalViews.firstIndex { ($0 as? NSTextField)?.stringValue == "端末内のみ・128文字を取得" }
        let previewIndex = generalViews.firstIndex { ($0 as? NSButton)?.title == "話している途中に文字を出す" }
        let previewPassed = contextIndex.flatMap { context in previewIndex.map { context < $0 } } == true

        tabs.selectedTabViewItemIndex = 1
        let aiViews = descendants(of: ai)
        let aiLabels = aiViews.compactMap { ($0 as? NSTextField)?.stringValue }
        let aiButtons = aiViews.compactMap { $0 as? NSButton }
        let reconnect = aiButtons.first { $0.title == "会議用AIに再接続" }
        let reconnectVisible = reconnect?.isHidden == false
        sample.aiStatus = nil
        controller.refresh()
        let aiPassed = aiLabels.contains("会議の議事録と、自動の語の確認にだけ使います。\n音声入力の貼り付けには使いません。")
            && aiButtons.contains { $0.title == "会議用のJevの設定…" }
            && !aiButtons.contains { $0.title.contains("画面の参考情報") }
            && reconnectVisible && reconnect?.isHidden == true

        print("\(generalPassed ? "PASS" : "FAIL"): 一般タブで自動の語の送信と画面参照の範囲を案内し、切り替えられる")
        print("\(modelPassed ? "PASS" : "FAIL"): 一般タブで音声認識モデルを表示し、入れ方を開ける")
        print("\(aiPassed ? "PASS" : "FAIL"): AIタブで用途を案内し、会議用の操作を表示する")
        print("\(previewPassed ? "PASS" : "FAIL"): 画面参照の状態の後に途中表示の設定を置く")
        return generalPassed && modelPassed && aiPassed && previewPassed
    }
}
