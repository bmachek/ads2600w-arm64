import Foundation

/// An open connection to the scanner. Performs the vendor open/close handshake and the query commands.
public final class ScannerSession {
    public let transport: ScannerTransport
    private var open = false

    /// How long the empty-read polling waits between attempts.
    static let pollInterval: TimeInterval = 0.02

    public init(transport: ScannerTransport) throws {
        self.transport = transport
        try handshake()
    }

    /// Reads the feeder state and leaves the device alone if someone else holds a session, which could be a scan
    /// started at its panel. Returns nil in that case.
    public static func peekDocumentState(transport: ScannerTransport) throws -> DocumentState? {
        let reply = try transport.controlRequest(1)
        guard reply.count >= 5, reply[1] == 0x10, reply[2] == 1, reply[3] == 2 else {
            throw ScannerError.protocolViolation("Open-Antwort \(reply)")
        }
        guard reply[4] & 0x80 == 0 else { return nil }
        let session = ScannerSession(openTransport: transport)
        defer { session.close() }
        try session.drainStaleReplies()
        return try session.documentState()
    }

    private init(openTransport transport: ScannerTransport) {
        self.transport = transport
        open = true
    }

    deinit { close() }

    private func handshake() throws {
        // Bit 7 of the status means a session is still open, which happens when a previous client died
        // without closing. Only one process can hold the USB interface, so that session is stale: close it.
        // If the device is still busy after that it is scanning from its panel; wait 5 s and retry once
        // like the original driver does.
        for attempt in 0..<3 {
            let reply = try transport.controlRequest(1)
            guard reply.count >= 5, reply[1] == 0x10, reply[2] == 1, reply[3] == 2 else {
                throw ScannerError.protocolViolation("Open-Antwort \(reply)")
            }
            if reply[4] & 0x80 == 0 {
                open = true
                try drainStaleReplies()
                return
            }
            _ = try transport.controlRequest(2)
            if attempt == 1 { Thread.sleep(forTimeInterval: 5) }
        }
        throw ScannerError.busy
    }

    /// The device can answer late, for example while it recovers from a paper jam. Such a reply must not be
    /// taken for the answer to the next command, so anything still pending is dropped at the start of a session.
    private func drainStaleReplies() throws {
        var emptyReads = 0
        var total = 0
        while emptyReads < 2, total < 1 << 20 {
            let chunk = try transport.read()
            if chunk.isEmpty {
                emptyReads += 1
            } else {
                emptyReads = 0
                total += chunk.count
            }
        }
    }

    public func close() {
        guard open else { return }
        open = false
        _ = try? transport.controlRequest(2)
    }

    /// Reads until at least `count` bytes arrived, polling across zero length replies.
    func readExactly(_ count: Int, timeout: TimeInterval) throws -> [UInt8] {
        var out: [UInt8] = []
        let deadline = Date().addingTimeInterval(timeout)
        while out.count < count {
            let chunk = try transport.read()
            if chunk.isEmpty {
                if Date() > deadline { throw ScannerError.timeout("Antwort vom Scanner") }
                Thread.sleep(forTimeInterval: Self.pollInterval)
                continue
            }
            out.append(contentsOf: chunk)
        }
        return out
    }

    public func query() throws -> QueryInfo {
        try transport.write(Command.simple("Q"))
        let head = try readExactly(3, timeout: 35)
        guard head[0] == 0xC1, head[1] == 0x00 else {
            throw ScannerError.protocolViolation("Q-Signatur \(head.prefix(2))")
        }
        let total = 2 + Int(head[2])
        let all = head.count >= total ? head : head + (try readExactly(total - head.count, timeout: 5))
        // The firmware swallows the command that follows Q unless the session is reopened. The original
        // driver never sees this because it brackets every command with its own open and close.
        close()
        try handshake()
        return QueryInfo(raw: Array(all[3..<total]))
    }

    public func documentState(source: String = "ADF") throws -> DocumentState {
        try transport.write(Command.simple("D", lines: [source]))
        return DocumentState(status: try readExactly(1, timeout: 5)[0])
    }

    public func selectSource(_ source: String = "ADF") throws -> Bool {
        try transport.write(Command.simple("S", lines: [source]))
        return try readExactly(1, timeout: 5)[0] == 0x80
    }

    /// Reads `<result u8> <u16 length> <payload>`.
    func readLengthPrefixed(timeout: TimeInterval) throws -> (result: UInt8, payload: [UInt8]) {
        var got = try readExactly(1, timeout: timeout)
        guard got[0] == 0 || got[0] == 0x30 else { return (got[0], []) }
        if got.count < 3 { got += try readExactly(3 - got.count, timeout: 5) }
        let length = Int(got[1]) | Int(got[2]) << 8
        if got.count < 3 + length { got += try readExactly(3 + length - got.count, timeout: 5) }
        return (got[0], Array(got[3..<(3 + length)]))
    }

    public func actualParameters(resolutionX: Int, resolutionY: Int, mode: String, duplex: Bool) throws -> ActualParameters {
        try transport.write(Command.simple("I", lines: [
            "R=\(resolutionX),\(resolutionY)", "M=\(mode)", "D=\(duplex ? "DUP" : "SIN")",
        ]))
        // While the panel shows a message the device needs about 30 s for this reply and answers with 0xC5.
        let reply = try readLengthPrefixed(timeout: 35)
        guard reply.result == 0 else {
            throw ScannerError.device(status: reply.result, message: deviceStatusMessage(reply.result))
        }
        let text = String(decoding: reply.payload.filter { $0 != 0 }, as: UTF8.self)
        guard let params = ActualParameters(text: text) else {
            throw ScannerError.protocolViolation("I-Antwort \"\(text)\"")
        }
        return params
    }

    /// Asks the device about pending panel events. Returns nil if there is none.
    public func keyInfo() throws -> [UInt8]? {
        try transport.write(Command.simple("K"))
        let reply = try readLengthPrefixed(timeout: 5)
        return reply.result == 0x30 ? reply.payload : nil
    }

    public func cancel() throws {
        try transport.write(Command.simple("R"))
    }
}
