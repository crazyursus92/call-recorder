import Foundation
import Network

/// HTTP-сервер на 127.0.0.1.
public final class APIServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.aozhiganov.callrecorder.api", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let port: UInt16
    private let token: String
    private let control: RecorderControl
    private let log: @Sendable (String) -> Void

    // Состояние слушателя и соединений меняется только в очереди сервера.
    private var listener: NWListener?
    private var boundPort: UInt16?
    private var stopping = false
    private var waiters: [CheckedContinuation<UInt16, Error>] = []
    private var clients: [ObjectIdentifier: HTTPConnection] = [:]

    public init(port: UInt16, token: String, control: RecorderControl,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.port = port
        self.token = token
        self.control = control
        self.log = log
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    /// Возвращает фактический порт (port 0 = любой свободный).
    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let port = self.boundPort {
                    continuation.resume(returning: port)
                } else {
                    self.waiters.append(continuation)
                    if self.listener == nil { self.listen() }
                }
            }
        }
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil { stopListening() }
        else { queue.sync { stopListening() } }
    }

    static func parameters(port: UInt16) -> NWParameters {
        // Порт задан только здесь: вместе с NWListener(using:on:) система отвечает EINVAL.
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address.loopback),
                                                      port: NWEndpoint.Port(rawValue: port) ?? .any)
        return parameters
    }

    private func listen() {
        do {
            let listener = try NWListener(using: Self.parameters(port: port))
            self.listener = listener
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                self.update(state, listener: listener)
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            listener.start(queue: queue)
        } catch {
            fail(error)
        }
    }

    private func update(_ state: NWListener.State, listener: NWListener) {
        switch state {
        case .ready where !stopping:
            guard let port = listener.port?.rawValue, port != 0 else {
                fail(ServerError.binding)
                return
            }
            boundPort = port
            complete(.success(port))
        case .failed(let error), .waiting(let error):
            if !stopping { fail(error) }
        case .cancelled:
            self.listener = nil
            boundPort = nil
            stopping = false
            if !waiters.isEmpty { listen() }
        default:
            break
        }
    }

    private func fail(_ error: Error) {
        let reason: ServerError
        if let network = error as? NWError, network == .posix(.EADDRINUSE) {
            reason = .portInUse
        } else {
            reason = .binding
        }
        shutdown()
        complete(.failure(reason))
        let log = self.log
        DispatchQueue.global(qos: .utility).async { log(reason.localizedDescription) }
    }

    private func complete(_ result: Result<UInt16, Error>) {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume(with: result) }
    }

    private func stopListening() {
        shutdown()
        complete(.failure(CancellationError()))
    }

    private func shutdown() {
        boundPort = nil
        if let listener, !stopping {
            stopping = true
            listener.cancel()
        }
        let connections = clients
        clients.removeAll()
        for connection in connections.values { connection.close() }
    }

    private func accept(_ connection: NWConnection) {
        guard let port = boundPort, clients.count < 16 else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        let client = HTTPConnection(connection, queue: queue, router: APIRouter(port: port, token: token, control: control)) {
            [weak self] in self?.clients.removeValue(forKey: id)
        }
        clients[id] = client
        client.start()
    }

    private enum ServerError: LocalizedError {
        case portInUse, binding
        var errorDescription: String? {
            switch self {
            case .portInUse: return "Порт API уже занят"
            case .binding: return "Не удалось открыть порт API на 127.0.0.1"
            }
        }
    }
}

private final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let router: APIRouter
    private let onClose: () -> Void
    private var parser = HTTPParser()
    private var timer: DispatchSourceTimer?
    private var request: Task<Void, Never>?
    private var closed = false
    private var responding = false

    init(_ connection: NWConnection, queue: DispatchQueue, router: APIRouter, onClose: @escaping () -> Void) {
        self.connection = connection
        self.queue = queue
        self.router = router
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receive()
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        armTimeout { client in client.respond(.error(.timeout), headOnly: client.parser.isHead) }
    }

    func close() {
        guard !closed else { return }
        closed = true
        stopTimer()
        request?.cancel()
        request = nil
        connection.cancel()
        onClose()
    }

    private func receive() {
        guard !closed, !responding else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, eof, error in
            guard let self, !self.closed, !self.responding else { return }
            if error != nil { self.close(); return }
            do {
                if let data, let request = try self.parser.receive(data) {
                    self.route(request)
                } else if eof {
                    self.close()
                } else {
                    self.receive()
                }
            } catch {
                self.respond(.error(error as? HTTPError ?? .badRequest), headOnly: self.parser.isHead)
            }
        }
    }

    private func route(_ message: HTTPRequest) {
        stopTimer()
        let router = self.router
        let queue = self.queue
        request = Task(priority: .utility) { [weak self] in
            let response = await router.response(to: message)
            guard !Task.isCancelled else { return }
            queue.async { [weak self] in
                self?.respond(response, headOnly: message.method == "HEAD")
            }
        }
    }

    private func respond(_ response: HTTPResponse, headOnly: Bool) {
        guard !closed, !responding else { return }
        responding = true
        stopTimer()
        request = nil
        if headOnly || response.body.length == 0 {
            send(response.head, final: true) {}
        } else {
            send(response.head) { [weak self] in
                switch response.body {
                case .data(let data): self?.send(data, final: true) {}
                case .file(let file, let offset, let length): self?.stream(file, offset: offset, remaining: length)
                }
            }
        }
    }

    private func stream(_ file: LocalFile, offset: Int64, remaining: Int64) {
        let queue = self.queue
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let chunk = try? file.read(offset: offset, count: Int(min(remaining, 64 * 1024)))
            queue.async { [weak self] in
                guard let self, !self.closed else { return }
                guard let chunk, !chunk.isEmpty else { self.close(); return }
                let sent = Int64(chunk.count)
                // Следующий кусок читаем после подтверждения отправки предыдущего.
                self.send(chunk, final: sent == remaining) { [weak self] in
                    self?.stream(file, offset: offset + sent, remaining: remaining - sent)
                }
            }
        }
    }

    private func send(_ data: Data, final: Bool = false, next: @escaping () -> Void) {
        armTimeout { $0.close() }
        connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true,
                        completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil || final { self.close() }
            else { next() }
        })
    }

    private func armTimeout(_ expired: @escaping (HTTPConnection) -> Void) {
        let deadline = DispatchTime.now() + .seconds(10)
        if let timer {
            timer.schedule(deadline: deadline)
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: deadline)
        timer.setEventHandler { [weak self] in
            if let self { expired(self) }
        }
        self.timer = timer
        timer.resume()
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
    }
}
