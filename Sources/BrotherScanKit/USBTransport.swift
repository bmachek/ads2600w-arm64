import Foundation
import IOKit
import IOUSBHost

/// USB models known to speak the generation 1 protocol. Only the ADS-2600W (0x60A5) has been tested;
/// the others share its Windows driver package (brims12a.inf) and are listed so they can be tried.
public struct DeviceModel: Sendable, Equatable {
    public let productID: UInt16
    public let name: String
    public let tested: Bool

    public static let known: [DeviceModel] = [
        DeviceModel(productID: 0x60A5, name: "ADS-2600W", tested: true),
        DeviceModel(productID: 0x60A4, name: "ADS-2500W", tested: false),
        DeviceModel(productID: 0x60A1, name: "ADS-2100", tested: false),
        DeviceModel(productID: 0x60A0, name: "ADS-2000", tested: false),
    ]
}

public enum ScannerError: Error, CustomStringConvertible, Equatable {
    case deviceNotFound
    case busy
    case usb(String)
    case protocolViolation(String)
    case device(status: UInt8, message: String)
    case noDocument
    case cancelled
    case stoppedAtDevice
    case timeout(String)
    case unsupported(String)
    case outputExists(String)

    public var description: String {
        switch self {
        case .deviceNotFound: return "Kein unterstützter Brother-Scanner per USB gefunden."
        case .busy: return "Der Scanner ist belegt (ein anderes Programm oder ein Scan am Gerät)."
        case .usb(let m): return "USB-Fehler: \(m)"
        case .protocolViolation(let m): return "Unerwartete Antwort vom Scanner: \(m)"
        case .device(let s, let m): return "Scanner meldet \(String(format: "0x%02X", s)): \(m)"
        case .noDocument: return "Kein Dokument im Einzug."
        case .cancelled: return "Scan abgebrochen."
        case .stoppedAtDevice: return "Scan am Gerät gestoppt."
        case .timeout(let m): return "Zeitüberschreitung: \(m)"
        case .unsupported(let m): return "Nicht unterstützt: \(m)"
        case .outputExists(let p): return "\(p) existiert bereits. Mit --overwrite wird die Datei ersetzt."
        }
    }
}

/// Byte transport to the scanner function of the device (USB interface 1).
public protocol ScannerTransport: AnyObject {
    func controlRequest(_ request: UInt8) throws -> [UInt8]
    func write(_ bytes: [UInt8]) throws
    /// Reads whatever is available. Returns an empty array when the device has nothing yet.
    func read() throws -> [UInt8]
    func close()
}

public final class USBTransport: ScannerTransport {
    public static let brotherVendorID = 0x04F9
    static let scannerInterface = 1
    public let model: DeviceModel
    public let serial: String?

    private let queue = DispatchQueue(label: "brscan.usb")
    private let interface: IOUSBHostInterface
    private let pipeOut: IOUSBHostPipe
    private let pipeIn: IOUSBHostPipe
    private let readBuffer: NSMutableData
    private var closed = false

    public struct Found: Sendable {
        public let model: DeviceModel
        public let serial: String?
    }

    /// Lists attached scanners without opening them.
    public static func enumerate() -> [Found] {
        var result: [Found] = []
        for model in DeviceModel.known {
            let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
            match["idVendor"] = brotherVendorID
            match["idProduct"] = Int(model.productID)
            var it: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(it) }
            while case let svc = IOIteratorNext(it), svc != 0 {
                let serial = IORegistryEntryCreateCFProperty(svc, "USB Serial Number" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
                result.append(Found(model: model, serial: serial))
                IOObjectRelease(svc)
            }
        }
        return result
    }

    public init(serial wanted: String? = nil) throws {
        var chosen: (DeviceModel, io_service_t, String?)?
        search: for model in DeviceModel.known {
            let match = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
            match["idVendor"] = Self.brotherVendorID
            match["idProduct"] = Int(model.productID)
            match["bInterfaceNumber"] = Self.scannerInterface
            match["bConfigurationValue"] = 1
            var it: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(it) }
            while case let svc = IOIteratorNext(it), svc != 0 {
                let serial = IORegistryEntrySearchCFProperty(
                    svc, kIOServicePlane, "USB Serial Number" as CFString, kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? String
                if wanted == nil || wanted == serial {
                    chosen = (model, svc, serial)
                    break search
                }
                IOObjectRelease(svc)
            }
        }
        guard let (model, svc, serial) = chosen else { throw ScannerError.deviceNotFound }
        defer { IOObjectRelease(svc) }
        self.model = model
        self.serial = serial
        do {
            interface = try IOUSBHostInterface(__ioService: svc, options: [], queue: queue, interestHandler: nil)
        } catch {
            throw ScannerError.usb("Interface konnte nicht geöffnet werden (\(error.localizedDescription)). "
                + "Läuft ein anderes Scan-Programm?")
        }
        do {
            var addrOut: UInt8 = 0, addrIn: UInt8 = 0
            // Pick the bulk endpoints from the descriptors instead of hard-coding 0x04/0x85.
            let descriptor = interface.interfaceDescriptor
            let config = interface.configurationDescriptor
            var cursor: UnsafePointer<IOUSBDescriptorHeader>?
            while let next = IOUSBGetNextEndpointDescriptor(config, descriptor, cursor) {
                cursor = UnsafeRawPointer(next).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
                let bulk = next.pointee.bmAttributes & 3 == 2
                guard bulk else { continue }
                if next.pointee.bEndpointAddress & 0x80 != 0 { addrIn = next.pointee.bEndpointAddress }
                else { addrOut = next.pointee.bEndpointAddress }
            }
            guard addrIn != 0, addrOut != 0 else { throw ScannerError.usb("Bulk-Endpoints nicht gefunden") }
            pipeOut = try interface.copyPipe(withAddress: Int(addrOut))
            pipeIn = try interface.copyPipe(withAddress: Int(addrIn))
            readBuffer = try interface.ioData(withCapacity: 256 * 1024)
        } catch let e as ScannerError {
            interface.destroy()
            throw e
        } catch {
            interface.destroy()
            throw ScannerError.usb(error.localizedDescription)
        }
    }

    deinit { close() }

    public func controlRequest(_ request: UInt8) throws -> [UInt8] {
        var req = IOUSBDeviceRequest()
        req.bmRequestType = 0xC0  // device-to-host, vendor, device
        req.bRequest = request
        req.wValue = 2
        req.wIndex = 0
        req.wLength = 255
        let data = NSMutableData(length: 255)!
        var n = 0
        do {
            try interface.__send(req, data: data, bytesTransferred: &n, completionTimeout: 5)
        } catch {
            throw ScannerError.usb("Control-Request \(request): \(error.localizedDescription)")
        }
        return [UInt8]((data as Data).prefix(n))
    }

    public func write(_ bytes: [UInt8]) throws {
        let data = bytes.withUnsafeBytes { NSMutableData(bytes: $0.baseAddress, length: $0.count) }
        var n = 0
        do {
            try pipeOut.__sendIORequest(with: data, bytesTransferred: &n, completionTimeout: 10)
        } catch {
            throw ScannerError.usb("Senden: \(error.localizedDescription)")
        }
        guard n == bytes.count else { throw ScannerError.usb("Senden: nur \(n)/\(bytes.count) Bytes") }
    }

    public func read() throws -> [UInt8] {
        var n = 0
        do {
            try pipeIn.__sendIORequest(with: readBuffer, bytesTransferred: &n, completionTimeout: 5)
        } catch let e as NSError where e.code == Int(bitPattern: UInt(kIOReturnTimeout)) || n > 0 {
            if n == 0 { return [] }
        } catch {
            throw ScannerError.usb("Lesen: \(error.localizedDescription)")
        }
        return [UInt8](UnsafeRawBufferPointer(start: readBuffer.bytes, count: n))
    }

    public func close() {
        guard !closed else { return }
        closed = true
        interface.destroy()
    }
}
