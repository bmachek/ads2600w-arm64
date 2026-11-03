import Foundation

/// Colour modes of the device, with the value of the `M=` parameter.
public enum ColorMode: String, CaseIterable, Sendable {
    case blackWhite = "TEXT"
    case errorDiffusion = "ERRDIF"
    case gray = "GRAY256"
    case color = "CGRAY"
}

/// Paper sizes from the table in Brother's driver (`bscore::tblPaperList`), in millimetres.
public enum PaperSize: Hashable, Sendable {
    case a4, letter, legal, jisB5, a5, jisB6, a6, executive
    case photo4x6, indexCard5x8, photoL, photo2L, postcard, doublePostcard, businessCard
    case folio, mexicanLegal, indiaLegal
    /// Long paper is simplex only, at most 863 mm. Length is what the scan area reserves.
    case longNarrow(lengthMM: Double)
    case longWide(lengthMM: Double)
    case custom(widthMM: Double, heightMM: Double)

    public static let maxWidthMM = 215.9
    public static let maxHeightMM = 355.6
    public static let minWidthMM = 51.0
    public static let minHeightMM = 70.0
    public static let maxLongPaperMM = 863.0

    public static let named: [(name: String, size: PaperSize)] = [
        ("a4", .a4), ("letter", .letter), ("legal", .legal), ("b5", .jisB5), ("a5", .a5), ("b6", .jisB6),
        ("a6", .a6), ("executive", .executive), ("photo", .photo4x6), ("index", .indexCard5x8),
        ("photol", .photoL), ("photo2l", .photo2L), ("postcard", .postcard), ("postcard2", .doublePostcard),
        ("card", .businessCard), ("folio", .folio), ("mexican-legal", .mexicanLegal), ("india-legal", .indiaLegal),
    ]

    public var millimeters: (width: Double, height: Double) {
        switch self {
        case .a4: return (210, 297)
        case .letter: return (215.9, 279.4)
        case .legal: return (215.9, 355.6)
        case .jisB5: return (182, 257)
        case .a5: return (148, 210)
        case .jisB6: return (128, 182)
        case .a6: return (105, 148)
        case .executive: return (184.15, 266.7)
        case .photo4x6: return (101.6, 152.4)
        case .indexCard5x8: return (127, 203.2)
        case .photoL: return (88.97, 127)
        case .photo2L: return (127, 177.8)
        case .postcard: return (100, 148)
        case .doublePostcard: return (148, 200)
        case .businessCard: return (60, 90)
        case .folio: return (215.9, 330.2)
        case .mexicanLegal: return (215.9, 339.85)
        case .indiaLegal: return (215, 345)
        case .longNarrow(let length): return (107.95, length)
        case .longWide(let length): return (215.9, length)
        case .custom(let w, let h): return (w, h)
        }
    }

    public var isLongPaper: Bool {
        switch self {
        case .longNarrow, .longWide: return true
        default: return false
        }
    }
}

public enum DuplexMode: Sendable, Equatable {
    case off
    /// Binding on the long edge: both sides keep their orientation.
    case longEdge
    /// Binding on the short edge: the back side is turned by 180 degrees.
    case shortEdge
}

public enum JpegQuality: String, Sendable {
    /// Lowest compression of the device, the best quality.
    case high = "MIN"
    case normal = "MID"
}

public enum EdgeFillColor: Sendable, Equatable {
    case white, black
}

/// Host side filling of the page margins, in millimetres.
public struct EdgeFill: Sendable, Equatable {
    public var left, top, right, bottom: Double
    public var color: EdgeFillColor

    public init(left: Double, top: Double, right: Double, bottom: Double, color: EdgeFillColor = .white) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
        self.color = color
    }
}

public struct ScanOptions: Sendable, Equatable {
    public static let deviceResolutions = [100, 150, 200, 300, 400, 600]
    /// 1200 dpi exists only as interpolation on the host, the device delivers 600 dpi at most.
    public static let allResolutions = deviceResolutions + [1200]

    public var resolution = 300
    public var mode = ColorMode.color
    public var paper = PaperSize.a4
    /// Device side detection of the document size (`S=AUTO_SIZE_SCAN`).
    public var autoSize = false
    public var duplex = DuplexMode.off
    /// Device side skew correction (`S=SKEW_ADJUST`).
    public var deskew = false
    public var brightness = 0
    public var contrast = 0
    public var jpegQuality = JpegQuality.high
    /// Transfers colour without JPEG compression. Much more data, no compression artefacts.
    /// Gray is always lossless because the device delivers no data at all for gray with JPEG.
    public var lossless = false
    /// Device side detection of two sheets fed at once (bit 0 of `E=`).
    public var multifeedDetection = true
    /// Host side removal of blank pages, level 0...10 like the original driver (higher removes more).
    public var blankPageRemovalLevel: Int?
    public var reduceNoise = false
    public var edgeFill: EdgeFill?
    /// Clockwise rotation in degrees: 0, 90, 180 or 270.
    public var rotation = 0

    public init() {}

    /// Resolution actually requested from the device.
    var deviceResolution: Int { min(resolution, 600) }

    public func validate() throws {
        guard Self.allResolutions.contains(resolution) else {
            throw ScannerError.unsupported("Auflösung \(resolution) dpi, möglich sind \(Self.allResolutions)")
        }
        guard (-50...50).contains(brightness), (-50...50).contains(contrast) else {
            throw ScannerError.unsupported("Helligkeit und Kontrast müssen zwischen -50 und 50 liegen")
        }
        if let level = blankPageRemovalLevel, !(0...10).contains(level) {
            throw ScannerError.unsupported("Leerseiten-Stufe \(level), möglich ist 0 bis 10")
        }
        guard [0, 90, 180, 270].contains(rotation) else {
            throw ScannerError.unsupported("Drehung \(rotation), möglich sind 0, 90, 180, 270")
        }
        let (w, h) = paper.millimeters
        guard w >= PaperSize.minWidthMM, w <= PaperSize.maxWidthMM, h >= PaperSize.minHeightMM else {
            throw ScannerError.unsupported("Papierformat \(w) x \(h) mm liegt außerhalb des Scanbereichs")
        }
        if paper.isLongPaper {
            guard duplex == .off else { throw ScannerError.unsupported("Langpapier geht nur einseitig") }
            guard h <= PaperSize.maxLongPaperMM else {
                throw ScannerError.unsupported("Langpapier darf höchstens \(PaperSize.maxLongPaperMM) mm lang sein")
            }
        } else {
            guard h <= PaperSize.maxHeightMM else {
                throw ScannerError.unsupported("Länger als \(PaperSize.maxHeightMM) mm geht nur als Langpapier")
            }
        }
        if autoSize, duplex != .off {
            // Brother's Windows driver rejects this combination too (TW019).
            throw ScannerError.unsupported("Automatische Größe geht nicht zusammen mit beidseitigem Scannen")
        }
        if autoSize, deskew {
            throw ScannerError.unsupported("Automatische Größe und Geradestellen schließen sich am Gerät aus")
        }
    }

    /// Size of the scan area in device pixels, limited by the sensor width.
    func area(sensorWidth: Int) -> (left: Int, width: Int, height: Int) {
        let (w, h) = paper.millimeters
        let dpi = Double(deviceResolution)
        let width = min(Int((w * dpi / 25.4).rounded()), sensorWidth)
        // Paper is fed centred but x=0 of the area is the left edge of the sensor.
        return ((sensorWidth - width) / 2, width, Int((h * dpi / 25.4).rounded()))
    }

    /// Parameter lines of the X command, in the order the original driver sends them.
    func commandLines(sensorWidth: Int) -> [String] {
        let dpi = deviceResolution
        let (left, w, h) = area(sensorWidth: sensorWidth)
        var lines = ["R=\(dpi),\(dpi)", "M=\(mode.rawValue)"]
        if mode == .color, !lossless {
            lines.append("C=JPEG")
            lines.append("J=\(jpegQuality.rawValue)")
        } else {
            lines.append("C=RLENGTH")
        }
        lines.append("B=\(brightness + 50)")
        lines.append("N=\(contrast + 50)")
        lines.append("A=\(left),0,\(left + w),\(h)")
        lines.append("D=\(duplex == .off ? "SIN" : "DUP")")
        lines.append("S=\(deskew ? "SKEW_ADJUST" : autoSize ? "AUTO_SIZE_SCAN" : "NORMAL_SCAN")")
        // P=1 is what delivers data for every sheet. With P=0 the device fed all paper and sent nothing.
        lines.append("P=1")
        lines.append("E=\(multifeedDetection ? 1 : 0)")
        lines.append("G=0")
        lines.append("L=0")
        return lines
    }
}
