import Testing
@testable import FujiBLE

@Suite struct FirstSignalTests {
    /// The bug that left "Asking the camera to start Wi-Fi" up forever: a
    /// listener that never returns must not outlive the timeout.
    @Test func timesOutWhenAWatcherNeverReturns() async {
        let clock = ContinuousClock()
        let start = clock.now
        let ready = await firstSignal(within: .milliseconds(200), [
            { await AsyncStream<Int> { _ in }.first { _ in true } != nil },   // waits forever
            { false },
        ])
        #expect(ready == false)
        #expect(clock.now - start < .seconds(2))
    }

    @Test func returnsAsSoonAsOneSignals() async {
        let clock = ContinuousClock()
        let start = clock.now
        let ready = await firstSignal(within: .seconds(10), [
            { await AsyncStream<Int> { _ in }.first { _ in true } != nil },
            { try? await Task.sleep(for: .milliseconds(50)); return true },
        ])
        #expect(ready)
        #expect(clock.now - start < .seconds(2))
    }

    @Test func givesUpWhenEveryWatcherGivesUp() async {
        let clock = ContinuousClock()
        let start = clock.now
        let ready = await firstSignal(within: .seconds(10), [{ false }, { false }])
        #expect(ready == false)
        #expect(clock.now - start < .seconds(2))
    }
}
