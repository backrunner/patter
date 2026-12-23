import Darwin
import Foundation

/// Chrome native messaging and local MLX IPC use bounded, length-prefixed JSON.
enum LengthPrefixedJSON {
    static func read(from fd: Int32, limit: Int = 262_144) throws -> Data? {
        func take(_ count: Int) throws -> Data? {
            var data = Data(count: count)
            return try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
                var offset = 0
                while offset < count {
                    let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                    if n < 0 && errno == EINTR { continue }
                    if n == 0 && offset == 0 { return false }
                    guard n > 0 else { throw PatterError("Incomplete native message") }
                    offset += n
                }
                return true
            } ? data : nil
        }
        guard let header = try take(4) else { return nil }
        let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard (1...limit).contains(size), let body = try take(size) else { throw PatterError("Invalid native message length") }
        return body
    }

    static func write(_ object: [String: Any], to fd: Int32) throws {
        let body = try JSONSerialization.data(withJSONObject: object)
        try write(body, to: fd, limit: 1_048_575)
    }

    static func write(_ body: Data, to fd: Int32, limit: Int) throws {
        guard (1...limit).contains(body.count) else { throw PatterError("Native reply exceeds limit") }
        var size = UInt32(body.count).littleEndian
        try withUnsafeMutableBytes(of: &size) { headerBytes in
            try body.withUnsafeBytes { bodyBytes in
                let total = 4 + bodyBytes.count
                var sent = 0
                while sent < total {
                    let n: Int
                    if sent < 4 {
                        var vecs = [
                            iovec(iov_base: headerBytes.baseAddress!.advanced(by: sent), iov_len: 4 - sent),
                            iovec(iov_base: UnsafeMutableRawPointer(mutating: bodyBytes.baseAddress!), iov_len: bodyBytes.count)
                        ]
                        n = Darwin.writev(fd, &vecs, 2)
                    } else {
                        let bodyOffset = sent - 4
                        n = Darwin.write(fd, bodyBytes.baseAddress!.advanced(by: bodyOffset), bodyBytes.count - bodyOffset)
                    }
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw PatterError("Native connection closed") }
                    sent += n
                }
            }
        }
    }
}
