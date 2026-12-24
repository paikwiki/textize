import AVFoundation
import CoreAudio
import os

/// Core Audio 프로세스 탭으로 시스템 오디오(맥에서 나는 소리)를 받아 PCM 버퍼로 넘긴다.
/// 화면 녹화 권한 없이 "시스템 오디오 녹음" 권한만 쓴다.
///
/// 구성: 전역 탭(모든 프로세스의 출력을 모노로 믹스다운, 이 앱 자신은 제외) → 탭을 담은 비공개 집계 장치
/// → 집계 장치의 IO 콜백에서 입력 버퍼를 복사해 넘긴다.
///
/// 큐: ioQueue는 IO 콜백 전용이다. 생성·정리와 장치 변경 알림은 controlQueue에서만 한다 (이유는 CaptureSupervisor 참고).
final class SystemAudioCapture {
    enum CaptureError: LocalizedError {
        case coreAudio(String, OSStatus)
        case noOutputDevice
        var errorDescription: String? {
            switch self {
            case .coreAudio(let what, let status): return "\(what) failed (\(status))"
            case .noOutputDevice: return L("No default output device found.")
            }
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var format: AVAudioFormat?
    private let ioQueue = DispatchQueue(label: "wiki.paik.textize.audio")
    private var bufferCount = 0
    private let controlQueue: DispatchQueue
    private let supervisor: CaptureSupervisor<AudioObjectID>
    private var outputDeviceListener: AudioObjectPropertyListenerBlock?

    // 로그의 #번호가 캡처 인스턴스를 구분한다.
    private static let instanceCounter = OSAllocatedUnfairLock(initialState: 0)
    private let instance = SystemAudioCapture.instanceCounter.withLock { $0 += 1; return $0 }

    /// 오디오 버퍼가 도착할 때마다 호출된다 (ioQueue에서). 버퍼는 복사본이라 보관해도 된다.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// 출력 장치 전환 중 캡처를 다시 열지 못하면 오류를, 복구되면 nil을 알린다. 재시도는 알아서 한다.
    var onInterruption: ((Error?) -> Void)? {
        get { supervisor.onInterruption }
        set { supervisor.onInterruption = newValue }
    }

    init() {
        controlQueue = DispatchQueue(label: "wiki.paik.textize.capture-control")
        supervisor = CaptureSupervisor(queue: controlQueue)
        supervisor.currentDevice = { Self.defaultOutputDevice() }
        supervisor.open = { [weak self] device in try self?.open(device) }
        supervisor.close = { [weak self] in self?.cleanup() }
    }

    func start() async throws {
        // 여는 동안의 변경도 놓치지 않도록 감시를 먼저 건다.
        controlQueue.sync { watchDefaultOutputDevice() }
        try await supervisor.start()
    }

    func stop() async {
        await supervisor.stop()
        controlQueue.sync { unwatchDefaultOutputDevice() }
    }

    private func open(_ outputDevice: AudioObjectID?) throws {
        // 1. 탭: 모든 프로세스의 출력을 모노로 섞되, 이 앱 자신은 뺀다.
        var excluded: [AudioObjectID] = []
        if let me = Self.processObject(for: getpid()) { excluded.append(me) }
        let desc = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        desc.name = "Textize"
        desc.isPrivate = true
        desc.muteBehavior = CATapMuteBehavior.unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        // 처음 한 번은 여기서 "시스템 오디오 녹음" 권한 대화상자가 뜬다. 거부하면 실패한다.
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else { throw CaptureError.coreAudio("Creating audio tap", err) }
        tapID = tap

        // 2. 기본 출력 장치를 클록으로 삼는 비공개 집계 장치에 탭을 넣는다.
        Log.info("capture #\(instance) starting output=\(Self.describe(outputDevice))")
        guard let outputDevice, let outputUID = Self.deviceUID(outputDevice) else {
            cleanup()
            throw CaptureError.noOutputDevice
        }
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Textize Capture",
            kAudioAggregateDeviceUIDKey: "wiki.paik.textize.aggregate.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggregate)
        guard err == noErr else {
            cleanup()
            throw CaptureError.coreAudio("Creating aggregate device", err)
        }
        aggregateID = aggregate

        // 3. 탭의 스트림 포맷. 인식기 쪽에서 필요한 포맷으로 변환하므로 그대로 쓴다.
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        err = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard err == noErr, let format = AVAudioFormat(streamDescription: &asbd) else {
            cleanup()
            throw CaptureError.coreAudio("Reading tap format", err)
        }
        self.format = format
        Log.info("capture #\(instance) tap format=\(format)")

        // 4. IO 콜백. 입력 버퍼는 콜백이 끝나면 무효가 되므로 복사해서 넘긴다.
        var procID: AudioDeviceIOProcID?
        let startedAt = ContinuousClock.now
        ioQueue.sync { bufferCount = 0 }
        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { [weak self] _, inputData, _, _, _ in
            guard let self, let pcm = Self.copy(inputData, format: format) else { return }
            self.bufferCount += 1
            if self.bufferCount == 1 {
                Log.info("capture #\(self.instance) first buffer after \(ContinuousClock.now - startedAt) format=\(pcm.format) frames=\(pcm.frameLength)")
            }
            self.onBuffer?(pcm)
        }
        guard err == noErr, let procID else {
            cleanup()
            throw CaptureError.coreAudio("Creating IO proc", err)
        }
        ioProcID = procID
        err = AudioDeviceStart(aggregateID, procID)
        guard err == noErr else {
            cleanup()
            throw CaptureError.coreAudio("Starting device", err)
        }
    }

    private func cleanup() {
        Log.info("capture #\(instance) cleanup")
        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        format = nil
    }

    // MARK: 기본 출력 장치 변경 감시 — 집계 장치의 클록이 사라지면 캡처가 멈추므로 다시 만든다.

    private func watchDefaultOutputDevice() {
        guard outputDeviceListener == nil else { return }
        var address = Self.defaultOutputAddress
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Log.info("capture #\(self.instance) default output device changed to \(Self.describe(Self.defaultOutputDevice()))")
            self.supervisor.deviceChanged()
        }
        outputDeviceListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, block)
    }

    private func unwatchDefaultOutputDevice() {
        guard let block = outputDeviceListener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, controlQueue, block)
        outputDeviceListener = nil
    }

    private static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    // MARK: 로그

    /// 장치 이름과 UID는 개인 정보(사용자 이름, MAC 주소)를 담을 수 있어 로그에 넣지 않는다.
    private static func describe(_ device: AudioObjectID?) -> String {
        guard let device else { return "none" }
        func read<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var value = initial
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
        }
        let transport: String
        switch read(kAudioDevicePropertyTransportType, UInt32(0)) {
        case kAudioDeviceTransportTypeBuiltIn?: transport = "builtin"
        case kAudioDeviceTransportTypeBluetooth?, kAudioDeviceTransportTypeBluetoothLE?: transport = "bluetooth"
        case let other?: transport = "other(\(other))"
        case nil: transport = "gone"
        }
        let rate = read(kAudioDevicePropertyNominalSampleRate, Float64(0)) ?? 0
        let alive = read(kAudioDevicePropertyDeviceIsAlive, UInt32(0)) ?? 0
        return "[\(device) \(transport) \(Int(rate))Hz alive=\(alive)]"
    }

    // MARK: Core Audio 조회

    private static func defaultOutputDevice() -> AudioObjectID? {
        var address = defaultOutputAddress
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    private static func deviceUID(_ device: AudioObjectID) -> String? {
        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        // 반환된 CFString은 호출자가 해제해야 하므로 Unmanaged로 받는다.
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &uidAddress, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }

    private static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let err = withUnsafePointer(to: &pid) { pidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), pidPtr, &size, &object)
        }
        return err == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func copy(_ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, first.mDataByteSize > 0 else { return nil }
        let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return nil }
        let frames = AVAudioFrameCount(Int(first.mDataByteSize) / bytesPerFrame)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames
        let dst = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for (i, src) in buffers.enumerated() where i < dst.count {
            guard let s = src.mData, let d = dst[i].mData else { continue }
            let bytes = min(Int(src.mDataByteSize), Int(dst[i].mDataByteSize))
            memcpy(d, s, bytes)
        }
        return pcm
    }
}
