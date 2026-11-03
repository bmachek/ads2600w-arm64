import BrotherScanKit
import CBrotherICA
import Foundation

func log(_ text: String) { text.withCString { brica_log($0) } }

/// The scan in progress and what clients last asked for. Callbacks arrive on the run loop, the scan has its own thread.
private enum State {
    static let lock = NSLock()
    nonisolated(unsafe) static var parameters: [String: Any] = [:]
    /// -1 while a scan runs, afterwards 0 or 1 if it failed.
    nonisolated(unsafe) static var result: Int32 = 0
    nonisolated(unsafe) static var cancelRequested = false
    /// Last known state of the feeder, nil if it could not be read so far.
    nonisolated(unsafe) static var feederLoaded: Bool?
    nonisolated(unsafe) static var feederTimer: DispatchSourceTimer?
    /// Held while the USB interface is open, only one process and one thread can use it.
    static let usb = NSLock()

    static func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

@_cdecl("brswift_open_device")
public func openDevice(_ locationID: UInt32) {
    // The USB interface is only held during a scan, so brscan keeps working while the module is loaded.
    log("Gerät gefunden, location \(locationID)")
}

@_cdecl("brswift_close_device")
public func closeDevice() {
    log("Gerät geschlossen")
    cancelScan()
}

@_cdecl("brswift_copy_parameters")
public func copyParameters() -> Unmanaged<CFMutableDictionary> {
    readFeeder()
    let loaded = State.withLock { State.feederLoaded }
    let dict = NSMutableDictionary(dictionary: ["device": ICAParameters.device(feederLoaded: loaded)])
    return Unmanaged.passRetained(dict as CFMutableDictionary)
}

/// Updates the feeder state and returns true if it changed. Keeps the last state while the device is busy.
@discardableResult
private func readFeeder() -> Bool {
    guard State.usb.try() else { return false }
    defer { State.usb.unlock() }
    guard let transport = try? USBTransport(),
          let state = try? ScannerSession.peekDocumentState(transport: transport) else { return false }
    transport.close()
    let loaded = state == .loaded
    return State.withLock {
        defer { State.feederLoaded = loaded }
        return State.feederLoaded != loaded
    }
}

/// Clients get to know about paper going in and out only as long as they have a session.
@_cdecl("brswift_watch_feeder")
public func watchFeeder(_ enabled: Bool) {
    State.withLock {
        State.feederTimer?.cancel()
        State.feederTimer = nil
        guard enabled else { return }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler {
            guard readFeeder(), let loaded = State.withLock({ State.feederLoaded }) else { return }
            log("Einzug: \(loaded ? "Papier" : "leer")")
            brica_feeder_changed(loaded)
        }
        timer.resume()
        State.feederTimer = timer
    }
}

@_cdecl("brswift_set_parameters")
public func setParameters(_ parameters: CFDictionary) {
    let values = (parameters as NSDictionary) as? [String: Any] ?? [:]
    State.withLock { State.parameters = values }
}

@_cdecl("brswift_start_scan")
public func startScan() -> Int32 {
    let parameters: [String: Any]? = State.withLock {
        guard State.result != -1 else { return nil }
        State.result = -1
        State.cancelRequested = false
        return State.parameters
    }
    guard let parameters else {
        log("Es läuft bereits ein Scan")
        return -1
    }
    let request = ICAScanRequest(parameters: parameters)
    Thread.detachNewThread {
        let result: Int32 = runScan(request) ? 0 : 1
        State.withLock { State.result = result }
    }
    return 0
}

@_cdecl("brswift_scan_result")
public func scanResult() -> Int32 {
    State.withLock { State.result }
}

@_cdecl("brswift_cancel_scan")
public func cancelScan() {
    State.withLock { State.cancelRequested = true }
}

/// Returns false if the scan failed. A cancelled scan did not fail.
private func runScan(_ request: ICAScanRequest) -> Bool {
    var count = 0
    let scoped = request.securityScopedFolder?.startAccessingSecurityScopedResource() ?? false
    defer { if scoped { request.securityScopedFolder?.stopAccessingSecurityScopedResource() } }
    // Clients answer progress messages with their wish to cancel.
    var lastProgress = Date.distantPast
    func clientCancelled() -> Bool {
        if request.sendsProgress, Date().timeIntervalSince(lastProgress) >= 1 {
            lastProgress = Date()
            let reply = brica_progress()
            if reply != 0 {
                log("Client bricht ab: \(reply)")
                cancelScan()
            }
        }
        return State.withLock { State.cancelRequested }
    }
    State.usb.lock()
    defer { State.usb.unlock() }
    do {
        try request.options.validate()
        if clientCancelled() { throw ScannerError.cancelled }
        let session = try ScannerSession(transport: try USBTransport())
        defer { session.close() }
        try Scanner(session: session).scan(
            options: request.options,
            shouldCancel: clientCancelled
        ) { page in
            var options = request.options
            options.rotation = request.rotation(isBack: page.isBack)
            guard let processed = try postProcess(page, options: options) else { return }
            count += 1
            try deliver(processed, number: count, request: request)
        }
        log("Scan fertig, \(count) Seiten")
        brica_scan_done(0)
        return true
    } catch ScannerError.cancelled {
        log("Scan abgebrochen, \(count) Seiten")
        brica_scan_cancelled()
        brica_scan_done(0)
        return true
    } catch {
        log("Scan fehlgeschlagen nach \(count) Seiten: \(error)")
        "\(error)".withCString { brica_device_error($0) }
        brica_scan_done(1)
        return false
    }
}

/// Hands one page to the client: as a file, as image data, or both, whatever it asked for.
private func deliver(_ page: ScannedPage, number: Int, request: ICAScanRequest) throws {
    var path: String?
    if let url = request.documentURL(pageNumber: number) {
        try PageWriters.writeSinglePage(page, format: request.format, url: url)
        path = url.path
    }
    if request.sendsBands {
        try sendBands(of: page, maxBandSize: request.maxBandSize)
    }
    if let path {
        path.withCString { brica_page_done($0) }
    } else {
        brica_page_done(nil)
    }
}

private func sendBands(of page: ScannedPage, maxBandSize: Int) throws {
    let bitmap = try PageImage.bitmap(of: page)
    let (bitsPerPixel, bitsPerComponent, components, pixelType): (UInt32, UInt32, UInt32, UInt32)
    switch bitmap.format {
    case .bilevel: (bitsPerPixel, bitsPerComponent, components, pixelType) = (1, 1, 1, 0)
    case .gray8: (bitsPerPixel, bitsPerComponent, components, pixelType) = (8, 8, 1, 1)
    case .rgb8: (bitsPerPixel, bitsPerComponent, components, pixelType) = (24, 8, 3, 2)
    }
    // In a bitmap 1 means black, clients expect 0 like in any gray image.
    var pixels = bitmap.format == .bilevel ? bitmap.pixels.map { ~$0 } : bitmap.pixels
    let rowsPerBand = max(1, maxBandSize / max(1, bitmap.bytesPerRow))
    try pixels.withUnsafeMutableBytes { raw in
        for start in stride(from: 0, to: bitmap.height, by: rowsPerBand) {
            let rows = min(rowsPerBand, bitmap.height - start)
            let reply = brica_send_band(
                UInt32(bitmap.width), UInt32(bitmap.height), bitsPerPixel, bitsPerComponent, components, pixelType,
                UInt32(bitmap.bytesPerRow), UInt32(start), UInt32(rows), UInt32(rows * bitmap.bytesPerRow),
                raw.baseAddress! + start * bitmap.bytesPerRow)
            if reply != 0 {
                cancelScan()
                throw ScannerError.cancelled
            }
        }
    }
}
