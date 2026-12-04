import Darwin
import Foundation
import Testing
@testable import WhatThePort

struct ProcessControlTests {
    /// Listens on one loopback address with an OS-chosen port, the way a dev
    /// server bound to "localhost" can end up on ::1 alone.
    private final class Listener {
        let socket: Int32
        let port: Int

        init?(ipv6: Bool) {
            let family = ipv6 ? AF_INET6 : AF_INET
            let socket = Darwin.socket(family, SOCK_STREAM, 0)
            guard socket >= 0 else { return nil }
            var bound: Int32
            if ipv6 {
                var only: Int32 = 1
                setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
                var address = sockaddr_in6()
                address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                address.sin6_family = sa_family_t(AF_INET6)
                address.sin6_addr = in6addr_loopback
                bound = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
            } else {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                bound = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard bound == 0, listen(socket, 1) == 0 else { Darwin.close(socket); return nil }
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            _ = withUnsafeMutablePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
            }
            let rawPort = withUnsafePointer(to: &storage) {
                ipv6
                    ? $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_port }
                    : $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port }
            }
            self.socket = socket
            self.port = Int(UInt16(bigEndian: rawPort))
        }

        func close() { Darwin.close(socket) }
    }

    @Test func portHeldOnlyOnIPv6LoopbackIsNotFree() throws {
        let listener = try #require(Listener(ipv6: true))
        #expect(!ProcessControl.isPortFree(listener.port))
        listener.close()
        #expect(ProcessControl.isPortFree(listener.port))
    }

    @Test func portHeldOnlyOnIPv4LoopbackIsNotFree() throws {
        let listener = try #require(Listener(ipv6: false))
        #expect(!ProcessControl.isPortFree(listener.port))
        listener.close()
        #expect(ProcessControl.isPortFree(listener.port))
    }
}
