import AVFoundation
import SwiftUI

struct ContentView: View {
    @ObservedObject var camera: CameraManager
    @Binding var showInspector: Bool
    @Binding var showHUD: Bool

    let onFitWindowAspect: () -> Void
    let onNativePixelSize: () -> Void
    let onToggleFullScreen: () -> Void

    @State private var isHoveringHUD = false
    @State private var hudVisible = true
    @State private var hideTask: Task<Void, Never>?

    private var effectiveHUDVisible: Bool {
        if !showHUD { return false }
        if !camera.autoHideHUD || showInspector || isHoveringHUD { return true }
        return hudVisible
    }

    private var displayedWidth: Int {
        camera.liveStats.hasFrame ? camera.liveStats.width : (camera.activeFormatInfo?.width ?? 0)
    }

    private var displayedHeight: Int {
        camera.liveStats.hasFrame ? camera.liveStats.height : (camera.activeFormatInfo?.height ?? 0)
    }

    var body: some View {
        HStack(spacing: 0) {
            // Main uncropped live webcam canvas
            ZStack {
                Color(red: 0.035, green: 0.035, blue: 0.045)
                    .ignoresSafeArea()

                if camera.authorizationStatus == .authorized {
                    if camera.devices.isEmpty {
                        emptyCameraState
                    } else if camera.showSensorMap {
                        SensorMapView(camera: camera)
                            .ignoresSafeArea()
                    } else {
                        CameraPreviewRepresentable(
                            session: camera.session,
                            frameWidth: displayedWidth,
                            frameHeight: displayedHeight,
                            isMirrored: camera.isMirrored,
                            showSensorBorder: camera.showSensorBorder,
                            showPixelLabels: camera.showPixelLabels,
                            showGrid: camera.showGrid,
                            cropGuide: camera.cropGuide
                        )
                        .ignoresSafeArea()
                    }
                } else {
                    permissionState
                }

                // Floating Top HUD
                if effectiveHUDVisible && camera.authorizationStatus == .authorized {
                    VStack(spacing: 8) {
                        topHUDBar
                            .padding(.top, 14)
                            .padding(.horizontal, 14)

                        if !camera.showSensorMap && (!camera.effectState.activeEffectsSummary.isEmpty || camera.isDeliveredDimensionMismatch) {
                            warningBanner
                                .padding(.horizontal, 14)
                        }

                        if let err = camera.statusError {
                            errorBanner(err)
                                .padding(.horizontal, 14)
                        }

                        Spacer()

                        if let toast = camera.toastMessage {
                            toastPill(toast)
                                .padding(.bottom, 18)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .transition(.opacity)
                } else if let toast = camera.toastMessage {
                    VStack {
                        Spacer()
                        toastPill(toast)
                            .padding(.bottom, 18)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    bumpHUD()
                case .ended:
                    break
                }
            }
            .animation(.easeInOut(duration: 0.18), value: effectiveHUDVisible)
            .animation(.easeInOut(duration: 0.2), value: camera.toastMessage)

            // Collapsible right inspector
            if showInspector {
                Divider()
                    .background(Color.white.opacity(0.08))
                InspectorView(
                    camera: camera,
                    onFitWindowAspect: onFitWindowAspect,
                    onNativePixelSize: onNativePixelSize,
                    onToggleFullScreen: onToggleFullScreen
                )
                .frame(width: 320)
                .background(Color(red: 0.08, green: 0.085, blue: 0.10))
                .transition(.move(edge: .trailing))
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            camera.start()
        }
        .onChange(of: camera.autoHideHUD) { _, newValue in
            if newValue { bumpHUD() } else { hudVisible = true }
        }
    }

    // MARK: - Top HUD Bar

    private var topHUDBar: some View {
        HStack(spacing: 10) {
            // Camera picker
            if camera.devices.count > 1 {
                Menu {
                    ForEach(camera.devices) { device in
                        Button {
                            camera.selectDevice(id: device.id)
                        } label: {
                            HStack {
                                Text("\(device.localizedName) (\(device.deviceTypeLabel))")
                                if device.id == camera.selectedDeviceID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Refresh Cameras") {
                        camera.refreshDevices()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "web.camera")
                            .font(.system(size: 12, weight: .semibold))
                        Text(camera.currentDeviceInfo?.localizedName ?? "Camera")
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .font(.system(size: 12, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 200, alignment: .leading)
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: true, vertical: false)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "web.camera")
                        .font(.system(size: 12, weight: .semibold))
                    Text(camera.currentDeviceInfo?.localizedName ?? "No Camera")
                        .lineLimit(1)
                        .font(.system(size: 12, weight: .medium))
                }
            }

            Divider()
                .frame(height: 16)
                .opacity(0.35)

            // Live telemetry readout
            HStack(spacing: 7) {
                Circle()
                    .fill(camera.isSessionRunning ? Color(red: 0.25, green: 0.9, blue: 0.56) : Color.orange)
                    .frame(width: 7, height: 7)

                if displayedWidth > 0 && displayedHeight > 0 {
                    Text("\(displayedWidth)×\(displayedHeight)")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text(CameraFormatting.aspectRatioLabel(width: displayedWidth, height: displayedHeight))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if camera.liveStats.measuredFPS > 0 {
                        Text("\(CameraFormatting.formatFPS(camera.liveStats.measuredFPS)) fps")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Waiting for frame…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                // Honest crop status badge
                let csActive = camera.effectState.centerStageActive
                let dimMismatch = camera.isDeliveredDimensionMismatch
                let isCroppedBySystem = csActive || dimMismatch
                let badgeText = csActive ? "OS CROP (CS)" : (dimMismatch ? "OS SCALED" : "NO APP CROP")
                Text(badgeText)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(isCroppedBySystem ? Color.orange : Color(red: 0.35, green: 0.96, blue: 0.65))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(isCroppedBySystem ? Color.orange.opacity(0.18) : Color(red: 0.2, green: 0.85, blue: 0.5).opacity(0.16))
                    )
            }

            Spacer(minLength: 6)

            // Live / Sensor Map mode switch
            Picker("", selection: $camera.showSensorMap) {
                Text("Live").tag(false)
                Text("Sensor Map").tag(true)
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .frame(width: 148)

            // Quick action icon buttons
            HStack(spacing: 4) {
                hudIconButton(
                    icon: "arrow.up.left.and.arrow.down.right",
                    tooltip: "Select Max Sensor Area (⌘E)",
                    active: camera.activeFormatInfo?.id == camera.maxAreaFormat?.id
                ) {
                    camera.selectMaxAreaFormat()
                }

                hudIconButton(
                    icon: "aspectratio",
                    tooltip: "Fit Window to Exact Aspect Ratio (⇧⌘F)"
                ) {
                    onFitWindowAspect()
                }

                hudIconButton(
                    icon: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                    tooltip: "Mirror Preview (⇧⌘M)",
                    active: camera.isMirrored
                ) {
                    camera.isMirrored.toggle()
                }

                hudIconButton(
                    icon: "camera.aperture",
                    tooltip: "Save Raw Uncropped PNG (⌘S)"
                ) {
                    camera.saveSnapshotPNG()
                }

                hudIconButton(
                    icon: "doc.on.doc",
                    tooltip: "Copy Frame to Clipboard (⇧⌘C)"
                ) {
                    camera.copySnapshotToClipboard()
                }

                Divider()
                    .frame(height: 16)
                    .opacity(0.35)
                    .padding(.horizontal, 2)

                hudIconButton(
                    icon: "sidebar.right",
                    tooltip: "Toggle Inspector (⌘I)",
                    active: showInspector
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showInspector.toggle()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .onHover { hovering in
            isHoveringHUD = hovering
            if hovering { hudVisible = true }
        }
    }

    private func hudIconButton(
        icon: String,
        tooltip: String,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(active ? Color(red: 0.35, green: 0.96, blue: 0.65) : Color.primary.opacity(0.88))
                .frame(width: 28, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(active ? Color(red: 0.2, green: 0.85, blue: 0.5).opacity(0.18) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    // MARK: - Warning / Error / Toast Banners

    private var warningBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12))

            if camera.effectState.centerStageActive {
                if camera.effectState.centerStageControlMode == .app && !camera.effectState.centerStageEnabled {
                    Text("macOS still reports Center Stage active upstream. This app displays the full exposed stream, but macOS blocks raw sensor access.")
                        .font(.system(size: 11.5, weight: .medium))
                } else {
                    Text("Center Stage is active upstream in macOS and may crop/pan inside the exposed stream.")
                        .font(.system(size: 11.5, weight: .medium))
                    Button("Lock Off (App)") {
                        camera.setCenterStageEnabled(false)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
                }
            } else if camera.isDeliveredDimensionMismatch, let active = camera.activeFormatInfo {
                Text("Format is \(active.resolutionLabel), but delivered frames are \(camera.liveStats.resolutionLabel).")
                    .font(.system(size: 11.5, weight: .medium))
            } else {
                Text("macOS effects active: \(camera.effectState.activeEffectsSummary.joined(separator: ", "))")
                    .font(.system(size: 11.5, weight: .medium))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.8)
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 11.5))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.red.opacity(0.2), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.red.opacity(0.45), lineWidth: 0.8)
        )
    }

    private func toastPill(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
    }

    // MARK: - Empty / Permission States

    private var emptyCameraState: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("No Webcam Found")
                .font(.system(size: 18, weight: .semibold))
            Text("Connect a USB camera, wake Continuity Camera, or verify your Mac's camera is enabled.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button("Refresh Cameras") {
                camera.refreshDevices(autoStart: true)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(32)
    }

    private var permissionState: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.circle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Color(red: 0.35, green: 0.96, blue: 0.65))
            Text("Camera Access Needed")
                .font(.system(size: 19, weight: .semibold))
            if camera.authorizationStatus == .notDetermined {
                Text("FullView Cam needs permission to show the raw, uncropped feed from your webcam. Nothing is recorded or leaves your Mac.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                Button("Allow Camera Access") {
                    camera.start()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Text("Camera access is currently disabled for FullView Cam. Enable it in System Settings → Privacy & Security → Camera, then reopen the app.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                HStack(spacing: 10) {
                    Button("Open System Settings") {
                        camera.openCameraPrivacySettings()
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Retry") {
                        camera.start()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(32)
    }

    private func bumpHUD() {
        hudVisible = true
        hideTask?.cancel()
        guard camera.autoHideHUD else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled && !isHoveringHUD && !showInspector && camera.autoHideHUD {
                hudVisible = false
            }
        }
    }
}

// MARK: - Right Inspector Sidebar

struct InspectorView: View {
    @ObservedObject var camera: CameraManager
    let onFitWindowAspect: () -> Void
    let onNativePixelSize: () -> Void
    let onToggleFullScreen: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                cameraSection
                viewAndGuidesSection
                formatsSection
                diagnosticsSection
            }
            .padding(14)
        }
    }

    // MARK: - Section 1: Camera & macOS Effects

    private var cameraSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            sectionHeader("CAMERA", trailing: {
                Button {
                    camera.refreshDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Refresh cameras (⌘R)")
            })

            if !camera.devices.isEmpty {
                Picker("", selection: Binding(
                    get: { camera.selectedDeviceID ?? "" },
                    set: { id in
                        if !id.isEmpty && id != camera.selectedDeviceID {
                            camera.selectDevice(id: id)
                        }
                    }
                )) {
                    ForEach(camera.devices) { device in
                        Text("\(device.localizedName) · \(device.deviceTypeLabel)")
                            .tag(device.id)
                    }
                }
                .labelsHidden()
            }

            if let info = camera.currentDeviceInfo {
                HStack(spacing: 6) {
                    tagPill(info.deviceTypeLabel, color: .blue)
                    if !info.manufacturer.isEmpty {
                        Text(info.manufacturer)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            // macOS Video Effects status & Center Stage toggle
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Center Stage")
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Text(camera.effectState.centerStageActive ? "ACTIVE (CROPPING)" : (camera.effectState.centerStageEnabled ? "On (Inactive)" : "Off"))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(camera.effectState.centerStageActive ? .orange : .secondary)
                }

                if camera.activeFormatInfo?.supportsCenterStage == true || camera.effectState.centerStageEnabled || camera.effectState.centerStageControlMode != .user {
                    HStack(spacing: 6) {
                        Button(camera.effectState.centerStageEnabled || camera.effectState.centerStageControlMode == .user ? "Lock Off (App)" : "Allow Center Stage") {
                            if camera.effectState.centerStageEnabled || camera.effectState.centerStageControlMode == .user {
                                camera.setCenterStageEnabled(false)
                            } else {
                                camera.setCenterStageEnabled(true)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if camera.effectState.centerStageControlMode != .user {
                            Button("Use Control Center") {
                                camera.releaseCenterStageToControlCenter()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                if camera.hasOnlyCenterStageVirtualFormats {
                    Text("macOS only exposes processed Center Stage-capable streams for this camera — no raw sensor feed is available to third-party apps via AVFoundation or CoreMediaIO.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }

                let otherEffects: [(String, Bool)] = [
                    ("Portrait", camera.effectState.portraitEffectActive),
                    ("Studio Light", camera.effectState.studioLightActive),
                    ("BG Replace", camera.effectState.backgroundReplacementActive)
                ]
                let activeOthers = otherEffects.filter { $0.1 }
                if !activeOthers.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(activeOthers, id: \.0) { item in
                            tagPill(item.0, color: .orange)
                        }
                    }
                }
            }
            .padding(9)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Section 2: View & Guides

    private var viewAndGuidesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("VIEW & EXTENT GUIDES")

            VStack(spacing: 6) {
                Toggle("Sensor edge border & brackets", isOn: $camera.showSensorBorder)
                Toggle("Pixel dimension labels", isOn: $camera.showPixelLabels)
                Toggle("Rule of thirds & crosshair", isOn: $camera.showGrid)
                Toggle("Mirror horizontally", isOn: $camera.isMirrored)
                Toggle("Auto-hide HUD on idle", isOn: $camera.autoHideHUD)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(.system(size: 11.5))

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Compare crop overlay")
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    if camera.cropGuide != .none {
                        Button("Clear") { camera.cropGuide = .none }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 4),
                    GridItem(.flexible(), spacing: 4),
                    GridItem(.flexible(), spacing: 4),
                    GridItem(.flexible(), spacing: 4),
                    GridItem(.flexible(), spacing: 4)
                ], spacing: 4) {
                    ForEach(CropGuide.allCases) { guide in
                        let selected = camera.cropGuide == guide
                        Button {
                            camera.cropGuide = guide
                        } label: {
                            Text(guide.rawValue)
                                .font(.system(size: 10, weight: selected ? .bold : .medium, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(selected ? Color.orange.opacity(0.28) : Color.white.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(selected ? Color.orange.opacity(0.75) : Color.white.opacity(0.08), lineWidth: 0.7)
                                )
                                .foregroundStyle(selected ? Color.orange : Color.primary.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if camera.cropGuide != .none,
                   let activeW = camera.liveStats.hasFrame ? camera.liveStats.width : camera.activeFormatInfo?.width,
                   let activeH = camera.liveStats.hasFrame ? camera.liveStats.height : camera.activeFormatInfo?.height,
                   let metrics = camera.cropGuide.metrics(forWidth: activeW, height: activeH) {
                    Text(
                        metrics.percentCutOff < 0.2
                        ? "\(camera.cropGuide.rawValue) matches the full frame — nothing cut off."
                        : "Compared to your full frame, \(camera.cropGuide.rawValue) cuts off \(String(format: "%.1f%%", metrics.percentCutOff)) (\(metrics.cutDirection)) → \(metrics.cropWidth)×\(metrics.cropHeight)."
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(.orange.opacity(0.95))
                    .padding(.top, 2)
                }
            }

            HStack(spacing: 6) {
                Button("Fit Aspect") { onFitWindowAspect() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                Button("100% Native") { onNativePixelSize() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                Button("Full Screen") { onToggleFullScreen() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Section 3: Sensor Formats

    private var formatsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("SENSOR FORMATS (\(camera.displayedFormats.count))", trailing: {
                Button("Max Area") {
                    camera.selectMaxAreaFormat()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color(red: 0.35, green: 0.96, blue: 0.65))
            })

            if camera.distinctAspectRatios.count > 1 {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(red: 0.35, green: 0.96, blue: 0.65))
                    Text("This camera exposes multiple aspect ratios (\(camera.distinctAspectRatios.joined(separator: ", "))). Try the TALLEST mode to check for extra vertical view.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(Color(red: 0.2, green: 0.85, blue: 0.5).opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }

            HStack {
                Picker("Sort", selection: $camera.formatSortMode) {
                    ForEach(FormatSortMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()

                Toggle("Raw", isOn: $camera.showAllPixelFormats)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                    .help("Show all pixel-format duplicates (420v, 420f, yuvs, MJPEG, etc.)")
            }

            let maxAreaID = camera.maxAreaFormat?.id
            let tallestID = camera.tallestFormat?.id
            let widestID = camera.widestFormat?.id

            LazyVStack(spacing: 5) {
                ForEach(camera.displayedFormats) { fmt in
                    let isActive = camera.activeFormatInfo?.id == fmt.id
                        || (!camera.showAllPixelFormats && camera.activeFormatInfo?.dedupKey == fmt.dedupKey)
                    let isMaxArea = fmt.id == maxAreaID
                        || (!camera.showAllPixelFormats && camera.maxAreaFormat?.dedupKey == fmt.dedupKey)
                    let isTallest = fmt.id == tallestID && camera.distinctAspectRatios.count > 1
                    let isWidest = fmt.id == widestID && camera.distinctAspectRatios.count > 1 && fmt.id != tallestID

                    Button {
                        camera.selectFormat(fmt)
                    } label: {
                        formatRow(
                            fmt: fmt,
                            isActive: isActive,
                            isMaxArea: isMaxArea,
                            isTallest: isTallest,
                            isWidest: isWidest
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func formatRow(
        fmt: CameraFormatInfo,
        isActive: Bool,
        isMaxArea: Bool,
        isTallest: Bool,
        isWidest: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(fmt.resolutionLabel)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isActive ? Color(red: 0.45, green: 1.0, blue: 0.72) : Color.primary)

                Text(fmt.aspectLabel)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 3))

                Spacer()

                Text(fmt.fpsRangeLabel)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 4) {
                Text("\(fmt.megapixelsLabel) · \(fmt.pixelFormatName)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                if isMaxArea {
                    tagPill("MAX", color: .green)
                }
                if isTallest {
                    tagPill("TALLEST", color: .cyan)
                }
                if isWidest && !isMaxArea {
                    tagPill("WIDEST", color: .purple)
                }
                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(red: 0.35, green: 0.96, blue: 0.65))
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isActive ? Color(red: 0.2, green: 0.85, blue: 0.5).opacity(0.14) : Color.white.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isActive ? Color(red: 0.35, green: 0.96, blue: 0.65).opacity(0.65) : Color.white.opacity(0.07), lineWidth: 0.8)
        )
    }

    // MARK: - Section 4: Diagnostics

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeader("LIVE DIAGNOSTICS")

            VStack(spacing: 5) {
                diagnosticRow("Requested format", camera.activeFormatInfo?.resolutionLabel ?? "—")
                diagnosticRow(
                    "Actual delivered",
                    camera.liveStats.resolutionLabel,
                    highlight: camera.isDeliveredDimensionMismatch ? .orange : (camera.liveStats.hasFrame ? Color(red: 0.45, green: 1.0, blue: 0.72) : .secondary)
                )
                diagnosticRow("Aspect ratio", camera.liveStats.aspectLabel)
                diagnosticRow("Pixel format", "\(camera.liveStats.fourCC) (\(CameraFormatting.pixelFormatFriendlyName(camera.liveStats.fourCC)))")
                diagnosticRow("Measured FPS", camera.liveStats.measuredFPS > 0 ? String(format: "%.2f fps", camera.liveStats.measuredFPS) : "—")
                diagnosticRow("Effect control", camera.effectState.controlModeLabel)
                diagnosticRow("Center Stage active", camera.effectState.centerStageActive ? "Yes (upstream)" : "No", highlight: camera.effectState.centerStageActive ? .orange : Color(red: 0.45, green: 1.0, blue: 0.72))
                if camera.hasOnlyCenterStageVirtualFormats {
                    diagnosticRow("Raw sensor feed", "Not exposed by macOS", highlight: .orange)
                }
            }
            .padding(9)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Small UI Helpers

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.secondary)
            .kerning(0.8)
    }

    private func sectionHeader<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .kerning(0.8)
            Spacer()
            trailing()
        }
    }

    private func tagPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
    }

    private func diagnosticRow(_ label: String, _ value: String, highlight: Color = .primary) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(highlight)
        }
    }
}
