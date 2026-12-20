import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let script = URL(filePath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
let project = script.deletingLastPathComponent().deletingLastPathComponent()
let assets = project.appending(path: "AppZap/Assets.xcassets", directoryHint: .isDirectory)
let appIcon = assets.appending(path: "AppIcon.appiconset", directoryHint: .isDirectory)
let rayGunImageSet = assets.appending(path: "RayGun.imageset", directoryHint: .isDirectory)
for directory in [appIcon, rayGunImageSet] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
}

let rayGunURL = project.appending(path: "Artwork/AppZapRayGun.png")
guard let source = CGImageSourceCreateWithURL(rayGunURL as CFURL, nil),
      let rayGun = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: rayGunURL])
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let tileBounds = CGRect(x: 96, y: 96, width: 832, height: 832)
let fullBounds = CGRect(x: 0, y: 0, width: 1024, height: 1024)

func color(_ hex: UInt32) -> CGColor {
    CGColor(srgbRed: Double((hex >> 16) & 255) / 255,
            green: Double((hex >> 8) & 255) / 255,
            blue: Double(hex & 255) / 255, alpha: 1)
}

func drawRayGun(_ context: CGContext, in bounds: CGRect) {
    let aspect = CGFloat(rayGun.width) / CGFloat(rayGun.height)
    let width = min(bounds.width, bounds.height * aspect)
    let height = width / aspect
    context.saveGState()
    context.translateBy(x: bounds.midX - width / 2, y: bounds.midY + height / 2)
    context.scaleBy(x: 1, y: -1)
    context.interpolationQuality = .high
    context.draw(rayGun, in: CGRect(x: 0, y: 0, width: width, height: height))
    context.restoreGState()
}

func drawAmberDisc(_ context: CGContext, pixels: Int) {
    let disc = CGRect(x: 151, y: 142, width: 690, height: 690)
    context.saveGState()
    context.addEllipse(in: disc)
    context.clip()
    let amber = [color(0xDDA463), color(0xBE792E), color(0x995C28)] as CFArray
    let shading = CGGradient(colorsSpace: space, colors: amber, locations: [0, 0.52, 1])!
    context.drawLinearGradient(shading, start: CGPoint(x: disc.minX, y: disc.minY),
                               end: CGPoint(x: disc.maxX, y: disc.maxY), options: [])

    // Keep the subtle rim highlight on larger icons.
    if pixels >= 64 {
        context.setStrokeColor(color(0xF9D4A5).copy(alpha: 0.32)!)
        context.setLineWidth(3)
        context.strokeEllipse(in: disc.insetBy(dx: 2, dy: 2))
    }
    context.restoreGState()
}

func drawTile(_ context: CGContext, pixels: Int) {
    let plate = CGPath(roundedRect: tileBounds, cornerWidth: 183, cornerHeight: 183, transform: nil)
    context.saveGState()
    context.addPath(plate)
    context.clip()
    let metals = [color(0x4A4444), color(0x242126)] as CFArray
    let gradient = CGGradient(colorsSpace: space, colors: metals, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 330, y: 96),
                               end: CGPoint(x: 660, y: 928),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()

    context.setStrokeColor(color(0x655851))
    context.setLineWidth(5)
    context.addPath(CGPath(roundedRect: tileBounds.insetBy(dx: 16, dy: 16), cornerWidth: 167,
                          cornerHeight: 167, transform: nil))
    context.strokePath()

    drawAmberDisc(context, pixels: pixels)
    drawRayGun(context, in: tileBounds.insetBy(dx: 31, dy: 31))
}

func writePNG(pixels: Int, viewport: CGRect, to url: URL, draw: (CGContext) -> Void) throws {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / viewport.width
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: -viewport.minX, y: -viewport.minY)
    draw(context)
    let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(writer, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
}

func writeManifest(images: [[String: String]], to directory: URL) throws {
    let data = try JSONSerialization.data(
        withJSONObject: ["images": images, "info": ["author": "xcode", "version": 1]],
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    )
    try (data + Data([10])).write(to: directory.appending(path: "Contents.json"))
}

var imageEntries: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let filename = "AppIcon-\(points)@\(scale)x.png"
        let pixels = points * scale
        try writePNG(pixels: pixels, viewport: fullBounds, to: appIcon.appending(path: filename)) {
            drawTile($0, pixels: pixels)
        }
        imageEntries.append(["filename": filename, "idiom": "mac", "scale": "\(scale)x",
                             "size": "\(points)x\(points)"])
    }
}
try writeManifest(images: imageEntries, to: appIcon)

let rayGunFilename = "RayGun.png"
try writePNG(pixels: 512, viewport: fullBounds, to: rayGunImageSet.appending(path: rayGunFilename)) {
    drawRayGun($0, in: fullBounds)
}
try writeManifest(images: [["filename": rayGunFilename, "idiom": "universal"]], to: rayGunImageSet)
