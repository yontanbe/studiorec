import AppKit
import AVFoundation
import Combine
@preconcurrency import ScreenCaptureKit

@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var status = ""
    @Published var recordCamera = true
    @Published var recordScreen = true
    @Published var recordSystemAudio = true
    @Published var countdown: Int? = nil
    @Published var elapsed: TimeInterval = 0
    @Published var lastSessionURL: URL?
    @Published var flash: String? = nil
    @Published var displays: [DeviceOption] = []
    @Published var windows: [DeviceOption] = []
    @Published var cameras: [DeviceOption] = []
    @Published var mics: [DeviceOption] = []
    @Published var displayID = ""
    /// Connected displays with real names (no screen-recording permission needed). Drives `DisplayPickerView`.
    @Published private(set) var displayInfos: [DisplayInfo] = []
    /// One-time message shown by the picker when the selected display was unplugged.
    @Published var displayNotice: String?
    @Published var selectedWindowID = ""
    @Published var cameraID = "" {
        didSet {
            if cameraID != oldValue, cameraPipeline.isRunning, !transitioning && !isRecording {
                cameraPipeline.setCamera(deviceID: cameraID)
            }
        }
    }
    @Published var micID = ""
    @Published var selectedPreset: TemplatePreset = TemplatePreset.builtIn[0]
    @Published var activeLayout = "loom"
    @Published var liveBackground = BackgroundConfig.loadLast()
    @Published var isCapturingMicAudio = false
    @Published var script: String = UserDefaults.standard.string(forKey: "prompterScript") ?? "" {
        didSet { UserDefaults.standard.set(script, forKey: "prompterScript") }
    }
    @Published var showPrompter = true
    @Published var prompterRunning = false
    @Published var prompterSpeed = 1.2
    @Published var prompterFontSize: CGFloat = 26
    @Published private(set) var transitioning = false

    /// A problem that is happening right now (a camera that dropped out); stays on the panel until it is solved.
    @Published private(set) var captureWarning: String?

    let prompterScroll = PrompterScroll()
    let cameraPipeline = LiveCameraPipeline()
    weak var mic: MicMonitor?

    private let bubble = CameraBubble()
    private let hud = RecordingHUDPanel()
    private let micQueue = DispatchQueue(label: "studiorec.mic.recording", qos: .userInitiated)
    private var screen: (any ScreenSegment)?
    private var microphone: MicrophoneCapture?
    private var timeline: CaptureTimeline?
    private var cameraRecording = false
    private var sources: RecordingSources?
    private var sessionDir: URL?
    private var startedAt: Date?
    private var initialPreset = TemplatePreset.builtIn[0]
    private var accumulated: TimeInterval = 0
    private var segIndex = 0
    private var markers: [Marker] = []
    private var sceneChanges: [SceneEvent] = []
    private var captureIssues: [String] = []
    private var timer: Timer?
    private var flashTask: Task<Void, Never>?
    private var stopRequested = false
    private var lastMicBuffer: UInt64?
    private var reportedIssues = Set<String>()
    private var activity: NSObjectProtocol?
    private var tickCount = 0
    private var warnedLowDisk = false
    private var recoveries: [Date] = []
    private var pendingFailure: Error?
    private var segmentOpenedAt: UInt64 = 0
    private var stalledSources: Set<String> = []
    private var deviceRefresh: Task<Void, Never>?
    private let systemObservers = ObserverBag()

    static var rootDir: URL {
#if SOAK
        if let path = ProcessInfo.processInfo.environment["SOAK_ROOT"] { return URL(fileURLWithPath: path, isDirectory: true) }
#endif
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        return movies.appendingPathComponent("StudioRec", isDirectory: true)
    }

    override init() {
        super.init()
        status = tr("מוכן להקלטה", "Ready to record")
        AppLifecycle.recorder = self
        cameraPipeline.background = liveBackground   // remembered from the last session
        cameraPipeline.onStall = { [weak self] stalled in self?.sourceStalled("camera", stalled) }
        cameraPipeline.onRecordingFailure = { [weak self] error in self?.handleCaptureFailure(error) }
        refreshDisplayInfos()
        observeSystemEvents()
    }

    /// Device hot-plug and sleep/wake. Observers are removed with the bag and capture self weakly.
    private func observeSystemEvents() {
        let devices = NotificationCenter.default
        for name in [Notification.Name.AVCaptureDeviceWasConnected, Notification.Name.AVCaptureDeviceWasDisconnected] {
            systemObservers.add(devices, devices.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleDeviceRefresh() }
            })
        }
        let workspace = NSWorkspace.shared.notificationCenter
        systemObservers.add(workspace, workspace.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleep() }
        })
        systemObservers.add(workspace, workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleDeviceRefresh(delay: 2) }
        })
        systemObservers.add(NotificationCenter.default, NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshDisplayInfos()
                self?.scheduleDeviceRefresh()
            }
        })
    }

    /// Re-reads the connected displays. If the selected one is gone (and nothing is recording), falls back to the
    /// main display and leaves a one-time notice.
    func refreshDisplayInfos() {
        let infos = DisplayCatalog.current()
        if infos != displayInfos { displayInfos = infos }
        guard !isRecording, !transitioning, !infos.isEmpty else { return }
        if displayID.isEmpty {
            displayID = (infos.first { $0.isMain } ?? infos[0]).id
        } else if !infos.contains(where: { $0.id == displayID }) {
            displayID = (infos.first { $0.isMain } ?? infos[0]).id
            displayNotice = tr("המסך שנבחר נותק. עברנו למסך הראשי.", "The selected display was disconnected. Switched to the main display.")
        }
    }

    /// Debounced: plugging a hub fires several notifications at once. Never while a recording is being set up or running.
    private func scheduleDeviceRefresh(delay: TimeInterval = 0.5) {
        deviceRefresh?.cancel()
        deviceRefresh = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.isRecording, !self.transitioning else { return }
            await self.refreshDevices()
            if self.cameraPipeline.previewWanted { self.startPreviewIfNeeded() }
        }
    }

    /// Closing the lid mid-recording: finish the current segment so the file on disk is complete and playable.
    private func systemWillSleep() {
        guard isRecording, !isPaused, !transitioning else { return }
        Task {
            await pause()
            showFlash(tr("ההקלטה הושהתה כי המחשב נכנס למצב שינה", "Recording paused because the Mac went to sleep"))
        }
    }

    func refreshDevices() async {
        refreshDisplayInfos()
        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
        self.cameras = cameras.map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if !self.cameras.contains(where: { $0.id == cameraID }) {
            cameraID = AVCaptureDevice.default(for: .video)?.uniqueID ?? self.cameras.first?.id ?? ""
        }

        let microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices
        mics = microphones.map { DeviceOption(id: $0.uniqueID, name: $0.localizedName) }
        if !mics.contains(where: { $0.id == micID }) {
            micID = AVCaptureDevice.default(for: .audio)?.uniqueID ?? mics.first?.id ?? ""
        }

        // Without screen-recording access ScreenCaptureKit raises a system prompt on every call;
        // the permission is requested once, when a recording starts.
        guard CGPreflightScreenCaptureAccess(),
              let content = try? await Self.shareableContent()
        else { return }
        displays = content.displays.enumerated().map { index, display in
            let info = displayInfos.first { $0.id == String(display.displayID) }
            return DeviceOption(id: String(display.displayID),
                                name: info?.title(index: index + 1)
                                    ?? "\(tr("מסך", "Display")) \(index + 1)  \(display.width)×\(display.height)")
        }
        windows = content.windows.filter(Self.isCaptureWindow).map { window in
            let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let app = window.owningApplication?.applicationName ?? ""
            return DeviceOption(id: String(window.windowID), name: app.isEmpty ? title : "\(app) — \(title)")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if !displays.contains(where: { $0.id == displayID }) {
            displayID = displayInfos.first(where: { info in info.isMain && displays.contains(where: { d in d.id == info.id }) })?.id
                ?? displays.first?.id ?? ""
        }
        if !windows.contains(where: { $0.id == selectedWindowID }) { selectedWindowID = "" }
    }

    /// ScreenCaptureKit can wedge when the permission state is odd; never wait on it forever.
    private static func shareableContent() async throws -> SCShareableContent {
        let box = try await withTimeout(seconds: 8) {
            Unchecked(value: try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true))
        }
        return box.value
    }

    func requestPermissions() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        if recordCamera { _ = await AVCaptureDevice.requestAccess(for: .video) }
        if recordScreen, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }

    func startPreviewIfNeeded() {
        guard recordCamera else {
            stopPreviewIfIdle()
            return
        }
        if idlePaused {
            idleResumePreview = true
            cameraPipeline.idlePaused = true
            return
        }
        cameraPipeline.startPreview(deviceID: cameraID)
    }

    func stopPreviewIfIdle() {
        if !isRecording && !transitioning {
            idleResumePreview = false
            cameraPipeline.idlePaused = false
            cameraPipeline.stopPreview()
        }
    }

    // MARK: Idle power saving
    // With the app in the background and nothing recording, the camera preview and the mic meter are pure cost
    // (and keep the camera light on). They are released and restored when the app comes back.

    private(set) var idlePaused = false
    private var idleResumePreview = false

    func pauseIdleCapture() {
        guard !isRecording, !transitioning, !idlePaused else { return }
        idlePaused = true
        NSLog("StudioRec: idle, releasing camera preview and mic meter")
        idleResumePreview = cameraPipeline.previewWanted
        cameraPipeline.stopPreview()
        cameraPipeline.idlePaused = idleResumePreview
        mic?.suspendForIdle()
    }

    func resumeIdleCapture() {
        guard idlePaused else { return }
        idlePaused = false
        NSLog("StudioRec: active again, restoring camera preview and mic meter")
        cameraPipeline.idlePaused = false
        mic?.resumeFromIdle()
        if idleResumePreview, !isRecording, !transitioning { startPreviewIfNeeded() }
        idleResumePreview = false
    }

    func applyPreset(_ preset: TemplatePreset) {
        selectedPreset = preset
        if isRecording {
            switchLiveLayout(preset.layout)
        } else {
            activeLayout = preset.layout
            bubble.update(shape: preset.camShape)
        }
    }

    func switchLiveLayout(_ layout: String) {
        let changed = activeLayout != layout
        activeLayout = layout
        if changed, isRecording {
            sceneChanges.append(SceneEvent(time: currentElapsed, layout: layout))
            saveCheckpoint()
        }
        updateBubble()
        let preset = TemplatePreset.builtIn.first { $0.layout == layout }
        showFlash(preset?.displayName ?? layout)
    }

    func updateLiveBackground(_ config: BackgroundConfig) {
        liveBackground = config
        config.saveAsLast()
        cameraPipeline.background = config
    }

    func start() async {
        guard !isRecording, !transitioning else { return }
        transitioning = true
        stopRequested = false
        defer {
            countdown = nil
            transitioning = false
        }

        // A device that vanished since the picker was filled is recorded around, not treated as a failure.
#if SOAK
        let hasCamera = true, hasMic = true
#else
        let hasCamera = recordCamera && captureDevice(id: cameraID, mediaType: .video) != nil
        let hasMic = captureDevice(id: micID, mediaType: .audio) != nil
        await requestPermissions()
        if let message = missingPermissionMessage(camera: hasCamera, mic: hasMic) {
            status = message
            return
        }
#endif
        // Stale display lists (a monitor unplugged since launch) are refreshed here, not discovered as an error mid-start.
        if recordScreen { await refreshDevices() }

        do {
            for number in (1...3).reversed() {
                if stopRequested { throw CancellationError() }
                countdown = number
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if stopRequested { throw CancellationError() }
            countdown = nil
            status = tr("פותח מקורות הקלטה", "Starting capture")
            let directory = try makeSessionDir()
            sessionDir = directory
            let capturedSources = RecordingSources(cameraID: hasCamera ? cameraID : nil, micID: micID, hasMic: hasMic,
                                                   displayID: recordScreen && selectedWindowID.isEmpty ? displayID : nil,
                                                   windowID: recordScreen && !selectedWindowID.isEmpty ? selectedWindowID : nil,
                                                   systemAudio: recordScreen && recordSystemAudio)
            guard capturedSources.capturesScreen || capturedSources.cameraID != nil || hasMic else {
                throw captureError(tr("אין מה להקליט: לא נמצאו מצלמה או מיקרופון, והקלטת המסך כבויה.",
                                      "Nothing to record: no camera or microphone was found and screen recording is off."))
            }
            sources = capturedSources
            initialPreset = selectedPreset
            segIndex = 0
            elapsed = 0
            accumulated = 0
            markers = []
            sceneChanges = activeLayout == initialPreset.layout ? [] : [SceneEvent(time: 0, layout: activeLayout)]
            captureIssues = []
            reportedIssues = []
            prompterScroll.offset = 0
            tickCount = 0
            recoveries = []
            pendingFailure = nil
            warnedLowDisk = false
            if recordCamera, !hasCamera {
                noteIssue(tr("לא נמצאה מצלמה. ההקלטה נעשית בלי מצלמה.", "No camera was found. Recording without it."))
            }
            if !hasMic {
                noteIssue(tr("לא נמצא מיקרופון. ההקלטה נעשית בלי שמע מהמיקרופון.", "No microphone was found. Recording without microphone audio."))
            }
            await mic?.suspendForRecording(deviceID: capturedSources.micID)
            cameraPipeline.background = liveBackground
            try await startSegment()
            startedAt = Date()
            isRecording = true
            isPaused = false
            prompterRunning = !script.isEmpty
            status = tr("מקליט", "Recording")
            // Keeps the Mac and its display awake (a sleeping display records as black) and the app out of App Nap / sudden termination while files are open.
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled], reason: "StudioRec is recording")
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            updateBubble()
            hud.show(recorder: self, mic: mic)
            // Hidden, not minimized: bringing a window back from the Dock blocks the main thread for half a second,
            // right after Stop. The Dock icon and the menu bar still open it during a recording.
            mainWindow()?.orderOut(nil)
            MainThreadWatch.shared.start()
            saveCheckpoint()
            // A capture failure or stop request that arrived while the sources were starting.
            if stopRequested {
                transitioning = false
                await stop()
            } else if let failure = pendingFailure {
                transitioning = false
                await recover(from: failure)
            }
        } catch {
            if let directory = sessionDir { try? FileManager.default.removeItem(at: directory) }
            sessionDir = nil
            sources = nil
            timeline = nil
            stopRequested = false
            mic?.resumeAfterRecording(deviceID: micID)
            startPreviewIfNeeded()
            status = error is CancellationError
                ? tr("מוכן להקלטה", "Ready to record")
                : tr("שגיאה: ", "Error: ") + Self.friendlyMessage(for: error)
        }
    }

    /// One combined, actionable message for every missing permission (nil when all are granted).
    private func missingPermissionMessage(camera: Bool, mic: Bool) -> String? {
        var missing: [String] = []
        if mic, AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            missing.append(tr("מיקרופון", "Microphone"))
        }
        if camera, AVCaptureDevice.authorizationStatus(for: .video) != .authorized {
            missing.append(tr("מצלמה", "Camera"))
        }
        if recordScreen, !CGPreflightScreenCaptureAccess() {
            missing.append(tr("הקלטת מסך", "Screen Recording"))
        }
        guard !missing.isEmpty else { return nil }
        let list = missing.joined(separator: ", ")
        return tr("חסרה הרשאה: \(list). פתח הגדרות מערכת > פרטיות ואבטחה, אפשר את StudioRec ונסה שוב.",
                  "Permission needed: \(list). Open System Settings > Privacy & Security, enable StudioRec, then try again.")
    }

    /// Short, actionable text for the errors capture can raise.
    nonisolated static func friendlyMessage(for error: Error) -> String {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain {
            switch ns.code {
            case -3801:
                return tr("אין הרשאת הקלטת מסך תקפה. בהגדרות מערכת > פרטיות ואבטחה > הקלטת מסך: הסר את StudioRec, הוסף אותו שוב והפעל את האפליקציה מחדש.",
                          "Screen recording permission is not valid for this copy of StudioRec. In System Settings > Privacy & Security > Screen Recording, remove StudioRec, add it again and relaunch the app.")
            case -3805, -3804:
                return tr("החיבור ללכידת המסך נותק. נסה להקליט שוב.", "The screen capture connection was interrupted. Try recording again.")
            case -3821:
                return tr("המערכת עצרה את לכידת המסך.", "The system stopped the screen capture.")
            case -3817:
                return tr("לכידת המסך נעצרה.", "Screen sharing was stopped.")
            case -3814, -3813, -3815:
                return tr("מסך ההקלטה אינו זמין", "The selected display is unavailable")
            default: break
            }
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError {
            return tr("אין מספיק מקום פנוי בדיסק.", "There is not enough free disk space.")
        }
        if ns.domain == AVFoundationErrorDomain, ns.code == AVError.diskFull.rawValue {
            return tr("אין מספיק מקום פנוי בדיסק.", "There is not enough free disk space.")
        }
        return error.localizedDescription
    }

    /// Called on the main actor when ScreenCaptureKit or the screen writer fails mid-recording.
    private func handleCaptureFailure(_ error: Error) {
        guard isRecording || transitioning else { return }
        let ns = error as NSError
        SafetyLog.write("capture failure: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
        let userStopped = ns.domain == SCStreamErrorDomain && ns.code == -3817
        if userStopped {
            showFlash(Self.friendlyMessage(for: error))
        } else {
            noteIssue(Self.friendlyMessage(for: error))
        }
        let diskFull = ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError
            || ns.domain == AVFoundationErrorDomain && ns.code == AVError.diskFull.rawValue
        if userStopped || diskFull || !isRecording {
            // Save what was captured instead of leaving a half-dead recording running.
            stopRequested = true
            if isRecording, !transitioning { Task { await stop() } }
        } else if transitioning {
            pendingFailure = error
        } else {
            Task { await recover(from: error) }
        }
    }

    /// One of the files or the screen stream died, but the recording did not: close this part (everything in it is
    /// kept) and go on in a new one. The engine joins the parts. Gives up, and saves, after five times in ten minutes.
    private func recover(from error: Error) async {
        guard isRecording, !isPaused, !transitioning else { return }
        recoveries = recoveries.filter { Date().timeIntervalSince($0) < 600 } + [Date()]
        guard recoveries.count <= 5 else { return await stop() }
        transitioning = true
        captureWarning = tr("תקלה בלכידה. ממשיך את ההקלטה בחלק חדש...", "A capture problem. Continuing in a new part...")
        _ = await closeSegment()
        pendingFailure = nil
        var reopened = false
        for attempt in 1...4 where !reopened && !stopRequested {
            do {
                try await startSegment()
                reopened = true
            } catch {
                SafetyLog.write("reopening failed (\(attempt)): \(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        captureWarning = nil
        transitioning = false
        saveCheckpoint()
        SafetyLog.write(reopened ? "recording continues in part \(segIndex)" : "could not continue, saving")
        if !reopened || stopRequested { await stop() }
        else if let failure = pendingFailure { await recover(from: failure) }
    }

    /// A camera or microphone stopped delivering (or came back). It is reopened in the background meanwhile.
    private func sourceStalled(_ source: String, _ stalled: Bool) {
        guard isRecording else { return }
        if stalled {
            stalledSources.insert(source)
            captureIssues.append(source == "camera"
                ? tr("המצלמה הפסיקה לשלוח תמונה לזמן מה", "The camera stopped sending a picture for a while")
                : tr("המיקרופון הפסיק לשלוח קול לזמן מה", "The microphone stopped sending sound for a while"))
        } else {
            stalledSources.remove(source)
        }
        updateStallWarning()
    }

    private func updateStallWarning() {
        if stalledSources.contains("mic") {
            captureWarning = tr("אין קול מהמיקרופון! מנסה לחבר אותו מחדש", "No sound from the microphone! Reconnecting")
        } else if stalledSources.contains("camera") {
            captureWarning = tr("אין תמונה מהמצלמה. מנסה לחבר אותה מחדש", "No picture from the camera. Reconnecting")
        } else {
            captureWarning = nil
        }
    }

    /// Records a problem once; repeats of the same text are ignored.
    private func noteIssue(_ message: String) {
        guard !message.isEmpty, reportedIssues.insert(message).inserted else { return }
        captureIssues.append(message)
        showFlash(message)
    }

    func pause() async {
        guard isRecording, !isPaused, !transitioning else { return }
        transitioning = true
        isPaused = true
        prompterRunning = false
        status = tr("מושהה", "Paused")
        let errors = await closeSegment()
        noteCaptureIssues(errors)
        pendingFailure = nil
        transitioning = false
        saveCheckpoint()
        if stopRequested { await stop() }
    }

    func resume() async {
        guard isRecording, isPaused, !transitioning else { return }
        transitioning = true
        do {
            try await startSegment()
            isPaused = false
            prompterRunning = !script.isEmpty
            status = tr("מקליט", "Recording")
        } catch {
            showFlash(tr("לא ניתן להמשיך: ", "Could not resume: ") + Self.friendlyMessage(for: error))
        }
        transitioning = false
        if stopRequested { await stop() }
        else if let failure = pendingFailure { pendingFailure = nil; await recover(from: failure) }
    }

    func togglePause() async {
        if isPaused { await resume() } else { await pause() }
    }

    func stop() async {
        guard isRecording else {
            // Stop during the countdown or while sources open cancels the start.
            if transitioning { stopRequested = true }
            return
        }
        if transitioning {
            stopRequested = true
            return
        }
        transitioning = true
        stopRequested = false
        status = tr("שומר", "Saving")
        showFlash(tr("עוצר ושומר...", "Stopping and saving..."))
        SafetyLog.write("stop requested")
        timer?.invalidate()
        timer = nil
        prompterRunning = false
        if !isPaused {
            let errors = await closeSegment()
            noteCaptureIssues(errors)
        }
        hud.hide()
        bubble.hide()

        var saved: URL?
        if let directory = sessionDir {
            do {
                try finalizeFiles(in: directory)
                if Self.hasMedia(in: directory) {
                    try writeMetadata(to: directory)
                    RecordingCheckpoint.remove(from: directory)
                    saved = directory
                } else {
                    try? FileManager.default.removeItem(at: directory)
                }
            } catch {
                noteIssue(Self.friendlyMessage(for: error))
                if Self.hasMedia(in: directory) { saved = directory }
            }
        }
        sessionDir = nil
        sources = nil
        timeline = nil
        isRecording = false
        isPaused = false
        stopRequested = false
        transitioning = false
        captureWarning = nil
        MainThreadWatch.shared.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        stopPreviewIfIdle()
        mic?.resumeAfterRecording(deviceID: micID)
        if saved == nil {
            let reason = captureIssues.first ?? tr("לא נקלט מדיה", "Nothing was captured")
            status = tr("ההקלטה נכשלה: ", "Recording failed: ") + reason
        } else if let issue = captureIssues.first {
            status = tr("נשמר, אך הייתה בעיה: ", "Saved, but there was a problem: ") + issue
        } else {
            status = tr("נשמר. ההקלטה מחכה בעורך", "Saved. Your recording is in the editor")
        }
        NSApp.activate(ignoringOtherApps: true)
        showMainWindow()
        if let saved {
            ProjectStore.shared.assignNewSession(saved)
            lastSessionURL = saved
        }
    }

    private static func hasMedia(in directory: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.contains { name in
            let url = directory.appendingPathComponent(name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return (name.hasSuffix(".mov") || name.hasSuffix(".wav")) && size > 0
        }
    }

    func addMarker(_ type: String) {
        guard isRecording else { return }
        markers.append(Marker(type: type, time: currentElapsed))
        saveCheckpoint()
        showFlash(type == "cut_prev" ? tr("סומן: המשפט האחרון יימחק", "Marked: last sentence will be cut")
                                     : tr("סימנייה נוספה", "Bookmark added"))
    }

    func showFlash(_ text: String) {
        flashTask?.cancel()
        flash = text
        flashTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { self?.flash = nil }
        }
    }

    private var currentElapsed: TimeInterval {
        accumulated + (timeline?.duration ?? 0)
    }

    private func tick() {
        // The clock shows whole seconds: publishing it five times a second re-rendered every window for nothing.
        let now = currentElapsed
#if SOAK
        if SoakFaults.oldBehaviour { elapsed = now }
#endif
        if Int(now) != Int(elapsed) { elapsed = now }
        if let lastMicBuffer, DispatchTime.now().uptimeNanoseconds - lastMicBuffer > 600_000_000 {
            isCapturingMicAudio = false
            self.lastMicBuffer = nil
            mic?.resetLevel()
        }
        if prompterRunning && showPrompter { prompterScroll.offset += CGFloat(prompterSpeed) * 4 }
        tickCount += 1
        if tickCount % 25 == 0, !isPaused { checkDiskSpace() }
        if tickCount % 50 == 0, !isPaused { saveCheckpoint() }
        // Every track waits for the first frame of the main source. If it never comes, nothing is being recorded.
        if !isPaused, !transitioning, let timeline, timeline.duration == nil,
           DispatchTime.now().uptimeNanoseconds - segmentOpenedAt > 8_000_000_000 {
            handleCaptureFailure(captureError(tr("לא מגיעה תמונה להקלטה", "No picture is arriving to record")))
        }
    }

    /// A full disk corrupts the movie being written (its index is written last), so stop and save while there is room.
    private func checkDiskSpace() {
        guard let directory = sessionDir,
              let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                    .volumeAvailableCapacityKey])
        else { return }
        var free = Int64.max
        if let important = values.volumeAvailableCapacityForImportantUsage { free = min(free, important) }
        if let plain = values.volumeAvailableCapacity { free = min(free, Int64(plain)) }
        if free < 300_000_000 {
            noteIssue(tr("הדיסק כמעט מלא. ההקלטה נעצרה ונשמרה.", "The disk is almost full. Recording was stopped and saved."))
            Task { await stop() }
        } else if free < 2_000_000_000, !warnedLowDisk {
            warnedLowDisk = true
            showFlash(tr("מעט מקום פנוי בדיסק", "Low free disk space"))
        }
    }

    /// Quit while recording: stop and write the movie index before the process goes away.
    func finalizeForQuit() async {
        if transitioning {
            stopRequested = true
            for _ in 0..<150 where transitioning { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        if isRecording { await stop() }
    }

    private func updateBubble() {
        guard isRecording, sources?.cameraID != nil, activeLayout != "screen" else {
            bubble.hide()
            return
        }
        let preset = selectedPreset.layout == activeLayout ? selectedPreset :
            TemplatePreset.builtIn.first { $0.layout == activeLayout } ?? selectedPreset
        bubble.mic = mic
        bubble.show(pipeline: cameraPipeline, shape: preset.camShape)
    }

    func showMainWindow() {
        mainWindow()?.makeKeyAndOrderFront(nil)
    }

    private func mainWindow() -> NSWindow? {
        NSApp.windows.first { $0.title == "StudioRec" || $0.identifier?.rawValue.contains("main") == true }
    }

    private func makeSessionDir() throws -> URL {
        let formatter = DateFormatter()
        // Fixed locale and calendar: a Buddhist/Hebrew/Japanese system calendar must not change folder names.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let base = formatter.string(from: Date())
        let files = FileManager.default
        try files.createDirectory(at: Self.rootDir, withIntermediateDirectories: true)
        let free = try? Self.rootDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        if let free, free < 500_000_000 {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        var directory = Self.rootDir.appendingPathComponent(base, isDirectory: true)
        var suffix = 2
        while files.fileExists(atPath: directory.path) {
            directory = Self.rootDir.appendingPathComponent("\(base)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func startSegment() async throws {
        guard let directory = sessionDir, var sources else { return }
        let index = segIndex + 1
        let number = String(format: "%03d", index)
        let screenURL = directory.appendingPathComponent("screen_\(number).mov")
        let cameraURL = directory.appendingPathComponent("camera_\(number).mov")
        let micURL = directory.appendingPathComponent("mic_\(number).wav")

        // A camera that will not open (busy, unplugged, refused) costs the camera track, not the whole recording.
        if let cameraID = sources.cameraID {
            do {
                try await cameraPipeline.prepareForRecording(deviceID: cameraID)
            } catch {
                guard sources.capturesScreen || sources.hasMic else { throw error }
                noteIssue(tr("המצלמה לא נפתחה (\(Self.friendlyMessage(for: error))). ההקלטה נמשכת בלי מצלמה.",
                             "The camera could not be opened (\(Self.friendlyMessage(for: error))). Recording without it."))
                sources.cameraID = nil
                self.sources = sources
            }
        }
        let primary: CaptureTimeline.Source = sources.capturesScreen ? .screen :
            (sources.cameraID != nil ? .camera : .mic)
        let timeline = CaptureTimeline(primary: primary)
        self.timeline = timeline

        do {
#if SOAK
            let filter: SCContentFilter? = nil
#else
            let filter = sources.capturesScreen ? try await screenFilter(for: sources) : nil
#endif
            if sources.hasMic {
                microphone = try await startMicrophone(deviceID: sources.micID, url: micURL, timeline: timeline)
            }
            if sources.cameraID != nil {
                try await cameraPipeline.startRecording(to: cameraURL, timeline: timeline)
                cameraRecording = true
            }
#if SOAK
            let fake = try SoakScreenSegment(url: screenURL, timeline: timeline) { [weak self] in self?.handleCaptureFailure($0) }
            screen = fake
            try await fake.start()
#endif
            if let filter {
                let screen = try ScreenCaptureSegment(filter: filter, url: screenURL, systemAudio: sources.systemAudio,
                                                      timeline: timeline) { [weak self] error in
                    self?.handleCaptureFailure(error)
                }
                self.screen = screen
                let handle = Unchecked(value: screen)
                do {
                    try await withTimeout(seconds: 15) { try await handle.value.start() }
                } catch {
                    // A start that completes after we gave up must shut itself down again.
                    screen.abandon()
                    throw error
                }
            }
            segIndex = index
            segmentOpenedAt = DispatchTime.now().uptimeNanoseconds
            armEmergencyStop(timeline)
        } catch {
            _ = await closeSegment(countDuration: false)
            for url in [screenURL, cameraURL, micURL] { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    /// Lets a quit request close the files even when this (main) thread no longer answers.
    private func armEmergencyStop(_ timeline: CaptureTimeline) {
        let screen = Unchecked(value: screen)
        let microphone = microphone
        let closeCamera = cameraRecording ? cameraPipeline.closeRecording : nil
        let micQueue = micQueue
        EmergencyStop.shared.arm {
            timeline.close()
            async let screenDone = finishing("screen", within: 20) { await screen.value?.finish() }
            async let cameraDone = finishing("camera", within: 20) { await closeCamera?() ?? nil }
            async let micDone = finishing("microphone", within: 10) {
                await withCheckedContinuation { continuation in
                    micQueue.async { continuation.resume(returning: microphone?.finishRecording()) }
                }
            }
            _ = await (screenDone, cameraDone, micDone)
        }
    }

    private func saveCheckpoint() {
        guard isRecording, let sessionDir else { return }
        RecordingCheckpoint.save(metadata(), in: sessionDir)
    }

    private func startMicrophone(deviceID: String, url: URL,
                                 timeline: CaptureTimeline) async throws -> MicrophoneCapture {
        try await withCheckedThrowingContinuation { continuation in
            micQueue.async { [weak self, micQueue] in
                continuation.resume(with: Result {
                    let capture = try MicrophoneCapture(deviceID: deviceID, queue: micQueue, url: url, timeline: timeline) {
                        [weak self] db in
                        guard let self, self.timeline === timeline, timeline.endTime == nil else { return }
                        self.lastMicBuffer = DispatchTime.now().uptimeNanoseconds
                        if !self.isCapturingMicAudio { self.isCapturingMicAudio = true }
                        self.mic?.pushExternalLevel(db: db)
                    }
                    capture.onStall = { [weak self] stalled in self?.sourceStalled("mic", stalled) }
                    capture.onFailure = { [weak self] error in self?.handleCaptureFailure(error) }
                    try capture.start()
                    return capture
                })
            }
        }
    }

    private func closeSegment(countDuration: Bool = true) async -> [Error?] {
        EmergencyStop.shared.disarm()
        stalledSources = []
        timeline?.close()
        if countDuration { accumulated = currentElapsed }
        self.timeline = nil
        elapsed = accumulated
        isCapturingMicAudio = false
        lastMicBuffer = nil
        mic?.resetLevel()

        let screen = screen
        let microphone = microphone
        let cameraRecording = cameraRecording
        self.screen = nil
        self.microphone = nil
        self.cameraRecording = false
        let screenHandle = Unchecked(value: screen)
        async let screenError = finishing("screen", within: 60) { await screenHandle.value?.finish() }
        async let cameraError = cameraRecording ? cameraPipeline.finishRecording() : nil
        async let micError = finishMicrophone(microphone)
        return await [screenError, cameraError, micError]
    }

    private func finishMicrophone(_ microphone: MicrophoneCapture?) async -> Error? {
        guard let microphone else { return nil }
        let micQueue = micQueue
        return await finishing("microphone", within: 20) {
            await withCheckedContinuation { continuation in
                micQueue.async { continuation.resume(returning: microphone.finishRecording()) }
            }
        }
    }

    private func noteCaptureIssues(_ errors: [Error?]) {
        for error in errors.compactMap({ $0 }) { noteIssue(Self.friendlyMessage(for: error)) }
    }

    private static func isCaptureWindow(_ window: SCWindow) -> Bool {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return window.isOnScreen && window.windowLayer == 0 && window.owningApplication?.processID != ownPID
            && window.frame.width >= 120 && window.frame.height >= 80
            && window.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func screenFilter(for sources: RecordingSources) async throws -> SCContentFilter {
        let content = try await Self.shareableContent()
        if let id = sources.windowID {
            guard let window = content.windows.first(where: { String($0.windowID) == id && Self.isCaptureWindow($0) }) else {
                throw captureError(tr("חלון ההקלטה אינו זמין", "The selected window is unavailable"))
            }
            return SCContentFilter(desktopIndependentWindow: window)
        }
        guard let display = content.displays.first(where: { String($0.displayID) == sources.displayID })
                ?? (sources.displayID == "" ? content.displays.first : nil) else {
            throw captureError(tr("מסך ההקלטה אינו זמין", "The selected display is unavailable"))
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == ownPID }
        return SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
    }

    private func finalizeFiles(in directory: URL) throws {
        guard segIndex == 1 else { return }
        let files = FileManager.default
        for (kind, ext) in [("screen", "mov"), ("camera", "mov"), ("mic", "wav")] {
            let source = directory.appendingPathComponent("\(kind)_001.\(ext)")
            if files.fileExists(atPath: source.path) {
                try files.moveItem(at: source, to: directory.appendingPathComponent("\(kind).\(ext)"))
            }
        }
    }

    private func metadata() -> SessionMeta {
        let iso = ISO8601DateFormatter()
        return SessionMeta(
            startedAt: startedAt.map { iso.string(from: $0) }, stoppedAt: iso.string(from: Date()),
            segments: segIndex, duration: currentElapsed, markers: markers, sceneChanges: sceneChanges,
            backgroundAppliedLive: liveBackground.mode != .none, initialLayout: initialPreset.layout,
            initialTheme: initialPreset.stageTheme, initialCamShape: initialPreset.camShape
        )
    }

    private func writeMetadata(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(metadata()).write(to: directory.appendingPathComponent("session.json"), options: .atomic)
    }
}

private struct RecordingSources {
    var cameraID: String?
    let micID: String
    let hasMic: Bool
    let displayID: String?
    let windowID: String?
    let systemAudio: Bool

    var capturesScreen: Bool { displayID != nil || windowID != nil }
}

func captureDevice(id: String, mediaType: AVMediaType) -> AVCaptureDevice? {
    id.isEmpty ? AVCaptureDevice.default(for: mediaType) : AVCaptureDevice(uniqueID: id)
}

func captureError(_ message: String) -> NSError {
    NSError(domain: "StudioRec.Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func hostTime(of sample: CMSampleBuffer, from clock: CMClock?) -> CMTime {
    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
    guard pts.isNumeric, let clock else { return pts }
    return CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
}

/// Starts all tracks on the primary source's first sample and stops them on one host-clock boundary.
final class CaptureTimeline: @unchecked Sendable {
    enum Source { case screen, camera, mic }

    private let primary: Source
    private let lock = NSLock()
    private var first: CMTime?
    private var end: CMTime?

    init(primary: Source) { self.primary = primary }

    func origin(for source: Source, at pts: CMTime) -> CMTime? {
        lock.lock()
        defer { lock.unlock() }
        guard pts.isNumeric, end.map({ pts < $0 }) ?? true else { return nil }
        if first == nil, end == nil, source == primary { first = pts }
        return first
    }

    var endTime: CMTime? {
        lock.lock()
        defer { lock.unlock() }
        return end
    }

    var duration: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let first else { return nil }
        return max(0, ((end ?? CMClockGetTime(CMClockGetHostTimeClock())) - first).seconds)
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if end == nil { end = CMClockGetTime(CMClockGetHostTimeClock()) }
    }
}

func videoSettings(codec: AVVideoCodecType, width: Int, height: Int, bitRate: Int) -> [String: Any] {
    [
        AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: bitRate, AVVideoAllowFrameReorderingKey: false
        ]
    ]
}

func videoPixelAttributes(width: Int, height: Int) -> [String: Any] {
    [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true
    ]
}

/// Mutated on a source's serial queue until preparation for finalization is complete.
final class CaptureMovieWriter {
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pool: CVPixelBufferPool
    private let audio: AVAssetWriterInput?
    private var start: CMTime?
    private var lastVideoPTS: CMTime?
    private var lastAudioPTS: CMTime?
    private var lastFrame: CVPixelBuffer?
    private var videoFormat: CMVideoFormatDescription?
    private var finishError: Error?

    init(url: URL, width: Int, height: Int, codec: AVVideoCodecType, bitRate: Int, systemAudio: Bool) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings(
            codec: codec, width: width, height: height, bitRate: bitRate
        ))
        video.expectsMediaDataInRealTime = true
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, videoPixelAttributes(width: width, height: height) as CFDictionary,
                                      &pool) == kCVReturnSuccess, let pool else {
            throw captureError("Cannot allocate recording buffers")
        }
        self.pool = pool
        guard writer.canAdd(video) else { throw captureError("Cannot add the video encoder") }
        writer.add(video)

        if systemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw captureError("Cannot add the system audio encoder") }
            writer.add(input)
            audio = input
        } else {
            audio = nil
        }

        // Fragmented output writes the index every few seconds, so a crash, force-quit or power loss leaves a
        // playable movie (missing at most the last fragment) instead of a file with no index.
        writer.movieFragmentInterval = CMTime(seconds: 4, preferredTimescale: 1)
        guard writer.startWriting() else { throw writer.error ?? captureError("Cannot start writing the movie") }
    }

    deinit {
        // cancelWriting deletes the file, so it is only for a movie that never received a frame.
        if writer.status == .writing, lastVideoPTS == nil { writer.cancelWriting() }
    }

    func appendVideo(at pts: CMTime, origin: CMTime, duration: CMTime = CMTime(value: 1, timescale: 30),
                     makeFrame: (CVPixelBufferPool) -> CVPixelBuffer?) throws {
        guard pts >= origin, lastVideoPTS.map({ pts > $0 }) ?? true else { return }
        guard writer.status == .writing else { throw writer.error ?? captureError("Movie writer stopped") }
        guard video.isReadyForMoreMediaData else { return }
        if start == nil {
            writer.startSession(atSourceTime: origin)
            start = origin
        }
        guard let frame = makeFrame(pool) else { return }
        let matchesFormat = videoFormat.map { CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: frame) } ?? false
        if !matchesFormat {
            let result = CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: frame,
                                                                    formatDescriptionOut: &videoFormat)
            guard result == noErr else { throw captureError("Cannot describe a video frame") }
        }
        guard let videoFormat else { throw captureError("No video frame format") }
        let sampleDuration = duration.isNumeric && duration > .zero ? duration : CMTime(value: 1, timescale: 30)
        // The first camera frame can arrive a fraction of a frame after the screen clock starts.
        let presentationTime = lastVideoPTS == nil ? origin : pts
        var timing = CMSampleTimingInfo(duration: sampleDuration, presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: frame, formatDescription: videoFormat, sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample, video.append(sample) else {
            throw writer.error ?? captureError("Cannot write a video frame")
        }
        lastVideoPTS = presentationTime
        lastFrame = frame
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard let start, let audio, pts.isNumeric, pts >= start,
              lastAudioPTS.map({ pts > $0 }) ?? true else { return }
        guard writer.status == .writing else { throw writer.error ?? captureError("Movie writer stopped") }
        guard audio.isReadyForMoreMediaData else { return }
        guard audio.append(sample) else { throw writer.error ?? captureError("Cannot write system audio") }
        lastAudioPTS = pts
    }

    func repeatFrame(at pts: CMTime) throws {
        guard let lastVideoPTS, let lastFrame, let start, pts - lastVideoPTS >= CMTime(value: 1, timescale: 30) else { return }
        try appendVideo(at: pts, origin: start) { _ in lastFrame }
    }

    func prepareToFinish(at end: CMTime?) {
        if writer.status != .writing {
            finishError = writer.error ?? captureError("Movie writer stopped")
        } else if lastVideoPTS == nil {
            writer.cancelWriting()
            finishError = captureError(tr("לא התקבלו תמונות וידאו", "No video frames were captured"))
        } else {
            do {
                if let end, let start, end > start {
                    try repeatFrame(at: end - CMTime(value: 1, timescale: 30))
                    if audio != nil, lastAudioPTS == nil {
                        try appendAudio(Self.silentAudio(at: start, before: end))
                    }
                    guard writer.status == .writing else { throw writer.error ?? captureError("Movie writer stopped") }
                    writer.endSession(atSourceTime: end)
                }
                guard writer.status == .writing else { throw writer.error ?? captureError("Movie writer stopped") }
            } catch {
                // Report it, but still close the movie: cancelling would delete hours of good footage.
                finishError = error
            }
            if writer.status == .writing {
                video.markAsFinished()
                audio?.markAsFinished()
            }
        }
        lastFrame = nil
    }

    // A quiet system-audio segment still needs an AAC track for the segment concatenator.
    private static func silentAudio(at start: CMTime, before end: CMTime) throws -> CMSampleBuffer {
        let frames = max(1, Int(min(1024, (end - start).seconds * 48_000)))
        let bytes = frames * 2 * MemoryLayout<Float>.stride
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   channels: 2, interleaved: true)!
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == noErr,
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format.formatDescription,
                sampleCount: frames, presentationTimeStamp: start, packetDescriptions: nil, sampleBufferOut: &sample
              ) == noErr, let sample else {
            throw captureError("Could not create the silent system audio track")
        }
        return sample
    }

    func finish() async -> Error? {
        // A file that received frames is never deleted here, whatever went wrong: it is written in fragments, so
        // everything up to the last few seconds plays even when the movie could not be closed properly.
        guard lastVideoPTS != nil else {
            try? FileManager.default.removeItem(at: writer.outputURL)
            return finishError ?? writer.error ?? captureError("Movie writer stopped")
        }
        // finishWriting on a writer that is not writing raises an Objective-C exception.
        guard writer.status == .writing else {
            return finishError ?? writer.error ?? captureError("Movie writer stopped")
        }
        await writer.finishWriting()
        if writer.status == .completed { return finishError }
        return writer.error ?? captureError("Could not finish writing the movie")
    }
}

protocol ScreenSegment: AnyObject {
    func start() async throws
    func finish() async -> Error?
    func abandon()
}

private final class ScreenCaptureSegment: NSObject, ScreenSegment, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "studiorec.screen.capture", qos: .userInitiated)
    private let timeline: CaptureTimeline
    private let movie: CaptureMovieWriter
    private let reportError: @MainActor (Error) -> Void
    private var stream: SCStream?
    private var writeError: Error?
    private var lastRepeatTime: CMTime?
    private let flagLock = NSLock()
    private var started = false
    private var abandoned = false
    private var finished = false
    private var streamEnded = false

    init(filter: SCContentFilter, url: URL, systemAudio: Bool, timeline: CaptureTimeline,
         reportError: @escaping @MainActor (Error) -> Void) throws {
        self.timeline = timeline
        self.reportError = reportError
        let info = SCShareableContent.info(for: filter)
        let pixelWidth = info.contentRect.width * CGFloat(info.pointPixelScale)
        let pixelHeight = info.contentRect.height * CGFloat(info.pointPixelScale)
        guard pixelWidth >= 2, pixelHeight >= 2 else { throw captureError("The capture target has no visible area") }
        let scale = min(1, 7680 / pixelWidth, 4320 / pixelHeight)
        let width = max(2, Int(pixelWidth * scale) & ~1)
        let height = max(2, Int(pixelHeight * scale) & ~1)
        let bitRate = min(45_000_000, max(12_000_000, width * height * 5))
        movie = try CaptureMovieWriter(url: url, width: width, height: height, codec: .hevc,
                                       bitRate: bitRate, systemAudio: systemAudio)
        super.init()

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 5
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.capturesAudio = systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        self.stream = stream
    }

    func start() async throws {
        guard let stream else { return }
        try await stream.startCapture()
        let late = markStarted()
        // The caller gave up waiting (timeout); nobody will stop this stream, so do it here.
        if late { _ = await Self.stop(stream) }
    }

    /// Marks a start that is no longer awaited, so it stops itself if it ever completes.
    func abandon() {
        flagLock.lock()
        abandoned = true
        flagLock.unlock()
    }

    private func markStarted() -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        started = true
        return abandoned
    }

    private var hasStarted: Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return started
    }

    func finish() async -> Error? {
        var stopError: Error?
        if hasStarted, let stream {
            stopError = await Self.stop(stream)
        }
        stream = nil
        let (failure, ended) = await withCheckedContinuation { (continuation: CheckedContinuation<(Error?, Bool), Never>) in
            queue.async { [self] in
                finished = true
                movie.prepareToFinish(at: timeline.endTime)
                continuation.resume(returning: (writeError, self.streamEnded))
            }
        }
        let writerError = await movie.finish()
        // Stopping a stream that already ended is expected and not worth reporting.
        return failure ?? writerError ?? (ended ? nil : stopError)
    }

    /// stopCapture can hang when the stream died underneath us; never block finalising on it.
    private static func stop(_ stream: SCStream) async -> Error? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
            let once = OnceFlag()
            Task {
                let error: Error?
                do {
                    try await stream.stopCapture()
                    error = nil
                } catch let failure {
                    error = failure
                }
                if once.claim() { continuation.resume(returning: error) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard !finished, writeError == nil, sampleBuffer.isValid else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric, timeline.endTime.map({ pts < $0 }) ?? true else { return }
        do {
            switch type {
            case .screen:
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]]
                let rawStatus = attachments?.first?[.status] as? Int
                let status = rawStatus.flatMap(SCFrameStatus.init(rawValue:))
                if status == .idle {
                    if lastRepeatTime.map({ (pts - $0).seconds >= 1 }) ?? true {
                        try movie.repeatFrame(at: pts)
                        lastRepeatTime = pts
                    }
                    return
                }
                guard status == .complete || status == .started || status == nil,
                      let frame = CMSampleBufferGetImageBuffer(sampleBuffer),
                      let origin = timeline.origin(for: .screen, at: pts) else { return }
                try movie.appendVideo(at: pts, origin: origin) { _ in frame }
                lastRepeatTime = pts
            case .audio:
                if CMSampleBufferDataIsReady(sampleBuffer) { try movie.appendAudio(sampleBuffer) }
            default:  // newer SDKs add .microphone; we capture the mic separately
                break
            }
        } catch {
            writeError = error
            DispatchQueue.main.async { [reportError] in reportError(error) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [self] in
            streamEnded = true
            guard !finished else { return }
            let nsError = error as NSError
            // The user pressing "Stop sharing" in the menu bar is a normal end, not a write failure.
            if !(nsError.domain == SCStreamErrorDomain && nsError.code == -3817), writeError == nil {
                writeError = error
            }
            DispatchQueue.main.async { [reportError] in reportError(error) }
        }
    }
}

/// Lets exactly one of two racing completions resume a continuation.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Wraps a value that is only touched from one place at a time but is not declared Sendable by its framework.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
}

/// Gives up on `operation` after `seconds`. The abandoned operation is not cancelled (system calls here do not
/// honour cancellation), but whoever awaits this is released instead of hanging forever.
func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        let once = OnceFlag()
        Task {
            do {
                let value = try await operation()
                if once.claim() { continuation.resume(returning: value) }
            } catch {
                if once.claim() { continuation.resume(throwing: error) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            if once.claim() {
                continuation.resume(throwing: captureError(tr("המערכת לא הגיבה בזמן. נסה שוב.",
                                                              "The system did not respond in time. Try again.")))
            }
        }
    }
}

/// Removes its notification observers when released.
final class ObserverBag: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(NotificationCenter, NSObjectProtocol)] = []

    func add(_ center: NotificationCenter, _ token: NSObjectProtocol) {
        lock.lock()
        entries.append((center, token))
        lock.unlock()
    }

    deinit {
        for (center, token) in entries { center.removeObserver(token) }
    }
}

/// App-level lifecycle: quitting while recording must finish the movie files, and quitting must not leave
/// engine child processes (ffmpeg, whisper, AI CLIs) running.
@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    static weak var recorder: Recorder?
    static weak var engine: EngineRunner?
    private var signalSources: [DispatchSourceSignal] = []
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `kill <pid>` / launchd stop requests go through the normal quit path so a recording is saved first.
        for sig in [SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            // Not on the main queue: a frozen window must not be able to ignore a quit request.
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            source.setEventHandler { Self.quitFromAnyState() }
            source.resume()
            signalSources.append(source)
        }
        // Snapshot runs render windows while the app is in the background; they must not lose their preview.
        // STUDIOREC_NO_IDLE_PAUSE=1 keeps capture running in the background (measurements, soak tests).
        let env = ProcessInfo.processInfo.environment
        guard env["STUDIOREC_SNAPSHOT_DIR"] == nil, env["STUDIOREC_NO_IDLE_PAUSE"] == nil,
              env["SOAK_ROOT"] == nil, env["SOAK_SECONDS"] == nil else { return }
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                     NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluateIdle() }
            }
        }
        // An app that is opened without coming to the front never receives a "resigned active" notification.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated { self?.evaluateIdle() }
        }
    }

    private var idleTimer: DispatchWorkItem?
    private static let inactiveGraceSeconds = 60.0

    /// Frontmost: capture runs. Not visible at all: released at once. Visible behind another app: released after
    /// a grace period, so glancing at another window does not blank the preview.
    private func evaluateIdle() {
        guard let recorder = Self.recorder else { return }
        if NSApp.isActive {
            idleTimer?.cancel()
            idleTimer = nil
            recorder.resumeIdleCapture()
            return
        }
        let visible = !NSApp.isHidden && NSApp.windows.contains {
            $0.styleMask.contains(.titled) && $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
        }
        guard visible else {
            idleTimer?.cancel()
            idleTimer = nil
            recorder.pauseIdleCapture()
            return
        }
        // Occlusion notifications keep arriving while the window is partly covered: an armed timer must not be
        // pushed back by them, or the grace period never ends.
        guard idleTimer == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.idleTimer = nil
                if !NSApp.isActive { Self.recorder?.pauseIdleCapture() }
            }
        }
        idleTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.inactiveGraceSeconds, execute: item)
    }

    /// The normal quit, or, when the main thread does not answer for five seconds, closing the files without it.
    nonisolated private static func quitFromAnyState() {
        let answered = OnceFlag()
        DispatchQueue.main.async {
            guard answered.claim() else { return }
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 5) {
            guard answered.claim() else { return }
            Task.detached {
                SafetyLog.write("frozen while quitting: closing the recording without the main thread")
                await EmergencyStop.shared.run()
                SafetyLog.write("recording closed")
                SafetyLog.flush()
                exit(0)
            }
        }
    }

    /// The window is hidden during a recording, and the floating panels count as visible windows, so without this a
    /// click on the Dock icon would do nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard let recorder = Self.recorder, recorder.isRecording else { return true }
        recorder.showMainWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        NSLog("StudioRec: quit requested (recording: %@)", Self.recorder?.isRecording == true ? "yes" : "no")
        guard let recorder = Self.recorder, recorder.isRecording || recorder.transitioning else {
            Self.engine?.shutdown()
            return .terminateNow
        }
        // Not `.terminateLater`: the finalisation is async work that must run on the normal run loop. Cancel this
        // quit, save the recording, then quit again (by then nothing is recording, so it goes straight through).
        if !terminating {
            terminating = true
            // Never let a stuck writer keep the app from quitting.
            // The files stay playable: they are written in fragments.
            DispatchQueue.global().asyncAfter(deadline: .now() + 75) {
                NSLog("StudioRec: finalisation timed out, quitting anyway")
                exit(0)
            }
            Task {
                await recorder.finalizeForQuit()
                NSLog("StudioRec: recording finalized, quitting")
                NSApp.terminate(nil)
            }
        }
        return .terminateCancel
    }
}
