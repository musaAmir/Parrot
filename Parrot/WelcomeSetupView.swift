import SwiftUI

struct WelcomeSetupView: View {
    @ObservedObject var audio: AudioManager
    @ObservedObject var permissions: PermissionManager
    let record: (@escaping (URL) -> Void) -> Void
    let close: () -> Void

    @State private var testTake: URL?
    @State private var attemptedRecording = false

    private var recordingTest: Bool {
        audio.isRecording && testTake != nil && audio.currentRecordingURL == testTake
    }

    private var canReplay: Bool {
        guard let testTake else { return false }
        return !audio.isRecording && audio.playbackURL == testTake
    }

    private var recordingHint: String {
        if recordingTest { return "Say a few words, then choose Stop & Listen." }
        if canReplay { return "Your test take is ready. Choose Replay to hear it again." }
        if permissions.microphoneStatus == .denied {
            return "Allow Parrot in the Microphone section of System Settings to record."
        }
        return "Parrot uses the microphone to record your voice. Your takes stay on this Mac."
    }

    private var shortcutHint: String {
        if audio.holdModeEnabled {
            let shortcut = KeyCodeFormatter.shortcutString(keyCode: audio.shortcutKeyCode,
                                                           modifierFlags: audio.shortcutModifierFlags)
            return "Hold \(shortcut) to record. Release to hear your take."
        }
        if audio.toggleModeEnabled {
            let shortcut = KeyCodeFormatter.shortcutString(keyCode: audio.toggleShortcutKeyCode,
                                                           modifierFlags: audio.toggleShortcutModifierFlags)
            return "Tap \(shortcut) to start or stop recording."
        }
        return "Choose a shortcut in Settings → Shortcuts."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Parrot")
                        .font(.system(size: 25, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Record a short take and hear it back.")
                        .foregroundStyle(.secondary)
                }
            }

            section("Try a recording", symbol: "waveform", tint: .orange) {
                Text(recordingHint)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if attemptedRecording, let error = audio.lastError {
                    Text(error)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button(recordButtonTitle, action: performRecordAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(permissions.isRequestingMicrophone || (audio.isRecording && !recordingTest))
                    if canReplay {
                        Button(AudioPanelAction.replay.title) { audio.replayRecording() }
                    }
                    if permissions.isRequestingMicrophone {
                        ProgressView().controlSize(.small).accessibilityLabel("Waiting for microphone access")
                    }
                }
            }

            section("Use a global shortcut", symbol: "command", tint: .blue) {
                Text(shortcutHint)
                    .fixedSize(horizontal: false, vertical: true)
                if permissions.accessibilityStatus == .granted {
                    Label("Access granted", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout)
                } else {
                    Text("Allow Parrot in \(PermissionManager.controlPermissionTitle) to use shortcuts from other apps. You can record from Settings without this permission.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open System Settings") {
                        permissions.openSystemPreferences(for: "accessibility")
                    }
                }
            }

            HStack {
                Text("Reopen this from Settings → Permissions.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(permissions.microphoneStatus == .granted ? "Done" : "Set Up Later", action: close)
                    .disabled(recordingTest)
            }
        }
        .padding(22)
        .frame(width: 510)
    }

    private var recordButtonTitle: String {
        if recordingTest { return AudioPanelAction.stopAndListen.title }
        if permissions.microphoneStatus == .denied { return "Open Microphone Settings" }
        return testTake == nil ? "Try Recording" : "Record Again"
    }

    private func performRecordAction() {
        if recordingTest {
            audio.stopRecordingAndPlayback()
        } else {
            attemptedRecording = true
            record { testTake = $0 }
        }
    }

    private func section<Content: View>(_ title: String, symbol: String, tint: Color,
                                        @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}
