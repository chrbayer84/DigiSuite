import Foundation

enum RadioModeID: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case robot36
    case ft8
    case rtty

    var id: String { rawValue }

    var title: String {
        switch self {
        case .robot36: return "SSTV"
        case .ft8: return "FT8"
        case .rtty: return "RTTY (planned)"
        }
    }

    var supportsReceive: Bool { self == .robot36 || self == .ft8 }
    var supportsTransmit: Bool { self == .robot36 || self == .ft8 }

    var isTextMode: Bool { self == .ft8 || self == .rtty }
}

struct ModemDescriptor: Identifiable, Hashable {
    let id: RadioModeID
    let outputKind: OutputKind
    let nominalSampleRate: Double
    let receiveEnabled: Bool
    let transmitEnabled: Bool

    enum OutputKind: Hashable {
        case picture
        case text
    }

    static let all: [ModemDescriptor] = [
        .init(id: .robot36, outputKind: .picture, nominalSampleRate: 12_000, receiveEnabled: true, transmitEnabled: true),
        .init(id: .ft8, outputKind: .text, nominalSampleRate: 12_000, receiveEnabled: true, transmitEnabled: true),
        .init(id: .rtty, outputKind: .text, nominalSampleRate: 12_000, receiveEnabled: false, transmitEnabled: false)
    ]
}

struct AudioChunk: Sendable {
    let samples: [Float]
    let sampleRate: Double
    let startSample: Int64
    let startDate: Date

    init(samples: [Float], sampleRate: Double, startSample: Int64, startDate: Date = .now) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.startSample = startSample
        self.startDate = startDate
    }
}

struct RadioPicture: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let mode: RadioModeID
    let startedAt: Date
    let width: Int
    let height: Int
    var rgba: Data
    var complete: Bool
    var frequencyOffsetHz: Int

    init(id: UUID = UUID(), mode: RadioModeID = .robot36, startedAt: Date = .now,
         width: Int = 320, height: Int = 240, rgba: Data, complete: Bool = false,
         frequencyOffsetHz: Int = 0) {
        self.id = id
        self.mode = mode
        self.startedAt = startedAt
        self.width = width
        self.height = height
        self.rgba = rgba
        self.complete = complete
        self.frequencyOffsetHz = frequencyOffsetHz
    }
}

struct DecodedText: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let mode: RadioModeID
    let receivedAt: Date
    let text: String
    var frequencyHz: Int?
    var snr: Int?
    var sentByMe: Bool

    init(id: UUID = UUID(), mode: RadioModeID, receivedAt: Date = .now, text: String,
         frequencyHz: Int? = nil, snr: Int? = nil, sentByMe: Bool = false) {
        self.id = id
        self.mode = mode
        self.receivedAt = receivedAt
        self.text = text
        self.frequencyHz = frequencyHz
        self.snr = snr
        self.sentByMe = sentByMe
    }

    private enum CodingKeys: String, CodingKey { case id, mode, receivedAt, text, frequencyHz, snr, sentByMe }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        mode = try container.decode(RadioModeID.self, forKey: .mode)
        receivedAt = try container.decode(Date.self, forKey: .receivedAt)
        text = try container.decode(String.self, forKey: .text)
        frequencyHz = try container.decodeIfPresent(Int.self, forKey: .frequencyHz)
        snr = try container.decodeIfPresent(Int.self, forKey: .snr)
        sentByMe = try container.decodeIfPresent(Bool.self, forKey: .sentByMe) ?? false
    }
}

enum ModemStatus: Equatable, Sendable {
    case idle
    case listening
    case synchronizing
    case receiving(mode: String, line: Int, totalLines: Int)
    case complete(String)
    case error(String)
}

enum ReceiveEvent: Sendable {
    case status(ModemStatus)
    case pictureStarted(id: UUID, title: String, width: Int, height: Int, offsetHz: Int)
    case pictureRows(id: UUID, from: Int, count: Int, rgba: Data)
    case pictureFinished(RadioPicture)
    case decodedText(DecodedText)
}

protocol ReceiveModem: AnyObject {
    var mode: RadioModeID { get }
    func consume(_ chunk: AudioChunk) -> [ReceiveEvent]
    @discardableResult
    func reset() -> [ReceiveEvent]
}

/// Port of WSJT-X's processMessage reply decision (mainwindow.cpp) for the FT8
/// standard exchange. Pure so the full QSO advance can be unit-tested. The
/// reference matches the addressee against the station's BASE callsign ("DE"
/// forms included), not the full string, so base/hashed message forms count as
/// being called; for plain calls base == full and nothing changes.
enum FT8ReplyDecision {
    enum Outcome: Equatable {
        /// Arm Tx<N> (1...6) with the new QSO progress.
        case step(Int, FT8QSOProgress)
        /// Their sign-off: cease auto-TX (WSJT-X sends nothing).
        case complete
        /// Not addressed to us / nothing to act on.
        case ignore
        /// Tapped fallback: start the exchange at Tx1 ("just work them").
        case justWork
    }

    static func decide(message: String, myCall: String, dxCallsign: String,
                       progress: FT8QSOProgress, tapped: Bool) -> Outcome {
        let my = myCall.trimmingCharacters(in: .whitespaces).uppercased()
        let dx = dxCallsign.trimmingCharacters(in: .whitespaces).uppercased()
        let words = message.split(separator: " ").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        }
        guard !my.isEmpty, words.count >= 3 else { return .ignore }
        let toCall = words[0].uppercased()
        let fromCall = words[1].uppercased()
        let last = words.last?.uppercased() ?? ""
        let myBase = FT8Message.baseCallsign(of: my)
        let dxBase = FT8Message.baseCallsign(of: dx)

        let calling = tapped && (toCall == "CQ" || toCall == "QRZ")
        if calling { return .justWork }
        // Reference: the addressee is matched by base call (or "DE"); the sender by
        // the partner's call/base.
        guard toCall == my || toCall == myBase || toCall == "DE" else {
            return tapped ? .justWork : .ignore
        }
        guard fromCall == dx || fromCall == dxBase else {
            return tapped ? .justWork : .ignore
        }

        // WSJT-X: RRR and RR73 always answer with Tx5 (our 73) — even if we already
        // sent RRR (ROGERS). A plain 73 once we are in ROGERS/SIGNOFF ends the QSO
        // without another TX.
        if last == "RRR" || last == "RR73" {
            return .step(5, .signoff)
        }
        if last == "73" {
            if progress == .rogers || progress == .signoff {
                return .complete
            }
            return tapped ? .justWork : .ignore
        }
        if last == "R" && progress != .report {
            return .step(4, .rogers)
        }
        if last.hasPrefix("R-") || last.hasPrefix("R+") {
            return .step(4, .rogers)
        }
        if let value = Int(last), (-50...49).contains(value) {
            return .step(3, .rogerReport)
        }
        if isFT8Grid(last) {
            return .step(2, .report)
        }
        return tapped ? .justWork : .ignore
    }

    static func isFT8Grid(_ word: String) -> Bool {
        let chars = Array(word.uppercased())
        guard chars.count == 4 else { return false }
        let letters: ClosedRange<Character> = "A"..."R"
        return letters.contains(chars[0]) && letters.contains(chars[1]) && chars[2].isNumber && chars[3].isNumber
    }
}

/// Transmitters keep payload types mode-specific while sharing the app's audio output path.
protocol TransmitModem {
    associatedtype Payload
    var mode: RadioModeID { get }
    func encode(_ payload: Payload, sampleRate: Double, amplitude: Float) throws -> [Float]
}

struct SpectrumRow: Equatable, Sendable {
    let decibels: [Float]
    let sampleTime: TimeInterval
}

/// A completed QSO, stored in history as a single entity. `report` is our sent
/// report; `dxReport` is the partner's report to us.
struct QSORecord: Identifiable, Codable, Equatable {
    let id: UUID
    let mode: RadioModeID
    let startedAt: Date?
    let completedAt: Date
    let myCallsign: String
    let myGrid: String?
    let dxCallsign: String
    let dxGrid: String?
    let report: String?
    let dxReport: String?
    /// The received SSTV picture this QSO logged, when applicable.
    let sourceID: UUID?

    init(id: UUID = UUID(), mode: RadioModeID = .ft8, startedAt: Date? = nil,
         completedAt: Date = .now, myCallsign: String, myGrid: String? = nil,
         dxCallsign: String, dxGrid: String? = nil, report: String? = nil,
         dxReport: String? = nil, sourceID: UUID? = nil) {
        self.id = id
        self.mode = mode
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.myCallsign = myCallsign
        self.myGrid = myGrid
        self.dxCallsign = dxCallsign
        self.dxGrid = dxGrid
        self.report = report
        self.dxReport = dxReport
        self.sourceID = sourceID
    }

    private enum CodingKeys: String, CodingKey {
        case id, mode, startedAt, completedAt, myCallsign, myGrid
        case dxCallsign, dxGrid, report, dxReport, sourceID
    }

    /// History written before these fields existed decodes with `mode == .ft8` and
    /// the newer optionals absent.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        mode = try container.decodeIfPresent(RadioModeID.self, forKey: .mode) ?? .ft8
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        completedAt = try container.decode(Date.self, forKey: .completedAt)
        myCallsign = try container.decode(String.self, forKey: .myCallsign)
        myGrid = try container.decodeIfPresent(String.self, forKey: .myGrid)
        dxCallsign = try container.decode(String.self, forKey: .dxCallsign)
        dxGrid = try container.decodeIfPresent(String.self, forKey: .dxGrid)
        report = try container.decodeIfPresent(String.self, forKey: .report)
        dxReport = try container.decodeIfPresent(String.self, forKey: .dxReport)
        sourceID = try container.decodeIfPresent(UUID.self, forKey: .sourceID)
    }

    var summaryLine: String {
        var parts = [mode.title]
        if let dxGrid, !dxGrid.isEmpty { parts.append(dxGrid) }
        if let report, !report.isEmpty { parts.append("RST \(report)") }
        parts.append(completedAt.formatted(date: .abbreviated, time: .shortened))
        return parts.joined(separator: " · ")
    }
}

enum RadioHistoryItem: Identifiable, Codable, Equatable {
    case picture(RadioPicture)
    case qso(QSORecord)

    var id: UUID {
        switch self {
        case .picture(let picture): return picture.id
        case .qso(let qso): return qso.id
        }
    }

    var date: Date {
        switch self {
        case .picture(let picture): return picture.startedAt
        case .qso(let qso): return qso.completedAt
        }
    }

    private enum CodingKeys: String, CodingKey { case type, picture, qso }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "picture": self = .picture(try container.decode(RadioPicture.self, forKey: .picture))
        case "qso": self = .qso(try container.decode(QSORecord.self, forKey: .qso))
        default: throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown history item")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .picture(let picture):
            try container.encode("picture", forKey: .type)
            try container.encode(picture, forKey: .picture)
        case .qso(let qso):
            try container.encode("qso", forKey: .type)
            try container.encode(qso, forKey: .qso)
        }
    }
}

/// Maidenhead locator conversion, ported from the reference implementation's
/// `latLonToGridSquare` (src/renderer/lib/map/maidenhead.js).
enum Maidenhead {
    static func gridSquare(latitude: Double, longitude: Double, width: Int = 6) -> String {
        guard latitude > -90, latitude < 90, longitude >= -180, longitude <= 180 else { return "" }
        let adjLat = latitude + 90
        let adjLon = longitude + 180
        let fieldLon = Int(adjLon / 20)
        let fieldLat = Int(adjLat / 10)
        let remLon = adjLon.truncatingRemainder(dividingBy: 20)
        let remLat = adjLat.truncatingRemainder(dividingBy: 10)
        let squareLon = Int(remLon / 2)
        let squareLat = Int(remLat)
        var result = [char(65 + fieldLon), char(65 + fieldLat), char(48 + squareLon), char(48 + squareLat)]
        if width == 6 {
            let subLon = Int(remLon.truncatingRemainder(dividingBy: 2) * 12)
            let subLat = Int(remLat.truncatingRemainder(dividingBy: 1) * 24)
            result.append(char(65 + subLon))
            result.append(char(65 + subLat))
        }
        return String(result)
    }

    private static func char(_ code: Int) -> Character {
        Character(UnicodeScalar(code)!)
    }
}

/// Which 15-second UTC slot an FT8 transmission uses. "Even"/1st starts on an even
/// 15-second boundary (:00 and :30); "odd"/2nd is the following slot (:15 and :45).
enum FT8TransmitPeriod: String, CaseIterable, Identifiable {
    case even
    case odd

    var id: String { rawValue }

    var title: String {
        switch self {
        case .even: return "1st / even"
        case .odd: return "2nd / odd"
        }
    }

    var slotIsEven: Bool { self == .even }
}

/// FT8 QSO progress through the standard message exchange, ordered like WSJT-X's
/// m_QSOProgress (mainwindow.cpp) so the reply state machine's before/after
/// comparisons match the reference.
enum FT8QSOProgress: Int, Comparable {
    case calling
    case replying
    case rogerReport
    case report
    case rogers
    case signoff

    static func < (lhs: FT8QSOProgress, rhs: FT8QSOProgress) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
