import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = root.appendingPathComponent(".cache/Archiver.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 64, 128, 256, 512, 1024] {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    let context = NSGraphicsContext.current!.cgContext
    context.setAllowsAntialiasing(true)
    let bounds = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = CGFloat(size) * 0.06
    let ground = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: CGFloat(size) * 0.2, yRadius: CGFloat(size) * 0.2)
    let gradient = NSGradient(starting: NSColor(srgbRed: 0.18, green: 0.48, blue: 0.94, alpha: 1), ending: NSColor(srgbRed: 0.10, green: 0.26, blue: 0.67, alpha: 1))!
    gradient.draw(in: ground, angle: -90)
    let config = NSImage.SymbolConfiguration(pointSize: CGFloat(size) * 0.59, weight: .regular).applying(.init(paletteColors: [.white]))
    if let symbol = NSImage(systemSymbolName: "archivebox.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let symbolSize = symbol.size
        let width = CGFloat(size) * 0.62
        let height = width * symbolSize.height / symbolSize.width
        NSColor.white.set()
        let symbolRect = NSRect(x: (CGFloat(size) - width) / 2, y: (CGFloat(size) - height) / 2, width: width, height: height)
        symbol.draw(in: symbolRect)
    }
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("Cannot render icon") }
    let names: [String]
    switch size {
    case 16: names = ["icon_16x16.png"]
    case 32: names = ["icon_16x16@2x.png", "icon_32x32.png"]
    case 64: names = ["icon_32x32@2x.png"]
    case 128: names = ["icon_128x128.png"]
    case 256: names = ["icon_128x128@2x.png", "icon_256x256.png"]
    case 512: names = ["icon_256x256@2x.png", "icon_512x512.png"]
    default: names = ["icon_512x512@2x.png"]
    }
    for name in names { try png.write(to: iconset.appendingPathComponent(name)) }
}
