import AVFoundation
import Foundation
import os

private let radioAudioLog = Logger(subsystem: "com.github.chrbayer84.DigiSuite", category: "audio")

/// Single serial queue for all audio-session and engine start/stop work, so a
/// receive teardown never races a transmit startup for the shared session.
private let radioAudioEngineQueue = DispatchQueue(label: "radio.audio.engine", qos: .userInitiated)

private final class FloatSampleRing {
    private let lock = NSLock()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var overflow = 0

    init(capacity: Int) { storage = [Float](repeating: 0, count: capacity) }

    func write(_ source: UnsafePointer<Float>, count incoming: Int) {
        lock.lock()
        for offset in 0..<incoming {
            storage[writeIndex] = source[offset]
            writeIndex = (writeIndex + 1) % storage.count
            if count == storage.count {
                readIndex = (readIndex + 1) % storage.count
                overflow += 1
            } else {
                count += 1
            }
        }
        lock.unlock()
    }

    /// Drains up to `maximum` samples, reporting how many older samples were
    /// overwritten by writes since the last drain (0 when nothing was lost).
    func drain(maximum: Int) -> (samples: [Float], lost: Int) {
        lock.lock()
        let amount = min(maximum, count)
        var result = [Float](repeating: 0, count: amount)
        for index in 0..<amount {
            result[index] = storage[readIndex]
            readIndex = (readIndex + 1) % storage.count
        }
        count -= amount
        let lost = overflow
        overflow = 0
        lock.unlock()
        return (result, lost)
    }

    func clear() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        count = 0
        overflow = 0
        lock.unlock()
    }
}

/// 63-tap Blackman-Harris low-pass followed by linear rate conversion to 12 kHz.
/// This mirrors the common audio-to-12-kHz path used by the local MMD reference.
final class StreamingAudioResampler {
    private let targetRate: Double
    private var sourceRate: Double = 0
    private var taps: [Float] = []
    private var history = [Float](repeating: 0, count: 63)
    private var historyIndex = 0
    private var sourceIndex: Int64 = 0
    private var nextOutputIndex = 0.0
    private var previousFiltered: Float = 0

    init(targetRate: Double = 12_000) { self.targetRate = targetRate }

    func reset(sourceRate: Double) {
        self.sourceRate = sourceRate
        history = [Float](repeating: 0, count: 63)
        historyIndex = 0
        sourceIndex = 0
        nextOutputIndex = 31
        previousFiltered = 0
        taps = Self.makeTaps(sampleRate: sourceRate, cutoffHz: min(5_000, targetRate * 0.46))
    }

    func process(_ input: [Float], sampleRate: Double) -> [Float] {
        guard sampleRate > 0 else { return [] }
        if abs(sourceRate - sampleRate) > 1 { reset(sourceRate: sampleRate) }
        var output: [Float] = []
        output.reserveCapacity(Int(Double(input.count) * targetRate / sampleRate) + 4)
        let step = sampleRate / targetRate
        for sample in input {
            history[historyIndex] = sample
            historyIndex = (historyIndex + 1) % history.count
            sourceIndex += 1
            var filtered: Float = 0
            for tap in taps.indices {
                let index = (historyIndex + tap) % history.count
                filtered += history[index] * taps[tap]
            }
            while nextOutputIndex <= Double(sourceIndex) - 1 {
                let fraction = Float(nextOutputIndex - (Double(sourceIndex) - 2))
                output.append(previousFiltered + (filtered - previousFiltered) * fraction)
                nextOutputIndex += step
            }
            previousFiltered = filtered
        }
        return output
    }

    private static func makeTaps(sampleRate: Double, cutoffHz: Double) -> [Float] {
        let count = 63
        let center = Double(count - 1) / 2
        let cutoff = cutoffHz / sampleRate
        var values = [Double](repeating: 0, count: count)
        var sum = 0.0
        for index in 0..<count {
            let offset = Double(index) - center
            let sinc = offset == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * offset) / (.pi * offset)
            let position = Double(index) / Double(count - 1)
            let window = 0.35875 - 0.48829 * cos(2 * .pi * position) + 0.14128 * cos(4 * .pi * position) - 0.01168 * cos(6 * .pi * position)
            values[index] = sinc * window
            sum += values[index]
        }
        return values.map { Float($0 / sum) }
    }
}

final class RadioAudioCaptureService: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let ring = FloatSampleRing(capacity: 480_000)
    // The transmission player rides the capture engine, attached and connected once
    // BEFORE the engine ever runs, so the graph is complete from the start and a
    // transmission is only scheduleBuffer + play. Wiring an output into a running
    // input-only engine renegotiates the render graph — the engine stops ("Engine is
    // not running ... Cannot play yet"), the input wedges, and the recovery restart
    // leaves the player disconnected ('player started when in a disconnected state').
    private let txPlayer = AVAudioPlayerNode()
    private let txFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 12_000, channels: 2, interleaved: false)!
    private let processingQueue = DispatchQueue(label: "radio.audio.capture", qos: .userInitiated)
    private var drainTimer: DispatchSourceTimer?
    private var resampler = StreamingAudioResampler()
    private var inputRate: Double = 0
    var inputSampleRate: Double { inputRate }
    private var totalOutputSamples: Int64 = 0
    private var streamStartDate = Date()
    private var running = false
    private var interrupted = false
    private var lastTapDate = Date()
    private var lastWatchdogAt = Date.distantPast
    private var resumeAttempts = 0
    private var observers: [NSObjectProtocol] = []
    private var levelPeak: Float = 0
    private var lastLevelAt = Date.distantPast
    // Shared audio-path state. The heavy lifting (resample, level, emit) runs IN the
    // tap callback: the 10 s ring then never accumulates (each delivery is drained
    // the moment it arrives), so overflow losses are structurally impossible and no
    // GCD timer or worker thread can starve the audio path. Field evidence: both the
    // 10 ms repeating drain timer and tap-scheduled GCD passes were serviced at
    // 100-1400 ms intervals on device.
    // Tap-thread-confined: resampler, totalOutputSamples, streamStartDate, level,
    // loss accounting. Guarded by stateLock (touched from other threads):
    // suppression, pending input format, re-anchor request.
    private let stateLock = NSLock()
    private var suppressed = false
    private var pendingFormat: AVAudioFormat?
    private var reanchorRequested = false
    private var recentLostSeconds: Double = 0
    private var lossTriggerArmed = true
    private var lastLossDecayAt: Double = 0
    // Producer/consumer depth gauge for the emit gate, counted in 12 kHz output
    // samples: emitted (by the tap) minus consumed (by the decode side). Comparing
    // DATES deadlocks after a suppressed transmission — the consumer's last date
    // stays pre-TX while fresh audio is dated post-TX, so every resumed chunk
    // looked "16 s behind" and was dropped forever. Sample counts don't have that
    // gap: suppression simply freezes the emitted counter.
    private var emittedOutputSamples: Int64 = 0
    private var consumedOutputSamples: Int64 = 0
    /// Fires when the capture pipeline loses sustained audio (ring overflow), the
    /// on-device signature of the starved-drain death spiral; the receiver should
    /// restart the capture like a manual Stop/RX would.
    var onDegradedInput: ((String) -> Void)?
    var onAudio: ((AudioChunk) -> Void)?
    var onError: ((String) -> Void)?
    /// True while the capture engine is delivering taps, including while the
    /// decoder feed is suppressed for a transmission.
    var isRunning: Bool { running }

    /// Gates the decoder feed. While suppressed, captured audio is resampled and
    /// dropped so the stream clock keeps advancing truthfully; the resumed feed
    /// continues at the correct date with no jump to heal.
    func setSuppressed(_ value: Bool) {
        stateLock.lock()
        suppressed = value
        stateLock.unlock()
    }

    /// The decode side reports consumed audio so the tap can drop incoming audio
    /// (instead of queueing it) when the consumer cannot keep up — bounded latency
    /// instead of a growing backlog. `endSample` is the chunk's absolute end in the
    /// 12 kHz output stream, which only ever advances.
    func noteDecodeConsumed(upTo endSample: Int64) {
        consumedOutputSamples = max(consumedOutputSamples, endSample)
    }

    /// Plays a transmission through the capture engine's output: left = payload,
    /// right = optional PTT tone for VOX cables. The engine, session, and graph are
    /// untouched — the player has been connected since engine start — so a
    /// transmission cannot disturb reception. Runs on the engine queue, serialized
    /// against the watchdog's engine restarts.
    func playTransmission(left: [Float], rightToneHz: Double?,
                          completion: @escaping () -> Void, failure: @escaping (Error) -> Void) {
        radioAudioEngineQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { failure(AudioServiceError.noInput) }
                return
            }
            do {
                try self.startTransmission(left: left, rightToneHz: rightToneHz, completion: completion)
            } catch {
                DispatchQueue.main.async { failure(error) }
            }
        }
    }

    private func startTransmission(left: [Float], rightToneHz: Double?,
                                   completion: @escaping () -> Void) throws {
        guard running else { throw AudioServiceError.noInput }
        guard !left.isEmpty else {
            DispatchQueue.main.async { completion() }
            return
        }
        let frameCount = left.count
        let buffer = AVAudioPCMBuffer(pcmFormat: txFormat, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        if let channels = buffer.floatChannelData {
            let toneStep = rightToneHz.map { 2 * .pi * $0 / txFormat.sampleRate } ?? 0
            for index in 0..<frameCount {
                channels[0][index] = left[index]
                channels[1][index] = rightToneHz == nil ? 0 : Float(sin(toneStep * Double(index)))
            }
        }
        txPlayer.scheduleBuffer(buffer) { [weak self] in
            DispatchQueue.main.async { completion() }
            radioAudioEngineQueue.async { self?.txPlayer.stop() }
        }
        txPlayer.play()
    }

    /// Stops a transmission in flight (Stop TX).
    func stopTransmission() {
        radioAudioEngineQueue.async { [weak self] in
            self?.txPlayer.stop()
        }
    }
    /// Peak input level (0...1, ~10 Hz) so the UI can show whether audio is arriving.
    var onLevel: ((Float) -> Void)?

    static func requestPermission(_ completion: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission(completionHandler: completion)
    }

    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        radioAudioEngineQueue.async { [weak self] in
            guard let self else {
                completion(.failure(AudioServiceError.noInput))
                return
            }
            do {
                try self.startEngine()
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private func startEngine() throws {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        // .measurement disables the AGC/echo-cancellation/voice processing that the
        // default mode applies to the microphone, which otherwise distorts the
        // constant-envelope FSK and FM modem tones enough to defeat decoding on a
        // device (the simulator passes samples through unprocessed). HFP is dropped
        // because it forces a narrowband voice route that destroys modem audio.
        try session.setActive(false)
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        try session.setActive(true)
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioServiceError.noInput
        }
        inputRate = format.sampleRate
        levelPeak = 0
        radioAudioLog.info("input route=\(session.currentRoute.inputs.first?.portName ?? "?", privacy: .public) rate=\(format.sampleRate) ch=\(format.channelCount) interleaved=\(format.isInterleaved) common=\(format.commonFormat.rawValue)")
        ring.clear()
        resampler.reset(sourceRate: inputRate)
        totalOutputSamples = 0
        streamStartDate = Date()
        interrupted = false
        lastTapDate = Date()
        lastWatchdogAt = .distantPast
        resumeAttempts = 0
        recentLostSeconds = 0
        lastLossDecayAt = Date().timeIntervalSince1970
        lossTriggerArmed = true
        emittedOutputSamples = 0
        consumedOutputSamples = 0
        stateLock.lock()
        pendingFormat = nil
        reanchorRequested = false
        suppressed = false
        stateLock.unlock()
        installInputTap(format: format)
        if !engine.attachedNodes.contains(txPlayer) { engine.attach(txPlayer) }
        engine.connect(txPlayer, to: engine.mainMixerNode, format: txFormat)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.prepare()
        do {
            try engine.start()
            running = true
            startDrain()
            observeSessionChanges()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    /// Installs the capture tap against the given input format. Shared by the
    /// initial start and the configuration-change recovery so a stale tap (the
    /// degraded-input failure mode: taps flowing, content dead) is never kept.
    /// The tap drains and processes its delivery immediately (resampling 1024
    /// frames costs microseconds against a ~21 ms render budget), so the ring is
    /// only an interruption bridge and can never overflow in normal operation.
    private func installInputTap(format: AVAudioFormat) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, let channels = buffer.floatChannelData else { return }
            self.lastTapDate = Date()
            self.ring.write(channels[0], count: Int(buffer.frameLength))
            self.processCapturedAudio()
        }
    }

    /// Processes everything in the ring, IN the tap callback (real-time thread).
    /// Runs in bounded slices with no allocation-heavy work beyond the FIR
    /// resampler; anything slower (decode, UI) happens downstream on other queues.
    private func processCapturedAudio() {
        guard running else { return }
        stateLock.lock()
        if let pending = pendingFormat {
            pendingFormat = nil
            inputRate = pending.sampleRate
            resampler.reset(sourceRate: pending.sampleRate)
        }
        if reanchorRequested {
            reanchorRequested = false
            streamStartDate = Date().addingTimeInterval(-Double(totalOutputSamples) / 12_000)
        }
        let suppressedNow = suppressed
        stateLock.unlock()

        // Loss accounting with a ~20 s decay horizon.
        let nowEpoch = Date().timeIntervalSince1970
        if nowEpoch - lastLossDecayAt > 0.5 {
            recentLostSeconds *= 0.975
            lastLossDecayAt = nowEpoch
            if recentLostSeconds > 1.0, lossTriggerArmed {
                lossTriggerArmed = false
                radioAudioLog.error("capture starved: \(String(format: "%.1f", self.recentLostSeconds), privacy: .public) s of audio lost recently; requesting restart")
                let reason = "capture starved (\(Int(recentLostSeconds)) s lost recently)"
                DispatchQueue.main.async { [weak self] in
                    self?.onDegradedInput?(reason)
                }
            }
        }

        while running {
            let drained = ring.drain(maximum: 4096)
            if drained.samples.isEmpty && drained.lost == 0 { return }
            var input = drained.samples
            if drained.lost > 0 {
                let lostSeconds = Double(drained.lost) / inputRate
                recentLostSeconds += lostSeconds
                if lostSeconds <= 1.0 {
                    // Audio was overwritten while no tap ran (a stall gap bridged by
                    // the ring). Insert silence so downstream slot timing stays
                    // anchored to wall-clock.
                    input.insert(contentsOf: [Float](repeating: 0, count: drained.lost), at: 0)
                    radioAudioLog.warning("buffer overflow: ~\(Int(lostSeconds * 1000)) ms of audio lost, silence inserted")
                } else {
                    // Drop the loss and re-anchor; the FT8 decoder detects the jump
                    // and clears its history. The ring's surviving content predates
                    // the loss, so drop that too rather than back-dating it.
                    streamStartDate = Date().addingTimeInterval(-Double(totalOutputSamples) / 12_000)
                    ring.clear()
                    radioAudioLog.warning("buffer overflow: ~\(Int(lostSeconds * 1000)) ms of audio lost, stream re-anchored")
                    return
                }
            }
            var peak: Float = 0
            for value in input {
                let magnitude = abs(value)
                if magnitude > peak { peak = magnitude }
            }
            if peak >= levelPeak { levelPeak = peak } else { levelPeak *= 0.85 }
            let now = Date()
            if now.timeIntervalSince(lastLevelAt) >= 0.1 {
                lastLevelAt = now
                onLevel?(levelPeak)
            }
            let output = resampler.process(input, sampleRate: inputRate)
            guard !output.isEmpty else { continue }
            if suppressedNow || emittedOutputSamples - consumedOutputSamples > 24_000 {
                // Either reception is paused for a transmission, or the decode side
                // is more than ~2 s behind: drop the batch but keep the stream clock
                // advancing so the resumed feed is dated truthfully. Only EMITTED
                // samples advance the consumer's depth gauge.
                totalOutputSamples += Int64(output.count)
                continue
            }
            let startDate = streamStartDate.addingTimeInterval(Double(totalOutputSamples) / 12_000)
            let chunk = AudioChunk(samples: output, sampleRate: 12_000,
                                   startSample: totalOutputSamples, startDate: startDate)
            totalOutputSamples += Int64(output.count)
            emittedOutputSamples += Int64(output.count)
            onAudio?(chunk)
        }
    }

    /// The engine's I/O configuration changed underneath it (wired-headset
    /// re-enumeration, sample-rate renegotiation): the installed tap is now stale,
    /// which on device shows up as taps flowing with dead content. Reinstall the tap
    /// against the new format and restart the engine; the short gap is bridged by
    /// the drain's silence handling. Engine work happens here (engine queue);
    /// state shared with the drain is routed through its queue.
    private func restartForConfigurationChange() {
        guard running else { return }
        let session = AVAudioSession.sharedInstance()
        radioAudioLog.warning("engine configuration changed; reinstalling input tap route=\(session.currentRoute.inputs.first?.portName ?? "?", privacy: .public) mode=\(session.mode.rawValue, privacy: .public)")
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        engine.stop()
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            // No input right now: fall back to the interruption machinery, which
            // retries with caps and reports to the user.
            resumeAfterInterruption()
            return
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            radioAudioLog.error("restart after configuration change failed: \(error.localizedDescription, privacy: .public)")
            resumeAfterInterruption()
            return
        }
        // Hand the new format to the tap: it owns the resampler and input rate now,
        // and the ring is empty (the engine was stopped), so the next callback
        // applies it safely.
        stateLock.lock()
        pendingFormat = format
        stateLock.unlock()
        installInputTap(format: format)
        lastTapDate = Date()
    }

    /// Logs the live session state — the smoking-gun record when the content
    /// watchdog fires: a reverted mode or a switched input port names the root
    /// cause; an unchanged configuration means the input unit itself degraded.
    func logSessionState(_ reason: String) {
        let session = AVAudioSession.sharedInstance()
        radioAudioLog.warning("\(reason, privacy: .public): mode=\(session.mode.rawValue, privacy: .public) category=\(session.category.rawValue, privacy: .public) input=\(session.currentRoute.inputs.first?.portName ?? "?", privacy: .public)")
    }

    func stop() {
        guard running else { return }
        running = false
        drainTimer?.cancel()
        drainTimer = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        radioAudioEngineQueue.async { [weak self] in
            guard let self else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func startDrain() {
        // Watchdog timer only: it watches tap staleness. All audio processing runs
        // in the tap callback itself; nothing on this queue touches the audio path.
        let timer = DispatchSource.makeTimerSource(queue: processingQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            self.checkEngineWatchdog()
        }
        drainTimer = timer
        timer.resume()
    }

    /// Restarts capture after the tap goes silent without an interruption notice,
    /// e.g. when the input is left wedged (running, but delivering no audio) by the
    /// session churn around a transmission. Taps arrive every ~20 ms when healthy, so
    /// 1.5 s of silence is conclusive; catching it inside the 2 s silence-bridging
    /// window keeps the reply cycle's slot timing intact without a re-anchor.
    private func checkEngineWatchdog() {
        guard running, !interrupted else { return }
        let now = Date()
        let staleness = now.timeIntervalSince(lastTapDate)
        if staleness < 1.0 {
            resumeAttempts = 0
        }
        guard now.timeIntervalSince(lastWatchdogAt) >= 1.0 else { return }
        lastWatchdogAt = now
        guard staleness > 1.5 else { return }
        radioAudioLog.warning("no audio for \(Int(staleness)) s; restarting capture")
        resumeAfterInterruption()
    }

    private func observeSessionChanges() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] notification in
            guard let self, self.running else { return }
            let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap { AVAudioSession.RouteChangeReason(rawValue: $0) }
            radioAudioLog.info("route change raw=\(raw ?? 999)")
            // Only stop when the input actually went away. Benign changes (the session
            // settling after activation, a category change, a cable being detected) used
            // to end reception immediately on a device, which looked like "decoding
            // stopped working".
            guard reason == .oldDeviceUnavailable else { return }
            self.processingQueue.async {
                self.stop()
                self.onError?("The audio input was disconnected. Start reception again to use the new input.")
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
            guard let self, self.running,
                  let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                radioAudioLog.warning("audio interruption began")
                self.interrupted = true
            case .ended:
                let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                let options = rawOptions.flatMap { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
                radioAudioLog.info("audio interruption ended shouldResume=\(options.contains(.shouldResume))")
                self.processingQueue.async {
                    self.resumeAfterInterruption()
                }
            @unknown default:
                break
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self, self.running else { return }
            radioAudioEngineQueue.async { [weak self] in
                self?.restartForConfigurationChange()
            }
        })
    }

    /// Reclaims the audio session after an interruption. Short gaps are bridged with
    /// silence so slot timing stays anchored to wall-clock; long gaps re-anchor the
    /// stream start instead (the FT8 decoder detects the jump and clears its
    /// history). The engine work runs on the engine queue; audio-path state is
    /// either written into the ring (thread-safe) or requested via stateLock for
    /// the tap to apply.
    private func resumeAfterInterruption() {
        guard running else { return }
        let gap = Date().timeIntervalSince(lastTapDate)
        let tapsStale = gap > 0.5
        interrupted = false
        if gap > 0.05 && gap <= 2.0 {
            let silence = [Float](repeating: 0, count: Int((gap * inputRate).rounded()))
            ring.write(silence, count: silence.count)
        } else if gap > 2.0 {
            stateLock.lock()
            reanchorRequested = true
            stateLock.unlock()
        }
        resumeAttempts += 1
        if resumeAttempts > 4 {
            stop()
            onError?("The audio input is unavailable. Start reception again.")
            return
        }
        radioAudioEngineQueue.async { [weak self] in
            guard let self, self.running else { return }
            do {
                if tapsStale {
                    radioAudioLog.warning("input wedged, restart attempt \(self.resumeAttempts)")
                }
                try AVAudioSession.sharedInstance().setActive(true)
                // A wedged engine reports isRunning while delivering no taps; when the
                // taps are stale, restart the engine outright so its I/O reconnects.
                if tapsStale && self.engine.isRunning {
                    self.engine.stop()
                }
                if !self.engine.isRunning {
                    try self.engine.start()
                }
                if gap > 0.05 {
                    radioAudioLog.info("capture resumed after \(String(format: "%.1f", gap), privacy: .public) s gap")
                }
            } catch {
                self.stop()
                self.onError?("Audio was interrupted and could not resume. Start reception again.")
            }
        }
    }
}

enum AudioServiceError: LocalizedError {
    case noInput
    var errorDescription: String? {
        switch self { case .noInput: return "No microphone input is available." }
    }
}

/// Standalone transmission playback for when the capture engine is NOT running
/// (TX from idle). While receiving, transmissions play through the capture engine
/// instead (`RadioAudioCaptureService.playTransmission`) so the audio session and
/// graph are never reconfigured mid-reception.
final class RadioAudioPlayer {
    private let engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let queue = radioAudioEngineQueue
    private var configuredFormat: AVAudioFormat?

    /// Plays mono payload audio on the left stereo channel. When `rightToneHz` is
    /// non-nil, a sine tone at that frequency is generated on the right channel as a
    /// PTT indicator for VOX cables (e.g. the DigiRig smartphone VOX cable).
    func play(left: [Float], rightToneHz: Double?, sampleRate: Double,
              completion: @escaping () -> Void, failure: @escaping (Error) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            do {
                try self.start(left: left, rightToneHz: rightToneHz, sampleRate: sampleRate, completion: completion)
            } catch {
                DispatchQueue.main.async { failure(error) }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, self.engine.isRunning || self.player.isPlaying else { return }
            self.teardown()
        }
    }

    private func start(left: [Float], rightToneHz: Double?, sampleRate: Double,
                       completion: @escaping () -> Void) throws {
        guard !left.isEmpty else {
            DispatchQueue.main.async { completion() }
            return
        }
        // No Bluetooth options are valid with the .playback category: both
        // .allowBluetoothHFP and .allowBluetoothA2DP make setCategory fail with
        // OSStatus -50 (paramErr) on a device. Deactivate first so the category
        // change never happens while the session is still active.
        let session = AVAudioSession.sharedInstance()
        try session.setActive(false)
        try session.setCategory(.playback, mode: .default)
        try session.setActive(true)
        // Attach and connect the player node once; reconnecting (or resetting the
        // engine) on every transmission drops the audio unit's I/O handlers, which
        // CoreAudio logs as "cannot add handler to 0 from 0".
        if !engine.attachedNodes.contains(player) { engine.attach(player) }
        if configuredFormat?.sampleRate != sampleRate {
            engine.disconnectNodeOutput(player)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                       channels: 2, interleaved: false)!
            engine.connect(player, to: engine.mainMixerNode, format: format)
            configuredFormat = format
        }
        let format = configuredFormat!
        let frameCount = left.count
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        if let channels = buffer.floatChannelData {
            let toneStep = rightToneHz.map { 2 * .pi * $0 / sampleRate } ?? 0
            for index in 0..<frameCount {
                channels[0][index] = left[index]
                channels[1][index] = rightToneHz == nil ? 0 : Float(sin(toneStep * Double(index)))
            }
        }
        engine.prepare()
        if !engine.isRunning { try engine.start() }
        player.scheduleBuffer(buffer) { [weak self] in
            DispatchQueue.main.async { completion() }
            self?.queue.async { self?.teardown() }
        }
        player.play()
    }

    private func teardown() {
        player.stop()
        engine.stop()
        // Release the session so the next category change (receive or transmit) never
        // runs while it is still active, which would fail with OSStatus -50.
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
