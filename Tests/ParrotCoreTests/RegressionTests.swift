import XCTest
import CoreGraphics
import AVFoundation
import AppKit
@testable import ParrotCore

@MainActor final class RegressionTests: XCTestCase {
    func testStartCuePlaysAfterCaptureBeginsWithoutWaitingForSoundCompletion() throws {
        let (manager, recorder, feedback) = try cueFixture()
        defer { manager.cancelRecording() }
        var wasRecordingDuringCue = false
        feedback.onPlay = { wasRecordingDuringCue = recorder.isRecording }
        manager.startRecording()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(manager.isPreparingToRecord)
        XCTAssertTrue(wasRecordingDuringCue)
        XCTAssertEqual(feedback.cues, [.start])
        XCTAssertNotNil(feedback.completion, "Capture must start even while the sound is unfinished")
    }

    func testZeroPlaybackDelayStartsCaptureImmediatelyWithFeedbackEnabled() throws {
        for delay in [0.0, 5.0] {
            let (manager, recorder, feedback) = try cueFixture(startSound: false)
            defer { manager.cancelRecording() }
            manager.playbackDelay = delay
            manager.startRecording()
            XCTAssertTrue(recorder.isRecording, "Speech from the shortcut press must be captured without waiting for a cue")
            XCTAssertFalse(manager.isPreparingToRecord)
            XCTAssertTrue(feedback.cues.isEmpty, "An immediate start must not play a cue into the microphone")
            var soundWasCaptured = false
            feedback.onPlay = { soundWasCaptured = recorder.isRecording }
            manager.stopRecordingAndPlayback()
            XCTAssertEqual(feedback.cues, [.stop], "Upgrades retain the stop cue without delaying capture")
            XCTAssertFalse(soundWasCaptured)
        }
    }

    func testDisablingFeedbackRemovesStartWait() throws {
        let (manager, recorder, feedback) = try cueFixture(startSound: false)
        defer { manager.cancelRecording() }
        manager.playFeedbackSounds = false
        manager.startRecording()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(manager.isPreparingToRecord)
        XCTAssertTrue(feedback.cues.isEmpty)
    }

    func testStartSoundIsExplicitOptInAndPersistsIndependentlyOfStopSound() {
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "playFeedbackSounds") // Existing installation.
        let manager = AudioManager(defaults: defaults)
        XCTAssertFalse(manager.playStartSound)
        XCTAssertTrue(manager.playFeedbackSounds)
        manager.playStartSound = true
        manager.playFeedbackSounds = false
        manager.saveSettings()
        let reloaded = AudioManager(defaults: defaults)
        XCTAssertTrue(reloaded.playStartSound)
        XCTAssertFalse(reloaded.playFeedbackSounds)
        reloaded.playStartSound = false
        reloaded.saveSettings()
        XCTAssertFalse(AudioManager(defaults: defaults).playStartSound)
    }

    func testFailedCaptureDoesNotAnnounceRecordingStarted() throws {
        let (manager, recorder, feedback) = try cueFixture()
        recorder.succeeds = false
        manager.startRecording()
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(manager.isPreparingToRecord)
        XCTAssertTrue(feedback.cues.isEmpty)
        XCTAssertNotNil(manager.lastError)
    }

    func testFailedStartKeepsThePreviousTakeWhenRetentionIsOff() throws {
        enum StartFailure: CaseIterable { case refused, threw }
        for failure in StartFailure.allCases {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            let recorder = TestRecordingSession()
            var throwsOnCreate = false
            let manager = PlaybackObservationManager(defaults: defaults, recordingDirectory: folder, feedbackSounds: TestRecordingFeedback()) { url, _ in
                try Data("partial".utf8).write(to: url)
                if throwsOnCreate { throw CocoaError(.fileWriteOutOfSpace) }
                return recorder
            }
            defer { manager.cancelRecording() }
            manager.keepRecordings = false
            manager.startRecording()
            let finished = try XCTUnwrap(manager.currentRecordingURL)
            manager.stopRecordingAndPlayback()
            let audio = Data("finished take".utf8)
            try audio.write(to: finished)

            for _ in 0..<2 { // A repeated failure must not lose it either.
                if failure == .threw { throwsOnCreate = true } else { recorder.succeeds = false }
                manager.startRecording()
                XCTAssertFalse(manager.isRecording)
                XCTAssertNotNil(manager.lastError)
                XCTAssertEqual(try? Data(contentsOf: finished), audio, "A start that captured nothing must not delete the last take (\(failure))")
                XCTAssertEqual(manager.currentRecordingURL, finished)
                XCTAssertEqual(manager.latestFinishedRecordingURL, finished)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [finished.lastPathComponent])
            }

            throwsOnCreate = false
            recorder.succeeds = true
            manager.startRecording()
            let retry = try XCTUnwrap(manager.currentRecordingURL)
            XCTAssertNotEqual(retry, finished)
            XCTAssertFalse(FileManager.default.fileExists(atPath: finished.path), "Retention off still replaces the take once capture begins")
            manager.stopRecordingAndPlayback()
            XCTAssertEqual(manager.latestFinishedRecordingURL, retry)
        }
    }

    func testUnplayableTakeDoesNotReplaceTheLastTake() throws {
        // A menu opened earlier can still list a take that retention has since deleted.
        let (manager, recorder, _) = try playbackFixture()
        manager.keepRecordings = false
        manager.startRecording()
        let finished = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        manager.play(url: finished.deletingLastPathComponent().appendingPathComponent("recording_deleted.m4a"))
        XCTAssertNotNil(manager.lastError)
        XCTAssertEqual(manager.currentRecordingURL, finished)

        recorder.succeeds = false
        manager.startRecording()
        XCTAssertTrue(FileManager.default.fileExists(atPath: finished.path), "Neither failure may delete the last take")
    }

    func testFailedStartOrIdleCancelDeletesNothingWhileAnOlderTakeIsLoaded() throws {
        let (manager, recorder, _) = try playbackFixture()
        let takes = try storeTakes(2, for: manager)
        manager.keepRecordings = false // Turned off with takes already stored.
        manager.play(url: takes[1])
        XCTAssertTrue(manager.isPlaying)

        manager.stopRecordingWithoutPlayback(discardTake: false) // The Mac sleeps.
        recorder.succeeds = false
        manager.startRecording()
        XCTAssertFalse(manager.isPlaying)
        for take in takes {
            XCTAssertTrue(FileManager.default.fileExists(atPath: take.path), "Nothing was captured, so nothing may be replaced")
        }

        recorder.succeeds = true
        manager.startRecording()
        manager.stopRecordingAndPlayback()
        XCTAssertEqual(manager.recentRecordings().count, 1, "A finished take still applies retention")
    }

    func testPauseAfterTheRecorderStopsCannotRestartAndOverwriteTheTake() throws {
        let (manager, recorder, _) = try cueFixture()
        defer { manager.cancelRecording() }
        manager.startRecording()
        let take = try XCTUnwrap(manager.currentRecordingURL)
        recorder.isRecording = false // Limit reached; the finish callback is still queued.
        manager.toggleRecordingPause()
        manager.toggleRecordingPause()
        XCTAssertEqual(recorder.limits.count, 1, "Recording again on a stopped recorder overwrites its file")
        manager.recordingDidFinish(recorder, successfully: true)
        XCTAssertFalse(manager.isRecording)
        XCTAssertEqual(manager.currentRecordingURL, take)
    }

    func testDismissingTheOldPlayerDoesNotCancelTheNewTakesStartCue() throws {
        let (manager, _, feedback) = try cueFixture()
        defer { manager.cancelRecording() }
        manager.startRecording()
        manager.stopPlayback() // The old panel is still closing.
        XCTAssertTrue(manager.isRecording)
        XCTAssertNotNil(feedback.completion)
    }

    func testStaleFinishCallbackCannotStopReplayedOrNewerPlayback() async throws {
        let (manager, _, players) = try playbackFixture()
        defer { manager.stopPlayback() }
        let take = try storeTakes(1, for: manager)[0]
        manager.play(url: take)
        let first = try XCTUnwrap(players.all.last)
        first.soundIsOn = false
        manager.audioPlayerDidFinishPlaying(first, successfully: true)
        manager.replayRecording() // Clicked before the callback reaches the main queue.
        await drainMainQueue()
        XCTAssertTrue(first.isPlaying)
        XCTAssertTrue(manager.isPlaying, "Audio is playing again, so the controls must stay active")

        first.soundIsOn = false
        manager.audioPlayerDidFinishPlaying(first, successfully: false)
        manager.play(url: take)
        await drainMainQueue()
        XCTAssertTrue(manager.isPlaying)
        XCTAssertNil(manager.lastError)

        let second = try XCTUnwrap(players.all.last)
        second.soundIsOn = false
        manager.audioPlayerDidFinishPlaying(second, successfully: true)
        await drainMainQueue()
        XCTAssertFalse(manager.isPlaying, "A genuine finish still ends playback")
        XCTAssertEqual(manager.playbackProgress, 1)
    }

    func testStaleFinishCallbackCannotDisturbARecordingOrItsFailedStart() async throws {
        for starts in [true, false] {
            let (manager, recorder, players) = try playbackFixture()
            defer { manager.cancelRecording() }
            manager.play(url: try storeTakes(1, for: manager)[0])
            let player = try XCTUnwrap(players.all.last)
            manager.audioPlayerDidFinishPlaying(player, successfully: false)
            recorder.succeeds = starts
            manager.startRecording()
            let error = manager.lastError
            await drainMainQueue()
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(manager.isRecording, starts)
            XCTAssertEqual(manager.lastError, error)
            XCTAssertEqual(manager.playbackProgress, 0)
        }
    }

    func testDeniedMicrophoneNeverPromptsOrRecords() throws {
        for status in [AVAuthorizationStatus.denied, .restricted] {
            let (manager, recorder, _) = try cueFixture()
            let permissions = PermissionManager(microphoneAuthorization: { status },
                                                requestMicrophoneAccess: { _ in XCTFail("macOS will not prompt again") })
            var answers: [Bool] = []
            permissions.requestMicrophonePermission { granted in
                answers.append(granted)
                if granted { manager.startRecording() }
            }
            XCTAssertEqual(answers, [false])
            XCTAssertEqual(permissions.microphoneStatus, .denied)
            XCTAssertFalse(permissions.isRequestingMicrophone)
            XCTAssertTrue(recorder.limits.isEmpty)
        }
    }

    func testDenyingThePromptAnswersOnceOnMainAndLaterApprovalWorks() async {
        var status = AVAuthorizationStatus.notDetermined
        var prompts: [(Bool) -> Void] = []
        let permissions = PermissionManager(microphoneAuthorization: { status }, requestMicrophoneAccess: { prompts.append($0) })
        var answers: [Bool] = []
        let answered = expectation(description: "Denial reported")
        permissions.requestMicrophonePermission { granted in
            XCTAssertTrue(Thread.isMainThread)
            answers.append(granted)
            answered.fulfill()
        }
        permissions.requestMicrophonePermission { _ in XCTFail("A second click must not queue another take") }
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(permissions.isRequestingMicrophone)
        XCTAssertTrue(answers.isEmpty)

        status = .denied
        let reply = prompts[0]
        DispatchQueue.global().async { reply(false) } // AVFoundation replies on an arbitrary queue.
        await fulfillment(of: [answered], timeout: 1)
        XCTAssertEqual(answers, [false])
        XCTAssertEqual(permissions.microphoneStatus, .denied)
        XCTAssertFalse(permissions.isRequestingMicrophone)

        status = .authorized // Approved in System Settings.
        permissions.requestMicrophonePermission { answers.append($0) }
        XCTAssertEqual(answers, [false, true])
        XCTAssertEqual(prompts.count, 1)
    }

    func testInterruptionWhileRecordingOrPausedKeepsFinishedTakes() throws {
        for paused in [false, true] {
            let (manager, recorder, feedback) = try cueFixture()
            let takes = try storeTakes(2, for: manager)
            manager.startRecording()
            let partial = try XCTUnwrap(manager.currentRecordingURL)
            if paused { manager.toggleRecordingPause() }
            manager.recordingDidFinish(recorder, successfully: false)
            let error = try XCTUnwrap(manager.lastError)
            manager.recordingDidFinish(recorder, successfully: true) // Late duplicate.
            manager.toggleRecordingPause()
            manager.stopRecordingAndPlayback() // The held shortcut is released.

            XCTAssertFalse(manager.isRecording)
            XCTAssertFalse(manager.isRecordingPaused)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(manager.lastError, error, "Later events must not hide the interruption")
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            XCTAssertEqual(manager.recentRecordings().map(\.url.lastPathComponent), takes.map(\.lastPathComponent))
            XCTAssertEqual(manager.latestFinishedRecordingURL?.lastPathComponent, takes[0].lastPathComponent)
            XCTAssertFalse(feedback.cues.contains(.stop))
            XCTAssertTrue(manager.playedURLs.isEmpty)
        }
    }

    func testEncodingErrorEndsOnlyTheTakeItBelongsTo() throws {
        let (manager, recorder, feedback) = try cueFixture()
        let takes = try storeTakes(2, for: manager)
        manager.startRecording()
        let partial = try XCTUnwrap(manager.currentRecordingURL)
        manager.recordingDidFail(TestRecordingSession(), error: nil) // Late, from an older take.
        XCTAssertTrue(manager.isRecording)
        XCTAssertNil(manager.lastError)

        manager.recordingDidFail(recorder, error: CocoaError(.fileWriteOutOfSpace))
        let error = try XCTUnwrap(manager.lastError)
        manager.recordingDidFinish(recorder, successfully: false) // AVFoundation may report both.
        manager.stopRecordingAndPlayback() // The held shortcut is released.
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(manager.lastError, error, "The specific reason must stay visible")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(manager.recentRecordings().map(\.url.lastPathComponent), takes.map(\.lastPathComponent))
        XCTAssertFalse(feedback.cues.contains(.stop))

        manager.startRecording()
        XCTAssertTrue(manager.isRecording)
        XCTAssertNil(manager.lastError)
        manager.cancelRecording()
    }

    func testSaveCanBeRetriedAfterItFailsAndTheNextRecordingCannotStart() throws {
        let (manager, recorder, _) = try cueFixture()
        manager.keepRecordings = false
        manager.startRecording()
        let take = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        let audio = Data("finished take".utf8)
        try audio.write(to: take)
        let folder = take.deletingLastPathComponent()

        XCTAssertThrowsError(try RecordingStore.saveCopy(of: take) {
            recorder.succeeds = false
            manager.startRecording() // Pressed while the save panel is open.
            return folder.appendingPathComponent("ejected/saved.m4a")
        })
        let destination = folder.appendingPathComponent("saved.m4a")
        let retry = try XCTUnwrap(manager.latestFinishedRecordingURL)
        XCTAssertEqual(retry, take)
        XCTAssertTrue(try RecordingStore.saveCopy(of: retry) { destination })
        XCTAssertEqual(try Data(contentsOf: destination), audio)
        XCTAssertEqual(try Data(contentsOf: take), audio)
    }

    func testLateCallbacksFromAnOldRecorderCannotEndTheNextTake() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let feedback = TestRecordingFeedback()
        var recorders: [TestRecordingSession] = [] // AVFoundation gives each take its own recorder.
        let manager = PlaybackObservationManager(defaults: defaults, recordingDirectory: folder, feedbackSounds: feedback) { url, _ in
            try Data().write(to: url)
            recorders.append(TestRecordingSession())
            return recorders.last!
        }
        defer { manager.cancelRecording() }
        manager.playFeedbackSounds = true

        manager.startRecording()
        let first = try XCTUnwrap(manager.currentRecordingURL)
        recorders[0].isRecording = false // Time limit; its callback is still queued.
        manager.stopRecordingAndPlayback()
        manager.recordingDidFinish(recorders[0], successfully: true)
        XCTAssertEqual(feedback.cues, [.stop], "One take must finish once")

        manager.startRecording()
        let second = try XCTUnwrap(manager.currentRecordingURL)
        for flag in [true, false] { manager.recordingDidFinish(recorders[0], successfully: flag) }
        XCTAssertTrue(manager.isRecording)
        XCTAssertTrue(recorders[1].isRecording)
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(manager.currentRecordingURL, second)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        manager.recordingDidFinish(recorders[1], successfully: true)
        XCTAssertFalse(manager.isRecording)
        XCTAssertEqual(feedback.cues, [.stop, .stop])
        XCTAssertTrue(manager.playedURLs.isEmpty, "Playback still waits for the stop cue")
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    /// Runs the real playback path against players that never touch an audio device.
    private func playbackFixture() throws -> (AudioManager, TestRecordingSession, TestPlayers) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let recorder = TestRecordingSession(), players = TestPlayers()
        let manager = AudioManager(defaults: defaults, recordingDirectory: folder, feedbackSounds: TestRecordingFeedback(), makeRecorder: { url, _ in
            try Data().write(to: url)
            return recorder
        }, makePlayer: players.make)
        return (manager, recorder, players)
    }

    func testCancelledTakeIsNotOfferedForPlaybackOrSaving() throws {
        for keep in [true, false] {
            let (manager, recorder, feedback) = try cueFixture()
            manager.keepRecordings = keep
            manager.startRecording()
            let partial = try XCTUnwrap(manager.currentRecordingURL)
            recorder.currentTime = 1.5
            manager.toggleRecordingPause()
            manager.cancelRecording()

            XCTAssertFalse(manager.isRecording)
            XCTAssertFalse(manager.isRecordingPaused)
            XCTAssertEqual(manager.recordingDuration, 0)
            XCTAssertNil(recorder.delegate)
            XCTAssertNil(manager.currentRecordingURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            XCTAssertTrue(manager.recentRecordings().isEmpty)
            XCTAssertNil(feedback.completion)
            XCTAssertEqual(feedback.cues, [.start])
            XCTAssertTrue(manager.playedURLs.isEmpty)
        }
    }

    func testCancellingAnotherTakePreservesFinishedHistory() throws {
        let (manager, _, _) = try cueFixture()
        manager.startRecording()
        let finished = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        manager.cancelRecording() // A late cancellation must not discard the completed take.
        XCTAssertEqual(manager.currentRecordingURL, finished)

        manager.startRecording()
        manager.cancelRecording()
        let recent = manager.recentRecordings().map { $0.url.resolvingSymlinksInPath() }
        XCTAssertEqual(recent, [finished.resolvingSymlinksInPath()])
        XCTAssertNil(manager.currentRecordingURL)
    }

    func testSleepOrQuitFinishesPausedTakeWithoutPlayback() throws {
        let (manager, recorder, feedback) = try cueFixture()
        manager.startRecording()
        let take = try XCTUnwrap(manager.currentRecordingURL)
        manager.toggleRecordingPause()
        manager.stopRecordingWithoutPlayback(discardTake: false)
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(manager.isRecordingPaused)
        XCTAssertEqual(recorder.stops, 1)
        XCTAssertEqual(manager.currentRecordingURL, take)
        XCTAssertEqual(feedback.cues, [.start])
        XCTAssertNil(feedback.completion)
        XCTAssertTrue(manager.playedURLs.isEmpty)
    }

    func testInterruptedCaptureDiscardsPartialFileAndAllowsRetry() throws {
        let (manager, recorder, feedback) = try cueFixture()
        manager.startRecording()
        let partial = try XCTUnwrap(manager.currentRecordingURL)
        manager.recordingDidFinish(recorder, successfully: false)

        XCTAssertFalse(manager.isRecording)
        XCTAssertNotNil(manager.lastError)
        XCTAssertNil(manager.currentRecordingURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertTrue(manager.recentRecordings().isEmpty)
        XCTAssertEqual(feedback.cues, [.start])

        manager.startRecording()
        XCTAssertNil(manager.lastError)
        let retry = try XCTUnwrap(manager.currentRecordingURL)
        manager.recordingDidFinish(TestRecordingSession(), successfully: false)
        XCTAssertTrue(manager.isRecording, "An unrelated callback must not cancel the new take")
        manager.recordingDidFinish(recorder, successfully: true)
        manager.cancelRecording()
        XCTAssertEqual(manager.currentRecordingURL, retry)
        XCTAssertEqual(feedback.cues, [.start, .start, .stop])
    }

    func testLateStartSoundCallbackCannotRestartStoppedOrNewTake() throws {
        let (manager, recorder, feedback) = try cueFixture()
        defer { manager.cancelRecording() }
        manager.startRecording()
        let oldCompletion = feedback.completion
        manager.cancelRecording()
        oldCompletion?()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(recorder.limits.count, 1)
        manager.startRecording()
        oldCompletion?()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.limits.count, 2)
    }

    func testStartTickIsBriefQuietAndDecodable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("start.wav")
        try SystemRecordingFeedback.startCueData().write(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.processingFormat.sampleRate, 0.055, accuracy: 0.001)
        let samples = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: samples)
        let channel = try XCTUnwrap(samples.floatChannelData?[0])
        let values = UnsafeBufferPointer(start: channel, count: Int(samples.frameLength))
        let peak = values.map { abs($0) }.max()!
        XCTAssertGreaterThan(peak, 0.05)
        XCTAssertLessThanOrEqual(peak, 0.121)
        XCTAssertEqual(values.first!, 0, accuracy: 0.001)
        XCTAssertEqual(values.last!, 0, accuracy: 0.001)
        XCTAssertNotNil(NSSound(data: SystemRecordingFeedback.startCueData()))
    }

    func testStopCueWaitsForClosedMicrophoneAndDelaysPlayback() async throws {
        let (manager, recorder, feedback) = try cueFixture()
        defer { manager.cancelRecording() }
        manager.playbackDelay = 0
        manager.startRecording()
        XCTAssertTrue(recorder.isRecording)
        let url = manager.currentRecordingURL
        var cueCaptured = false
        feedback.onPlay = { cueCaptured = recorder.isRecording }
        let early = expectation(description: "Playback must wait for stop cue")
        early.isInverted = true
        manager.onPlayback = { early.fulfill() }
        manager.stopRecordingAndPlayback()
        XCTAssertFalse(cueCaptured)
        XCTAssertEqual(feedback.cues.last, .stop)
        await fulfillment(of: [early], timeout: 0.05)
        let played = expectation(description: "Playback after stop cue")
        manager.onPlayback = { played.fulfill() }
        feedback.finish()
        await fulfillment(of: [played], timeout: 1)
        XCTAssertEqual(manager.playedURLs, [url!])
    }

    private func cueFixture(startSound: Bool = true) throws -> (PlaybackObservationManager, TestRecordingSession, TestRecordingFeedback) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defaults.set(true, forKey: "playFeedbackSounds")
        if startSound { defaults.set(true, forKey: "playStartSound") }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let recorder = TestRecordingSession(), feedback = TestRecordingFeedback()
        let manager = PlaybackObservationManager(defaults: defaults, recordingDirectory: folder, feedbackSounds: feedback) { url, _ in
            try Data().write(to: url)
            return recorder
        }
        return (manager, recorder, feedback)
    }

    func testRecordingPauseResumesSameTakeWithRemainingLimitAndStops() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let recorder = TestRecordingSession()
        var creations = 0
        let manager = AudioManager(defaults: defaults, recordingDirectory: folder) { url, _ in
            creations += 1
            try Data().write(to: url)
            return recorder
        }
        manager.startRecording()
        let originalURL = manager.currentRecordingURL
        XCTAssertTrue(manager.isRecording)
        recorder.currentTime = 30
        manager.toggleRecordingPause()
        XCTAssertTrue(manager.isRecording)
        XCTAssertTrue(manager.isRecordingPaused)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(manager.recordingDuration, 30)
        manager.toggleRecordingPause()
        XCTAssertFalse(manager.isRecordingPaused)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(recorder.limits, [120, 90])
        XCTAssertEqual(creations, 1)
        XCTAssertEqual(manager.currentRecordingURL, originalURL)
        manager.toggleRecordingPause()
        manager.stopRecordingAndPlayback()
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(manager.isRecordingPaused)
        XCTAssertEqual(recorder.stops, 1)
        manager.stopPlayback() // Cancel scheduled playback of this disposable fake file.
    }

    func testFailedResumeStaysPausedAndCancelClearsPauseState() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let recorder = TestRecordingSession()
        let manager = AudioManager(defaults: defaults, recordingDirectory: folder) { _, _ in recorder }
        manager.startRecording(); manager.toggleRecordingPause()
        recorder.succeeds = false
        manager.toggleRecordingPause()
        XCTAssertTrue(manager.isRecordingPaused)
        XCTAssertTrue(manager.isRecording)
        XCTAssertNotNil(manager.lastError)
        manager.cancelRecording()
        XCTAssertFalse(manager.isRecordingPaused)
        XCTAssertFalse(manager.isRecording)
    }

    func testKeyReleaseAfterModifiersStillEndsRecording() {
        var tracker = ShortcutPressTracker()
        let hold = KeyBinding(keyCode: 6, flags: [.maskCommand, .maskShift], isEnabled: true)
        XCTAssertEqual(tracker.handle(keyCode: 6, flags: hold.flags, isDown: true, isRepeat: false, hold: hold, toggle: .disabled), .holdDown)
        XCTAssertEqual(tracker.handle(keyCode: 6, flags: [], isDown: false, isRepeat: false, hold: hold, toggle: .disabled), .holdUp)
        XCTAssertNil(tracker.handle(keyCode: 6, flags: [], isDown: false, isRepeat: false, hold: hold, toggle: .disabled))
    }

    func testShortcutRepeatIsConsumedAndUnrelatedKeysPassThrough() {
        var tracker = ShortcutPressTracker()
        let binding = KeyBinding(keyCode: 17, flags: .maskCommand, isEnabled: true)
        XCTAssertEqual(tracker.handle(keyCode: 17, flags: .maskCommand, isDown: true, isRepeat: false, hold: .disabled, toggle: binding), .toggleDown)
        XCTAssertEqual(tracker.handle(keyCode: 17, flags: .maskCommand, isDown: true, isRepeat: true, hold: .disabled, toggle: binding), .consume)
        XCTAssertNil(tracker.handle(keyCode: 19, flags: [], isDown: true, isRepeat: false, hold: .disabled, toggle: binding))
        XCTAssertEqual(tracker.handle(keyCode: 17, flags: [], isDown: false, isRepeat: false, hold: .disabled, toggle: .disabled), .toggleUp)
    }

    func testShortcutResetReleasesTracking() {
        var tracker = ShortcutPressTracker()
        let hold = KeyBinding(keyCode: 6, flags: .maskCommand, isEnabled: true)
        _ = tracker.handle(keyCode: 6, flags: hold.flags, isDown: true, isRepeat: false, hold: hold, toggle: .disabled)
        tracker.reset()
        XCTAssertNil(tracker.handle(keyCode: 6, flags: [], isDown: false, isRepeat: false, hold: hold, toggle: .disabled))
    }

    func testMissedKeyReleaseEndsThePressOnlyWhenTheKeyIsUp() {
        var tracker = ShortcutPressTracker()
        let hold = KeyBinding(keyCode: 6, flags: .maskCommand, isEnabled: true)
        XCTAssertEqual(tracker.releaseMissedKeys(isDown: { _ in false }), [])
        _ = tracker.handle(keyCode: 6, flags: hold.flags, isDown: true, isRepeat: false, hold: hold, toggle: .disabled)
        XCTAssertEqual(tracker.releaseMissedKeys(isDown: { $0 == 6 }), [], "The key is still held")
        XCTAssertEqual(tracker.releaseMissedKeys(isDown: { _ in false }), [.holdUp])
        XCTAssertEqual(tracker.releaseMissedKeys(isDown: { _ in false }), [])
        XCTAssertEqual(tracker.handle(keyCode: 6, flags: hold.flags, isDown: true, isRepeat: false, hold: hold, toggle: .disabled), .holdDown,
                       "The next press must start a take instead of being swallowed")
    }

    func testShiftAloneCannotBecomeAShortcut() {
        XCTAssertFalse(KeyBinding.isAllowed(keyCode: 0, flags: []))
        XCTAssertFalse(KeyBinding.isAllowed(keyCode: 0, flags: .maskShift), "⇧A types a capital letter")
        XCTAssertFalse(KeyBinding.isAllowed(keyCode: 96, flags: []))
        XCTAssertTrue(KeyBinding.isAllowed(keyCode: 96, flags: .maskShift))
        XCTAssertTrue(KeyBinding.isAllowed(keyCode: 6, flags: [.maskCommand, .maskShift]))
        XCTAssertTrue(KeyBinding.isAllowed(keyCode: 6, flags: .maskAlternate))
    }

    func testSavingDuringARecordingOffersTheFinishedTake() throws {
        let (manager, _, _) = try cueFixture()
        manager.startRecording()
        XCTAssertNil(manager.latestFinishedRecordingURL, "An unfinished file can't be opened after copying")
        let finished = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        XCTAssertEqual(manager.latestFinishedRecordingURL, finished)
        manager.startRecording()
        defer { manager.cancelRecording() }
        XCTAssertNotEqual(manager.currentRecordingURL, finished)
        XCTAssertEqual(manager.latestFinishedRecordingURL?.resolvingSymlinksInPath(), finished.resolvingSymlinksInPath())
    }

    func testDiscardingTheLastTakeHonoursTheRetentionSetting() throws {
        for keep in [true, false] {
            let (manager, _, _) = try cueFixture()
            manager.keepRecordings = keep
            manager.startRecording()
            let take = try XCTUnwrap(manager.currentRecordingURL)
            manager.stopRecordingWithoutPlayback(discardTake: false)
            manager.discardCurrentRecording() // As when quitting.
            XCTAssertEqual(FileManager.default.fileExists(atPath: take.path), keep)
        }
    }

    func testPlaybackSpeedPersistsAndStaysInRange() {
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = AudioManager(defaults: defaults)
        XCTAssertEqual(manager.playbackSpeed, 1)
        manager.playbackSpeed = 0.75
        manager.saveSettings()
        XCTAssertEqual(AudioManager(defaults: defaults).playbackSpeed, 0.75)
        for (saved, expected) in [(9.0, 1.5), (0.0, 0.5), (Double.nan, 1.0)] {
            defaults.set(saved, forKey: "playbackSpeed")
            XCTAssertEqual(AudioManager(defaults: defaults).playbackSpeed, expected)
        }
    }

    func testDeletingATakeNeverTouchesTheOneBeingRecorded() throws {
        let (manager, _, _) = try cueFixture()
        var trashed: [URL] = []
        manager.trash = { trashed.append($0); try FileManager.default.removeItem(at: $0) }
        manager.startRecording()
        let first = try XCTUnwrap(manager.currentRecordingURL)
        manager.deleteRecording(first)
        XCTAssertTrue(trashed.isEmpty)
        XCTAssertTrue(manager.isRecording)
        manager.stopRecordingAndPlayback()

        manager.startRecording()
        defer { manager.cancelRecording() }
        manager.deleteRecording(first)
        XCTAssertEqual(trashed, [first])
        XCTAssertNil(manager.latestFinishedRecordingURL)
        XCTAssertNotNil(manager.currentRecordingURL)
    }

    func testDeletingTheLoadedTakeClearsItAndFailuresAreExplained() throws {
        let (manager, _, _) = try cueFixture()
        manager.trash = { _ in throw CocoaError(.fileWriteNoPermission) }
        manager.startRecording()
        let take = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        manager.deleteRecording(take)
        XCTAssertNil(manager.currentRecordingURL)
        XCTAssertNotNil(manager.lastError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: take.path))
    }

    func testMissingOutputDeviceFallsBackToTheSystemOutput() {
        XCTAssertNil(AudioManager.outputDevice(selected: nil, available: ["speakers"]))
        XCTAssertNil(AudioManager.outputDevice(selected: "airpods", available: ["speakers"]))
        XCTAssertEqual(AudioManager.outputDevice(selected: "airpods", available: ["speakers", "airpods"]), "airpods")
    }

    func testPressAfterMissedKeyUpStartsNewTake() throws {
        // macOS can disable the event tap mid-hold, so the key-up never arrives.
        let (manager, recorder, _) = try cueFixture()
        defer { manager.cancelRecording() }
        var tracker = ShortcutPressTracker()
        let hold = KeyBinding(keyCode: 6, flags: [.maskCommand, .maskShift], isEnabled: true)
        func send(isDown: Bool, isRepeat: Bool = false) {
            switch tracker.handle(keyCode: 6, flags: hold.flags, isDown: isDown, isRepeat: isRepeat, hold: hold, toggle: .disabled) {
            case .holdDown: manager.startRecording()
            case .holdUp: manager.stopRecordingAndPlayback()
            default: break
            }
        }
        send(isDown: true)
        let first = try XCTUnwrap(manager.currentRecordingURL)
        manager.recordingDidFinish(recorder, successfully: true) // The time limit ends the take.
        send(isDown: true, isRepeat: true)
        XCTAssertFalse(manager.isRecording, "A key still held past the limit must not start another take")

        send(isDown: true)
        XCTAssertTrue(manager.isRecording, "The next press must record instead of being swallowed")
        XCTAssertNotEqual(manager.currentRecordingURL, first)
        send(isDown: false)
        XCTAssertFalse(manager.isRecording)
        XCTAssertEqual(recorder.limits.count, 2)
    }

    func testPressAfterMissedKeyUpUsesTheShortcutPressedNow() {
        let hold = KeyBinding(keyCode: 6, flags: .maskCommand, isEnabled: true)
        let toggle = KeyBinding(keyCode: 6, flags: .maskControl, isEnabled: true)
        for (stale, next, down, up) in [(hold, toggle, ShortcutPressTracker.Action.toggleDown, ShortcutPressTracker.Action.toggleUp),
                                        (toggle, hold, .holdDown, .holdUp), (toggle, toggle, .toggleDown, .toggleUp)] {
            var tracker = ShortcutPressTracker()
            _ = tracker.handle(keyCode: 6, flags: stale.flags, isDown: true, isRepeat: false, hold: hold, toggle: toggle)
            XCTAssertEqual(tracker.handle(keyCode: 6, flags: next.flags, isDown: true, isRepeat: false, hold: hold, toggle: toggle), down)
            XCTAssertEqual(tracker.handle(keyCode: 6, flags: [], isDown: false, isRepeat: false, hold: hold, toggle: toggle), up)
            XCTAssertNil(tracker.handle(keyCode: 6, flags: [], isDown: false, isRepeat: false, hold: hold, toggle: toggle))
        }
    }

    func testPlainKeyAfterMissedKeyUpStillEndsRecording() {
        var tracker = ShortcutPressTracker()
        let hold = KeyBinding(keyCode: 6, flags: .maskCommand, isEnabled: true)
        _ = tracker.handle(keyCode: 6, flags: hold.flags, isDown: true, isRepeat: false, hold: hold, toggle: .disabled)
        XCTAssertEqual(tracker.handle(keyCode: 6, flags: [], isDown: true, isRepeat: false, hold: hold, toggle: .disabled), .consume)
        XCTAssertEqual(tracker.handle(keyCode: 6, flags: [], isDown: false, isRepeat: false, hold: hold, toggle: .disabled), .holdUp)
    }

    func testHoldAfterMissedToggleKeyUpCannotStartAStrayRecording() async throws {
        // Same key with other modifiers, then the default ⌘⇧Z / ⌘⇧T pair.
        let hold = KeyBinding(keyCode: 6, flags: [.maskCommand, .maskShift], isEnabled: true)
        for toggle in [KeyBinding(keyCode: 6, flags: .maskControl, isEnabled: true),
                       KeyBinding(keyCode: 17, flags: hold.flags, isEnabled: true)] {
            let (manager, recorder, _) = try cueFixture()
            defer { manager.cancelRecording() }
            manager.keepRecordings = false
            let send = shortcutInput(to: manager, hold: hold, toggle: toggle)

            send(toggle, true, false) // Its key-up is never delivered.
            send(hold, true, false)
            let take = try XCTUnwrap(manager.currentRecordingURL)
            send(hold, false, false)
            XCTAssertFalse(manager.isRecording)

            try await Task.sleep(for: .milliseconds(150)) // Past the toggle threshold.
            XCTAssertFalse(manager.isRecording, "The microphone must not open with no shortcut held")
            XCTAssertEqual(recorder.limits.count, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: take.path), "A stray take must not delete the finished one")
            send(toggle, false, false) // A key-up that was only late.
            XCTAssertFalse(manager.isRecording, "Releasing a superseded toggle press must not count as a tap")
        }
    }

    func testToggleTapAndLongPressRouting() async throws {
        let toggle = KeyBinding(keyCode: 17, flags: .maskCommand, isEnabled: true)
        let (manager, recorder, _) = try cueFixture()
        defer { manager.cancelRecording() }
        let send = shortcutInput(to: manager, hold: .disabled, toggle: toggle)
        for expected in [true, false] { // Tap to start, tap to stop.
            send(toggle, true, false)
            send(toggle, false, false)
            XCTAssertEqual(manager.isRecording, expected)
        }
        send(toggle, true, false)
        XCTAssertFalse(manager.isRecording)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(manager.isRecording, "A long press records while held")
        send(toggle, true, true)
        send(toggle, false, false)
        XCTAssertFalse(manager.isRecording, "Releasing a long press must end the take")
        XCTAssertEqual(recorder.limits.count, 2)
    }

    func testToggleLongPressRecordsWhileASavePanelIsOpen() throws {
        _ = NSApplication.shared // Registers the modal run loop mode.
        let toggle = KeyBinding(keyCode: 17, flags: .maskCommand, isEnabled: true)
        let (manager, _, _) = try cueFixture()
        defer { manager.cancelRecording() }
        let send = shortcutInput(to: manager, hold: .disabled, toggle: toggle)
        send(toggle, true, false)
        let deadline = Date().addingTimeInterval(1)
        while !manager.isRecording && Date() < deadline {
            RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(manager.isRecording, "A long press must record while a modal panel is open")
        send(toggle, false, false)
        XCTAssertFalse(manager.isRecording, "Releasing a long press must not leave a take running")
    }

    /// Feeds key events through the same tracker and router the event tap uses.
    private func shortcutInput(to manager: AudioManager, hold: KeyBinding, toggle: KeyBinding)
        -> (_ key: KeyBinding, _ isDown: Bool, _ isRepeat: Bool) -> Void {
        var tracker = ShortcutPressTracker()
        let router = ShortcutActionRouter(toggleHoldThreshold: 0.05, isRecording: { manager.isRecording },
                                          start: manager.startRecording, stop: manager.stopRecordingAndPlayback)
        return { key, isDown, isRepeat in
            if let action = tracker.handle(keyCode: key.keyCode, flags: key.flags, isDown: isDown,
                                           isRepeat: isRepeat, hold: hold, toggle: toggle) {
                router.perform(action)
            }
        }
    }

    func testRepressDuringStopCueOnlyPlaysTheNewTake() async throws {
        let (manager, _, feedback) = try cueFixture(startSound: false)
        defer { manager.cancelRecording() }
        manager.playbackDelay = 0
        manager.startRecording()
        manager.stopRecordingAndPlayback()
        let staleCue = try XCTUnwrap(feedback.completion)

        manager.startRecording()
        let latest = try XCTUnwrap(manager.currentRecordingURL)
        staleCue() // Arrives while the new take is recording.
        manager.stopRecordingAndPlayback()
        staleCue() // Arrives while the new take's own cue is playing.
        let early = expectation(description: "Stale cue must not start playback")
        early.isInverted = true
        manager.onPlayback = { early.fulfill() }
        await fulfillment(of: [early], timeout: 0.05)

        let played = expectation(description: "New take plays")
        manager.onPlayback = { played.fulfill() }
        feedback.finish()
        await fulfillment(of: [played], timeout: 1)
        XCTAssertEqual(manager.playedURLs, [latest])
    }

    @MainActor func testCancelledDelayedPlaybackNeverStarts() async {
        let scheduler = PlaybackScheduler()
        let unexpected = expectation(description: "Cancelled playback")
        unexpected.isInverted = true
        scheduler.schedule(after: 0.01) { unexpected.fulfill() }
        scheduler.cancel()
        await fulfillment(of: [unexpected], timeout: 0.08)
    }

    @MainActor func testNewTakeSupersedesDelayedPlayback() async {
        let scheduler = PlaybackScheduler()
        var played: [String] = []
        let finished = expectation(description: "Latest take played")
        scheduler.schedule(after: 0.01) { played.append("old") }
        scheduler.schedule(after: 0.02) { played.append("new"); finished.fulfill() }
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertEqual(played, ["new"])
    }

    func testRapidTakesHaveUniqueFileNames() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let urls = (0..<100).map { _ in RecordingStore.newRecordingURL(in: folder) }
        XCTAssertEqual(Set(urls).count, 100)
        XCTAssertTrue(urls.allSatisfy { $0.deletingLastPathComponent().path == folder.path && $0.pathExtension == "m4a" })
    }

    func testRetentionPreservesActiveTakeAndUnrelatedFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let active = RecordingStore.newRecordingURL(in: folder)
        try Data().write(to: active)
        let stale = RecordingStore.newRecordingURL(in: folder)
        try Data().write(to: stale)
        let unrelated = folder.appendingPathComponent("export.m4a")
        try Data().write(to: unrelated)
        RecordingStore.prune(keeping: 0, excluding: active, in: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }

    func testRetentionLimitIncludesTheProtectedTake() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let takes = (0..<15).map { _ in RecordingStore.newRecordingURL(in: folder) }
        for take in takes { try Data().write(to: take) }
        RecordingStore.prune(keeping: 10, excluding: takes[0], in: folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 10)
        XCTAssertTrue(FileManager.default.fileExists(atPath: takes[0].path))
    }

    func testRetentionKeepsTheNewestTakesAlongsideAnOlderProtectedTake() throws {
        let (manager, _, _) = try cueFixture()
        let takes = try storeTakes(15, for: manager)
        let folder = takes[0].deletingLastPathComponent()
        RecordingStore.prune(keeping: 10, excluding: takes[14], in: folder)
        let survivors = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(Set(survivors), Set((takes[0..<9] + [takes[14]]).map(\.lastPathComponent)))
    }

    func testSaveLastRecordingSkipsTheTakeStillBeingRecorded() throws {
        let (manager, _, _) = try cueFixture()
        manager.startRecording()
        XCTAssertNil(manager.latestFinishedRecordingURL, "An unfinished file is not a playable recording")
        let first = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        XCTAssertEqual(manager.latestFinishedRecordingURL, first)

        manager.startRecording()
        let second = try XCTUnwrap(manager.currentRecordingURL)
        XCTAssertEqual(manager.latestFinishedRecordingURL?.lastPathComponent, first.lastPathComponent)
        manager.toggleRecordingPause()
        XCTAssertEqual(manager.latestFinishedRecordingURL?.lastPathComponent, first.lastPathComponent)
        manager.stopRecordingAndPlayback()
        XCTAssertEqual(manager.latestFinishedRecordingURL, second)
    }

    func testSavingSurvivesANewTakeStartedWhileChoosingTheDestination() throws {
        for keep in [false, true] { // Retention off deletes the source; retention on prunes the oldest take.
            let (manager, _, _) = try cueFixture()
            manager.keepRecordings = keep
            manager.startRecording()
            var source = try XCTUnwrap(manager.currentRecordingURL)
            let destination = source.deletingLastPathComponent().appendingPathComponent("saved.m4a")
            manager.stopRecordingAndPlayback()
            if keep { source = try XCTUnwrap(storeTakes(10, for: manager).last) }
            let audio = Data("finished take".utf8)
            try audio.write(to: source)

            let saved = try RecordingStore.saveCopy(of: source) {
                manager.startRecording()
                manager.stopRecordingAndPlayback()
                return destination
            }
            XCTAssertTrue(saved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path), "The new take must displace the source")
            XCTAssertEqual(try Data(contentsOf: destination), audio)
        }
    }

    func testSavingOverATakeDeletedWhileChoosingTheDestinationRestoresIt() throws {
        let (manager, _, _) = try cueFixture()
        manager.keepRecordings = false
        manager.startRecording()
        let source = try XCTUnwrap(manager.currentRecordingURL)
        manager.stopRecordingAndPlayback()
        let audio = Data("finished take".utf8)
        try audio.write(to: source)

        let saved = try RecordingStore.saveCopy(of: source) {
            manager.startRecording() // Deletes the source.
            manager.cancelRecording()
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
            return source
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(try? Data(contentsOf: source), audio, "A reported save must leave a file behind")
    }

    func testCancelledOrFailedSaveKeepsTheTakeAndExistingExport() throws {
        let (manager, _, _) = try cueFixture()
        let source = try storeTakes(1, for: manager)[0]
        let folder = source.deletingLastPathComponent()
        let export = folder.appendingPathComponent("export.m4a")
        try Data("take".utf8).write(to: source)
        try Data("earlier export".utf8).write(to: export)

        XCTAssertFalse(try RecordingStore.saveCopy(of: source) { nil })
        XCTAssertThrowsError(try RecordingStore.saveCopy(of: source) { folder.appendingPathComponent("missing/export.m4a") })
        XCTAssertThrowsError(try RecordingStore.saveCopy(of: folder.appendingPathComponent("gone.m4a")) { export })
        XCTAssertEqual(try Data(contentsOf: export), Data("earlier export".utf8))
        XCTAssertTrue(try RecordingStore.saveCopy(of: source) { source })
        XCTAssertEqual(try Data(contentsOf: source), Data("take".utf8))
        XCTAssertTrue(try RecordingStore.saveCopy(of: source) { export })
        XCTAssertEqual(try Data(contentsOf: export), Data("take".utf8))
    }

    /// Disposable takes with explicit ages, newest first.
    private func storeTakes(_ count: Int, for manager: AudioManager) throws -> [URL] {
        manager.startRecording()
        let folder = try XCTUnwrap(manager.currentRecordingURL).deletingLastPathComponent()
        manager.cancelRecording()
        return try (0..<count).map { index in
            let url = RecordingStore.newRecordingURL(in: folder)
            try Data().write(to: url)
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -60 * Double(index + 1))], ofItemAtPath: url.path)
            return url
        }
    }

    func testCorruptPreferencesCannotCreateUnboundedRecordingOrInvalidSlider() {
        let name = "ParrotTests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(-100, forKey: "maxRecordingDuration")
        defaults.set(Double.infinity, forKey: "playbackDelay")
        defaults.set(5, forKey: "playbackVolume")
        defaults.set(-1, forKey: "overlayDismissDelay")
        let manager = AudioManager(defaults: defaults)
        XCTAssertEqual(manager.maxRecordingDuration, 10)
        XCTAssertEqual(manager.playbackDelay, 0.5)
        XCTAssertEqual(manager.playbackVolume, 1)
        XCTAssertEqual(manager.overlayDismissDelay, 1)
    }

    func testEverySettingSurvivesARelaunch() {
        let defaults = settingsFixture()
        let manager = AudioManager(defaults: defaults)
        manager.playbackDelay = 2.5
        manager.holdModeEnabled = false
        manager.toggleModeEnabled = true
        manager.shortcutKeyCode = 40
        manager.shortcutModifierFlags = [.control, .option]
        manager.toggleShortcutKeyCode = 41
        manager.toggleShortcutModifierFlags = [.command, .control]
        manager.playbackVolume = 0.25
        manager.selectedOutputDeviceID = "output-uid"
        manager.selectedInputDeviceUID = "input-uid"
        manager.showDockIcon = false
        manager.showMenuBarIcon = true
        manager.panelShape = .rounded
        manager.showRecordingControls = false
        manager.showPlaybackIndicator = false
        manager.playStartSound = true
        manager.playFeedbackSounds = true
        manager.overlayDismissDelay = 12
        manager.maxRecordingDuration = 300
        manager.keepRecordings = false
        manager.saveSettings()

        let reloaded = AudioManager(defaults: defaults)
        XCTAssertEqual(reloaded.playbackDelay, 2.5)
        XCTAssertFalse(reloaded.holdModeEnabled)
        XCTAssertTrue(reloaded.toggleModeEnabled)
        XCTAssertEqual(reloaded.shortcutKeyCode, 40)
        XCTAssertEqual(reloaded.shortcutModifierFlags, [.control, .option])
        XCTAssertEqual(reloaded.toggleShortcutKeyCode, 41)
        XCTAssertEqual(reloaded.toggleShortcutModifierFlags, [.command, .control])
        XCTAssertEqual(reloaded.playbackVolume, 0.25)
        XCTAssertEqual(reloaded.selectedOutputDeviceID, "output-uid")
        XCTAssertEqual(reloaded.selectedInputDeviceUID, "input-uid")
        XCTAssertFalse(reloaded.showDockIcon)
        XCTAssertTrue(reloaded.showMenuBarIcon)
        XCTAssertEqual(reloaded.panelShape, .rounded)
        XCTAssertFalse(reloaded.showRecordingControls)
        XCTAssertFalse(reloaded.showPlaybackIndicator)
        XCTAssertTrue(reloaded.playStartSound)
        XCTAssertTrue(reloaded.playFeedbackSounds)
        XCTAssertEqual(reloaded.overlayDismissDelay, 12)
        XCTAssertEqual(reloaded.maxRecordingDuration, 300)
        XCTAssertFalse(reloaded.keepRecordings)

        reloaded.selectedInputDeviceUID = nil // Back to System Default.
        reloaded.saveSettings()
        XCTAssertNil(AudioManager(defaults: defaults).selectedInputDeviceUID)
    }

    func testChangedSettingsAreSavedWithoutQuitting() async throws {
        let defaults = settingsFixture()
        let manager = AudioManager(defaults: defaults)
        await drainMainQueue() // Autosave starts on the next main-queue turn.
        manager.keepRecordings = false
        manager.shortcutKeyCode = 40
        manager.shortcutKeyCode = 41
        for _ in 0..<60 where defaults.object(forKey: "keepRecordings") == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let reloaded = AudioManager(defaults: defaults) // As after a crash or force quit.
        XCTAssertFalse(reloaded.keepRecordings)
        XCTAssertEqual(reloaded.shortcutKeyCode, 41)
        withExtendedLifetime(manager) {}
    }

    func testUpdatingFromVersion1_2KeepsSettingsAndAddsDefaults() {
        let defaults = settingsFixture()
        // Exactly the keys 1.2.0 wrote, the first version that can update itself.
        let old: [String: Any] = [
            "hasLaunchedBefore": true, "playbackDelay": 1.5, "holdModeEnabled": false, "toggleModeEnabled": true,
            "shortcutKeyCode": 40, "shortcutModifierFlags": NSEvent.ModifierFlags([.control, .option]).rawValue,
            "toggleShortcutKeyCode": 41, "toggleShortcutModifierFlags": NSEvent.ModifierFlags.command.rawValue,
            "playbackVolume": 0.5, "selectedOutputDeviceID": "output-uid", "selectedInputDeviceUID": "input-uid",
            "showDockIcon": false, "showMenuBarIcon": true, "showPlaybackIndicator": false, "playFeedbackSounds": true,
            "overlayDismissDelay": 8.0, "maxRecordingDuration": 240.0, "keepRecordings": false
        ]
        for (key, value) in old { defaults.set(value, forKey: key) }

        let manager = AudioManager(defaults: defaults)
        XCTAssertFalse(manager.holdModeEnabled)
        XCTAssertTrue(manager.toggleModeEnabled)
        XCTAssertEqual(manager.shortcutKeyCode, 40)
        XCTAssertEqual(manager.shortcutModifierFlags, [.control, .option])
        XCTAssertFalse(manager.showDockIcon, "Updating must not look like a first launch")
        XCTAssertFalse(manager.keepRecordings)
        XCTAssertFalse(manager.playStartSound)
        XCTAssertTrue(manager.showRecordingControls)
        XCTAssertEqual(manager.panelShape, .squared)

        // Without the originals, a renamed key cannot pass by leaving its old value behind.
        for key in old.keys where key != "hasLaunchedBefore" { defaults.removeObject(forKey: key) }
        manager.saveSettings()
        for (key, value) in old {
            XCTAssertEqual(defaults.object(forKey: key) as? NSObject, value as? NSObject, "\(key) changed during the update")
        }
    }

    func testStoredSettingsCannotHideBothIcons() {
        let defaults = settingsFixture()
        for key in ["showDockIcon", "showMenuBarIcon"] { defaults.set(false, forKey: key) }
        defaults.set(true, forKey: "hasLaunchedBefore")
        XCTAssertTrue(AudioManager(defaults: defaults).showDockIcon)
    }

    private func settingsFixture() -> UserDefaults {
        let name = "ParrotTests-\(UUID())", defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testFailedPlaybackLeavesAppStoppedAndExplainsFailure() {
        let name = "ParrotTests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let manager = AudioManager(defaults: defaults)
        manager.play(url: URL(fileURLWithPath: "/nonexistent/ParrotTests-\(UUID()).m4a"))
        XCTAssertFalse(manager.isPlaying)
        XCTAssertNotNil(manager.lastError)
    }

    func testMeterHandlesSilenceAndNonFiniteValues() {
        XCTAssertEqual(AudioManager.normalizedLevel(fromDecibels: -.infinity), 0)
        XCTAssertEqual(AudioManager.normalizedLevel(fromDecibels: -160), 0)
        XCTAssertEqual(AudioManager.normalizedLevel(fromDecibels: -25), 0.5)
        XCTAssertEqual(AudioManager.normalizedLevel(fromDecibels: 10), 1)
    }

    func testUpdaterRejectsInsecureFeedAndInvalidKey() {
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        XCTAssertNoThrow(try UpdateConfiguration.validate(["SUFeedURL": "https://github.com/musaAmir/Parrot/releases/latest/download/appcast.xml", "SUPublicEDKey": key]))
        XCTAssertThrowsError(try UpdateConfiguration.validate(["SUFeedURL": "http://example.com/feed", "SUPublicEDKey": key]))
        XCTAssertThrowsError(try UpdateConfiguration.validate(["SUFeedURL": "https://example.com/feed", "SUPublicEDKey": "invalid"]))
    }

    /// Installed copies trust only this feed and key, so changing either strands them.
    func testAppStillUsesTheFeedAndKeyThatInstalledCopiesTrust() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Parrot/Info.plist").standardizedFileURL
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        XCTAssertNoThrow(try UpdateConfiguration.validate(info))
        XCTAssertEqual(info["SUFeedURL"] as? String, "https://github.com/musaAmir/Parrot/releases/latest/download/appcast.xml")
        XCTAssertEqual(info["SUPublicEDKey"] as? String, "vmGd4q3GC0PJXPTl4jvyPaORa65NR6e+o9gFZ9JzAJs=")
        XCTAssertEqual(info["SURequireSignedFeed"] as? Bool, true)
        XCTAssertEqual(info["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
    }
}

private final class TestRecordingSession: RecordingSession {
    weak var delegate: AVAudioRecorderDelegate?
    var isMeteringEnabled = false
    var isRecording = false
    var currentTime: TimeInterval = 0
    var limits: [TimeInterval] = []
    var stops = 0
    var succeeds = true
    var onRecord: (() -> Void)?
    func record(forDuration duration: TimeInterval) -> Bool {
        limits.append(duration); isRecording = succeeds; onRecord?(); return succeeds
    }
    func pause() { isRecording = false }
    func stop() { stops += 1; isRecording = false }
    func updateMeters() {}
    func averagePower(forChannel channelNumber: Int) -> Float { -50 }
}

private final class TestRecordingFeedback: RecordingFeedback {
    var completion: (() -> Void)?
    var cues: [RecordingCue] = []
    var onPlay: (() -> Void)?
    func play(_ cue: RecordingCue, completion: @escaping () -> Void) {
        cues.append(cue); self.completion = completion; onPlay?()
    }
    func cancel() { completion = nil }
    func finish() { let action = completion; completion = nil; action?() }
}

private final class SilentPlayer: AVAudioPlayer {
    var soundIsOn = false
    override var isPlaying: Bool { soundIsOn }
    override func prepareToPlay() -> Bool { true }
    override func play() -> Bool { soundIsOn = true; return true }
    override func pause() { soundIsOn = false }
    override func stop() { soundIsOn = false }
}

private final class TestPlayers {
    var all: [SilentPlayer] = []
    func make(_ url: URL) throws -> AVAudioPlayer {
        _ = try Data(contentsOf: url)
        let player = try SilentPlayer(data: SystemRecordingFeedback.startCueData())
        all.append(player)
        return player
    }
}

private final class PlaybackObservationManager: AudioManager {
    var onPlayback: (() -> Void)?
    var playedURLs: [URL] = []
    override func play(url: URL) { playedURLs.append(url); onPlayback?() }
}
