import XCTest
@testable import Lyte

/// The app-launch registration decision: the root helper is registered
/// only when it must be, and never before the embedded binary validates.
final class HelperRegistrationTests: XCTestCase {
    private struct Refusal: Error {}

    /// A scripted system: each `register()` takes its next step, and the
    /// last step repeats.
    private final class Books: @unchecked Sendable {
        enum Step { case takes, dropped, throwsError, needsApproval }

        private let lock = NSLock()
        private var calls: [String] = []
        var status: HelperRegistration.Status
        var steps: [Step]
        /// What the status becomes during a pause.
        var statusAfterPause: HelperRegistration.Status?

        init(_ status: HelperRegistration.Status = .enabled,
             steps: [Step] = [.takes]) {
            self.status = status
            self.steps = steps
        }

        func note(_ call: String) { lock.withLock { calls.append(call) } }
        var log: [String] { lock.withLock { calls } }
        func count(_ call: String) -> Int { log.filter { $0 == call }.count }

        func register() throws {
            note("register")
            switch steps.count > 1 ? steps.removeFirst() : steps[0] {
            case .takes: status = .enabled
            case .dropped: status = .notRegistered
            case .throwsError: throw Refusal()
            case .needsApproval:
                status = .requiresApproval
                throw Refusal()
            }
        }
    }

    private func registration(
        answers version: String? = nil,
        helperValid: @escaping () -> Bool = { true },
        unregisterFinishes: Bool = true,
        books: Books
    ) -> HelperRegistration {
        HelperRegistration(
            expectedVersion: "2",
            status: { books.status },
            probeVersion: { books.note("probe"); return version },
            validateEmbeddedHelper: {
                books.note("validate")
                if !helperValid() { throw Refusal() }
            },
            unregister: { finished in
                books.note("unregister")
                guard unregisterFinishes else { return }
                DispatchQueue.global().async {
                    books.note("unregistered")
                    finished()
                }
            },
            register: { try books.register() },
            pause: {
                books.note("pause")
                if let next = books.statusAfterPause { books.status = next }
            },
            unregisterLimit: unregisterFinishes ? .seconds(60) : .seconds(0))
    }

    func testCurrentHelperIsLeftRegisteredAsIs() {
        let books = Books(.enabled)
        XCTAssertEqual(
            registration(answers: "2", books: books).run(), .current)
        XCTAssertEqual(books.log, ["probe"],
                       "a launch must not re-trust the disk")
    }

    /// Registering while the old registration is still going away leaves
    /// the service unregistered, and the wait gives the bundle time to
    /// change, so the helper validates again just before it is trusted.
    func testSilentOrStaleHelperIsReplacedOnceTheOldOneIsGone() {
        for answer in [nil, "1"] {
            let books = Books(.enabled)
            XCTAssertEqual(
                registration(answers: answer, books: books).run(), .registered)
            XCTAssertEqual(books.log, [
                "probe", "validate", "unregister", "unregistered",
                "validate", "register",
            ])
        }
    }

    func testAnUnregistrationThatNeverFinishesDoesNotBlockForever() {
        let books = Books(.enabled)
        XCTAssertEqual(
            registration(unregisterFinishes: false, books: books).run(),
            .registered)
        XCTAssertEqual(books.count("register"), 1)
    }

    func testARegistrationThatDoesNotTakeIsTriedAgain() {
        for step in [Books.Step.dropped, .throwsError] {
            let books = Books(.notRegistered, steps: [step, .takes])
            XCTAssertEqual(registration(books: books).run(), .registered)
            XCTAssertEqual(books.status, .enabled)
            XCTAssertEqual(books.log, [
                "validate", "register", "pause", "validate", "register",
            ])
        }
    }

    func testARegistrationThatNeverTakesIsReportedAfterBoundedTries() {
        let books = Books(.notRegistered, steps: [.dropped])
        guard case .failed = registration(books: books).run()
        else { return XCTFail("a registration that is missing must say so") }
        XCTAssertEqual(books.count("register"), HelperRegistration.attempts)
    }

    /// An "already registered" error means the old registration is still
    /// there; its enabled status is not the new helper's.
    func testAnEnabledStatusIsNotSuccessWhenRegisterWasRefused() {
        let books = Books(.enabled, steps: [.throwsError])
        guard case .failed = registration(books: books).run()
        else { return XCTFail("the old registration passed for the new one") }
    }

    func testARegistrationThatTakesDuringThePauseIsNotRepeated() {
        let books = Books(.notRegistered, steps: [.dropped])
        books.statusAfterPause = .enabled
        XCTAssertEqual(registration(books: books).run(), .registered)
        XCTAssertEqual(books.count("register"), 1)
    }

    func testARegistrationThatNeedsApprovalIsNotTriedAgain() {
        let refused = Books(.notRegistered, steps: [.needsApproval])
        XCTAssertEqual(registration(books: refused).run(), .awaitingApproval)
        XCTAssertEqual(refused.count("register"), 1)

        let late = Books(.notRegistered, steps: [.dropped])
        late.statusAfterPause = .requiresApproval
        XCTAssertEqual(registration(books: late).run(), .awaitingApproval)
        XCTAssertEqual(late.count("register"), 1)
    }

    func testForeignHelperIsNeverRegistered() {
        for status in [HelperRegistration.Status.enabled, .notRegistered] {
            let books = Books(status)
            guard case .refused = registration(
                helperValid: { false }, books: books).run()
            else { return XCTFail("\(status): an invalid helper was not refused") }
            XCTAssertEqual(books.count("register"), 0)
            XCTAssertEqual(books.count("unregister"), 0,
                           "a refusal leaves the existing registration alone")
        }
    }

    func testAHelperReplacedBetweenTriesIsNeverRegistered() {
        let books = Books(.notRegistered, steps: [.dropped])
        guard case .refused = registration(
            helperValid: { books.count("pause") == 0 }, books: books).run()
        else { return XCTFail("a helper swapped mid-retry was not refused") }
        XCTAssertEqual(books.count("register"), 1)
    }

    func testMissingRegistrationRegistersWithoutUnregistering() {
        for status in [HelperRegistration.Status.notRegistered, .notFound] {
            let books = Books(status)
            XCTAssertEqual(registration(books: books).run(), .registered)
            XCTAssertEqual(books.log, ["validate", "register"])
        }
    }

    func testPendingApprovalIsNeverReRegistered() {
        let books = Books(.requiresApproval)
        XCTAssertEqual(registration(books: books).run(), .awaitingApproval)
        XCTAssertEqual(books.log, [])
    }

    func testRegisterFailureIsReported() {
        let books = Books(.notRegistered, steps: [.throwsError])
        guard case .failed = registration(books: books).run()
        else { return XCTFail("a failed register must say so") }
    }
}
