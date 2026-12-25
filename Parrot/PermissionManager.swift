//
//  PermissionManager.swift
//  Parrot
//
//  Manages microphone and accessibility permission checks
//

import AVFoundation
import AppKit
import Combine

class PermissionManager: ObservableObject {
    static var controlPermissionTitle: String {
        if #available(macOS 27, *) { return "Device Control and Data Access" }
        return "Accessibility"
    }

    @Published private(set) var isRequestingMicrophone = false
    @Published var microphoneStatus: PermissionStatus = .notDetermined
    @Published var accessibilityStatus: PermissionStatus = .notDetermined

    private let microphoneAuthorization: () -> AVAuthorizationStatus
    private let requestMicrophoneAccess: (@escaping (Bool) -> Void) -> Void

    init(microphoneAuthorization: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) },
         requestMicrophoneAccess: @escaping (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) }) {
        self.microphoneAuthorization = microphoneAuthorization
        self.requestMicrophoneAccess = requestMicrophoneAccess
    }

    enum PermissionStatus {
        case notDetermined
        case granted
        case denied

        var displayText: String {
            switch self {
            case .notDetermined: return "Not Requested"
            case .granted: return "Granted"
            case .denied: return "Denied"
            }
        }

        var color: NSColor {
            switch self {
            case .notDetermined: return .systemOrange
            case .granted: return .systemGreen
            case .denied: return .systemRed
            }
        }
    }

    func checkMicrophonePermission() {
        switch microphoneAuthorization() {
        case .authorized:
            microphoneStatus = .granted
        case .denied, .restricted:
            microphoneStatus = .denied
        case .notDetermined:
            microphoneStatus = .notDetermined
        @unknown default:
            microphoneStatus = .notDetermined
        }
    }

    func requestMicrophonePermission(completion: @escaping (Bool) -> Void) {
        checkMicrophonePermission()
        switch microphoneStatus {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        case .notDetermined:
            guard !isRequestingMicrophone else { return }
            isRequestingMicrophone = true
            requestMicrophoneAccess { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isRequestingMicrophone = false
                    self.checkMicrophonePermission()
                    completion(granted)
                }
            }
        }
    }

    func checkAccessibilityPermission() {
        let options: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false]
        let accessEnabled = AXIsProcessTrustedWithOptions(options)
        accessibilityStatus = accessEnabled ? .granted : .denied
    }

    func openSystemPreferences(for permission: String) {
        if permission == "microphone" {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
        } else if permission == "accessibility" {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func refreshPermissions() {
        checkMicrophonePermission()
        checkAccessibilityPermission()
    }
}
