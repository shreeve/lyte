import Foundation
import LyteClientCore
import XCTest

/// Replays traces written by the Lean model of finding the host again
/// (`lean/RoamCases.lean`) through a real `RoamingPolicy`, so the theorems
/// in `lean/` describe this code. `Scripts/CI/test-lean.sh` writes the
/// traces and names them in `LYTE_LEAN_ROAM_CASES`.
final class LeanRoamTests: XCTestCase {
    func testThePolicyMatchesTheLeanModel() throws {
        guard let path = ProcessInfo.processInfo
            .environment["LYTE_LEAN_ROAM_CASES"]
        else { throw XCTSkip("needs traces from Scripts/CI/test-lean.sh") }
        let lines = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n")

        var policy = fresh("0")
        var seen: Set<String> = []
        for (index, line) in lines.enumerated() {
            let words = line.split(separator: " ").map(String.init)
            let place = "line \(index + 1): \(line)"
            if words[0] == "roam" {
                policy = fresh(words[1])
                continue
            }
            let now = try XCTUnwrap(UInt64(words[1]), place)
            let input = words[0].split(separator: ":").map(String.init)
            let actions: [RoamingAction]
            switch input[0] {
            case "connect": actions = policy.connect(now: now)
            case "established":
                actions = policy.sessionEstablished(
                    address: input[1], port: 41_151, now: now)
            case "silent": actions = policy.wentSilent(now: now)
            case "evidence": actions = policy.evidenceReturned(now: now)
            case "closed": actions = policy.sessionClosed(now: now)
            case "path": actions = policy.pathChanged(now: now)
            case "reconnect": actions = policy.manualReconnect(now: now)
            case "scanned":
                // Another host is always in sight too, and never dialed.
                var sightings = [RoamingSighting(
                    publicKeyHash: "cd34", address: "9", port: 41_151)]
                if input[1] != "-" {
                    sightings.append(RoamingSighting(
                        publicKeyHash: "AB12", address: input[1], port: 41_151))
                }
                actions = policy.scanCompleted(sightings: sightings, now: now)
            case "failed": actions = policy.dialFailed(now: now)
            case "tick": actions = policy.tick(now: now)
            default: return XCTFail(place)
            }
            let made = actions.map(word)
            XCTAssertEqual(
                [made.isEmpty ? "-" : made.joined(separator: ","),
                 policy.lastKnownAddress, word(policy.status),
                 policy.nextDeadline.map { "\($0)" } ?? "-"],
                Array(words[2...]), place)
            seen.insert(input[0])
            seen.formUnion(made.map { "\(input[0]) \($0.prefix { $0 != ":" })" })
        }
        for word in ["connect dial", "established", "silent", "silent scan",
                     "evidence", "closed scan", "path scan", "path dial",
                     "reconnect dial", "scanned dial", "failed dial",
                     "failed expired", "tick dial", "tick scan", "tick expired"] {
            XCTAssertTrue(seen.contains(word), "the traces never reach \(word)")
        }
    }

    private func fresh(_ address: String) -> RoamingPolicy {
        RoamingPolicy(
            targetPublicKeyHash: "ab12", address: address, port: 41_151)
    }

    private func word(_ action: RoamingAction) -> String {
        switch action {
        case .beginScan: "scan"
        case .dial(let address, _, let discovered):
            "dial:\(address):\(discovered ? 1 : 0)"
        case .expired: "expired"
        }
    }

    private func word(_ status: RoamingStatus) -> String {
        switch status {
        case .attached: "attached"
        case .silent: "silent"
        case .searching: "searching"
        case .reconnecting(let address, _): "dialing:\(address)"
        }
    }
}
