import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import Vision

// MARK: - Models

struct FormatFootprint: Identifiable, Equatable {
    let id: String
    let label: String
    let colorIndex: Int
    /// Normalized rectangle inside the current stitched canvas (0...1, origin top-left)
    let normalizedRect: CGRect
}

struct SensorMapSnapshot {
    var mapImage: CGImage?
    var canvasWidth: Int = 0
    var canvasHeight: Int = 0
    var isActive: Bool = false
    var isSweepingFormats: Bool = false
    var hasBaseFrame: Bool = false
    var stitchedFrames: Int = 0
    var acceptedMatches: Int = 0
    var totalKeypoints: Int = 0
    var currentFrameScale: Double = 1.0
    /// Normalized inside canvas (0...1, origin top-left)
    var currentFrameBox: CGRect?
    var footprints: [FormatFootprint] = []
    var baselineWidth: Double = 0
    var baselineHeight: Double = 0
    /// Extent of revealed (non-empty) pixels in canvas coordinates
    var revealedBounds: CGRect = .zero
    /// Percentage of the bounding box actually observed
    var coveragePercent: Double = 0
    /// Approximate width / height / area relative to baseline frame
    var widthMultiplier: Double = 1.0
    var heightMultiplier: Double = 1.0
    var areaMultiplier: Double = 1.0
    /// Equivalent pixel dimensions at original baseline resolution
    var equivalentWidthPx: Int = 0
    var equivalentHeightPx: Int = 0
    var statusText: String = "Ready — click Sweep Formats or Start Pan Map."
}

// MARK: - Internal Geometry / Feature Types

private struct Keypoint {
    let x: Float // in match-scale pixels relative to frame
    let y: Float
    let score: Float
    let patch: [Float] // ZNCC-normalized patch of length patchSize*patchSize
}

private struct CanvasAnchor {
    var x: Float // in canvas pixels (working resolution)
    var y: Float
    let patch: [Float] // ZNCC-normalized at match scale
    let matchScalePerCanvas: Float // scale used when patch was extracted
}

private struct SimilarityTransform {
    /// Maps frame working-res coordinates (fx, fy) -> canvas coordinates (cx, cy):
    ///   cx = scale * fx + tx
    ///   cy = scale * fy + ty
    var scale: Float
    var tx: Float
    var ty: Float
}

private struct RawFootprint {
    let id: String
    let label: String
    let colorIndex: Int
    /// In canvas pixel coordinates (origin top-left)
    let rect: CGRect
}

// MARK: - Sensor Map Stitcher

/// Stitches panning/zooming frames (e.g. from macOS Center Stage or switching aspect-ratio formats)
/// into a single expanding 2D canvas using Vision person segmentation + ZNCC corner matching +
/// RANSAC upright similarity alignment `(scale, tx, ty)`.
final class SensorMapStitcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.fullviewcam.stitcher", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let onUpdate: @Sendable (SensorMapSnapshot) -> Void

    // Tuning constants
    private let matchWidth = 320
    private let workingWidth = 960
    private let maxCanvasDim = 3400
    private let patchRadius = 4 // 9x9 patch
    private let minInliers = 8
    private let maxAnchorCount = 1100

    // State (queue-confined)
    private var isActive = false
    private var isSweepingFormats = false
    private var excludePeople = true
    private var lastProcessTime: CFAbsoluteTime = 0
    private let minInterval: CFAbsoluteTime = 0.14 // ~7 Hz max

    // Canvas buffers (RGBA8 premultiplied, origin top-left)
    private var canvasW = 0
    private var canvasH = 0
    private var canvasRGBA: [UInt8] = []
    private var canvasWeight: [UInt16] = [] // 0 = empty, >0 = observed weight
    private var canvasHasPersonOnly: [UInt8] = [] // 1 if filled only with person pixels so static bg can replace it
    private var baselineW = 0
    private var baselineH = 0
    private var baselineOrigW = 0
    private var baselineOrigH = 0
    private var lastFrameWorkW = 0
    private var lastFrameWorkH = 0
    private var hasBaseFrame = false

    // Alignment state
    private var anchors: [CanvasAnchor] = []
    private var lastTransform: SimilarityTransform?
    private var stitchedFrames = 0
    private var lastInliers = 0
    private var lastKeypointCount = 0
    private var rawFootprints: [RawFootprint] = []
    private var statusText = "Ready — click Sweep Formats or Start Pan Map."

    // Pending format label (set during Format Sweep)
    private var pendingFootprint: (id: String, label: String, colorIndex: Int)?
    private var pendingFootprintCallback: (@Sendable (Bool) -> Void)?

    init(onUpdate: @escaping @Sendable (SensorMapSnapshot) -> Void) {
        self.onUpdate = onUpdate
    }

    // MARK: - Public Controls

    func setActive(_ active: Bool, sweeping: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isActive = active
            self.isSweepingFormats = sweeping
            if active && !self.hasBaseFrame {
                self.statusText = sweeping ? "Sweeping formats…" : "Waiting for first frame…"
            } else if !active {
                self.statusText = self.hasBaseFrame ? "Paused — \(self.stitchedFrames) frame(s) mapped." : "Paused."
            }
            self.emitSnapshot()
        }
    }

    func setExcludePeople(_ exclude: Bool) {
        queue.async { [weak self] in
            self?.excludePeople = exclude
        }
    }

    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.canvasW = 0
            self.canvasH = 0
            self.canvasRGBA = []
            self.canvasWeight = []
            self.canvasHasPersonOnly = []
            self.hasBaseFrame = false
            self.anchors = []
            self.lastTransform = nil
            self.stitchedFrames = 0
            self.lastInliers = 0
            self.lastKeypointCount = 0
            self.rawFootprints = []
            self.baselineW = 0
            self.baselineH = 0
            self.baselineOrigW = 0
            self.baselineOrigH = 0
            self.lastFrameWorkW = 0
            self.lastFrameWorkH = 0
            self.pendingFootprint = nil
            self.pendingFootprintCallback = nil
            self.statusText = self.isActive ? "Reset — waiting for anchor frame…" : "Cleared — click Start Pan Map or Sweep Formats."
            self.emitSnapshot()
        }
    }

    /// Requests the very next processed frame to be aligned and stamped with a colored footprint label.
    func captureFootprint(
        id: String,
        label: String,
        colorIndex: Int,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingFootprint = (id, label, colorIndex)
            self.pendingFootprintCallback = completion
            self.lastProcessTime = 0
            self.statusText = "Capturing \(label)…"
            self.emitSnapshot()
        }
    }

    func clearPendingFootprint() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingFootprint = nil
            self.pendingFootprintCallback = nil
        }
    }

    func currentMapCGImage() -> CGImage? {
        queue.sync {
            renderCanvasImage()
        }
    }

    /// Entry point called from the sample buffer queue. Drops frames immediately if busy or throttled.
    func ingestFrame(_ pixelBuffer: CVPixelBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        // Fast check without blocking sample queue
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isActive || self.pendingFootprint != nil else { return }
            if self.pendingFootprint == nil && (now - self.lastProcessTime) < self.minInterval {
                return
            }
            self.lastProcessTime = now
            self.processFrame(pixelBuffer)
        }
    }

    // MARK: - Core Processing Pipeline

    private func processFrame(_ buffer: CVPixelBuffer) {
        let origW = CVPixelBufferGetWidth(buffer)
        let origH = CVPixelBufferGetHeight(buffer)
        guard origW > 32, origH > 32 else { return }

        // Render working-res RGBA (top-left origin)
        let workScale = min(1.0, Double(workingWidth) / Double(max(origW, origH)))
        let workW = max(64, Int((Double(origW) * workScale).rounded()))
        let workH = max(64, Int((Double(origH) * workScale).rounded()))

        guard let workRGBA = renderRGBA(from: buffer, width: workW, height: workH) else {
            if pendingFootprint != nil {
                pendingFootprint = nil
                let cb = pendingFootprintCallback
                pendingFootprintCallback = nil
                cb?(false)
            }
            return
        }

        // Build match-res grayscale buffer (slightly blurred for subpixel & scale-tolerant ZNCC matching)
        let mScale = min(1.0, Double(matchWidth) / Double(max(workW, workH)))
        let mW = max(48, Int((Double(workW) * mScale).rounded()))
        let mH = max(48, Int((Double(workH) * mScale).rounded()))
        let rawGray = downsampleGrayscale(rgba: workRGBA, srcW: workW, srcH: workH, dstW: mW, dstH: mH)
        let gray = gaussianBlur3x3(rawGray, w: mW, h: mH)

        // Optional person segmentation mask (at match resolution)
        var personMask: [Bool]?
        if excludePeople {
            personMask = computePersonMask(from: buffer, width: mW, height: mH)
        }

        // Convert personMask to working resolution when compositing
        let workPersonMask = personMask.map { upsampleBoolMask($0, srcW: mW, srcH: mH, dstW: workW, dstH: workH) }

        // First frame initializes canvas
        if !hasBaseFrame {
            initCanvas(
                workRGBA: workRGBA,
                workW: workW,
                workH: workH,
                origW: origW,
                origH: origH,
                workPersonMask: workPersonMask
            )
            let kps = extractKeypoints(gray: gray, w: mW, h: mH, personMask: personMask, maxCount: 200)
            let tf = SimilarityTransform(
                scale: 1.0,
                tx: Float((canvasW - workW) / 2),
                ty: Float((canvasH - workH) / 2)
            )
            lastTransform = tf
            lastFrameWorkW = workW
            lastFrameWorkH = workH
            lastKeypointCount = kps.count
            lastInliers = kps.count
            stitchedFrames = 1
            addAnchors(from: kps, matchW: mW, workW: workW, transform: tf)

            if let fp = pendingFootprint {
                let rect = CGRect(x: CGFloat(tf.tx), y: CGFloat(tf.ty), width: CGFloat(workW), height: CGFloat(workH))
                upsertFootprint(id: fp.id, label: fp.label, colorIndex: fp.colorIndex, rect: rect)
                pendingFootprint = nil
                let cb = pendingFootprintCallback
                pendingFootprintCallback = nil
                statusText = isSweepingFormats
                    ? "Base frame captured (\(origW)×\(origH))."
                    : "Anchor locked! Slowly move left, right, up, down & back."
                emitSnapshot()
                cb?(true)
                return
            }

            statusText = isSweepingFormats
                ? "Base frame captured (\(origW)×\(origH))."
                : "Anchor locked! Slowly move left, right, up, down & back."
            emitSnapshot()
            return
        }

        // Extract static background keypoints from new frame
        let kps = extractKeypoints(gray: gray, w: mW, h: mH, personMask: personMask, maxCount: 180)
        lastKeypointCount = kps.count
        guard kps.count >= minInliers else {
            if pendingFootprint != nil {
                pendingFootprint = nil
                let cb = pendingFootprintCallback
                pendingFootprintCallback = nil
                cb?(false)
            }
            statusText = "Too few static background features — move slightly or disable 'Exclude Me'."
            emitSnapshot()
            return
        }

        // Match against canvas anchors (with local prediction first, then multi-scale global fallback)
        let matchScalePerWork = Float(mW) / Float(workW)
        let predicted = lastTransform ?? SimilarityTransform(
            scale: 1.0,
            tx: Float((canvasW - workW) / 2),
            ty: Float((canvasH - workH) / 2)
        )

        var fit = estimateSimilarityTransform(
            keypoints: kps,
            matchScalePerWork: matchScalePerWork,
            anchors: anchors,
            predicted: predicted,
            workW: workW,
            workH: workH,
            allowGlobal: true
        )

        // Multi-scale fallback for aspect-ratio switches (e.g. 1:1 -> 16:9 / 9:16) or large Center Stage zoom jumps
        if fit == nil {
            let probeScales: [Float] = [1.20, 0.83, 1.40, 0.72]
            for ps in probeScales {
                let sw = max(48, Int((Float(mW) * ps).rounded()))
                let sh = max(48, Int((Float(mH) * ps).rounded()))
                if sw > 600 || sh > 600 { continue }
                let sRaw = downsampleGrayscale(rgba: workRGBA, srcW: workW, srcH: workH, dstW: sw, dstH: sh)
                let sGray = gaussianBlur3x3(sRaw, w: sw, h: sh)
                let sMask = personMask.map { upsampleBoolMask($0, srcW: mW, srcH: mH, dstW: sw, dstH: sh) }
                let sKps = extractKeypoints(gray: sGray, w: sw, h: sh, personMask: sMask, maxCount: 150)
                if sKps.count < minInliers { continue }
                let sMatchScalePerWork = Float(sw) / Float(workW)
                if let found = estimateSimilarityTransform(
                    keypoints: sKps,
                    matchScalePerWork: sMatchScalePerWork,
                    anchors: anchors,
                    predicted: predicted,
                    workW: workW,
                    workH: workH,
                    allowGlobal: true
                ) {
                    fit = found
                    lastKeypointCount = sKps.count
                    break
                }
            }
        }

        guard let (tf, inlierCount) = fit else {
            lastInliers = 0
            if pendingFootprint != nil {
                pendingFootprint = nil
                let cb = pendingFootprintCallback
                pendingFootprintCallback = nil
                cb?(false)
            }
            statusText = "Lost alignment briefly — move more slowly across textured room background."
            emitSnapshot()
            return
        }

        lastInliers = inlierCount
        lastTransform = tf

        // Expand canvas if the aligned frame extends beyond current bounds
        let adjustedTF = ensureCanvasFits(frameW: workW, frameH: workH, transform: tf)
        lastTransform = adjustedTF
        lastFrameWorkW = workW
        lastFrameWorkH = workH

        // Composite onto canvas
        compositeFrame(
            workRGBA: workRGBA,
            workW: workW,
            workH: workH,
            workPersonMask: workPersonMask,
            transform: adjustedTF
        )

        // Add fresh anchors for newly uncovered areas so panning can continue arbitrarily far
        addAnchors(from: kps, matchW: mW, workW: workW, transform: adjustedTF)

        stitchedFrames += 1

        if let fp = pendingFootprint {
            let rect = CGRect(
                x: CGFloat(adjustedTF.tx),
                y: CGFloat(adjustedTF.ty),
                width: CGFloat(workW) * CGFloat(adjustedTF.scale),
                height: CGFloat(workH) * CGFloat(adjustedTF.scale)
            )
            upsertFootprint(id: fp.id, label: fp.label, colorIndex: fp.colorIndex, rect: rect)
            pendingFootprint = nil
            let cb = pendingFootprintCallback
            pendingFootprintCallback = nil
            statusText = isSweepingFormats
                ? "Aligned \(origW)×\(origH) (\(inlierCount) bg matches)."
                : "Tracking live (\(inlierCount) bg matches) — keep moving to uncover more."
            emitSnapshot()
            cb?(true)
            return
        }

        statusText = isSweepingFormats
            ? "Aligned \(origW)×\(origH) (\(inlierCount) bg matches)."
            : "Tracking live (\(inlierCount) bg matches) — keep moving to uncover more."
        emitSnapshot()
    }

    // MARK: - Canvas Init / Expansion / Compositing

    private func initCanvas(
        workRGBA: [UInt8],
        workW: Int,
        workH: Int,
        origW: Int,
        origH: Int,
        workPersonMask: [Bool]?
    ) {
        baselineW = workW
        baselineH = workH
        baselineOrigW = origW
        baselineOrigH = origH

        // Give initial breathing room around the frame to minimize reallocations
        let initW = min(maxCanvasDim, Int(Double(workW) * 1.6))
        let initH = min(maxCanvasDim, Int(Double(workH) * 1.6))
        canvasW = initW
        canvasH = initH
        canvasRGBA = [UInt8](repeating: 0, count: initW * initH * 4)
        canvasWeight = [UInt16](repeating: 0, count: initW * initH)
        canvasHasPersonOnly = [UInt8](repeating: 0, count: initW * initH)
        hasBaseFrame = true

        let startTF = SimilarityTransform(
            scale: 1.0,
            tx: Float((initW - workW) / 2),
            ty: Float((initH - workH) / 2)
        )
        compositeFrame(
            workRGBA: workRGBA,
            workW: workW,
            workH: workH,
            workPersonMask: workPersonMask,
            transform: startTF
        )
    }

    private func ensureCanvasFits(frameW: Int, frameH: Int, transform tf: SimilarityTransform) -> SimilarityTransform {
        let minX = Int(floor(tf.tx))
        let minY = Int(floor(tf.ty))
        let maxX = Int(ceil(tf.tx + Float(frameW) * tf.scale))
        let maxY = Int(ceil(tf.ty + Float(frameH) * tf.scale))

        let padLeft = minX < 0 ? min(-minX + 120, maxCanvasDim - canvasW) : 0
        let padTop = minY < 0 ? min(-minY + 120, maxCanvasDim - canvasH) : 0
        let remainingW = max(0, maxCanvasDim - canvasW - padLeft)
        let remainingH = max(0, maxCanvasDim - canvasH - padTop)
        let padRight = maxX > canvasW ? min(maxX - canvasW + 120, remainingW) : 0
        let padBottom = maxY > canvasH ? min(maxY - canvasH + 120, remainingH) : 0

        if padLeft == 0 && padTop == 0 && padRight == 0 && padBottom == 0 {
            return tf
        }

        let newW = canvasW + padLeft + padRight
        let newH = canvasH + padTop + padBottom
        var newRGBA = [UInt8](repeating: 0, count: newW * newH * 4)
        var newWeight = [UInt16](repeating: 0, count: newW * newH)
        var newPersonOnly = [UInt8](repeating: 0, count: newW * newH)

        for y in 0..<canvasH {
            let dstY = y + padTop
            let srcRow = y * canvasW
            let dstRow = dstY * newW + padLeft
            newRGBA.replaceSubrange((dstRow * 4)..<((dstRow + canvasW) * 4), with: canvasRGBA[(srcRow * 4)..<((srcRow + canvasW) * 4)])
            newWeight.replaceSubrange(dstRow..<(dstRow + canvasW), with: canvasWeight[srcRow..<(srcRow + canvasW)])
            newPersonOnly.replaceSubrange(dstRow..<(dstRow + canvasW), with: canvasHasPersonOnly[srcRow..<(srcRow + canvasW)])
        }

        canvasW = newW
        canvasH = newH
        canvasRGBA = newRGBA
        canvasWeight = newWeight
        canvasHasPersonOnly = newPersonOnly

        // Shift stored anchors & footprints
        let fLeft = Float(padLeft)
        let fTop = Float(padTop)
        for i in 0..<anchors.count {
            anchors[i].x += fLeft
            anchors[i].y += fTop
        }
        rawFootprints = rawFootprints.map { fp in
            RawFootprint(
                id: fp.id,
                label: fp.label,
                colorIndex: fp.colorIndex,
                rect: fp.rect.offsetBy(dx: CGFloat(padLeft), dy: CGFloat(padTop))
            )
        }

        return SimilarityTransform(scale: tf.scale, tx: tf.tx + fLeft, ty: tf.ty + fTop)
    }

    private func compositeFrame(
        workRGBA: [UInt8],
        workW: Int,
        workH: Int,
        workPersonMask: [Bool]?,
        transform tf: SimilarityTransform
    ) {
        let invScale = 1.0 / max(tf.scale, 0.001)
        let dstMinX = max(0, Int(floor(tf.tx)))
        let dstMinY = max(0, Int(floor(tf.ty)))
        let dstMaxX = min(canvasW - 1, Int(ceil(tf.tx + Float(workW) * tf.scale)))
        let dstMaxY = min(canvasH - 1, Int(ceil(tf.ty + Float(workH) * tf.scale)))

        guard dstMaxX >= dstMinX, dstMaxY >= dstMinY else { return }

        for cy in dstMinY...dstMaxY {
            let fy = (Float(cy) - tf.ty) * invScale
            let sy = Int(fy.rounded())
            if sy < 0 || sy >= workH { continue }
            let srcRow = sy * workW
            let dstRow = cy * canvasW

            for cx in dstMinX...dstMaxX {
                let fx = (Float(cx) - tf.tx) * invScale
                let sx = Int(fx.rounded())
                if sx < 0 || sx >= workW { continue }

                let sIdx = srcRow + sx
                let dIdx = dstRow + cx
                let isPerson = workPersonMask?[sIdx] ?? false
                let existingWeight = canvasWeight[dIdx]

                // Never overwrite known static background with a moving person pixel
                if isPerson && existingWeight > 0 && canvasHasPersonOnly[dIdx] == 0 {
                    continue
                }

                let sp = sIdx * 4
                let dp = dIdx * 4
                let sr = workRGBA[sp]
                let sg = workRGBA[sp + 1]
                let sb = workRGBA[sp + 2]

                if existingWeight == 0 || (!isPerson && canvasHasPersonOnly[dIdx] == 1) {
                    canvasRGBA[dp] = sr
                    canvasRGBA[dp + 1] = sg
                    canvasRGBA[dp + 2] = sb
                    canvasRGBA[dp + 3] = 255
                    canvasWeight[dIdx] = 1
                    canvasHasPersonOnly[dIdx] = isPerson ? 1 : 0
                } else if existingWeight < 8 && !isPerson {
                    // Gentle running average to suppress sensor noise and blend exposure edges
                    let w = Float(existingWeight)
                    let inv = 1.0 / (w + 1.0)
                    canvasRGBA[dp] = UInt8((Float(canvasRGBA[dp]) * w + Float(sr)) * inv)
                    canvasRGBA[dp + 1] = UInt8((Float(canvasRGBA[dp + 1]) * w + Float(sg)) * inv)
                    canvasRGBA[dp + 2] = UInt8((Float(canvasRGBA[dp + 2]) * w + Float(sb)) * inv)
                    canvasRGBA[dp + 3] = 255
                    canvasWeight[dIdx] = existingWeight + 1
                    canvasHasPersonOnly[dIdx] = 0
                }
            }
        }
    }

    // MARK: - Feature Extraction & RANSAC Similarity Alignment

    private func extractKeypoints(
        gray: [Float],
        w: Int,
        h: Int,
        personMask: [Bool]?,
        maxCount: Int
    ) -> [Keypoint] {
        let margin = patchRadius + 3
        guard w > margin * 2 + 4, h > margin * 2 + 4 else { return [] }

        // Simple Shi-Tomasi-like corner response (min eigenvalue of 2x2 structure tensor over 3x3 window)
        var scores = [Float](repeating: 0, count: w * h)
        for y in margin..<(h - margin) {
            let row = y * w
            for x in margin..<(w - margin) {
                let idx = row + x
                if let mask = personMask, mask[idx] { continue }

                // Also skip if any pixel inside the patch is masked (so silhouette edges aren't features)
                if let mask = personMask {
                    var blocked = false
                    outer: for py in -patchRadius...patchRadius {
                        let mRow = (y + py) * w
                        for px in -patchRadius...patchRadius {
                            if mask[mRow + x + px] {
                                blocked = true
                                break outer
                            }
                        }
                    }
                    if blocked { continue }
                }

                var ixx: Float = 0
                var iyy: Float = 0
                var ixy: Float = 0
                for wy in -1...1 {
                    let wyRow = (y + wy) * w
                    for wx in -1...1 {
                        let c = wyRow + x + wx
                        let gx = gray[c + 1] - gray[c - 1]
                        let gy = gray[c + w] - gray[c - w]
                        ixx += gx * gx
                        iyy += gy * gy
                        ixy += gx * gy
                    }
                }
                let trace = ixx + iyy
                let disc = sqrt(max(0, (ixx - iyy) * (ixx - iyy) + 4 * ixy * ixy))
                let lambdaMin = 0.5 * (trace - disc)
                if lambdaMin > 0.0025 {
                    scores[idx] = lambdaMin
                }
            }
        }

        // Grid-stratified non-maximum selection for well-spread features across the room
        let gridCols = 10
        let gridRows = 8
        let cellW = max(1, (w - margin * 2) / gridCols)
        let cellH = max(1, (h - margin * 2) / gridRows)
        let perCell = max(1, (maxCount + gridCols * gridRows - 1) / (gridCols * gridRows))

        var candidates: [(x: Int, y: Int, score: Float)] = []
        candidates.reserveCapacity(maxCount)

        for gy in 0..<gridRows {
            let y0 = margin + gy * cellH
            let y1 = min(h - margin, y0 + cellH)
            for gx in 0..<gridCols {
                let x0 = margin + gx * cellW
                let x1 = min(w - margin, x0 + cellW)
                var cellBest: [(x: Int, y: Int, score: Float)] = []
                for y in y0..<y1 {
                    let row = y * w
                    for x in x0..<x1 {
                        let s = scores[row + x]
                        if s <= 0 { continue }
                        // Strict local 3x3 peak check so corner lands on same subpixel across frames
                        if s >= scores[row + x - 1] && s > scores[row + x + 1] &&
                            s >= scores[row - w + x] && s > scores[row + w + x] {
                            cellBest.append((x, y, s))
                        }
                    }
                }
                cellBest.sort { $0.score > $1.score }
                for item in cellBest.prefix(perCell) {
                    candidates.append(item)
                }
            }
        }

        candidates.sort { $0.score > $1.score }
        var keypoints: [Keypoint] = []
        keypoints.reserveCapacity(min(candidates.count, maxCount))
        for c in candidates.prefix(maxCount) {
            if let patch = extractNormalizedPatch(gray: gray, w: w, cx: c.x, cy: c.y) {
                keypoints.append(Keypoint(x: Float(c.x), y: Float(c.y), score: c.score, patch: patch))
            }
        }
        return keypoints
    }

    private func extractNormalizedPatch(gray: [Float], w: Int, cx: Int, cy: Int) -> [Float]? {
        let side = patchRadius * 2 + 1
        let n = side * side
        var patch = [Float](repeating: 0, count: n)
        var sum: Float = 0
        var idx = 0
        for dy in -patchRadius...patchRadius {
            let row = (cy + dy) * w
            for dx in -patchRadius...patchRadius {
                let v = gray[row + cx + dx]
                patch[idx] = v
                sum += v
                idx += 1
            }
        }
        let mean = sum / Float(n)
        var sq: Float = 0
        for i in 0..<n {
            let d = patch[i] - mean
            patch[i] = d
            sq += d * d
        }
        let norm = sqrt(sq)
        if norm < 0.08 { return nil } // Low-contrast patch
        let inv = 1.0 / norm
        for i in 0..<n { patch[i] *= inv }
        return patch
    }

    private func addAnchors(from keypoints: [Keypoint], matchW: Int, workW: Int, transform tf: SimilarityTransform) {
        let workPerMatch = Float(workW) / Float(matchW)
        let matchScalePerCanvas = (Float(matchW) / Float(workW)) / max(tf.scale, 0.001)
        let minSpacing: Float = 18.0 * workPerMatch * tf.scale // roughly ~55 canvas px spacing

        for kp in keypoints {
            let fx = kp.x * workPerMatch
            let fy = kp.y * workPerMatch
            let cx = tf.scale * fx + tf.tx
            let cy = tf.scale * fy + tf.ty

            var tooClose = false
            for existing in anchors {
                let dx = existing.x - cx
                let dy = existing.y - cy
                if dx * dx + dy * dy < minSpacing * minSpacing {
                    tooClose = true
                    break
                }
            }
            if !tooClose {
                anchors.append(CanvasAnchor(
                    x: cx,
                    y: cy,
                    patch: kp.patch,
                    matchScalePerCanvas: matchScalePerCanvas
                ))
            }
        }

        // Keep anchor pool bounded (retain oldest well-established + newest spread)
        if anchors.count > maxAnchorCount {
            anchors.removeFirst(anchors.count - maxAnchorCount)
        }
    }

    private func estimateSimilarityTransform(
        keypoints: [Keypoint],
        matchScalePerWork: Float,
        anchors: [CanvasAnchor],
        predicted: SimilarityTransform,
        workW: Int,
        workH: Int,
        allowGlobal: Bool = true
    ) -> (SimilarityTransform, Int)? {
        guard anchors.count >= minInliers else { return nil }
        let workPerMatch = 1.0 / matchScalePerWork

        // Match each keypoint against nearby anchors (generous search radius to handle rapid Center Stage pan)
        let searchRadius: Float = Float(max(workW, workH)) * 0.42
        let searchRadiusSq = searchRadius * searchRadius

        var matches: [(fx: Float, fy: Float, cx: Float, cy: Float, corr: Float)] = []
        matches.reserveCapacity(keypoints.count)

        for kp in keypoints {
            let fx = kp.x * workPerMatch
            let fy = kp.y * workPerMatch
            let predX = predicted.scale * fx + predicted.tx
            let predY = predicted.scale * fy + predicted.ty

            var bestCorr: Float = -1
            var secondCorr: Float = -1
            var bestAnchor: CanvasAnchor?

            for anchor in anchors {
                let dx = anchor.x - predX
                let dy = anchor.y - predY
                if dx * dx + dy * dy > searchRadiusSq { continue }

                var dot: Float = 0
                let ap = anchor.patch
                let kpPatch = kp.patch
                for i in 0..<kpPatch.count {
                    dot += kpPatch[i] * ap[i]
                }
                if dot > bestCorr {
                    secondCorr = bestCorr
                    bestCorr = dot
                    bestAnchor = anchor
                } else if dot > secondCorr {
                    secondCorr = dot
                }
            }

            // Require strong ZNCC correlation & distinctiveness margin
            if let anchor = bestAnchor, bestCorr > 0.70 && (bestCorr - secondCorr) > 0.03 {
                matches.append((fx, fy, anchor.x, anchor.y, bestCorr))
            }
        }

        // Fallback: if local window failed (e.g., sudden format switch to a very different aspect ratio), do global match
        if allowGlobal && matches.count < minInliers {
            matches.removeAll(keepingCapacity: true)
            for kp in keypoints {
                let fx = kp.x * workPerMatch
                let fy = kp.y * workPerMatch
                var bestCorr: Float = -1
                var secondCorr: Float = -1
                var bestAnchor: CanvasAnchor?
                for anchor in anchors {
                    var dot: Float = 0
                    let ap = anchor.patch
                    let kpPatch = kp.patch
                    for i in 0..<kpPatch.count {
                        dot += kpPatch[i] * ap[i]
                    }
                    if dot > bestCorr {
                        secondCorr = bestCorr
                        bestCorr = dot
                        bestAnchor = anchor
                    } else if dot > secondCorr {
                        secondCorr = dot
                    }
                }
                if let anchor = bestAnchor, bestCorr > 0.72 && (bestCorr - secondCorr) > 0.03 {
                    matches.append((fx, fy, anchor.x, anchor.y, bestCorr))
                }
            }
        }

        guard matches.count >= minInliers else { return nil }

        // Deterministic 2-point RANSAC for upright similarity (scale, tx, ty)
        let reprojThresh: Float = max(8.0, Float(workW) * 0.015)
        let threshSq = reprojThresh * reprojThresh
        let iterations = min(220, max(60, matches.count * 3))
        var bestInliers: [Int] = []

        var rngState: UInt64 = 0x9E3779B97F4A7C15
        func nextIndex(_ count: Int) -> Int {
            rngState ^= rngState << 13
            rngState ^= rngState >> 7
            rngState ^= rngState << 17
            return Int(rngState % UInt64(count))
        }

        for _ in 0..<iterations {
            let i = nextIndex(matches.count)
            let j = nextIndex(matches.count)
            if i == j { continue }
            let a = matches[i]
            let b = matches[j]

            let dfx = b.fx - a.fx
            let dfy = b.fy - a.fy
            let fDist = sqrt(dfx * dfx + dfy * dfy)
            if fDist < Float(workW) * 0.08 { continue } // Avoid tiny-baseline scale noise

            let dcx = b.cx - a.cx
            let dcy = b.cy - a.cy
            let cDist = sqrt(dcx * dcx + dcy * dcy)
            let s = cDist / fDist
            if s < 0.35 || s > 2.8 { continue }

            // Check orientation sanity (must be upright, dot product positive)
            if (dfx * dcx + dfy * dcy) <= 0.85 * fDist * cDist { continue }

            let tx = 0.5 * ((a.cx - s * a.fx) + (b.cx - s * b.fx))
            let ty = 0.5 * ((a.cy - s * a.fy) + (b.cy - s * b.fy))

            var inliers: [Int] = []
            for idx in 0..<matches.count {
                let m = matches[idx]
                let ex = (s * m.fx + tx) - m.cx
                let ey = (s * m.fy + ty) - m.cy
                if ex * ex + ey * ey <= threshSq {
                    inliers.append(idx)
                }
            }
            if inliers.count > bestInliers.count {
                bestInliers = inliers
            }
        }

        guard bestInliers.count >= minInliers else { return nil }

        // Least-squares refinement over all inliers
        var meanFX: Float = 0, meanFY: Float = 0
        var meanCX: Float = 0, meanCY: Float = 0
        for idx in bestInliers {
            let m = matches[idx]
            meanFX += m.fx
            meanFY += m.fy
            meanCX += m.cx
            meanCY += m.cy
        }
        let invN = 1.0 / Float(bestInliers.count)
        meanFX *= invN; meanFY *= invN; meanCX *= invN; meanCY *= invN

        var num: Float = 0
        var den: Float = 0
        for idx in bestInliers {
            let m = matches[idx]
            let dfx = m.fx - meanFX
            let dfy = m.fy - meanFY
            let dcx = m.cx - meanCX
            let dcy = m.cy - meanCY
            num += dfx * dcx + dfy * dcy
            den += dfx * dfx + dfy * dfy
        }
        guard den > 1.0 else { return nil }
        let s = num / den
        if s < 0.35 || s > 2.8 { return nil }

        let tx = meanCX - s * meanFX
        let ty = meanCY - s * meanFY

        // Verify healthy spatial spread of inliers
        var minIX = Float.greatestFiniteMagnitude, maxIX: Float = 0
        var minIY = Float.greatestFiniteMagnitude, maxIY: Float = 0
        for idx in bestInliers {
            let m = matches[idx]
            minIX = min(minIX, m.fx); maxIX = max(maxIX, m.fx)
            minIY = min(minIY, m.fy); maxIY = max(maxIY, m.fy)
        }
        if (maxIX - minIX) < Float(workW) * 0.16 && (maxIY - minIY) < Float(workH) * 0.16 {
            return nil
        }

        return (SimilarityTransform(scale: s, tx: tx, ty: ty), bestInliers.count)
    }

    // MARK: - Footprints & Image Helpers

    private func upsertFootprint(id: String, label: String, colorIndex: Int, rect: CGRect) {
        if let idx = rawFootprints.firstIndex(where: { $0.id == id }) {
            rawFootprints[idx] = RawFootprint(id: id, label: label, colorIndex: colorIndex, rect: rect)
        } else {
            rawFootprints.append(RawFootprint(id: id, label: label, colorIndex: colorIndex, rect: rect))
        }
    }

    private func renderRGBA(from buffer: CVPixelBuffer, width: Int, height: Int) -> [UInt8]? {
        var ciImage = CIImage(cvPixelBuffer: buffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let sx = CGFloat(width) / extent.width
        let sy = CGFloat(height) / extent.height
        ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        guard let cg = ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height)) else {
            return nil
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return rgba
    }

    private func downsampleGrayscale(rgba: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        var gray = [Float](repeating: 0, count: dstW * dstH)
        let sx = Float(srcW) / Float(dstW)
        let sy = Float(srcH) / Float(dstH)
        for y in 0..<dstH {
            let srcY = min(srcH - 1, Int((Float(y) + 0.5) * sy))
            let sRow = srcY * srcW
            let dRow = y * dstW
            for x in 0..<dstW {
                let srcX = min(srcW - 1, Int((Float(x) + 0.5) * sx))
                let p = (sRow + srcX) * 4
                let r = Float(rgba[p])
                let g = Float(rgba[p + 1])
                let b = Float(rgba[p + 2])
                gray[dRow + x] = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
            }
        }
        return gray
    }

    private func gaussianBlur3x3(_ src: [Float], w: Int, h: Int) -> [Float] {
        guard w >= 3, h >= 3 else { return src }
        var dst = src
        let inv: Float = 1.0 / 16.0
        for y in 1..<(h - 1) {
            let r0 = (y - 1) * w
            let r1 = y * w
            let r2 = (y + 1) * w
            for x in 1..<(w - 1) {
                let v = src[r0 + x - 1] + 2 * src[r0 + x] + src[r0 + x + 1]
                    + 2 * src[r1 + x - 1] + 4 * src[r1 + x] + 2 * src[r1 + x + 1]
                    + src[r2 + x - 1] + 2 * src[r2 + x] + src[r2 + x + 1]
                dst[r1 + x] = v * inv
            }
        }
        return dst
    }

    private func computePersonMask(from buffer: CVPixelBuffer, width: Int, height: Int) -> [Bool]? {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .fast
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
        do {
            try handler.perform([request])
            guard let obs = request.results?.first else { return nil }
            let maskBuf = obs.pixelBuffer
            CVPixelBufferLockBaseAddress(maskBuf, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(maskBuf, .readOnly) }

            let mw = CVPixelBufferGetWidth(maskBuf)
            let mh = CVPixelBufferGetHeight(maskBuf)
            let bpr = CVPixelBufferGetBytesPerRow(maskBuf)
            guard let base = CVPixelBufferGetBaseAddress(maskBuf)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }

            var raw = [Bool](repeating: false, count: width * height)
            let sx = Float(mw) / Float(width)
            let sy = Float(mh) / Float(height)
            for y in 0..<height {
                let my = min(mh - 1, Int(Float(y) * sy))
                let mRow = my * bpr
                let dRow = y * width
                for x in 0..<width {
                    let mx = min(mw - 1, Int(Float(x) * sx))
                    raw[dRow + x] = base[mRow + mx] > 48
                }
            }

            // Dilate slightly (~4px at match scale) so shoulders/hair edge don't leak into background matching
            let pad = 4
            var dilated = raw
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    if !raw[row + x] { continue }
                    let y0 = max(0, y - pad)
                    let y1 = min(height - 1, y + pad)
                    let x0 = max(0, x - pad)
                    let x1 = min(width - 1, x + pad)
                    for ny in y0...y1 {
                        let nRow = ny * width
                        for nx in x0...x1 {
                            dilated[nRow + nx] = true
                        }
                    }
                }
            }
            return dilated
        } catch {
            return nil
        }
    }

    private func upsampleBoolMask(_ src: [Bool], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Bool] {
        var dst = [Bool](repeating: false, count: dstW * dstH)
        let sx = Float(srcW) / Float(dstW)
        let sy = Float(srcH) / Float(dstH)
        for y in 0..<dstH {
            let syi = min(srcH - 1, Int(Float(y) * sy))
            let sRow = syi * srcW
            let dRow = y * dstW
            for x in 0..<dstW {
                let sxi = min(srcW - 1, Int(Float(x) * sx))
                dst[dRow + x] = src[sRow + sxi]
            }
        }
        return dst
    }

    private func renderCanvasImage() -> CGImage? {
        guard canvasW > 0, canvasH > 0, !canvasRGBA.isEmpty else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var copy = canvasRGBA
        guard let ctx = CGContext(
            data: &copy,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: canvasW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        return ctx.makeImage()
    }

    private func computeCoverageMetrics() -> (bounds: CGRect, coveragePct: Double, areaMult: Double, wMult: Double, hMult: Double, eqW: Int, eqH: Int) {
        guard canvasW > 0, canvasH > 0, baselineW > 0, baselineH > 0 else {
            return (.zero, 0, 1, 1, 1, 0, 0)
        }
        var minX = canvasW, maxX = -1, minY = canvasH, maxY = -1
        var observedCount = 0

        for y in 0..<canvasH {
            let row = y * canvasW
            for x in 0..<canvasW {
                if canvasWeight[row + x] > 0 {
                    observedCount += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        guard observedCount > 0, maxX >= minX, maxY >= minY else {
            return (.zero, 0, 1, 1, 1, 0, 0)
        }

        let bw = maxX - minX + 1
        let bh = maxY - minY + 1
        let bboxArea = Double(bw * bh)
        let coveragePct = min(100.0, Double(observedCount) / max(1.0, bboxArea) * 100.0)
        let baseArea = Double(baselineW * baselineH)
        let areaMult = Double(observedCount) / max(1.0, baseArea)
        let wMult = Double(bw) / Double(baselineW)
        let hMult = Double(bh) / Double(baselineH)
        let eqW = Int((Double(baselineOrigW) * wMult).rounded())
        let eqH = Int((Double(baselineOrigH) * hMult).rounded())

        return (CGRect(x: minX, y: minY, width: bw, height: bh), coveragePct, areaMult, wMult, hMult, eqW, eqH)
    }

    private func emitSnapshot() {
        let img = renderCanvasImage()
        let metrics = computeCoverageMetrics()

        var normCurrentBox: CGRect?
        if let tf = lastTransform, canvasW > 0, canvasH > 0, lastFrameWorkW > 0, lastFrameWorkH > 0 {
            let fw = CGFloat(lastFrameWorkW) * CGFloat(tf.scale)
            let fh = CGFloat(lastFrameWorkH) * CGFloat(tf.scale)
            normCurrentBox = CGRect(
                x: CGFloat(tf.tx) / CGFloat(canvasW),
                y: CGFloat(tf.ty) / CGFloat(canvasH),
                width: fw / CGFloat(canvasW),
                height: fh / CGFloat(canvasH)
            )
        }

        let footprints = rawFootprints.map { fp in
            FormatFootprint(
                id: fp.id,
                label: fp.label,
                colorIndex: fp.colorIndex,
                normalizedRect: CGRect(
                    x: fp.rect.minX / CGFloat(max(canvasW, 1)),
                    y: fp.rect.minY / CGFloat(max(canvasH, 1)),
                    width: fp.rect.width / CGFloat(max(canvasW, 1)),
                    height: fp.rect.height / CGFloat(max(canvasH, 1))
                )
            )
        }

        let snap = SensorMapSnapshot(
            mapImage: img,
            canvasWidth: canvasW,
            canvasHeight: canvasH,
            isActive: isActive,
            isSweepingFormats: isSweepingFormats,
            hasBaseFrame: hasBaseFrame,
            stitchedFrames: stitchedFrames,
            acceptedMatches: lastInliers,
            totalKeypoints: lastKeypointCount,
            currentFrameScale: Double(lastTransform?.scale ?? 1.0),
            currentFrameBox: normCurrentBox,
            footprints: footprints,
            baselineWidth: Double(baselineOrigW),
            baselineHeight: Double(baselineOrigH),
            revealedBounds: metrics.bounds,
            coveragePercent: metrics.coveragePct,
            widthMultiplier: metrics.wMult,
            heightMultiplier: metrics.hMult,
            areaMultiplier: metrics.areaMult,
            equivalentWidthPx: metrics.eqW,
            equivalentHeightPx: metrics.eqH,
            statusText: statusText
        )

        onUpdate(snap)
    }
}
