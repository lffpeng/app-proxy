import Foundation
import Network
import os

// ProxyBridge receives numeric addresses from macOS. For Antigravity HTTPS,
// preserve the hostname when handing the connection to FlClash for routing.
@MainActor
final class HostnameRelay {
    private let listener: NWListener
    private let password = UUID().uuidString
    private let upstreamPort: NWEndpoint.Port
    private var connections: [UUID: RelayConnection] = [:]
    private(set) var running = false
    private var stopped = false

    init(port: Int) throws {
        guard let number = UInt16(exactly: port), let port = NWEndpoint.Port(rawValue: number) else {
            throw RoutingError("FlClash 端口无效。")
        }
        upstreamPort = port
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> BridgeProfile.Proxy {
        listener.newConnectionHandler = { [weak self] client in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped, self.connections.count < 512 else {
                    client.cancel()
                    return
                }
                let id = UUID()
                let flow = RelayConnection(client: client, port: self.upstreamPort)
                self.connections[id] = flow
                await flow.run(password: self.password)
                self.connections.removeValue(forKey: id)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready: self.running = true
                case .failed, .cancelled: self.stop()
                default: break
                }
            }
        }
        listener.start(queue: .main)
        let deadline = ContinuousClock.now + .seconds(3)
        while !running && !stopped && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard running, !stopped, let port = listener.port else {
            throw RoutingError("无法启动 Antigravity 本机域名转发。")
        }
        return BridgeProfile.Proxy(id: BridgeProfile.relayID, port: Int(port.rawValue),
                                   username: RelayConnection.username, password: password)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        running = false
        listener.cancel()
        for flow in connections.values { flow.close() }
        connections.removeAll()
    }
}

private final class RelayConnection: Sendable {
    static let username = "AppProxy"
    private static let queue = DispatchQueue(label: "AppProxy.HostnameRelay")
    private static let httpsPort = Data([0x01, 0xbb]) // SOCKS5 network byte order, port 443
    private let client: NWConnection
    private let port: NWEndpoint.Port
    private let current: OSAllocatedUnfairLock<NWConnection?>

    init(client: NWConnection, port: NWEndpoint.Port) {
        self.client = client
        self.port = port
        current = OSAllocatedUnfairLock(initialState: NWConnection(host: .ipv4(.loopback), port: port, using: .tcp))
    }

    func close() {
        client.cancel()
        current.withLock {
            $0?.cancel()
            $0 = nil
        }
    }

    func run(password: String) async {
        client.start(queue: Self.queue)
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            close()
        }
        defer {
            timeout.cancel()
            close()
        }
        do {
            let address = try await acceptRequest(password: password)
            let (host, initialData) = try await readHello()
            guard let first = current.withLock({ $0 }) else { return }
            let upstream: NWConnection
            if let host {
                let (connected, reply) = try await startTLS(first, host: host, hello: initialData)
                upstream = connected
                try await client.write(reply)
            } else {
                upstream = first
                try await connect(upstream, to: address)
                try await upstream.write(initialData)
            }
            timeout.cancel()
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.client.forward(to: upstream) }
                group.addTask { try await upstream.forward(to: self.client) }
                defer { close() }
                try await group.next()
            }
        } catch {
            // A failed handshake or a peer disconnect closes just this flow.
        }
    }

    private func acceptRequest(password: String) async throws -> Data {
        let greeting = try await client.read(2)
        guard greeting.first == 5, greeting[1] > 0,
              try await client.read(Int(greeting[1])).contains(2) else { throw URLError(.badServerResponse) }
        try await client.write(Data([5, 2]))
        let user = Data(Self.username.utf8)
        let pass = Data(password.utf8)
        let expected = Data([1, UInt8(user.count)]) + user + Data([UInt8(pass.count)]) + pass
        guard try await client.read(expected.count) == expected else { throw URLError(.userAuthenticationRequired) }
        try await client.write(Data([1, 0]))
        guard try await client.read(3) == Data([5, 1, 0]) else { throw URLError(.badServerResponse) }
        let address = try await client.readAddress()
        guard try await client.read(2) == Self.httpsPort else { throw URLError(.unsupportedURL) }
        // The app sends ClientHello only after ProxyBridge opens the flow.
        try await client.write(Data([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]))
        return address
    }

    private func readHello() async throws -> (Data?, Data) {
        var records = Data()
        var message = Data()
        while records.count < 65_536 {
            let type = try await client.read(1)
            records.append(type)
            guard type.first == 22 else { break }
            let header = try await client.read(4)
            records.append(header)
            let size = Int(header[2]) * 256 + Int(header[3])
            guard header.first == 3, (1...16_384).contains(size) else { break }
            let fragment = try await client.read(size)
            records.append(fragment)
            message.append(fragment)
            guard message.first == 1 else { break }
            if message.count < 4 { continue }
            let length = message[1...3].reduce(0) { $0 * 256 + Int($1) }
            if message.count < 4 + length { continue }
            if message.count == 4 + length, let name = ClientHello.serverName(in: message) {
                return (Data([3, UInt8(name.count)]) + name, records)
            }
            break
        }
        return (nil, records)
    }

    // Retry only the initial handshake. No application data has been read, and
    // once the first server byte arrives, both directions are forwarded once.
    private func startTLS(_ first: NWConnection, host: Data, hello: Data) async throws -> (NWConnection, Data) {
        func exchange(_ connection: NWConnection) async throws -> (NWConnection, Data) {
            try await connect(connection, to: host)
            try await connection.write(hello)
            return (connection, try await connection.read(1, maximum: 16_384))
        }
        do {
            return try await exchange(first)
        } catch {
            first.cancel()
            try await Task.sleep(for: .milliseconds(250))
            let retry = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
            try current.withLock {
                guard $0 != nil else { throw CancellationError() }
                $0 = retry
            }
            return try await exchange(retry)
        }
    }

    private func connect(_ upstream: NWConnection, to destination: Data) async throws {
        upstream.start(queue: Self.queue)
        try await upstream.write(Data([5, 1, 0]))
        guard try await upstream.read(2) == Data([5, 0]) else { throw URLError(.badServerResponse) }
        try await upstream.write(Data([5, 1, 0]) + destination + Self.httpsPort)
        guard try await upstream.read(3) == Data([5, 0, 0]) else { throw URLError(.cannotConnectToHost) }
        _ = try await upstream.readAddress()
        _ = try await upstream.read(2)
    }
}

private extension NWConnection {
    func readAddress() async throws -> Data {
        var address = try await read(1)
        let length: Int
        switch address.first {
        case 1: length = 4
        case 4: length = 16
        case 3:
            let count = try await read(1)
            address.append(count)
            length = Int(count[0])
        default: throw URLError(.badServerResponse)
        }
        guard length > 0 else { throw URLError(.badServerResponse) }
        address.append(try await read(length))
        return address
    }

    func read(_ minimum: Int, maximum: Int? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: minimum, maximumLength: maximum ?? minimum) { data, _, _, error in
                if let data, data.count >= minimum { continuation.resume(returning: data) }
                else if let error { continuation.resume(throwing: error) }
                else { continuation.resume(throwing: URLError(.networkConnectionLost)) }
            }
        }
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func forward(to other: NWConnection) async throws {
        while !Task.isCancelled {
            let bytes = try await read(1, maximum: 65_536)
            try await other.write(bytes)
        }
    }
}
