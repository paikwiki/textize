import Foundation

/// 기본 출력 장치가 바뀔 때 캡처를 새 장치로 옮기는 조율기. Core Audio를 직접 부르지 않아 단위 테스트할 수 있다.
///
/// 열기·닫기·장치 변경 처리를 모두 직렬 큐 하나에서 하므로 재시작이 겹치지 않는다.
/// 이 큐는 오디오 IO 콜백의 큐와 반드시 달라야 한다. IO 스레드는 콜백 큐가 비기를 기다리고 AudioDeviceStop은
/// IO 스레드가 쥔 잠금을 기다리므로, 콜백 큐에서 캡처를 닫으면 서로 기다리며 영원히 멈춘다.
final class CaptureSupervisor<Device: Equatable>: @unchecked Sendable {
    /// 현재 기본 출력 장치. 없으면 nil.
    var currentDevice: () -> Device? = { nil }
    /// 장치에 묶인 캡처를 연다. 실패하면 만들던 것을 스스로 정리하고 던진다.
    var open: (Device?) throws -> Void = { _ in }
    var close: () -> Void = {}
    /// 실행 중 전환에 실패하면 오류를, 이후 복구되면 nil을 알린다 (queue에서 호출).
    var onInterruption: ((Error?) -> Void)?

    let queue: DispatchQueue
    private let settleDelay: TimeInterval
    private let retryDelay: TimeInterval
    private let maxRetryDelay: TimeInterval

    // 아래 상태는 queue에서만 만진다.
    private var isRunning = false
    private var isOpen = false
    private var bound: Device?
    private var pending: DispatchWorkItem?
    private var failures = 0

    init(queue: DispatchQueue, settleDelay: TimeInterval = 0.4, retryDelay: TimeInterval = 1, maxRetryDelay: TimeInterval = 10) {
        self.queue = queue
        self.settleDelay = settleDelay
        self.retryDelay = retryDelay
        self.maxRetryDelay = maxRetryDelay
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard !isRunning else { return done.resume() }
                do {
                    try openCurrentDevice()
                    isRunning = true
                    recheckAfterOpening()
                    done.resume()
                } catch {
                    done.resume(throwing: error)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                isRunning = false
                pending?.cancel()
                pending = nil
                failures = 0
                closeIfOpen()
                done.resume()
            }
        }
    }

    /// 기본 출력 장치가 바뀌었을 때 부른다. 블루투스 전환은 알림이 연달아 오므로 잠잠해진 뒤 한 번만 처리한다.
    func deviceChanged() {
        queue.async { [self] in
            guard isRunning else { return }
            schedule(after: settleDelay)
        }
    }

    private func schedule(after delay: TimeInterval) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconcile() }
        pending = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func reconcile() {
        pending = nil
        guard isRunning, !isOpen || currentDevice() != bound else { return }
        closeIfOpen()
        do {
            try openCurrentDevice()
            if failures > 0 { onInterruption?(nil) }
            failures = 0
            recheckAfterOpening()
        } catch {
            failures += 1
            onInterruption?(error)
            schedule(after: min(retryDelay * pow(2, Double(failures - 1)), maxRetryDelay))
        }
    }

    private func openCurrentDevice() throws {
        let device = currentDevice()
        try open(device)
        bound = device
        isOpen = true
    }

    /// 블루투스 장치는 여는 데 몇 초가 걸리기도 한다. 그 사이에 기본 장치가 또 바뀌었으면 다시 맞춘다.
    private func recheckAfterOpening() {
        if currentDevice() != bound { schedule(after: settleDelay) }
    }

    private func closeIfOpen() {
        guard isOpen else { return }
        close()
        isOpen = false
        bound = nil
    }
}
