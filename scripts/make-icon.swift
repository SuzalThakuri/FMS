// Draws the app icon into Resources/AppIcon.icns. Run: swift scripts/make-icon.swift
import AppKit

func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
}

/// A folder 540 wide and 400 tall with its bottom-left corner at (x, y): a back with a tab, then the front flap.
func folder(x: CGFloat, y: CGFloat, back: NSColor, front: (top: NSColor, bottom: NSColor)) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = 24 * scale
    shadow.shadowOffset = NSSize(width: 0, height: -10 * scale)
    shadow.set()
    let shape = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 540, height: 350), xRadius: 44, yRadius: 44)
    shape.append(NSBezierPath(roundedRect: NSRect(x: x, y: y + 250, width: 240, height: 150), xRadius: 44, yRadius: 44))
    back.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: front.bottom, ending: front.top)!
        .draw(in: NSBezierPath(roundedRect: NSRect(x: x, y: y, width: 540, height: 292), xRadius: 44, yRadius: 44), angle: 90)
}

/// Pixels per point of the 1024 grid; shadows aren't affected by the drawing transform.
var scale: CGFloat = 1

func draw(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    scale = CGFloat(pixels) / 1024
    let transform = NSAffineTransform()
    transform.scale(by: scale)
    transform.concat()

    // macOS icon grid: an 824 rounded square inside a transparent margin of 100.
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: color(0x1B2A5E), ending: color(0x3D63C9))!.draw(in: tile, angle: 90)

    // Small sizes drop the middle folder so the two that remain stay apart.
    let small = pixels <= 32
    folder(x: 298, y: 362, back: color(0x7F9BDD), front: (color(0x9DB4EA), color(0x8AA4E2)))
    if !small { folder(x: 242, y: 292, back: color(0xA9BEEE), front: (color(0xCBD8F7), color(0xB4C6F0))) }
    folder(x: 186, y: 210, back: color(0xE8930C), front: (color(0xFFD45C), color(0xFFAE1F)))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let resources = root.appendingPathComponent("Resources")
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("FMS-\(UUID().uuidString).iconset")
defer { try? FileManager.default.removeItem(at: iconset) }
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(pixels: size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(pixels: size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let iconutil = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"),
                               arguments: ["-c", "icns", iconset.path, "-o", resources.appendingPathComponent("AppIcon.icns").path])
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
print("Wrote Resources/AppIcon.icns")
