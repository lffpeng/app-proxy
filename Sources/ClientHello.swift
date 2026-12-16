import Foundation

// Read only the server name from a TLS ClientHello. The original records are
// forwarded byte for byte, including extensions this parser doesn't understand.
enum ClientHello {
    private struct Reader {
        var bytes: Data

        mutating func take(_ count: Int) -> Data? {
            guard count <= bytes.count else { return nil }
            let part = bytes.prefix(count)
            bytes.removeFirst(count)
            return part
        }

        mutating func vector(_ lengthBytes: Int) -> Reader? {
            guard let length = take(lengthBytes) else { return nil }
            let count = length.reduce(0) { $0 * 256 + Int($1) }
            guard let value = take(count) else { return nil }
            return Reader(bytes: value)
        }
    }

    static func serverName(in message: Data) -> Data? {
        var handshake = Reader(bytes: message)
        guard handshake.take(1) == Data([1]), var hello = handshake.vector(3),
              hello.take(34) != nil, hello.vector(1) != nil, hello.vector(2) != nil,
              hello.vector(1) != nil, var extensions = hello.vector(2) else { return nil }
        while let type = extensions.take(2), var body = extensions.vector(2) {
            guard type == Data([0, 0]), var names = body.vector(2) else { continue }
            while let kind = names.take(1), let name = names.vector(2)?.bytes {
                guard kind.first == 0, (1...253).contains(name.count), name.contains(46),
                      name.allSatisfy({ byte in
                          (65...90).contains(byte) || (97...122).contains(byte) ||
                          (48...57).contains(byte) || byte == 45 || byte == 46
                      }) else { continue }
                return name
            }
        }
        return nil
    }
}
