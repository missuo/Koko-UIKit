import Testing
@testable import FujiBLE

@Suite struct BroadcasterTests {
    @Test func deliversToEverySubscriberAndFinishes() async {
        let broadcaster = Broadcaster<Int>()
        let a = broadcaster.subscribe()
        let b = broadcaster.subscribe()
        for value in 1...3 { broadcaster.yield(value) }
        broadcaster.finish()

        var gotA: [Int] = []
        for await value in a { gotA.append(value) }
        var gotB: [Int] = []
        for await value in b { gotB.append(value) }
        #expect(gotA == [1, 2, 3])
        #expect(gotB == [1, 2, 3])

        // Subscribing after finish yields an already-finished stream.
        var late = 0
        for await _ in broadcaster.subscribe() { late += 1 }
        #expect(late == 0)
    }
}
