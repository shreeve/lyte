// `lyte-host pair`: the terminal half of pairing. It opens no screen and no
// network socket: HostIO's PairingCommand asks the running host.

import Foundation
import HostIO
import HostWire
import LyteIO
import LyteWire

/// Returns the process's exit status.
func pair(_ args: [String]) throws -> Int32 {
    var address: String?
    var cursor = ArgumentCursor(args[...])
    while let flag = cursor.next() {
        switch flag {
        case "--address":
            address = try cursor.value(flag, "an IPv4 address") {
                PairingLink.isUsableIPv4($0) ? $0 : nil
            }
        case "--help", "-h":
            print(PairingCommand.usage)
            return 0
        default:
            throw HostError("unknown argument \(flag) (try lyte-host pair --help)")
        }
    }
    lyteInstallTerminationHandlers()
    return PairingCommand(
        directory: try HostPaths.current().runtimeDirectory,
        address: address,
        traits: .standardOutput(),
        addresses: HostAddress.current,
        interrupted: { lyteTerminationRequested != 0 },
        write: {
            fputs($0, stdout)
            fflush(stdout)
        },
        now: { SystemMonotonicClock.nowNanoseconds }
    ).run()
}
