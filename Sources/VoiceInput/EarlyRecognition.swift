import AVFoundation
import Foundation

struct EarlyKey: Equatable {
    let language: String
    let prompt: String
    let model: String
}

/// All mutable recording state belongs to queue. Neither HTTP nor the
/// post-stop wait runs on that queue or on the capture thread.
final class EarlyRecognition {
    typealias Send = (Data, EarlyKey, String, String, Bool) -> String?
    private final class Job {
        let id = UUID().uuidString
        let done = DispatchGroup()
        let prefix: Data
        var text: String?
        init(_ prefix: Data) {
            self.prefix = prefix
            done.enter()
        }
    }
    let session = UUID().uuidString
    private let queue = DispatchQueue(label: "voice.early")
    private let send: Send
    private let cancelJob: (String) -> Void
    private var key: EarlyKey?
    private var stopped: Bool
    private var audio = Data()
    private var current: Job?
    private var window: Job?
    private let inference = DispatchQueue(label: "voice.early.inference", qos: .userInitiated)
    private var scanned = 0
    private var lastVoice = 0
    private var lastAttempt = -16000
    private var windows = 0
    private var lastWindowCheck = 0
    private(set) var reason = "切れ目なし"

    init(key: EarlyKey? = nil, meeting: Bool = false,
         send: @escaping Send = ResidentTranscriber.early,
         cancel: @escaping (String) -> Void = ResidentTranscriber.cancelEarly) {
        self.key = key
        stopped = meeting
        self.send = send
        cancelJob = cancel
    }

    func configure(_ value: EarlyKey) {
        queue.async { self.key = value; self.schedule() }
    }

    static func quantize(_ v: Float) -> Int16 {
        Int16(clamping: Int((max(-1, min(1, v)) * 32768).rounded(.toNearestOrEven)))
    }

    static func pcm(_ samples: [Float]) -> Data {
        samples.map(quantize).withUnsafeBytes { Data($0) }
    }

    static func read(_ url: URL) throws -> Data {
        let wav = try Data(contentsOf: url, options: .mappedIfSafe)
        let invalid = ResidentTranscriber.ResidentError.response
        guard wav.count >= 44, wav.starts(with: "RIFF".utf8), wav[8..<12].elementsEqual("WAVE".utf8)
        else { throw invalid }
        func word(_ i: Int) -> Int {
            wav.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self))) }
        }
        var offset = 12
        var valid = false
        while offset + 8 <= wav.count {
            let tag = wav[offset..<offset+4]
            let size = word(offset+4)
            offset += 8
            guard size <= wav.count - offset else { throw invalid }
            if tag.elementsEqual("fmt ".utf8) {
                valid = size >= 16 && word(offset) == 0x10001 && word(offset+4) == 16000
                    && word(offset+12) == 0x100002
            } else if tag.elementsEqual("data".utf8) {
                guard valid, size > 0, size <= 64000000, size % 2 == 0 else { throw invalid }
                return wav.subdata(in: offset..<offset+size)
            }
            offset += size + size%2
        }
        throw invalid
    }

    // Inspect short blocks so a soft syllable isn't averaged over a long pause.
    private static func audible(_ bytes: Data.SubSequence) -> Bool {
        bytes.withUnsafeBytes { raw in
            var sum = 0.0
            for i in stride(from: 0, to: raw.count, by: 2) {
                let x = Double(raw.loadUnaligned(fromByteOffset: i, as: Int16.self)) / 32768
                if abs(x) >= 0.01 { return true }
                sum += x * x
            }
            return sum > Double(raw.count / 2) * 0.002 * 0.002
        }
    }

    func append(_ samples: [Float]) {
        queue.async {
            guard !self.stopped else { return }
            self.audio.append(Self.pcm(samples))
            if self.audio.count > 63999000 { self.discard(); self.stopped = true; return }
            while self.scanned + 640 <= self.audio.count {
                let end = self.scanned + 640
                if Self.audible(self.audio[self.scanned..<end]) {
                    self.lastVoice = end
                    if self.current != nil {
                        self.reason = "発話再開"
                        self.discard()
                    }
                }
                self.scanned = end
            }
            self.schedule()
        }
    }

    private func schedule() {
        guard !stopped, let key, lastVoice > 0 else { return }
        guard current == nil else { return }
        if window?.done.wait(timeout: .now()) == .success { window = nil }
        // Include the right-hand context of the last STFT frame. A full window
        // may still be running when the speaker pauses. Queue the exact prefix
        // behind it, without losing that pause or cancelling the stable window.
        let complete = max(0, audio.count - 640) / 960000
        let pause = scanned - lastVoice >= 9600 && scanned - lastAttempt >= 32000
        // Recheck completed windows during long speech. A louder syllable
        // may have shifted Whisper's global mel floor since the last pass.
        let refresh = complete > 0 && scanned - lastWindowCheck >= 6 * 32000
        let full = !pause && (complete > windows || refresh) && window == nil
        guard full || pause else { return }
        let job = Job(audio)
        if full {
            windows = complete
            lastWindowCheck = scanned
            window = job
        } else {
            lastAttempt = scanned
            current = job
        }
        inference.async { [send, session] in
            job.text = send(job.prefix, key, session, job.id, full)
            job.done.leave()
        }
    }

    private func discard() {
        if let job = current, job.done.wait(timeout: .now()) != .success { cancelJob(job.id) }
        current = nil
    }

    private func discardWindow() {
        if let window, window.done.wait(timeout: .now()) != .success { cancelJob(window.id) }
        window = nil
    }

    func cancel() {
        queue.sync { stopped = true; discard(); discardWindow(); audio = Data() }
    }

    func finish(_ data: Data, key expected: EarlyKey) -> String? {
        let candidate: Job? = queue.sync {
            stopped = true
            audio = Data()
            guard let job = current else {
                if windows > 0 { reason = "30秒窓のみ" }
                if let window, key == expected, data.starts(with: window.prefix) {
                    // The final request uses the same serial server. Let the
                    // matching decode finish there; never paste partial text.
                    reason = "30秒窓を継続"
                } else {
                    discardWindow()
                }
                return nil
            }
            guard key == expected, data.starts(with: job.prefix) else {
                reason = "音声または設定変更"
                discardWindow()
                discard()
                return nil
            }
            for i in stride(from: job.prefix.count, to: data.count, by: 640) {
                if Self.audible(data[i..<min(i+640, data.count)]) {
                    reason = "末尾に発話"
                    discardWindow()
                    discard()
                    return nil
                }
            }
            current = nil
            return job
        }
        guard let job = candidate else { return nil }
        // Each HTTP request already has a deadline. A second, shorter
        // deadline here would discard valid work and rerun the entire file
        // when an occupied GPU needs longer than 30 s.
        job.done.wait()
        guard let text = job.text else { reason = "先行失敗"; return nil }
        reason = "一致"
        return text
    }
}
