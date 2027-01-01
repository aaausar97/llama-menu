import AppKit

let side = 1280
let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
func bitmap(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
              bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo)!
}

let master = bitmap(side)
let robot = NSAttributedString(string: "🤖", attributes: [.font: NSFont(name: "Apple Color Emoji", size: 1024)!])
let size = robot.size()
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(cgContext: master, flipped: false)
robot.draw(at: CGPoint(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2))
NSGraphicsContext.restoreGraphicsState()

// Use the painted bounds, not the font's advance and line height, to center the artwork.
let pixels = master.data!.assumingMemoryBound(to: UInt8.self)
var left = side, top = side, right = -1, bottom = -1
for y in 0..<side {
    let row = pixels + y * master.bytesPerRow
    for x in 0..<side where row[x * 4 + 3] != 0 {
        left = min(left, x)
        top = min(top, y)
        right = max(right, x)
        bottom = y
    }
}
precondition(left > 0 && top > 0 && right < side - 1 && bottom < side - 1 && right >= left,
             "Robot glyph is empty or clipped")
let bounds = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
let glyph = master.makeImage()!.cropping(to: bounds)!
let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let edge = points * scale
        let factor = CGFloat(edge) * 0.84 / max(bounds.width, bounds.height)
        let w = bounds.width * factor, h = bounds.height * factor
        let image = bitmap(edge)
        image.interpolationQuality = .high
        image.draw(glyph, in: CGRect(x: (CGFloat(edge) - w) / 2, y: (CGFloat(edge) - h) / 2, width: w, height: h))
        let filename = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try NSBitmapImageRep(cgImage: image.makeImage()!).representation(using: .png, properties: [:])!
            .write(to: iconset.appendingPathComponent(filename))
    }
}
