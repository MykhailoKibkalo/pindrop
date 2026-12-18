//
//  LocalHTTPTestServer.swift
//  PindropTests
//
//  Created on 2026-12-18.
//

import Foundation
import Network

/// Minimal HTTP/1.1 server bound to 127.0.0.1 on an ephemeral port. Each route follows a
/// scripted behavior so tests can exercise real URLSession traffic (status codes, timeouts,
/// dropped connections) without leaving the machine.
final class LocalHTTPTestServer: @unchecked Sendable {
    enum Behavior: Sendable {
        /// Reply with a status and body, then close the connection.
        case respond(status: Int, body: String, contentType: String = "application/json")
        /// Reply only after a delay, like the board's on-demand Whisper cold start.
        case respondAfter(delay: TimeInterval, status: Int, body: String)
        /// Accept the request and never answer (client-side timeout).
        case hang
        /// Close the connection as soon as the request head arrives, before the body is read
        /// and before any response bytes are sent.
        case dropMidRequest
    }

    struct Request: Sendable {
        let method: String
        let path: String
        /// Header names are lowercased.
        let headers: [String: String]
        let body: Data
    }

    enum ServerError: Error {
        case listenerFailed(String)
        case portUnavailable
    }

    private let queue = DispatchQueue(label: "LocalHTTPTestServer")
    private let lock = NSLock()
    private var listener: NWListener?
    private var behaviors: [String: Behavior] = [:]
    private var recorded: [Request] = []
    private var openConnections: [ObjectIdentifier: NWConnection] = [:]
    private(set) var port: UInt16 = 0

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    var receivedRequests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func requests(path: String) -> [Request] {
        receivedRequests.filter { $0.path == path }
    }

    func setBehavior(_ behavior: Behavior, method: String, path: String) {
        lock.lock()
        behaviors["\(method.uppercased()) \(path)"] = behavior
        lock.unlock()
    }

    func start() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // State updates arrive on the serial `queue`, so the flag needs no extra locking.
            let once = ResumeOnce()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case .failed(let error):
                    once.run { continuation.resume(throwing: ServerError.listenerFailed(error.localizedDescription)) }
                case .cancelled:
                    once.run { continuation.resume(throwing: ServerError.listenerFailed("cancelled")) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        guard let port = listener.port?.rawValue, port != 0 else {
            throw ServerError.portUnavailable
        }
        self.port = port
    }

    func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        let connections = Array(openConnections.values)
        openConnections.removeAll()
        lock.unlock()
        connections.forEach { $0.cancel() }
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        lock.lock()
        openConnections[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func close(_ connection: NWConnection) {
        lock.lock()
        openConnections.removeValue(forKey: ObjectIdentifier(connection))
        lock.unlock()
        connection.cancel()
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data {
                buffer.append(data)
            }

            if let head = Self.parseHead(buffer) {
                let behavior = self.behavior(method: head.method, path: head.path)
                if case .dropMidRequest = behavior {
                    self.record(Request(method: head.method, path: head.path, headers: head.headers, body: Data()))
                    self.close(connection)
                    return
                }

                let contentLength = Int(head.headers["content-length"] ?? "") ?? 0
                if buffer.count >= head.bodyOffset + contentLength {
                    let body = buffer.subdata(in: head.bodyOffset..<(head.bodyOffset + contentLength))
                    self.record(Request(method: head.method, path: head.path, headers: head.headers, body: body))
                    self.respond(on: connection, behavior: behavior)
                    return
                }
            }

            if isComplete || error != nil {
                self.close(connection)
                return
            }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private func respond(on connection: NWConnection, behavior: Behavior) {
        switch behavior {
        case .hang:
            return
        case .dropMidRequest:
            close(connection)
        case .respondAfter(let delay, let status, let body):
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.respond(on: connection, behavior: .respond(status: status, body: body))
            }
        case .respond(let status, let body, let contentType):
            let bodyData = Data(body.utf8)
            var response = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
            response += "Content-Type: \(contentType)\r\n"
            response += "Content-Length: \(bodyData.count)\r\n"
            response += "Connection: close\r\n\r\n"
            var payload = Data(response.utf8)
            payload.append(bodyData)
            connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
                self?.close(connection)
            })
        }
    }

    private func behavior(method: String, path: String) -> Behavior {
        lock.lock()
        defer { lock.unlock() }
        return behaviors["\(method.uppercased()) \(path)"]
            ?? .respond(status: 404, body: "{\"error\":\"not found\"}")
    }

    private func record(_ request: Request) {
        lock.lock()
        recorded.append(request)
        lock.unlock()
    }

    private struct Head {
        let method: String
        let path: String
        let headers: [String: String]
        let bodyOffset: Int
    }

    private static func parseHead(_ buffer: Data) -> Head? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: separator),
              let text = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .utf8)
        else {
            return nil
        }

        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let rawPath = String(requestLine[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath
        return Head(method: String(requestLine[0]), path: path, headers: headers, bodyOffset: range.upperBound)
    }

    private static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private var didRun = false

    func run(_ body: () -> Void) {
        guard !didRun else { return }
        didRun = true
        body()
    }
}
