import XCTest
@testable import DigiSuite

final class RadioModemSignalTests: XCTestCase {
    func testFT8MessageRoundTrip() {
        let cases = [
            "CQ W9XYZ EN37",
            "W9XYZ K1ABC -05",
            "W9XYZ K1ABC R-12",
            "W9XYZ K1ABC RR73",
            "W9XYZ K1ABC 73",
            "HELLO WORLD"
        ]
        for text in cases {
            guard let payload = FT8Message.encode(text) else {
                XCTFail("Could not encode FT8 message: \(text)")
                continue
            }
            var hashes = [UInt32: String]()
            let decoded = FT8Message.decode(payload, hashes: &hashes)
            XCTAssertEqual(decoded, text, "FT8 round-trip mismatch for \(text)")
        }
    }

    func testFT8EncoderProduces79SymbolsOfAudio() {
        let sampleRate = 12_000.0
        let samples = try? FT8Encoder.encode(message: "CQ W9XYZ EN37", sampleRate: sampleRate, amplitude: 0.35)
        XCTAssertNotNil(samples)
        let expected = Int((FT8Constants.symbolPeriod * Double(FT8Constants.nn) * sampleRate).rounded())
        XCTAssertEqual(samples?.count, expected)
    }

    func testFT8DecoderDecodesEncodedAudio() {
        let sampleRate = 12_000.0
        let message = "CQ W9XYZ EN37"
        guard let audio = try? FT8Encoder.encode(message: message, sampleRate: sampleRate, amplitude: 0.5) else {
            XCTFail("Could not encode FT8 audio")
            return
        }

        // Align the stream to a UTC 15-second slot boundary so the decoder's slot math is
        // deterministic, and place the signal in the second slot (the first full slot is
        // skipped because there is no pre-slot history to open the window).
        let slotBoundary: Double = 1_700_000_010 // divisible by 15
        let streamStart = Date(timeIntervalSince1970: slotBoundary)
        let leadIn = Int((15.5 * sampleRate).rounded())
        let tail = Int((6.0 * sampleRate).rounded())
        var stream = [Float](repeating: 0, count: leadIn)
        stream.append(contentsOf: audio)
        stream.append(contentsOf: [Float](repeating: 0, count: tail))

        let decoder = FT8Decoder()
        var events: [ReceiveEvent] = []
        var sampleIndex = 0
        let chunkSize = 1_200
        while sampleIndex < stream.count {
            let end = min(stream.count, sampleIndex + chunkSize)
            let chunk = AudioChunk(samples: Array(stream[sampleIndex..<end]),
                                   sampleRate: 12_000,
                                   startSample: Int64(sampleIndex),
                                   startDate: streamStart.addingTimeInterval(Double(sampleIndex) / sampleRate))
            events += decoder.consume(chunk)
            sampleIndex = end
        }

        let decoded = events.compactMap { event -> String? in
            if case .decodedText(let text) = event { return text.text }
            return nil
        }
        XCTAssertTrue(decoded.contains(message), "FT8 decoder produced \(decoded)")
    }

    func testFT8CompoundCallsignMessages() {
        var hashes = [UInt32: String]()

        // Type-4 CQ: the compound call rides in clear text and teaches its hash.
        guard let cqPayload = FT8Message.encode("CQ W1/DL4YA") else {
            XCTFail("Could not encode the compound CQ")
            return
        }
        XCTAssertEqual(FT8Message.decode(cqPayload, hashes: &hashes), "CQ W1/DL4YA")

        // After learning the hash, the hashed form renders the compound call.
        guard let reportPayload = FT8Message.encode("WA4XYZ <W1/DL4YA> -15") else {
            XCTFail("Could not encode the hashed compound report")
            return
        }
        XCTAssertEqual(FT8Message.decode(reportPayload, hashes: &hashes), "WA4XYZ <W1/DL4YA> -15")

        // The type-4 reply hashes the DX call and carries ours in clear text.
        guard let replyPayload = FT8Message.encode("<WA4XYZ> W1/DL4YA") else {
            XCTFail("Could not encode the type-4 reply")
            return
        }
        XCTAssertEqual(FT8Message.decode(replyPayload, hashes: &hashes), "<WA4XYZ> W1/DL4YA")

        XCTAssertTrue(FT8Message.isStandardCallsign("DL4YA"))
        XCTAssertFalse(FT8Message.isStandardCallsign("W1/DL4YA"))
        XCTAssertEqual(FT8Message.baseCallsign(of: "W1/DL4YA"), "DL4YA")
    }

    func testSpectrumAnalyzerAveragesHopsIntoDisplayLines() {
        let analyzer = SpectrumAnalyzer(sampleRate: 12_000, transformSize: 256, hopSize: 768, hopsPerLine: 4)
        let audio = tone(frequency: 1_500, duration: 0.3, amplitude: 0.8)
        XCTAssertTrue(analyzer.append(Array(audio.prefix(100))).isEmpty)
        let rows = analyzer.append(Array(audio.dropFirst(100)))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].decibels.count, 65)
        XCTAssertGreaterThan(rows[0].decibels[32], -12)
    }

    func testSpectrumAnalyzerDefaultHopYieldsOneLinePerSecond() {
        let analyzer = SpectrumAnalyzer()
        let audio = tone(frequency: 1_500, duration: 3.0, amplitude: 0.8)
        let rows = analyzer.append(audio)
        // Default hop 3072 x 4 hops = 12288 samples (1.024 s) per display line, so
        // three seconds of audio produces three lines and the 180-row history spans
        // roughly three minutes.
        XCTAssertEqual(rows.count, 3)
        guard rows.count == 3 else { return }
        XCTAssertEqual(rows[1].sampleTime - rows[0].sampleTime, 12_288.0 / 12_000, accuracy: 0.01)
        XCTAssertEqual(rows[0].decibels.count, 65)
        XCTAssertGreaterThan(rows[0].decibels[32], -12)
    }

    func testVISStartsEachMode() {
        let cases: [(vis: UInt8, name: String, width: Int, height: Int)] = [
            (0x08, "Robot 36", 320, 240),
            (0x2c, "Martin 1", 320, 256),
            (0x3c, "Scottie 1", 320, 256),
            (0x0c, "Robot 72", 320, 240),
            (0x63, "PD 90", 320, 256)
        ]
        for expected in cases {
            let decoder = SSTVDecoder()
            var signal: [Float] = []
            appendVIS(expected.vis, to: &signal)
            appendTone(1_200, seconds: 0.080, to: &signal)

            var events: [ReceiveEvent] = []
            for start in stride(from: 0, to: signal.count, by: 960) {
                let end = min(signal.count, start + 960)
                events += decoder.consume(AudioChunk(samples: Array(signal[start..<end]), sampleRate: 12_000, startSample: Int64(start)))
            }

            XCTAssertTrue(events.contains { event in
                if case .pictureStarted(_, let title, let width, let height, _) = event {
                    return title == expected.name && width == expected.width && height == expected.height
                }
                return false
            }, "Expected VIS \(expected.vis) to start \(expected.name) \(expected.width)×\(expected.height)")
        }
    }

    func testFT8ReplyDecisionStandardExchange() {
        let my = "DL4YA"
        let dx = "WA4YA"

        // Tapping their CQ arms the exchange at Tx1.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "CQ WA4YA EN37", myCall: my, dxCallsign: dx,
                                               progress: .calling, tapped: true), .justWork)

        // Their grid answer: we owe the report (Tx2).
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA EN37", myCall: my, dxCallsign: dx,
                                               progress: .replying, tapped: false), .step(2, .report))

        // Their report: we owe R+report (Tx3).
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA -15", myCall: my, dxCallsign: dx,
                                               progress: .report, tapped: false), .step(3, .rogerReport))

        // Their R+report: we owe RRR (Tx4).
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA R-15", myCall: my, dxCallsign: dx,
                                               progress: .rogerReport, tapped: false), .step(4, .rogers))

        // Their RRR: the QSO is NOT over — the next TX is our 73 (Tx5).
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA RRR", myCall: my, dxCallsign: dx,
                                               progress: .rogerReport, tapped: false), .step(5, .signoff))
        // ...even if we had already sent RRR.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA RRR", myCall: my, dxCallsign: dx,
                                               progress: .rogers, tapped: false), .step(5, .signoff))
        // Tapping the RRR arms the same reply.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA RRR", myCall: my, dxCallsign: dx,
                                               progress: .rogerReport, tapped: true), .step(5, .signoff))

        // Their combined acknowledgment + sign-off still gets our 73.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA RR73", myCall: my, dxCallsign: dx,
                                               progress: .rogerReport, tapped: false), .step(5, .signoff))

        // Their plain 73 once we are in ROGERS/SIGNOFF ends the QSO.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA 73", myCall: my, dxCallsign: dx,
                                               progress: .rogers, tapped: false), .complete)
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA 73", myCall: my, dxCallsign: dx,
                                               progress: .signoff, tapped: false), .complete)

        // Messages for other stations never advance the exchange.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "K1ABC WA4XYZ RRR", myCall: my, dxCallsign: dx,
                                               progress: .rogerReport, tapped: false), .ignore)
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA K1ABC RRR", myCall: my, dxCallsign: dx,
                                               progress: .rogerReport, tapped: false), .ignore)

        // The reference matches the addressee by base call as well, so a compound
        // own call still recognizes messages addressed to its base form.
        XCTAssertEqual(FT8ReplyDecision.decide(message: "DL4YA WA4YA RRR", myCall: "W1/DL4YA", dxCallsign: dx,
                                               progress: .rogerReport, tapped: false), .step(5, .signoff))
    }

    func testQSOHistoryItemRoundTrip() throws {
        let record = QSORecord(id: UUID(), completedAt: Date(timeIntervalSince1970: 1_797_000_000),
                               myCallsign: "DL4YA", dxCallsign: "WA4XYZ", dxGrid: "EN37", report: "-07")
        let item = RadioHistoryItem.qso(record)
        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(RadioHistoryItem.self, from: data)
        XCTAssertEqual(decoded, item)
        XCTAssertTrue(record.summaryLine.hasPrefix("FT8 · EN37 · RST -07 · "))
    }

    func testADIFExportHeaderAndFT8Record() {
        let now = Date(timeIntervalSince1970: 0)
        let qso = QSORecord(mode: .ft8, startedAt: now, completedAt: now,
                            myCallsign: "K1ABC", myGrid: "FN42",
                            dxCallsign: "W9XYZ", dxGrid: "EN37", report: "-05")
        let text = ADIFExporter.export(qsos: [qso], now: now, programVersion: "1.0")

        XCTAssertTrue(text.hasPrefix("ADIF Export\n<adif_ver:5>3.1.4\n"))
        XCTAssertTrue(text.contains("<created_timestamp:15>19700101 000000"))
        XCTAssertTrue(text.contains("<programid:9>DigiSuite"))
        XCTAssertTrue(text.contains("<programversion:3>1.0"))
        XCTAssertTrue(text.contains("<eoh>"))
        XCTAssertTrue(text.contains("<call:5>W9XYZ"))
        XCTAssertTrue(text.contains("<mode:3>FT8"))
        XCTAssertTrue(text.contains("<qso_date:8>19700101"))
        XCTAssertTrue(text.contains("<time_on:6>000000"))
        XCTAssertTrue(text.contains("<station_callsign:5>K1ABC"))
        XCTAssertTrue(text.contains("<my_gridsquare:4>FN42"))
        XCTAssertTrue(text.contains("<gridsquare:4>EN37"))
        XCTAssertTrue(text.contains("<rst_sent:3>-05"))
        XCTAssertTrue(text.contains("<eor>"))
    }

    func testADIFExportSSTVOmitsMissingFields() {
        let now = Date(timeIntervalSince1970: 0)
        let qso = QSORecord(mode: .robot36, completedAt: now,
                            myCallsign: "K1ABC", dxCallsign: "W9XYZ")
        let text = ADIFExporter.export(qsos: [qso], now: now, programVersion: "1.0")

        XCTAssertTrue(text.contains("<mode:4>SSTV"))
        XCTAssertFalse(text.contains("<gridsquare"))
        XCTAssertFalse(text.contains("<rst_sent"))
        XCTAssertFalse(text.contains("<my_gridsquare"))
    }

    func testADIFExportSortsChronologically() {
        let early = QSORecord(mode: .ft8, startedAt: Date(timeIntervalSince1970: 1_000),
                              completedAt: Date(timeIntervalSince1970: 1_030),
                              myCallsign: "K1ABC", dxCallsign: "W9XYZ")
        let late = QSORecord(mode: .ft8, startedAt: Date(timeIntervalSince1970: 2_000),
                             completedAt: Date(timeIntervalSince1970: 2_030),
                             myCallsign: "K1ABC", dxCallsign: "N0ABC")
        let text = ADIFExporter.export(qsos: [late, early], programVersion: "1.0")

        let earlyRange = text.range(of: "<call:5>W9XYZ")
        let lateRange = text.range(of: "<call:5>N0ABC")
        XCTAssertNotNil(earlyRange)
        XCTAssertNotNil(lateRange)
        if let earlyRange, let lateRange {
            XCTAssertLessThan(earlyRange.lowerBound, lateRange.lowerBound)
        }
    }

    func testStreamingResamplerProducesTwelveKilohertzOutput() {
        let inputRate = 48_000.0
        let source = tone(frequency: 1_500, duration: 1, amplitude: 0.5, sampleRate: inputRate)
        let resampler = StreamingAudioResampler(targetRate: 12_000)
        let result = resampler.process(source, sampleRate: inputRate)
        XCTAssertTrue((11_990...12_000).contains(result.count))
        XCTAssertTrue(result.contains { abs($0) > 0.1 })
    }

    private func tone(frequency: Double, duration: Double, amplitude: Float, sampleRate: Double = 12_000) -> [Float] {
        let count = Int((duration * sampleRate).rounded())
        return (0..<count).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / sampleRate)) }
    }

    private func appendTone(_ frequency: Double, seconds: Double, to output: inout [Float]) {
        let count = Int((seconds * 12_000).rounded())
        let start = output.count
        for index in 0..<count {
            output.append(0.6 * Float(sin(2 * .pi * frequency * Double(start + index) / 12_000)))
        }
    }

    private func appendVIS(_ vis: UInt8, to signal: inout [Float]) {
        appendTone(1_900, seconds: 0.300, to: &signal)
        appendTone(1_200, seconds: 0.010, to: &signal)
        appendTone(1_900, seconds: 0.300, to: &signal)
        appendTone(1_200, seconds: 0.030, to: &signal)
        var parity = 0
        for bit in 0..<7 {
            let one = (vis & (1 << bit)) != 0
            if one { parity += 1 }
            appendTone(one ? 1_100 : 1_300, seconds: 0.030, to: &signal)
        }
        appendTone(parity.isMultiple(of: 2) ? 1_300 : 1_100, seconds: 0.030, to: &signal)
        appendTone(1_200, seconds: 0.030, to: &signal)
    }
}
