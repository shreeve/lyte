import Foundation
import LyteWire
import XCTest

/// Replays traces written by the Lean model of capability negotiation
/// (`lean/NegotiationCases.lean`) through the declaration codec, a host and a
/// client negotiator, and the lifecycle machine's silence rules, so the
/// theorems in `lean/` describe this code. `Scripts/CI/test-lean.sh` writes
/// the traces and names them in `LYTE_LEAN_NEGOTIATION_CASES`.
final class LeanNegotiationTests: XCTestCase {
    private typealias Machine = SessionStateMachine<HostClock>

    func testTheNegotiatorMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_NEGOTIATION_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var (host, client): (CapabilityNegotiator?, CapabilityNegotiator?)
        var (sends, evidence): (Machine?, Machine?)
        var counts: [Substring: Int] = [:]
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ")
            let place = "line \(index + 1): \(line)"
            counts[words[0], default: 0] += 1
            switch words[0] {
            case "pair":
                let atHost = declaration(try encoding(words[1]))
                let atClient = declaration(try encoding(words[2]))
                guard let atHost, let atClient else {
                    XCTAssertEqual(
                        [atHost, atClient].map { $0 == nil ? "malformed" : "-" }
                            .joined(separator: ","),
                        String(words[3]), place)
                    counts["malformed", default: 0] += 1
                    continue
                }
                // What the peer reads is what this end declared.
                XCTAssertEqual(
                    try CapabilityDeclaration.decode(atHost.encode()), atHost, place)
                host = CapabilityNegotiator(
                    role: .host, local: atHost.capabilities)
                client = CapabilityNegotiator(
                    role: .client, local: atClient.capabilities)
                for answer in [try declare(atClient, to: &host!),
                               try declare(atHost, to: &client!)] {
                    XCTAssertEqual(answer, try expected(words[3]), place)
                }
                counts[words[3] == "failed" ? "failed" : "agreed", default: 0] += 1
            case "again":
                let declared = declaration(try encoding(words[1]))
                XCTAssertEqual(declared == nil, words[2] == "malformed", place)
                guard let declared else { continue }
                let before = (host!.agreed, client!.agreed)
                XCTAssertEqual(try declare(declared, to: &host!), "refused", place)
                XCTAssertEqual(try declare(declared, to: &client!), "refused", place)
                XCTAssertEqual(host!.agreed, before.0, place)
                XCTAssertEqual(client!.agreed, before.1, place)
            case "update":
                let update = try CapabilityUpdate.decode(
                    [CtrlMessageType.capabilityUpdate] + encoding(words[1]))
                XCTAssertEqual(try answer(update, from: &host!), String(words[2]), place)
                XCTAssertEqual(try answer(update, from: &client!), String(words[3]), place)
                XCTAssertEqual(
                    String(client!.operativeMaxDatagramBytes), String(words[4]), place)
                counts[words[3], default: 0] += 1
            case "flags":
                for agreed in [host!.agreed!, client!.agreed!] {
                    let on = flags.filter { agreed[keyPath: $0.1] }.map { String($0.0) }
                    XCTAssertEqual(
                        on.isEmpty ? "-" : on.joined(separator: "."),
                        String(words[1]), place)
                    XCTAssertEqual(
                        agreed.clipboardImagesAgreed, words[2] == "1", place)
                }
                counts["images", default: 0] += words[2] == "1" ? 1 : 0
            case "silence":
                func machine(bySends: Bool) throws -> Machine {
                    Machine(role: .mediaSender, config: SessionMachineConfig(
                        blackoutSilenceMicroseconds: try XCTUnwrap(Int64(words[1])),
                        livenessTimeoutMicroseconds: 1 << 40,
                        silenceCountsFromUnansweredSend: bySends),
                        now: HostTimestamp(microseconds: 0))
                }
                sends = try machine(bySends: true)
                evidence = try machine(bySends: false)
            case "evidence", "sent":
                let input: SessionInput =
                    words[0] == "sent" ? .mediaSent : .mediaPathEvidence
                let now = HostTimestamp(microseconds: try XCTUnwrap(UInt64(words[1])))
                // The model ends at the first freeze.
                if sends!.state == .active { _ = sends!.apply(input, now: now) }
                if evidence!.state == .active { _ = evidence!.apply(input, now: now) }
            case "poll":
                let now = HostTimestamp(microseconds: try XCTUnwrap(UInt64(words[1])))
                _ = sends!.poll(now: now)
                _ = evidence!.poll(now: now)
                XCTAssertEqual(sends!.state, words[2] == "1" ? .frozen : .active, place)
                XCTAssertEqual(evidence!.state, words[3] == "1" ? .frozen : .active, place)
                counts[words[2] == words[3] ? "same rule" : "rules differ", default: 0] += 1
            default:
                XCTFail(place)
            }
        }
        for word in ["pair", "malformed", "failed", "agreed", "again", "update",
                     "accepted", "rejected", "refused", "flags", "images",
                     "silence", "evidence", "sent", "poll", "same rule",
                     "rules differ"] {
            XCTAssertGreaterThan(counts[Substring(word), default: 0], 0,
                                 "the traces never reach \(word)")
        }
    }

    private let flags: [(UInt64, KeyPath<Capabilities, Bool>)] = [
        (CapabilityKey.hostAudioRouting, \.hostAudioRouting),
        (CapabilityKey.clipboardText, \.clipboardText),
        (CapabilityKey.bulkTransfer, \.bulkTransfer),
        (CapabilityKey.clipboardImages, \.clipboardImages),
        (CapabilityKey.cursorShape, \.cursorShape),
        (CapabilityKey.audioStreamOff, \.audioStreamOff),
        (CapabilityKey.audioQuietPosture, \.audioQuietPosture),
        (CapabilityKey.videoQuietPosture, \.videoQuietPosture),
        (CapabilityKey.idleFeedback, \.idleFeedback),
    ]

    private func declaration(_ map: [UInt8]) -> CapabilityDeclaration? {
        try? CapabilityDeclaration.decode(
            [CtrlMessageType.capabilityDeclaration] + map)
    }

    /// The agreed set as its own encoding, or why there is none.
    private func declare(
        _ declaration: CapabilityDeclaration, to end: inout CapabilityNegotiator
    ) throws -> String {
        do {
            guard case .agreed(let set) = try end.receive(declaration)
            else { return "?" }
            XCTAssertEqual(end.agreed, set)
            return hex(try set.encodeCbor())
        } catch let error as CapabilityNegotiationError {
            switch error {
            case .noCommonVideoCodec, .noCommonChromaMode: return "failed"
            default: return "refused"
            }
        }
    }

    private func answer(
        _ update: CapabilityUpdate, from end: inout CapabilityNegotiator
    ) throws -> String {
        do {
            guard case .answerUpdate(let ack) = try end.receive(update)
            else { return "?" }
            XCTAssertEqual(ack.parameters, update.parameters)
            return ack.status == .accepted ? "accepted" : "rejected"
        } catch is CapabilityNegotiationError {
            return "refused"
        }
    }

    private func expected(_ word: Substring) throws -> String {
        word == "failed" ? "failed" : hex(try encoding(word))
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String($0, radix: 16) }.joined(separator: " ")
    }

    // MARK: - A MAP's bytes, written without the codec under test

    private func encoding(_ map: Substring) throws -> [UInt8] {
        let entries = map == "-" ? [] : map.split(separator: ",")
        return try head(5, UInt64(entries.count)) + entries.flatMap { entry in
            let sides = entry.split(separator: "=")
            return try numbers(sides[0]).map(UInt8.init) + value(sides[1])
        }
    }

    private func value(_ word: Substring) throws -> [UInt8] {
        let rest = word.dropFirst()
        switch word.first {
        case "u": return head(0, try XCTUnwrap(UInt64(rest)))
        case "b": return [rest == "1" ? 0xF5 : 0xF4]
        case "l":
            let ids = try numbers(rest)
            return head(4, UInt64(ids.count)) + ids.flatMap { head(0, $0) }
        default: return try numbers(rest).map(UInt8.init)
        }
    }

    private func head(_ major: UInt8, _ n: UInt64) -> [UInt8] {
        let bytes = withUnsafeBytes(of: n.bigEndian) { Array($0) }
        switch n {
        case ..<24: return [major << 5 | UInt8(n)]
        case ..<0x100: return [major << 5 | 24] + bytes.suffix(1)
        case ..<0x1_0000: return [major << 5 | 25] + bytes.suffix(2)
        case ..<0x1_0000_0000: return [major << 5 | 26] + bytes.suffix(4)
        default: return [major << 5 | 27] + bytes
        }
    }

    private func numbers(_ word: Substring) throws -> [UInt64] {
        word == "-" ? [] : try word.split(separator: ".").map {
            try XCTUnwrap(UInt64($0))
        }
    }
}
