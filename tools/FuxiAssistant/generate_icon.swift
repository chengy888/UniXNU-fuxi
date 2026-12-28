// SPDX-License-Identifier: BSD-2-Clause-Patent
import AppKit
import CoreGraphics
import Foundation

func drawIcon(size: Int) -> NSImage {
    let s = CGFloat(size)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else {
        img.unlockFocus()
        return img
    }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // macOS standard icon inset (~8.5% margin) and continuous-style rounded rect
    let pad = s * 0.085
    let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Subtle drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.045, color: NSColor(calibratedWhite: 0, alpha: 0.35).cgColor)
    ctx.addPath(bgPath)
    ctx.setFillColor(NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.16, alpha: 1.0).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for background layers
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Deep midnight-blue to royal-indigo gradient
    let bgColors = [
        CGColor(colorSpace: colorSpace, components: [0.05, 0.08, 0.17, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.09, 0.17, 0.34, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.14, 0.29, 0.56, 1.0])!,
    ] as CFArray
    if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.minY),
            end: CGPoint(x: rect.maxX, y: rect.maxY),
            options: []
        )
    }

    // Soft radial glow behind phone
    let glowColors = [
        CGColor(colorSpace: colorSpace, components: [0.25, 0.72, 1.0, 0.38])!,
        CGColor(colorSpace: colorSpace, components: [0.35, 0.45, 1.0, 0.12])!,
        CGColor(colorSpace: colorSpace, components: [0.0, 0.0, 0.0, 0.0])!,
    ] as CFArray
    if let radial = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 0.5, 1.0]) {
        let center = CGPoint(x: s * 0.5, y: s * 0.52)
        ctx.drawRadialGradient(radial, startCenter: center, startRadius: 0, endCenter: center, endRadius: s * 0.44, options: [])
    }

    // Subtle glass rim highlight
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.18])!)
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // Stylized sleek smartphone body (Xiaomi 13 / iOS 27)
    let phoneW = s * 0.34
    let phoneH = s * 0.56
    let phoneRect = CGRect(x: (s - phoneW) / 2, y: (s - phoneH) / 2 + s * 0.02, width: phoneW, height: phoneH)
    let phoneRadius = phoneW * 0.18
    let phonePath = CGPath(roundedRect: phoneRect, cornerWidth: phoneRadius, cornerHeight: phoneRadius, transform: nil)

    // Phone outer metallic bezel
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.03, color: NSColor(calibratedWhite: 0, alpha: 0.45).cgColor)
    ctx.addPath(phonePath)
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.08, 0.10, 0.15, 0.96])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Phone inner screen with vibrant cyan-blue-violet gradient
    let bezel = s * 0.018
    let screenRect = phoneRect.insetBy(dx: bezel, dy: bezel)
    let screenRadius = max(2.0, phoneRadius - bezel * 0.8)
    let screenPath = CGPath(roundedRect: screenRect, cornerWidth: screenRadius, cornerHeight: screenRadius, transform: nil)

    ctx.saveGState()
    ctx.addPath(screenPath)
    ctx.clip()
    let screenColors = [
        CGColor(colorSpace: colorSpace, components: [0.10, 0.45, 0.95, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.16, 0.76, 0.96, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.46, 0.36, 0.98, 1.0])!,
    ] as CFArray
    if let sGrad = CGGradient(colorsSpace: colorSpace, colors: screenColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            sGrad,
            start: CGPoint(x: screenRect.minX, y: screenRect.maxY),
            end: CGPoint(x: screenRect.maxX, y: screenRect.minY),
            options: []
        )
    }

    // Minimalist terminal chevron ">_" inside phone screen
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.94])!)
    ctx.setLineWidth(max(1.5, s * 0.026))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let cx = screenRect.midX
    let cy = screenRect.midY + s * 0.01
    let chev = s * 0.055
    ctx.beginPath()
    ctx.move(to: CGPoint(x: cx - chev * 1.1, y: cy + chev * 0.65))
    ctx.addLine(to: CGPoint(x: cx - chev * 0.3, y: cy))
    ctx.addLine(to: CGPoint(x: cx - chev * 1.1, y: cy - chev * 0.65))
    ctx.strokePath()

    ctx.beginPath()
    ctx.move(to: CGPoint(x: cx + chev * 0.1, y: cy - chev * 0.65))
    ctx.addLine(to: CGPoint(x: cx + chev * 1.1, y: cy - chev * 0.65))
    ctx.strokePath()

    // Top camera punch-hole dot
    let dotR = s * 0.016
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.05, 0.07, 0.12, 0.95])!)
    ctx.fillEllipse(in: CGRect(x: screenRect.midX - dotR, y: screenRect.maxY - s * 0.042 - dotR, width: dotR * 2, height: dotR * 2))

    // Home indicator bar
    let barW = screenRect.width * 0.42
    let barH = max(1.0, s * 0.011)
    let barRect = CGRect(x: screenRect.midX - barW / 2, y: screenRect.minY + s * 0.022, width: barW, height: barH)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: barH / 2, cornerHeight: barH / 2, transform: nil)
    ctx.addPath(barPath)
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.78])!)
    ctx.fillPath()
    ctx.restoreGState()

    // Phone metallic border stroke
    ctx.addPath(phonePath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.78, 0.88, 1.0, 0.55])!)
    ctx.setLineWidth(max(1.0, s * 0.011))
    ctx.strokePath()

    // Bottom-right emerald shield/key badge (credentials & relay)
    let badgeD = s * 0.24
    let badgeCenter = CGPoint(x: phoneRect.maxX + s * 0.01, y: phoneRect.minY + s * 0.04)
    let badgeRect = CGRect(x: badgeCenter.x - badgeD / 2, y: badgeCenter.y - badgeD / 2, width: badgeD, height: badgeD)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.025, color: NSColor(calibratedWhite: 0, alpha: 0.45).cgColor)
    let badgePath = CGPath(ellipseIn: badgeRect, transform: nil)
    ctx.addPath(badgePath)
    ctx.clip()
    let badgeColors = [
        CGColor(colorSpace: colorSpace, components: [0.08, 0.78, 0.52, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.04, 0.55, 0.44, 1.0])!,
    ] as CFArray
    if let bGrad = CGGradient(colorsSpace: colorSpace, colors: badgeColors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(
            bGrad,
            start: CGPoint(x: badgeRect.midX, y: badgeRect.maxY),
            end: CGPoint(x: badgeRect.midX, y: badgeRect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.addPath(CGPath(ellipseIn: badgeRect, transform: nil))
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.85])!)
    ctx.setLineWidth(max(1.0, s * 0.012))
    ctx.strokePath()

    // Crisp checkmark inside badge
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.98])!)
    ctx.setLineWidth(max(1.5, s * 0.024))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: badgeCenter.x - badgeD * 0.22, y: badgeCenter.y - badgeD * 0.01))
    ctx.addLine(to: CGPoint(x: badgeCenter.x - badgeD * 0.05, y: badgeCenter.y - badgeD * 0.17))
    ctx.addLine(to: CGPoint(x: badgeCenter.x + badgeD * 0.24, y: badgeCenter.y + badgeD * 0.17))
    ctx.strokePath()

    img.unlockFocus()
    return img
}

func savePNG(_ image: NSImage, to url: URL, pixelSize: Int) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create bitmap"])
    }
    rep.size = NSSize(width: pixelSize, height: pixelSize)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try png.write(to: url)
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    let img = drawIcon(size: px)
    try savePNG(img, to: iconsetURL.appendingPathComponent(name), pixelSize: px)
}
