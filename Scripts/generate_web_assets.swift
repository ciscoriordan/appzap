import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let script = URL(filePath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
let project = script.deletingLastPathComponent().deletingLastPathComponent()
let artwork = project.appending(path: "Artwork/AppZapRayGun.png")
let output = CommandLine.arguments.dropFirst().first.map { URL(filePath: $0, directoryHint: .isDirectory) }
    ?? project.appending(path: "Artwork/Web", directoryHint: .isDirectory)

guard let source = CGImageSourceCreateWithURL(artwork as CFURL, nil),
      let rayGun = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: artwork])
}
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func png(size: Int) throws -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let side = CGFloat(size)
    let diameter = 0.85 * side
    let disc = CGRect(x: 0.48 * side - diameter / 2, y: 0.52 * side - diameter / 2,
                      width: diameter, height: diameter)
    context.setFillColor(CGColor(srgbRed: 190.0 / 255, green: 121.0 / 255,
                                 blue: 46.0 / 255, alpha: 1))
    context.fillEllipse(in: disc)

    let available = side * 0.93
    let aspect = CGFloat(rayGun.width) / CGFloat(rayGun.height)
    let width = min(available, available * aspect)
    let height = width / aspect
    context.interpolationQuality = .high
    context.draw(rayGun, in: CGRect(x: (side - width) / 2, y: (side - height) / 2,
                                   width: width, height: height))

    let buffer = NSMutableData()
    guard let writer = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(writer, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
    return buffer as Data
}

func append<Integer: FixedWidthInteger>(_ value: Integer, to bytes: inout Data) {
    var encoded = value.littleEndian
    withUnsafeBytes(of: &encoded) { bytes.append(contentsOf: $0) }
}

try png(size: 512).write(to: output.appending(path: "appzap-ray-gun.png"), options: .atomic)

// An ICO directory points to separate PNGs so the browser can choose its native tab size.
let iconImages = try [16, 32, 48].map { (size: $0, data: try png(size: $0)) }
var favicon = Data()
append(UInt16(0), to: &favicon)
append(UInt16(1), to: &favicon)
append(UInt16(iconImages.count), to: &favicon)

var dataOffset = 6 + iconImages.count * 16
for icon in iconImages {
    favicon.append(contentsOf: [UInt8(icon.size), UInt8(icon.size), 0, 0])
    append(UInt16(1), to: &favicon)
    append(UInt16(32), to: &favicon)
    append(UInt32(icon.data.count), to: &favicon)
    append(UInt32(dataOffset), to: &favicon)
    dataOffset += icon.data.count
}
for icon in iconImages { favicon.append(icon.data) }

try favicon.write(to: output.appending(path: "favicon.ico"), options: .atomic)
