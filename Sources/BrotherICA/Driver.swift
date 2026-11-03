import BrotherScanKit
import CBrotherICA
import Foundation

func log(_ text: String) { text.withCString { brica_log($0) } }

@_cdecl("brswift_open_device")
public func openDevice(_ locationID: UInt32) {
    log("Gerät geöffnet, location \(locationID)")
}

@_cdecl("brswift_close_device")
public func closeDevice() {
    log("Gerät geschlossen")
}

@_cdecl("brswift_copy_parameters")
public func copyParameters() -> Unmanaged<CFMutableDictionary> {
    let dict = NSMutableDictionary()
    return Unmanaged.passRetained(dict as CFMutableDictionary)
}

@_cdecl("brswift_set_parameters")
public func setParameters(_ parameters: CFDictionary) {}

@_cdecl("brswift_start_scan")
public func startScan() -> Int32 { 0 }

@_cdecl("brswift_document_loaded")
public func documentLoaded() -> Int32 { 0 }
