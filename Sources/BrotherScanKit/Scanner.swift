import Foundation

/// One scanned side of a sheet.
public struct ScannedPage {
    public enum Content {
        /// The JPEG exactly as the device produced it.
        case jpeg(Data)
        case bitmap(Bitmap)
    }

    public var number: Int
    public var isBack: Bool
    public var resolution: Int
    public var content: Content
    /// Height of the requested paper size in pixels. The device stops at the real end of the sheet, which is
    /// usually a few lines earlier, so writers can use this to keep pages at their exact nominal size.
    public var nominalHeight: Int?

    public init(number: Int, isBack: Bool, resolution: Int, content: Content, nominalHeight: Int? = nil) {
        self.number = number
        self.isBack = isBack
        self.resolution = resolution
        self.content = content
        self.nominalHeight = nominalHeight
    }
}

/// Reads the image stream of a running scan and hands out finished pages.
public final class Scanner {
    public let session: ScannerSession
    /// Seconds without data from the device before a scan is given up.
    public var stallTimeout: TimeInterval = 45

    public init(session: ScannerSession) {
        self.session = session
    }

    /// Scans until the feeder is empty. The device always feeds every sheet, whatever happens to the data.
    /// `onPage` runs on the calling thread for every side, in page order. `shouldCancel` is polled during the
    /// scan; once it returns true the device is told to stop sending (remaining paper is still ejected).
    public func scan(
        options: ScanOptions,
        shouldCancel: () -> Bool = { false },
        onPage: (ScannedPage) throws -> Void
    ) throws {
        try options.validate()
        guard try session.documentState() == .loaded else { throw ScannerError.noDocument }
        let actual = try session.actualParameters(
            resolutionX: options.deviceResolution, resolutionY: options.deviceResolution,
            mode: options.mode.rawValue, duplex: options.duplex != .off)
        let area = options.area(sensorWidth: actual.widthPixels)
        let nominalHeight = options.autoSize || options.paper.isLongPaper ? nil : area.height

        try session.transport.write(Command.simple("X", lines: options.commandLines(sensorWidth: actual.widthPixels)))

        var parser = StreamParser()
        var assemblers: [UInt16: PageAssembler] = [:]
        var finished: [UInt16: ScannedPage] = [:]
        var nextPage: UInt16 = 1
        var lastData = Date()
        var cancelSent = false

        func assembler(page: UInt16) -> PageAssembler {
            if let a = assemblers[page] { return a }
            // Duplex numbers the sides 1, 2, 3, 4: even pages are back sides.
            let a = PageAssembler(page: page, isBack: options.duplex != .off && page % 2 == 0, mode: options.mode,
                                  resolution: actual.resolutionX, requestedWidth: area.width,
                                  nominalHeight: nominalHeight)
            assemblers[page] = a
            return a
        }

        readLoop: while true {
            if shouldCancel(), !cancelSent {
                try session.cancel()
                cancelSent = true
                lastData = Date()
            }
            let chunk = try session.transport.read()
            if chunk.isEmpty {
                if Date().timeIntervalSince(lastData) > stallTimeout {
                    try? session.cancel()
                    throw ScannerError.timeout("Der Scanner liefert seit \(Int(stallTimeout)) s keine Daten. "
                        + "Prüfe das Gerät auf einen Papierstau oder eine offene Abdeckung.")
                }
                Thread.sleep(forTimeInterval: ScannerSession.pollInterval)
                continue
            }
            lastData = Date()
            parser.append(chunk)
            while let record = parser.next() {
                switch record {
                case let .image(type, page, lines, data):
                    assembler(page: page).append(type: type, lines: lines, data: data)
                case let .imageSize(page, width, height):
                    assembler(page: page).reportedSize = (Int(width), Int(height))
                case .corners:
                    break
                case let .pageEnd(page):
                    if let done = assemblers.removeValue(forKey: page) {
                        finished[page] = try done.finish()
                    }
                    // In duplex mode the sides of a sheet are interleaved and the back often finishes first.
                    while let next = finished.removeValue(forKey: nextPage) {
                        try onPage(next)
                        nextPage += 1
                    }
                case .allPagesDone:
                    for page in finished.keys.sorted() {
                        try onPage(finished[page]!)
                    }
                    break readLoop
                case .cancelled:
                    throw ScannerError.cancelled
                case .stopped:
                    throw ScannerError.stoppedAtDevice
                case let .status(code):
                    throw ScannerError.device(status: code, message: deviceStatusMessage(code))
                }
            }
        }
    }
}

/// Collects the blocks of one page.
final class PageAssembler {
    let page: UInt16
    let isBack: Bool
    let mode: ColorMode
    let resolution: Int
    let requestedWidth: Int
    let nominalHeight: Int?
    var reportedSize: (width: Int, height: Int)?
    private var lastLineCount = 0
    private var jpeg = Data()
    private var lines: [(type: UInt8, data: [UInt8])] = []

    init(page: UInt16, isBack: Bool, mode: ColorMode, resolution: Int, requestedWidth: Int, nominalHeight: Int?) {
        self.page = page
        self.isBack = isBack
        self.mode = mode
        self.resolution = resolution
        self.requestedWidth = requestedWidth
        self.nominalHeight = nominalHeight
    }

    func append(type: UInt8, lines: UInt32, data: ArraySlice<UInt8>) {
        if ImageBlock.isJPEG(type) {
            lastLineCount = max(lastLineCount, Int(lines))
            jpeg.append(contentsOf: data)
        } else {
            self.lines.append((type, Array(data)))
        }
    }

    func finish() throws -> ScannedPage {
        let content: ScannedPage.Content
        if !jpeg.isEmpty {
            // Cut the gray padding below the sheet without touching the compressed data.
            content = .jpeg(ImageBlock.limitJPEGHeight(jpeg, to: lastLineCount))
        } else {
            content = .bitmap(try ImageBlock.assemble(lines: lines, mode: mode, requestedWidth: requestedWidth,
                                                       reportedSize: reportedSize))
        }
        return ScannedPage(number: Int(page), isBack: isBack, resolution: resolution, content: content,
                           nominalHeight: nominalHeight)
    }
}
