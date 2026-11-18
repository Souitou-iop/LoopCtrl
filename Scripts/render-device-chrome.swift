import AppKit
import Foundation
import PDFKit

/// Render the Device Hub chrome bundles Xcode ships into PNGs for /remote.
///
/// The PDFs are Apple's, so they are not copied into the repository: the build
/// script reads them from the installed Xcode and writes derived PNGs into a
/// gitignored resource directory. Missing Xcode chrome data is not an error;
/// the page then keeps its CSS shell.

let output = CommandLine.arguments.dropFirst().first ?? "LoopCtrlApp/Resources/DeviceChrome"
let chromeRoot = "/Library/Developer/DeviceKit/Chrome"
/// Bodies exist only for the chromes that ship a composite; the others keep
/// the page's CSS body. Button caps are drawn for every phone chrome.
let ids = (1...13).map { $0 == 1 ? "phone" : "phone\($0)" }

let fileManager = FileManager.default
try fileManager.createDirectory(atPath: output, withIntermediateDirectories: true)

func render(_ source: String, to destination: String, scale: CGFloat = 4) throws {
    guard let document = PDFDocument(url: URL(fileURLWithPath: source)),
          let page = document.page(at: 0) else { return }
    let bounds = page.bounds(for: .mediaBox)
    let width = max(1, Int(bounds.width * scale))
    let height = max(1, Int(bounds.height * scale))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.clear(CGRect(x: 0, y: 0, width: width, height: height))
    context.cgContext.scaleBy(x: scale, y: scale)
    page.draw(with: .mediaBox, to: context.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else { return }
    try data.write(to: URL(fileURLWithPath: destination))
}

func report(_ source: String, _ error: Error) {
    FileHandle.standardError.write(Data("chrome: \(source): \(error)\n".utf8))
}

for id in ids {
    let resources = "\(chromeRoot)/\(id).devicechrome/Contents/Resources"
    let composite = "\(resources)/PhoneComposite.pdf"
    if fileManager.fileExists(atPath: composite) {
        do {
            try render(composite, to: "\(output)/\(id)-body.png")
            print("chrome: \(id)-body.png")
        } catch { report(composite, error) }
    }

    // The caps of the frame buttons, up and pressed, named after the input
    // (action, volume-up, volume-down, power, mute, home). Where each one
    // sits is in the page's CHROME_BUTTONS table, from the same chrome.json.
    guard let data = fileManager.contents(atPath: "\(resources)/chrome.json"),
          let chrome = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let inputs = chrome["inputs"] as? [[String: Any]] else { continue }
    for input in inputs {
        guard let name = input["name"] as? String else { continue }
        for (key, suffix) in [("image", ""), ("imageDown", "-down")] {
            guard let image = input[key] as? String else { continue }
            let source = "\(resources)/\(image).pdf"
            guard fileManager.fileExists(atPath: source) else { continue }
            do {
                try render(source, to: "\(output)/\(id)-\(name)\(suffix).png")
            } catch { report(source, error) }
        }
    }
    print("chrome: \(id) buttons")
}
