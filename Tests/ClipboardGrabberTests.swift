import Foundation
import Testing
@testable import MoePeek

@MainActor
@Suite struct ClipboardGrabberTests {
    @Test func cancelledWaiterDoesNotReleaseActiveCapture() async {
        let gate = ClipboardAccessGate()
        #expect(await gate.acquire())
        let cancelled = Task { await gate.acquire() }
        cancelled.cancel()
        #expect(await cancelled.value == false)
        var acquired = false
        let next = Task {
            guard await gate.acquire() else { return }
            acquired = true
            gate.release()
        }
        await Task.yield()
        #expect(!acquired)
        gate.release()
        await next.value
        #expect(acquired)
    }

    @Test func clipboardWriterReportsFailedSetAndOnlySucceedsAfterSet() {
        var calls: [String] = []
        let failed = ClipboardWriter.write(clear: { calls.append("clear") }, set: {
            calls.append("set")
            return false
        })
        #expect(!failed)
        #expect(calls == ["clear", "set"])

        calls.removeAll()
        let succeeded = ClipboardWriter.write(clear: { calls.append("clear") }, set: {
            calls.append("set")
            return true
        })
        #expect(succeeded)
        #expect(calls == ["clear", "set"])
    }

    @Test func cancelledWaitStillObservesDelayedPasteboardChange() async {
        var changeCount = 0
        var waitCount = 0
        var observedCancellation = false

        let task = Task { @MainActor in
            await ClipboardGrabber.waitForPasteboardChange(
                previousCount: 0,
                deadline: Date().addingTimeInterval(1),
                changeCount: { changeCount },
                wait: {
                    observedCancellation = Task.isCancelled
                    waitCount += 1
                    if waitCount == 2 {
                        changeCount = 1
                    }
                }
            )
        }
        task.cancel()

        #expect(await task.value)
        #expect(observedCancellation)
        #expect(waitCount == 2)
    }
}
