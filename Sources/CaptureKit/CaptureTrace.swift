import CoreAudio
import Foundation
import os

func fourCC(_ value: UInt32) -> String {
    String((0..<4).reversed().map { shift in
        let byte = UInt8(truncatingIfNeeded: value >> (shift * 8))
        return Character(UnicodeScalar((32...126).contains(byte) ? byte : 46))
    })
}

func audioStatus(_ status: OSStatus) -> String {
    status == noErr ? "0 (noErr)" : "\(status) ('\(fourCC(UInt32(bitPattern: status)))')"
}

func audioFormatDescription(_ format: AudioStreamBasicDescription) -> String {
    "\(format.mSampleRate) Hz, \(format.mChannelsPerFrame) ch, '\(fourCC(format.mFormatID))', " +
    "flags=0x\(String(format.mFormatFlags, radix: 16)), bits=\(format.mBitsPerChannel), " +
    "bytes/frame=\(format.mBytesPerFrame), frames/packet=\(format.mFramesPerPacket), bytes/packet=\(format.mBytesPerPacket)"
}

// Только control queue. В памяти — ограниченный хвост; из IOProc этот объект не вызывается.
final class CaptureTrace {
    private let logger = Logger(subsystem: "org.aozhiganov.callrecorder", category: "capture")
    private let started = ProcessInfo.processInfo.systemUptime
    private(set) var messages: [String] = []
    private(set) var lastError: String?

    func record(_ message: String, error: Bool = false) {
        let message = String(message.prefix(2048))
        let entry = String(format: "+%.3f ", ProcessInfo.processInfo.systemUptime - started) + message
        if messages.count >= 512 { messages.removeFirst(128) }
        messages.append(entry)
        if error {
            lastError = message
            logger.error("\(message, privacy: .public)")
        } else { logger.info("\(message, privacy: .public)") }
    }

    @discardableResult
    func status(_ status: OSStatus, _ operation: String) -> OSStatus {
        record("\(operation): OSStatus=\(audioStatus(status))", error: status != noErr)
        return status
    }

    func check(_ status: OSStatus, _ operation: String) throws {
        try checkAudio(self.status(status, operation), operation)
    }
}

struct AudioListenerAPI {
    var hasProperty: (AudioObjectID, AudioObjectPropertyAddress) -> Bool
    var add: (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, @escaping AudioObjectPropertyListenerBlock) -> OSStatus
    var remove: (AudioObjectID, AudioObjectPropertyAddress, DispatchQueue, @escaping AudioObjectPropertyListenerBlock) -> OSStatus

    static var live: Self {
        Self(hasProperty: { object, address in
            var address = address
            return AudioObjectHasProperty(object, &address)
        }, add: { object, address, queue, block in
            var address = address
            return AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
        }, remove: { object, address, queue, block in
            var address = address
            return AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
        })
    }
}

struct AudioPropertyChangeGate {
    private var value: String?
    init(_ value: String?) { self.value = value }
    mutating func changed(to current: String?) -> Bool {
        guard current != value else { return false }
        value = current
        return true
    }
}

// Подписка улучшает реакцию на смену устройства, но не является условием работоспособности IOProc.
final class AudioPropertyListeners {
    private struct Entry {
        let object: AudioObjectID
        let address: AudioObjectPropertyAddress
        let label: String
        let block: AudioObjectPropertyListenerBlock
    }
    private let api: AudioListenerAPI
    private let trace: CaptureTrace
    private let queue: DispatchQueue
    private var entries: [Entry] = []
    private var active = true

    init(queue: DispatchQueue, trace: CaptureTrace, api: AudioListenerAPI = .live) {
        self.queue = queue; self.trace = trace; self.api = api
    }

    @discardableResult
    func add(object: AudioObjectID, address: AudioObjectPropertyAddress, label: String,
             value: @escaping () -> String?, changed: @escaping () -> Void) -> Bool {
        let detail = "\(label) object=\(object) selector='\(fourCC(address.mSelector))' scope='\(fourCC(address.mScope))'"
        guard api.hasProperty(object, address) else {
            trace.record("AudioObjectHasProperty=false; listener пропущен: \(detail)", error: true)
            return false
        }
        var gate = AudioPropertyChangeGate(value())
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.active else { return }
            let current = value()
            guard gate.changed(to: current) else {
                self.trace.record("Уведомление без изменения, пересборка не нужна: \(detail)")
                return
            }
            self.trace.record("Свойство изменилось: \(detail), value=\(current ?? "недоступно")")
            changed()
        }
        let status = api.add(object, address, queue, block)
        trace.status(status, "AudioObjectAddPropertyListenerBlock \(detail)")
        guard status == noErr else { return false }
        entries.append(Entry(object: object, address: address, label: detail, block: block))
        return true
    }

    func stop() {
        active = false // Уже поставленные в очередь уведомления старого графа игнорируются.
        for entry in entries {
            trace.status(api.remove(entry.object, entry.address, queue, entry.block),
                "AudioObjectRemovePropertyListenerBlock \(entry.label)")
        }
        entries.removeAll()
    }
}
