import ArgumentParser
import LyteCore
import LyteWire
import XCTest
@testable import lyte_cli

/// Arguments that used to trap mid-run or leak are refused at parse time.
final class ArgumentValidationTests: XCTestCase {
    /// `--pin -` keeps the PIN out of `ps`: it arrives on standard input.
    func testPinCanArriveOnStandardInput() throws {
        XCTAssertNoThrow(try WirePair.parse(["pup", "--pin", "-"]))
        XCTAssertEqual(
            try WirePair.resolvedPin("-", readLine: { "123456 " }), "123456")
        XCTAssertEqual(
            try WirePair.resolvedPin("654321", readLine: {
                XCTFail("an argued PIN never reads standard input")
                return nil
            }),
            "654321")
        XCTAssertThrowsError(try WirePair.resolvedPin("-", readLine: { nil }))
        XCTAssertThrowsError(try WirePair.resolvedPin("-", readLine: { "12ab56" }))
        XCTAssertThrowsError(try WirePair.parse(["pup", "--pin", "12"]))
    }

    /// A pairing link is the whole target, so nothing may contradict it,
    /// and `-` keeps it out of `ps` as it does a PIN.
    func testAPairingLinkIsTheWholeTarget() throws {
        let link = try XCTUnwrap(PairingLink(
            address: "10.0.0.5", port: 41_151,
            hostStaticPublicKey: [UInt8](repeating: 9, count: 32),
            pin: "042917"))
        XCTAssertNoThrow(try WirePair.parse([link.text]))
        XCTAssertNoThrow(try WirePair.parse(["-"]))
        XCTAssertEqual(
            try WirePair.resolvedLink("-", readLine: { link.text }), link)
        XCTAssertEqual(
            try WirePair.resolvedLink(link.text, readLine: {
                XCTFail("an argued link never reads standard input")
                return nil
            }),
            link)
        for extra in [["--pin", "042917"], ["--port", "41151"],
                      ["--host-key", String(repeating: "09", count: 32)]] {
            XCTAssertThrowsError(try WirePair.parse([link.text] + extra), "\(extra)")
        }
        XCTAssertThrowsError(try WirePair.parse([String(link.text.dropLast())]))
        XCTAssertThrowsError(try WirePair.parse(["pup"]), "a name needs a PIN")
        XCTAssertThrowsError(try WirePair.resolvedLink("-", readLine: { nil }))
    }

    /// wire-view prints a book's non-zero scalars, nested books by path,
    /// optionals unwrapped, and a histogram as p50/p99 milliseconds.
    func testStatsBooksPrintOnlyWhatMoved() {
        struct Inner { var late: UInt64 = 3; var target: Int = 0 }
        struct Book {
            var sent: UInt64 = 7
            var failed: UInt64 = 0
            var sigma = 12.5
            var quiescent = true
            var stamp: UInt32? = 9
            var missing: UInt32?
            var jitter = Inner()
            var latency = Histogram<UInt64>()
        }
        var book = Book()
        book.latency.record(2_000)
        XCTAssertEqual(WireViewStatsPrinter.fields(book), [
            "sent=7", "sigma=12.5", "quiescent", "stamp=9", "jitter.late=3",
            "latency=2.0/2.0ms",
        ])
    }
}
