#!/usr/bin/env swift
// Builds Murmur's app icon: the lyre mark in ivory on a near-black tile, at every iconset size,
// packed with iconutil. The mark is Resources/Mark.png (a lyre whose strings are level bars);
// 16 and 32 px use Resources/MarkSmall.png, the same lyre with three heavier strings.
// Usage: swift scripts/make-icon.swift [out.icns]   (default Resources/AppIcon.icns)
// Also writes build/icon/AppIcon-1024.png for review.
import AppKit
import SwiftUI

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255, CGFloat(hex & 0xFF) / 255, a])!
}

// Two flat tones and nothing else: no gradient, no gloss.
let ground = rgb(0x06082A), ivory = rgb(0xEEE9DA)
/// The mark's height as a share of the tile; a little larger at 16 and 32 px, where it needs the pixels.
func fill(_ px: Int) -> CGFloat { px <= 32 ? 0.76 : 0.676 }

func mask(_ path: String) -> CGImage {
    guard let img = NSImage(contentsOfFile: path), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        FileHandle.standardError.write("cannot read \(path): run from the repo root\n".data(using: .utf8)!)
        exit(1)
    }
    return cg
}
let mark = mask("Resources/Mark.png"), markSmall = mask("Resources/MarkSmall.png")

/// Draws the icon into a square context of `px` pixels. Geometry is on Apple's 1024 grid:
/// an 824 tile with the system's corner radius and a soft shadow under it.
func draw(_ c: CGContext, px: Int) {
    let k = CGFloat(px) / 1024
    c.scaleBy(x: k, y: k)
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = RoundedRectangle(cornerRadius: 185.4, style: .continuous).path(in: body).cgPath

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * k), blur: 28 * k, color: rgb(0x000000, 0.34))
    c.addPath(squircle); c.setFillColor(ground); c.fillPath()
    c.restoreGState()

    let side = body.width * fill(px)
    let box = CGRect(x: body.midX - side / 2, y: body.midY - side / 2, width: side, height: side)
    c.saveGState()
    c.clip(to: box, mask: px <= 32 ? markSmall : mark)   // the PNG's alpha is the shape
    c.setFillColor(ivory); c.fill(box)
    c.restoreGState()
}

func png(px: Int) -> Data {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    draw(c, px: px)
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icns"
let fm = FileManager.default
let set = fm.temporaryDirectory.appendingPathComponent("AppIcon-\(ProcessInfo.processInfo.processIdentifier).iconset")
try fm.createDirectory(at: set, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: set) }
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try png(px: points * scale).write(to: set.appendingPathComponent(name))
}
try fm.createDirectory(atPath: "build/icon", withIntermediateDirectories: true)
try png(px: 1024).write(to: URL(fileURLWithPath: "build/icon/AppIcon-1024.png"))

let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out]
try p.run(); p.waitUntilExit()
guard p.terminationStatus == 0 else { exit(p.terminationStatus) }
print("wrote \(out) and build/icon/AppIcon-1024.png")
