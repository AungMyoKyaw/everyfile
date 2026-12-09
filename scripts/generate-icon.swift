import AppKit
import CoreGraphics
import Foundation

let outDir = "Resources/Assets.xcassets/AppIcon.appiconset"
try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func renderIcon(size: Int) throws -> Data {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fatalError("CGContext failed") }

    // Background rounded superellipse / macOS icon inset
    let inset = s * 0.09
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    // Deep midnight-indigo to cobalt gradient
    let gradColors = [
        CGColor(red: 0.07, green: 0.11, blue: 0.24, alpha: 1.0),
        CGColor(red: 0.11, green: 0.26, blue: 0.56, alpha: 1.0),
        CGColor(red: 0.17, green: 0.45, blue: 0.85, alpha: 1.0)
    ] as CFArray
    let locations: [CGFloat] = [0.0, 0.55, 1.0]
    let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: locations)!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: rect.minX, y: rect.minY),
        end: CGPoint(x: rect.maxX, y: rect.maxY),
        options: []
    )

    // Subtle radial highlight top-left
    let glowColors = [
        CGColor(red: 0.55, green: 0.82, blue: 1.0, alpha: 0.30),
        CGColor(red: 0.55, green: 0.82, blue: 1.0, alpha: 0.0)
    ] as CFArray
    let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.25),
        startRadius: 0,
        endCenter: CGPoint(x: rect.minX + rect.width * 0.28, y: rect.maxY - rect.height * 0.25),
        endRadius: rect.width * 0.65,
        options: []
    )

    // Subtle speed lines (representing instant search)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
    ctx.setLineWidth(max(1.0, s * 0.016))
    ctx.setLineCap(.round)
    for idx in 0..<3 {
        let y = rect.minY + rect.height * (0.30 + CGFloat(idx) * 0.14)
        let x1 = rect.minX + rect.width * 0.13
        let x2 = rect.minX + rect.width * (0.30 - CGFloat(idx) * 0.03)
        ctx.move(to: CGPoint(x: x1, y: y))
        ctx.addLine(to: CGPoint(x: x2, y: y))
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Crisp rim stroke
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // Magnifying glass + bolt glyph
    let center = CGPoint(x: s * 0.48, y: s * 0.54)
    let lensRadius = s * 0.19
    let strokeW = max(2.0, s * 0.058)

    // Handle
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
    ctx.setLineWidth(strokeW * 1.15)
    ctx.setLineCap(.round)
    let angle: CGFloat = -.pi / 4.0
    let startHandle = CGPoint(
        x: center.x + cos(angle) * (lensRadius + strokeW * 0.18),
        y: center.y + sin(angle) * (lensRadius + strokeW * 0.18)
    )
    let endHandle = CGPoint(
        x: center.x + cos(angle) * (lensRadius + s * 0.19),
        y: center.y + sin(angle) * (lensRadius + s * 0.19)
    )
    ctx.move(to: startHandle)
    ctx.addLine(to: endHandle)
    ctx.strokePath()

    // Lens ring
    ctx.setFillColor(CGColor(red: 0.10, green: 0.22, blue: 0.48, alpha: 0.45))
    ctx.addArc(center: center, radius: lensRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.fillPath()

    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
    ctx.setLineWidth(strokeW)
    ctx.addArc(center: center, radius: lensRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    // Lightning bolt inside lens (instant speed)
    let bolt = CGMutablePath()
    bolt.move(to: CGPoint(x: center.x + lensRadius * 0.10, y: center.y + lensRadius * 0.52))
    bolt.addLine(to: CGPoint(x: center.x - lensRadius * 0.30, y: center.y - lensRadius * 0.04))
    bolt.addLine(to: CGPoint(x: center.x + lensRadius * 0.02, y: center.y - lensRadius * 0.04))
    bolt.addLine(to: CGPoint(x: center.x - lensRadius * 0.12, y: center.y - lensRadius * 0.52))
    bolt.addLine(to: CGPoint(x: center.x + lensRadius * 0.30, y: center.y + lensRadius * 0.06))
    bolt.addLine(to: CGPoint(x: center.x - lensRadius * 0.02, y: center.y + lensRadius * 0.06))
    bolt.closeSubpath()
    ctx.setFillColor(CGColor(red: 0.38, green: 0.91, blue: 1.0, alpha: 1.0))
    ctx.addPath(bolt)
    ctx.fillPath()
    ctx.restoreGState()

    let image = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    return rep.representation(using: .png, properties: [:])!
}

let sizes = [16, 32, 64, 128, 256, 512, 1024]
for sz in sizes {
    let data = try renderIcon(size: sz)
    try data.write(to: URL(fileURLWithPath: "\(outDir)/icon_\(sz).png"))
}
print("Generated \(sizes.count) icon sizes")
