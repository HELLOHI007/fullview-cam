import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count > 1 else {
    fputs("Usage: make_icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let outputPath = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outputPath.deletingLastPathComponent(), withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Rounded squircle background
    let pad = s * 0.08
    let bgRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = bgRect.width * 0.22
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let gradColors = [
        CGColor(red: 0.09, green: 0.11, blue: 0.13, alpha: 1.0),
        CGColor(red: 0.035, green: 0.04, blue: 0.055, alpha: 1.0)
    ] as CFArray
    let grad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: s / 2, y: bgRect.maxY),
        end: CGPoint(x: s / 2, y: bgRect.minY),
        options: []
    )

    // Subtle radial mint glow behind lens
    let glowColors = [
        CGColor(red: 0.25, green: 0.92, blue: 0.58, alpha: 0.22),
        CGColor(red: 0.25, green: 0.92, blue: 0.58, alpha: 0.0)
    ] as CFArray
    let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: s / 2, y: s / 2),
        startRadius: 0,
        endCenter: CGPoint(x: s / 2, y: s / 2),
        endRadius: s * 0.36,
        options: []
    )
    ctx.restoreGState()

    // Subtle rim border
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.strokePath()

    // Sensor frame (4:3/wide rectangle) + glowing corner brackets
    let frameW = s * 0.58
    let frameH = s * 0.44
    let frameRect = CGRect(x: (s - frameW) / 2, y: (s - frameH) / 2, width: frameW, height: frameH)

    ctx.setStrokeColor(CGColor(red: 0.32, green: 0.94, blue: 0.62, alpha: 0.32))
    ctx.setLineWidth(max(1, s * 0.01))
    ctx.stroke(frameRect)

    let bracket = s * 0.115
    ctx.setStrokeColor(CGColor(red: 0.35, green: 0.96, blue: 0.65, alpha: 1.0))
    ctx.setLineWidth(max(1.8, s * 0.036))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let corners: [(CGPoint, CGPoint, CGPoint)] = [
        (CGPoint(x: frameRect.minX, y: frameRect.minY + bracket), CGPoint(x: frameRect.minX, y: frameRect.minY), CGPoint(x: frameRect.minX + bracket, y: frameRect.minY)),
        (CGPoint(x: frameRect.maxX - bracket, y: frameRect.minY), CGPoint(x: frameRect.maxX, y: frameRect.minY), CGPoint(x: frameRect.maxX, y: frameRect.minY + bracket)),
        (CGPoint(x: frameRect.minX, y: frameRect.maxY - bracket), CGPoint(x: frameRect.minX, y: frameRect.maxY), CGPoint(x: frameRect.minX + bracket, y: frameRect.maxY)),
        (CGPoint(x: frameRect.maxX - bracket, y: frameRect.maxY), CGPoint(x: frameRect.maxX, y: frameRect.maxY), CGPoint(x: frameRect.maxX, y: frameRect.maxY - bracket))
    ]
    for (a, b, c) in corners {
        ctx.move(to: a)
        ctx.addLine(to: b)
        ctx.addLine(to: c)
    }
    ctx.strokePath()

    // Center camera lens ring
    let lensR = s * 0.115
    let lensRect = CGRect(x: s / 2 - lensR, y: s / 2 - lensR, width: lensR * 2, height: lensR * 2)
    ctx.setFillColor(CGColor(red: 0.06, green: 0.08, blue: 0.10, alpha: 0.92))
    ctx.fillEllipse(in: lensRect)
    ctx.setStrokeColor(CGColor(red: 0.85, green: 1.0, blue: 0.92, alpha: 0.85))
    ctx.setLineWidth(max(1, s * 0.02))
    ctx.strokeEllipse(in: lensRect)

    // Inner glass dot
    let innerR = s * 0.052
    let innerRect = CGRect(x: s / 2 - innerR, y: s / 2 - innerR, width: innerR * 2, height: innerR * 2)
    ctx.setFillColor(CGColor(red: 0.25, green: 0.88, blue: 0.58, alpha: 0.9))
    ctx.fillEllipse(in: innerRect)

    let specR = s * 0.018
    let specRect = CGRect(x: s / 2 - innerR * 0.45, y: s / 2 + innerR * 0.15, width: specR * 2, height: specR * 2)
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.85))
    ctx.fillEllipse(in: specRect)

    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])!
}

// Write standard macOS .icns container directly using PNG-backed OSType chunks
let icnsEntries: [(String, Int)] = [
    ("icp4", 16),   // 16x16
    ("ic11", 32),   // 16x16@2x
    ("icp5", 32),   // 32x32
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),  // 256x256
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),  // 512x512
    ("ic10", 1024)  // 512x512@2x
]

var renderedBySize: [Int: Data] = [:]
var body = Data()

for (ostype, px) in icnsEntries {
    let png = renderedBySize[px] ?? {
        let d = renderIcon(size: px)
        renderedBySize[px] = d
        return d
    }()
    body.append(contentsOf: ostype.utf8)
    var chunkLen = UInt32(png.count + 8).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data("icns".utf8)
var totalLen = UInt32(body.count + 8).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)

try icns.write(to: outputPath)
