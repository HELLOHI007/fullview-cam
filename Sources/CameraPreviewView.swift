import AppKit
import AVFoundation
import SwiftUI

// MARK: - SwiftUI Bridge

struct CameraPreviewRepresentable: NSViewRepresentable {
    let session: AVCaptureSession
    let frameWidth: Int
    let frameHeight: Int
    let isMirrored: Bool
    let showSensorBorder: Bool
    let showPixelLabels: Bool
    let showGrid: Bool
    let cropGuide: CropGuide

    func makeNSView(context: Context) -> CameraHostView {
        CameraHostView(session: session)
    }

    func updateNSView(_ nsView: CameraHostView, context: Context) {
        nsView.update(
            frameWidth: frameWidth,
            frameHeight: frameHeight,
            isMirrored: isMirrored,
            showSensorBorder: showSensorBorder,
            showPixelLabels: showPixelLabels,
            showGrid: showGrid,
            cropGuide: cropGuide
        )
    }
}

// MARK: - AppKit Host View with Uncropped AVCaptureVideoPreviewLayer + Overlay

final class CameraHostView: NSView {
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let overlayView: SensorOverlayView

    private var frameWidth: Int = 0
    private var frameHeight: Int = 0
    private var isMirrored: Bool = false

    init(session: AVCaptureSession) {
        self.previewLayer = AVCaptureVideoPreviewLayer(session: session)
        self.overlayView = SensorOverlayView()
        super.init(frame: .zero)

        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.035, green: 0.035, blue: 0.045, alpha: 1.0).cgColor

        // Guaranteed uncropped full-extent rendering
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(previewLayer)

        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(overlayView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
        overlayView.frame = bounds
        overlayView.videoRect = computeVideoRect()
        overlayView.needsDisplay = true
        applyMirroring()
    }

    func update(
        frameWidth: Int,
        frameHeight: Int,
        isMirrored: Bool,
        showSensorBorder: Bool,
        showPixelLabels: Bool,
        showGrid: Bool,
        cropGuide: CropGuide
    ) {
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.isMirrored = isMirrored
        applyMirroring()

        overlayView.frameWidth = frameWidth
        overlayView.frameHeight = frameHeight
        overlayView.showSensorBorder = showSensorBorder
        overlayView.showPixelLabels = showPixelLabels
        overlayView.showGrid = showGrid
        overlayView.cropGuide = cropGuide
        overlayView.videoRect = computeVideoRect()
        overlayView.needsDisplay = true
    }

    private func applyMirroring() {
        guard let connection = previewLayer.connection, connection.isVideoMirroringSupported else { return }
        if connection.automaticallyAdjustsVideoMirroring {
            connection.automaticallyAdjustsVideoMirroring = false
        }
        if connection.isVideoMirrored != isMirrored {
            connection.isVideoMirrored = isMirrored
        }
    }

    /// Computes exact aspect-fit rect inside bounds matching AVLayerVideoGravity.resizeAspect.
    private func computeVideoRect() -> CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        guard frameWidth > 0, frameHeight > 0 else {
            // Fall back to previewLayer metadata conversion if dimensions aren't available yet
            let converted = previewLayer.layerRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
            if converted.width > 1 && converted.height > 1 {
                return converted.intersection(bounds)
            }
            return .zero
        }

        let contentRatio = CGFloat(frameWidth) / CGFloat(frameHeight)
        let viewRatio = bounds.width / bounds.height

        let size: CGSize
        if contentRatio > viewRatio {
            size = CGSize(width: bounds.width, height: bounds.width / contentRatio)
        } else {
            size = CGSize(width: bounds.height * contentRatio, height: bounds.height)
        }

        return CGRect(
            x: (bounds.width - size.width) / 2.0,
            y: (bounds.height - size.height) / 2.0,
            width: size.width,
            height: size.height
        )
    }
}

// MARK: - Crisp CoreGraphics Sensor Boundary, Grid & Crop Guide Overlay

final class SensorOverlayView: NSView {
    var videoRect: CGRect = .zero
    var frameWidth: Int = 0
    var frameHeight: Int = 0
    var showSensorBorder: Bool = true
    var showPixelLabels: Bool = true
    var showGrid: Bool = false
    var cropGuide: CropGuide = .none

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil // Pass mouse events through
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let rect = videoRect.integral
        guard rect.width > 8, rect.height > 8 else { return }

        // 1. Crop guide overlay (dims what would be cropped out!)
        if cropGuide != .none,
           let metrics = cropGuide.metrics(forWidth: frameWidth, height: frameHeight) {
            drawCropGuide(ctx: ctx, videoRect: rect, metrics: metrics)
        }

        // 2. Rule of thirds grid + center crosshair
        if showGrid {
            drawGridAndCrosshair(ctx: ctx, videoRect: rect)
        }

        // 3. Exact sensor edge border + corner brackets
        if showSensorBorder {
            drawSensorBorder(ctx: ctx, videoRect: rect)
        }

        // 4. Pixel dimension edge labels
        if showPixelLabels && frameWidth > 0 && frameHeight > 0 {
            drawDimensionLabels(ctx: ctx, videoRect: rect)
        }
    }

    private func drawCropGuide(ctx: CGContext, videoRect rect: CGRect, metrics: CropGuide.CropMetrics) {
        let nr = metrics.normalizedRect
        let inner = CGRect(
            x: rect.minX + nr.minX * rect.width,
            y: rect.minY + nr.minY * rect.height,
            width: nr.width * rect.width,
            height: nr.height * rect.height
        )

        // Shade outside strips using even-odd fill
        if metrics.percentCutOff > 0.2 {
            ctx.saveGState()
            let maskPath = CGMutablePath()
            maskPath.addRect(rect)
            maskPath.addRect(inner)
            ctx.addPath(maskPath)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.58).cgColor)
            ctx.fillPath(using: .evenOdd)

            // Subtle diagonal hatching in cropped regions so it reads unmistakably as "hidden area"
            ctx.clip(to: rect)
            let hatchPath = CGMutablePath()
            hatchPath.addRect(rect)
            hatchPath.addRect(inner)
            ctx.addPath(hatchPath)
            ctx.clip(using: .evenOdd)

            ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.2, alpha: 0.22).cgColor)
            ctx.setLineWidth(1.0)
            let step: CGFloat = 14.0
            var x = rect.minX - rect.height
            while x < rect.maxX + rect.height {
                ctx.move(to: CGPoint(x: x, y: rect.minY))
                ctx.addLine(to: CGPoint(x: x + rect.height, y: rect.maxY))
                x += step
            }
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Crisp amber dashed frame for the simulated crop
        ctx.saveGState()
        ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.25, alpha: 0.92).cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [6, 4])
        ctx.stroke(inner.insetBy(dx: 0.75, dy: 0.75))
        ctx.restoreGState()

        // Badge describing what the crop cuts off
        let label: String
        if metrics.percentCutOff < 0.2 {
            label = "\(cropGuide.rawValue) matches full frame (0% cropped)"
        } else {
            let pct = String(format: "%.1f%%", metrics.percentCutOff)
            label = "\(cropGuide.rawValue) crop · \(metrics.cropWidth)×\(metrics.cropHeight) · hides \(pct) of \(metrics.cutDirection)"
        }
        drawPill(
            text: label,
            centerX: inner.midX,
            y: inner.minY + 14,
            background: NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.04, alpha: 0.88),
            border: NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.25, alpha: 0.65),
            textColor: NSColor(calibratedRed: 1.0, green: 0.87, blue: 0.5, alpha: 1.0)
        )
    }

    private func drawGridAndCrosshair(ctx: CGContext, videoRect rect: CGRect) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
        ctx.setLineWidth(0.8)

        for i in 1...2 {
            let x = rect.minX + rect.width * CGFloat(i) / 3.0
            let y = rect.minY + rect.height * CGFloat(i) / 3.0
            ctx.move(to: CGPoint(x: x, y: rect.minY))
            ctx.addLine(to: CGPoint(x: x, y: rect.maxY))
            ctx.move(to: CGPoint(x: rect.minX, y: y))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        ctx.strokePath()

        // Center crosshair
        let cx = rect.midX
        let cy = rect.midY
        let arm: CGFloat = 10
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.65).cgColor)
        ctx.setLineWidth(1.2)
        ctx.move(to: CGPoint(x: cx - arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - arm))
        ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawSensorBorder(ctx: CGContext, videoRect rect: CGRect) {
        let inset = rect.insetBy(dx: 0.5, dy: 0.5)
        ctx.saveGState()

        // Subtle outer perimeter line
        ctx.setStrokeColor(NSColor(calibratedRed: 0.25, green: 0.86, blue: 0.56, alpha: 0.5).cgColor)
        ctx.setLineWidth(1.0)
        ctx.stroke(inset)

        // Bright corner L-brackets to clearly emphasize true sensor bounds
        let bracket = min(22.0, min(rect.width, rect.height) * 0.12)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.28, green: 0.94, blue: 0.62, alpha: 0.95).cgColor)
        ctx.setLineWidth(2.2)
        ctx.setLineCap(.square)

        let corners: [(CGPoint, CGPoint, CGPoint)] = [
            (CGPoint(x: inset.minX, y: inset.minY + bracket), CGPoint(x: inset.minX, y: inset.minY), CGPoint(x: inset.minX + bracket, y: inset.minY)),
            (CGPoint(x: inset.maxX - bracket, y: inset.minY), CGPoint(x: inset.maxX, y: inset.minY), CGPoint(x: inset.maxX, y: inset.minY + bracket)),
            (CGPoint(x: inset.minX, y: inset.maxY - bracket), CGPoint(x: inset.minX, y: inset.maxY), CGPoint(x: inset.minX + bracket, y: inset.maxY)),
            (CGPoint(x: inset.maxX - bracket, y: inset.maxY), CGPoint(x: inset.maxX, y: inset.maxY), CGPoint(x: inset.maxX, y: inset.maxY - bracket))
        ]
        for (a, b, c) in corners {
            ctx.move(to: a)
            ctx.addLine(to: b)
            ctx.addLine(to: c)
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawDimensionLabels(ctx: CGContext, videoRect rect: CGRect) {
        let widthText = "\(frameWidth) px"
        let heightText = "\(frameHeight) px"
        let badgeBG = NSColor.black.withAlphaComponent(0.68)
        let badgeBorder = NSColor(calibratedRed: 0.28, green: 0.94, blue: 0.62, alpha: 0.45)
        let textColor = NSColor(calibratedRed: 0.72, green: 1.0, blue: 0.85, alpha: 1.0)

        // Bottom-center width label (outside margin when letterboxed, otherwise just inside)
        let marginBottom = rect.minY - bounds.minY
        let yBottom = marginBottom >= 26 ? rect.minY - 22 : rect.minY + 10
        if cropGuide == .none {
            drawPill(text: widthText, centerX: rect.midX, y: yBottom, background: badgeBG, border: badgeBorder, textColor: textColor)
        }

        // Left-center height label (vertical midpoint inside left edge or outside margin if room)
        let marginLeft = rect.minX - bounds.minX
        let hCenterX = marginLeft >= 68 ? rect.minX - 36 : rect.minX + 38
        drawPill(text: heightText, centerX: hCenterX, y: rect.midY - 9, background: badgeBG, border: badgeBorder, textColor: textColor)
    }

    private func drawPill(
        text: String,
        centerX: CGFloat,
        y: CGFloat,
        background: NSColor,
        border: NSColor,
        textColor: NSColor
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: textColor
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let padX: CGFloat = 7
        let padY: CGFloat = 3
        let pillRect = CGRect(
            x: centerX - textSize.width / 2 - padX,
            y: y,
            width: textSize.width + padX * 2,
            height: textSize.height + padY * 2
        )

        let path = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)
        background.setFill()
        path.fill()
        border.setStroke()
        path.lineWidth = 0.8
        path.stroke()

        attrStr.draw(at: NSPoint(x: pillRect.minX + padX, y: pillRect.minY + padY))
    }
}
