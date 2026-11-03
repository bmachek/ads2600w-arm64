import Foundation

/// The TWAIN style dictionaries Image Capture exchanges with a device module.
public enum ICAParameters {
    /// `ICScannerFunctionalUnitType.documentFeeder`
    static let feederUnit = 3
    static let nativeResolution = 600
    /// `ICScannerDocumentType`: A4, B5, US Letter, US Legal, A5, US Executive, A6, JIS B6.
    static let documentTypes = [1, 2, 3, 4, 5, 10, 13, 39]

    private static func oneValue(_ value: Any) -> [String: Any] {
        ["type": "TWON_ONEVALUE", "value": value]
    }

    /// `default` and `current` are indices into the values.
    private static func enumeration(_ values: [Int], current: Int) -> [String: Any] {
        ["type": "TWON_ENUMERATION", "value": values, "default": current, "current": current]
    }

    /// The value of the `device` key in the reply to GetParameters. Without `feederLoaded`, clients assume paper.
    public static func device(feederLoaded: Bool? = nil) -> [String: Any] {
        let resolutions = ScanOptions.deviceResolutions
        let resolution = enumeration(resolutions, current: resolutions.firstIndex(of: 300) ?? 0)
        var device: [String: Any] = [
            "ICAP_XSCALING": oneValue(Float(1)),
            "ICAP_YSCALING": oneValue(Float(1)),
            "ICAP_XRESOLUTION": resolution,
            "ICAP_YRESOLUTION": resolution,
            "ICAP_BITDEPTH": enumeration([1, 8], current: 1),
            "ICAP_XNATIVERESOLUTION": oneValue(nativeResolution),
            "ICAP_YNATIVERESOLUTION": oneValue(nativeResolution),
            // In inches, the default of ICAP_UNITS.
            "ICAP_PHYSICALWIDTH": oneValue(PaperSize.maxWidthMM / 25.4),
            "ICAP_PHYSICALHEIGHT": oneValue(PaperSize.maxHeightMM / 25.4),
            "CAP_FEEDERENABLED": oneValue(true),
            "CAP_DUPLEX": oneValue(2),
            "ICAP_SUPPORTEDSIZES": enumeration(documentTypes, current: 0),
            "functionalUnits": [
                "selectedFunctionalUnitType": feederUnit,
                "availableFunctionalUnitTypes": [feederUnit],
            ] as [String: Any],
        ]
        if let feederLoaded {
            device["CAP_PAPERDETECTABLE"] = oneValue(true)
            device["CAP_FEEDERLOADED"] = oneValue(feederLoaded)
        }
        return device
    }
}

/// What a client asks for when it starts a scan.
public struct ICAScanRequest {
    public var options = ScanOptions()
    public var oddPageOrientation = 1
    public var evenPageOrientation = 1
    public var folder: URL?
    /// Grants access to `folder` if it is protected, for example ~/Documents.
    public var securityScopedFolder: URL?
    public var name = "Scan"
    public var fileExtension = "tiff"
    public var format = OutputFormat.tiff
    public var sendsBands = false
    public var sendsProgress = false
    public var maxBandSize = 1 << 20

    public init(parameters: [String: Any]) {
        // Depending on the client the area is a dictionary or the last element of an array.
        var area = parameters["userScanArea"] as? [String: Any] ?? [:]
        if let list = parameters["userScanArea"] as? [Any],
           let last = list.last(where: { $0 is [String: Any] }) as? [String: Any] {
            area = last
        }
        func value(_ key: String) -> Any? { area[key] ?? parameters[key] }
        func number(_ key: String) -> Int? {
            let raw = value(key)
            return ((raw as? [String: Any])?["value"] as? NSNumber ?? raw as? NSNumber)?.intValue
        }
        func decimal(_ key: String) -> Double? {
            let raw = value(key)
            return (raw as? NSNumber)?.doubleValue ?? (raw as? String).flatMap(Double.init)
        }

        if let dpi = number("ICAP_XRESOLUTION") {
            options.resolution = ScanOptions.deviceResolutions.min { abs($0 - dpi) < abs($1 - dpi) } ?? 300
        }
        switch number("ICAP_PIXELTYPE") {
        case 0: options.mode = .blackWhite
        case 1: options.mode = .gray
        case 2: options.mode = .color
        default: options.mode = number("ICAP_BITDEPTH") == 1 ? .blackWhite : .color
        }
        options.duplex = (number("CAP_DUPLEXENABLED") ?? 0) != 0 ? .longEdge : .off
        if let width = decimal("width"), let height = decimal("height"), width > 0, height > 0 {
            let scale = Self.millimeters(perUnit: number("ICAP_UNITS") ?? 0, resolution: options.resolution)
            options.paper = Self.paper(widthMM: width * scale, heightMM: height * scale)
        }
        oddPageOrientation = number("oddPageOrientation") ?? 1
        evenPageOrientation = number("evenPageOrientation") ?? 1

        if let path = value("document folder") as? String { folder = URL(fileURLWithPath: path, isDirectory: true) }
        // NSSecurityScopedURLWrapper has no public interface.
        if let wrapper = value("ICSecurityScopedWrappedURL") as? NSObject, wrapper.responds(to: Selector(("url"))) {
            securityScopedFolder = wrapper.value(forKey: "url") as? URL
        }
        if let text = value("document name") as? String, !text.isEmpty {
            name = text.replacingOccurrences(of: "/", with: "_")
        }
        let formats = ["public.tiff": OutputFormat.tiff, "public.jpeg": .jpeg, "public.png": .png, "com.adobe.pdf": .pdf]
        if let uti = value("document format") as? String, let known = formats[uti] {
            format = known
            fileExtension = value("document extension") as? String ?? known.rawValue
        }
        sendsBands = number("progressNotificationWithData") ?? 0 != 0
        sendsProgress = number("progressNotificationNoData") ?? 0 != 0
        if let size = number("progressNotificationWithScanDataMaxBandSize"), size > 0 { maxBandSize = size }
    }

    /// `ICScannerMeasurementUnit`: inches, centimeters, picas, points, twips, pixels.
    private static func millimeters(perUnit unit: Int, resolution: Int) -> Double {
        switch unit {
        case 1: return 10
        case 2: return 25.4 / 6
        case 3: return 25.4 / 72
        case 4: return 25.4 / 1440
        case 5: return 25.4 / Double(resolution)
        default: return 25.4
        }
    }

    /// Sizes close to a known paper format become exactly that format, anything else is limited to the feeder.
    private static func paper(widthMM w: Double, heightMM h: Double) -> PaperSize {
        if let named = PaperSize.named.first(where: {
            abs($0.size.millimeters.width - w) < 1 && abs($0.size.millimeters.height - h) < 1
        }) {
            return named.size
        }
        return .custom(widthMM: min(max(w, PaperSize.minWidthMM), PaperSize.maxWidthMM),
                       heightMM: min(max(h, PaperSize.minHeightMM), PaperSize.maxHeightMM))
    }

    /// Clockwise rotation for a side of a sheet, from the EXIF orientation the client asks for.
    public func rotation(isBack: Bool) -> Int {
        switch isBack ? evenPageOrientation : oddPageOrientation {
        case 3: return 180
        case 6: return 90
        case 8: return 270
        default: return 0
        }
    }

    /// The first free file name for a page, or nil if the client wants no files.
    public func documentURL(pageNumber: Int) -> URL? {
        guard let folder else { return nil }
        var number = pageNumber
        while true {
            let stem = number == 1 ? name : "\(name) \(number)"
            let url = folder.appendingPathComponent(stem).appendingPathExtension(fileExtension)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
            number += 1
        }
    }
}
