import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var cameraManager: CameraManager?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        DispatchQueue.main.async {
            for window in NSApp.windows {
                window.title = "FullView Cam"
                window.appearance = NSAppearance(named: .darkAqua)
                window.backgroundColor = NSColor(calibratedRed: 0.035, green: 0.035, blue: 0.045, alpha: 1.0)
                window.isMovableByWindowBackground = true
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        cameraManager?.restoreSystemCameraControls()
        cameraManager?.stopSession()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct FullViewCamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var camera = CameraManager()
    @State private var showInspector = true
    @State private var showHUD = true

    var body: some Scene {
        WindowGroup("FullView Cam") {
            ContentView(
                camera: camera,
                showInspector: $showInspector,
                showHUD: $showHUD,
                onFitWindowAspect: fitWindowToSensorAspect,
                onNativePixelSize: resizeWindowToNativePixels,
                onToggleFullScreen: toggleFullScreen
            )
            .frame(minWidth: 640, minHeight: 420)
            .onAppear {
                appDelegate.cameraManager = camera
            }
        }
        .defaultSize(width: 1280, height: 740)
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}

            CommandMenu("Camera") {
                Button("Select Max Sensor Area") {
                    camera.selectMaxAreaFormat()
                }
                .keyboardShortcut("e", modifiers: .command)

                Button("Refresh Cameras") {
                    camera.refreshDevices()
                }
                .keyboardShortcut("r", modifiers: .command)

                Divider()

                Button("Save Uncropped Snapshot (PNG)…") {
                    camera.saveSnapshotPNG()
                }
                .keyboardShortcut("s", modifiers: .command)

                Button("Copy Frame to Clipboard") {
                    camera.copySnapshotToClipboard()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])

                Divider()

                Button("Fit Window to Exact Aspect Ratio") {
                    fitWindowToSensorAspect()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])

                Button("100% Native Pixel Size") {
                    resizeWindowToNativePixels()
                }
                .keyboardShortcut("1", modifiers: .command)
            }

            CommandMenu("View") {
                Toggle("Show Inspector", isOn: $showInspector)
                    .keyboardShortcut("i", modifiers: .command)

                Toggle("Show Floating HUD", isOn: $showHUD)
                    .keyboardShortcut("\\", modifiers: .command)

                Toggle("Sensor Privacy Map", isOn: $camera.showSensorMap)
                    .keyboardShortcut("p", modifiers: [.command, .shift])

                Divider()

                Toggle("Sensor Edge Border & Brackets", isOn: $camera.showSensorBorder)
                    .keyboardShortcut("b", modifiers: [.command, .shift])

                Toggle("Rule of Thirds & Crosshair", isOn: $camera.showGrid)
                    .keyboardShortcut("g", modifiers: [.command, .shift])

                Toggle("Pixel Dimension Labels", isOn: $camera.showPixelLabels)

                Toggle("Mirror Horizontally", isOn: $camera.isMirrored)
                    .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Menu("Compare Crop Guide") {
                    ForEach(CropGuide.allCases) { guide in
                        Button {
                            camera.cropGuide = guide
                        } label: {
                            HStack {
                                Text(guide.rawValue)
                                if camera.cropGuide == guide {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Window Sizing Helpers

    private func mainWindow() -> NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first
    }

    private func currentFrameSize() -> (w: Int, h: Int)? {
        if camera.liveStats.hasFrame {
            return (camera.liveStats.width, camera.liveStats.height)
        }
        if let active = camera.activeFormatInfo {
            return (active.width, active.height)
        }
        return nil
    }

    private func fitWindowToSensorAspect() {
        guard let window = mainWindow(),
              let frame = currentFrameSize(),
              frame.w > 0, frame.h > 0,
              let screen = window.screen ?? NSScreen.main else { return }

        let visible = screen.visibleFrame
        let inspectorWidth: CGFloat = showInspector ? 320 : 0
        let ratio = CGFloat(frame.w) / CGFloat(frame.h)
        let chromeHeight = window.frame.height - window.contentLayoutRect.height

        let currentCanvasHeight = window.contentLayoutRect.height
        let maxCanvasHeight = visible.height - chromeHeight - 24
        let maxCanvasWidth = visible.width - inspectorWidth - 24

        var targetCanvasHeight = min(currentCanvasHeight, maxCanvasHeight)
        var targetCanvasWidth = targetCanvasHeight * ratio

        if targetCanvasWidth > maxCanvasWidth {
            targetCanvasWidth = maxCanvasWidth
            targetCanvasHeight = targetCanvasWidth / ratio
        }

        let targetWindowSize = NSSize(
            width: (targetCanvasWidth + inspectorWidth).rounded(),
            height: (targetCanvasHeight + chromeHeight).rounded()
        )
        setWindowFrameCentered(window, size: targetWindowSize, within: visible)
        camera.showToast("Window fit to \(CameraFormatting.aspectRatioLabel(width: frame.w, height: frame.h))")
    }

    private func resizeWindowToNativePixels() {
        guard let window = mainWindow(),
              let frame = currentFrameSize(),
              frame.w > 0, frame.h > 0,
              let screen = window.screen ?? NSScreen.main else { return }

        let visible = screen.visibleFrame
        let scale = screen.backingScaleFactor
        let inspectorWidth: CGFloat = showInspector ? 320 : 0
        let chromeHeight = window.frame.height - window.contentLayoutRect.height

        // Convert camera pixels to screen points at exact 1:1 physical pixel mapping
        var canvasWidth = CGFloat(frame.w) / max(scale, 1.0)
        var canvasHeight = CGFloat(frame.h) / max(scale, 1.0)

        let maxCanvasWidth = visible.width - inspectorWidth - 24
        let maxCanvasHeight = visible.height - chromeHeight - 24
        let ratio = canvasWidth / canvasHeight

        var clamped = false
        if canvasWidth > maxCanvasWidth {
            canvasWidth = maxCanvasWidth
            canvasHeight = canvasWidth / ratio
            clamped = true
        }
        if canvasHeight > maxCanvasHeight {
            canvasHeight = maxCanvasHeight
            canvasWidth = canvasHeight * ratio
            clamped = true
        }

        let targetWindowSize = NSSize(
            width: (canvasWidth + inspectorWidth).rounded(),
            height: (canvasHeight + chromeHeight).rounded()
        )
        setWindowFrameCentered(window, size: targetWindowSize, within: visible)
        camera.showToast(
            clamped
            ? "Scaled to fit screen (\(frame.w)×\(frame.h) source)"
            : "100% native pixels (\(frame.w)×\(frame.h))"
        )
    }

    private func setWindowFrameCentered(_ window: NSWindow, size: NSSize, within visible: NSRect) {
        let oldCenter = NSPoint(x: window.frame.midX, y: window.frame.midY)
        var originX = oldCenter.x - size.width / 2
        var originY = oldCenter.y - size.height / 2
        originX = max(visible.minX, min(originX, visible.maxX - size.width))
        originY = max(visible.minY, min(originY, visible.maxY - size.height))
        let newFrame = NSRect(origin: NSPoint(x: originX, y: originY), size: size)
        window.setFrame(newFrame, display: true, animate: true)
    }

    private func toggleFullScreen() {
        mainWindow()?.toggleFullScreen(nil)
    }
}
