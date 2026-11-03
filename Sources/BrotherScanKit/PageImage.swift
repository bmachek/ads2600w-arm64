import CoreGraphics
import Foundation
import ImageIO

/// Conversions between scanned pages and bitmaps, plus the host side features of the original driver.
public enum PageImage {
    public static func bitmap(of page: ScannedPage) throws -> Bitmap {
        switch page.content {
        case .bitmap(let bitmap):
            return bitmap
        case .jpeg(let data):
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw ScannerError.protocolViolation("JPEG konnte nicht dekodiert werden")
            }
            return try bitmap(from: image)
        }
    }

    static func bitmap(from image: CGImage) throws -> Bitmap {
        let gray = image.colorSpace?.model == .monochrome
        let (w, h) = (image.width, image.height)
        let components = gray ? 1 : 4
        var buffer = [UInt8](repeating: 0, count: w * h * components)
        let info = gray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let space = gray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * components, space: space, bitmapInfo: info) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw ScannerError.protocolViolation("Bild konnte nicht gerendert werden") }
        if gray {
            return Bitmap(width: w, height: h, bytesPerRow: w, format: .gray8, pixels: buffer)
        }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = buffer[i * 4]
            rgb[i * 3 + 1] = buffer[i * 4 + 1]
            rgb[i * 3 + 2] = buffer[i * 4 + 2]
        }
        return Bitmap(width: w, height: h, bytesPerRow: w * 3, format: .rgb8, pixels: rgb)
    }

    public static func cgImage(of page: ScannedPage) -> CGImage? {
        switch page.content {
        case .jpeg(let data):
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        case .bitmap(let bitmap):
            return cgImage(of: bitmap)
        }
    }

    public static func cgImage(of bitmap: Bitmap) -> CGImage? {
        var pixels = bitmap.pixels
        let bits: Int, perPixel: Int
        let space: CGColorSpace
        switch bitmap.format {
        case .bilevel:
            // CoreGraphics treats 1 as white in a gray image.
            pixels = pixels.map { ~$0 }
            (bits, perPixel) = (1, 1)
            space = CGColorSpaceCreateDeviceGray()
        case .gray8:
            (bits, perPixel) = (8, 8)
            space = CGColorSpaceCreateDeviceGray()
        case .rgb8:
            (bits, perPixel) = (8, 24)
            space = CGColorSpace(name: CGColorSpace.sRGB)!
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: bitmap.width, height: bitmap.height, bitsPerComponent: bits, bitsPerPixel: perPixel,
                       bytesPerRow: bitmap.bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Blank page detection

    /// Fraction of ink on the page (0...1), ignoring a border of 5 % where scanner shadows live.
    /// Works on 8x8 averaged blocks so single dust specks do not count.
    public static func inkRatio(_ bitmap: Bitmap) -> Double {
        let block = 8
        let cols = bitmap.width / block, rows = bitmap.height / block
        guard cols > 4, rows > 4 else { return 1 }
        var values = [UInt8](repeating: 255, count: cols * rows)
        bitmap.pixels.withUnsafeBufferPointer { p in
            for r in 0..<rows {
                for c in 0..<cols {
                    var sum = 0
                    for y in (r * block)..<((r + 1) * block) {
                        let row = y * bitmap.bytesPerRow
                        switch bitmap.format {
                        case .bilevel:
                            for x in (c * block)..<((c + 1) * block) {
                                let bit = (p[row + x / 8] >> UInt8(7 - x % 8)) & 1
                                sum += bit == 1 ? 0 : 255
                            }
                        case .gray8:
                            for x in (c * block)..<((c + 1) * block) { sum += Int(p[row + x]) }
                        case .rgb8:
                            for x in (c * block)..<((c + 1) * block) {
                                // The darkest channel, so saturated colours count as ink as well.
                                sum += Int(min(p[row + x * 3], p[row + x * 3 + 1], p[row + x * 3 + 2]))
                            }
                        }
                    }
                    values[r * cols + c] = UInt8(sum / (block * block))
                }
            }
        }
        let marginX = cols / 20, marginY = rows / 20
        var histogram = [Int](repeating: 0, count: 256)
        for r in marginY..<(rows - marginY) {
            for c in marginX..<(cols - marginX) { histogram[Int(values[r * cols + c])] += 1 }
        }
        let total = histogram.reduce(0, +)
        guard total > 0 else { return 1 }
        // The most frequent level is the paper; what is clearly darker is ink.
        let paper = histogram.indices.max { histogram[$0] < histogram[$1] } ?? 255
        let ink = histogram[0..<max(0, paper - 32)].reduce(0, +)
        return Double(ink) / Double(total)
    }

    /// Level 0...10 as in the original driver: higher levels accept more ink on a "blank" page.
    public static func isBlank(_ bitmap: Bitmap, level: Int) -> Bool {
        inkRatio(bitmap) <= 0.0002 * pow(50, Double(level) / 10)
    }

    // MARK: Noise reduction

    /// Removes isolated specks: black dots in bilevel images, and single outliers in gray or colour images.
    public static func reduceNoise(_ b: Bitmap) -> Bitmap {
        var out = b
        guard b.width > 2, b.height > 2 else { return b }
        switch b.format {
        case .bilevel:
            func bit(_ x: Int, _ y: Int) -> UInt8 { (b.pixels[y * b.bytesPerRow + x / 8] >> UInt8(7 - x % 8)) & 1 }
            for y in 1..<(b.height - 1) {
                for x in 1..<(b.width - 1) where bit(x, y) == 1 {
                    var neighbours = 0
                    for dy in -1...1 {
                        for dx in -1...1 where dx != 0 || dy != 0 { neighbours += Int(bit(x + dx, y + dy)) }
                    }
                    if neighbours == 0 { out.pixels[y * b.bytesPerRow + x / 8] &= ~(UInt8(0x80) >> UInt8(x % 8)) }
                }
            }
        case .gray8, .rgb8:
            let channels = b.format == .rgb8 ? 3 : 1
            b.pixels.withUnsafeBufferPointer { p in
                out.pixels.withUnsafeMutableBufferPointer { o in
                    var window = [UInt8](repeating: 0, count: 9)
                    for y in 1..<(b.height - 1) {
                        for x in 1..<(b.width - 1) {
                            for ch in 0..<channels {
                                var n = 0
                                for dy in -1...1 {
                                    for dx in -1...1 {
                                        window[n] = p[(y + dy) * b.bytesPerRow + (x + dx) * channels + ch]
                                        n += 1
                                    }
                                }
                                window.sort()
                                let centre = Int(p[y * b.bytesPerRow + x * channels + ch])
                                // Only outliers are replaced, this keeps text edges sharp.
                                if abs(centre - Int(window[4])) > 48 {
                                    o[y * b.bytesPerRow + x * channels + ch] = window[4]
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    // MARK: Geometry

    /// Fills the page margins with a solid colour.
    public static func fillEdges(_ b: Bitmap, _ fill: EdgeFill, resolution: Int) -> Bitmap {
        var out = b
        let px = { (mm: Double) in Int((mm * Double(resolution) / 25.4).rounded()) }
        let left = min(px(fill.left), b.width), right = min(px(fill.right), b.width)
        let top = min(px(fill.top), b.height), bottom = min(px(fill.bottom), b.height)
        let white = fill.color == .white
        for y in 0..<b.height {
            let wholeRow = y < top || y >= b.height - bottom
            for x in 0..<b.width where wholeRow || x < left || x >= b.width - right {
                switch b.format {
                case .bilevel:
                    let mask = UInt8(0x80) >> UInt8(x % 8)
                    let i = y * b.bytesPerRow + x / 8
                    if white { out.pixels[i] &= ~mask } else { out.pixels[i] |= mask }
                case .gray8:
                    out.pixels[y * b.bytesPerRow + x] = white ? 0xFF : 0
                case .rgb8:
                    let i = y * b.bytesPerRow + x * 3
                    out.pixels[i] = white ? 0xFF : 0
                    out.pixels[i + 1] = white ? 0xFF : 0
                    out.pixels[i + 2] = white ? 0xFF : 0
                }
            }
        }
        return out
    }

    /// Rotates clockwise by 90, 180 or 270 degrees.
    public static func rotate(_ b: Bitmap, degrees: Int) -> Bitmap {
        let turn = ((degrees % 360) + 360) % 360
        guard turn != 0 else { return b }
        let swap = turn != 180
        let w = swap ? b.height : b.width, h = swap ? b.width : b.height
        func target(_ x: Int, _ y: Int) -> (Int, Int) {
            switch turn {
            case 90: return (b.height - 1 - y, x)
            case 180: return (b.width - 1 - x, b.height - 1 - y)
            default: return (y, b.width - 1 - x)
            }
        }
        switch b.format {
        case .bilevel:
            let row = (w + 7) / 8
            var pixels = [UInt8](repeating: 0, count: row * h)
            for y in 0..<b.height {
                for x in 0..<b.width where (b.pixels[y * b.bytesPerRow + x / 8] >> UInt8(7 - x % 8)) & 1 == 1 {
                    let (tx, ty) = target(x, y)
                    pixels[ty * row + tx / 8] |= UInt8(0x80) >> UInt8(tx % 8)
                }
            }
            return Bitmap(width: w, height: h, bytesPerRow: row, format: .bilevel, pixels: pixels)
        case .gray8, .rgb8:
            let channels = b.format == .rgb8 ? 3 : 1
            let row = w * channels
            var pixels = [UInt8](repeating: 0, count: row * h)
            for y in 0..<b.height {
                for x in 0..<b.width {
                    let (tx, ty) = target(x, y)
                    for ch in 0..<channels {
                        pixels[ty * row + tx * channels + ch] = b.pixels[y * b.bytesPerRow + x * channels + ch]
                    }
                }
            }
            return Bitmap(width: w, height: h, bytesPerRow: row, format: b.format, pixels: pixels)
        }
    }

    /// Doubles the resolution. The device stops at 600 dpi, its 1200 dpi setting exists only as interpolation.
    public static func upscale2x(_ b: Bitmap) -> Bitmap {
        switch b.format {
        case .bilevel:
            let w = b.width * 2, h = b.height * 2, row = (w + 7) / 8
            var pixels = [UInt8](repeating: 0, count: row * h)
            for y in 0..<b.height {
                for x in 0..<b.width where (b.pixels[y * b.bytesPerRow + x / 8] >> UInt8(7 - x % 8)) & 1 == 1 {
                    for dy in 0...1 {
                        for dx in 0...1 {
                            let tx = x * 2 + dx
                            pixels[(y * 2 + dy) * row + tx / 8] |= UInt8(0x80) >> UInt8(tx % 8)
                        }
                    }
                }
            }
            return Bitmap(width: w, height: h, bytesPerRow: row, format: .bilevel, pixels: pixels)
        case .gray8, .rgb8:
            let channels = b.format == .rgb8 ? 3 : 1
            let w = b.width * 2, h = b.height * 2, row = w * channels
            var pixels = [UInt8](repeating: 0, count: row * h)
            // Bilinear interpolation.
            for y in 0..<h {
                let sy = min(y / 2, b.height - 1), sy2 = min(sy + (y & 1), b.height - 1)
                for x in 0..<w {
                    let sx = min(x / 2, b.width - 1), sx2 = min(sx + (x & 1), b.width - 1)
                    for ch in 0..<channels {
                        let a = Int(b.pixels[sy * b.bytesPerRow + sx * channels + ch])
                        let c = Int(b.pixels[sy * b.bytesPerRow + sx2 * channels + ch])
                        let d = Int(b.pixels[sy2 * b.bytesPerRow + sx * channels + ch])
                        let e = Int(b.pixels[sy2 * b.bytesPerRow + sx2 * channels + ch])
                        pixels[y * row + x * channels + ch] = UInt8((a + c + d + e + 2) / 4)
                    }
                }
            }
            return Bitmap(width: w, height: h, bytesPerRow: row, format: b.format, pixels: pixels)
        }
    }
}

/// Applies the host side options of a scan to a finished page. Returns nil if the page was blank and is dropped.
public func postProcess(_ page: ScannedPage, options: ScanOptions) throws -> ScannedPage? {
    let shortEdgeBack = options.duplex == .shortEdge && page.isBack
    let rotation = (options.rotation + (shortEdgeBack ? 180 : 0)) % 360
    let needsPixels = options.blankPageRemovalLevel != nil || options.reduceNoise || options.edgeFill != nil
        || rotation != 0 || options.resolution > options.deviceResolution
    guard needsPixels else { return page }

    var bitmap = try PageImage.bitmap(of: page)
    if let level = options.blankPageRemovalLevel, PageImage.isBlank(bitmap, level: level) { return nil }
    // JPEG data stays untouched if blank detection was the only thing that needed the pixels.
    if !options.reduceNoise, options.edgeFill == nil, rotation == 0, options.resolution <= options.deviceResolution {
        return page
    }
    if options.reduceNoise { bitmap = PageImage.reduceNoise(bitmap) }
    if let fill = options.edgeFill { bitmap = PageImage.fillEdges(bitmap, fill, resolution: page.resolution) }
    if rotation != 0 { bitmap = PageImage.rotate(bitmap, degrees: rotation) }
    var resolution = page.resolution
    if options.resolution > options.deviceResolution {
        bitmap = PageImage.upscale2x(bitmap)
        resolution = options.resolution
    }
    var result = page
    result.content = .bitmap(bitmap)
    result.resolution = resolution
    // Rotation and interpolation change the geometry, so the nominal size no longer applies.
    if rotation % 180 != 0 { result.nominalHeight = nil }
    else if let nominal = page.nominalHeight { result.nominalHeight = nominal * resolution / page.resolution }
    return result
}
