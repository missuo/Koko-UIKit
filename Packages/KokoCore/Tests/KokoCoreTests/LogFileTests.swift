import Foundation
import Testing
@testable import KokoCore

@Suite struct LogFileTests {
    @Test func appendsAndRotates() throws {
        let dir = URL.temporaryDirectory.appending(path: "koko-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = LogFile(directory: dir, maxBytes: 200)
        for i in 0..<10 {
            file.append(level: .info, category: "test", message: "line \(i) with some padding text")
        }

        #expect(file.urls == [file.previous, file.current])
        let current = try String(contentsOf: file.current, encoding: .utf8)
        #expect(current.contains("line 9"))
        #expect(current.contains("[test] INFO"))
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.current.path(percentEncoded: false))[.size] as? Int)
        #expect(size <= 200)
    }
}
