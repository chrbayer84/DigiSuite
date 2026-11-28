import Foundation

// SSTV transmitter and encoder for every mode the reference implementation supports.
//
// The tone plan is ported from the reference implementation's Multi-Mode Decoder
// (src/renderer/lib/mmd/sstvEncoder.js): the VIS code, then each line's sync,
// porches, separators and pixel scans, with phase carried on between tones.
// BSD-3-Clause. The file keeps its historical name.

struct SSTVTransmitter: TransmitModem, Sendable {
    let sstvMode: SSTVMode
    let mode: RadioModeID = .robot36

    func encode(_ payload: Data, sampleRate: Double, amplitude: Float) throws -> [Float] {
        SSTVEncoder.encode(mode: sstvMode, rgba: payload, sampleRate: sampleRate, amplitude: amplitude)
    }
}

enum SSTVEncoder {
    static let black = 1500.0
    static let white = 2300.0
    static let syncTone = 1200.0
    static let porchTone = 1500.0
    static let leader = 1900.0
    static let visSeconds = 0.300 + 0.010 + 0.300 + 0.030 * 10
    static let rampSeconds = 0.005
    static let tailSeconds = 0.2

    /// Encodes an RGBA image at the mode's size as phase-continuous mono audio.
    static func encode(mode: SSTVMode, rgba: Data, sampleRate: Double, amplitude: Float = 0.35) -> [Float] {
        let expected = mode.width * mode.height * 4
        guard rgba.count >= expected, sampleRate > 0 else { return [] }
        let pixels = [UInt8](rgba.prefix(expected))
        var output: [Float] = []
        output.reserveCapacity(Int(sampleRate * estimatedSeconds(mode)))
        var phase = 0.0
        var elapsed = 0.0

        func tone(_ frequency: Double, _ duration: Double) {
            let endTime = elapsed + duration
            let endSample = Int((endTime * sampleRate).rounded())
            let step = 2 * .pi * frequency / sampleRate
            while output.count < endSample {
                phase += step
                if phase >= 2 * .pi { phase.formTruncatingRemainder(dividingBy: 2 * .pi) }
                output.append(amplitude * Float(sin(phase)))
            }
            elapsed = endTime
        }

        // VIS: leader, break, leader, start bit, seven LSB-first data bits, even
        // parity, stop bit.
        tone(leader, 0.300); tone(syncTone, 0.010); tone(leader, 0.300); tone(syncTone, 0.030)
        var parity = 0
        for bit in 0..<7 {
            let one = (mode.vis & (1 << bit)) != 0
            if one { parity += 1 }
            tone(one ? 1100 : 1300, 0.030)
        }
        tone(parity.isMultiple(of: 2) ? 1300 : 1100, 0.030)
        tone(syncTone, 0.030)

        let w = mode.width
        let h = mode.height
        func component(_ x: Int, _ y: Int, _ channel: Int) -> Double { Double(pixels[(y * w + x) * 4 + channel]) }
        func luma(_ x: Int, _ y: Int) -> Double {
            0.299 * component(x, y, 0) + 0.587 * component(x, y, 1) + 0.114 * component(x, y, 2)
        }
        func levelTone(_ value: Double) -> Double { black + min(255, max(0, value)) * (white - black) / 255 }
        func scan(_ duration: Double, _ values: [Double]) {
            let each = duration / Double(values.count)
            for value in values { tone(levelTone(value), each) }
        }
        func channelRow(_ y: Int, _ channel: Int) -> [Double] { (0..<w).map { component($0, y, channel) } }
        func lumaRow(_ y: Int) -> [Double] { (0..<w).map { luma($0, y) } }
        // R-Y (channel 0) or B-Y (channel 2) of a row, or of two rows averaged.
        func diffRow(_ channel: Int, _ y0: Int, _ y1: Int) -> [Double] {
            let denominator = channel == 0 ? 1.402 : 1.772
            return (0..<w).map { x in
                let d = (component(x, y0, channel) - luma(x, y0) + component(x, y1, channel) - luma(x, y1)) / 2
                return 128 + d / denominator
            }
        }

        switch mode.kind {
        case .martin:
            for y in 0..<h {
                tone(syncTone, mode.sync)
                tone(porchTone, mode.porch)
                for channel in [1, 2, 0] {
                    scan(mode.scan, channelRow(y, channel))
                    tone(porchTone, mode.sep)
                }
            }
        case .scottie:
            tone(syncTone, mode.lead)
            for y in 0..<h {
                tone(porchTone, mode.sep); scan(mode.scan, channelRow(y, 1))
                tone(porchTone, mode.sep); scan(mode.scan, channelRow(y, 2))
                tone(syncTone, mode.sync); tone(porchTone, mode.porch); scan(mode.scan, channelRow(y, 0))
            }
        case .r36:
            for y in 0..<h {
                let even = y.isMultiple(of: 2)
                let pair = even ? y : y - 1
                tone(syncTone, mode.sync)
                tone(porchTone, mode.porch)
                scan(mode.scan, lumaRow(y))
                tone(even ? 1500 : 2300, mode.sep)
                tone(leader, mode.porch2)
                scan(mode.scan2, diffRow(even ? 0 : 2, pair, min(h - 1, pair + 1)))
            }
        case .r72:
            for y in 0..<h {
                tone(syncTone, mode.sync)
                tone(porchTone, mode.porch)
                scan(mode.scan, lumaRow(y))
                tone(1500, mode.sep); tone(leader, mode.porch2); scan(mode.scan2, diffRow(0, y, y))
                tone(2300, mode.sep); tone(leader, mode.porch2); scan(mode.scan2, diffRow(2, y, y))
            }
        case .pd:
            var y = 0
            while y < h {
                let y1 = min(h - 1, y + 1)
                tone(syncTone, mode.sync)
                tone(porchTone, mode.porch)
                scan(mode.scan, lumaRow(y))
                scan(mode.scan, diffRow(0, y, y1))
                scan(mode.scan, diffRow(2, y, y1))
                scan(mode.scan, lumaRow(y1))
                y += 2
            }
        }

        let ramp = Int(sampleRate * rampSeconds)
        for index in 0..<min(ramp, output.count) { output[index] *= Float(index) / Float(max(1, ramp)) }
        let tailStart = output.count
        output.append(contentsOf: repeatElement(0, count: Int(sampleRate * tailSeconds)))
        if tailStart > ramp {
            for index in 0..<ramp { output[tailStart - 1 - index] *= Float(index) / Float(max(1, ramp)) }
        }
        return output
    }

    /// Nominal duration of a picture in seconds (for buffer reservation only).
    static func estimatedSeconds(_ mode: SSTVMode) -> Double {
        visSeconds + mode.lead + mode.line * Double(mode.lines) + tailSeconds + 0.5
    }
}
