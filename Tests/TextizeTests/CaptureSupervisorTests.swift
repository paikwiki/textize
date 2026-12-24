import Foundation
import Testing
@testable import Textize

struct CaptureSupervisorTests {
    private struct Failure: Error {}

    /// 가짜 오디오 장치. 상태는 모두 supervisor의 큐에서만 만진다.
    private final class Fake {
        let queue = DispatchQueue(label: "test.capture")
        let supervisor: CaptureSupervisor<Int>
        var device: Int? = 1
        var openDevice: Int?
        var opened: [Int] = []
        var overlapped = false
        var failuresLeft = 0
        var interruptions: [Bool] = []
        var duringOpen: (() -> Void)?

        init() {
            supervisor = CaptureSupervisor(queue: queue, settleDelay: 0.05, retryDelay: 0.02, maxRetryDelay: 0.04)
            supervisor.currentDevice = { [unowned self] in device }
            supervisor.open = { [unowned self] target in
                if openDevice != nil { overlapped = true }
                guard failuresLeft == 0, let target else { failuresLeft = max(0, failuresLeft - 1); throw Failure() }
                duringOpen?()
                duringOpen = nil
                openDevice = target
                opened.append(target)
            }
            supervisor.close = { [unowned self] in openDevice = nil }
            supervisor.onInterruption = { [unowned self] in interruptions.append($0 != nil) }
        }

        func change(to new: Int?) {
            queue.sync { device = new }
            supervisor.deviceChanged()
        }
        func read<T>(_ body: () -> T) -> T { queue.sync(execute: body) }
        func settle() async throws { try await Task.sleep(for: .milliseconds(400)) }
    }

    @Test func movesToNewDevice() async throws {
        let f = Fake()
        try await f.supervisor.start()
        f.change(to: 2)
        try await f.settle()
        #expect(f.read { f.opened } == [1, 2])
        #expect(f.read { f.openDevice } == 2)
        await f.supervisor.stop()
    }

    @Test func burstOfNotificationsReopensOnce() async throws {
        let f = Fake()
        try await f.supervisor.start()
        for d in [2, 1, 2, 2, 3] { f.change(to: d) }
        try await f.settle()
        #expect(f.read { f.opened } == [1, 3])
        #expect(!f.read { f.overlapped })
        await f.supervisor.stop()
    }

    @Test func unchangedDeviceIsLeftAlone() async throws {
        let f = Fake()
        try await f.supervisor.start()
        f.change(to: 1)
        try await f.settle()
        #expect(f.read { f.opened } == [1])
        await f.supervisor.stop()
    }

    @Test func changeWhileOpeningIsNotMissed() async throws {
        let f = Fake()
        f.duringOpen = { [unowned f] in f.device = 2 }  // 알림 없이 바뀐 경우
        try await f.supervisor.start()
        try await f.settle()
        #expect(f.read { f.openDevice } == 2)
        await f.supervisor.stop()
    }

    @Test func retriesUntilRecovered() async throws {
        let f = Fake()
        try await f.supervisor.start()
        f.read { f.failuresLeft = 2 }
        f.change(to: 2)
        try await f.settle()
        #expect(f.read { f.openDevice } == 2)
        #expect(f.read { f.interruptions } == [true, true, false])
        await f.supervisor.stop()
    }

    @Test func stopCancelsPendingMove() async throws {
        let f = Fake()
        try await f.supervisor.start()
        f.change(to: 2)
        await f.supervisor.stop()
        try await f.settle()
        #expect(f.read { f.opened } == [1])
        #expect(f.read { f.openDevice } == nil)
    }

    @Test func failedStartThrowsAndCanBeRetried() async throws {
        let f = Fake()
        f.failuresLeft = 1
        await #expect(throws: Failure.self) { try await f.supervisor.start() }
        try await f.supervisor.start()
        #expect(f.read { f.openDevice } == 1)
        await f.supervisor.stop()
    }
}
