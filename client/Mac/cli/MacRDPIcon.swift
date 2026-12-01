// Generates the MacRDP application icon.
//
//   swift MacRDPIcon.swift <output-1024.png>
//
// Then build the .icns with sips/iconutil (see the comment at the end).
// Concept: an all-in-one computer with a colour chin whose screen shows a
// desktop being driven remotely. Original artwork, no third-party marks.

import AppKit

let size: CGFloat = 1024

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
	NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
	        green: CGFloat((hex >> 8) & 0xFF) / 255,
	        blue: CGFloat(hex & 0xFF) / 255,
	        alpha: alpha)
}

func rounded(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath {
	NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

func withShadow(_ blur: CGFloat, _ offsetY: CGFloat, _ alpha: CGFloat, _ draw: () -> Void) {
	NSGraphicsContext.saveGraphicsState()
	let shadow = NSShadow()
	shadow.shadowBlurRadius = blur
	shadow.shadowOffset = NSSize(width: 0, height: offsetY)
	shadow.shadowColor = NSColor(white: 0, alpha: alpha)
	shadow.set()
	draw()
	NSGraphicsContext.restoreGraphicsState()
}

let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
NSGraphicsContext.current?.imageInterpolation = .high

// Base plate (macOS icon grid: 824 pt body centred on a 1024 canvas).
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let platePath = rounded(plate, 186)
withShadow(28, -12, 0.35) {
	color(0x1A2233).setFill()
	platePath.fill()
}
NSGraphicsContext.saveGraphicsState()
platePath.addClip()
NSGradient(starting: color(0x2B3650), ending: color(0x10162A))!.draw(in: plate, angle: -90)
NSGraphicsContext.restoreGraphicsState()
color(0xFFFFFF, 0.12).setStroke()
let rim = rounded(plate.insetBy(dx: 1.5, dy: 1.5), 184.5)
rim.lineWidth = 3
rim.stroke()

// One all-in-one computer, the same one the connection cards draw.
let tone = color(0x4C8BEA)
let body = NSRect(x: 170, y: 330, width: 684, height: 480)
let bodyPath = rounded(body, 44)

// Stand.
let neck = NSBezierPath()
neck.move(to: NSPoint(x: 440, y: 336))
neck.line(to: NSPoint(x: 584, y: 336))
neck.line(to: NSPoint(x: 606, y: 214))
neck.line(to: NSPoint(x: 418, y: 214))
neck.close()
NSGradient(starting: color(0x2F63B8), ending: color(0x3F7AD6))!.draw(in: neck, angle: -90)
color(0x3B74CF).setFill()
rounded(NSRect(x: 372, y: 196, width: 280, height: 30), 15).fill()

// Body with a light front and a colour chin.
withShadow(40, -20, 0.55) {
	color(0xF2F4F8).setFill()
	bodyPath.fill()
}
NSGraphicsContext.saveGraphicsState()
bodyPath.addClip()
NSGradient(starting: color(0x5B9AF2), ending: color(0x3D78D8))!.draw(in: NSRect(x: body.minX, y: body.minY, width: body.width, height: 92), angle: -90)
NSGraphicsContext.restoreGraphicsState()

// Screen: wallpaper, menu bar, a window and a dock.
let screen = NSRect(x: body.minX + 18, y: body.minY + 100, width: body.width - 36, height: body.height - 118)
let screenPath = rounded(screen, 16)
NSGraphicsContext.saveGraphicsState()
screenPath.addClip()
NSGradient(starting: color(0x6FB2FF), ending: tone.blended(withFraction: 0.45, of: .black)!)!.draw(in: screen, angle: -60)
color(0xFFFFFF, 0.14).setFill()
NSBezierPath(ovalIn: NSRect(x: screen.minX - 120, y: screen.minY - 260, width: screen.width + 240, height: 420)).fill()
color(0xFFFFFF, 0.30).setFill()
NSRect(x: screen.minX, y: screen.maxY - 22, width: screen.width, height: 22).fill()

let window = NSRect(x: screen.minX + 92, y: screen.minY + 112, width: 330, height: 190)
withShadow(24, -8, 0.3) {
	color(0xF7F8FA).setFill()
	rounded(window, 14).fill()
}
for (index, hex) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
	color(hex).setFill()
	NSBezierPath(ovalIn: NSRect(x: window.minX + 18 + CGFloat(index) * 26, y: window.maxY - 30, width: 16, height: 16)).fill()
}
for (index, lineWidth) in [0.66, 0.48, 0.58].enumerated() {
	color(0x4C8BEA, 0.35).setFill()
	let line = NSRect(x: window.minX + 32, y: window.maxY - 78 - CGFloat(index) * 34, width: window.width * lineWidth, height: 14)
	rounded(line, 7).fill()
}

let dock = NSRect(x: screen.midX - 150, y: screen.minY + 16, width: 300, height: 50)
color(0xFFFFFF, 0.32).setFill()
rounded(dock, 16).fill()
for (index, hex) in [UInt32(0xF28F52), 0x4FB386, 0xE9BD4C, 0x8F75D6, 0xE5728F].enumerated() {
	color(hex).setFill()
	rounded(NSRect(x: dock.minX + 20 + CGFloat(index) * 54, y: dock.minY + 9, width: 32, height: 32), 9).fill()
}

// Pointer: the remote session is being driven from this Mac.
let pointer = NSBezierPath()
let tip = NSPoint(x: 580, y: 640)
pointer.move(to: tip)
pointer.line(to: NSPoint(x: tip.x, y: tip.y - 96))
pointer.line(to: NSPoint(x: tip.x + 23, y: tip.y - 73))
pointer.line(to: NSPoint(x: tip.x + 41, y: tip.y - 112))
pointer.line(to: NSPoint(x: tip.x + 57, y: tip.y - 104))
pointer.line(to: NSPoint(x: tip.x + 39, y: tip.y - 66))
pointer.line(to: NSPoint(x: tip.x + 71, y: tip.y - 66))
pointer.close()
pointer.lineJoinStyle = .round
withShadow(10, -4, 0.35) {
	NSColor.white.setFill()
	pointer.fill()
}
color(0x0E1524).setStroke()
pointer.lineWidth = 7
pointer.stroke()
NSGraphicsContext.restoreGraphicsState()

color(0x000000, 0.08).setStroke()
let bodyRim = rounded(body.insetBy(dx: 1, dy: 1), 43)
bodyRim.lineWidth = 2
bodyRim.stroke()

image.unlockFocus()

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "MacRDPIcon-1024.png"
guard let tiff = image.tiffRepresentation,
      let representation = NSBitmapImageRep(data: tiff),
      let png = representation.representation(using: .png, properties: [:]) else {
	fatalError("could not render the icon")
}
try png.write(to: URL(fileURLWithPath: output))

// Build the icon set (from client/Mac/cli):
//   swift MacRDPIcon.swift /tmp/icon.png
//   for s in 16 32 128 256 512; do
//     sips -z $s $s /tmp/icon.png --out MacRDP.iconset/icon_${s}x${s}.png
//     sips -z $((s*2)) $((s*2)) /tmp/icon.png --out MacRDP.iconset/icon_${s}x${s}@2x.png
//   done
//   iconutil -c icns MacRDP.iconset -o MacRDP.icns
