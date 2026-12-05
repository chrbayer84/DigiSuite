import Foundation

/// Writes logged QSOs as an ADIF text file. The per-record field layout follows
/// WSJT-X's `LogBook::QSOToADIF` (ws-3.3.0/src/ws/logbook/logbook.cpp), and the
/// file header/EOR framing follows `WorkedBefore::add`
/// (ws-3.3.0/src/ws/logbook/WorkedBefore.cpp). Reimplemented for DigiSuite's
/// history model rather than copied.
enum ADIFExporter {
    static let defaultProgramVersion: String =
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"

    static func export(qsos: [QSORecord], now: Date = Date(),
                       programVersion: String = ADIFExporter.defaultProgramVersion) -> String {
        let dateFormatter = makeFormatter("yyyyMMdd")
        let timeFormatter = makeFormatter("HHmmss")
        let createdFormatter = makeFormatter("yyyyMMdd HHmmss")

        var output = "ADIF Export\n"
        output += "<adif_ver:5>3.1.4\n"
        output += "<created_timestamp:15>\(createdFormatter.string(from: now))\n"
        output += "<programid:9>DigiSuite\n"
        output += "<programversion:\(programVersion.utf8.count)>\(programVersion)\n"
        output += "<eoh>\n"

        // ADIF logs are oldest-first.
        let sorted = qsos.sorted {
            ($0.startedAt ?? $0.completedAt) < ($1.startedAt ?? $1.completedAt)
        }
        for qso in sorted {
            output += record(for: qso, dateFormatter: dateFormatter, timeFormatter: timeFormatter)
        }
        return output
    }

    private static func record(for qso: QSORecord, dateFormatter: DateFormatter,
                               timeFormatter: DateFormatter) -> String {
        let on = qso.startedAt ?? qso.completedAt
        let off = qso.completedAt
        var text = ""
        append(&text, name: "call", value: qso.dxCallsign)
        append(&text, name: "gridsquare", value: qso.dxGrid)
        append(&text, name: "mode", value: adifMode(for: qso.mode))
        append(&text, name: "rst_sent", value: qso.report)
        append(&text, name: "rst_rcvd", value: qso.dxReport)
        append(&text, name: "qso_date", value: dateFormatter.string(from: on))
        append(&text, name: "time_on", value: timeFormatter.string(from: on))
        append(&text, name: "qso_date_off", value: dateFormatter.string(from: off))
        append(&text, name: "time_off", value: timeFormatter.string(from: off))
        append(&text, name: "station_callsign", value: qso.myCallsign)
        append(&text, name: "my_gridsquare", value: qso.myGrid)
        text += " <eor>\n"
        return text
    }

    private static func append(_ text: inout String, name: String, value: String?) {
        guard let value, !value.isEmpty else { return }
        text += " <\(name):\(value.utf8.count)>\(value)"
    }

    private static func append(_ text: inout String, name: String, value: String) {
        append(&text, name: name, value: Optional(value))
    }

    private static func adifMode(for mode: RadioModeID) -> String {
        switch mode {
        case .ft8: return "FT8"
        case .robot36: return "SSTV"
        case .rtty: return "RTTY"
        }
    }

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = format
        return formatter
    }
}
