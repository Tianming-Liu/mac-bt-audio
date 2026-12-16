import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum IconError: Error {
    case usage
    case renderFailed(Int)
    case writeFailed(URL)
}

// Draw the BT. mark in the same 96 × 96 coordinates used by the README artwork.
func drawMark(in context: CGContext) {
    let letters = CGMutablePath()
    letters.move(to: CGPoint(x: 15, y: 30))
    letters.addLine(to: CGPoint(x: 31, y: 30))
    letters.addQuadCurve(to: CGPoint(x: 43, y: 39), control: CGPoint(x: 43, y: 30))
    letters.addQuadCurve(to: CGPoint(x: 38, y: 47), control: CGPoint(x: 43, y: 45))
    letters.addQuadCurve(to: CGPoint(x: 45, y: 56), control: CGPoint(x: 45, y: 49))
    letters.addQuadCurve(to: CGPoint(x: 32, y: 66), control: CGPoint(x: 45, y: 66))
    letters.addLine(to: CGPoint(x: 15, y: 66))
    letters.closeSubpath()

    letters.move(to: CGPoint(x: 24, y: 37))
    letters.addLine(to: CGPoint(x: 24, y: 44))
    letters.addLine(to: CGPoint(x: 30, y: 44))
    letters.addQuadCurve(to: CGPoint(x: 30, y: 37), control: CGPoint(x: 38, y: 40.5))
    letters.closeSubpath()

    letters.move(to: CGPoint(x: 24, y: 51))
    letters.addLine(to: CGPoint(x: 24, y: 59))
    letters.addLine(to: CGPoint(x: 31, y: 59))
    letters.addQuadCurve(to: CGPoint(x: 31, y: 51), control: CGPoint(x: 41, y: 55))
    letters.closeSubpath()

    letters.move(to: CGPoint(x: 45, y: 30))
    letters.addLine(to: CGPoint(x: 73, y: 30))
    letters.addLine(to: CGPoint(x: 73, y: 38))
    letters.addLine(to: CGPoint(x: 63.5, y: 38))
    letters.addLine(to: CGPoint(x: 63.5, y: 66))
    letters.addLine(to: CGPoint(x: 54.5, y: 66))
    letters.addLine(to: CGPoint(x: 54.5, y: 38))
    letters.addLine(to: CGPoint(x: 45, y: 38))
    letters.closeSubpath()

    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.addPath(letters)
    context.fillPath(using: .evenOdd)

    context.setFillColor(red: 10.0 / 255, green: 132.0 / 255, blue: 1, alpha: 1)
    context.fillEllipse(in: CGRect(x: 70, y: 55, width: 11, height: 11))
}

func writeIcon(pixels: Int, to url: URL, colorSpace: CGColorSpace) throws {
    guard let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw IconError.renderFailed(pixels)
    }
    context.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
    context.translateBy(x: 0, y: CGFloat(pixels))
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: 100, y: 100)

    let plate = CGPath(
        roundedRect: CGRect(x: 0, y: 0, width: 824, height: 824),
        cornerWidth: 185, cornerHeight: 185, transform: nil
    )
    context.setFillColor(red: 17.0 / 255, green: 17.0 / 255, blue: 19.0 / 255, alpha: 1)
    context.addPath(plate)
    context.fillPath()
    context.scaleBy(x: 824.0 / 96, y: 824.0 / 96)
    drawMark(in: context)

    guard let image = context.makeImage() else {
        throw IconError.renderFailed(pixels)
    }
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else {
        throw IconError.writeFailed(url)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw IconError.writeFailed(url)
    }
}

func generateIconset() throws {
    guard CommandLine.arguments.count == 2 else {
        throw IconError.usage
    }
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    for size in [16, 32, 128, 256, 512] {
        let basename = "icon_\(size)x\(size)"
        try writeIcon(pixels: size, to: directory.appendingPathComponent("\(basename).png"), colorSpace: sRGB)
        try writeIcon(pixels: size * 2, to: directory.appendingPathComponent("\(basename)@2x.png"), colorSpace: sRGB)
    }
}

do {
    try generateIconset()
} catch {
    fputs("App icon generation failed: \(error)\n", stderr)
    fputs("Usage: swift generate-app-icon.swift <existing .iconset directory>\n", stderr)
    exit(1)
}
