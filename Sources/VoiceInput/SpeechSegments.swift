import Foundation

/// 会議の音声テストに使う 16kHz・モノラル PCM の WAV を組み立てる。
enum SpeechSegments {
    static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        text("RIFF")
        number(UInt32(36 + samples.count * 2))
        text("WAVEfmt ")
        number(UInt32(16))
        number(UInt16(1))
        number(UInt16(1))
        number(UInt32(16000))
        number(UInt32(32000))
        number(UInt16(2))
        number(UInt16(16))
        text("data")
        number(UInt32(samples.count * 2))
        for sample in samples { number(Int16(max(-32768, min(32767, Double(sample) * 32767)))) }
        return data
    }
}
