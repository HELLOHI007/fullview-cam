import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import UniformTypeIdentifiers

// MARK: - Sample Buffer Delegate (Off-Main Queue)

private final class SampleBufferReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var frameCount: Int = 0
    private var windowStart: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var lastReportTime: CFAbsoluteTime = 0
    private var measuredFPS: Double = 0
    private let onStats: @Sendable (LiveFrameStats) -> Void
    private let onFrame: @Sendable (CVPixelBuffer) -> Void

    init(
        onStats: @escaping @Sendable (LiveFrameStats) -> Void,
        onFrame: @escaping @Sendable (CVPixelBuffer) -> Void
    ) {
        self.onStats = onStats
        self.onFrame = onFrame
    }

    func latestBuffer() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latestPixelBuffer
    }

    func reset() {
        lock.lock()
        latestPixelBuffer = nil
        frameCount = 0
        measuredFPS = 0
        windowStart = CFAbsoluteTimeGetCurrent()
        lastReportTime = 0
        lock.unlock()
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let now = CFAbsoluteTimeGetCurrent()

        var shouldReport = false
        var currentFPS: Double = 0

        lock.lock()
        latestPixelBuffer = pixelBuffer
        frameCount += 1
        let elapsed = now - windowStart
        if elapsed >= 0.5 {
            measuredFPS = Double(frameCount) / elapsed
            frameCount = 0
            windowStart = now
            shouldReport = true
        } else if now - lastReportTime >= 0.25 {
            shouldReport = true
        }
        if shouldReport {
            lastReportTime = now
            currentFPS = measuredFPS
        }
        lock.unlock()

        onFrame(pixelBuffer)

        if shouldReport {
            let stats = LiveFrameStats(
                width: width,
                height: height,
                fourCC: CameraFormatting.fourCCString(pixelFormat),
                measuredFPS: currentFPS,
                hasFrame: true
            )
            onStats(stats)
        }
    }
}

// MARK: - Camera Manager

@MainActor
final class CameraManager: ObservableObject {
    // Session exposed read-only for AVCaptureVideoPreviewLayer
    nonisolated let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.fullviewcam.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "com.fullviewcam.samples", qos: .userInteractive)
    private nonisolated(unsafe) let videoOutput = AVCaptureVideoDataOutput()
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var sampleReceiver: SampleBufferReceiver!
    private var stitcher: SensorMapStitcher!
    private var sweepTask: Task<Void, Never>?

    // Active AVFoundation references (mutated on sessionQueue only)
    private nonisolated(unsafe) var currentInput: AVCaptureDeviceInput?
    private nonisolated(unsafe) var currentDevice: AVCaptureDevice?
    private nonisolated(unsafe) var cachedFormats: [AVCaptureDevice.Format] = []

    // Published UI state
    @Published var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @Published var devices: [CameraDeviceInfo] = []
    @Published var selectedDeviceID: String?
    @Published var allFormats: [CameraFormatInfo] = []
    @Published var activeFormatInfo: CameraFormatInfo?
    @Published var liveStats = LiveFrameStats()
    @Published var effectState = CameraEffectState()
    @Published var isSessionRunning = false
    @Published var statusError: String?
    @Published var toastMessage: String?

    // View preferences
    @Published var isMirrored = false
    @Published var showSensorBorder = true
    @Published var showPixelLabels = true
    @Published var showGrid = false
    @Published var cropGuide: CropGuide = .none
    @Published var formatSortMode: FormatSortMode = .maxArea
    @Published var showAllPixelFormats = false
    @Published var autoHideHUD = false
    @Published var lockCenterStageOff = true
    @Published var showSensorMap = false
    @Published var sensorMap = SensorMapSnapshot()
    @Published var sensorMapExcludePeople = true {
        didSet {
            stitcher?.setExcludePeople(sensorMapExcludePeople)
        }
    }

    private var didOverrideCenterStageMode = false
    private var effectsTimer: Timer?
    private var toastTask: Task<Void, Never>?
    private var notificationTokens: [NSObjectProtocol] = []

    init() {
        let mapStitcher = SensorMapStitcher { [weak self] snap in
            Task { @MainActor [weak self] in
                self?.sensorMap = snap
            }
        }
        self.stitcher = mapStitcher
        sampleReceiver = SampleBufferReceiver(
            onStats: { [weak self] stats in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveStats = stats
                }
            },
            onFrame: { buffer in
                mapStitcher.ingestFrame(buffer)
            }
        )
        setupObservers()
        startEffectsPolling()
    }

    deinit {
        effectsTimer?.invalidate()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Computed Format Helpers

    var displayedFormats: [CameraFormatInfo] {
        var list = allFormats
        if !showAllPixelFormats {
            var bestByKey: [String: CameraFormatInfo] = [:]
            for fmt in list {
                if let existing = bestByKey[fmt.dedupKey] {
                    // Prefer uncompressed/native NV12 over MJPEG or higher-ranked FourCC
                    if formatPreferenceScore(fmt.fourCC) > formatPreferenceScore(existing.fourCC) {
                        bestByKey[fmt.dedupKey] = fmt
                    }
                } else {
                    bestByKey[fmt.dedupKey] = fmt
                }
            }
            list = Array(bestByKey.values)
        }

        switch formatSortMode {
        case .maxArea:
            list.sort { a, b in
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                if abs(a.maxFPS - b.maxFPS) > 0.1 { return a.maxFPS > b.maxFPS }
                return a.width > b.width
            }
        case .aspect:
            list.sort { a, b in
                if abs(a.aspectRatio - b.aspectRatio) > 0.01 { return a.aspectRatio < b.aspectRatio }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                return a.maxFPS > b.maxFPS
            }
        case .fps:
            list.sort { a, b in
                if abs(a.maxFPS - b.maxFPS) > 0.1 { return a.maxFPS > b.maxFPS }
                if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
                return a.width > b.width
            }
        }
        return list
    }

    var maxAreaFormat: CameraFormatInfo? {
        allFormats.max { a, b in
            if a.pixelArea != b.pixelArea { return a.pixelArea < b.pixelArea }
            if abs(a.maxFPS - b.maxFPS) > 0.1 { return a.maxFPS < b.maxFPS }
            return a.width < b.width
        }
    }

    /// Tallest aspect ratio format (lowest width/height) — often reveals vertical sensor pixels hidden by 16:9 crop!
    var tallestFormat: CameraFormatInfo? {
        guard let maxArea = maxAreaFormat else { return nil }
        // Only consider reasonably high-res formats (>= 30% of max area) so we don't highlight a tiny 176x144 thumbnail.
        let candidates = allFormats.filter { $0.pixelArea >= max(640 * 480, Int(Double(maxArea.pixelArea) * 0.25)) }
        let pool = candidates.isEmpty ? allFormats : candidates
        return pool.min { a, b in
            if abs(a.aspectRatio - b.aspectRatio) > 0.015 { return a.aspectRatio < b.aspectRatio }
            return a.pixelArea < b.pixelArea
        }
    }

    /// Widest aspect ratio format (highest width/height).
    var widestFormat: CameraFormatInfo? {
        guard let maxArea = maxAreaFormat else { return nil }
        let candidates = allFormats.filter { $0.pixelArea >= max(640 * 480, Int(Double(maxArea.pixelArea) * 0.25)) }
        let pool = candidates.isEmpty ? allFormats : candidates
        return pool.max { a, b in
            if abs(a.aspectRatio - b.aspectRatio) > 0.015 { return a.aspectRatio < b.aspectRatio }
            return a.pixelArea < b.pixelArea
        }
    }

    var distinctAspectRatios: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for fmt in allFormats.sorted(by: { $0.aspectRatio < $1.aspectRatio }) {
            if !seen.contains(fmt.aspectLabel) {
                seen.insert(fmt.aspectLabel)
                result.append(fmt.aspectLabel)
            }
        }
        return result
    }

    var isDeliveredDimensionMismatch: Bool {
        guard let active = activeFormatInfo, liveStats.hasFrame else { return false }
        return active.width != liveStats.width || active.height != liveStats.height
    }

    var hasOnlyCenterStageVirtualFormats: Bool {
        !allFormats.isEmpty && allFormats.allSatisfy { $0.supportsCenterStage }
    }

    var currentDeviceInfo: CameraDeviceInfo? {
        devices.first { $0.id == selectedDeviceID }
    }

    private func formatPreferenceScore(_ fourCC: String) -> Int {
        switch fourCC {
        case "420v": return 100
        case "420f": return 95
        case "x420", "xf20": return 90
        case "yuvs": return 80
        case "2vuy": return 75
        case "BGRA", "ARGB": return 70
        case "dmb1", "jpeg", "MJPG": return 40
        default: return 50
        }
    }

    // MARK: - Startup & Permissions

    func start() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        authorizationStatus = status

        switch status {
        case .authorized:
            if lockCenterStageOff {
                applyCenterStageAppLock(enabled: false, silent: true)
            }
            refreshDevices(autoStart: true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.authorizationStatus = granted ? .authorized : .denied
                    if granted {
                        if self.lockCenterStageOff {
                            self.applyCenterStageAppLock(enabled: false, silent: true)
                        }
                        self.refreshDevices(autoStart: true)
                    }
                }
            }
        case .denied, .restricted:
            break
        @unknown default:
            break
        }
    }

    func openCameraPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }

    func restoreSystemCameraControls() {
        if didOverrideCenterStageMode {
            AVCaptureDevice.centerStageControlMode = .user
            didOverrideCenterStageMode = false
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            Task { @MainActor [weak self] in
                self?.isSessionRunning = false
            }
        }
    }

    // MARK: - Device Discovery

    func refreshDevices(autoStart: Bool = false) {
        let discovered = discoverVideoDevices()
        let infos = discovered.map { CameraDeviceInfo(device: $0) }
        self.devices = infos

        if infos.isEmpty {
            self.selectedDeviceID = nil
            self.allFormats = []
            self.activeFormatInfo = nil
            self.statusError = "No webcam detected. Connect a camera and click Refresh."
            stopSession()
            return
        }

        self.statusError = nil
        if let currentID = selectedDeviceID, infos.contains(where: { $0.id == currentID }) {
            if autoStart && !isSessionRunning {
                selectDevice(id: currentID)
            }
        } else {
            // Prefer built-in or first external camera (skip Desk View as initial default if a regular camera exists)
            let preferred = infos.first(where: { !$0.isDeskView }) ?? infos[0]
            selectDevice(id: preferred.id)
        }
    }

    private func discoverVideoDevices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .external,
            .continuityCamera,
            .deskViewCamera
        ]
        // Filter unique just in case
        var seen = Set<AVCaptureDevice.DeviceType>()
        types = types.filter { seen.insert($0).inserted }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
    }

    func selectDevice(id: String) {
        selectedDeviceID = id
        liveStats = LiveFrameStats()
        statusError = nil
        sampleReceiver.reset()

        let receiver = self.sampleReceiver!
        let queue = self.sampleQueue

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let output = self.videoOutput
            let devices = self.discoverVideoDevicesOnQueue()
            guard let device = devices.first(where: { $0.uniqueID == id }) else {
                Task { @MainActor [weak self] in
                    self?.statusError = "Selected camera is no longer available."
                }
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                let formats = device.formats
                let formatInfos = formats.enumerated().map { CameraFormatInfo.make(from: $0.element, index: $0.offset) }

                // Choose the largest pixel area format automatically (breaking ties by highest FPS, then non-MJPEG)
                let bestInfo = formatInfos.max { a, b in
                    if a.pixelArea != b.pixelArea { return a.pixelArea < b.pixelArea }
                    if abs(a.maxFPS - b.maxFPS) > 0.1 { return a.maxFPS < b.maxFPS }
                    let scoreA = self.queueFormatScore(a.fourCC)
                    let scoreB = self.queueFormatScore(b.fourCC)
                    return scoreA < scoreB
                }

                self.session.beginConfiguration()

                // Remove old input
                if let oldInput = self.currentInput {
                    self.session.removeInput(oldInput)
                }

                guard self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    Task { @MainActor [weak self] in
                        self?.statusError = "Could not attach \(device.localizedName) to capture session."
                    }
                    return
                }
                self.session.addInput(input)
                self.currentInput = input
                self.currentDevice = device
                self.cachedFormats = formats

                // Attach video data output with nil videoSettings so raw dimensions pass through untouched
                if !self.session.outputs.contains(output) {
                    output.alwaysDiscardsLateVideoFrames = true
                    output.videoSettings = nil
                    output.setSampleBufferDelegate(receiver, queue: queue)
                    if self.session.canAddOutput(output) {
                        self.session.addOutput(output)
                    }
                }

                // Lock device and apply largest raw sensor format
                var appliedInfo: CameraFormatInfo?
                if let bestInfo, bestInfo.formatIndex < formats.count {
                    do {
                        try device.lockForConfiguration()
                        device.activeFormat = formats[bestInfo.formatIndex]
                        device.unlockForConfiguration()
                    } catch {
                        // Fall back to default format if locking fails
                    }
                }

                self.session.commitConfiguration()

                // Read back the actual active format
                let activeFmt = device.activeFormat
                if let idx = formats.firstIndex(of: activeFmt) {
                    appliedInfo = formatInfos[idx]
                } else {
                    appliedInfo = CameraFormatInfo.make(from: activeFmt, index: -1)
                }

                if !self.session.isRunning {
                    self.session.startRunning()
                }

                let running = self.session.isRunning
                let finalApplied = appliedInfo
                let effects = Self.readEffectState(for: device)

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.allFormats = formatInfos
                    self.activeFormatInfo = finalApplied
                    self.isSessionRunning = running
                    self.effectState = effects
                    self.statusError = nil
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.statusError = "Failed to open camera: \(error.localizedDescription)"
                }
            }
        }
    }

    private nonisolated func discoverVideoDevicesOnQueue() -> [AVCaptureDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices
    }

    private nonisolated func queueFormatScore(_ fourCC: String) -> Int {
        switch fourCC {
        case "420v": return 100
        case "420f": return 95
        case "x420", "xf20": return 90
        case "yuvs": return 80
        case "2vuy": return 75
        case "BGRA", "ARGB": return 70
        case "dmb1", "jpeg", "MJPG": return 40
        default: return 50
        }
    }

    // MARK: - Format Switching

    func selectFormat(_ formatInfo: CameraFormatInfo) {
        sampleReceiver.reset()
        liveStats = LiveFrameStats()

        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            guard formatInfo.formatIndex >= 0 && formatInfo.formatIndex < self.cachedFormats.count else { return }
            let target = self.cachedFormats[formatInfo.formatIndex]

            do {
                self.session.beginConfiguration()
                try device.lockForConfiguration()
                device.activeFormat = target
                device.unlockForConfiguration()
                self.session.commitConfiguration()

                let activeFmt = device.activeFormat
                let actualIdx = self.cachedFormats.firstIndex(of: activeFmt) ?? formatInfo.formatIndex
                let confirmed = CameraFormatInfo.make(from: activeFmt, index: actualIdx)
                let effects = Self.readEffectState(for: device)

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeFormatInfo = confirmed
                    self.effectState = effects
                    self.showToast("Switched to \(confirmed.resolutionLabel) (\(confirmed.aspectLabel))")
                }
            } catch {
                self.session.commitConfiguration()
                Task { @MainActor [weak self] in
                    self?.statusError = "Could not switch format: \(error.localizedDescription)"
                }
            }
        }
    }

    func selectMaxAreaFormat() {
        guard let maxFmt = maxAreaFormat else { return }
        if activeFormatInfo?.id == maxFmt.id {
            showToast("Already at max sensor resolution (\(maxFmt.resolutionLabel))")
            return
        }
        selectFormat(maxFmt)
    }

    // MARK: - Center Stage & macOS Video Effects

    func applyCenterStageAppLock(enabled: Bool, silent: Bool = false) {
        AVCaptureDevice.centerStageControlMode = .app
        didOverrideCenterStageMode = true
        AVCaptureDevice.isCenterStageEnabled = enabled
        lockCenterStageOff = !enabled
        refreshEffectState()
        if !silent {
            showToast(enabled ? "Center Stage enabled (App lock)" : "Requested Center Stage OFF (App lock)")
        }
    }

    func setCenterStageEnabled(_ enabled: Bool) {
        applyCenterStageAppLock(enabled: enabled, silent: false)
    }

    func releaseCenterStageToControlCenter() {
        AVCaptureDevice.centerStageControlMode = .user
        didOverrideCenterStageMode = false
        lockCenterStageOff = false
        refreshEffectState()
        showToast("Center Stage returned to Control Center")
    }

    private func refreshEffectState() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            let state = Self.readEffectState(for: device)
            Task { @MainActor [weak self] in
                self?.effectState = state
            }
        }
    }

    private nonisolated static func readEffectState(for device: AVCaptureDevice) -> CameraEffectState {
        var bgActive = false
        if #available(macOS 15.0, *) {
            bgActive = device.isBackgroundReplacementActive
        }
        return CameraEffectState(
            centerStageControlMode: AVCaptureDevice.centerStageControlMode,
            centerStageEnabled: AVCaptureDevice.isCenterStageEnabled,
            centerStageActive: device.isCenterStageActive,
            portraitEffectActive: device.isPortraitEffectActive,
            studioLightActive: device.isStudioLightActive,
            backgroundReplacementActive: bgActive,
            reactionEffectsEnabled: AVCaptureDevice.reactionEffectsEnabled
        )
    }

    private func startEffectsPolling() {
        effectsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isSessionRunning else { return }
                self.refreshEffectState()
            }
        }
    }

    // MARK: - Observers

    private func setupObservers() {
        let nc = NotificationCenter.default
        let connectedToken = nc.addObserver(
            forName: AVCaptureDevice.wasConnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let device = notification.object as? AVCaptureDevice,
                  device.hasMediaType(.video) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshDevices(autoStart: false)
                self.showToast("Connected: \(device.localizedName)")
            }
        }

        let disconnectedToken = nc.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let device = notification.object as? AVCaptureDevice,
                  device.hasMediaType(.video) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.showToast("Disconnected: \(device.localizedName)")
                self.refreshDevices(autoStart: false)
            }
        }

        let runtimeErrorToken = nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            Task { @MainActor [weak self] in
                self?.statusError = "Camera session error: \(err?.localizedDescription ?? "Unknown error")"
            }
        }

        notificationTokens = [connectedToken, disconnectedToken, runtimeErrorToken]
    }

    // MARK: - Raw Full-Resolution Snapshot & Copy

    private func captureCurrentCGImage(honorMirror: Bool) -> (image: CGImage, width: Int, height: Int)? {
        guard let buffer = sampleReceiver.latestBuffer() else { return nil }
        var ciImage = CIImage(cvPixelBuffer: buffer)
        if honorMirror {
            let width = ciImage.extent.width
            ciImage = ciImage
                .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                .transformed(by: CGAffineTransform(translationX: width, y: 0))
        }
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return nil }
        return (cgImage, cgImage.width, cgImage.height)
    }

    func saveSnapshotPNG() {
        guard let capture = captureCurrentCGImage(honorMirror: isMirrored) else {
            showToast("No frame available yet")
            return
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let suggestedName = "FullViewCam_\(capture.width)x\(capture.height)_\(stamp).png"

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.title = "Save Uncropped Webcam Frame"

        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let bitmap = NSBitmapImageRep(cgImage: capture.image)
            guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
                Task { @MainActor [weak self] in
                    self?.showToast("Failed to encode PNG")
                }
                return
            }
            do {
                try pngData.write(to: url)
                Task { @MainActor [weak self] in
                    self?.showToast("Saved \(capture.width)×\(capture.height) PNG")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.showToast("Save failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func copySnapshotToClipboard() {
        guard let capture = captureCurrentCGImage(honorMirror: isMirrored) else {
            showToast("No frame available yet")
            return
        }
        let nsImage = NSImage(cgImage: capture.image, size: NSSize(width: capture.width, height: capture.height))
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([nsImage])
        showToast("Copied \(capture.width)×\(capture.height) frame")
    }

    // MARK: - Toast

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled {
                self?.toastMessage = nil
            }
        }
    }

    // MARK: - Sensor Map Reconstruction (Public Center Stage Pan & Format Sweep)

    func startCenterStagePanMap() {
        sweepTask?.cancel()
        showSensorMap = true
        stitcher.setExcludePeople(sensorMapExcludePeople)
        // Enable Center Stage so macOS pans/zooms across its hidden sensor buffer as the user moves
        applyCenterStageAppLock(enabled: true, silent: true)
        stitcher.setActive(true, sweeping: false)
        showToast("Center Stage ON — slowly move left, right, up, down & back")
    }

    func stopSensorMap() {
        sweepTask?.cancel()
        stitcher.clearPendingFootprint()
        stitcher.setActive(false, sweeping: false)
        applyCenterStageAppLock(enabled: false, silent: true)
        showToast("Sensor mapping paused — Center Stage locked off")
    }

    func resetSensorMap() {
        sweepTask?.cancel()
        stitcher.reset()
    }

    func runFormatSweep() {
        guard !allFormats.isEmpty else {
            showToast("No camera formats available")
            return
        }
        sweepTask?.cancel()
        showSensorMap = true
        stitcher.setExcludePeople(sensorMapExcludePeople)
        stitcher.reset()
        stitcher.setActive(false, sweeping: true)

        // Pick largest format per distinct aspect ratio (skip tiny thumbnails if larger ones exist)
        var bestByAspect: [String: CameraFormatInfo] = [:]
        for fmt in allFormats {
            if let existing = bestByAspect[fmt.aspectLabel] {
                if fmt.pixelArea > existing.pixelArea || (fmt.pixelArea == existing.pixelArea && fmt.maxFPS > existing.maxFPS) {
                    bestByAspect[fmt.aspectLabel] = fmt
                }
            } else {
                bestByAspect[fmt.aspectLabel] = fmt
            }
        }
        var sweepList = Array(bestByAspect.values)
        let largeOnly = sweepList.filter { $0.pixelArea >= 700_000 }
        if !largeOnly.isEmpty { sweepList = largeOnly }
        sweepList.sort { $0.pixelArea > $1.pixelArea }

        // Keep Center Stage OFF during static format sweep so footprints reflect each mode directly
        applyCenterStageAppLock(enabled: false, silent: true)

        sweepTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var captured = 0

            for (index, fmt) in sweepList.enumerated() {
                if Task.isCancelled { break }
                self.selectFormat(fmt)
                // Let ISP settle and deliver clean frames at the new resolution
                try? await Task.sleep(for: .milliseconds(1100))
                if Task.isCancelled { break }

                let label = "\(fmt.resolutionLabel) (\(fmt.aspectLabel))"
                let ok = await self.captureFootprintAsync(id: fmt.id, label: label, colorIndex: index)
                if ok { captured += 1 }
            }

            self.stitcher.setActive(false, sweeping: false)
            if let maxFmt = self.maxAreaFormat {
                self.selectFormat(maxFmt)
            }
            if !Task.isCancelled {
                self.showToast("Swept \(captured)/\(sweepList.count) formats — now try Pan Map (CS On)!")
            }
        }
    }

    private func captureFootprintAsync(id: String, label: String, colorIndex: Int) async -> Bool {
        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        return await withCheckedContinuation { continuation in
            let once = OnceBox()
            let finish: @Sendable (Bool) -> Void = { ok in
                if once.claim() {
                    continuation.resume(returning: ok)
                }
            }

            self.stitcher.captureFootprint(id: id, label: label, colorIndex: colorIndex) { ok in
                finish(ok)
            }

            Task {
                try? await Task.sleep(for: .seconds(3.0))
                finish(false)
            }
        }
    }

    func saveSensorMapPNG() {
        guard let cgImage = stitcher.currentMapCGImage() else {
            showToast("No sensor map yet")
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let suggestedName = "FullViewCam_SensorMap_\(cgImage.width)x\(cgImage.height)_\(stamp).png"

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        panel.title = "Save Reconstructed Sensor Map"

        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
                Task { @MainActor [weak self] in
                    self?.showToast("Failed to encode map PNG")
                }
                return
            }
            do {
                try pngData.write(to: url)
                Task { @MainActor [weak self] in
                    self?.showToast("Saved \(cgImage.width)×\(cgImage.height) sensor map")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.showToast("Save failed: \(error.localizedDescription)")
                }
            }
        }
    }
}
