// Puts a simulator screenshot in the device's own bezel, as Simulator draws it,
// without Simulator: the bezel, the screen's rounded corners and the camera
// cutout all come from the device type's files in Xcode.
//
//   swift frame-device.swift <screenshot.png> "<device type>" <out.png>
//
// The device type is a name `xcrun simctl list devicetypes` gives, such as
// "iPhone 17 Pro". The output has a transparent surround, so it sits on a light
// or a dark page alike; the bezel is the same in both.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: frame-device <screenshot.png> <device type> <out.png>\n".utf8))
    exit(2)
}
let screenshotURL = URL(fileURLWithPath: arguments[1])
let deviceName = arguments[2]
let outputURL = URL(fileURLWithPath: arguments[3])

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("frame-device: \(message)\n".utf8))
    exit(1)
}

// MARK: Where Xcode keeps the device and its chrome

let deviceTypeFolders = [
    "/Library/Developer/CoreSimulator/Profiles/DeviceTypes",
    "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Library/Developer/CoreSimulator/Profiles/DeviceTypes",
]
guard let deviceResources = deviceTypeFolders
    .map({ URL(fileURLWithPath: $0).appending(path: "\(deviceName).simdevicetype/Contents/Resources") })
    .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { fail("no device type named \(deviceName)") }

func plist(_ url: URL) -> [String: Any] {
    guard let data = try? Data(contentsOf: url),
          let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { fail("cannot read \(url.path)") }
    return value
}

let profile = plist(deviceResources.appending(path: "profile.plist"))
let capabilities = plist(deviceResources.appending(path: "capabilities.plist"))
let deviceCapabilities = capabilities["capabilities"] as? [String: Any] ?? [:]
let screenScale: Double = ((deviceCapabilities["ScreenDimensionsCapability"] as? [String: Any])?["main-screen-scale"] as? Double)
    ?? ((deviceCapabilities["ArtworkTraits"] as? [String: Any])?["ArtworkDeviceScaleFactor"] as? Double)
    ?? { fail("\(deviceName) gives no screen scale") }()
guard let chromeID = profile["chromeIdentifier"] as? String else { fail("\(deviceName) names no chrome") }

let chromeFolder = URL(fileURLWithPath: "/Library/Developer/DeviceKit/Chrome")
let chromeBundles = (try? FileManager.default.contentsOfDirectory(at: chromeFolder, includingPropertiesForKeys: nil)) ?? []
guard let chrome = chromeBundles.first(where: {
    (plist($0.appending(path: "Contents/Info.plist"))["CFBundleIdentifier"] as? String) == chromeID
})?.appending(path: "Contents/Resources") else { fail("no chrome bundle \(chromeID)") }

struct ChromeFile: Decodable {
    struct Images: Decodable {
        struct Sizing: Decodable { var leftWidth: Double; var rightWidth: Double; var topHeight: Double; var bottomHeight: Double }
        /// One picture of the whole body (phones, watches)...
        var composite: String?
        /// ...or nine pieces around the screen (tablets): corners, and edges that stretch.
        var topLeft: String?, top: String?, topRight: String?, right: String?
        var bottomRight: String?, bottom: String?, bottomLeft: String?, left: String?
        var sizing: Sizing?
    }
    struct Input: Decodable {
        struct Offsets: Decodable { var normal: Point }
        struct Point: Decodable { var x: Double; var y: Double }
        var image: String?
        var onTop: Bool?
        var anchor: String?
        var offsets: Offsets?
    }
    var images: Images
    var inputs: [Input]?
}
guard let chromeData = try? Data(contentsOf: chrome.appending(path: "chrome.json")),
      let chromeFile = try? JSONDecoder().decode(ChromeFile.self, from: chromeData) else { fail("cannot read chrome.json") }

// MARK: Drawing

func pdf(_ url: URL) -> CGPDFPage? {
    CGPDFDocument(url as CFURL)?.page(at: 1)
}

func pdfSize(_ page: CGPDFPage) -> CGSize {
    page.getBoxRect(.mediaBox).size
}

/// Draws a PDF page into `rect`, given in pixels from the top left of a canvas `height` tall.
func draw(_ page: CGPDFPage, in rect: CGRect, on context: CGContext, height: CGFloat) {
    let box = page.getBoxRect(.mediaBox)
    context.saveGState()
    // Some pieces draw past their box; stretched, that would cover their neighbours.
    context.clip(to: CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height))
    context.translateBy(x: rect.minX, y: height - rect.maxY)
    context.scaleBy(x: rect.width / box.width, y: rect.height / box.height)
    context.drawPDFPage(page)
    context.restoreGState()
}

func bitmap(_ width: Int, _ height: Int) -> CGContext {
    CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

guard let source = CGImageSourceCreateWithURL(screenshotURL as CFURL, nil),
      let screenshot = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fail("cannot read the screenshot") }
let images = chromeFile.images
let composite = images.composite.flatMap { pdf(chrome.appending(path: "\($0).pdf")) }
func piece(_ name: String?) -> CGPDFPage? { name.flatMap { pdf(chrome.appending(path: "\($0).pdf")) } }
let pieces = [images.topLeft, images.top, images.topRight, images.right,
              images.bottomRight, images.bottom, images.bottomLeft, images.left].map(piece)
guard composite != nil || (!pieces.contains(where: { $0 == nil }) && images.sizing != nil) else {
    fail("chrome \(chromeID) has neither a composite nor nine pieces")
}

let screen = CGSize(width: screenshot.width, height: screenshot.height)
let body: CGSize
if let composite {
    body = CGSize(width: (pdfSize(composite).width * screenScale).rounded(),
                  height: (pdfSize(composite).height * screenScale).rounded())
} else {
    let sizing = images.sizing!
    body = CGSize(width: screen.width + (sizing.leftWidth + sizing.rightWidth) * screenScale,
                  height: screen.height + (sizing.topHeight + sizing.bottomHeight) * screenScale)
}
guard body.width > screen.width, body.height > screen.height, screen.height > screen.width else {
    fail("the screenshot (\(Int(screen.width))x\(Int(screen.height))) is not this device's portrait screen")
}

// The buttons stand a little proud of the body; leave room for them. A
// phone's are on its sides; a tablet's on its side and top.
let margin = ((composite != nil ? 4 : 8) * screenScale).rounded()
let topMargin = composite != nil ? 0 : margin
let canvas = CGSize(width: body.width + 2 * margin, height: body.height + 2 * topMargin)
let bodyRect = CGRect(x: margin, y: topMargin, width: body.width, height: body.height)
let screenRect = CGRect(x: bodyRect.minX + (body.width - screen.width) / 2,
                        y: bodyRect.minY + (body.height - screen.height) / 2,
                        width: screen.width, height: screen.height)
if composite == nil, let sizing = images.sizing, sizing.leftWidth != sizing.rightWidth || sizing.topHeight != sizing.bottomHeight {
    fail("chrome \(chromeID) has a bezel thicker on one side; frame-device centres the screen")
}

let context = bitmap(Int(canvas.width), Int(canvas.height))

func drawButtons(onTop: Bool) {
    for input in chromeFile.inputs ?? [] where (input.onTop ?? false) == onTop {
        guard let name = input.image, let offset = input.offsets?.normal,
              let page = pdf(chrome.appending(path: "\(name).pdf")) else { continue }
        let size = CGSize(width: pdfSize(page).width * screenScale, height: pdfSize(page).height * screenScale)
        let x: CGFloat, y: CGFloat
        switch input.anchor {
        case "top":
            // Along the top edge, measured from the right corner, standing up out of it.
            x = bodyRect.maxX + offset.x * screenScale - size.width
            y = bodyRect.minY + offset.y * screenScale - size.height
        case "right":
            x = composite != nil ? bodyRect.maxX + margin - size.width : bodyRect.maxX + offset.x * screenScale
            y = bodyRect.minY + offset.y * screenScale
        default:
            x = composite != nil ? bodyRect.minX - margin : bodyRect.minX - offset.x * screenScale - size.width
            y = bodyRect.minY + offset.y * screenScale
        }
        draw(page, in: CGRect(x: x, y: y, width: size.width, height: size.height), on: context, height: canvas.height)
    }
}

drawButtons(onTop: false)
if let composite {
    draw(composite, in: bodyRect, on: context, height: canvas.height)
} else {
    // Corners at their own size; the edges stretched between them.
    let size = pieces.map { CGSize(width: pdfSize($0!).width * screenScale, height: pdfSize($0!).height * screenScale) }
    let (tl, t, tr, r, br, b, bl, l) = (size[0], size[1], size[2], size[3], size[4], size[5], size[6], size[7])
    let frames = [
        CGRect(x: bodyRect.minX, y: bodyRect.minY, width: tl.width, height: tl.height),
        CGRect(x: bodyRect.minX + tl.width, y: bodyRect.minY, width: body.width - tl.width - tr.width, height: t.height),
        CGRect(x: bodyRect.maxX - tr.width, y: bodyRect.minY, width: tr.width, height: tr.height),
        CGRect(x: bodyRect.maxX - r.width, y: bodyRect.minY + tr.height, width: r.width, height: body.height - tr.height - br.height),
        CGRect(x: bodyRect.maxX - br.width, y: bodyRect.maxY - br.height, width: br.width, height: br.height),
        CGRect(x: bodyRect.minX + bl.width, y: bodyRect.maxY - b.height, width: body.width - bl.width - br.width, height: b.height),
        CGRect(x: bodyRect.minX, y: bodyRect.maxY - bl.height, width: bl.width, height: bl.height),
        CGRect(x: bodyRect.minX, y: bodyRect.minY + tl.height, width: l.width, height: body.height - tl.height - bl.height),
    ]
    for (page, frame) in zip(pieces, frames) { draw(page!, in: frame, on: context, height: canvas.height) }
}

// The screen, with the device's own rounded corners.
let screenLayer = bitmap(Int(screen.width), Int(screen.height))
screenLayer.draw(screenshot, in: CGRect(origin: .zero, size: screen))
if let maskName = profile["framebufferMask"] as? String,
   let mask = pdf(deviceResources.appending(path: "\(maskName).pdf")) {
    screenLayer.setBlendMode(.destinationIn)
    draw(mask, in: CGRect(origin: .zero, size: screen), on: screenLayer, height: screen.height)
}
context.draw(screenLayer.makeImage()!, in: CGRect(x: screenRect.minX, y: canvas.height - screenRect.maxY,
                                                  width: screen.width, height: screen.height))

// The Dynamic Island. Its art in the device type is an empty page, and
// Simulator draws a black capsule; this one is measured off a Simulator
// window capture: 122.3 x 35.7 points, 13.7 points below the top of the screen.
if profile["sensorBarImage"] != nil {
    let size = CGSize(width: 122.33 * screenScale, height: 35.67 * screenScale)
    let island = CGRect(x: screenRect.midX - size.width / 2, y: screenRect.minY + 13.67 * screenScale,
                        width: size.width, height: size.height)
    let flipped = CGRect(x: island.minX, y: canvas.height - island.maxY, width: island.width, height: island.height)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.addPath(CGPath(roundedRect: flipped, cornerWidth: size.height / 2, cornerHeight: size.height / 2, transform: nil))
    context.fillPath()
}
drawButtons(onTop: true)

guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil)
else { fail("cannot write \(outputURL.path)") }
CGImageDestinationAddImage(destination, context.makeImage()!, nil)
guard CGImageDestinationFinalize(destination) else { fail("cannot write \(outputURL.path)") }
