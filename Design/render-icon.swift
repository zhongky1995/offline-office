import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [red, green, blue, alpha])!
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func fill(_ path: CGPath, with color: CGColor, in context: CGContext) {
    context.addPath(path)
    context.setFillColor(color)
    context.fillPath()
}

func gradient(_ path: CGPath, colors: [CGColor], from start: CGPoint, to end: CGPoint, in context: CGContext) {
    context.saveGState()
    context.addPath(path)
    context.clip()
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil)!
    context.drawLinearGradient(gradient, start: start, end: end,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

func draw(size: Int) -> CGImage {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: 0, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    let tile = rounded(CGRect(x: 92, y: 105, width: 840, height: 840), 207)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -11), blur: 26, color: color(0.01, 0.13, 0.13, 0.23))
    fill(tile, with: color(0.02, 0.19, 0.18), in: context)
    context.restoreGState()
    gradient(tile, colors: [color(0.16, 0.60, 0.51), color(0.03, 0.31, 0.30), color(0.015, 0.24, 0.25)],
             from: CGPoint(x: 174, y: 997), to: CGPoint(x: 899, y: 105), in: context)

    let back = rounded(CGRect(x: 284, y: 273, width: 365, height: 435), 51)
    gradient(back, colors: [color(0.48, 0.79, 0.70), color(0.23, 0.62, 0.57)],
             from: CGPoint(x: 284, y: 704), to: CGPoint(x: 635, y: 284), in: context)

    let page = CGMutablePath()
    page.move(to: CGPoint(x: 425, y: 766))
    page.addLine(to: CGPoint(x: 594, y: 766))
    page.addQuadCurve(to: CGPoint(x: 626, y: 753), control: CGPoint(x: 613, y: 766))
    page.addLine(to: CGPoint(x: 726, y: 653))
    page.addQuadCurve(to: CGPoint(x: 739, y: 621), control: CGPoint(x: 739, y: 640))
    page.addLine(to: CGPoint(x: 739, y: 384))
    page.addQuadCurve(to: CGPoint(x: 687, y: 332), control: CGPoint(x: 739, y: 332))
    page.addLine(to: CGPoint(x: 425, y: 332))
    page.addQuadCurve(to: CGPoint(x: 373, y: 384), control: CGPoint(x: 373, y: 332))
    page.addLine(to: CGPoint(x: 373, y: 714))
    page.addQuadCurve(to: CGPoint(x: 425, y: 766), control: CGPoint(x: 373, y: 766))
    page.closeSubpath()

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -13), blur: 27, color: color(0.01, 0.11, 0.13, 0.24))
    fill(page, with: color(0.99, 1, 0.97), in: context)
    context.restoreGState()
    gradient(page, colors: [color(0.99, 1, 0.97), color(0.88, 0.96, 0.92)],
             from: CGPoint(x: 424, y: 766), to: CGPoint(x: 690, y: 326), in: context)

    let fold = CGMutablePath()
    fold.move(to: CGPoint(x: 603, y: 765))
    fold.addQuadCurve(to: CGPoint(x: 626, y: 753), control: CGPoint(x: 616, y: 763))
    fold.addLine(to: CGPoint(x: 726, y: 653))
    fold.addQuadCurve(to: CGPoint(x: 738, y: 628), control: CGPoint(x: 736, y: 641))
    fold.addLine(to: CGPoint(x: 646, y: 628))
    fold.addQuadCurve(to: CGPoint(x: 603, y: 671), control: CGPoint(x: 603, y: 628))
    fold.closeSubpath()
    fill(fold, with: color(0.62, 0.84, 0.77), in: context)

    fill(rounded(CGRect(x: 455, y: 548, width: 195, height: 31), 15.5),
         with: color(0.09, 0.45, 0.40), in: context)
    fill(rounded(CGRect(x: 455, y: 480, width: 138, height: 27), 13.5),
         with: color(0.39, 0.66, 0.60), in: context)
    fill(rounded(CGRect(x: 455, y: 413, width: 92, height: 27), 13.5),
         with: color(0.39, 0.66, 0.60), in: context)
    return context.makeImage()!
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 1 ? "" : "@2x"
        let url = folder.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, draw(size: points * scale), nil)
        if !CGImageDestinationFinalize(output) { throw CocoaError(.fileWriteUnknown) }
    }
}
