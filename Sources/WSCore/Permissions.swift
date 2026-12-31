import AppKit
import ApplicationServices
import AVFoundation
import EventKit
import UserNotifications

public enum PermissionKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case accessibility, screenRecording, microphone, camera, calendar, reminders, notifications, inputMonitoring, location
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .accessibility: "Accessibility"; case .screenRecording: "Screen & System Audio Recording"; case .microphone: "Microphone"
        case .camera: "Camera"; case .calendar: "Calendar"; case .reminders: "Reminders"; case .notifications: "Notifications"
        case .inputMonitoring: "Input Monitoring"; case .location: "Location"
        }
    }
    public var purpose: String {
        switch self {
        case .accessibility: "Move and resize windows of other apps, and expand snippets."
        case .screenRecording: "Capture the screen, window thumbnails and system audio."
        case .microphone: "Record or meter the selected input."
        case .camera: "Show the camera in recordings."
        case .calendar: "Show your agenda."
        case .reminders: "Show and complete reminders."
        case .notifications: "Tell you when a timer, alert or long task finishes."
        case .inputMonitoring: "Count keystrokes and show shortcuts. Text is never stored."
        case .location: "macOS requires this before it reveals the Wi-Fi network name."
        }
    }
    public var howToGrant: String { "Allow it in System Settings, Privacy & Security, \(title)." }
    public var settingsURL: URL {
        let pane = switch self {
        case .accessibility: "Privacy_Accessibility"; case .screenRecording: "Privacy_ScreenCapture"; case .microphone: "Privacy_Microphone"
        case .camera: "Privacy_Camera"; case .calendar: "Privacy_Calendars"; case .reminders: "Privacy_Reminders"
        case .notifications: "Privacy"; case .inputMonitoring: "Privacy_ListenEvent"; case .location: "Privacy_LocationServices"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

public protocol PermissionBackend: Sendable {
    func isGranted(_ kind: PermissionKind) -> Bool
    func request(_ kind: PermissionKind) async -> Bool
}

/// Checking never prompts. Prompts only follow a user action.
@MainActor @Observable
public final class Permissions {
    @ObservationIgnored private let backend: PermissionBackend
    private var revision = 0
    public init(backend: PermissionBackend) { self.backend = backend }
    public func isGranted(_ kind: PermissionKind) -> Bool { _ = revision; return backend.isGranted(kind) }
    public func request(_ kind: PermissionKind) async -> Bool { let ok = await backend.request(kind); revision += 1; return ok }
    public func refresh() { revision += 1 }
}

public final class FixedPermissions: PermissionBackend, @unchecked Sendable {
    public var granted: Set<PermissionKind>; public private(set) var requests: [PermissionKind] = []
    public init(_ granted: Set<PermissionKind> = []) { self.granted = granted }
    public func isGranted(_ kind: PermissionKind) -> Bool { granted.contains(kind) }
    public func request(_ kind: PermissionKind) async -> Bool { requests.append(kind); return granted.contains(kind) }
}

public struct SystemPermissions: PermissionBackend {
    public init() {}
    public func isGranted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .accessibility: AXIsProcessTrusted()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .calendar: EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .reminders: EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        case .notifications: UserDefaults.standard.bool(forKey: "notificationsGranted")
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .location: UserDefaults.standard.bool(forKey: "locationGranted")
        }
    }
    public func request(_ kind: PermissionKind) async -> Bool {
        switch kind {
        case .accessibility: return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording: return CGRequestScreenCaptureAccess()
        case .microphone: return await AVCaptureDevice.requestAccess(for: .audio)
        case .camera: return await AVCaptureDevice.requestAccess(for: .video)
        case .calendar: return (try? await EKEventStore().requestFullAccessToEvents()) ?? false
        case .reminders: return (try? await EKEventStore().requestFullAccessToReminders()) ?? false
        case .notifications:
            guard Bundle.main.bundleIdentifier != nil else { return false }
            let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            UserDefaults.standard.set(ok, forKey: "notificationsGranted"); return ok
        case .inputMonitoring: return CGRequestListenEventAccess()
        case .location: return false
        }
    }
}
