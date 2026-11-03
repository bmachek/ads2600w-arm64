import CoreGraphics
import ImageIO
import XCTest
@testable import BrotherScanKit

final class StreamParserTests: XCTestCase {
    /// Header layout seen on the real device: type, u16 size, u16 page, marker 0x84, u32 line count.
    private func imageRecord(type: UInt8 = 0x64, page: UInt8 = 1, payload: [UInt8]) -> [UInt8] {
        var r: [UInt8] = [type, 0x07, 0x00, page, 0x00, 0x84, 0xE0, 0x00, 0x00, 0x00]
        r += [UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)]
        return r + payload
    }

    func testRecordsFromRealScanLayout() {
        var parser = StreamParser()
        parser.append(imageRecord(payload: [1, 2, 3]))
        parser.append([0x82, 0x07, 0x00, 0x01, 0x00, 0x84, 0, 0, 0, 0, 0x80])
        guard case let .image(type, page, lines, data)? = parser.next() else { return XCTFail("kein Bild") }
        XCTAssertEqual(type, 0x64)
        XCTAssertEqual(page, 1)
        XCTAssertEqual(lines, 224)
        XCTAssertEqual(Array(data), [1, 2, 3])
        XCTAssertEqual(parser.next(), .pageEnd(page: 1))
        XCTAssertEqual(parser.next(), .allPagesDone)
        XCTAssertNil(parser.next())
        XCTAssertEqual(parser.pendingByteCount, 0)
    }

    func testPartialDataWaitsForMoreAtEverySplitPoint() {
        let whole = imageRecord(payload: [5, 6, 7, 8]) + [0x80]
        for split in 1..<whole.count {
            var parser = StreamParser()
            parser.append(Array(whole[0..<split]))
            var records: [StreamRecord] = []
            while let r = parser.next() { records.append(r) }
            parser.append(Array(whole[split...]))
            while let r = parser.next() { records.append(r) }
            XCTAssertEqual(records.count, 2, "Trennung bei \(split)")
            XCTAssertEqual(records.last, .allPagesDone)
        }
    }

    func testImageSizeRecord() {
        var parser = StreamParser()
        parser.append([0x88, 0x07, 0x00, 0x02, 0x00, 0x84, 0, 0, 0, 0, 0x08, 0x00,
                       0xB0, 0x09, 0, 0, 0xB4, 0x0D, 0, 0])
        XCTAssertEqual(parser.next(), .imageSize(page: 2, width: 2480, height: 3508))
    }

    func testErrorStatus() {
        var parser = StreamParser()
        parser.append([0xC2])
        XCTAssertEqual(parser.next(), .status(0xC2))
    }
}

final class ProtocolTests: XCTestCase {
    func testActualParametersFromDeviceReply() {
        let p = ActualParameters(text: "300,300,1,212,2504,0,0,")
        XCTAssertEqual(p?.resolutionX, 300)
        XCTAssertEqual(p?.widthMillimeters, 212)
        XCTAssertEqual(p?.widthPixels, 2504)
        XCTAssertEqual(p?.heightPixels, 0)
        XCTAssertNil(ActualParameters(text: "unsinn"))
    }

    func testCommandBytes() {
        XCTAssertEqual(Command.raw("Q"), [0x1B, 0x51, 0x0A, 0x80])
        XCTAssertEqual(Command.raw("D", lines: ["ADF"]), [0x1B, 0x44, 0x0A, 0x41, 0x44, 0x46, 0x0A, 0x80])
    }

    func testDocumentStates() {
        XCTAssertEqual(DocumentState(status: 0x80), .loaded)
        XCTAssertEqual(DocumentState(status: 0xC2), .empty)
        XCTAssertEqual(DocumentState(status: 0xD0), .sourceUnsupported)
    }

    func testCommandLinesForA4Color() {
        // The sensor is 2504 pixels wide at 300 dpi, A4 needs 2480 and is centred in it.
        let lines = ScanOptions().commandLines(sensorWidth: 2504)
        XCTAssertEqual(lines, ["R=300,300", "M=CGRAY", "C=JPEG", "J=MIN", "B=50", "N=50", "A=12,0,2492,3508",
                               "D=SIN", "S=NORMAL_SCAN", "P=1", "E=1", "G=0", "L=0"])
    }

    func testInterpolatedResolutionAsksDeviceFor600() {
        var options = ScanOptions()
        options.resolution = 1200
        XCTAssertEqual(options.commandLines(sensorWidth: 5008).first, "R=600,600")
    }

    func testGrayIsNeverRequestedAsJPEG() {
        // The device feeds all paper and sends nothing for M=GRAY256 with C=JPEG.
        var options = ScanOptions()
        options.mode = .gray
        let lines = options.commandLines(sensorWidth: 2504)
        XCTAssertTrue(lines.contains("C=RLENGTH"))
        XCTAssertFalse(lines.contains { $0.hasPrefix("J=") })
    }

    func testNarrowPaperIsCentredAndWidePaperIsClipped() {
        var options = ScanOptions()
        options.paper = .a5
        XCTAssertTrue(options.commandLines(sensorWidth: 2504).contains("A=378,0,2126,2480"))
        options.paper = .letter
        XCTAssertTrue(options.commandLines(sensorWidth: 2504).contains("A=0,0,2504,3300"))
    }

    func testInvalidOptionsAreRejected() {
        var o = ScanOptions()
        o.resolution = 75
        XCTAssertThrowsError(try o.validate())
        o = ScanOptions()
        o.paper = .longWide(lengthMM: 500)
        XCTAssertNoThrow(try o.validate())
        o.duplex = .longEdge
        XCTAssertThrowsError(try o.validate())
        o = ScanOptions()
        o.autoSize = true
        o.duplex = .longEdge
        XCTAssertThrowsError(try o.validate())
        o = ScanOptions()
        o.paper = .longWide(lengthMM: 900)
        XCTAssertThrowsError(try o.validate())
    }
}

final class ImageTests: XCTestCase {
    func testPackBits() throws {
        // Literal run of 3, repeat of 4, no-op, end.
        let out = try ImageBlock.unpackBits([0x02, 1, 2, 3, 0xFD, 9, 0x80], expected: 7)
        XCTAssertEqual(out, [1, 2, 3, 9, 9, 9, 9])
        XCTAssertThrowsError(try ImageBlock.unpackBits([0x05, 1], expected: 0))
    }

    func testTypeBits() {
        XCTAssertTrue(ImageBlock.isJPEG(0x64))
        XCTAssertFalse(ImageBlock.isJPEG(0x42))
        XCTAssertTrue(ImageBlock.isPackBits(0x42))
        XCTAssertFalse(ImageBlock.isPackBits(0x40))
    }

    func testRotateGray() {
        let b = Bitmap(width: 2, height: 1, bytesPerRow: 2, format: .gray8, pixels: [1, 2])
        let r = PageImage.rotate(b, degrees: 90)
        XCTAssertEqual(r.width, 1)
        XCTAssertEqual(r.height, 2)
        XCTAssertEqual(r.pixels, [1, 2])
        XCTAssertEqual(PageImage.rotate(b, degrees: 180).pixels, [2, 1])
        XCTAssertEqual(PageImage.rotate(PageImage.rotate(b, degrees: 90), degrees: 270).pixels, b.pixels)
    }

    func testRotateBilevelKeepsBits() {
        let b = Bitmap(width: 3, height: 2, bytesPerRow: 1, format: .bilevel, pixels: [0b1000_0000, 0b0010_0000])
        let back = PageImage.rotate(PageImage.rotate(b, degrees: 90), degrees: 270)
        XCTAssertEqual(back, b)
    }

    func testBlankDetection() {
        let w = 400, h = 400
        var pixels = [UInt8](repeating: 0xF0, count: w * h)
        let blank = Bitmap(width: w, height: h, bytesPerRow: w, format: .gray8, pixels: pixels)
        XCTAssertTrue(PageImage.isBlank(blank, level: 5))
        // A filled block in the middle is content at any level.
        for y in 150..<250 { for x in 150..<250 { pixels[y * w + x] = 0x10 } }
        let content = Bitmap(width: w, height: h, bytesPerRow: w, format: .gray8, pixels: pixels)
        XCTAssertFalse(PageImage.isBlank(content, level: 10))
    }

    func testEdgeFill() {
        let b = Bitmap(width: 100, height: 100, bytesPerRow: 100, format: .gray8, pixels: [UInt8](repeating: 128, count: 10000))
        // 25.4 mm at 10 dpi is 10 pixels.
        let filled = PageImage.fillEdges(b, EdgeFill(left: 25.4, top: 0, right: 0, bottom: 0, color: .black), resolution: 10)
        XCTAssertEqual(filled.pixels[0], 0)
        XCTAssertEqual(filled.pixels[9], 0)
        XCTAssertEqual(filled.pixels[10], 128)
    }

    func testUpscale() {
        let b = Bitmap(width: 2, height: 2, bytesPerRow: 2, format: .gray8, pixels: [0, 100, 100, 200])
        let u = PageImage.upscale2x(b)
        XCTAssertEqual(u.width, 4)
        XCTAssertEqual(u.pixels[0], 0)
        XCTAssertEqual(u.pixels[2], 100)
    }
}

/// Runs a recorded stream through Scanner against a fake device.
private class FakeTransport: ScannerTransport {
    var stream: [UInt8]
    var written: [[UInt8]] = []
    var replies: [[UInt8]] = []
    init(stream: [UInt8]) { self.stream = stream }

    func controlRequest(_ request: UInt8) throws -> [UInt8] { [5, 0x10, request, 2, 0] }

    func write(_ bytes: [UInt8]) throws {
        written.append(bytes)
        switch bytes[1] {
        case UInt8(ascii: "D"): replies.append([0x80])
        case UInt8(ascii: "I"):
            let text = Array("300,300,1,212,2504,0,0,".utf8) + [0]
            replies.append([0, UInt8(text.count), 0] + text)
        case UInt8(ascii: "X"): replies.append(stream)
        default: break
        }
    }

    func read() throws -> [UInt8] { replies.isEmpty ? [] : replies.removeFirst() }
    func close() {}
}

final class ScannerFlowTests: XCTestCase {
    private func block(page: UInt8, lines: UInt16, payload: [UInt8], type: UInt8 = 0x64) -> [UInt8] {
        [type, 0x07, 0x00, page, 0x00, 0x84, UInt8(lines & 0xFF), UInt8(lines >> 8), 0, 0,
         UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)] + payload
    }

    private func end(page: UInt8) -> [UInt8] { [0x82, 0x07, 0x00, page, 0x00, 0x84, 0, 0, 0, 0] }

    /// Minimal JPEG header with a SOF of the given height, enough for the header handling.
    private func jpegHeader(height: UInt16) -> [UInt8] {
        [0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x11, 8, UInt8(height >> 8), UInt8(height & 0xFF), 0x09, 0xB0, 3,
         1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1, 0xFF, 0xD9]
    }

    func testDuplexPagesComeOutInOrderAndGetTheirSide() throws {
        // Recorded behaviour: side 2 starts and finishes before side 1.
        let j = jpegHeader(height: 3508)
        let stream = block(page: 2, lines: 3478, payload: j) + block(page: 1, lines: 3490, payload: j)
            + end(page: 2) + end(page: 1)
            + block(page: 4, lines: 3466, payload: j) + block(page: 3, lines: 3483, payload: j)
            + end(page: 4) + end(page: 3) + [0x80]
        let session = try ScannerSession(transport: FakeTransport(stream: stream))
        var options = ScanOptions()
        options.duplex = .longEdge
        var seen: [(Int, Bool)] = []
        try Scanner(session: session).scan(options: options) { seen.append(($0.number, $0.isBack)) }
        XCTAssertEqual(seen.map(\.0), [1, 2, 3, 4])
        XCTAssertEqual(seen.map(\.1), [false, true, false, true])
    }

    func testJpegHeightIsCutToTheRealLengthOfTheSheet() throws {
        let stream = block(page: 1, lines: 384, payload: jpegHeader(height: 3508))
            + block(page: 1, lines: 3490, payload: []) + end(page: 1) + [0x80]
        let session = try ScannerSession(transport: FakeTransport(stream: stream))
        var page: ScannedPage?
        try Scanner(session: session).scan(options: ScanOptions()) { page = $0 }
        guard case let .jpeg(data)? = page?.content else { return XCTFail("kein JPEG") }
        XCTAssertEqual(jpegInfo(data)?.height, 3490)
        XCTAssertEqual(page?.nominalHeight, 3508)
    }

    func testDeviceErrorIsReported() throws {
        let session = try ScannerSession(transport: FakeTransport(stream: [0xC3]))
        XCTAssertThrowsError(try Scanner(session: session).scan(options: ScanOptions()) { _ in }) { error in
            XCTAssertEqual(error as? ScannerError, .device(status: 0xC3, message: deviceStatusMessage(0xC3)))
        }
    }

    func testStaleSessionIsClosedAndReopened() throws {
        final class StaleOnce: FakeTransport {
            var requests: [UInt8] = []
            override func controlRequest(_ request: UInt8) throws -> [UInt8] {
                requests.append(request)
                return [5, 0x10, request, 2, requests.count == 1 ? 0x80 : 0]
            }
        }
        let transport = StaleOnce(stream: [])
        _ = try ScannerSession(transport: transport)
        XCTAssertEqual(Array(transport.requests.prefix(3)), [1, 2, 1])
    }
}

final class ColorAssemblyTests: XCTestCase {
    private func page(cr: UInt8, y: UInt8, cb: UInt8) -> [(type: UInt8, data: [UInt8])] {
        [(0x44, [cr, cr]), (0x48, [y, y]), (0x4C, [cb, cb])]
    }

    func testWhitePaperAsSeenOnTheDevice() throws {
        let b = try ImageBlock.assembleColor(lines: page(cr: 0x80, y: 0xFF, cb: 0x80))
        XCTAssertEqual(b.format, .rgb8)
        XCTAssertEqual(Array(b.pixels[0..<3]), [255, 255, 255])
        XCTAssertEqual(b.width, 2)
        XCTAssertEqual(b.height, 1)
    }

    func testBlueInkComesOutBlue() throws {
        // Cb above and Cr below neutral is blue. This order was confirmed with handwriting in blue pen.
        let b = try ImageBlock.assembleColor(lines: page(cr: 0x60, y: 0x60, cb: 0xC0))
        XCTAssertGreaterThan(b.pixels[2], b.pixels[0])
        XCTAssertGreaterThan(b.pixels[2], b.pixels[1])
    }

    func testPackBitsColorLine() throws {
        let lines: [(type: UInt8, data: [UInt8])] = [(0x46, [0xFF, 0x80]), (0x4A, [0xFF, 0xFF]), (0x4E, [0xFF, 0x80])]
        let b = try ImageBlock.assembleColor(lines: lines)
        XCTAssertEqual(b.width, 2)
        XCTAssertEqual(b.pixels, [255, 255, 255, 255, 255, 255])
    }
}

final class LineAssemblyTests: XCTestCase {
    /// PackBits for a line of `count` equal bytes.
    private func run(_ value: UInt8, count: Int) -> [UInt8] {
        var out: [UInt8] = []
        var left = count
        while left > 0 {
            let n = min(left, 128)
            out += [UInt8(truncatingIfNeeded: 1 - n), value]
            left -= n
        }
        return out
    }

    func testGrayLinesLikeTheDeviceSendsThem() throws {
        let lines = (0..<3).map { _ in (type: UInt8(0x42), data: run(0xFF, count: 2480)) }
        let b = try ImageBlock.assemble(lines: lines, mode: .gray, requestedWidth: 2480, reportedSize: nil)
        XCTAssertEqual(b.format, .gray8)
        XCTAssertEqual(b.width, 2480)
        XCTAssertEqual(b.height, 3)
        XCTAssertEqual(b.pixels.count, 2480 * 3)
    }

    func testBilevelWidthComesFromTheRequestNotFromPadding() throws {
        // 2481 pixels need 311 bytes per line.
        let lines = [(type: UInt8(0x42), data: run(0x00, count: 311))]
        let b = try ImageBlock.assemble(lines: lines, mode: .blackWhite, requestedWidth: 2481, reportedSize: nil)
        XCTAssertEqual(b.format, .bilevel)
        XCTAssertEqual(b.width, 2481)
        XCTAssertEqual(b.bytesPerRow, 311)
    }
}

final class WriterTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func grayPage(number: Int) -> ScannedPage {
        let w = 64, h = 32
        let pixels = (0..<(w * h)).map { UInt8($0 % 256) }
        let bitmap = Bitmap(width: w, height: h, bytesPerRow: w, format: .gray8, pixels: pixels)
        return ScannedPage(number: number, isBack: false, resolution: 100, content: .bitmap(bitmap))
    }

    func testTiffOpensWithAllPagesAndPixels() throws {
        let url = directory.appendingPathComponent("t.tif")
        let writer = try PageWriters.make(format: .tiff, url: url)
        try writer.add(grayPage(number: 1))
        try writer.add(grayPage(number: 2))
        _ = try writer.finish()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 1, nil))
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(try PageImage.bitmap(from: image).pixels[..<4], [0, 1, 2, 3])
    }

    func testBilevelTiffPolarity() throws {
        // One black pixel at the top left of an otherwise white image.
        var bytes = [UInt8](repeating: 0, count: 8 * 8)
        bytes[0] = 0x80
        let bitmap = Bitmap(width: 64, height: 8, bytesPerRow: 8, format: .bilevel, pixels: bytes)
        let url = directory.appendingPathComponent("b.tif")
        let writer = try PageWriters.make(format: .tiff, url: url)
        try writer.add(ScannedPage(number: 1, isBack: false, resolution: 100, content: .bitmap(bitmap)))
        _ = try writer.finish()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let gray = try PageImage.bitmap(from: image)
        XCTAssertEqual(gray.pixels[0], 0)
        XCTAssertEqual(gray.pixels[1], 255)
    }

    func testPdfKeepsNominalHeightWithSheetAtTheTop() throws {
        var page = grayPage(number: 1)
        page.nominalHeight = 40
        let url = directory.appendingPathComponent("n.pdf")
        let writer = try PageWriters.make(format: .pdf, url: url)
        try writer.add(page)
        _ = try writer.finish()
        let box = try XCTUnwrap(CGPDFDocument(url as CFURL)?.page(at: 1)).getBoxRect(.mediaBox)
        XCTAssertEqual(box.height, 40.0 * 72 / 100, accuracy: 0.01)
    }

    func testPdfIsReadableWithPageSizeFromResolution() throws {
        let url = directory.appendingPathComponent("t.pdf")
        let writer = try PageWriters.make(format: .pdf, url: url)
        try writer.add(grayPage(number: 1))
        try writer.add(grayPage(number: 2))
        _ = try writer.finish()
        let pdf = try XCTUnwrap(CGPDFDocument(url as CFURL))
        XCTAssertEqual(pdf.numberOfPages, 2)
        let box = try XCTUnwrap(pdf.page(at: 1)).getBoxRect(.mediaBox)
        XCTAssertEqual(box.width, 64.0 * 72 / 100, accuracy: 0.01)
        XCTAssertEqual(box.height, 32.0 * 72 / 100, accuracy: 0.01)
    }

    func testExistingFileIsNotTouchedWithoutOverwrite() throws {
        let url = directory.appendingPathComponent("alt.pdf")
        try Data("alt".utf8).write(to: url)
        XCTAssertThrowsError(try PageWriters.make(format: .pdf, url: url)) { error in
            XCTAssertEqual(error as? ScannerError, .outputExists(url.path))
        }
        XCTAssertEqual(try Data(contentsOf: url), Data("alt".utf8))
    }

    func testDiscardLeavesExistingFileAndNoPartialBehind() throws {
        let url = directory.appendingPathComponent("alt.pdf")
        try Data("alt".utf8).write(to: url)
        let writer = try PageWriters.make(format: .pdf, url: url, overwrite: true)
        try writer.add(grayPage(number: 1))
        writer.discard()
        XCTAssertEqual(try Data(contentsOf: url), Data("alt".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["alt.pdf"])
    }

    func testOverwriteReplacesOnlyWhenFinished() throws {
        let url = directory.appendingPathComponent("alt.tif")
        try Data("alt".utf8).write(to: url)
        let writer = try PageWriters.make(format: .tiff, url: url, overwrite: true)
        try writer.add(grayPage(number: 1))
        XCTAssertEqual(try Data(contentsOf: url), Data("alt".utf8))
        _ = try writer.finish()
        XCTAssertEqual(CGImageSourceGetCount(try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))), 1)
    }

    func testPngPerPageFiles() throws {
        let url = directory.appendingPathComponent("seite.png")
        let writer = try PageWriters.make(format: .png, url: url)
        try writer.add(grayPage(number: 1))
        try writer.add(grayPage(number: 2))
        let files = try writer.finish()
        XCTAssertEqual(files.map(\.lastPathComponent), ["seite-0001.png", "seite-0002.png"])
        XCTAssertNotNil(CGImageSourceCreateWithURL(files[1] as CFURL, nil))
    }
}
