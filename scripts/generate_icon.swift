#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

/// Generates a minimal, monochrome 1024x1024 app logo at the given output PNG path.
/// Design: Deep graphite canvas with two crisp white text bars partially covered by a
/// frosted translucent privacy pill — zero text, zero clutter, unmasked square for macOS.
let outPath = CommandLine.arguments.dropFirst().first ?? "Resources/logo.png"
let size = 1024

let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}

let fullRect = CGRect(x: 0, y: 0, width: size, height: size)

// 1. Quiet dark graphite gradient background (full-bleed unmasked square per Apple HIG).
let bgColors = [
    CGColor(colorSpace: cs, components: [0.14, 0.14, 0.16, 1.0])!,
    CGColor(colorSpace: cs, components: [0.08, 0.08, 0.095, 1.0])!
] as CFArray
if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: 512, y: 1024),
        end: CGPoint(x: 512, y: 0),
        options: []
    )
}

// 2. Crisp white minimal "text line" bars underneath.
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.95, 0.97, 0.92])!)
let topBarLeft = CGPath(
    roundedRect: CGRect(x: 184, y: 564, width: 170, height: 68),
    cornerWidth: 34,
    cornerHeight: 34,
    transform: nil
)
ctx.addPath(topBarLeft)
ctx.fillPath()

ctx.setFillColor(CGColor(colorSpace: cs, components: [0.95, 0.95, 0.97, 0.32])!)
let bottomBar = CGPath(
    roundedRect: CGRect(x: 184, y: 404, width: 420, height: 68),
    cornerWidth: 34,
    cornerHeight: 34,
    transform: nil
)
ctx.addPath(bottomBar)
ctx.fillPath()

// Faint "ghost" bar inside the redacted region to evoke blurred text behind frosted glass.
ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.18])!)
let hiddenGhost = CGPath(
    roundedRect: CGRect(x: 416, y: 568, width: 360, height: 60),
    cornerWidth: 30,
    cornerHeight: 30,
    transform: nil
)
ctx.addPath(hiddenGhost)
ctx.fillPath()

// 3. Signature frosted glass redaction pill overlapping the primary line.
let pillRect = CGRect(x: 382, y: 524, width: 466, height: 148)
let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 44, cornerHeight: 44, transform: nil)

ctx.saveGState()
ctx.addPath(pillPath)
ctx.clip()
let glassColors = [
    CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.34])!,
    CGColor(colorSpace: cs, components: [0.78, 0.80, 0.85, 0.18])!
] as CFArray
if let glassGrad = CGGradient(colorsSpace: cs, colors: glassColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        glassGrad,
        start: CGPoint(x: pillRect.midX, y: pillRect.maxY),
        end: CGPoint(x: pillRect.midX, y: pillRect.minY),
        options: []
    )
}
ctx.restoreGState()

// Crisp 1.5px glass rim around the redaction pill.
ctx.addPath(pillPath)
ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.42])!)
ctx.setLineWidth(4.0)
ctx.strokePath()

guard let cgImage = ctx.makeImage() else {
    fputs("Failed to render image\n", stderr)
    exit(1)
}

let rep = NSBitmapImageRep(cgImage: cgImage)
guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}

let url = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
try pngData.write(to: url)
print("Generated minimal app logo at \(outPath)")
