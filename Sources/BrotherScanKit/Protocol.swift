import Foundation

/// Reverse engineered generation 1 command protocol (see docs/PROTOCOL.md).
/// Commands are `ESC <letter> \n [KEY=VALUE\n ...] 0x80` written to the bulk OUT pipe.
public enum Command {
    /// Builds a command from a letter and its parameter lines.
    public static func raw(_ letter: String, lines: [String] = []) -> [UInt8] { simple(letter, lines: lines) }

    static func simple(_ letter: String, lines: [String] = []) -> [UInt8] {
        var s = [UInt8]()
        s.append(0x1B)
        s.append(contentsOf: Array(letter.utf8))
        s.append(0x0A)
        for line in lines {
            s.append(contentsOf: Array(line.utf8))
            s.append(0x0A)
        }
        s.append(0x80)
        return s
    }
}

/// Reply of the `Q` command: `C1 00 <len incl. len byte> <payload>`.
public struct QueryInfo: Sendable, CustomStringConvertible {
    public let raw: [UInt8]
    /// Protocol generation selector; values up to 0x0F mean generation 1.
    public var commandVersion: UInt8 { raw.first ?? 0 }
    public var generation: Int { commandVersion > 0x0F ? 2 : 1 }

    public var description: String {
        "commandVersion=\(commandVersion) generation=\(generation) raw=" + raw.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

/// Reply of the `I` command: the parameters the device really uses.
public struct ActualParameters: Sendable, Equatable {
    public let resolutionX: Int
    public let resolutionY: Int
    public let widthMillimeters: Int
    public let widthPixels: Int
    public let heightMillimeters: Int
    public let heightPixels: Int

    /// Parses `xres,yres,?,widthMM,widthPx,heightMM,heightPx,`.
    public init?(text: String) {
        let v = text.split(separator: ",", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard v.count >= 7 else { return nil }
        resolutionX = v[0]
        resolutionY = v[1]
        widthMillimeters = v[3]
        widthPixels = v[4]
        heightMillimeters = v[5]
        heightPixels = v[6]
    }
}

public enum DocumentState: Sendable, Equatable {
    case loaded, empty, sourceUnsupported, unknown(UInt8)

    init(status: UInt8) {
        switch status {
        case 0x80: self = .loaded
        case 0xC2, 0xEE: self = .empty
        case 0xD0: self = .sourceUnsupported
        default: self = .unknown(status)
        }
    }
}

/// One record of the image stream that follows the `X` command.
public enum StreamRecord: Equatable {
    /// A block of image data. In JPEG mode `lines` counts the lines read so far. Its last value is the real
    /// length of the sheet, while the JPEG itself is padded to the requested height with gray.
    case image(type: UInt8, page: UInt16, lines: UInt32, data: ArraySlice<UInt8>)
    /// End of one page side (0x82).
    case pageEnd(page: UInt16)
    /// The final image size reported ahead of the page end (0x88).
    case imageSize(page: UInt16, width: UInt32, height: UInt32)
    /// Detected document corners (0x87), as (x, y) pairs in pixels.
    case corners(page: UInt16, points: [Corner])
    /// All pages finished (0x80).
    case allPagesDone
    /// Cancelled from the host (0x83).
    case cancelled
    /// Stopped with the key on the device (0x86).
    case stopped
    /// Any other status byte: errors and unknown codes.
    case status(UInt8)

    public struct Corner: Equatable {
        public let x: Int32
        public let y: Int32
    }

    public static func == (a: StreamRecord, b: StreamRecord) -> Bool {
        switch (a, b) {
        case let (.image(t1, p1, l1, d1), .image(t2, p2, l2, d2)):
            return t1 == t2 && p1 == p2 && l1 == l2 && Array(d1) == Array(d2)
        case let (.pageEnd(p1), .pageEnd(p2)): return p1 == p2
        case let (.imageSize(p1, w1, h1), .imageSize(p2, w2, h2)): return p1 == p2 && w1 == w2 && h1 == h2
        case let (.corners(p1, c1), .corners(p2, c2)): return p1 == p2 && c1 == c2
        case (.allPagesDone, .allPagesDone), (.cancelled, .cancelled), (.stopped, .stopped): return true
        case let (.status(s1), .status(s2)): return s1 == s2
        default: return false
        }
    }
}

/// Incremental parser for the image stream. Mirrors `CParseExeCmdRes_v1::ParseXcmdImageDataInfo`.
public struct StreamParser {
    private var buffer: [UInt8] = []
    private var offset = 0

    public init() {}

    public var pendingByteCount: Int { buffer.count - offset }

    public mutating func append(_ bytes: [UInt8]) {
        if offset > 0 {
            buffer.removeFirst(offset)
            offset = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// Returns the next complete record, or nil when more data is needed.
    public mutating func next() -> StreamRecord? {
        let available = buffer.count - offset
        guard available > 0 else { return nil }
        let t = buffer[offset]

        // One-byte status codes.
        if t & 0x80 != 0, t != 0x82, t != 0x87, t != 0x88 {
            offset += 1
            switch t {
            case 0x80: return .allPagesDone
            case 0x83: return .cancelled
            case 0x86: return .stopped
            default: return .status(t)
            }
        }

        // Header: type, u16 size of the rest, u16 page, u8 marker (always 0x84 so far), optional u32 line count.
        guard available >= 3 else { return nil }
        let headerSize = Int(u16(offset + 1)) + 2
        guard headerSize >= 5 else {
            offset += 1
            return .status(t)
        }
        guard available >= 1 + headerSize else { return nil }
        let page = u16(offset + 3)
        let lines: UInt32 = headerSize >= 9 ? u32(offset + 6) : 0
        let body = offset + 1 + headerSize
        let left = buffer.count - body

        switch t {
        case 0x82:
            offset = body
            return .pageEnd(page: page)
        case 0x88:
            guard left >= 10 else { return nil }
            let r = StreamRecord.imageSize(page: page, width: u32(body + 2), height: u32(body + 6))
            offset = body + 2 + Int(u16(body))
            return r
        case 0x87:
            guard left >= 34 else { return nil }
            let pts = (0..<4).map { i in
                StreamRecord.Corner(x: Int32(bitPattern: u32(body + 2 + i * 8)), y: Int32(bitPattern: u32(body + 6 + i * 8)))
            }
            offset = body + 2 + Int(u16(body))
            return .corners(page: page, points: pts)
        default:
            guard left >= 2 else { return nil }
            let length = Int(u16(body))
            guard left >= 2 + length else { return nil }
            let slice = buffer[(body + 2)..<(body + 2 + length)]
            offset = body + 2 + length
            if t < 0x40 { return .status(t) }
            return .image(type: t, page: page, lines: lines, data: slice)
        }
    }

    private func u16(_ i: Int) -> UInt16 { UInt16(buffer[i]) | UInt16(buffer[i + 1]) << 8 }
    private func u32(_ i: Int) -> UInt32 {
        UInt32(buffer[i]) | UInt32(buffer[i + 1]) << 8 | UInt32(buffer[i + 2]) << 16 | UInt32(buffer[i + 3]) << 24
    }
}

/// Human readable text for the error statuses of the device. 0xC2, 0xC3, 0xC5 and 0xEA have been seen on the real
/// device, other codes are not known yet. Brother's driver maps 0xEA to TWCC_PAPERDOUBLEFEED
/// (`CReadThread_v1::ConvertDeviceErrorToBSRSLT`, then `CSdkError::GetErrorInformation`).
public func deviceStatusMessage(_ status: UInt8) -> String {
    switch status {
    case 0xC2, 0xEE: return "Kein Dokument im Einzug"
    case 0xC3: return "Papierstau. Bitte das Papier entfernen und neu einlegen."
    case 0xC5: return "Am Gerät steht eine Meldung an, zum Beispiel nach einem Papierstau. Bitte am Display bestätigen oder abbrechen."
    case 0xEA: return "Doppeleinzug erkannt: Es wurden mehrere Blätter auf einmal eingezogen. Die Blätter prüfen "
        + "(zusammenklebend, geheftet, Etiketten oder Haftnotizen) und den Rest neu einlegen."
    case 0xD0: return "Vom Gerät nicht unterstützt"
    default: return "Gerätefehler"
    }
}
