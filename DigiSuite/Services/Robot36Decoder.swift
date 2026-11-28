import Foundation

// SSTV mode catalog and receive decoder.
//
// The geometry is ported from the reference implementation's Multi-Mode Decoder
// (src/renderer/lib/mmd/sstvWorker.js), itself from JL Barber N7CXI's
// "Proposal for SSTV Mode Specifications" and the VIS code table. BSD-3-Clause.
// The file keeps its historical name; it now decodes every mode the reference implementation does
// (Martin 1/2, Scottie 1/2/DX, Robot 36/72, PD 90/120/180) and detects the mode
// from the VIS code.

enum SSTVFamily: Hashable, Sendable {
    case gbr      // Martin, Scottie: green, blue, red channels every line
    case yuv      // Robot 72: luminance, R-Y, B-Y every line
    case r36      // Robot 36: luminance, then R-Y/B-Y alternating per line, two rows
    case pd       // PD: two rows a line (Y1, R-Y, B-Y, Y2)
}

enum SSTVKind: Hashable, Sendable {
    case martin, scottie, r36, r72, pd
}

struct SSTVChannel: Hashable, Sendable {
    let start: Double   // seconds from the start of the line
    let length: Double  // seconds
}

struct SSTVMode: Identifiable, Hashable, Sendable {
    let vis: Int
    let name: String
    let family: SSTVFamily
    let kind: SSTVKind
    let width: Int
    let height: Int
    let line: Double      // seconds a line lasts (a PD line holds two rows)
    let sync: Double      // sync pulse length (s)
    let syncEnd: Double   // end of the sync pulse, from the line start (s)
    let lead: Double      // lead sync pulse before the first line (Scottie)
    let channels: [SSTVChannel]
    // Encoding geometry (unused fields are 0).
    let porch: Double
    let sep: Double
    let scan: Double
    let porch2: Double
    let scan2: Double
    let pixel: Double

    var id: Int { vis }
    var lines: Int { family == .pd ? height / 2 : height }

    static let all: [SSTVMode] = [
        martin(0x2c, "Martin 1", 146.432e-3),
        martin(0x28, "Martin 2", 73.216e-3),
        scottie(0x3c, "Scottie 1", 138.24e-3),
        scottie(0x38, "Scottie 2", 88.064e-3),
        scottie(0x4c, "Scottie DX", 345.6e-3),
        makeRobot36(0x08),
        makeRobot72(0x0c),
        pd(0x63, "PD 90", 0.532e-3, 320, 256),
        pd(0x5f, "PD 120", 0.19e-3, 640, 496),
        pd(0x60, "PD 180", 0.286e-3, 640, 496)
    ]

    static let robot36 = all.first { $0.name == "Robot 36" }!

    static func named(_ name: String) -> SSTVMode? { all.first { $0.name == name } }
    static func forVIS(_ vis: Int) -> SSTVMode? { all.first { $0.vis == vis } }

    private static func martin(_ vis: Int, _ name: String, _ scan: Double) -> SSTVMode {
        let sync = 4.862e-3, porch = 0.572e-3, sep = 0.572e-3
        let g = sync + porch
        let b = g + scan + sep
        let r = b + scan + sep
        return SSTVMode(vis: vis, name: name, family: .gbr, kind: .martin,
                        width: 320, height: 256, line: r + scan + sep,
                        sync: sync, syncEnd: sync, lead: 0,
                        channels: [.init(start: g, length: scan), .init(start: b, length: scan), .init(start: r, length: scan)],
                        porch: porch, sep: sep, scan: scan, porch2: 0, scan2: 0, pixel: 0)
    }

    private static func scottie(_ vis: Int, _ name: String, _ scan: Double) -> SSTVMode {
        let sync = 9e-3, porch = 1.5e-3, sep = 1.5e-3
        let g = sep
        let b = g + scan + sep
        let r = b + scan + sync + porch
        return SSTVMode(vis: vis, name: name, family: .gbr, kind: .scottie,
                        width: 320, height: 256, line: r + scan,
                        sync: sync, syncEnd: b + scan + sync, lead: sync,
                        channels: [.init(start: g, length: scan), .init(start: b, length: scan), .init(start: r, length: scan)],
                        porch: porch, sep: sep, scan: scan, porch2: 0, scan2: 0, pixel: 0)
    }

    private static func makeRobot36(_ vis: Int) -> SSTVMode {
        SSTVMode(vis: vis, name: "Robot 36", family: .r36, kind: .r36,
                 width: 320, height: 240, line: 150e-3,
                 sync: 9e-3, syncEnd: 9e-3, lead: 0,
                 channels: [.init(start: 12e-3, length: 88e-3), .init(start: 106e-3, length: 44e-3)],
                 porch: 3e-3, sep: 4.5e-3, scan: 88e-3, porch2: 1.5e-3, scan2: 44e-3, pixel: 0)
    }

    private static func makeRobot72(_ vis: Int) -> SSTVMode {
        SSTVMode(vis: vis, name: "Robot 72", family: .yuv, kind: .r72,
                 width: 320, height: 240, line: 300e-3,
                 sync: 9e-3, syncEnd: 9e-3, lead: 0,
                 channels: [.init(start: 12e-3, length: 138e-3), .init(start: 156e-3, length: 69e-3), .init(start: 231e-3, length: 69e-3)],
                 porch: 3e-3, sep: 4.5e-3, scan: 138e-3, porch2: 1.5e-3, scan2: 69e-3, pixel: 0)
    }

    private static func pd(_ vis: Int, _ name: String, _ pixel: Double, _ width: Int, _ height: Int) -> SSTVMode {
        let sync = 20e-3, porch = 2.08e-3, scan = pixel * Double(width)
        let y1 = sync + porch
        return SSTVMode(vis: vis, name: name, family: .pd, kind: .pd,
                        width: width, height: height, line: y1 + 4 * scan,
                        sync: sync, syncEnd: sync, lead: 0,
                        channels: [.init(start: y1, length: scan), .init(start: y1 + scan, length: scan),
                                   .init(start: y1 + 2 * scan, length: scan), .init(start: y1 + 3 * scan, length: scan)],
                        porch: porch, sep: 0, scan: scan, porch2: 0, scan2: 0, pixel: pixel)
    }
}

/// SSTV receive modem. Input is mono 12 kHz audio. The VIS code selects the mode,
/// which is then decoded at its own line geometry.
final class SSTVDecoder: ReceiveModem {
    let mode: RadioModeID = .robot36
    private let sampleRate = 12_000
    private let samplesPerFrame = 12 // frequency observations every millisecond
    private let sampleRingSize = 32_768
    // Frames are 1 ms apart. The longest mode (PD 180, ~187 s) needs its whole
    // picture retained so the final redraw can re-read every line.
    private let frameRingSize = 250_000
    private let fftLength = 256
    private let analysisLength = 70
    private let bins = Array(3...73) // 140.6 ... 3421.9 Hz at 46.875 Hz/bin
    private let window: [Float]
    private let cosTable: [[Float]]
    private let sinTable: [[Float]]
    private let syncWindow: [Float]
    private let syncCosTable: [[Float]]
    private let syncSinTable: [[Float]]

    private var sampleRing: [Float]
    private var frequencyRing: [Float]
    private var syncFrequencyRing: [Float]
    private var totalSamples: Int64 = 0
    private var frameCount: Int64 = 0
    private var searchedThrough: Int64 = -1

    // Picture state
    private var pictureID: UUID?
    private var pictureMode = SSTVMode.robot36
    private var pictureStartFrame: Int64 = 0
    private var decodedLines = 0
    private var senderOffset: Float = 0
    private var pictureStartedAt = Date.now
    private var clockIntercept: Double = 0
    private var clockPeriod: Double = 150
    private var linePoints: [(line: Double, start: Double, weight: Double)] = []
    private var image = [UInt8]()
    private var luma = [Float]()
    private var uDiff = [Float]()  // B-Y, 128 neutral
    private var vDiff = [Float]()  // R-Y, 128 neutral
    private var latestStatus: ModemStatus = .listening

    init() {
        let analysisLength = self.analysisLength
        let fftLength = self.fftLength
        let bins = self.bins
        window = (0..<analysisLength).map {
            Float(0.5 - 0.5 * cos(2 * .pi * (Double($0) + 0.5) / Double(analysisLength)))
        }
        cosTable = bins.map { bin in
            (0..<analysisLength).map { n in Float(cos(2 * .pi * Double(bin * n) / Double(fftLength / 2))) }
        }
        sinTable = bins.map { bin in
            (0..<analysisLength).map { n in Float(sin(2 * .pi * Double(bin * n) / Double(fftLength / 2))) }
        }
        syncWindow = (0..<36).map {
            Float(0.5 - 0.5 * cos(2 * .pi * (Double($0) + 0.5) / 36))
        }
        syncCosTable = bins.map { bin in
            (0..<36).map { n in Float(cos(2 * .pi * Double(bin) * Double(n) / Double(fftLength))) }
        }
        syncSinTable = bins.map { bin in
            (0..<36).map { n in Float(sin(2 * .pi * Double(bin) * Double(n) / Double(fftLength))) }
        }
        sampleRing = [Float](repeating: 0, count: sampleRingSize)
        frequencyRing = [Float](repeating: 0, count: frameRingSize)
        syncFrequencyRing = [Float](repeating: 0, count: frameRingSize)
    }

    func reset() -> [ReceiveEvent] {
        let events = flushPartialPicture()
        totalSamples = 0
        frameCount = 0
        searchedThrough = -1
        pictureID = nil
        pictureMode = .robot36
        pictureStartFrame = 0
        pictureStartedAt = .now
        decodedLines = 0
        senderOffset = 0
        clockIntercept = 0
        clockPeriod = 150
        linePoints.removeAll(keepingCapacity: true)
        image = []
        luma = []
        uDiff = []
        vDiff = []
        latestStatus = .listening
        return events
    }

    /// Emits the current picture as a finished-but-incomplete record so partial
    /// reception is never lost on stop, clear, or route change.
    private func flushPartialPicture() -> [ReceiveEvent] {
        guard pictureID != nil, decodedLines > 0 else { return [] }
        let picture = RadioPicture(mode: .robot36, startedAt: pictureStartedAt,
                                   width: pictureMode.width, height: pictureMode.height,
                                   rgba: Data(image), complete: false,
                                   frequencyOffsetHz: Int(senderOffset.rounded()))
        return [.pictureFinished(picture)]
    }

    func consume(_ chunk: AudioChunk) -> [ReceiveEvent] {
        guard chunk.sampleRate == Double(sampleRate) else {
            return [.status(.error("SSTV decoder requires 12 kHz mono audio; got \(Int(chunk.sampleRate)) Hz."))]
        }
        var events: [ReceiveEvent] = []
        for sample in chunk.samples {
            sampleRing[Int(totalSamples % Int64(sampleRingSize))] = sample
            totalSamples += 1
            if totalSamples >= Int64(analysisLength * 2), totalSamples % Int64(samplesPerFrame) == 0 {
                let center = totalSamples - Int64(analysisLength)
                let value = estimateTone(center: center)
                let frameIndex = center / Int64(samplesPerFrame)
                frequencyRing[Int(frameIndex % Int64(frameRingSize))] = value
                syncFrequencyRing[Int(frameIndex % Int64(frameRingSize))] = estimateSyncTone(center: center)
                frameCount = max(frameCount, frameIndex + 1)
                if pictureID == nil, let vis = findVIS(endingAt: frameIndex) {
                    beginPicture(mode: vis.mode, visStart: vis.start, shift: vis.shift, events: &events)
                }
                if pictureID != nil {
                    decodeReadyLines(through: frameIndex, events: &events)
                }
            }
        }
        if events.isEmpty, latestStatus == .listening {
            events.append(.status(.listening))
        }
        return events
    }

    private func estimateTone(center: Int64) -> Float {
        let first = center - Int64(analysisLength)
        var bestPower: Float = 0
        var bestFrequency: Float = 0
        var peakIndex = 0
        var powers = [Float](repeating: 0, count: bins.count)
        for (binIndex, bin) in bins.enumerated() {
            var real: Float = 0
            var imaginary: Float = 0
            for n in 0..<analysisLength {
                let sampleIndex = first + Int64(n * 2)
                let sample = sampleRing[Int((sampleIndex + Int64(sampleRingSize)) % Int64(sampleRingSize))] * window[n]
                real += sample * cosTable[binIndex][n]
                imaginary += sample * sinTable[binIndex][n]
            }
            let power = real * real + imaginary * imaginary
            powers[binIndex] = power
            if power > bestPower {
                bestPower = power
                bestFrequency = Float(bin) * Float(sampleRate) / Float(fftLength)
                peakIndex = binIndex
            }
        }
        if peakIndex > 0 && peakIndex + 1 < powers.count {
            let left = log(max(powers[peakIndex - 1], 1e-20))
            let middle = log(max(powers[peakIndex], 1e-20))
            let right = log(max(powers[peakIndex + 1], 1e-20))
            let denominator = 2 * (2 * middle - left - right)
            if denominator > 0 {
                let delta = max(-0.5, min(0.5, (right - left) / denominator))
                bestFrequency += delta * Float(sampleRate) / Float(fftLength)
            }
        }
        return bestPower > 1e-8 ? bestFrequency : 0
    }

    private func estimateSyncTone(center: Int64) -> Float {
        let first = center - 18
        var powers = [Float](repeating: 0, count: bins.count)
        var bestPower: Float = 0
        var bestFrequency: Float = 0
        var peakIndex = 0
        for binIndex in bins.indices {
            var real: Float = 0
            var imaginary: Float = 0
            for n in 0..<36 {
                let sampleIndex = first + Int64(n)
                let ringIndex = Int((sampleIndex + Int64(sampleRingSize)) % Int64(sampleRingSize))
                let sample = sampleRing[ringIndex] * syncWindow[n]
                real += sample * syncCosTable[binIndex][n]
                imaginary += sample * syncSinTable[binIndex][n]
            }
            let power = real * real + imaginary * imaginary
            powers[binIndex] = power
            if power > bestPower {
                bestPower = power
                bestFrequency = Float(bins[binIndex]) * Float(sampleRate) / Float(fftLength)
                peakIndex = binIndex
            }
        }
        if peakIndex > 0 && peakIndex + 1 < powers.count {
            let left = log(max(powers[peakIndex - 1], 1e-20))
            let middle = log(max(powers[peakIndex], 1e-20))
            let right = log(max(powers[peakIndex + 1], 1e-20))
            let denominator = 2 * (2 * middle - left - right)
            if denominator > 0 {
                let delta = max(-0.5, min(0.5, (right - left) / denominator))
                bestFrequency += delta * Float(sampleRate) / Float(fftLength)
            }
        }
        return bestPower > 1e-8 ? bestFrequency : 0
    }

    private func frequency(at frame: Int64) -> Float {
        guard frame >= 0, frameCount > 0 else { return 0 }
        let clamped = min(frame, frameCount - 1)
        guard frameCount - clamped < Int64(frameRingSize) else { return 0 }
        return frequencyRing[Int(clamped % Int64(frameRingSize))]
    }

    private func syncFrequency(at frame: Int64) -> Float {
        guard frame >= 0, frameCount > 0 else { return 0 }
        let clamped = min(frame, frameCount - 1)
        guard frameCount - clamped < Int64(frameRingSize) else { return 0 }
        return syncFrequencyRing[Int(clamped % Int64(frameRingSize))]
    }

    private func medianFrequency(from start: Int64, to end: Int64, stride: Int64 = 5) -> Float {
        guard end > start else { return 0 }
        var values: [Float] = []
        var index = start
        while index < end {
            let value = frequency(at: index)
            if value > 0 { values.append(value) }
            index += stride
        }
        guard !values.isEmpty else { return 0 }
        values.sort()
        return values[values.count / 2]
    }

    private func medianSyncFrequency(from start: Int64, to end: Int64, stride: Int64 = 1) -> Float {
        guard end > start else { return 0 }
        var values: [Float] = []
        var index = start
        while index < end {
            let value = syncFrequency(at: index)
            if value > 0 { values.append(value) }
            index += stride
        }
        guard !values.isEmpty else { return 0 }
        values.sort()
        return values[values.count / 2]
    }

    /// Detect a VIS code and the mode it names. Every mode the reference implementation supports is
    /// accepted, so the receiver auto-detects the submode.
    private func findVIS(endingAt frame: Int64) -> (mode: SSTVMode, start: Int64, shift: Float)? {
        let candidate = frame - 300
        guard candidate > searchedThrough, candidate >= 300 else { return nil }
        searchedThrough = candidate
        let leader = medianFrequency(from: candidate - 250, to: candidate - 30)
        guard leader > 0 else { return nil }
        let shift = leader - 1900
        guard abs(shift) <= 1000 else { return nil }
        guard abs(medianFrequency(from: candidate - 610, to: candidate - 320) - shift - 1900) < 100,
              abs(medianSyncFrequency(from: candidate - 310, to: candidate - 300) - shift - 1200) < 120,
              abs(medianFrequency(from: candidate - 295, to: candidate - 30) - shift - 1900) < 100 else { return nil }
        func tone(_ from: Int64, _ to: Int64, _ expected: Float) -> Bool {
            abs(medianFrequency(from: candidate + from, to: candidate + to) - shift - expected) < 100
        }
        guard tone(0, 30, 1200), tone(270, 300, 1200) else { return nil }
        var code = 0
        var ones = 0
        for bit in 0..<8 {
            let observed = medianFrequency(from: candidate + Int64(30 + bit * 30), to: candidate + Int64(60 + bit * 30)) - shift
            let oneError = abs(observed - 1100)
            let zeroError = abs(observed - 1300)
            guard min(oneError, zeroError) < 100 else { return nil }
            let one = oneError < zeroError
            if one { ones += 1 }
            if bit < 7 && one { code |= 1 << bit }
        }
        guard ones.isMultiple(of: 2), let mode = SSTVMode.forVIS(code) else { return nil }
        return (mode, candidate, shift)
    }

    private func beginPicture(mode: SSTVMode, visStart: Int64, shift: Float, events: inout [ReceiveEvent]) {
        let id = UUID()
        pictureID = id
        pictureMode = mode
        pictureStartFrame = visStart + 300 + Int64((mode.lead * 1000).rounded())
        senderOffset = shift
        pictureStartedAt = .now
        decodedLines = 0
        clockIntercept = Double(pictureStartFrame)
        clockPeriod = mode.line * 1000
        linePoints.removeAll(keepingCapacity: true)
        let count = mode.width * mode.height
        image = [UInt8](repeating: 0, count: count * 4)
        luma = [Float](repeating: 0, count: count)
        uDiff = [Float](repeating: 128, count: count)
        vDiff = [Float](repeating: 128, count: count)
        latestStatus = .receiving(mode: mode.name, line: 0, totalLines: mode.lines)
        events.append(.pictureStarted(id: id, title: mode.name, width: mode.width, height: mode.height,
                                      offsetHz: Int(shift.rounded())))
        events.append(.status(latestStatus))
    }

    private func decodeReadyLines(through frame: Int64, events: inout [ReceiveEvent]) {
        guard let id = pictureID else { return }
        let mode = pictureMode
        let nominal = mode.line * 1000
        while decodedLines < mode.lines {
            let estimate = lineStart(for: decodedLines)
            // Wait until the whole line's audio has been heard so no pixel reads a
            // sample that has not arrived yet.
            guard frame >= Int64((estimate + nominal).rounded(.down)) + 18 else { break }

            let scale = clockPeriod / nominal
            let expectedSyncEnd = estimate + mode.syncEnd * 1000 * scale
            var start = estimate
            if let found = findSyncEnd(expectedSyncEnd: expectedSyncEnd, mode: mode) {
                let syncStart = found.end - mode.syncEnd * 1000 * scale
                linePoints.append((line: Double(decodedLines), start: syncStart, weight: found.clarity))
                fitClock(mode: mode)
                start = syncStart
            }

            decodeLine(decodedLines, start: start, mode: mode)
            let paint = rowsToPaint(line: decodedLines, mode: mode)
            if paint.count > 0 {
                paintRows(paint.first, paint.first + paint.count, width: mode.width)
                let lower = paint.first * mode.width * 4
                let upper = (paint.first + paint.count) * mode.width * 4
                events.append(.pictureRows(id: id, from: paint.first, count: paint.count, rgba: Data(image[lower..<upper])))
            }
            decodedLines += 1
            latestStatus = .receiving(mode: mode.name, line: decodedLines, totalLines: mode.lines)
            if decodedLines.isMultiple(of: 12) { events.append(.status(latestStatus)) }
        }
        if decodedLines == mode.lines {
            redrawPicture(mode: mode)
            let picture = RadioPicture(mode: .robot36, startedAt: pictureStartedAt,
                                       width: mode.width, height: mode.height,
                                       rgba: Data(image), complete: true,
                                       frequencyOffsetHz: Int(senderOffset.rounded()))
            events.append(.pictureFinished(picture))
            events.append(.status(.complete("\(mode.name) picture complete")))
            pictureID = nil
            latestStatus = .listening
        }
    }

    /// The start of line `line`, in milliseconds, by the fitted clock.
    private func lineStart(for line: Int) -> Double {
        if linePoints.isEmpty {
            return Double(pictureStartFrame) + Double(line) * (pictureMode.line * 1000)
        }
        return clockIntercept + clockPeriod * Double(line)
    }

    /// Fits the line clock to the measured sync pulses (the reference implementation's sstvFit): the
    /// nominal period until three points, then a weighted least squares with the
    /// points far off the fit dropped, and the rate kept within 0.6% of nominal.
    private func fitClock(mode: SSTVMode) {
        guard !linePoints.isEmpty else { return }
        var points = linePoints
        let nominal = mode.line * 1000
        for _ in 0..<3 {
            let a: Double
            let b: Double
            if points.count < 3 {
                b = nominal
                a = points.reduce(0.0) { $0 + ($1.start - b * $1.line) } / Double(points.count)
            } else {
                var sw = 0.0, sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
                for p in points {
                    sw += p.weight
                    sx += p.weight * p.line
                    sy += p.weight * p.start
                    sxx += p.weight * p.line * p.line
                    sxy += p.weight * p.line * p.start
                }
                let den = sw * sxx - sx * sx
                var slope = den > 0 ? (sw * sxy - sx * sy) / den : nominal
                slope = max(nominal * 0.994, min(nominal * 1.006, slope))
                b = slope
                a = (sy - b * sx) / sw
            }
            clockIntercept = a
            clockPeriod = b
            let residuals = points.map { abs($0.start - a - b * $0.line) }
            let rms = sqrt(residuals.reduce(0.0) { $0 + $1 * $1 } / Double(residuals.count))
            let limit = max(2.0, 2.5 * rms)
            var keep: [(line: Double, start: Double, weight: Double)] = []
            for (index, point) in points.enumerated() where residuals[index] <= limit {
                keep.append(point)
            }
            if keep.count == points.count || keep.count < 3 { break }
            points = keep
        }
        if linePoints.count > 64 { linePoints.removeFirst(linePoints.count - 64) }
    }

    /// The sync pulse that ends nearest where line `line`'s should (the reference implementation's
    /// sstvSyncEnd): the window widens while few pulses have been measured.
    private func findSyncEnd(expectedSyncEnd: Double, mode: SSTVMode) -> (end: Double, clarity: Double)? {
        let spread = linePoints.count >= 8 ? 2.0 : (linePoints.isEmpty ? 15.0 : max(3.0, mode.sync * 1000))
        let before = max(1, Int((min(mode.sync, 0.016) * 0.8 * 1000).rounded()))
        let after = 2
        let edge = 1500 + senderOffset - 150
        let first = Int64((expectedSyncEnd - spread).rounded())
        let last = Int64((expectedSyncEnd + spread).rounded())
        guard last > first else { return nil }
        var best: Double = -1
        var bestAt = Int64(expectedSyncEnd.rounded())
        for e in first...last {
            var high = 0
            var low = 0
            for i in (e - Int64(before))..<e where syncFrequency(at: i) < edge { high += 1 }
            for i in e..<(e + Int64(after)) where syncFrequency(at: i) < edge { low += 1 }
            let score = Double(high) / Double(before) - Double(low) / Double(after)
            if score > best { best = score; bestAt = e }
        }
        return best > 0.3 ? (Double(bestAt), best) : nil
    }

    private func decodeLine(_ line: Int, start: Double, mode: SSTVMode) {
        let w = mode.width
        let scale = clockPeriod / (mode.line * 1000)
        switch mode.family {
        case .gbr:
            let g = readChannel(mode.channels[0], start: start, scale: scale, width: w)
            let b = readChannel(mode.channels[1], start: start, scale: scale, width: w)
            let r = readChannel(mode.channels[2], start: start, scale: scale, width: w)
            let base = line * w
            for x in 0..<w {
                let lum = 0.299 * r[x] + 0.587 * g[x] + 0.114 * b[x]
                luma[base + x] = lum
                uDiff[base + x] = 128 + (b[x] - lum) / 1.772
                vDiff[base + x] = 128 + (r[x] - lum) / 1.402
            }
        case .yuv:
            let y = readChannel(mode.channels[0], start: start, scale: scale, width: w)
            let v = readChannel(mode.channels[1], start: start, scale: scale, width: w)
            let u = readChannel(mode.channels[2], start: start, scale: scale, width: w)
            let base = line * w
            for x in 0..<w {
                luma[base + x] = y[x]
                vDiff[base + x] = v[x]
                uDiff[base + x] = u[x]
            }
        case .pd:
            let y1 = readChannel(mode.channels[0], start: start, scale: scale, width: w)
            let v = readChannel(mode.channels[1], start: start, scale: scale, width: w)
            let u = readChannel(mode.channels[2], start: start, scale: scale, width: w)
            let y2 = readChannel(mode.channels[3], start: start, scale: scale, width: w)
            let r0 = (2 * line) * w
            let r1 = (2 * line + 1) * w
            for x in 0..<w {
                luma[r0 + x] = y1[x]
                uDiff[r0 + x] = u[x]
                vDiff[r0 + x] = v[x]
                luma[r1 + x] = y2[x]
                uDiff[r1 + x] = u[x]
                vDiff[r1 + x] = v[x]
            }
        case .r36:
            let y = readChannel(mode.channels[0], start: start, scale: scale, width: w)
            let chroma = readChannel(mode.channels[1], start: start, scale: scale, width: w)
            let base = line * w
            for x in 0..<w { luma[base + x] = y[x] }
            let separator = medianSyncFrequency(from: Int64((start + 101 * scale).rounded()),
                                                to: Int64((start + 104 * scale).rounded())) - senderOffset
            let isRed = separator < 1900
            let pair = (line / 2) * 2
            let p0 = pair * w
            let p1 = (pair + 1) * w
            for x in 0..<w {
                if isRed {
                    vDiff[p0 + x] = chroma[x]
                    vDiff[p1 + x] = chroma[x]
                } else {
                    uDiff[p0 + x] = chroma[x]
                    uDiff[p1 + x] = chroma[x]
                }
            }
        }
    }

    private func readChannel(_ channel: SSTVChannel, start: Double, scale: Double, width: Int) -> [Float] {
        let base = start + channel.start * 1000 * scale
        let pixel = channel.length * 1000 * scale / Double(width)
        var out = [Float](repeating: 0, count: width)
        for x in 0..<width {
            let t = base + (Double(x) + 0.5) * pixel
            out[x] = level(frequency(at: Int64(t.rounded())))
        }
        return out
    }

    /// The rows a line paints: PD draws two rows, Robot 36 pairs an even and odd line,
    /// the others one row per line.
    private func rowsToPaint(line: Int, mode: SSTVMode) -> (first: Int, count: Int) {
        switch mode.family {
        case .gbr, .yuv:
            return (line, 1)
        case .pd:
            return (2 * line, 2)
        case .r36:
            return line.isMultiple(of: 2) ? (0, 0) : (line - 1, 2)
        }
    }

    private func rowsOf(lines: Int, mode: SSTVMode) -> Int {
        switch mode.family {
        case .pd: return 2 * lines
        case .r36: return lines - (lines % 2)
        case .gbr, .yuv: return lines
        }
    }

    /// Re-reads every line with the final clock and repaints it (the reference redraws
    /// the picture as the line rate improves).
    private func redrawPicture(mode: SSTVMode) {
        guard decodedLines > 0 else { return }
        fitClock(mode: mode)
        for y in 0..<decodedLines {
            decodeLine(y, start: lineStart(for: y), mode: mode)
        }
        paintRows(0, rowsOf(lines: decodedLines, mode: mode), width: mode.width)
    }

    private func level(_ frequency: Float) -> Float {
        min(255, max(0, (frequency - 1500 - senderOffset) * 255 / 800))
    }

    private func paintRows(_ from: Int, _ to: Int, width: Int) {
        for row in from..<to {
            for x in 0..<width {
                let index = row * width + x
                let y = luma[index]
                let v = vDiff[index] - 128
                let u = uDiff[index] - 128
                let rgbaIndex = index * 4
                image[rgbaIndex] = byte(y + 1.402 * v)
                image[rgbaIndex + 1] = byte(y - 0.344 * u - 0.714 * v)
                image[rgbaIndex + 2] = byte(y + 1.772 * u)
                image[rgbaIndex + 3] = 255
            }
        }
    }

    private func byte(_ value: Float) -> UInt8 { UInt8(max(0, min(255, value.rounded()))) }
}
