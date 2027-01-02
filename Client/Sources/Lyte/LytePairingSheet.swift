import SwiftUI
import LyteTransport
import LyteWire

/// The pairing sheet; the flow mirrors `wire-pair`. A link from
/// `lyte-host pair` needs only a click on Pair, and nothing is contacted
/// before it: whoever made the link, the person here decides. Without a
/// link the person pastes one, or the host's static key (checked live
/// against the advertised TXT `pkh`) and types the PIN; a host already
/// pinned under the same identity needs only the PIN. On success the host
/// static is pinned and reconnects are zero-UI Noise IK.
struct LytePairingSheet: View {
    enum Ending {
        case cancelled
        /// A pairing landed: the caller refreshes its pinned-store
        /// snapshot.
        case paired
        /// It landed, and the person wants the host's screen now.
        case connect(DiscoveredLyteHost)
    }

    let target: PairingTarget
    /// Called on dismiss.
    let onDone: (Ending) -> Void

    private enum Phase: Equatable {
        case form
        case running(String)
        /// This Mac's fingerprint, as the host's terminal shows it.
        case paired(String)
        case failed(String)
    }

    /// A link pasted into the key field of a sheet that had none.
    @State private var pastedLink: PairingLink?
    @State private var pasteProblem: String?
    @State private var hostKeyHex = ""
    @State private var pin = ""
    @State private var phase: Phase = .form
    /// A pinned key matching this host's advertised identity — the
    /// re-pair path needs no paste. Read once when the sheet appears.
    @State private var alreadyPinnedKey: [UInt8]?

    private var link: PairingLink? { target.link ?? pastedLink }

    /// The host to dial: the link's address and port once there is one.
    private var host: DiscoveredLyteHost {
        guard target.link == nil, let pastedLink else { return target.host }
        return DiscoveredLyteHost(
            name: target.host.name, address: pastedLink.address,
            port: pastedLink.port, wireVersion: nil,
            publicKeyHash: LyteDiscovery.publicKeyHash(
                ofStaticPublicKey: pastedLink.hostStaticPublicKey))
    }

    /// The pasted key parsed, nil while malformed.
    private var pastedKey: [UInt8]? {
        try? NoiseTransportCrypto.parseKeyHex(hostKeyHex)
    }

    /// Whether the pasted key matches the advertised identity hash.
    /// nil = no advertisement to check against (still allowed — manual
    /// hosts advertise nothing).
    private var pastedKeyMatchesAdvertisement: Bool? {
        guard let key = pastedKey, let pkh = host.publicKeyHash else {
            return nil
        }
        return LyteDiscovery.publicKeyHash(ofStaticPublicKey: key) == pkh
    }

    private var effectiveHostKey: [UInt8]? {
        if let link { return link.hostStaticPublicKey }
        if let pasted = pastedKey {
            guard pastedKeyMatchesAdvertisement != false else { return nil }
            return pasted
        }
        return alreadyPinnedKey
    }

    private var canPair: Bool {
        link != nil || (effectiveHostKey != nil && PairingPin.isValid(pin))
    }

    var body: some View {
        VStack(spacing: 18) {
            Text("Pair with \(host.name)")
                .font(.title2.weight(.semibold))
            Text("\(host.address):\(String(host.port))")
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)

            switch phase {
            case .form:
                if link != nil { linkForm } else { form }
            case .running(let line):
                ProgressView()
                    .controlSize(.small)
                Text(line)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 360)
                    .multilineTextAlignment(.center)
            case .paired(let fingerprint):
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.green)
                Text("Paired. From now on, Lyte connects without a PIN.")
                    .font(.callout)
                Text("This Mac’s fingerprint is \(fingerprint). "
                    + "The host shows the same one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                HStack {
                    Button("Done") { onDone(.paired) }
                    Button("Connect") { onDone(.connect(host)) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 34))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 380)
                    .multilineTextAlignment(.center)
                HStack {
                    Button("Try Again") { phase = .form }
                        .buttonStyle(.borderedProminent)
                    Button("Cancel") { onDone(.cancelled) }
                }
            }
        }
        .padding(28)
        .frame(minWidth: 460)
        .onAppear {
            alreadyPinnedKey = loadPinnedHosts()
                .host(publicKeyHash: host.publicKeyHash)?.staticPublicKey
        }
    }

    private var linkForm: some View {
        VStack(spacing: 16) {
            Text("Pair only if you, or someone you trust, just ran "
                + "lyte-host pair on that computer.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 360)
                .multilineTextAlignment(.center)
            HStack {
                Button("Cancel") { onDone(.cancelled) }
                    .keyboardShortcut(.cancelAction)
                // No default action: a web page can open this sheet under
                // a person who is typing, and Return must not accept it.
                Button("Pair") { startPairing() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder
    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            if alreadyPinnedKey != nil && hostKeyHex.isEmpty {
                Label("Known identity — using the pinned key",
                      systemImage: "key.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Link from lyte-host pair, or the host’s key")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("lyte://pair…", text: $hostKeyHex)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .onChange(of: hostKeyHex) { _, text in take(text) }
                    if let pasteProblem {
                        Label(pasteProblem, systemImage: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if !hostKeyHex.isEmpty {
                        switch pastedKeyMatchesAdvertisement {
                        case .some(true):
                            Label("Matches this host's advertised identity",
                                  systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        case .some(false):
                            Label("Does not match this host’s advertised identity",
                                  systemImage: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                        case .none:
                            if pastedKey == nil {
                                Label("Not a link or a 64-digit key yet",
                                      systemImage: "circle.dotted")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("PIN from lyte-host pair")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("6 digits", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    // A bordered field's height follows its control size,
                    // not its font; smaller sizes clip these digits.
                    .controlSize(.extraLarge)
                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                    .frame(width: 140)
            }
            HStack {
                Spacer()
                Button("Cancel") { onDone(.cancelled) }
                Button("Pair") { startPairing() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canPair)
            }
        }
    }

    /// A whole link in the key field replaces the form with the link's own.
    private func take(_ text: String) {
        pasteProblem = nil
        switch PairingTarget.paste(text, for: target.host) {
        case .link(let link):
            pastedLink = link
            hostKeyHex = ""
        case .refused(let why):
            pasteProblem = why
        case nil:
            break
        }
    }

    private func startPairing() {
        guard let hostKey = effectiveHostKey else { return }
        phase = .running("Unlocking client identity…")
        let target = host
        let pin = link?.pin ?? pin
        Task { @MainActor in
            let identity: NoiseKeyPair
            do {
                identity = try await ClientNoiseIdentityProvider.shared
                    .identity()
            } catch {
                phase = .failed(
                    "Keychain refused the client identity (\(error)) "
                        + "— the app must be built via Scripts/make-app.sh "
                        + "so its signature is stable")
                return
            }
            guard case .running = phase else { return }
            phase = .running("Connecting…")
            let config = LytePairing.Config(
                hostAddress: target.address,
                hostPort: target.port,
                hostStaticPublicKey: hostKey,
                pin: pin,
                clientStaticKeys: identity,
                onProgress: { line in
                    Task { @MainActor in
                        if case .running = phase { phase = .running(line) }
                    }
                })
            let outcome = await Task.detached {
                LytePairing.run(config)
            }.value
            guard case .paired(let key) = outcome else {
                phase = .failed(outcome.failureMessage ?? "Pairing failed.")
                return
            }
            var store = loadPinnedHosts()
            store.pinPaired(
                staticPublicKey: key, name: target.name,
                address: target.address, port: target.port)
            do {
                try store.save()
                phase = .paired(KeyFingerprint.text(of: identity.publicKey))
            } catch {
                phase = .failed("Paired, but saving the pin failed: \(error)")
            }
        }
    }
}
