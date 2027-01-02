import Foundation
import LyteTransport
import SwiftUI

/// One window = one connection. Starts in the connect state; becomes a
/// pure stream when a session launches.
struct ConnectionWindow: View {
    var autoconnect: String?
    @State private var model = ConnectionModel()
    @State private var didAutoconnect = false
    @State private var pairingTarget: PairingTarget?
    @State private var openedLink: String?

    /// A pairing link opened from elsewhere never interrupts a stream, a
    /// connect or another pairing: only a window at rest takes one, and
    /// with none at rest the system opens a new window for it.
    private var takesLinks: Bool {
        guard pairingTarget == nil, openedLink == nil else { return false }
        switch model.phase {
        case .pickHost, .failed: return true
        case .connecting, .streaming: return false
        }
    }

    init(autoconnect: String? = nil) {
        self.autoconnect = autoconnect
    }

    var body: some View {
        Group {
            switch model.phase {
            case .pickHost, .connecting, .failed:
                ConnectView(
                    model: model, pairingTarget: $pairingTarget,
                    openedLink: $openedLink)
            case .streaming:
                StreamContainer(model: model)
                    .task {
                        await DiagnosticBenchmark.run(model: model)
                    }
            }
        }
        .navigationTitle(model.windowTitle)
        .onOpenURL { url in
            // Whatever the system delivers, a link never takes the place
            // of the one the person is reading.
            if takesLinks { openedLink = url.absoluteString }
        }
        .handlesExternalEvents(
            preferring: takesLinks ? ["*"] : [],
            allowing: takesLinks ? ["*"] : [])
        .focusedSceneValue(\.connection, model)
        .frame(minWidth: 480, minHeight: 320)
        .overlay(alignment: .topLeading) {
            if let badge = DiagnosticEnvironment.current[
                "LYTE_DIAGNOSTIC_BUILD_BADGE"
            ] {
                Text(badge)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.78), in: RoundedRectangle(
                        cornerRadius: 4))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .task {
            // Repeatable real-app diagnostics without UI scripting. Normal
            // launches never enter this path; setting LYTE_AUTOCONNECT to a
            // pinned host's name exercises the exact production window,
            // renderer, input, helper, and session lifecycle.
            guard !didAutoconnect, let requested = autoconnect else { return }
            didAutoconnect = true
            // A LaunchServices start is the path macOS subjects to Local
            // Network privacy. Let Bonjour finish its authorization probe
            // before a diagnostic UDP send; otherwise autoconnect can race
            // the prompt and collapse a policy decision into errno 65.
            let preflight = await LyteDiscovery.scan(duration: 1.0)
            if let problem = preflight.blockingAccessProblem {
                model.phase = .failed(.localNetwork(
                    problem,
                    diagnosticDetail: "autoconnect preflight: \(problem)"))
                return
            }
            let store = loadPinnedHosts()
            var probe = in_addr()
            let requestedIsAddress =
                inet_pton(AF_INET, requested, &probe) == 1
            let matched = store.hosts.values.first(where: {
                $0.name.localizedCaseInsensitiveContains(requested)
                    || $0.address == requested
            })
            // An IP-shaped request whose address no pin remembers is a
            // transport override (the host changed networks). With
            // exactly one pin there is no ambiguity about who we mean,
            // and Noise still enforces the identity.
            let fallback = (matched == nil && requestedIsAddress
                && store.hosts.count == 1) ? store.hosts.values.first : nil
            guard let pinned = matched ?? fallback,
                  let publicKeyHash = pinned.publicKeyHash else {
                NSLog(
                    "lyte diagnostic: no pinned host matches %@ (%d pins)",
                    requested, store.hosts.count)
                return
            }
            let dialAddress = requestedIsAddress ? requested : pinned.address
            NSLog(
                "lyte diagnostic: autoconnecting %@:%d",
                dialAddress, pinned.port)
            await model.connectLyte(DiscoveredLyteHost(
                name: pinned.name,
                address: dialAddress,
                port: pinned.port,
                wireVersion: nil,
                publicKeyHash: publicKeyHash))
        }
        .onAppear { OpenConnections.shared.insert(model) }
        .onDisappear {
            // One window = one connection, so the window going away IS
            // the disconnect — including mid-connect, where it must
            // invalidate the in-flight dial. The modifier sits on the
            // whole body: phase flips inside the Group never fire it.
            model.disconnect()
        }
    }
}
