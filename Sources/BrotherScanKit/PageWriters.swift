import Compression
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum OutputFormat: String, CaseIterable, Sendable {
    case pdf, tiff, jpeg, png
}

/// Receives finished pages and writes them to disk.
public protocol PageWriter: AnyObject {
    func add(_ page: ScannedPage) throws
    /// Finishes the output and returns the files it produced.
    func finish() throws -> [URL]
    /// Drops everything written so far, because no page made it into the output.
    func discard()
}

public enum PageWriters {
    /// PDF and TIFF collect all pages in `url`; JPEG and PNG write `name-0001.ext` per page.
    /// Existing files are only replaced with `overwrite`, and not before a scan has produced pages.
    public static func make(format: OutputFormat, url: URL, overwrite: Bool = false) throws -> PageWriter {
        if !overwrite, FileManager.default.fileExists(atPath: url.path) {
            throw ScannerError.outputExists(url.path)
        }
        switch format {
        case .pdf: return try PDFWriter(url: url)
        case .tiff: return try TIFFWriter(url: url)
        case .jpeg: return ImageFileWriter(base: url, type: .jpeg, ext: "jpg", overwrite: overwrite)
        case .png: return ImageFileWriter(base: url, type: .png, ext: "png", overwrite: overwrite)
        }
    }

    /// Writes one page to exactly `url`. The file must not exist yet.
    public static func writeSinglePage(_ page: ScannedPage, format: OutputFormat, url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { throw ScannerError.outputExists(url.path) }
        switch format {
        case .pdf, .tiff:
            let writer = try make(format: format, url: url)
            do {
                try writer.add(page)
                _ = try writer.finish()
            } catch {
                writer.discard()
                throw error
            }
        case .jpeg: try ImageFileWriter.write(page, to: url, type: .jpeg)
        case .png: try ImageFileWriter.write(page, to: url, type: .png)
        }
    }
}

/// Multi page output grows in a hidden file next to the target and only replaces the target when finished.
final class PartialFile {
    let target: URL
    let partial: URL
    let handle: FileHandle

    init(target: URL) throws {
        self.target = target
        partial = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil),
              let h = FileHandle(forWritingAtPath: partial.path) else {
            throw ScannerError.unsupported("Kann \(target.path) nicht schreiben")
        }
        handle = h
    }

    func commit() throws {
        try handle.close()
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: target)
        }
    }

    func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: partial)
    }
}

// MARK: - Helpers

/// Position of the SOF marker of a JPEG.
func jpegSOFOffset(_ data: Data) -> Int? {
    var i = data.startIndex + 2
    while i + 9 < data.endIndex {
        guard data[i] == 0xFF else { i += 1; continue }
        let marker = data[i + 1]
        if marker == 0xFF { i += 1; continue }
        if marker == 0xD8 || (0xD0...0xD7).contains(marker) || marker == 0x01 { i += 2; continue }
        if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC { return i }
        i += 2 + (Int(data[i + 2]) << 8 | Int(data[i + 3]))
    }
    return nil
}

/// Dimensions of a JPEG, read from its SOF marker.
func jpegInfo(_ data: Data) -> (width: Int, height: Int, components: Int)? {
    guard let i = jpegSOFOffset(data) else { return nil }
    let height = Int(data[i + 5]) << 8 | Int(data[i + 6])
    let width = Int(data[i + 7]) << 8 | Int(data[i + 8])
    return (width, height, Int(data[i + 9]))
}

/// zlib stream (RFC 1950) as needed by PDF FlateDecode and TIFF deflate.
func zlibCompress(_ input: [UInt8]) throws -> [UInt8] {
    var out = [UInt8](repeating: 0, count: input.count + input.count / 16 + 1024)
    let written = compression_encode_buffer(&out, out.count, input, input.count, nil, COMPRESSION_ZLIB)
    guard written > 0 else { throw ScannerError.unsupported("Komprimierung fehlgeschlagen") }
    var a: UInt32 = 1, b: UInt32 = 0
    for chunk in stride(from: 0, to: input.count, by: 5552) {
        for byte in input[chunk..<min(chunk + 5552, input.count)] {
            a &+= UInt32(byte)
            b &+= a
        }
        a %= 65521
        b %= 65521
    }
    var result: [UInt8] = [0x78, 0x01]
    result.append(contentsOf: out[0..<written])
    result.append(contentsOf: [UInt8(b >> 8), UInt8(b & 0xFF), UInt8(a >> 8), UInt8(a & 0xFF)])
    return result
}

// MARK: - PDF

/// Minimal PDF writer. JPEG data is embedded as it came from the scanner, without recompression.
final class PDFWriter: PageWriter {
    private let file: PartialFile
    private var position = 0
    private var offsets: [Int: Int] = [:]
    private var pageObjects: [Int] = []
    private var nextObject = 3  // 1 catalog, 2 page tree

    init(url: URL) throws {
        file = try PartialFile(target: url)
        write("%PDF-1.4\n%\u{e2}\u{e3}\u{cf}\u{d3}\n")
    }

    private func write(_ s: String) { write(Data(s.utf8)) }
    private func write(_ d: Data) {
        file.handle.write(d)
        position += d.count
    }

    private func beginObject(_ id: Int) {
        offsets[id] = position
        write("\(id) 0 obj\n")
    }

    func add(_ page: ScannedPage) throws {
        let width: Int, height: Int
        let imageHeader: String
        let payload: Data
        switch page.content {
        case .jpeg(let data):
            guard let info = jpegInfo(data) else { throw ScannerError.protocolViolation("JPEG ohne SOF") }
            (width, height) = (info.width, info.height)
            let space = info.components == 1 ? "/DeviceGray" : "/DeviceRGB"
            imageHeader = "/ColorSpace \(space) /BitsPerComponent 8 /Filter /DCTDecode"
            payload = data
        case .bitmap(let bitmap):
            (width, height) = (bitmap.width, bitmap.height)
            switch bitmap.format {
            case .bilevel: imageHeader = "/ColorSpace /DeviceGray /BitsPerComponent 1 /Decode [1 0] /Filter /FlateDecode"
            case .gray8: imageHeader = "/ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode"
            case .rgb8: imageHeader = "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode"
            }
            payload = Data(try zlibCompress(bitmap.pixels))
        }
        let pageID = nextObject, contentID = nextObject + 1, imageID = nextObject + 2
        nextObject += 3
        let pointsW = Double(width) * 72 / Double(page.resolution)
        let pointsH = Double(height) * 72 / Double(page.resolution)
        // Keep the requested paper size: the sheet sits at the top, a few missing lines stay white below it.
        let pageH = max(pointsH, Double(page.nominalHeight ?? 0) * 72 / Double(page.resolution))
        let box = String(format: "%.2f %.2f", pointsW, pageH)

        beginObject(imageID)
        write("<< /Type /XObject /Subtype /Image /Width \(width) /Height \(height) \(imageHeader) /Length \(payload.count) >>\nstream\n")
        write(payload)
        write("\nendstream\nendobj\n")

        let content = String(format: "q %.2f 0 0 %.2f 0 %.2f cm /Im0 Do Q\n", pointsW, pointsH, pageH - pointsH)
        beginObject(contentID)
        write("<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream\nendobj\n")

        beginObject(pageID)
        write("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 \(box)] /Contents \(contentID) 0 R "
            + "/Resources << /XObject << /Im0 \(imageID) 0 R >> >> >>\nendobj\n")
        pageObjects.append(pageID)
    }

    func finish() throws -> [URL] {
        beginObject(2)
        let kids = pageObjects.map { "\($0) 0 R" }.joined(separator: " ")
        write("<< /Type /Pages /Count \(pageObjects.count) /Kids [\(kids)] >>\nendobj\n")
        beginObject(1)
        write("<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
        let xref = position
        let count = nextObject
        var table = "xref\n0 \(count)\n0000000000 65535 f \n"
        for id in 1..<count {
            table += String(format: "%010d 00000 n \n", offsets[id] ?? 0)
        }
        write(table)
        write("trailer\n<< /Size \(count) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n")
        try file.commit()
        return [file.target]
    }

    func discard() { file.discard() }
}

// MARK: - TIFF

/// Streaming multi page TIFF writer with deflate compression.
final class TIFFWriter: PageWriter {
    private let file: PartialFile
    private var position = 0
    private var nextIFDPointer = 4

    init(url: URL) throws {
        file = try PartialFile(target: url)
        write(Data([0x49, 0x49, 42, 0, 0, 0, 0, 0]))
    }

    private func write(_ d: Data) {
        file.handle.write(d)
        position += d.count
    }

    private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
    private func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> ($0 * 8)) & 0xFF) } }

    func add(_ page: ScannedPage) throws {
        let bitmap = try PageImage.bitmap(of: page)
        let samples: Int, bits: Int, photometric: Int
        switch bitmap.format {
        case .bilevel: (samples, bits, photometric) = (1, 1, 0)  // WhiteIsZero, our 1 means black
        case .gray8: (samples, bits, photometric) = (1, 8, 1)
        case .rgb8: (samples, bits, photometric) = (3, 8, 2)
        }
        let strip = try zlibCompress(bitmap.pixels)
        let stripOffset = position
        write(Data(strip))
        if position % 2 == 1 { write(Data([0])) }

        // Out-of-line values
        let resolutionOffset = position
        write(Data(le32(page.resolution) + le32(1)))
        var bitsOffset = 0
        if samples == 3 {
            bitsOffset = position
            write(Data(le16(8) + le16(8) + le16(8)))
        }

        let entries: [(tag: Int, type: Int, count: Int, value: Int)] = [
            (254, 4, 1, 2),  // subfile type: page of multi page
            (256, 4, 1, bitmap.width),
            (257, 4, 1, bitmap.height),
            (258, 3, samples, samples == 3 ? bitsOffset : bits),
            (259, 3, 1, 8),  // deflate
            (262, 3, 1, photometric),
            (273, 4, 1, stripOffset),
            (277, 3, 1, samples),
            (278, 4, 1, bitmap.height),
            (279, 4, 1, strip.count),
            (282, 5, 1, resolutionOffset),
            (283, 5, 1, resolutionOffset),
            (296, 3, 1, 2),  // inch
        ]
        let ifdOffset = position
        var ifd = le16(entries.count)
        for e in entries {
            ifd += le16(e.tag) + le16(e.type) + le32(e.count)
            ifd += e.type == 3 && e.count == 1 ? le16(e.value) + le16(0) : le32(e.value)
        }
        ifd += le32(0)
        write(Data(ifd))

        // Link the previous IFD to this one.
        try file.handle.seek(toOffset: UInt64(nextIFDPointer))
        file.handle.write(Data(le32(ifdOffset)))
        try file.handle.seekToEnd()
        nextIFDPointer = ifdOffset + 2 + entries.count * 12
    }

    func finish() throws -> [URL] {
        try file.commit()
        return [file.target]
    }

    func discard() { file.discard() }
}

// MARK: - One file per page

final class ImageFileWriter: PageWriter {
    private let base: URL
    private let type: UTType
    private let ext: String
    private let overwrite: Bool
    private var files: [URL] = []

    init(base: URL, type: UTType, ext: String, overwrite: Bool) {
        self.base = base
        self.type = type
        self.ext = ext
        self.overwrite = overwrite
    }

    func add(_ page: ScannedPage) throws {
        let name = base.deletingPathExtension().lastPathComponent
        let url = base.deletingLastPathComponent()
            .appendingPathComponent(String(format: "%@-%04d.%@", name, files.count + 1, ext))
        if !overwrite, FileManager.default.fileExists(atPath: url.path) {
            throw ScannerError.outputExists(url.path)
        }
        try Self.write(page, to: url, type: type)
        files.append(url)
    }

    static func write(_ page: ScannedPage, to url: URL, type: UTType) throws {
        if case .jpeg(let data) = page.content, type == .jpeg {
            try data.write(to: url)  // no recompression
            return
        }
        guard let image = PageImage.cgImage(of: page) else {
            throw ScannerError.protocolViolation("Bild konnte nicht dekodiert werden")
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw ScannerError.unsupported("Kann \(url.path) nicht schreiben")
        }
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: page.resolution,
            kCGImagePropertyDPIHeight: page.resolution,
            kCGImageDestinationLossyCompressionQuality: 0.92,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScannerError.unsupported("Kann \(url.path) nicht schreiben")
        }
    }

    func finish() throws -> [URL] { files }

    func discard() {}
}
