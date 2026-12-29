// Draws the app icon: one voice waveform where each color is a different person.
// Run from the repository root: swift Scripts/make-icon.swift
import AppKit

struct Style {
  let file: String
  let background: [NSColor]
  let people: [NSColor]
}

func rgb(_ hex: Int) -> NSColor {
  NSColor(
    srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255,
    alpha: 1)
}

let side = 1024.0
let barWidth = 60.0
let gap = 36.0
/// Height of each bar and who is talking. Blue is the owner, as everywhere in the app.
let bars: [(height: Double, person: Int)] = [
  (170, 0), (360, 0), (610, 0), (400, 0), (230, 1), (500, 1), (330, 2), (560, 2), (220, 2),
]
let styles = [
  Style(
    file: "light", background: [rgb(0xFFFFFF), rgb(0xEDEFF3)], people: [rgb(0x007AFF), rgb(0xFF9500), rgb(0x34C759)]),
  Style(
    file: "dark", background: [rgb(0x2C2C2E), rgb(0x141416)], people: [rgb(0x0A84FF), rgb(0xFF9F0A), rgb(0x30D158)]),
  // iOS colors this one itself, so only the brightness tells people apart.
  Style(file: "tinted", background: [rgb(0x000000), rgb(0x000000)], people: [rgb(0xFFFFFF), rgb(0x9A9A9A), rgb(0xCFCFCF)]),
]

for style in styles {
  // No alpha channel: the system rejects transparent icons and rounds the corners itself.
  let context = CGContext(
    data: nil, width: Int(side), height: Int(side), bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  let gradient = CGGradient(
    colorsSpace: context.colorSpace, colors: style.background.map(\.cgColor) as CFArray, locations: [0, 1])!
  context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: side), end: .zero, options: [])
  var x = (side - Double(bars.count) * barWidth - Double(bars.count - 1) * gap) / 2
  for bar in bars {
    let frame = CGRect(x: x, y: (side - bar.height) / 2, width: barWidth, height: bar.height)
    context.addPath(CGPath(roundedRect: frame, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
    context.setFillColor(style.people[bar.person].cgColor)
    context.fillPath()
    x += barWidth + gap
  }
  let image = NSBitmapImageRep(cgImage: context.makeImage()!)
  let url = URL(filePath: "App/Resources/Assets.xcassets/AppIcon.appiconset/\(style.file).png")
  try! image.representation(using: .png, properties: [:])!.write(to: url)
}
