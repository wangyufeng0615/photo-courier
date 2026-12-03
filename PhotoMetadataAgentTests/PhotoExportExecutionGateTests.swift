import Foundation
import XCTest
#if canImport(PhotoMetadataAgent)
@testable import PhotoMetadataAgent
#else
@testable import PhotoMetadataCore
#endif

final class PhotoExportExecutionGateTests: XCTestCase {
    func testGateSerializesAllExportEntrypoints() async throws {
        let gate = PhotoExportExecutionGate()
        let probe = ExportConcurrencyProbe()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await gate.withExclusiveAccess {
                        await probe.enter()
                        try await Task.sleep(for: .milliseconds(2))
                        await probe.leave()
                    }
                }
            }
            try await group.waitForAll()
        }

        let result = await probe.result
        XCTAssertEqual(result.maximumConcurrentCount, 1)
        XCTAssertEqual(result.completedCount, 12)
    }

    func testCancelledWaiterLeavesQueueWithoutEnteringOperation() async throws {
        let gate = PhotoExportExecutionGate()
        let latch = ExportTestLatch()
        let firstEntered = expectation(description: "first operation entered")

        let first = Task {
            try await gate.withExclusiveAccess {
                firstEntered.fulfill()
                await latch.wait()
            }
        }
        await fulfillment(of: [firstEntered], timeout: 1)

        let cancelledOperationEntered = ExportConcurrencyProbe()
        let cancelled = Task {
            try await gate.withExclusiveAccess {
                await cancelledOperationEntered.enter()
                await cancelledOperationEntered.leave()
            }
        }
        await Task.yield()
        cancelled.cancel()

        do {
            try await cancelled.value
            XCTFail("A cancelled waiter must not enter the operation")
        } catch is CancellationError {
            // Expected.
        }

        await latch.release()
        try await first.value
        let laterValue = try await gate.withExclusiveAccess { 42 }
        XCTAssertEqual(laterValue, 42)
        let cancelledResult = await cancelledOperationEntered.result
        XCTAssertEqual(cancelledResult.completedCount, 0)
    }
}

private actor ExportConcurrencyProbe {
    private var currentCount = 0
    private var maximumConcurrentCount = 0
    private var completedCount = 0

    var result: (maximumConcurrentCount: Int, completedCount: Int) {
        (maximumConcurrentCount, completedCount)
    }

    func enter() {
        currentCount += 1
        maximumConcurrentCount = max(maximumConcurrentCount, currentCount)
    }

    func leave() {
        currentCount -= 1
        completedCount += 1
    }
}

private actor ExportTestLatch {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}
