import Foundation
import LGTMCore
import LGTMCrypto
import LGTMNotifier

#if !canImport(CryptoKit)
useCrypto(LinuxCrypto())
#endif

let environment = ProcessInfo.processInfo.environment
switch CommandLine.arguments.dropFirst().first {
case nil:
    // The first process in a container only gets signals it asks for. The state is always complete on disk, so it can end at any time.
    signal(SIGTERM) { _ in _exit(0) }
    signal(SIGINT) { _ in _exit(0) }
    await Program.run(environment)
case "health": exit((try? Settings(environment)).map { Program.isHealthy($0) } == true ? 0 : 1)
case "version": print(Program.version)
default:
    print("Usage: lgtm-notifier [health|version]")
    exit(2)
}
