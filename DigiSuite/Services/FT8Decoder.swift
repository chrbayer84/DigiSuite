import Accelerate
import Foundation
import os

private let ft8Log = Logger(subsystem: "com.github.chrbayer84.DigiSuite", category: "ft8")

/// FT8 receive modem. Ports GridTracker2's ft8_lib (monitor.c, decode.c, ldpc.c)
/// using a 2x time- and frequency-oversampled waterfall so real (non-bin-aligned)
/// FT8 signals decode. BSD-3-Clause.
final class FT8Decoder: ReceiveModem {
    let mode: RadioModeID = .ft8

    private let inputRate = 12_000.0
    private let rate = 12_800.0
    private let blockSize = 2048          // samples per symbol (0.160 s at 12.8 kHz)
    private let timeOSR = 2
    private let freqOSR = 2
    private let subblockSize = 1024       // blockSize / timeOSR
    private let fftSize = 4096            // blockSize * freqOSR
    private let numBins = 1024            // 6.25 Hz bins (0..6400 Hz)
    private let blockStride = 2 * 2 * 1024 // timeOSR * freqOSR * numBins
    private let slotSeconds = 15.0
    private let symbolsPerMessage = 79
    private let maxCandidates = 10
    private let ldpcIterations = 20

    // Candidate search band, matching the reference plugin's ft8_init(100, 4000)
    // (monitor.c's min_bin/f_max restriction). 6.25 Hz bins: 16 = 100 Hz, and
    // 633 keeps the highest tone (freqOffset + 7) at or below 4000 Hz.
    private let minSearchBin = 16
    private let maxSearchBin = 633

    private let resampler = StreamingAudioResampler(targetRate: 12_800)
    private let fftSetup: FFTSetup
    private let window: [Float]

    private var rawBuffer: [Float] = []
    private var lastFrame: [Float]
    private var waterfall: [Float] = []     // flat, blockStride per symbol
    private var blockDates: [Double] = []   // wall-clock start of each stored block
    private var storedStart = 0             // global block index of waterfall[0]
    private var streamStartDate: Date?
    // Wall-clock date of rawBuffer's first sample. Blocks are dated from the chunk
    // that carried them, never from "stream epoch + local count": after a reset or a
    // jump-clear the local count restarts at zero, and dating from the epoch rewinds
    // the timeline by minutes while real audio keeps arriving.
    private var rawBufferStartDate: Double?

    private var hashes: [UInt32: String] = [:]
    // The slot grid, GridTracker-collector style (mmdFtx.js): anchored once when
    // audio begins, advanced by whole slots, never recomputed from the clock.
    private var nextSlotStart: Double = 0
    private var haveSlotGrid = false
    // Input-degradation watchdog: the field failure mode where the iOS input turns
    // into elevated hiss with no signals (taps still flowing) and only a full
    // capture restart recovers it. The floor baseline is a slowly-rising minimum,
    // so it self-calibrates to the setup's healthy noise floor.
    private var floorBaselineDB: Float = -120
    private var degradedSlotCount = 0

    init() {
        let fftSize = self.fftSize
        fftSetup = vDSP_create_fftsetup(vDSP_Length(log2(Double(fftSize))), FFTRadix(kFFTRadix2))!
        window = (0..<fftSize).map {
            Float(0.5 - 0.5 * cos(2 * .pi * (Double($0) + 0.5) / Double(fftSize)))
        }
        lastFrame = [Float](repeating: 0, count: fftSize)
    }

    func reset() -> [ReceiveEvent] {
        ft8Log.info("decoder reset")
        rawBuffer.removeAll(keepingCapacity: true)
        lastFrame = [Float](repeating: 0, count: fftSize)
        waterfall.removeAll(keepingCapacity: true)
        blockDates.removeAll(keepingCapacity: true)
        storedStart = 0
        streamStartDate = nil
        rawBufferStartDate = nil
        hashes.removeAll(keepingCapacity: true)
        haveSlotGrid = false
        floorBaselineDB = -120
        degradedSlotCount = 0
        return []
    }

    func consume(_ chunk: AudioChunk) -> [ReceiveEvent] {
        guard chunk.sampleRate == inputRate else {
            return [.status(.error("FT8 decoder requires 12 kHz mono audio."))]
        }
        let anchor = chunk.startDate.addingTimeInterval(-Double(chunk.startSample) / inputRate)
        if let existing = streamStartDate, abs(anchor.timeIntervalSince(existing)) > 0.5 {
            // The stream jumped (capture re-anchored after a long interruption). Slot
            // windows must line up with UTC, so drop the stale history and re-anchor.
            ft8Log.warning("stream re-anchored after \(Int(anchor.timeIntervalSince(existing) * 1000)) ms jump")
            rawBuffer.removeAll(keepingCapacity: true)
            lastFrame = [Float](repeating: 0, count: fftSize)
            waterfall.removeAll(keepingCapacity: true)
            blockDates.removeAll(keepingCapacity: true)
            storedStart = 0
            haveSlotGrid = false
            streamStartDate = anchor
            rawBufferStartDate = nil
        } else if streamStartDate == nil {
            streamStartDate = anchor
            ft8Log.debug("stream anchored at \(Int(anchor.timeIntervalSince1970))")
        }

        let resampled = resampler.process(chunk.samples, sampleRate: inputRate)
        guard !resampled.isEmpty else { return [] }
        // The date of the samples entering rawBuffer: the first sample of this chunk
        // when the buffer is empty (a partial block keeps its original date; the new
        // samples continue from its tail).
        if rawBuffer.isEmpty {
            rawBufferStartDate = chunk.startDate.timeIntervalSince1970
        }
        rawBuffer.append(contentsOf: resampled)

        var events: [ReceiveEvent] = []
        while rawBuffer.count >= blockSize {
            let block = Array(rawBuffer.prefix(blockSize))
            rawBuffer.removeFirst(blockSize)
            let blockStart = rawBufferStartDate ?? 0
            rawBufferStartDate = blockStart + Double(blockSize) / rate
            processBlock(block, startDate: blockStart)
            events += decodeReadySlots()
        }
        return events
    }

    // MARK: - Waterfall

    private func processBlock(_ block: [Float], startDate: Double) {
        for timeSub in 0..<timeOSR {
            for i in 0..<(fftSize - subblockSize) { lastFrame[i] = lastFrame[i + subblockSize] }
            let srcBase = timeSub * subblockSize
            for i in 0..<subblockSize { lastFrame[fftSize - subblockSize + i] = block[srcBase + i] }

            var realp = [Float](repeating: 0, count: fftSize / 2)
            var imagp = [Float](repeating: 0, count: fftSize / 2)
            for i in 0..<(fftSize / 2) {
                realp[i] = lastFrame[2 * i] * window[2 * i]
                imagp[i] = lastFrame[2 * i + 1] * window[2 * i + 1]
            }
            realp.withUnsafeMutableBufferPointer { rp in
                imagp.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(log2(Double(fftSize))), FFTDirection(FFT_FORWARD))
                }
            }
            let norm = Float(fftSize * fftSize) / 4
            for freqSub in 0..<freqOSR {
                for bin in 0..<numBins {
                    let src = bin * freqOSR + freqSub
                    let power = (realp[src] * realp[src] + imagp[src] * imagp[src]) / norm
                    waterfall.append(10 * log10(max(power, 1e-12)))
                }
            }
        }
        blockDates.append(startDate)
    }

    private func magnitude(block: Int, timeSub: Int, freqSub: Int, bin: Int) -> Float {
        let index = block - storedStart
        guard index >= 0, index < blockDates.count, bin >= 0, bin < numBins else { return 0 }
        return waterfall[index * blockStride + timeSub * (freqOSR * numBins) + freqSub * numBins + bin]
    }

    private func trimBlocks(before cutoff: Double) {
        while let first = blockDates.first, first < cutoff {
            blockDates.removeFirst()
            waterfall.removeFirst(blockStride)
            storedStart += 1
        }
    }

    // MARK: - Slot handling

    private func decodeReadySlots() -> [ReceiveEvent] {
        guard let now = blockDates.last else { return [] }
        // Decode once the slot's audio has fully arrived (~0.9 s after its last symbol),
        // like the reference plugin's 500 ms late decode.
        let readySpan = slotSeconds - 1.0

        // GridTracker's collector (mmdFtx.js): the grid is anchored once when audio
        // begins and stepped by whole slots — the arriving audio only triggers. If
        // the grid ever falls out of reach of the audio we actually hold, snap it
        // back so decoding resumes instead of silently skipping every later slot.
        if !haveSlotGrid {
            let first = blockDates.first ?? now
            nextSlotStart = ceil(first / slotSeconds) * slotSeconds
            haveSlotGrid = true
            ft8Log.debug("slot grid anchored next=\(Int(self.nextSlotStart)) first=\(Int(first))")
        } else if now - nextSlotStart >= 2.0 * slotSeconds {
            nextSlotStart = ceil((now - readySpan) / slotSeconds) * slotSeconds
            ft8Log.warning("slot grid snapped to \(Int(self.nextSlotStart)) now=\(Int(now))")
        }

        var events: [ReceiveEvent] = []
        while now >= nextSlotStart + readySpan {
            events += decodeSlot(startingAt: nextSlotStart)
            nextSlotStart += slotSeconds
        }
        return events
    }

    private func decodeSlot(startingAt slotStart: Double) -> [ReceiveEvent] {
        // Reception may have resumed just before the slot (the reply cycle restarts
        // capture only ~0.2 s after our transmission ends). The window clips to
        // whatever audio exists, so only require that we were receiving before the
        // message itself starts at slotStart + 0.5.
        guard let first = blockDates.first, first < slotStart + 0.5 else {
            ft8Log.warning("slot \(Int(slotStart)) skipped: audio starts at \(Int(self.blockDates.first ?? -1))")
            return []
        }
        let startTime = slotStart - 1.6
        let endTime = slotStart + slotSeconds - 1.0
        var i0 = 0
        while i0 < blockDates.count && blockDates[i0] < startTime { i0 += 1 }
        var i1 = i0
        while i1 < blockDates.count && blockDates[i1] < endTime { i1 += 1 }
        let startBlock = storedStart + i0
        let windowBlocks = i1 - i0

        var events: [ReceiveEvent] = []
        var peakDB: Float = -120
        var floorDB: Float = -120
        if windowBlocks >= symbolsPerMessage {
            // Strongest tone vs. median noise across the slot, in the FT8 audio band.
            // Real signals should show a large peak-floor gap; a gap of only a few dB
            // means the captured audio held nothing decodable.
            floorDB = 10 * log10(max(waterfallNoise(startBlock: startBlock, blockCount: windowBlocks), Float(1e-12)))
            let binWidth = rate / Double(fftSize) * Double(freqOSR)
            let lowerBin = max(0, Int(200.0 / binWidth))
            let upperBin = min(numBins - 1, Int(3000.0 / binWidth))
            for b in 0..<windowBlocks {
                let base = (startBlock + b - storedStart) * blockStride
                for bin in lowerBin...upperBin {
                    let value = waterfall[base + bin]
                    if value > peakDB { peakDB = value }
                }
            }
            // Content watchdog: an elevated floor (vs. the session's own baseline)
            // together with no signal peak is the degraded-input signature. Require
            // six consecutive such slots (~90 s) so a quiet band or a squelch
            // opening cannot trip it on a single slot; a decodable signal anywhere
            // in the window resets the count.
            if floorDB > -100 {
                floorBaselineDB = min(floorDB, floorBaselineDB + 0.25)
                if floorDB - floorBaselineDB > 6 && peakDB - floorDB < 25 {
                    degradedSlotCount += 1
                    if degradedSlotCount >= 6 {
                        degradedSlotCount = 0
                        ft8Log.error("input degraded: floor \(Int(floorDB))dB vs baseline \(Int(self.floorBaselineDB))dB for 6 slots; requesting capture restart")
                        events.append(.inputDegraded)
                    }
                } else {
                    degradedSlotCount = 0
                }
            }
            for (text, snr) in decodeWindow(startBlock: startBlock, blockCount: windowBlocks) {
                events.append(.decodedText(DecodedText(mode: .ft8,
                                                       receivedAt: Date(timeIntervalSince1970: slotStart),
                                                       text: text, snr: snr)))
            }
        }
        trimBlocks(before: slotStart - 2.0)
        ft8Log.info("slot \(Int(slotStart)) blocks=\(windowBlocks) decoded=\(events.count) peak=\(Int(peakDB))dB floor=\(Int(floorDB))dB")
        return events
    }

    private struct Candidate {
        var score: Float
        var timeOffset: Int
        var timeSub: Int
        var freqOffset: Int
        var freqSub: Int
    }

    private func decodeWindow(startBlock: Int, blockCount: Int) -> [(text: String, snr: Int?)] {
        let candidates = findCandidates(startBlock: startBlock, blockCount: blockCount)
        if !candidates.isEmpty {
            let desc = candidates.prefix(3).map { "t\($0.timeOffset)/s\($0.timeSub)/f\($0.freqOffset)/\($0.freqSub)/\(Int($0.score))" }.joined(separator: " ")
            ft8Log.debug("candidates: \(desc, privacy: .public)")
        }
        var noise: Float?
        var results: [(text: String, snr: Int?)] = []
        var seen: Set<String> = []
        for candidate in candidates {
            if results.count >= maxCandidates { break }
            guard let (text, payload) = decodeCandidate(candidate, startBlock: startBlock, blockCount: blockCount) else { continue }
            if !text.isEmpty && !seen.contains(text) {
                seen.insert(text)
                let tones = FT8Encoder.tonesForPayload(payload)
                if noise == nil { noise = waterfallNoise(startBlock: startBlock, blockCount: blockCount) }
                let snr = Int(signalSnr(candidate, tones: tones, noise: noise ?? Float(1e-12),
                                        startBlock: startBlock, blockCount: blockCount).rounded())
                results.append((text, snr))
            }
        }
        return results
    }

    /// Median cell power (linear) over the slot, as the SNR noise floor. Sampled every
    /// 4th cell: it only scales the reported SNR label, never the decode itself, and
    /// a full 100k-cell sort per slot was seconds-slow in unoptimized builds.
    private func waterfallNoise(startBlock: Int, blockCount: Int) -> Float {
        var values: [Float] = []
        values.reserveCapacity(blockCount * numBins / 4 + 1)
        for b in stride(from: 0, to: blockCount, by: 4) {
            let base = (startBlock + b - storedStart) * blockStride
            for bin in stride(from: 0, to: numBins, by: 4) {
                values.append(waterfall[base + bin])
            }
        }
        guard !values.isEmpty else { return Float(pow(10.0, -12.0)) }
        values.sort()
        let medianDB = values[values.count / 2]
        return Float(pow(10.0, Double(medianDB) / 10.0))
    }

    private func signalSnr(_ candidate: Candidate, tones: [UInt8], noise: Float,
                           startBlock: Int, blockCount: Int) -> Float {
        var sum = 0.0
        var n = 0
        for k in 0..<tones.count {
            let block = candidate.timeOffset + k
            let bin = candidate.freqOffset + Int(tones[k])
            if block < startBlock || block >= startBlock + blockCount || bin < 0 || bin >= numBins { continue }
            let db = magnitude(block: block, timeSub: candidate.timeSub, freqSub: candidate.freqSub, bin: bin)
            sum += pow(10.0, Double(db) / 10.0)
            n += 1
        }
        guard n > 0, noise > 0 else { return -30 }
        var signal = Float(sum / Double(n)) - noise
        if signal < noise * 0.001 { signal = noise * 0.001 }
        let snr = 10 * log10(Double(signal) / Double(noise))
            - 10 * log10(2500.0 * FT8Constants.symbolPeriod)
            - 5.0
        return Float(max(-30, snr))
    }

    private func findCandidates(startBlock: Int, blockCount: Int) -> [Candidate] {
        let maxTimeOffset = blockCount - symbolsPerMessage
        let firstRow = startBlock - storedStart
        var heap: [Candidate] = []

        func push(_ candidate: Candidate) {
            if heap.count < maxCandidates {
                heap.append(candidate)
                heap.sort { $0.score < $1.score }
            } else if candidate.score > (heap.first?.score ?? 0) {
                heap[0] = candidate
                heap.sort { $0.score < $1.score }
            }
        }

        for timeSub in 0..<timeOSR {
            let plane = timeSub * (freqOSR * numBins)
            for freqSub in 0..<freqOSR {
                let planeOffset = plane + freqSub * numBins
                for timeOffset in 0...maxTimeOffset {
                    let rowBase = firstRow + timeOffset
                    for freqOffset in minSearchBin...maxSearchBin {
                        let score = syncScore(rowBase: rowBase, planeOffset: planeOffset, freqOffset: freqOffset)
                        if score > 0 {
                            push(Candidate(score: score, timeOffset: startBlock + timeOffset,
                                           timeSub: timeSub, freqOffset: freqOffset, freqSub: freqSub))
                        }
                    }
                }
            }
        }
        return heap.sorted { $0.score > $1.score }
    }

    /// Costas sync score, identical in behavior to the reference ft8_sync_score but
    /// indexing the waterfall directly: one row-base computation per symbol instead
    /// of a bounds-checked accessor call per bin lookup.
    private func syncScore(rowBase: Int, planeOffset: Int, freqOffset: Int) -> Float {
        var score: Float = 0
        var count = 0
        let upper = blockDates.count
        for m in 0..<FT8Constants.numSync {
            for k in 0..<FT8Constants.syncLength {
                let row = rowBase + FT8Constants.syncOffset * m + k
                if row < 0 || row >= upper { continue }
                let base = row * blockStride + planeOffset + freqOffset
                let sm = Int(FT8Constants.costas[k])
                let mag = waterfall[base + sm]
                if sm > 0 { score += mag - waterfall[base + sm - 1]; count += 1 }
                if sm < 7 { score += mag - waterfall[base + sm + 1]; count += 1 }
                if k > 0 && row > 0 { score += mag - waterfall[base + sm - blockStride]; count += 1 }
                if k + 1 < FT8Constants.syncLength && row + 1 < upper {
                    score += mag - waterfall[base + sm + blockStride]; count += 1
                }
            }
        }
        return count > 0 ? score / Float(count) : 0
    }

    // MARK: - Decode a candidate

    private func decodeCandidate(_ candidate: Candidate, startBlock: Int, blockCount: Int) -> (text: String, payload: [UInt8])? {
        var log174 = [Float](repeating: 0, count: FT8Constants.ldpcN)

        for k in 0..<FT8Constants.nd {
            let symIdx = k + (k < 29 ? 7 : 14)
            let block = candidate.timeOffset + symIdx
            let bitIdx = 3 * k
            if block < startBlock || block >= startBlock + blockCount {
                log174[bitIdx] = 0; log174[bitIdx + 1] = 0; log174[bitIdx + 2] = 0
            } else {
                extractSymbol(block: block, timeSub: candidate.timeSub, freqSub: candidate.freqSub,
                              freqOffset: candidate.freqOffset, logl: &log174, bitIdx: bitIdx)
            }
        }

        normalize(log174: &log174)

        var plain = [UInt8](repeating: 0, count: FT8Constants.ldpcN)
        let errors = ldpcDecode(log174, maxIters: ldpcIterations, plain: &plain)
        guard errors == 0 else { return nil }

        var a91 = [UInt8](repeating: 0, count: FT8Constants.ldpcKBytes)
        packBits(plain, numBits: FT8Constants.ldpcK, into: &a91)

        let extractedCRC = FT8Message.extractCRC(a91)
        a91[9] &= 0xF8
        a91[10] = 0
        let calculatedCRC = FT8Message.computeCRC(a91, numBits: 96 - 14)
        guard extractedCRC == calculatedCRC else { return nil }

        let payload = Array(a91.prefix(10))
        return (FT8Message.decode(payload, hashes: &hashes), payload)
    }

    private func extractSymbol(block: Int, timeSub: Int, freqSub: Int, freqOffset: Int, logl: inout [Float], bitIdx: Int) {
        var s2 = [Float](repeating: 0, count: 8)
        for j in 0..<8 { s2[j] = magnitude(block: block, timeSub: timeSub, freqSub: freqSub, bin: freqOffset + Int(FT8Constants.gray[j])) }

        func max4(_ a: Float, _ b: Float, _ c: Float, _ d: Float) -> Float {
            return max(max(a, b), max(c, d))
        }
        logl[bitIdx] = max4(s2[4], s2[5], s2[6], s2[7]) - max4(s2[0], s2[1], s2[2], s2[3])
        logl[bitIdx + 1] = max4(s2[2], s2[3], s2[6], s2[7]) - max4(s2[0], s2[1], s2[4], s2[5])
        logl[bitIdx + 2] = max4(s2[1], s2[3], s2[5], s2[7]) - max4(s2[0], s2[2], s2[4], s2[6])
    }

    private func normalize(log174: inout [Float]) {
        var sum: Float = 0
        var sum2: Float = 0
        for v in log174 { sum += v; sum2 += v * v }
        let invN = 1.0 / Float(FT8Constants.ldpcN)
        let variance = (sum2 - (sum * sum * invN)) * invN
        guard variance > 1e-12 else { return }
        let factor = sqrt(24.0 / variance)
        for i in 0..<log174.count { log174[i] *= factor }
    }

    // MARK: - LDPC (belief propagation, from ldpc.c)

    private func ldpcDecode(_ codeword: [Float], maxIters: Int, plain: inout [UInt8]) -> Int {
        let nm = FT8Constants.ldpcNm
        let mn = FT8Constants.ldpcMn
        let numRows = FT8Constants.ldpcNumRows

        var tov = [[Float]](repeating: [0, 0, 0], count: FT8Constants.ldpcN)
        var toc = [[Float]](repeating: [Float](repeating: 0, count: 7), count: FT8Constants.ldpcM)
        var minErrors = FT8Constants.ldpcM

        for _ in 0..<maxIters {
            var plainSum = 0
            for n in 0..<FT8Constants.ldpcN {
                plain[n] = (codeword[n] + tov[n][0] + tov[n][1] + tov[n][2] > 0) ? 1 : 0
                plainSum += Int(plain[n])
            }
            if plainSum == 0 { break }

            let errors = ldpcCheck(plain)
            if errors < minErrors {
                minErrors = errors
                if errors == 0 { break }
            }

            for m in 0..<FT8Constants.ldpcM {
                let rowCount = Int(numRows[m])
                for nIdx in 0..<rowCount {
                    let n = Int(nm[m][nIdx]) - 1
                    var tnm = codeword[n]
                    for mIdx in 0..<3 where Int(mn[n][mIdx]) - 1 != m {
                        tnm += tov[n][mIdx]
                    }
                    toc[m][nIdx] = fastTanh(-tnm / 2)
                }
            }

            for n in 0..<FT8Constants.ldpcN {
                for mIdx in 0..<3 {
                    let m = Int(mn[n][mIdx]) - 1
                    var tmn: Float = 1
                    let rowCount = Int(numRows[m])
                    for nIdx in 0..<rowCount where Int(nm[m][nIdx]) - 1 != n {
                        tmn *= toc[m][nIdx]
                    }
                    tov[n][mIdx] = -2 * fastAtanh(tmn)
                }
            }
        }
        return minErrors
    }

    private func ldpcCheck(_ codeword: [UInt8]) -> Int {
        let nm = FT8Constants.ldpcNm
        let numRows = FT8Constants.ldpcNumRows
        var errors = 0
        for m in 0..<FT8Constants.ldpcM {
            var x: UInt8 = 0
            let rowCount = Int(numRows[m])
            for i in 0..<rowCount {
                x ^= codeword[Int(nm[m][i]) - 1]
            }
            if x != 0 { errors += 1 }
        }
        return errors
    }

    private func fastTanh(_ x: Float) -> Float {
        if x < -4.97 { return -1 }
        if x > 4.97 { return 1 }
        let x2 = x * x
        let a = x * (945.0 + x2 * (105.0 + x2))
        let b = 945.0 + x2 * (420.0 + x2 * 15.0)
        return a / b
    }

    private func fastAtanh(_ x: Float) -> Float {
        let x2 = x * x
        let a = x * (945.0 + x2 * (-735.0 + x2 * 64.0))
        let b = 945.0 + x2 * (-1050.0 + x2 * 225.0)
        return a / b
    }

    private func packBits(_ bits: [UInt8], numBits: Int, into packed: inout [UInt8]) {
        let numBytes = (numBits + 7) / 8
        for i in 0..<numBytes { packed[i] = 0 }
        var mask: UInt8 = 0x80
        var byteIdx = 0
        for i in 0..<numBits {
            if bits[i] != 0 { packed[byteIdx] |= mask }
            mask >>= 1
            if mask == 0 { mask = 0x80; byteIdx += 1 }
        }
    }
}
