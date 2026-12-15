import AppKit

/// An SF Symbol as a black picture, drawn when asked for: Apple's symbols are not to be kept in this repository.
/// Nil when this Mac has no symbol with that name.
func symbolImage(_ name: String) -> Data? {
    let side = 72.0, room = 60.0
    guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 40, weight: .medium)),
          let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: image) else { return nil }
    let scale = min(room / symbol.size.width, room / symbol.size.height), width = symbol.size.width * scale, height = symbol.size.height * scale
    // The context is kept for each thread.
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    symbol.draw(in: NSRect(x: (side - width) / 2, y: (side - height) / 2, width: width, height: height))
    return image.representation(using: .png, properties: [:])
}

/// The picture at most 560 pixels high or wide, for a page that shows many at once.
func smallImage(_ png: Data) -> Data? {
    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 560] as [CFString: Any]
    guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}
