import SwiftUI

struct SensorMapView: View {
    @ObservedObject var camera: CameraManager

    @State private var showFootprints = true
    @State private var showLiveBox = true

    private var snap: SensorMapSnapshot { camera.sensorMap }

    private static let footprintColors: [Color] = [
        Color(red: 0.30, green: 0.95, blue: 0.62), // mint
        Color(red: 0.35, green: 0.72, blue: 1.00), // sky
        Color(red: 1.00, green: 0.75, blue: 0.25), // amber
        Color(red: 0.85, green: 0.45, blue: 1.00), // violet
        Color(red: 1.00, green: 0.42, blue: 0.48), // coral
        Color(red: 0.35, green: 0.95, blue: 0.92)  // cyan
    ]

    var body: some View {
        ZStack {
            // Subtle dark studio grid background so empty unrevealed void is unmistakable
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.03, green: 0.032, blue: 0.04)))
                let step: CGFloat = 24
                var path = Path()
                var x: CGFloat = 0
                while x < size.width {
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    x += step
                }
                var y: CGFloat = 0
                while y < size.height {
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    y += step
                }
                ctx.stroke(path, with: .color(Color.white.opacity(0.03)), lineWidth: 0.6)
            }
            .ignoresSafeArea()

            // Main stitched map image + overlays
            if let img = snap.mapImage, snap.canvasWidth > 0, snap.canvasHeight > 0 {
                GeometryReader { geo in
                    let fitted = aspectFitRect(
                        contentW: CGFloat(snap.canvasWidth),
                        contentH: CGFloat(snap.canvasHeight),
                        in: geo.size,
                        padding: 76
                    )

                    ZStack(alignment: .topLeading) {
                        // Canvas backing boundary
                        Rectangle()
                            .strokeBorder(Color.white.opacity(0.08), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: fitted.midX, y: fitted.midY)

                        // Stitched pixels (transparent where macOS never exposed any data)
                        Image(decorative: img, scale: 1.0, orientation: .up)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: fitted.width, height: fitted.height)
                            .position(x: fitted.midX, y: fitted.midY)

                        // Colored format footprints
                        if showFootprints {
                            ForEach(snap.footprints) { fp in
                                let color = Self.footprintColors[fp.colorIndex % Self.footprintColors.count]
                                let r = denormalize(fp.normalizedRect, in: fitted)
                                ZStack(alignment: .topLeading) {
                                    Rectangle()
                                        .strokeBorder(color.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                                    Text(fp.label)
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(color)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
                                        .padding(4)
                                }
                                .frame(width: max(2, r.width), height: max(2, r.height))
                                .position(x: r.midX, y: r.midY)
                            }
                        }

                        // Live Center Stage crop box moving inside revealed map
                        if showLiveBox, let liveNorm = snap.currentFrameBox {
                            let r = denormalize(liveNorm, in: fitted)
                            Rectangle()
                                .strokeBorder(Color(red: 0.30, green: 0.96, blue: 0.65), lineWidth: 2)
                                .background(Color(red: 0.30, green: 0.96, blue: 0.65).opacity(0.06))
                                .frame(width: max(4, r.width), height: max(4, r.height))
                                .position(x: r.midX, y: r.midY)
                        }
                    }
                }
            } else {
                emptyMapState
            }

            // Bottom control & telemetry dock
            VStack {
                Spacer()
                bottomDock
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }

            // Live mini PiP feed in bottom-right above dock
            if camera.isSessionRunning && snap.hasBaseFrame {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text("LIVE FEED")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                            CameraPreviewRepresentable(
                                session: camera.session,
                                frameWidth: camera.liveStats.hasFrame ? camera.liveStats.width : (camera.activeFormatInfo?.width ?? 16),
                                frameHeight: camera.liveStats.hasFrame ? camera.liveStats.height : (camera.activeFormatInfo?.height ?? 9),
                                isMirrored: false,
                                showSensorBorder: false,
                                showPixelLabels: false,
                                showGrid: false,
                                cropGuide: .none
                            )
                            .frame(width: 176, height: 112)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color(red: 0.30, green: 0.96, blue: 0.65).opacity(0.6), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 118)
                    }
                }
            }
        }
    }

    private var emptyMapState: some View {
        VStack(spacing: 14) {
            Image(systemName: "viewfinder.rectangular")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(Color(red: 0.35, green: 0.96, blue: 0.65))
            Text("Sensor Privacy Map")
                .font(.system(size: 19, weight: .semibold))
            Text("Reconstructs the true visible room area macOS exposes by:\n1) Sweeping every aspect-ratio format (1:1, 4:3, 16:9, 3:4, 9:16), and/or\n2) Turning Center Stage ON and stitching background frames as it pans & zooms.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 10) {
                Button {
                    camera.runFormatSweep()
                } label: {
                    Label("Sweep All Formats", systemImage: "square.stack.3d.down.right")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    camera.startCenterStagePanMap()
                } label: {
                    Label("Start Center Stage Pan Map", systemImage: "record.circle")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Text("Uses Vision person segmentation so moving yourself steers Center Stage without smearing the room.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(32)
    }

    private var bottomDock: some View {
        VStack(spacing: 8) {
            // Live metrics row
            HStack(spacing: 14) {
                statPill("AREA", String(format: "%.2f×", snap.areaMultiplier), highlight: snap.areaMultiplier > 1.08)
                statPill("WIDTH", String(format: "+%.0f%%", max(0, (snap.widthMultiplier - 1.0) * 100)))
                statPill("HEIGHT", String(format: "+%.0f%%", max(0, (snap.heightMultiplier - 1.0) * 100)))
                if snap.equivalentWidthPx > 0 {
                    statPill("EQ. VIEW", "\(snap.equivalentWidthPx)×\(snap.equivalentHeightPx)")
                }
                statPill("FRAMES", "\(snap.stitchedFrames)")
                statPill("BG MATCH", "\(snap.acceptedMatches)/\(snap.totalKeypoints)")

                Spacer()

                Text(snap.statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            // Action row
            HStack(spacing: 8) {
                Button {
                    camera.runFormatSweep()
                } label: {
                    Label(snap.isSweepingFormats ? "Sweeping…" : "Sweep Formats", systemImage: "square.stack.3d.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(snap.isSweepingFormats)

                Button {
                    if snap.isActive && !snap.isSweepingFormats {
                        camera.stopSensorMap()
                    } else {
                        camera.startCenterStagePanMap()
                    }
                } label: {
                    Label(
                        snap.isActive && !snap.isSweepingFormats ? "Stop Mapping" : "Pan Map (CS On)",
                        systemImage: snap.isActive && !snap.isSweepingFormats ? "stop.circle.fill" : "record.circle"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(snap.isActive && !snap.isSweepingFormats ? .orange : Color(red: 0.2, green: 0.78, blue: 0.5))
                .controlSize(.small)
                .disabled(snap.isSweepingFormats)

                Toggle("Exclude Me", isOn: $camera.sensorMapExcludePeople)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .help("Mask out moving people with Vision so only static room background is aligned and painted.")

                Toggle("Footprints", isOn: $showFootprints)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                Toggle("Live Box", isOn: $showLiveBox)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                Spacer()

                Button("Reset") {
                    camera.resetSensorMap()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!snap.hasBaseFrame && !snap.isActive)

                Button {
                    camera.saveSensorMapPNG()
                } label: {
                    Label("Save Map PNG", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(snap.mapImage == nil)
            }

            Text("Lower bound only: shows the union of room pixels macOS sent while switching formats or panning Center Stage. Physical glass may extend further.")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary.opacity(0.85))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.4), radius: 14, y: 4)
    }

    private func statPill(_ label: String, _ value: String, highlight: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.secondary)
                .kerning(0.5)
            Text(value)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(highlight ? Color(red: 0.35, green: 0.96, blue: 0.65) : Color.primary)
        }
    }

    private func aspectFitRect(contentW: CGFloat, contentH: CGFloat, in container: CGSize, padding: CGFloat) -> CGRect {
        let availW = max(100, container.width - padding)
        let availH = max(100, container.height - 210) // leave room for top HUD + bottom dock
        let ratio = contentW / contentH
        var w = availW
        var h = w / ratio
        if h > availH {
            h = availH
            w = h * ratio
        }
        return CGRect(
            x: (container.width - w) / 2,
            y: 62 + (availH - h) / 2,
            width: w,
            height: h
        )
    }

    private func denormalize(_ norm: CGRect, in rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX + norm.minX * rect.width,
            y: rect.minY + norm.minY * rect.height,
            width: norm.width * rect.width,
            height: norm.height * rect.height
        )
    }
}
