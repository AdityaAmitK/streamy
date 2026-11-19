import AppKit
import CoreGraphics
import Foundation

let output = CommandLine.arguments[1]
/// `--ios`: an opaque, full-bleed square (iOS masks the corners itself) with the same artwork scaled to fill.
let iOS = CommandLine.arguments.contains("--ios")
let size = 1024
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: colorSpace, bitmapInfo: (iOS ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast).rawValue)!
let bounds = CGRect(x: 0, y: 0, width: size, height: size)
context.setFillColor(CGColor(red: 0.035, green: 0.055, blue: 0.10, alpha: 1))
context.fill(bounds)
if iOS {
    // Scale the 800 pt card (at 112 pt) up to the full canvas.
    let scale = CGFloat(size) / 800
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: -112, y: -112)
}

let gradientColors = [CGColor(red: 0.42, green: 0.18, blue: 0.87, alpha: 1), CGColor(red: 0.08, green: 0.48, blue: 0.84, alpha: 1), CGColor(red: 0.05, green: 0.75, blue: 0.68, alpha: 1)] as CFArray
let gradient = CGGradient(colorsSpace: colorSpace, colors: gradientColors, locations: [0, 0.56, 1])!
let card = CGPath(roundedRect: CGRect(x: 112, y: 112, width: 800, height: 800), cornerWidth: iOS ? 0 : 190, cornerHeight: iOS ? 0 : 190, transform: nil)
context.addPath(card)
context.clip()
context.drawLinearGradient(gradient, start: CGPoint(x: 120, y: 900), end: CGPoint(x: 900, y: 120), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

// Layered, simple play glyph with a soft highlight; no service marks are used.
context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.16))
context.fillEllipse(in: CGRect(x: 248, y: 248, width: 528, height: 528))
context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
let play = CGMutablePath()
play.move(to: CGPoint(x: 446, y: 365))
play.addQuadCurve(to: CGPoint(x: 650, y: 488), control: CGPoint(x: 545, y: 427))
play.addQuadCurve(to: CGPoint(x: 650, y: 536), control: CGPoint(x: 676, y: 512))
play.addLine(to: CGPoint(x: 446, y: 659))
play.addQuadCurve(to: CGPoint(x: 406, y: 635), control: CGPoint(x: 423, y: 668))
play.addLine(to: CGPoint(x: 406, y: 389))
play.addQuadCurve(to: CGPoint(x: 446, y: 365), control: CGPoint(x: 406, y: 356))
play.closeSubpath()
context.addPath(play)
context.fillPath()

let image = context.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
let data = rep.representation(using: .png, properties: [:])!
try data.write(to: URL(fileURLWithPath: output))
