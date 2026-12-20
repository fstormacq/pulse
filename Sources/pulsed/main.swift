import Foundation
import PulseDaemonCore
import PulseProtocol

// Logic-free entry point: everything testable lives in PulseDaemonCore.
// Pulse.app's service first removes a classic install, before touching the SMC.
let service = daemonPrepareService()
let daemon = PulseDaemon(service: service)
daemon.start()
let listener = NSXPCListener(machServiceName: service.kind.machServiceName)
let delegate = ListenerDelegate(daemon: daemon)
listener.delegate = delegate
listener.resume()

// Graceful termination (launchctl bootout, system shutdown): restore hardware
// defaults before exiting so a stopped daemon never leaves charging disabled.
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let terminationSignals = [SIGTERM, SIGINT].map { signalNumber in
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler {
        daemonHandleTermination(daemon: daemon)
    }
    source.resume()
    return source
}
_ = terminationSignals

daemonLogStartupMode()
RunLoop.main.run()
