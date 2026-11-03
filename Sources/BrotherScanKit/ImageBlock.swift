import Foundation

/// Uncompressed image in memory, rows are packed without padding beyond `bytesPerRow`.
public struct Bitmap: Equatable, Sendable {
    public enum Format: Sendable, Equatable {
        /// One bit per pixel, most significant bit first, 1 means black.
        case bilevel
        case gray8
        case rgb8
    }

    public var width: Int
    public var height: Int
    public var bytesPerRow: Int
    public var format: Format
    public var pixels: [UInt8]

    public init(width: Int, height: Int, bytesPerRow: Int, format: Format, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.format = format
        self.pixels = pixels
    }
}

/// Decoding of the image records, based on `CParseExeCmdRes_v1::ParseXcmdImageDataInfo`.
enum ImageBlock {
    /// Bit 5 of the record type marks JPEG data.
    static func isJPEG(_ type: UInt8) -> Bool { type & 0x20 != 0 }

    /// Bits 0-1 equal to 2 mean run length (PackBits) coded data, anything else is uncompressed.
    /// Gray and bilevel lines both arrive as type 0x42; white is 0xFF in gray and 0 bits in bilevel data.
    static func isPackBits(_ type: UInt8) -> Bool { type & 0x03 == 2 }

    /// Bits 2-4 select the plane of a line. Colour arrives as YCbCr planes in the order Cr, Y, Cb.
    /// Verified on the device: white paper gives 0x80/0xFF/0x80, and blue ink comes out blue with this order.
    enum Plane: UInt8 {
        case mono = 0, cr = 1, luma = 2, cb = 3
    }

    static func plane(_ type: UInt8) -> Plane? { Plane(rawValue: (type >> 2) & 0x07) }

    /// Lowers the height in the SOF marker, so decoders stop at that line. The scan data stays as it is.
    static func limitJPEGHeight(_ jpeg: Data, to lines: Int) -> Data {
        guard lines > 0, let info = jpegInfo(jpeg), lines < info.height, let sof = jpegSOFOffset(jpeg) else { return jpeg }
        var out = jpeg
        out[sof + 5] = UInt8(lines >> 8)
        out[sof + 6] = UInt8(lines & 0xFF)
        return out
    }

    /// Standard PackBits as used by TIFF.
    static func unpackBits(_ input: [UInt8], expected: Int) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(expected)
        var i = 0
        while i < input.count {
            let n = Int(Int8(bitPattern: input[i]))
            i += 1
            if n >= 0 {
                let end = i + n + 1
                guard end <= input.count else { throw ScannerError.protocolViolation("PackBits-Literal zu lang") }
                out.append(contentsOf: input[i..<end])
                i = end
            } else if n != -128 {
                guard i < input.count else { throw ScannerError.protocolViolation("PackBits-Lauf ohne Wert") }
                out.append(contentsOf: repeatElement(input[i], count: 1 - n))
                i += 1
            }
        }
        return out
    }

    static func decodeLine(type: UInt8, data: [UInt8], expected: Int) throws -> [UInt8] {
        isPackBits(type) ? try unpackBits(data, expected: expected) : data
    }

    static func assemble(
        lines: [(type: UInt8, data: [UInt8])],
        mode: ColorMode,
        requestedWidth: Int,
        reportedSize: (width: Int, height: Int)?
    ) throws -> Bitmap {
        guard !lines.isEmpty else {
            throw ScannerError.protocolViolation("Seite ohne Bilddaten")
        }
        switch mode {
        case .blackWhite, .errorDiffusion, .gray:
            let decoded = try lines.map { try decodeLine(type: $0.type, data: $0.data, expected: 0) }
            let rowBytes = decoded.map(\.count).max() ?? 0
            var pixels = [UInt8]()
            pixels.reserveCapacity(rowBytes * decoded.count)
            for row in decoded {
                pixels.append(contentsOf: row)
                if row.count < rowBytes {
                    // Short lines are white runs, which are 0xFF in gray and 0x00 in bilevel data.
                    pixels.append(contentsOf: repeatElement(mode == .gray ? 0xFF : 0x00, count: rowBytes - row.count))
                }
            }
            // Bilevel lines are padded to whole bytes, so the pixel width cannot be taken from their length.
            var width = mode == .gray ? rowBytes : reportedSize?.width ?? requestedWidth
            if mode != .gray, (width + 7) / 8 != rowBytes { width = rowBytes * 8 }
            return Bitmap(width: width, height: decoded.count, bytesPerRow: rowBytes,
                          format: mode == .gray ? .gray8 : .bilevel, pixels: pixels)
        case .color:
            return try assembleColor(lines: lines)
        }
    }

    /// Combines the Cr, Y and Cb lines of a colour page into RGB (full range BT.601, as in JFIF).
    static func assembleColor(lines: [(type: UInt8, data: [UInt8])]) throws -> Bitmap {
        var cr: [[UInt8]] = [], luma: [[UInt8]] = [], cb: [[UInt8]] = []
        for line in lines {
            let decoded = try decodeLine(type: line.type, data: line.data, expected: 0)
            switch plane(line.type) {
            case .cr: cr.append(decoded)
            case .luma: luma.append(decoded)
            case .cb: cb.append(decoded)
            default: throw ScannerError.protocolViolation(String(format: "Unerwarteter Zeilentyp 0x%02X", line.type))
            }
        }
        let height = min(cr.count, luma.count, cb.count)
        guard height > 0, let width = luma.first?.count, width > 0 else {
            throw ScannerError.protocolViolation("Seite ohne Farbdaten")
        }
        var rgb = [UInt8](repeating: 0xFF, count: width * height * 3)
        func clamp(_ v: Int) -> UInt8 { UInt8(max(0, min(255, v))) }
        rgb.withUnsafeMutableBufferPointer { out in
            for y in 0..<height {
                let (ys, us, vs) = (luma[y], cb[y], cr[y])
                let n = min(width, ys.count, us.count, vs.count)
                for x in 0..<n {
                    let l = Int(ys[x]) << 16
                    let u = Int(us[x]) - 128, v = Int(vs[x]) - 128
                    // 16.16 fixed point: 1.402, 0.34414, 0.71414, 1.772
                    let i = (y * width + x) * 3
                    out[i] = clamp((l + 91881 * v + 32768) >> 16)
                    out[i + 1] = clamp((l - 22554 * u - 46802 * v + 32768) >> 16)
                    out[i + 2] = clamp((l + 116130 * u + 32768) >> 16)
                }
            }
        }
        return Bitmap(width: width, height: height, bytesPerRow: width * 3, format: .rgb8, pixels: rgb)
    }
}
