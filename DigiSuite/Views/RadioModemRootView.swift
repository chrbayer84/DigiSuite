import AVFoundation
import Combine
import CoreLocation
import os
import PhotosUI
import SwiftUI
import UIKit

private let sequenceLog = Logger(subsystem: "com.github.chrbayer84.DigiSuite", category: "sequence")

struct TextOverlayConfig: Equatable {
    var message = ""
    var color: Color = .white
    var fontName = "Menlo"
    var fontSize: Double = 14
    var style: OverlayFontStyle = .bold
    var headerPosition = CGPoint(x: 0.04, y: 0.04)

    static let fontOptions = ["Menlo", "Courier", "Courier New", "Helvetica", "Georgia"]

    func font() -> UIFont {
        let size = CGFloat(fontSize)
        let base = UIFont(name: fontName, size: size)
            ?? UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        var traits: UIFontDescriptor.SymbolicTraits = []
        if style == .bold || style == .boldItalic { traits.insert(.traitBold) }
        if style == .italic || style == .boldItalic { traits.insert(.traitItalic) }
        guard !traits.isEmpty, let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: size)
    }
}

enum OverlayFontStyle: String, CaseIterable {
    case regular = "Regular"
    case bold = "Bold"
    case italic = "Italic"
    case boldItalic = "Bold Italic"
}

final class LocationService: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var completion: ((Result<String, Error>) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    func requestGridSquare(completion: @escaping (Result<String, Error>) -> Void) {
        self.completion = completion
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            finish(.failure(LocationError.permissionDenied))
        @unknown default:
            finish(.failure(LocationError.permissionDenied))
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            manager.requestLocation()
        case .denied, .restricted:
            finish(.failure(LocationError.permissionDenied))
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let grid = Maidenhead.gridSquare(latitude: location.coordinate.latitude,
                                         longitude: location.coordinate.longitude)
        finish(.success(grid))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<String, Error>) {
        completion?(result)
        completion = nil
    }
}

enum LocationError: LocalizedError {
    case permissionDenied
    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Location permission is required to determine your grid square."
        }
    }
}

@MainActor
final class RadioModemViewModel: ObservableObject {
    @Published var status: ModemStatus = .idle
    @Published var listening = false
    @Published var transmitting = false
    @Published var selectedMode: RadioModeID = .ft8 {
        didSet {
            guard oldValue != selectedMode else { return }
            // Swap the pipeline decoder so a mode change made while listening takes
            // effect immediately instead of leaving the previous modem in place.
            receivePipeline.setMode(selectedMode)
            if listening {
                clearReceive()
            }
        }
    }
    @Published var sstvSubmode: SSTVMode =
        SSTVMode.named(UserDefaults.standard.string(forKey: "sstvSubmode") ?? "") ?? .robot36 {
        didSet { UserDefaults.standard.set(sstvSubmode.name, forKey: "sstvSubmode") }
    }
    @Published var liveImage: UIImage?
    @Published private(set) var pictureOffsetHz = 0
    @Published var waterfallRows: [[Float]] = []
    @Published private(set) var lastWaterfallRowAt: Date?
    @Published var decodedMessages: [DecodedText] = []
    @Published var inputName = "No input"
    @Published var inputIcon = "mic.fill"
    @Published var inputLevelDBFS: Double = -120
    @Published var errorMessage: String?
    @Published var pttToneEnabled: Bool = UserDefaults.standard.bool(forKey: "pttToneEnabled") {
        didSet { UserDefaults.standard.set(pttToneEnabled, forKey: "pttToneEnabled") }
    }
    @Published var pttToneFrequency: Double = {
        let stored = UserDefaults.standard.double(forKey: "pttToneFrequency")
        return (1000...15000).contains(stored) ? stored : 1000
    }() {
        didSet { UserDefaults.standard.set(pttToneFrequency, forKey: "pttToneFrequency") }
    }
    @Published var ft8TXPeriod: FT8TransmitPeriod =
        FT8TransmitPeriod(rawValue: UserDefaults.standard.string(forKey: "ft8TXPeriod") ?? "") ?? .even {
        didSet { UserDefaults.standard.set(ft8TXPeriod.rawValue, forKey: "ft8TXPeriod") }
    }
    @Published var ft8TXFrequency: Double = {
        let stored = UserDefaults.standard.double(forKey: "ft8TXFrequency")
        return (200...2999).contains(stored) ? stored : 1500
    }() {
        didSet { UserDefaults.standard.set(ft8TXFrequency, forKey: "ft8TXFrequency") }
    }
    @Published var callsign: String = UserDefaults.standard.string(forKey: "operatorCallsign") ?? "" {
        didSet { UserDefaults.standard.set(callsign, forKey: "operatorCallsign") }
    }
    @Published var gridsquare: String = UserDefaults.standard.string(forKey: "operatorGridsquare") ?? "" {
        didSet { UserDefaults.standard.set(gridsquare, forKey: "operatorGridsquare") }
    }
    @Published var isResolvingLocation = false
    @Published var locationError: String?
    @Published var dxCallsign = ""
    @Published var report = "-05"
    @Published var txMessageNumber = 1
    @Published private(set) var selectedTab = 0

    // FT8 auto-sequencing (WSJT-X-style): step = current Tx message 1-6, progress
    // drives the reply state machine, and the generation counter invalidates all
    // pending scheduled work when the sequence halts or re-arms.
    @Published private(set) var txSequenceActive = false
    private var txSequenceStep = 1
    private var txSequenceProgress = FT8QSOProgress.calling
    private var txSequenceGeneration = 0
    private var txSequenceLastDecode = Date()
    private let txWatchdogSeconds: TimeInterval = 6 * 60
    /// Whether the capture engine was running when the current transmission paused
    /// the decoder feed, so the resume re-opens the feed instead of doing a full
    /// (and session-churning) receive start.
    private var captureWasRunningBeforeTransmission = false
    /// Automatic restarts after the degraded-input watchdog fired; capped and reset
    /// by the first decode that proves the input recovered.
    private var degradedInputRestarts = 0
    private var lastDegradedRestartAt = Date.distantPast

    var ft8TXMessage: String { ft8Message(for: txMessageNumber) }

    /// The six standard FT8 messages, numbered like WSJT-X's genStdMsgs: Tx1 answers a
    /// CQ with our grid, Tx2/3 carry our report, Tx4/5/6 close the QSO. With a
    /// nonstandard (compound) own call, genStdMsgs switches to type-4 forms instead:
    /// Tx1 carries the compound call as clear text (so every station decodes it) and
    /// teaches its hash; RRR/73 use the base callsign.
    func ft8Message(for number: Int) -> String {
        let my = callsign.trimmingCharacters(in: .whitespaces)
        let myCall = my.isEmpty ? "<MYCALL>" : my
        let gridRaw = gridsquare.trimmingCharacters(in: .whitespaces)
        // FT8 messages carry the 4-character grid, like WSJT-X's my_grid().left(4).
        let grid = gridRaw.isEmpty ? "<MYGRID>" : String(gridRaw.prefix(4))
        let dxRaw = dxCallsign.trimmingCharacters(in: .whitespaces)
        let dx = dxRaw.isEmpty ? "<DXCALL>" : dxRaw.uppercased()
        let rptRaw = report.trimmingCharacters(in: .whitespaces)
        let rpt = rptRaw.isEmpty ? "-05" : rptRaw

        if !FT8Message.isStandardCallsign(myCall) {
            let dxBase = FT8Message.baseCallsign(of: dx)
            let myBase = FT8Message.baseCallsign(of: myCall)
            switch number {
            case 1: return "<\(dxBase)> \(myCall)"
            case 2: return "\(dxBase) <\(myCall)> \(rpt)"
            case 3: return "\(dxBase) <\(myCall)> R\(rpt)"
            case 4: return "\(dxBase) \(myBase) RRR"
            case 5: return "\(dxBase) \(myBase) 73"
            default: return "CQ \(myCall)"
            }
        }

        switch number {
        case 1: return "\(dx) \(myCall) \(grid)"
        case 2: return "\(dx) \(myCall) \(rpt)"
        case 3: return "\(dx) \(myCall) R\(rpt)"
        case 4: return "\(dx) \(myCall) RRR"
        case 5: return "\(dx) \(myCall) 73"
        default: return "CQ \(myCall) \(grid)"
        }
    }

    func selectTab(_ index: Int) {
        selectedTab = index
    }

    /// True when the operator's station identity is incomplete: FT8 replies need the
    /// callsign and at least a 4-character grid square.
    var needsStationIdentity: Bool {
        callsign.trimmingCharacters(in: .whitespaces).isEmpty
            || gridsquare.trimmingCharacters(in: .whitespaces).count < 4
    }

    @Published var stationSetupPresented = false
    private var pendingReply: DecodedText?

    // The partner's grid captured from their messages, for the QSO log entry.
    @Published private(set) var dxGrid: String?
    private var qsoStartedAt: Date?
    private var dxReport: String?
    @Published var qsoLogPresented = false
    private(set) var pendingQSO: QSORecord?

    /// Tapping a decoded message arms a WSJT-X-style auto-sequence: the app stays on
    /// the RX pane, transmits the reply in the next matching (opposite-parity) slot,
    /// returns to receive for the following period, and advances through the
    /// standard exchange until the QSO completes or the user halts. The state
    /// changes run without animation so the pane does not visibly reflow.
    func prepareReply(to message: DecodedText) {
        guard selectedMode == .ft8 else { return }
        if needsStationIdentity {
            // Without our callsign and grid no reply can be formed; collect the
            // station identity first and arm the reply once it is complete.
            pendingReply = message
            stationSetupPresented = true
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if !txSequenceActive {
                // A tap outside an active exchange starts a fresh QSO: note its start
                // time and clear the previous partner's report.
                qsoStartedAt = Date()
                dxReport = nil
            }
            if let dx = Self.extractDXCallsign(from: message.text, myCall: callsign) {
                dxCallsign = dx
            }
            if let grid = message.text.split(separator: " ").first(where: { FT8ReplyDecision.isFT8Grid(String($0)) }) {
                dxGrid = String(grid).uppercased()
            }
            let slot = Int(message.receivedAt.timeIntervalSince1970 / 15.0)
            ft8TXPeriod = slot % 2 == 0 ? .odd : .even
            ft8ProcessMessage(message, tapped: true)
        }
        beginTxSequence()
    }

    /// The station-identity sheet was confirmed: arm the reply the user attempted.
    func stationSetupSaved() {
        stationSetupPresented = false
        guard let pending = pendingReply else { return }
        pendingReply = nil
        guard !needsStationIdentity else { return }
        prepareReply(to: pending)
    }

    /// The station-identity sheet was dismissed without filling both fields.
    func stationSetupCancelled() {
        stationSetupPresented = false
        pendingReply = nil
    }

    /// Ports WSJT-X's processMessage reply decision (mainwindow.cpp): given a
    /// decoded message, pick the next standard Tx message and advance the QSO
    /// progress. Only messages addressed to my call from the DX partner drive the
    /// automatic advance; a tapped message falls back to "just work them" (Tx1).
    private func ft8ProcessMessage(_ message: DecodedText, tapped: Bool) {
        if let snr = message.snr {
            report = String(format: "%+03d", Int32(clamping: snr))
        }
        let outcome = FT8ReplyDecision.decide(message: message.text, myCall: callsign,
                                              dxCallsign: dxCallsign, progress: txSequenceProgress,
                                              tapped: tapped)
        switch outcome {
        case .step(let number, let progress):
            // Remember the partner's report to us (e.g. "R-15") for the QSO log
            // entry. Only a report that advances our reply (Tx3/Tx4) counts, so
            // other stations' reports on the band cannot leak into rst_rcvd.
            if number == 3 || number == 4,
               let last = message.text.split(separator: " ").last {
                var token = String(last).uppercased()
                if token.hasPrefix("R") { token.removeFirst() }
                if let value = Int(token), (-50...49).contains(value) {
                    dxReport = String(format: "%+03d", value)
                }
            }
            txSequenceStep = number
            txSequenceProgress = progress
            if progress == .report, let grid = message.text.split(separator: " ").last,
               FT8ReplyDecision.isFT8Grid(String(grid)) {
                // Their grid message: remember it for the QSO log entry.
                dxGrid = String(grid).uppercased()
            }
        case .complete:
            txSequenceStep = 6
            completeTxSequence()
        case .justWork:
            txSequenceStep = 1
            txSequenceProgress = .replying
        case .ignore:
            break
        }
    }

    // MARK: - FT8 auto-sequence engine

    /// Arms the alternating TX/RX cycle. Reception pauses while transmitting (the
    /// waterfall stops) and resumes just before each receiving period so replies
    /// decode in the RX pane. The user stays on the RX pane throughout.
    private func beginTxSequence() {
        guard selectedMode == .ft8 else { return }
        guard !callsign.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if transmitting {
            stopTransmissionAudio()
            transmitting = false
        }
        txSequenceGeneration += 1
        txSequenceActive = true
        txSequenceLastDecode = Date()
        status = .synchronizing
        sequenceLog.info("sequence armed period=\(self.ft8TXPeriod.rawValue, privacy: .public) step=\(self.txSequenceStep)")
        scheduleNextTxTransmission()
    }

    /// "Stop TX" button: halts the sequence and returns to receiving.
    func haltTxSequence() {
        guard txSequenceActive else { return }
        cancelTxSequence()
        status = listening ? .listening : .idle
        if !listening { resumeAfterTransmission() }
    }

    /// Halts the sequence without touching reception (used when RX stops, TX stops,
    /// or the QSO completes).
    private func cancelTxSequence() {
        qsoStartedAt = nil
        dxReport = nil
        guard txSequenceActive else { return }
        txSequenceActive = false
        txSequenceGeneration += 1
        stopTransmissionAudio()
        transmitting = false
    }

    private func completeTxSequence() {
        txSequenceActive = false
        txSequenceGeneration += 1
        if listening {
            status = .listening
        } else {
            status = .complete("QSO complete with \(dxCallsign)")
        }
        // Their 73 ended the exchange: offer the QSO for logging.
        qsoCompleted()
    }

    /// The QSO ended (their 73 received, or our 73 finished after their RRR/RR73):
    /// stage the record and offer it for logging. Confirming stores it in history as
    /// a single entity — decoded and sent lines are never stored.
    private func qsoCompleted() {
        guard !qsoLogPresented,
              !dxCallsign.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let trimmedReport = report.trimmingCharacters(in: .whitespaces)
        let trimmedGrid = gridsquare.trimmingCharacters(in: .whitespaces)
        pendingQSO = QSORecord(mode: .ft8, startedAt: qsoStartedAt, completedAt: Date(),
                              myCallsign: callsign.trimmingCharacters(in: .whitespaces).uppercased(),
                              myGrid: trimmedGrid.isEmpty ? nil : trimmedGrid,
                              dxCallsign: dxCallsign.trimmingCharacters(in: .whitespaces).uppercased(),
                              dxGrid: dxGrid,
                              report: trimmedReport.isEmpty ? nil : trimmedReport,
                              dxReport: dxReport)
        qsoLogPresented = true
    }

    /// "Log" in the QSO sheet: the completed exchange becomes one history entry.
    func qsoLogConfirmed() {
        qsoLogPresented = false
        if let qso = pendingQSO {
            history.add(.qso(qso))
        }
        pendingQSO = nil
        qsoStartedAt = nil
        dxReport = nil
    }

    /// "Discard" in the QSO sheet: nothing is stored.
    func qsoLogCancelled() {
        qsoLogPresented = false
        pendingQSO = nil
        qsoStartedAt = nil
        dxReport = nil
    }

    private func scheduleNextTxTransmission() {
        let generation = txSequenceGeneration
        let now = Date().timeIntervalSince1970
        // The slot containing 'now' can still carry the message: its 0.5 s lead-in may
        // lie ahead, or we may join early enough that the message ends before the next
        // slot's signals start (and the receiving station's DT stays in range).
        let currentStart = floor(now / 15.0) * 15.0
        let currentIndex = Int((currentStart / 15.0).rounded())
        let currentIsMine = (currentIndex % 2 == 0) == ft8TXPeriod.slotIsEven
        var boundary = currentStart
        if !currentIsMine || now >= currentStart + 2.5 {
            boundary = currentStart + 15.0
            let slotIndex = Int((boundary / 15.0).rounded())
            if (slotIndex % 2 == 0) != ft8TXPeriod.slotIsEven {
                boundary += 15.0
            }
        }
        // FT8 transmissions begin 0.5 s after the slot start; if that moment already
        // passed, start as soon as possible within the current slot.
        let fireAt = min(max(now, boundary + 0.5), boundary + 2.5)
        let delay = max(0, fireAt - now)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.fireTxSequenceStep(generation: generation, boundary: boundary)
        }
    }

    private func fireTxSequenceStep(generation: Int, boundary: Double) {
        guard generation == txSequenceGeneration, txSequenceActive else { return }
        guard Date().timeIntervalSince(txSequenceLastDecode) <= txWatchdogSeconds else {
            cancelTxSequence()
            errorMessage = "Transmitting halted: no decodes for \(Int(txWatchdogSeconds / 60)) minutes."
            status = .error("TX watchdog")
            if !listening { resumeAfterTransmission() }
            return
        }
        txMessageNumber = txSequenceStep
        let message = ft8TXMessage
        let frequency = ft8TXFrequency
        let rightToneHz: Double? = pttToneEnabled ? pttToneFrequency : nil
        sequenceLog.info("sequence fire step=\(self.txSequenceStep) slot=\(Int(boundary))")
        // Always gate the decoder feed for the transmission: a capture left feeding
        // through the player's session change comes back wedged (no taps) and eats
        // the cycle. The capture engine itself keeps running so the session is never
        // reconfigured, and the transmission plays through it.
        pauseReceiveForTransmission()
        transmitting = true
        status = .receiving(mode: "Transmitting FT8", line: 0, totalLines: 0)
        recordOwnTransmission(message, at: Date(timeIntervalSince1970: boundary))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let samples = (try? FT8Encoder.encode(message: message, sampleRate: 12_000,
                                                  amplitude: 0.35, frequency: frequency)) ?? []
            DispatchQueue.main.async { [weak self] in
                guard let self, self.txSequenceActive, self.txSequenceGeneration == generation else { return }
                guard !samples.isEmpty else {
                    self.cancelTxSequence()
                    self.errorMessage = "Could not encode the FT8 message."
                    self.status = .error("FT8 encode failed")
                    sequenceLog.warning("sequence encode failed")
                    if !self.listening { self.resumeAfterTransmission() }
                    return
                }
                self.transmitAudio(left: samples, rightToneHz: rightToneHz,
                                 completion: { [weak self] in
                                     DispatchQueue.main.async {
                                         self?.txSequenceTransmissionDidFinish(generation: generation)
                                     }
                                 },
                                 failure: { [weak self] error in
                                     DispatchQueue.main.async {
                                         guard let self else { return }
                                         self.cancelTxSequence()
                                         self.errorMessage = error.localizedDescription
                                         self.status = .error(error.localizedDescription)
                                         sequenceLog.warning("sequence TX failed: \(error.localizedDescription, privacy: .public)")
                                         if !self.listening { self.resumeAfterTransmission() }
                                     }
                                 })
            }
        }
    }

    /// After a transmitted message: resume reception just before the DX station's
    /// next slot so the reply decodes, and arm the following transmission.
    private func txSequenceTransmissionDidFinish(generation: Int) {
        guard generation == txSequenceGeneration else { return }
        transmitting = false
        // The DX station transmits in the parity opposite to ours.
        let stationEven = !ft8TXPeriod.slotIsEven
        let now = Date().timeIntervalSince1970
        var rx = ceil(now / 15.0) * 15.0
        let rxIndex = Int((rx / 15.0).rounded())
        if (rxIndex % 2 == 0) != stationEven {
            rx += 15.0
        }
        let resumeDelay = max(0, rx - 1.8 - now)
        sequenceLog.info("sequence TX done; resume at rx=\(Int(rx))")
        DispatchQueue.main.asyncAfter(deadline: .now() + resumeDelay) { [weak self] in
            guard let self, self.txSequenceGeneration == generation else { return }
            if !self.listening { self.resumeAfterTransmission() }
        }
        // Our 73 (Tx5) completes the exchange — their RRR or RR73 was the trigger:
        // stop transmitting and offer the QSO for logging. The RX resume above is
        // kept alive so their sign-off still decodes.
        if txSequenceStep == 5 {
            txSequenceActive = false
            status = .complete("QSO complete with \(dxCallsign)")
            qsoCompleted()
            return
        }
        guard txSequenceActive else { return }
        let tx = rx + 15.0 + 0.5
        let txDelay = max(0, tx - now)
        DispatchQueue.main.asyncAfter(deadline: .now() + txDelay) { [weak self] in
            guard let self else { return }
            self.fireTxSequenceStep(generation: generation, boundary: tx)
        }
    }

    /// Our own transmissions join the decoded pane, in red, like WSJT-X's band
    /// activity display.
    private func recordOwnTransmission(_ text: String, at slotDate: Date) {
        decodedMessages.append(DecodedText(mode: .ft8, receivedAt: slotDate, text: text, sentByMe: true))
    }

    static func extractDXCallsign(from text: String, myCall: String) -> String? {
        let tokens = text.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return nil }
        if tokens[0] == "CQ" {
            for token in tokens.dropFirst() where isCallsignLike(token) {
                return token.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            }
            return nil
        }
        if tokens.count >= 2 {
            let sender = tokens[1]
            let chosen = (sender == myCall && !tokens[0].isEmpty) ? tokens[0] : sender
            return chosen.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        }
        return nil
    }

    private static func isCallsignLike(_ token: String) -> Bool {
        let stripped = token.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        let chars = Array(stripped)
        guard chars.contains(where: { $0.isLetter }), chars.contains(where: { $0.isNumber }) else { return false }
        if chars.count == 4,
           chars[0] >= "A", chars[0] <= "R",
           chars[1] >= "A", chars[1] <= "R",
           chars[2].isNumber, chars[3].isNumber {
            return false  // a grid square, not a callsign
        }
        return true
    }

    let history = RadioHistoryStore()
    private let capture = RadioAudioCaptureService()
    private let player = RadioAudioPlayer()
    private let receivePipeline = RadioReceivePipeline()
    private let decodeQueue = DispatchQueue(label: "radio.receive.decode", qos: .userInitiated)
    private let locationService = LocationService()
    private var activePictureID: UUID?
    private var activePictureWidth = 320
    private var activePictureHeight = 240
    private var imageBytes = Data(repeating: 0, count: 320 * 240 * 4)

    init() {
        let pipeline = receivePipeline
        let decodeQueue = self.decodeQueue
        // Results from the decode queue are coalesced into at most one pending
        // main-thread flush: publishing per 10 ms chunk flooded the UI and made
        // the waterfall choppy, especially during decode bursts.
        let flushLock = NSLock()
        var pendingRows: [SpectrumRow] = []
        var pendingEvents: [ReceiveEvent] = []
        var flushScheduled = false
        let capture = self.capture
        capture.onAudio = { [weak self, weak capture] chunk in
            guard let self, let capture else { return }
            decodeQueue.async {
                let output = pipeline.process(chunk)
                capture.noteDecodeConsumed(upTo: chunk.startSample + Int64(chunk.samples.count))
                // Decodes drive the auto-sequence's slot decisions: deliver them
                // straight to the main queue (queue semantics). They previously rode
                // the UI flush's asyncAfter timer, which on device ran tens of
                // seconds late under load — the RRR was decoded on time but applied
                // only after the next fire had already re-sent the previous step.
                var urgent: [ReceiveEvent] = []
                var relaxed: [ReceiveEvent] = []
                for event in output.events {
                    if case .decodedText = event { urgent.append(event) } else { relaxed.append(event) }
                }
                if !urgent.isEmpty {
                    DispatchQueue.main.async {
                        self.apply(urgent)
                    }
                }
                flushLock.lock()
                pendingRows.append(contentsOf: output.spectrumRows)
                pendingEvents.append(contentsOf: relaxed)
                let shouldScheduleFlush = !flushScheduled
                flushScheduled = true
                flushLock.unlock()
                guard shouldScheduleFlush else { return }
                // Flush at most every 100 ms: a flush per 10 ms chunk kept the UI
                // thread and the waterfall redraw pipeline saturated.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    flushLock.lock()
                    let rows = pendingRows
                    let events = pendingEvents
                    pendingRows.removeAll()
                    pendingEvents.removeAll()
                    flushScheduled = false
                    flushLock.unlock()
                    for row in rows {
                        self.waterfallRows.insert(row.decibels, at: 0)
                    }
                    if !rows.isEmpty {
                        self.lastWaterfallRowAt = Date()
                    }
                    // One display line per second (SpectrumAnalyzer hop x hopsPerLine),
                    // so 180 rows keeps ~3 minutes of history on screen.
                    if self.waterfallRows.count > 180 {
                        self.waterfallRows.removeLast(self.waterfallRows.count - 180)
                    }
                    self.apply(events)
                }
            }
        }
        capture.onLevel = { [weak self] peak in
            DispatchQueue.main.async {
                self?.inputLevelDBFS = peak > 0 ? 20.0 * log10(Double(peak)) : -120
            }
        }
        capture.onError = { [weak self] message in
            DispatchQueue.main.async {
                guard let self else { return }
                self.apply(self.receivePipeline.reset())
                self.listening = false
                self.status = .error(message)
                self.errorMessage = message
            }
        }
        capture.onDegradedInput = { [weak self] reason in
            DispatchQueue.main.async {
                self?.restartCaptureForDegradedInput(reason: reason)
            }
        }
        inputName = Self.activeInputName
    }

    deinit {
        capture.stop()
        player.stop()
    }

    private static var activeInputName: String {
        AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "No input selected"
    }

    private static var activeInputIcon: String {
        switch AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType {
        case .headphones: return "headphones"
        case .usbAudio: return "cable.connector"
        default: return "mic.fill"
        }
    }

    func startReceive() {
        guard !listening else { return }
        guard selectedMode.supportsReceive else { return }
        RadioAudioCaptureService.requestPermission { [weak self] allowed in
            DispatchQueue.main.async {
                guard let self else { return }
                guard allowed else {
                    self.errorMessage = "Microphone access is required to receive. Enable it in Settings."
                    self.status = .error("Microphone permission denied")
                    return
                }
                self.receivePipeline.setMode(self.selectedMode)
                self.apply(self.receivePipeline.reset())
                self.activePictureID = nil
                // A receive start always opens the feed (e.g. RX tapped while a
                // transmission holds the capture suppressed).
                self.capture.setSuppressed(false)
                self.capture.start { [weak self] result in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        switch result {
                        case .success:
                            let rate = self.capture.inputSampleRate
                            self.inputName = rate > 0 ? "\(Int((rate / 1000).rounded())) kHz" : Self.activeInputName
                            self.inputIcon = Self.activeInputIcon
                            self.listening = true
                            self.status = .listening
                        case .failure(let error):
                            self.errorMessage = error.localizedDescription
                            self.status = .error(error.localizedDescription)
                        }
                    }
                }
            }
        }
    }

    func stopReceive() {
        cancelTxSequence()
        captureWasRunningBeforeTransmission = false
        degradedInputRestarts = 0
        capture.setSuppressed(false)
        capture.stop()
        apply(receivePipeline.reset())
        listening = false
        inputLevelDBFS = -120
        status = .idle
    }

    /// Pauses the decoder feed for a transmission WITHOUT stopping the capture or
    /// touching the audio session: the engine, tap, and drain keep running (their
    /// output is dropped on the floor), so the session never reconfigures across the
    /// TX/RX cycle. That per-cycle reconfiguration is what left the input degraded on
    /// device — taps flowing, radio audio gone until reception was restarted by hand.
    /// The waterfall keeps its rows and simply stops advancing while we transmit.
    private func pauseReceiveForTransmission() {
        captureWasRunningBeforeTransmission = capture.isRunning
        if capture.isRunning {
            capture.setSuppressed(true)
        }
        apply(receivePipeline.reset())
        listening = false
        inputLevelDBFS = -120
    }

    /// Resumes reception after a transmission. The capture engine was left running
    /// (only its feed was suppressed), so this just re-opens the feed and re-anchors
    /// the decoder; a transmission that started from idle (no capture) falls back to
    /// a full receive start.
    private func resumeAfterTransmission() {
        if captureWasRunningBeforeTransmission {
            capture.setSuppressed(false)
            apply(receivePipeline.reset())
            listening = true
            status = .listening
            sequenceLog.info("reception resumed after transmission")
        } else {
            startReceive()
        }
        captureWasRunningBeforeTransmission = false
    }

    /// All transmit audio funnels through here: while the capture engine runs, the
    /// transmission plays through it (the player has been connected since engine
    /// start, so there are no session or graph changes mid-reception); otherwise the
    /// standalone player configures a .playback session.
    private func transmitAudio(left: [Float], rightToneHz: Double?,
                               completion: @escaping () -> Void, failure: @escaping (Error) -> Void) {
        if capture.isRunning {
            capture.playTransmission(left: left, rightToneHz: rightToneHz,
                                     completion: completion, failure: failure)
        } else {
            player.play(left: left, rightToneHz: rightToneHz, sampleRate: 12_000,
                        completion: completion, failure: failure)
        }
    }

    /// Stops transmit audio regardless of which engine was playing it.
    private func stopTransmissionAudio() {
        capture.stopTransmission()
        player.stop()
    }

    /// The capture pipeline is losing sustained audio (ring overflow) or its content
    /// shows the degraded-input signature — both are failure modes that recover only
    /// on a full session teardown and restart, exactly like tapping Stop and RX by
    /// hand. Capped so a misdetection cannot restart-loop the capture; the counter
    /// resets as soon as a real decode proves the input recovered.
    private func restartCaptureForDegradedInput(reason: String) {
        guard listening, !transmitting else { return }
        // Cooldown: give a restart time to prove itself before trusting another
        // trigger (the loss accumulator resets at start, so a re-trigger this soon
        // means the restart itself has not settled).
        guard Date().timeIntervalSince(lastDegradedRestartAt) > 30 else { return }
        degradedInputRestarts += 1
        lastDegradedRestartAt = Date()
        guard degradedInputRestarts <= 3 else {
            sequenceLog.error("input still degraded after \(self.degradedInputRestarts - 1) restarts; giving up")
            return
        }
        capture.logSessionState(reason)
        sequenceLog.error("restarting capture: \(reason, privacy: .public) (attempt \(self.degradedInputRestarts))")
        capture.stop()
        apply(receivePipeline.reset())
        listening = false
        inputLevelDBFS = -120
        startReceive()
    }

    func clearReceive() {
        apply(receivePipeline.reset())
        activePictureID = nil
        activePictureWidth = 320
        activePictureHeight = 240
        liveImage = nil
        imageBytes = Data(repeating: 0, count: 320 * 240 * 4)
        decodedMessages.removeAll()
        waterfallRows.removeAll()
        status = listening ? .listening : .idle
    }

    func useCurrentLocation() {
        guard !isResolvingLocation else { return }
        isResolvingLocation = true
        locationError = nil
        locationService.requestGridSquare { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isResolvingLocation = false
                switch result {
                case .success(let grid):
                    self.gridsquare = grid
                case .failure(let error):
                    self.locationError = error.localizedDescription
                }
            }
        }
    }

    func transmit(image: UIImage, overlay: TextOverlayConfig) {
        guard selectedMode == .robot36, !transmitting else { return }
        if listening { stopReceive() }
        let sstv = sstvSubmode
        guard let rgba = Self.overlayRGBA(base: image, config: overlay,
                                          callsign: callsign, gridsquare: gridsquare,
                                          width: sstv.width, height: sstv.height) else {
            errorMessage = "Could not prepare the selected image for \(sstv.name)."
            return
        }
        transmitting = true
        status = .synchronizing
        let transmitter = SSTVTransmitter(sstvMode: sstv)
        let rightToneHz: Double? = pttToneEnabled ? pttToneFrequency : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self, transmitter] in
            let samples = (try? transmitter.encode(rgba, sampleRate: 12_000, amplitude: 0.35)) ?? []
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.transmitting else { return }
                guard !samples.isEmpty else {
                    self.transmitting = false
                    self.errorMessage = "Could not encode the \(sstv.name) image."
                    return
                }
                self.status = .receiving(mode: "Transmitting \(sstv.name)", line: 0, totalLines: sstv.lines)
                self.transmitAudio(left: samples, rightToneHz: rightToneHz,
                                 completion: { [weak self] in
                                     DispatchQueue.main.async {
                                         self?.transmitting = false
                                         self?.status = .complete("\(sstv.name) audio sent")
                                     }
                                 },
                                 failure: { [weak self] error in
                                     DispatchQueue.main.async {
                                         self?.transmitting = false
                                         self?.errorMessage = error.localizedDescription
                                         self?.status = .error(error.localizedDescription)
                                     }
                                 })
            }
        }
    }

    func transmitFT8(message: String) {
        guard selectedMode == .ft8, !transmitting else { return }
        if listening { stopReceive() }
        transmitting = true
        status = .synchronizing
        let frequency = ft8TXFrequency
        let periodIsEven = ft8TXPeriod.slotIsEven
        let rightToneHz: Double? = pttToneEnabled ? pttToneFrequency : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let samples = (try? FT8Encoder.encode(message: message, sampleRate: 12_000,
                                                  amplitude: 0.35, frequency: frequency)) ?? []
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.transmitting else { return }
                guard !samples.isEmpty else {
                    self.transmitting = false
                    self.errorMessage = "Could not encode the FT8 message."
                    return
                }
                let now = Date().timeIntervalSince1970
                var boundary = ceil(now / 15.0) * 15.0
                let slotIndex = Int((boundary / 15.0).rounded())
                if (slotIndex % 2 == 0) != periodIsEven {
                    boundary += 15.0
                }
                // FT8 transmissions begin 0.5 s after the start of the period.
                let delay = max(0, boundary + 0.5 - now)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.transmitting else { return }
                     self.status = .receiving(mode: "Transmitting FT8", line: 0, totalLines: 0)
                     self.transmitAudio(left: samples, rightToneHz: rightToneHz,
                                      completion: { [weak self] in
                                          DispatchQueue.main.async {
                                              self?.transmitting = false
                                              self?.status = .complete("FT8 message sent")
                                          }
                                      },
                                     failure: { [weak self] error in
                                         DispatchQueue.main.async {
                                             self?.transmitting = false
                                             self?.errorMessage = error.localizedDescription
                                             self?.status = .error(error.localizedDescription)
                                         }
                                     })
                }
            }
        }
    }

    func stopTransmit() {
        cancelTxSequence()
        stopTransmissionAudio()
        transmitting = false
        // A sequence transmission suppressed the feed instead of stopping the capture;
        // re-open it so reception continues without a manual restart.
        if !listening, captureWasRunningBeforeTransmission {
            resumeAfterTransmission()
            return
        }
        status = listening ? .listening : .idle
    }

    private func apply(_ events: [ReceiveEvent]) {
        for event in events {
            switch event {
            case .status(let newStatus): status = newStatus
            case .pictureStarted(let id, _, let width, let height, let offset):
                activePictureID = id
                activePictureWidth = width
                activePictureHeight = height
                pictureOffsetHz = offset
                imageBytes = Data(repeating: 0, count: width * height * 4)
                liveImage = nil
            case .pictureRows(let id, let from, let count, let rgba):
                guard id == activePictureID else { continue }
                let rowStride = activePictureWidth * 4
                let start = from * rowStride
                let end = min(imageBytes.count, start + count * rowStride)
                if end > start, rgba.count >= end - start {
                    imageBytes.replaceSubrange(start..<end, with: rgba.prefix(end - start))
                    liveImage = Self.makeImage(imageBytes, width: activePictureWidth, height: activePictureHeight)
                }
            case .pictureFinished(let picture):
                activePictureID = nil
                liveImage = Self.makeImage(picture.rgba, width: picture.width, height: picture.height)
                history.add(.picture(picture))
            case .decodedText(let message):
                decodedMessages.append(message)
                // History keeps only completed SSTV pictures and completed QSOs —
                // decoded and sent lines stay in the RX pane only.
                if Date().timeIntervalSince(lastDegradedRestartAt) > 60 {
                    degradedInputRestarts = 0
                }
                if txSequenceActive, message.mode == .ft8 {
                    // WSJT-X's watchdog: activity keeps the auto-sequence alive.
                    txSequenceLastDecode = Date()
                    ft8ProcessMessage(message, tapped: false)
                }
            }
        }
    }

    private static func rgbaData(_ image: UIImage, width: Int, height: Int) -> Data? {
        guard let source = image.cgImage else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let didDraw = bytes.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let context = CGContext(data: rawBuffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard didDraw else { return nil }
        return Data(bytes)
    }

    /// Composes the transmit image with the configured overlay text, returning
    /// RGBA bytes at the selected SSTV mode's size.
    private static func overlayRGBA(base: UIImage, config: TextOverlayConfig,
                                    callsign rawCallsign: String, gridsquare rawGridsquare: String,
                                    width: Int, height: Int) -> Data? {
        let callsign = rawCallsign.trimmingCharacters(in: .whitespaces)
        let gridsquare = rawGridsquare.trimmingCharacters(in: .whitespaces)
        let message = config.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !callsign.isEmpty || !gridsquare.isEmpty || !message.isEmpty else {
            return rgbaData(base, width: width, height: height)
        }
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let textColor = UIColor(config.color)
        let headerFont = config.font()
        let messageFont = UIFont(descriptor: config.font().fontDescriptor, size: max(9, CGFloat(config.fontSize) - 2))
        let composed = renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            base.draw(in: CGRect(origin: .zero, size: size))
            let origin = CGPoint(x: config.headerPosition.x * CGFloat(width),
                                 y: config.headerPosition.y * CGFloat(height))
            var nextY = origin.y
            let lineAttrs: [NSAttributedString.Key: Any] = [.font: headerFont, .foregroundColor: textColor]
            if !callsign.isEmpty {
                let textSize = callsign.size(withAttributes: lineAttrs)
                context.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.6).cgColor)
                context.cgContext.fill(CGRect(x: origin.x - 4, y: nextY - 2,
                                              width: textSize.width + 8, height: textSize.height + 4))
                callsign.draw(at: CGPoint(x: origin.x, y: nextY), withAttributes: lineAttrs)
                nextY += textSize.height + 4
            }
            if !gridsquare.isEmpty {
                let textSize = gridsquare.size(withAttributes: lineAttrs)
                context.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.6).cgColor)
                context.cgContext.fill(CGRect(x: origin.x - 4, y: nextY - 2,
                                              width: textSize.width + 8, height: textSize.height + 4))
                gridsquare.draw(at: CGPoint(x: origin.x, y: nextY), withAttributes: lineAttrs)
                nextY += textSize.height + 4
            }
            if !message.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [.font: messageFont, .foregroundColor: textColor]
                let availableWidth = CGFloat(width) - max(4, origin.x)
                let bounding = CGSize(width: availableWidth, height: CGFloat(height) - nextY)
                let messageRect = message.boundingRect(with: bounding,
                                                       options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                       attributes: attrs, context: nil)
                context.cgContext.setFillColor(UIColor.black.withAlphaComponent(0.6).cgColor)
                context.cgContext.fill(CGRect(x: origin.x - 4, y: nextY - 2,
                                              width: min(messageRect.width + 8, availableWidth),
                                              height: messageRect.height + 4))
                message.draw(with: CGRect(x: origin.x, y: nextY, width: availableWidth, height: CGFloat(height) - nextY),
                             options: [.usesLineFragmentOrigin, .usesFontLeading],
                             attributes: attrs, context: nil)
            }
        }
        return rgbaData(composed, width: width, height: height)
    }

    static func overlayPreview(base: UIImage, config: TextOverlayConfig,
                              callsign: String, gridsquare: String,
                              width: Int, height: Int) -> UIImage? {
        guard let rgba = overlayRGBA(base: base, config: config,
                                    callsign: callsign, gridsquare: gridsquare,
                                    width: width, height: height) else { return nil }
        return makeImage(rgba, width: width, height: height)
    }

    static func makeImage(_ data: Data, width: Int, height: Int) -> UIImage? {
        guard data.count >= width * height * 4,
              let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

struct RadioModemRootView: View {
    @StateObject private var model = RadioModemViewModel()

    var body: some View {
        TabView(selection: Binding(
            get: { model.selectedTab },
            set: { model.selectTab($0) }
        )) {
            ReceiveTab(model: model, onSelectMessage: { model.prepareReply(to: $0) })
                .tabItem { Label("Receive", systemImage: "waveform") }
                .tag(0)
            TransmitTab(model: model)
                .tabItem { Label("Transmit", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(1)
            HistoryTab(store: model.history, model: model)
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(2)
            SettingsTab(model: model)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(3)
        }
        .tint(.cyan)
        .preferredColorScheme(.dark)
        .alert("Radio Modem", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if model.listening { model.stopReceive() }
            if model.transmitting { model.stopTransmit() }
        }
    }
}

private struct UTCClock: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(Self.format(context.date))
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private static func format(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "%02d:%02d:%02dz",
                      Int32(parts.hour ?? 0), Int32(parts.minute ?? 0), Int32(parts.second ?? 0))
    }
}

/// RX/TX button label that clearly indicates the active (listening/transmitting)
/// state: muted when idle, vivid with a white ring and glow when active.
private struct RadioButtonLabel: View {
    let text: String
    let isActive: Bool
    let color: Color
    var fillWidth: Bool = false

    var body: some View {
        Text(text)
            .font(.headline.weight(.bold))
            .foregroundStyle(.white)
            .frame(minWidth: fillWidth ? nil : 56, maxWidth: fillWidth ? .infinity : nil)
            .padding(.vertical, fillWidth ? 10 : 8)
            .padding(.horizontal, fillWidth ? 0 : 14)
            .background(isActive ? color : color.opacity(0.55))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(.white, lineWidth: isActive ? 2 : 0)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: isActive ? color.opacity(0.8) : .clear, radius: isActive ? 6 : 0)
            // Change state instantly; animating the label under an ambient animation
            // (e.g. a tab transition) makes UIKit log layout "decomposition" warnings.
            .animation(nil, value: isActive)
    }
}

private struct ReceiveTab: View {
    @ObservedObject var model: RadioModemViewModel
    var onSelectMessage: (DecodedText) -> Void
    @State private var showLevelHelp = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                HStack {
                    Picker("Mode", selection: $model.selectedMode) {
                        ForEach(ModemDescriptor.all) { modem in
                            Text(modem.id.title).tag(modem.id).disabled(!modem.receiveEnabled)
                        }
                    }
                    .pickerStyle(.menu)
                    Spacer()
                    if model.txSequenceActive {
                        Button {
                            model.haltTxSequence()
                        } label: {
                            RadioButtonLabel(text: "Stop TX", isActive: model.transmitting, color: .red)
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        model.listening ? model.stopReceive() : model.startReceive()
                    } label: {
                        RadioButtonLabel(text: model.listening ? "Stop" : "RX", isActive: model.listening, color: .green)
                    }
                    .buttonStyle(.plain)
                    Button("Clear", systemImage: "trash") { model.clearReceive() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                }
                HStack {
                    Circle().fill(model.listening ? .green : .gray).frame(width: 8, height: 8)
                    Text(statusLabel(model.status)).font(.caption).foregroundStyle(.secondary)
                    if model.listening {
                        Text(levelText)
                            .font(.caption2).monospacedDigit().lineLimit(1)
                            .foregroundStyle(levelColor)
                    }
                    if model.listening, let lastRows = model.lastWaterfallRowAt,
                       let lag = Optional(Date().timeIntervalSince(lastRows)), lag > 2 {
                        Text("waterfall stalled \(Int(lag)) s")
                            .font(.caption2).lineLimit(1)
                            .foregroundStyle(.red)
                    }
                    Button {
                        showLevelHelp = true
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Audio level guidance")
                    Spacer()
                    Label(model.inputName, systemImage: model.inputIcon)
                        .font(.caption2).lineLimit(1).foregroundStyle(.secondary)
                }
                GeometryReader { geometry in
                    if geometry.size.width >= 680 {
                        HStack(spacing: 12) { outputPane; waterfallPane }
                    } else {
                        VStack(spacing: 12) { outputPane; waterfallPane }
                    }
                }
            }
            .padding()
            .sheet(isPresented: $showLevelHelp) { levelHelp }
            .navigationTitle("Radio Modem")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    UTCClock()
                }
            }
        }
        .sheet(isPresented: $model.stationSetupPresented) {
            StationSetupSheet(model: model)
        }
        .sheet(isPresented: $model.qsoLogPresented) {
            QSOLogSheet(model: model)
        }
    }

    @ViewBuilder
    private var outputPane: some View {
        if model.selectedMode.isTextMode {
            textPane
        } else {
            picturePane
        }
    }

    private var textPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            paneTitle("Decoded", detail: model.decodedMessages.isEmpty ? "Waiting for a message" : "\(model.decodedMessages.count) message(s)")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.decodedMessages) { message in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(message.receivedAt.formatted(date: .omitted, time: .standard))
                                    .font(.caption).foregroundStyle(.gray).monospacedDigit()
                                Text(message.sentByMe ? "TX" : (message.snr.map { "\($0) dB" } ?? ""))
                                    .font(.caption).foregroundStyle(.gray).monospacedDigit()
                                    .frame(minWidth: 44, alignment: .trailing)
                                if message.sentByMe {
                                    Text(message.text)
                                        .font(.system(.body, design: .monospaced))
                                        .foregroundStyle(.red)
                                } else {
                                    Text(Self.highlighted(message.text, myCall: model.callsign))
                                        .font(.system(.body, design: .monospaced))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if !message.sentByMe { onSelectMessage(message) }
                            }
                            .id(message.id)
                        }
                    }
                    .padding(10)
                }
                .onChange(of: model.decodedMessages.last?.id) { _, lastID in
                    guard let lastID else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
            .background(Color.white)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray, lineWidth: 1))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Renders the message with the operator's own callsign highlighted red (white
    /// text), as WSJT-X does for messages mentioning your call.
    static func highlighted(_ text: String, myCall: String) -> AttributedString {
        let target = myCall.trimmingCharacters(in: .whitespaces).uppercased()
        let tokens = text.split(separator: " ", omittingEmptySubsequences: false)
        var result = AttributedString("")
        for (index, token) in tokens.enumerated() {
            var piece = AttributedString(String(token))
            let bare = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            if !target.isEmpty && bare.uppercased() == target {
                piece.backgroundColor = .red
                piece.foregroundColor = .white
            } else {
                piece.foregroundColor = .black
            }
            result.append(piece)
            if index < tokens.count - 1 {
                var space = AttributedString(" ")
                space.foregroundColor = .black
                result.append(space)
            }
        }
        return result
    }

    private var picturePane: some View {
        VStack(alignment: .leading, spacing: 8) {
            paneTitle("Robot 36", detail: model.liveImage == nil ? "Waiting for VIS 8" : "320 × 240 · offset \(model.pictureOffsetHz) Hz")
            ZStack {
                Color.black
                if let image = model.liveImage {
                    Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "photo").font(.system(size: 42)).foregroundStyle(.gray)
                        Text("Received SSTV image appears here").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.12)))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var waterfallPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            paneTitle("Audio Waterfall", detail: "0–3 kHz · newest at top")
            WaterfallCanvas(rows: model.waterfallRows)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.12)))
                .overlay(alignment: .bottom) {
                    HStack { Text("0 Hz"); Spacer(); Text("1.5 kHz"); Spacer(); Text("3 kHz") }
                        .font(.system(size: 9, design: .monospaced)).foregroundStyle(.white.opacity(0.7))
                        .padding(5).background(.black.opacity(0.45))
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func paneTitle(_ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer(minLength: 8)
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func statusLabel(_ status: ModemStatus) -> String {
        switch status {
        case .idle: return "Idle"
        case .listening: return "Listening for \(model.selectedMode.title)"
        case .synchronizing: return "Synchronizing"
        case .receiving(let mode, let line, let total):
            return total > 0 ? "\(mode) · line \(line)/\(total)" : mode
        case .complete(let text): return text
        case .error(let text): return text
        }
    }

    /// Live input peak, so it is visible whether the radio audio reaches the app,
    /// is too quiet, or is clipping (which destroys modem tones).
    private var levelText: String {
        guard model.listening else { return "" }
        if model.inputLevelDBFS <= -90 { return "no audio" }
        return "\(Int(model.inputLevelDBFS.rounded())) dBFS"
    }

    private var levelColor: Color {
        if model.inputLevelDBFS >= -1 { return .red }       // clipping
        if model.inputLevelDBFS > -70 { return .green }
        return .secondary
    }

    private var levelHelp: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("1. With no signal on the radio, tune the radio's AF volume until the level meter reads around −45 dBFS.")
                        .padding(.bottom, -4)
                    Text("Anywhere from −60 to −35 dBFS works. A lower floor is fine as long as signals still stand clearly above it.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("2. Strong signals should peak below −6 dBFS. If the meter turns red, turn the radio's volume down — clipping distorts the tones and blocks decoding.")
                    Divider()
                    Text("Transmit: with an audio interface cable, the PTT tone follows the iPhone's output volume. If the radio does not key, raise that volume until it keys reliably.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Audio Level Setup")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
    }
}

private struct WaterfallCanvas: View {
    let rows: [[Float]]

    var body: some View {
        Canvas { context, size in
            guard !rows.isEmpty else { context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black)); return }
            // One path per quantized palette bucket (~30 fills per frame) instead of a
            // fill and a Color allocation per cell, which saturated the render
            // pipeline and made the waterfall chug after a few minutes.
            var paths: [Int: Path] = [:]
            let rowHeight = size.height / CGFloat(max(1, rows.count))
            for (rowIndex, row) in rows.enumerated() {
                let y = CGFloat(rowIndex) * rowHeight
                let binWidth = size.width / CGFloat(max(1, row.count))
                for (binIndex, value) in row.enumerated() {
                    let rect = CGRect(x: CGFloat(binIndex) * binWidth, y: y,
                                      width: binWidth + 0.5, height: rowHeight + 0.5)
                    paths[WaterfallPalette.bucketIndex(level: value), default: Path()].addRect(rect)
                }
            }
            for (bucket, path) in paths.sorted(by: { $0.key < $1.key }) {
                let rgb = WaterfallPalette.bucketColor(bucket)
                context.fill(path, with: .color(Color(.sRGB, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z), opacity: 1)))
            }
        }
        .background(.black)
    }
}

private struct StationSetupSheet: View {
    @ObservedObject var model: RadioModemViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Callsign", text: $model.callsign)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    TextField("Grid square", text: $model.gridsquare)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button {
                        model.useCurrentLocation()
                    } label: {
                        if model.isResolvingLocation {
                            Label("Locating…", systemImage: "location")
                        } else {
                            Label("Use current location", systemImage: "location")
                        }
                    }
                    .disabled(model.isResolvingLocation)
                    if let locationError = model.locationError {
                        Text(locationError).font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Station identity")
                } footer: {
                    Text("A reply needs your callsign and grid square. FT8 messages carry the 4-character grid; both are also overlaid on transmitted pictures.")
                }
            }
            .navigationTitle("Set Station")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { model.stationSetupCancelled() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { model.stationSetupSaved() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct TransmitTab: View {
    @ObservedObject var model: RadioModemViewModel
    @State private var selection: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var overlay = TextOverlayConfig()
    @State private var showOverlayEditor = false

    private var preview: UIImage? {
        guard let image else { return nil }
        return RadioModemViewModel.overlayPreview(base: image, config: overlay,
                                                 callsign: model.callsign, gridsquare: model.gridsquare,
                                                 width: model.sstvSubmode.width, height: model.sstvSubmode.height)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Mode") {
                    Picker("Transmit mode", selection: $model.selectedMode) {
                        ForEach(ModemDescriptor.all) { modem in
                            Text(modem.id.title).tag(modem.id).disabled(!modem.transmitEnabled)
                        }
                    }
                    if model.selectedMode == .robot36 {
                        Picker("SSTV submode", selection: $model.sstvSubmode) {
                            ForEach(SSTVMode.all) { sstvMode in
                                Text(sstvMode.name).tag(sstvMode)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        if model.transmitting {
                            model.stopTransmit()
                        } else if model.selectedMode == .ft8 {
                            model.transmitFT8(message: model.ft8TXMessage)
                        } else if let image {
                            model.transmit(image: image, overlay: overlay)
                        }
                    } label: {
                        RadioButtonLabel(text: model.transmitting ? "Stop" : "TX", isActive: model.transmitting, color: .red, fillWidth: true)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.transmitting && (
                        (model.selectedMode == .robot36 && image == nil) ||
                        (model.selectedMode == .ft8 && model.callsign.trimmingCharacters(in: .whitespaces).isEmpty)
                    ))
                    if model.pttToneEnabled {
                        Text("Keys the radio via a \(Int(model.pttToneFrequency)) Hz tone on the right channel; the FT8 audio plays on the left.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Audio plays through the active iOS output route. Radio PTT is not configured.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if model.selectedMode == .ft8 {
                    Section("FT8 message") {
                        Picker("TX message", selection: $model.txMessageNumber) {
                            ForEach(1...6, id: \.self) { number in
                                Text(model.ft8Message(for: number)).tag(number)
                            }
                        }
                        TextField("DX callsign", text: $model.dxCallsign)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                        TextField("Report", text: $model.report)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Text(model.ft8TXMessage)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text("Tap a decoded message to reply: the app alternates transmit/receive in the matching slots, stays on the RX pane, and follows the standard exchange until the QSO completes.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Section("FT8 transmit") {
                        Picker("TX period", selection: $model.ft8TXPeriod) {
                            ForEach(FT8TransmitPeriod.allCases) { period in
                                Text(period.title).tag(period)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Slider(value: $model.ft8TXFrequency, in: 200...2999, step: 1)
                            Text("Passband frequency: \(Int(model.ft8TXFrequency)) Hz")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Transmits in the next \(model.ft8TXPeriod.title) 15-second UTC slot, 0.5 s after the period starts.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Section("SSTV image") {
                        PhotosPicker(selection: $selection, matching: .images) {
                            Label(image == nil ? "Choose image" : "Choose another image", systemImage: "photo")
                        }
                        if let preview {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Preview").font(.caption).foregroundStyle(.secondary)
                                Image(uiImage: preview).resizable()
                                    .aspectRatio(CGFloat(model.sstvSubmode.width) / CGFloat(model.sstvSubmode.height), contentMode: .fit)
                            }
                        }
                    }
                    Section {
                        Button {
                            showOverlayEditor = true
                        } label: {
                            Label("Edit overlay", systemImage: "textformat")
                        }
                        .disabled(image == nil)
                    }
                }
            }
            .navigationTitle("Transmit")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    UTCClock()
                }
            }
            .onChange(of: selection) { _, item in
                Task {
                    guard let item else { return }
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self),
                              let loaded = UIImage(data: data) else { return }
                        image = loaded
                    } catch { }
                }
            }
            .sheet(isPresented: $showOverlayEditor) {
                OverlayEditorView(config: $overlay, base: image, model: model)
            }
        }
    }
}

private struct OverlayEditorView: View {
    @Binding var config: TextOverlayConfig
    let base: UIImage?
    @ObservedObject var model: RadioModemViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Text") {
                    TextField("Callsign", text: $model.callsign)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    TextField("Grid square", text: $model.gridsquare)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button {
                        model.useCurrentLocation()
                    } label: {
                        if model.isResolvingLocation {
                            Label("Locating…", systemImage: "location")
                        } else {
                            Label("Use current location", systemImage: "location")
                        }
                    }
                    .disabled(model.isResolvingLocation)
                    if let locationError = model.locationError {
                        Text(locationError).font(.caption).foregroundStyle(.red)
                    }
                    TextField("Message", text: $config.message, axis: .vertical)
                        .lineLimit(2...5)
                    Text("Callsign and grid square are shared across all modes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Appearance") {
                    ColorPicker("Color", selection: $config.color, supportsOpacity: false)
                    Picker("Font", selection: $config.fontName) {
                        ForEach(TextOverlayConfig.fontOptions, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    Picker("Style", selection: $config.style) {
                        ForEach(OverlayFontStyle.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    Slider(value: $config.fontSize, in: 8...48, step: 1) {
                        Text("Size \(Int(config.fontSize))")
                    } minimumValueLabel: {
                        Text("8").font(.caption)
                    } maximumValueLabel: {
                        Text("48").font(.caption)
                    }
                }
                Section("Position") {
                    if let base {
                        OverlayPreview(base: base, config: $config,
                                       callsign: model.callsign, gridsquare: model.gridsquare,
                                       width: model.sstvSubmode.width, height: model.sstvSubmode.height)
                            .frame(height: 220)
                    } else {
                        Text("Choose an image first.").foregroundStyle(.secondary)
                    }
                    Text("Drag the marker on the preview to move the callsign/grid square.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Overlay")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct OverlayPreview: View {
    let base: UIImage
    @Binding var config: TextOverlayConfig
    let callsign: String
    let gridsquare: String
    let width: Int
    let height: Int

    var body: some View {
        let preview = RadioModemViewModel.overlayPreview(base: base, config: config,
                                                        callsign: callsign, gridsquare: gridsquare,
                                                        width: width, height: height) ?? base
        return GeometryReader { geo in
            Image(uiImage: preview)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .overlay(alignment: .topLeading) {
                    Circle()
                        .fill(.orange)
                        .frame(width: 18, height: 18)
                        .offset(x: config.headerPosition.x * geo.size.width - 9,
                                y: config.headerPosition.y * geo.size.height - 9)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            config.headerPosition = CGPoint(
                                x: min(1, max(0, value.location.x / geo.size.width)),
                                y: min(1, max(0, value.location.y / geo.size.height))
                            )
                        }
                )
        }
        .aspectRatio(CGFloat(width) / CGFloat(height), contentMode: .fit)
    }
}

private struct HistoryTab: View {
    @ObservedObject var store: RadioHistoryStore
    @ObservedObject var model: RadioModemViewModel

    @State private var activeSheet: HistorySheet?
    @State private var exportError: String?

    private enum HistorySheet: Identifiable {
        case share(URL)
        case logSSTV(RadioPicture)

        var id: String {
            switch self {
            case .share(let url): return "share-\(url.path)"
            case .logSSTV(let picture): return "log-\(picture.id.uuidString)"
            }
        }
    }

    private var hasQSOs: Bool {
        store.items.contains { if case .qso = $0 { return true } else { return false } }
    }

    var body: some View {
        NavigationStack {
            List {
                if store.items.isEmpty {
                    ContentUnavailableView("No history yet", systemImage: "clock.arrow.circlepath",
                                           description: Text("Completed QSOs and received pictures will appear here."))
                }
                ForEach(store.items) { item in
                    switch item {
                    case .picture(let picture):
                        HStack(spacing: 12) {
                            if let thumbnail = RadioModemViewModel.makeImage(picture.rgba, width: picture.width, height: picture.height) {
                                Image(uiImage: thumbnail).resizable().scaledToFit().frame(width: 80, height: 60).background(.black)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("Robot 36 SSTV").font(.headline)
                                    if !picture.complete {
                                        Text("Partial").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                            .background(.orange.opacity(0.25)).foregroundStyle(.orange).clipShape(Capsule())
                                    }
                                }
                                Text(picture.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if picture.complete, !hasLoggedQSO(for: picture) {
                                Button {
                                    activeSheet = .logSSTV(picture)
                                } label: {
                                    Image(systemName: "square.and.pencil")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Log QSO")
                            }
                        }
                    case .qso(let qso):
                        VStack(alignment: .leading, spacing: 4) {
                            Text(qso.dxCallsign).font(.headline)
                            Text(qso.summaryLine).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    let selected = offsets.map { store.items[$0] }
                    for item in selected { store.delete(item) }
                }
            }
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        exportADIF()
                    } label: {
                        Label("Export ADIF", systemImage: "square.and.arrow.up")
                    }
                    .disabled(!hasQSOs)
                }
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .share(let url):
                    ActivityView(activityItems: [url])
                case .logSSTV(let picture):
                    SSTVLogSheet(store: store, model: model, picture: picture)
                }
            }
            .alert("Export failed", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("OK", role: .cancel) { exportError = nil }
            } message: {
                Text(exportError ?? "")
            }
        }
    }

    private func hasLoggedQSO(for picture: RadioPicture) -> Bool {
        store.items.contains { item in
            if case .qso(let qso) = item { return qso.sourceID == picture.id }
            return false
        }
    }

    private func exportADIF() {
        let qsos: [QSORecord] = store.items.compactMap { item in
            if case .qso(let qso) = item { return qso }
            return nil
        }
        let text = ADIFExporter.export(qsos: qsos)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "DigiSuite-\(formatter.string(from: Date())).adi"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            activeSheet = .share(url)
        } catch {
            exportError = error.localizedDescription
        }
    }
}

/// Wraps `UIActivityViewController` so ADIF files can be shared via the iOS share
/// sheet (AirDrop, Files, mail, and other ADIF-aware apps).
private struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Manually logs a completed SSTV picture as a QSO, since SSTV exchanges carry no
/// structured callsign/report fields the app can capture automatically.
private struct SSTVLogSheet: View {
    @ObservedObject var store: RadioHistoryStore
    @ObservedObject var model: RadioModemViewModel
    let picture: RadioPicture

    @Environment(\.dismiss) private var dismiss
    @State private var dxCallsign = ""
    @State private var dxGrid = ""
    @State private var report = ""

    private var myCallsign: String {
        model.callsign.trimmingCharacters(in: .whitespaces).uppercased()
    }

    private var myGrid: String {
        model.gridsquare.trimmingCharacters(in: .whitespaces).uppercased()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("SSTV QSO") {
                    LabeledContent("My call", value: myCallsign.isEmpty ? "Not set" : myCallsign)
                    LabeledContent("My grid", value: myGrid.isEmpty ? "Not set" : myGrid)
                }
                Section("DX station") {
                    TextField("DX callsign", text: $dxCallsign)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    TextField("DX grid", text: $dxGrid)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    TextField("RST report sent", text: $report)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section {
                    Text("The picture's start time is used as the QSO start. Logging stores one history entry for this exchanged image.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Log SSTV QSO")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .bold()
                        .disabled(dxCallsign.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() {
        let call = dxCallsign.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !call.isEmpty else { return }
        let grid = dxGrid.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let rpt = report.trimmingCharacters(in: .whitespacesAndNewlines)
        let qso = QSORecord(mode: .robot36, startedAt: picture.startedAt, completedAt: Date(),
                            myCallsign: myCallsign,
                            myGrid: myGrid.isEmpty ? nil : myGrid,
                            dxCallsign: call,
                            dxGrid: grid.isEmpty ? nil : grid,
                            report: rpt.isEmpty ? nil : rpt,
                            sourceID: picture.id)
        store.add(.qso(qso))
        dismiss()
    }
}

private struct QSOLogSheet: View {
    @ObservedObject var model: RadioModemViewModel

    var body: some View {
        NavigationStack {
            Form {
                if let qso = model.pendingQSO {
                    Section("Completed QSO") {
                        LabeledContent("Callsign", value: qso.dxCallsign)
                        LabeledContent("My call", value: qso.myCallsign)
                        if let grid = qso.dxGrid, !grid.isEmpty {
                            LabeledContent("Grid", value: grid)
                        }
                        if let report = qso.report, !report.isEmpty {
                            LabeledContent("Report", value: report)
                        }
                        LabeledContent("Finished",
                                      value: qso.completedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    Section {
                        Text("Log this QSO to history as a single entry. Decoded and sent lines are not stored.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Log QSO")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard") { model.qsoLogCancelled() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Log") { model.qsoLogConfirmed() }
                        .bold()
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private struct SettingsTab: View {
    @ObservedObject var model: RadioModemViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section("Operator") {
                    TextField("Callsign", text: $model.callsign)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    TextField("Grid square", text: $model.gridsquare)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Button {
                        model.useCurrentLocation()
                    } label: {
                        if model.isResolvingLocation {
                            Label("Locating…", systemImage: "location")
                        } else {
                            Label("Use current location", systemImage: "location")
                        }
                    }
                    .disabled(model.isResolvingLocation)
                    if let locationError = model.locationError {
                        Text(locationError).font(.caption).foregroundStyle(.red)
                    }
                    Text("Overlaid on transmitted pictures.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Audio") {
                    LabeledContent("Input", value: model.inputName)
                    LabeledContent("Receive rate", value: "12 kHz mono")
                    Text("The app uses the active iOS audio route. Connect a headset or audio interface before starting reception.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("PTT tone (right channel)") {
                    Toggle("Enable PTT tone", isOn: $model.pttToneEnabled)
                    if model.pttToneEnabled {
                        VStack(alignment: .leading, spacing: 4) {
                            Slider(value: $model.pttToneFrequency, in: 1000...15000, step: 100)
                            Text("Frequency: \(Int(model.pttToneFrequency)) Hz")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("The payload is sent on the left channel; a sine tone on the right channel keys VOX PTT, e.g. with a DigiRig smartphone cable.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("History") {
                    LabeledContent("Storage", value: "On this device")
                    LabeledContent("Kept in history", value: "Completed FT8 and SSTV QSOs and received SSTV pictures")
                }
                Section("Modems") {
                    LabeledContent("Robot 36 SSTV", value: "Receive and transmit")
                    LabeledContent("FT8", value: "Receive and transmit")
                    LabeledContent("RTTY", value: "Architecture reserved")
                }
            }
            .navigationTitle("Settings")
        }
    }
}
