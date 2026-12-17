import Darwin
import Foundation
import Network
import XCTest
@testable import APIKit

extension APIKitTests {
    func testListenerUsesIPv4Loopback() {
        let endpoint = APIServer.parameters(port: 0).requiredLocalEndpoint
        XCTAssertEqual(endpoint, .hostPort(host: .ipv4(IPv4Address.loopback), port: .any))
    }

    func testServerWithURLSessionAndStreaming() async throws {
        let root = try makeRoot()
        let dir = try makeRecording(root)
        let contents = Data((0..<(256 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        try contents.write(to: dir.appendingPathComponent("mic.m4a"))
        let server = APIServer(port: 0, token: testToken, control: FakeRecorder(folders: [root]))
        defer { server.stop() }
        let port = try await server.start()
        XCTAssertGreaterThan(port, 0)
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (health, answer) = try await send(session, port, "/v1/health", authorized: false)
        XCTAssertEqual(answer.statusCode, 200)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: health) as? [String: Bool], ["ok": true])
        XCTAssertEqual(answer.value(forHTTPHeaderField: "Connection")?.lowercased(), "close")

        let path = "/v1/recordings/\(testID)/files/mic.m4a"
        let (whole, wholeResponse) = try await send(session, port, path)
        XCTAssertEqual(wholeResponse.statusCode, 200)
        XCTAssertEqual(whole, contents)
        let range = "bytes=900-150000"
        let (part, partial) = try await send(session, port, path, range: range)
        XCTAssertEqual(partial.statusCode, 206)
        XCTAssertEqual(part, contents.subdata(in: 900..<150001))
        XCTAssertEqual(partial.value(forHTTPHeaderField: "Content-Range"), "bytes 900-150000/262144")
        let (empty, head) = try await send(session, port, path, method: "HEAD", range: range)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(head.statusCode, 206)
        XCTAssertEqual(head.value(forHTTPHeaderField: "Content-Length"), String(part.count))
        let raw = try RawClient(port)
        try raw.send("HEAD \(path) HTTP/1.1\r\nHost: localhost:\(port)\r\nAuthorization: Bearer \(testToken)\r\n\r\n")
        let wire = try raw.readAll().components(separatedBy: "\r\n\r\n")
        XCTAssertEqual(wire.count, 2)
        XCTAssertEqual(wire.last, "")
        let (emptyError, rejected) = try await send(session, port, path, method: "HEAD", range: "bytes=999999-")
        XCTAssertTrue(emptyError.isEmpty)
        XCTAssertEqual(rejected.statusCode, 416)
        XCTAssertEqual(rejected.value(forHTTPHeaderField: "Content-Range"), "bytes */262144")
    }

    func testRepeatedStartStopAndOccupiedPort() async throws {
        let control = FakeRecorder()
        let first = APIServer(port: 0, token: testToken, control: control)
        defer { first.stop() }
        async let firstStart = first.start()
        async let parallelStart = first.start()
        let (port, samePort) = try await (firstStart, parallelStart)
        XCTAssertEqual(port, samePort)
        let occupied = APIServer(port: port, token: testToken, control: control)
        defer { occupied.stop() }
        do {
            _ = try await occupied.start()
            XCTFail("Занятый порт открылся")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Порт API уже занят")
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        for _ in 0..<3 {
            first.stop()
            first.stop()
            let newPort = try await first.start()
            let (_, response) = try await send(session, newPort, "/v1/health", authorized: false)
            XCTAssertEqual(response.statusCode, 200)
        }
        // Тот же экземпляр на фиксированном порту после остановки.
        let fixed = APIServer(port: port, token: testToken, control: control)
        defer { fixed.stop() }
        first.stop()
        try await Task.sleep(nanoseconds: 100_000_000)
        let fixedPort = try await fixed.start()
        XCTAssertEqual(fixedPort, port)
        fixed.stop()
        let restarted = try await fixed.start()
        XCTAssertEqual(restarted, port)
    }

    func testSlowReadTimesOutAndOtherRequestsWork() async throws {
        let server = APIServer(port: 0, token: testToken, control: FakeRecorder())
        defer { server.stop() }
        let port = try await server.start()
        let slow = try RawClient(port)
        try slow.send("GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n")
        let start = ContinuousClock.now
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (_, response) = try await send(session, port, "/v1/health")
        XCTAssertEqual(response.statusCode, 200)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try slow.send("X-Slow")
        XCTAssertTrue(try slow.readAll().hasPrefix("HTTP/1.1 408 "))
        let elapsed = start.duration(to: .now)
        XCTAssertGreaterThan(elapsed, .seconds(8))
        XCTAssertLessThan(elapsed, .seconds(14))
    }

    func testConnectionLimitAndAbortedClients() async throws {
        let root = try makeRoot()
        let dir = try makeRecording(root)
        let handle = try FileHandle(forWritingTo: dir.appendingPathComponent("mic.m4a"))
        try handle.truncate(atOffset: 32 * 1024 * 1024)
        try handle.close()
        let server = APIServer(port: 0, token: testToken, control: FakeRecorder(folders: [root]))
        defer { server.stop() }
        let port = try await server.start()
        var clients = try (0..<16).map { _ in try RawClient(port) }
        for client in clients {
            try client.send("GET /v1/health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n")
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        do {
            _ = try await send(session, port, "/v1/health")
            XCTFail("Сервер принял больше 16 соединений")
        } catch let error as URLError {
            XCTAssertNotEqual(error.code, .timedOut)
        }
        clients.removeAll()
        try await Task.sleep(nanoseconds: 100_000_000)
        // Закрываем клиент после заголовков, пока большая дорожка ещё передаётся.
        do {
            let client = try RawClient(port)
            try client.send("GET /v1/recordings/\(testID)/files/mic.m4a HTTP/1.1\r\nHost: localhost:\(port)\r\n"
                            + "Authorization: Bearer \(testToken)\r\n\r\n")
            XCTAssertTrue(try client.readHead().hasPrefix("HTTP/1.1 200 "))
        }
        let (_, response) = try await send(session, port, "/v1/health")
        XCTAssertEqual(response.statusCode, 200)
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }

    private func send(_ session: URLSession, _ port: UInt16, _ path: String, method: String = "GET",
                      range: String? = nil, authorized: Bool = true) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + path))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(range, forHTTPHeaderField: "Range")
        if authorized { request.setValue("Bearer " + testToken, forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }
}

private final class RawClient {
    private let fd: Int32

    init(_ port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw fileError() }
        do {
            var yes: Int32 = 1
            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { throw fileError() }
            var address = sockaddr_in()
            let length = socklen_t(MemoryLayout<sockaddr_in>.size)
            address.sin_len = UInt8(length)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
            }
            guard result == 0 else { throw fileError() }
        } catch {
            close(fd)
            throw error
        }
    }

    deinit { close(fd) }

    func send(_ message: String) throws {
        let bytes = Array(message.utf8)
        try bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            while offset < buffer.count {
                let sent = Darwin.send(fd, buffer.baseAddress?.advanced(by: offset), buffer.count - offset, 0)
                guard sent > 0 else { throw fileError() }
                offset += sent
            }
        }
    }

    func readHead() throws -> String { try read(stopAtHead: true) }
    func readAll() throws -> String { try read(stopAtHead: false) }

    private func read(stopAtHead: Bool) throws -> String {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while true {
            let bytes = recv(fd, &buffer, buffer.count, 0)
            if bytes == 0 { break }
            guard bytes > 0 else { throw fileError() }
            data.append(contentsOf: buffer.prefix(bytes))
            if stopAtHead, data.range(of: Data([13, 10, 13, 10])) != nil { break }
        }
        return String(decoding: data, as: UTF8.self)
    }
}
