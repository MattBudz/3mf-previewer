// Developer tool: renders a 3MF file to a PNG with the same code as the extensions.
// Usage: render3mf input.3mf output.png [--embedded]
import AppKit

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    print("Usage: render3mf input.3mf output.png [--embedded]")
    exit(2)
}
let input = URL(fileURLWithPath: arguments[1])
let output = URL(fileURLWithPath: arguments[2])

do {
    let start = Date()
    let image: NSImage
    var note = "embedded image"
    if arguments.contains("--embedded") {
        guard let thumbnail = try ThumbnailImage.embedded(in: ThreeMFPackage(url: input)) else {
            print("No embedded image")
            exit(1)
        }
        image = NSImage(cgImage: thumbnail, size: .zero)
    } else {
        let model = try ModelScene(url: input)
        note = String(format: "%d triangles, loaded in %.2f s", model.triangleCount, -start.timeIntervalSinceNow)
        image = model.image(size: CGSize(width: 640, height: 480))
    }
    guard let tiff = image.tiffRepresentation,
          let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
        print("Cannot create PNG")
        exit(1)
    }
    try png.write(to: output)
    print("OK  \(input.lastPathComponent): \(note)")
} catch {
    print("ERR \(input.lastPathComponent): \(error.localizedDescription)")
    exit(1)
}
