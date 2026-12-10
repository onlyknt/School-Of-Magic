import CoreText
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// Core Text shapes OpenType ligatures (e.g. "play_arrow") in the bundled
// Material Symbols font, avoiding system-font substitution.
struct MaterialSymbolView: View {
    let name: String
    let size: CGFloat
    let color: Color
    var filled = false

    var body: some View {
        renderedImage
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    private var renderedImage: Image {
        guard let cgImage = Self.renderSymbolCGImage(name: name, size: size) else {
            return Image(systemName: "questionmark")
        }
        #if canImport(UIKit)
        return Image(uiImage: UIImage(cgImage: cgImage)).renderingMode(.template)
        #else
        return Image(
            nsImage: NSImage(
                cgImage: cgImage,
                size: NSSize(width: size, height: size)
            )
        )
        .renderingMode(.template)
        #endif
    }

    static func renderSymbolCGImage(name: String, size: CGFloat, scale: CGFloat = 3.0) -> CGImage? {
        LauncherFonts.register()

        let font = CTFontCreateWithName("MaterialSymbolsOutlined-Regular" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTLigatureAttributeName as String): 2,
        ]
        let attributed = NSAttributedString(string: name, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !glyphBounds.isEmpty else { return nil }

        let pixelSize = max(Int(ceil(size * scale)), 1)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(
            data: nil,
            width: pixelSize,
            height: pixelSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.scaleBy(x: scale, y: scale)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setFillColor(gray: 1, alpha: 1)

        // Center the shaped ligature glyph inside the square icon box.
        let originX = (size - glyphBounds.width) * 0.5 - glyphBounds.minX
        let originY = (size - glyphBounds.height) * 0.5 - glyphBounds.minY
        context.textPosition = CGPoint(x: originX, y: originY)
        CTLineDraw(line, context)

        return context.makeImage()
    }
}
