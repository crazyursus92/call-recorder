import AVFoundation
import Darwin
import Foundation

public enum PermissionState: String, Sendable {
    case granted, denied, notDetermined, unknown
}

public enum AudioPermissions {
    public static func microphone() -> PermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    public static func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    public static func state(_ p: CapturePermission) -> PermissionState {
        p == .microphone ? microphone() : systemAudio()
    }

    /// Системный запрос (окно macOS) — только пока решения ещё не было.
    public static func request(_ p: CapturePermission) async -> Bool {
        p == .microphone ? await requestMicrophone() : await requestSystemAudio()
    }

    public static func systemAudio() -> PermissionState {
        guard let preflight = TCC.preflight else { return .unknown }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        case 2: return .notDetermined
        default: return .unknown
        }
    }

    public static func requestSystemAudio() async -> Bool {
        guard let request = TCC.request else { return false }
        return await withCheckedContinuation { continuation in
            request("kTCCServiceAudioCapture" as CFString, nil) { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}

private enum TCC {
    typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    typealias Reply = @convention(block) (Bool) -> Void
    typealias Request = @convention(c) (CFString, CFDictionary?, Reply) -> Void
    // SPI может исчезнуть; handle живёт до конца процесса, указатели не инвалидируются.
    static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY)
    static let preflight: Preflight? = symbol("TCCAccessPreflight", as: Preflight.self)
    static let request: Request? = symbol("TCCAccessRequest", as: Request.self)

    static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}
