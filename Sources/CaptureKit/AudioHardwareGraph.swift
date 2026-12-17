import CoreAudio
import Foundation

func propertyAddress(_ selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                             initial: T, trace: CaptureTrace? = nil) throws -> T {
    var address = propertyAddress(selector, scope: scope)
    var result = initial
    var size = UInt32(MemoryLayout<T>.size)
    try withUnsafeMutableBytes(of: &result) { bytes in
        let operation = "AudioObjectGetPropertyData object=\(object) selector='\(fourCC(selector))' scope='\(fourCC(scope))'"
        let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        trace?.status(status, operation)
        try checkAudio(status, operation)
    }
    return result
}

func audioChannels(_ device: AudioDeviceID, scope: AudioObjectPropertyScope, trace: CaptureTrace? = nil) throws -> Int {
    var address = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
    var size: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size)
    trace?.status(sizeStatus, "Размер конфигурации object=\(device) scope='\(fourCC(scope))'")
    try checkAudio(sizeStatus, "Размер конфигурации входа")
    guard size >= MemoryLayout<AudioBufferList>.size else { throw CaptureError.invalid("Устройство не имеет входных каналов") }
    let memory = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { memory.deallocate() }
    let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, memory)
    trace?.status(status, "Конфигурация object=\(device) scope='\(fourCC(scope))'")
    try checkAudio(status, "Конфигурация входа")
    return UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self))
        .reduce(0) { $0 + Int($1.mNumberChannels) }
}

func audioObjectLabel(_ object: AudioObjectID, trace: CaptureTrace) -> String {
    let name: CFString? = try? readProperty(object, kAudioObjectPropertyName, initial: Optional<CFString>.none, trace: trace)
    let type = (try? readProperty(object, kAudioObjectPropertyClass, initial: UInt32(0), trace: trace)) ?? 0
    return "object=\(object) name=\(name as String? ?? "неизвестно") class='\(fourCC(type))'"
}

func describeAudioDevice(_ object: AudioDeviceID, scope: AudioObjectPropertyScope, trace: CaptureTrace) {
    trace.record(audioObjectLabel(object, trace: trace))
    let uid: CFString? = try? readProperty(object, kAudioDevicePropertyDeviceUID, initial: Optional<CFString>.none, trace: trace)
    let rate = try? readProperty(object, kAudioDevicePropertyNominalSampleRate, initial: Double(0), trace: trace)
    let channels = try? audioChannels(object, scope: scope, trace: trace)
    trace.record("Устройство object=\(object) UID=\(uid as String? ?? "неизвестно") rate=\(rate ?? 0) channels=\(channels ?? 0)")
    if let format = try? readProperty(object, kAudioDevicePropertyStreamFormat, scope: scope,
                                     initial: AudioStreamBasicDescription(), trace: trace) {
        trace.record("Формат устройства object=\(object): \(audioFormatDescription(format))")
    }
}

@available(macOS 14.2, *)
final class AudioHardwareGraph {
    private struct CallbackContext {
        let ring: AudioRing
        let micChannels: Int
        let tapChannels: Int
        let rate: Double
        let generation: UInt64
        let ticksPerSecond: Double
        var acceptingFrames: Int64 = 0
        var measuredRate: Int64 = 0
        var clock = AudioFrameClock()
    }
    private(set) var device: AudioDeviceID = kAudioObjectUnknown
    private var tap: AudioObjectID = kAudioObjectUnknown
    private var inputDevice: AudioDeviceID = kAudioObjectUnknown
    private var outputDevice: AudioDeviceID = kAudioObjectUnknown
    private var ioProc: AudioDeviceIOProcID?
    private var callbackContext: UnsafeMutablePointer<CallbackContext>?
    private var started = false
    private let ring: AudioRing
    private let generation: UInt64
    private var micChannels: Int = 0
    private var rate: Double = 48_000
    private let listeners: AudioPropertyListeners
    private let trace: CaptureTrace
    private let queue: DispatchQueue
    private var formatMonitor: AudioFormatMonitor?
    private var streams: [AudioStreamID] = []
    private(set) var hardwareFormat: HardwareAudioFormat?

    init(ring: AudioRing, generation: UInt64, queue: DispatchQueue, trace: CaptureTrace) {
        self.ring = ring
        self.generation = generation
        self.trace = trace
        self.queue = queue
        listeners = AudioPropertyListeners(queue: queue, trace: trace)
    }

    deinit { stop() }

    static func aggregateSpecification(inputUID: CFString, tapUID: String) -> [String: Any] {
        [
            kAudioAggregateDeviceNameKey: "CallRecorder Capture",
            kAudioAggregateDeviceUIDKey: "CallRecorder.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: inputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: inputUID,
                kAudioSubDeviceDriftCompensationKey: NSNumber(value: 1)]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true]],
            // Ненулевое значение задерживает весь IO до звука в tap, включая микрофон.
            // Явный CFNumber(0): AudioDeviceStart должен запускать запись и в тишине.
            kAudioAggregateDeviceTapAutoStartKey: NSNumber(value: 0)
        ]
    }

    func start(onDeviceChange: @escaping () -> Void) throws {
        do {
            trace.record("Построение графа generation=\(generation)")
            let system = AudioObjectID(kAudioObjectSystemObject)
            inputDevice = try readProperty(system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0), trace: trace)
            outputDevice = try readProperty(system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0), trace: trace)
            guard inputDevice != kAudioObjectUnknown else {
                throw CaptureError.invalid("Нет устройства ввода по умолчанию")
            }
            trace.record("Default input=\(inputDevice), output=\(outputDevice)")
            describeAudioDevice(inputDevice, scope: kAudioObjectPropertyScopeInput, trace: trace)
            if outputDevice != kAudioObjectUnknown { describeAudioDevice(outputDevice, scope: kAudioObjectPropertyScopeOutput, trace: trace) }
            micChannels = try audioChannels(inputDevice, scope: kAudioObjectPropertyScopeInput, trace: trace)
            guard micChannels > 0 else { throw CaptureError.invalid("Нет микрофонных каналов") }
            rate = try readProperty(inputDevice, kAudioDevicePropertyNominalSampleRate, initial: Double(0), trace: trace)
            guard rate >= 8_000, rate <= 192_000 else { throw CaptureError.invalid("Неподдерживаемая частота микрофона") }
            let uid: CFString? = try readProperty(inputDevice, kAudioDevicePropertyDeviceUID, initial: Optional<CFString>.none, trace: trace)
            guard let uid else { throw CaptureError.invalid("Нет UID микрофона") }

            var pid = getpid()
            var ownProcess: AudioObjectID = kAudioObjectUnknown
            var size = UInt32(MemoryLayout.size(ofValue: ownProcess))
            var processAddress = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
            try trace.check(AudioObjectGetPropertyData(system, &processAddress,
                UInt32(MemoryLayout.size(ofValue: pid)), &pid, &size, &ownProcess), "Process object приложения")
            guard ownProcess != kAudioObjectUnknown else { throw CaptureError.invalid("Не удалось исключить собственный процесс из tap") }
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [ownProcess])
            description.name = "CallRecorder — системный звук"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            trace.record("Исключаем собственный process object=\(ownProcess), pid=\(pid)")
            try trace.check(AudioHardwareCreateProcessTap(description, &tap), "AudioHardwareCreateProcessTap")
            trace.record("Tap \(audioObjectLabel(tap, trace: trace)), UID=\(description.uuid.uuidString)")
            let tapFormat = try readProperty(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription(), trace: trace)
            trace.record("Формат tap: \(audioFormatDescription(tapFormat))")
            let specification = Self.aggregateSpecification(inputUID: uid, tapUID: description.uuid.uuidString)
            trace.record("Aggregate tapautostart=0: явный AudioDeviceStart, без ожидания звука в tap")
            try trace.check(AudioHardwareCreateAggregateDevice(specification as CFDictionary, &device), "AudioHardwareCreateAggregateDevice")
            trace.record("Aggregate \(audioObjectLabel(device, trace: trace)), UID=\(specification[kAudioAggregateDeviceUIDKey] ?? "")")
            rate = try AggregateSampleRate.configure(fallback: rate, api: AggregateRateAPI(
                supported: { try availableSampleRates(self.device) },
                set: { requested in
                    var value = requested
                    var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)
                    try self.trace.check(AudioObjectSetPropertyData(self.device, &address, 0, nil,
                        UInt32(MemoryLayout<Double>.size), &value), "Установка частоты aggregate=\(requested)")
                }, read: { try readProperty(self.device, kAudioDevicePropertyNominalSampleRate, initial: Double(0), trace: self.trace) }), trace: trace)
            // Создание aggregate уже могло открыть BT-микрофон и сменить его профиль.
            let baseline = try readHardwareFormat()
            guard AggregateSampleRate.valid(baseline.aggregateRate), baseline.micChannels > 0 else {
                throw CaptureError.invalid("Некорректный фактический формат aggregate")
            }
            rate = baseline.aggregateRate
            micChannels = baseline.micChannels
            let aggregateChannels = try audioChannels(device, scope: kAudioObjectPropertyScopeInput, trace: trace)
            trace.record("Aggregate object=\(device), rate=\(rate), channels=\(aggregateChannels), micChannels=\(micChannels)")
            let tapChannels = aggregateChannels - micChannels
            guard (1...2).contains(tapChannels) else { throw CaptureError.invalid("Неверное число каналов tap в aggregate: \(tapChannels)") }
            // Смена nominal rate может применяться асинхронно; строгое сравнение — после start, до PCM.
            try validateStreams(requireRate: false)
            trace.record("Проверенные частоты: mic=\(baseline.micRate), tap=\(baseline.tapRate), aggregate=\(baseline.aggregateRate); SRC файлов=48000")
            hardwareFormat = baseline
            formatMonitor = AudioFormatMonitor(baseline: baseline, read: { [unowned self] in try self.readHardwareFormat() })
            let context = UnsafeMutablePointer<CallbackContext>.allocate(capacity: 1)
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            context.initialize(to: CallbackContext(ring: ring, micChannels: micChannels, tapChannels: tapChannels,
                rate: rate, generation: generation, ticksPerSecond: 1e9 * Double(timebase.denom) / Double(timebase.numer)))
            callbackContext = context
            try trace.check(AudioDeviceCreateIOProcID(device, { _, _, input, time, _, _, context in
                guard let context else { return noErr }
                let state = context.assumingMemoryBound(to: CallbackContext.self)
                guard OSAtomicAdd64Barrier(0, &state.pointee.acceptingFrames) != 0 else { return noErr }
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                var frameCount = 0
                for buffer in buffers where buffer.mNumberChannels > 0 {
                    frameCount = max(frameCount, Int(buffer.mDataByteSize) / (Int(buffer.mNumberChannels) * 4))
                }
                let hostTime = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : 0
                if let measured = state.pointee.clock.observe(frames: frameCount, hostTime: hostTime,
                                                             ticksPerSecond: state.pointee.ticksPerSecond) {
                    let old = OSAtomicAdd64Barrier(0, &state.pointee.measuredRate)
                    _ = OSAtomicCompareAndSwap64Barrier(old, Int64(measured.rounded()), &state.pointee.measuredRate)
                    if abs(measured / state.pointee.rate - 1) > 0.05 {
                        _ = OSAtomicCompareAndSwap64Barrier(1, 0, &state.pointee.acceptingFrames)
                        return noErr
                    }
                }
                state.pointee.ring.push(input, micChannels: state.pointee.micChannels, rate: state.pointee.rate,
                    generation: state.pointee.generation, hostTime: hostTime, systemChannels: state.pointee.tapChannels)
                return noErr
            }, context, &ioProc), "AudioDeviceCreateIOProcID object=\(device)")
            try trace.check(AudioDeviceStart(device, ioProc), "AudioDeviceStart object=\(device)")
            started = true
            for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
                listen(system, selector, callback: onDeviceChange)
            }
            for object in Set([inputDevice, outputDevice, device]) where object != kAudioObjectUnknown {
                listen(object, kAudioDevicePropertyNominalSampleRate, callback: onDeviceChange)
                listen(object, kAudioDevicePropertyDeviceIsAlive, callback: onDeviceChange)
            }
            listen(tap, kAudioTapPropertyFormat, callback: onDeviceChange)
            for stream in streams { listen(stream, kAudioStreamPropertyVirtualFormat, callback: onDeviceChange) }
            // Открытие BT-микрофона может поменять профиль прямо внутри AudioDeviceStart.
            // До повторной проверки callback не публикует PCM со старой частотой.
            if baseline.inputDevice != inputDevice || formatMonitor?.changed() == true || (try? validateStreams()) == nil {
                trace.record("Формат изменился при AudioDeviceStart; пересборка до приёма PCM")
                queue.async(execute: onDeviceChange)
            } else {
                _ = OSAtomicCompareAndSwap64Barrier(0, 1, &context.pointee.acceptingFrames)
            }
            trace.record("Граф запущен generation=\(generation)")
        } catch {
            trace.record("Граф generation=\(generation) не запущен: \(error.localizedDescription)", error: true)
            stop()
            throw error
        }
    }

    func formatChanged() -> Bool {
        if let callbackContext {
            let measured = OSAtomicAdd64Barrier(0, &callbackContext.pointee.measuredRate)
            if measured > 0, abs(Double(measured) / rate - 1) > 0.05 {
                trace.record("Частота IO по mHostTime=\(measured), заявлена=\(rate); PCM остановлен до пересборки", error: true)
                return true
            }
        }
        return formatMonitor?.changed() ?? false
    }

    var measuredSampleRate: Double? {
        guard let callbackContext else { return nil }
        let value = OSAtomicAdd64Barrier(0, &callbackContext.pointee.measuredRate)
        return value > 0 ? Double(value) : nil
    }

    var clockRateMismatch: Bool { measuredSampleRate.map { abs($0 / rate - 1) > 0.05 } ?? false }

    private func readHardwareFormat() throws -> HardwareAudioFormat {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let currentInput = try readProperty(system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioDeviceID(0))
        let currentOutput = try readProperty(system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(0))
        let tapFormat = try readProperty(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard AggregateSampleRate.valid(tapFormat.mSampleRate), tapFormat.mFormatID == kAudioFormatLinearPCM,
              tapFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0, tapFormat.mBitsPerChannel == 32 else {
            throw CaptureError.invalid("Неподдерживаемый формат tap: \(audioFormatDescription(tapFormat))")
        }
        return HardwareAudioFormat(inputDevice: currentInput, outputDevice: currentOutput,
            micRate: try readProperty(inputDevice, kAudioDevicePropertyNominalSampleRate, initial: Double(0)),
            tapRate: tapFormat.mSampleRate,
            aggregateRate: try readProperty(device, kAudioDevicePropertyNominalSampleRate, initial: Double(0)),
            micChannels: try audioChannels(inputDevice, scope: kAudioObjectPropertyScopeInput),
            tapChannels: Int(tapFormat.mChannelsPerFrame))
    }

    func stop() {
        listeners.stop()
        if started { trace.status(AudioDeviceStop(device, ioProc), "AudioDeviceStop object=\(device)"); started = false }
        if let ioProc { trace.status(AudioDeviceDestroyIOProcID(device, ioProc), "AudioDeviceDestroyIOProcID object=\(device)"); self.ioProc = nil }
        if let callbackContext {
            callbackContext.deinitialize(count: 1)
            callbackContext.deallocate()
            self.callbackContext = nil
            ring.flushProducer()
        }
        if device != kAudioObjectUnknown { trace.status(AudioHardwareDestroyAggregateDevice(device), "AudioHardwareDestroyAggregateDevice object=\(device)"); device = kAudioObjectUnknown }
        if tap != kAudioObjectUnknown { trace.status(AudioHardwareDestroyProcessTap(tap), "AudioHardwareDestroyProcessTap object=\(tap)"); tap = kAudioObjectUnknown }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        callback: @escaping () -> Void) {
        let trace = self.trace
        listeners.add(object: object, address: propertyAddress(selector), label: audioObjectLabel(object, trace: trace), value: {
            if selector == kAudioDevicePropertyNominalSampleRate {
                return (try? readProperty(object, selector, initial: Double(0), trace: trace)).map(String.init(describing:))
            }
            if selector == kAudioTapPropertyFormat || selector == kAudioStreamPropertyVirtualFormat {
                return (try? readProperty(object, selector, initial: AudioStreamBasicDescription(), trace: trace)).map(audioFormatDescription)
            }
            return (try? readProperty(object, selector, initial: UInt32(0), trace: trace)).map(String.init(describing:))
        }, changed: callback)
    }

    private func validateStreams(requireRate: Bool = true) throws {
        var address = propertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        try trace.check(AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size), "Размер списка потоков object=\(device)")
        streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        try trace.check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams), "Список потоков object=\(device)")
        guard !streams.isEmpty else { throw CaptureError.invalid("Нет входных потоков") }
        for stream in streams {
            let format = try readProperty(stream, kAudioStreamPropertyVirtualFormat, initial: AudioStreamBasicDescription(), trace: trace)
            trace.record("Поток object=\(stream): \(audioFormatDescription(format))")
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  format.mBitsPerChannel == 32, (!requireRate || abs(format.mSampleRate - rate) < 1) else {
                throw CaptureError.invalid("Ожидается Float32 PCM с общей частотой aggregate device")
            }
        }
    }
}
