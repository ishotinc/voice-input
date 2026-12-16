import Foundation

enum SpeechSegmentsTests {
    static func run() -> Bool {
        let wav = SpeechSegments.wav([0, 0.5, -0.5])
        let header = Data("RIFF".utf8) + Data([42, 0, 0, 0])
            + Data("WAVEfmt ".utf8) + Data([16, 0, 0, 0, 1, 0, 1, 0, 128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0])
            + Data("data".utf8) + Data([6, 0, 0, 0])
        let passed = wav == header + Data([0, 0, 255, 63, 1, 192])
        print(passed ? "PASS: 会議テスト用WAVは16kHz・モノラル・16bit PCM" : "FAIL: 会議テスト用WAVの形式")
        return passed
    }
}
