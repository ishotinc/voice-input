import AppKit

/// メニューバーの中だけで、録音の長さと認識にかかった時間を知らせる。
final class MenuProgress {
    struct Recognition {
        let duration: TimeInterval?
        var destination: String
        let started: Date

        var headline: String {
            guard let duration, duration.isFinite, duration > 0 else { return "認識中" }
            let seconds = max(1, Int(duration.rounded()))
            return "認識中（\(seconds)秒の録音）"
        }

        func display(now: Date = Date()) -> Display {
            let elapsed = max(0, Int(now.timeIntervalSince(started)))
            let title = "\(headline) \(elapsed)秒経過"
            let symbol = elapsed % 2 == 0 ? "hourglass.tophalf.filled" : "hourglass.bottomhalf.filled"
            return Display(symbol: symbol, title: title, tooltip: "\(title)\n入力先: \(destination)")
        }
    }

    struct Display {
        let symbol: String
        let title: String
        let tooltip: String
    }

    var onChange: (() -> Void)?
    private(set) var recognition: Recognition?
    private var timer: Timer?

    func begin(_ recognition: Recognition) {
        reset()
        self.recognition = recognition
        onChange?()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.onChange?() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        recognition = nil
    }

    deinit { reset() }

    static func selfTest() -> Bool {
        let windowsBefore = NSApplication.shared.windows.count
        let progress = MenuProgress()
        let started = Date()
        var updates = 0
        progress.onChange = { updates += 1 }
        progress.begin(Recognition(duration: 17.4, destination: "テスト", started: started))
        let display = progress.recognition?.display(now: started.addingTimeInterval(3))
        progress.reset()
        return updates == 1
            && display?.title == "認識中（17秒の録音） 3秒経過"
            && display?.tooltip == "認識中（17秒の録音） 3秒経過\n入力先: テスト"
            && display?.symbol == "hourglass.bottomhalf.filled"
            && progress.recognition == nil
            && NSApplication.shared.windows.count == windowsBefore
    }
}
