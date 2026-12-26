import Foundation
import XCTest

@testable import LogDuck

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// The default transport against a real socket: following a redirect would hand
/// `X-API-Key` to wherever it points.
final class RedirectTests: XCTestCase {
    func testTheDefaultTransportReportsARedirectInsteadOfFollowingIt() async throws {
        let server = try RedirectingServer()
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/v1/events")!)
        request.httpMethod = "POST"
        request.setValue("ld_test", forHTTPHeaderField: "X-API-Key")
        request.httpBody = Data("{}".utf8)

        let (_, response) = try await URLSessionTransport(timeout: 5).perform(request)

        XCTAssertEqual(response.statusCode, 307)
        XCTAssertEqual(server.requestCount, 1)
    }
}

/// Answers every connection with a 307 to itself.
private final class RedirectingServer: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let lock = NSLock()
    private var count = 0

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    init() throws {
        #if canImport(Glibc)
            let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 8) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard ready else { throw POSIXError(.EADDRNOTAVAIL) }
        self.descriptor = descriptor
        self.port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    func stop() {
        shutdown(descriptor, 2)
        close(descriptor)
    }

    private func serve() {
        let answer = Array(
            ("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:\(port)/elsewhere\r\n"
                + "Content-Length: 0\r\nConnection: close\r\n\r\n").utf8)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let connection = accept(descriptor, nil, nil)
            if connection < 0 { return }
            _ = recv(connection, &buffer, buffer.count, 0)
            lock.lock()
            count += 1
            lock.unlock()
            _ = send(connection, answer, answer.count, 0)
            close(connection)
        }
    }
}
