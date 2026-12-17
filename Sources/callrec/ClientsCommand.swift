import Darwin
import DetectKit
import Foundation

func runClientsCommand(watch: Bool) {
    var stopped = false
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    interrupt.setEventHandler { stopped = true }
    terminate.setEventHandler { stopped = true }
    interrupt.resume(); terminate.resume()
    defer { interrupt.cancel(); terminate.cancel() }

    var previous: [MicClient]?
    var previousReady: Bool?
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    var nextPrint: TimeInterval = 0
    while !stopped {
        autoreleasepool {
            let moment = ProcessInfo.processInfo.systemUptime
            if moment >= nextPrint {
                let clients = MicUsage.activeClients()
                let ready = MicUsage.isReady
                if ready {
                    if previous != clients || previousReady != ready {
                        print("\(Date().ISO8601Format()) Клиенты микрофона: \(clients.count)")
                        for client in clients {
                            print("  pid=\(client.pid) app=\(client.appBundleID) name=\(client.appName) process=\(client.processBundleID)")
                        }
                        previous = clients
                    }
                    if !watch { stopped = true }
                } else if watch && previousReady != ready {
                    print("Снимок клиентов пока недоступен; ожидается синхронизация HAL")
                } else if !watch && moment >= deadline {
                    fail("Снимок клиентов не готов за 5 с; проверьте журнал category=detect")
                }
                previousReady = ready
                nextPrint = moment + (ready ? 1 : 0.1)
                fflush(stdout)
            }
            if !stopped { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
        }
    }
}
