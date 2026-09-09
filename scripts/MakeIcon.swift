import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

func render(_ size: Int, name: String) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    let plate = CGPath(roundedRect: CGRect(x: 80, y: 80, width: 864, height: 864), cornerWidth: 190, cornerHeight: 190, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -13), blur: 24, color: CGColor(gray: 0, alpha: 0.23))
    context.addPath(plate); context.setFillColor(CGColor(red: 0.95, green: 0.22, blue: 0.2, alpha: 1)); context.fillPath()
    context.restoreGState()
    context.addPath(plate); context.clip()
    let colors = [CGColor(red: 1, green: 0.51, blue: 0.22, alpha: 1), CGColor(red: 0.97, green: 0.18, blue: 0.24, alpha: 1)] as CFArray
    let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 240, y: 960), end: CGPoint(x: 740, y: 40), options: [])

    let apple = CGMutablePath()
    apple.move(to: CGPoint(x: 512, y: 658))
    apple.addCurve(to: CGPoint(x: 280, y: 610), control1: CGPoint(x: 395, y: 731), control2: CGPoint(x: 275, y: 701))
    apple.addCurve(to: CGPoint(x: 317, y: 334), control1: CGPoint(x: 225, y: 544), control2: CGPoint(x: 250, y: 421))
    apple.addCurve(to: CGPoint(x: 474, y: 259), control1: CGPoint(x: 382, y: 247), control2: CGPoint(x: 406, y: 246))
    apple.addCurve(to: CGPoint(x: 550, y: 259), control1: CGPoint(x: 501, y: 268), control2: CGPoint(x: 523, y: 268))
    apple.addCurve(to: CGPoint(x: 707, y: 334), control1: CGPoint(x: 618, y: 246), control2: CGPoint(x: 647, y: 247))
    apple.addCurve(to: CGPoint(x: 744, y: 610), control1: CGPoint(x: 774, y: 421), control2: CGPoint(x: 799, y: 544))
    apple.addCurve(to: CGPoint(x: 512, y: 658), control1: CGPoint(x: 749, y: 701), control2: CGPoint(x: 629, y: 731))
    apple.closeSubpath()
    context.setFillColor(CGColor(red: 1, green: 0.98, blue: 0.92, alpha: 1)); context.addPath(apple); context.fillPath()
    let leaf = CGMutablePath()
    leaf.move(to: CGPoint(x: 505, y: 705))
    leaf.addCurve(to: CGPoint(x: 661, y: 822), control1: CGPoint(x: 511, y: 800), control2: CGPoint(x: 595, y: 831))
    leaf.addCurve(to: CGPoint(x: 505, y: 705), control1: CGPoint(x: 659, y: 752), control2: CGPoint(x: 596, y: 699))
    leaf.closeSubpath(); context.addPath(leaf); context.fillPath()
    context.setStrokeColor(CGColor(red: 0.97, green: 0.30, blue: 0.18, alpha: 1)); context.setLineWidth(23); context.setLineCap(.round)
    context.move(to: CGPoint(x: 427, y: 469)); context.addLine(to: CGPoint(x: 590, y: 469)); context.strokePath()
    context.move(to: CGPoint(x: 551, y: 508)); context.addLine(to: CGPoint(x: 590, y: 469)); context.addLine(to: CGPoint(x: 551, y: 430)); context.strokePath()
    let image = context.makeImage()!
    let url = directory.appendingPathComponent(name)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Could not render app icon") }
}

for pointSize in [16, 32, 128, 256, 512] {
    try render(pointSize, name: "icon_\(pointSize)x\(pointSize).png")
    try render(pointSize * 2, name: "icon_\(pointSize)x\(pointSize)@2x.png")
}
