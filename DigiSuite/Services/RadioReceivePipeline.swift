import Foundation

struct RadioReceiveOutput: Sendable {
    let events: [ReceiveEvent]
    let spectrumRows: [SpectrumRow]
}

/// Serializes mode decoding and shared spectrum analysis away from the UI and audio callback.
final class RadioReceivePipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "radio.receive.pipeline", qos: .userInitiated)
    private var decoder: ReceiveModem = FT8Decoder()
    private let spectrum = SpectrumAnalyzer(sampleRate: 12_000, transformSize: 256,
                                            hopSize: 3_072, hopsPerLine: 4)

    func setMode(_ mode: RadioModeID) {
        queue.sync {
            guard decoder.mode != mode else { return }
            decoder = Self.makeDecoder(mode)
        }
    }

    private static func makeDecoder(_ mode: RadioModeID) -> ReceiveModem {
        switch mode {
        case .robot36: return SSTVDecoder()
        case .ft8: return FT8Decoder()
        case .rtty: return SSTVDecoder() // not yet implemented
        }
    }

    func process(_ chunk: AudioChunk) -> RadioReceiveOutput {
        queue.sync {
            RadioReceiveOutput(events: decoder.consume(chunk), spectrumRows: spectrum.append(chunk.samples))
        }
    }

    func reset() -> [ReceiveEvent] {
        queue.sync {
            let events = decoder.reset()
            spectrum.reset()
            return events
        }
    }
}
