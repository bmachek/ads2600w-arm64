import BrotherScanKit
import Foundation

let usage = """
Verwendung: brscan <Befehl> [Optionen]

Befehle:
  list                     Angeschlossene Scanner anzeigen
  status                   Papierstatus des Einzugs anzeigen
  info                     Gerätedaten und Scanbreiten anzeigen
  scan [Optionen]          Scannen
  raw <datei> K=V ...      X-Befehl senden, Rohdaten speichern (Diagnose)

Scan-Optionen:
  -o, --output DATEI       Zieldatei (Standard: scan.pdf). Format aus der Endung: .pdf .tif .jpg .png
                           Bei .jpg und .png entsteht je Seite eine Datei (name-0001.jpg)
      --overwrite          Vorhandene Zieldatei ersetzen
  -r, --resolution DPI     100, 150, 200, 300 (Standard), 400, 600; 1200 wird interpoliert
  -m, --mode MODUS         color (Standard), gray, errordiff, bw
  -p, --paper FORMAT       a4 (Standard), letter, legal, b5, a5, b6, a6, executive, photo, index,
                           photol, photo2l, postcard, postcard2, card, folio, mexican-legal, india-legal
                           oder eigenes Format BREITExHÖHE in mm, z. B. 100x200
      --long-narrow MM     Langpapier 108 mm breit, MM lang (bis 863, nur einseitig)
      --long-wide MM       Langpapier 216 mm breit, MM lang (bis 863, nur einseitig)
      --auto-size          Dokumentgröße am Gerät erkennen (nur einseitig)
  -d, --duplex [long|short] Beidseitig; short dreht die Rückseite um 180 Grad (Bindung kurze Kante)
      --deskew             Schräg eingezogene Seiten am Gerät geradestellen
  -b, --brightness N       Helligkeit -50 bis 50
  -c, --contrast N         Kontrast -50 bis 50
      --jpeg-quality Q     high (Standard) oder normal
      --lossless           Farbe verlustfrei übertragen (viel mehr Daten)
      --no-multifeed       Doppeleinzugserkennung abschalten
      --remove-blank [N]   Leerseiten entfernen, Stufe 0 bis 10 (Standard 5)
      --reduce-noise       Rauschen reduzieren
      --edge-fill L,O,R,U[:white|black]  Ränder in mm füllen
      --rotate GRAD        Drehen um 90, 180 oder 270 Grad
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func parseScanArguments(_ arguments: [String]) throws -> (options: ScanOptions, output: String, overwrite: Bool) {
    var options = ScanOptions()
    var output = "scan.pdf"
    var overwrite = false
    var i = 0
    func value(_ name: String) -> String {
        i += 1
        guard i < arguments.count else { fail("\(name) braucht einen Wert") }
        return arguments[i]
    }
    func number(_ name: String) -> Int {
        let text = value(name)
        guard let n = Int(text) else { fail("\(name): \(text) ist keine Zahl") }
        return n
    }
    func millimeters(_ name: String) -> Double {
        let text = value(name)
        guard let n = Double(text) else { fail("\(name): \(text) ist keine Zahl") }
        return n
    }
    func optionalValue() -> String? {
        guard i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") else { return nil }
        i += 1
        return arguments[i]
    }
    while i < arguments.count {
        let argument = arguments[i]
        switch argument {
        case "-o", "--output": output = value(argument)
        case "--overwrite": overwrite = true
        case "-r", "--resolution": options.resolution = number(argument)
        case "-m", "--mode":
            switch value(argument) {
            case "color": options.mode = .color
            case "gray": options.mode = .gray
            case "errordiff": options.mode = .errorDiffusion
            case "bw": options.mode = .blackWhite
            case let other: fail("Unbekannter Modus \(other)")
            }
        case "-p", "--paper":
            let text = value(argument).lowercased()
            if let named = PaperSize.named.first(where: { $0.name == text }) {
                options.paper = named.size
            } else {
                let parts = text.split(separator: "x").compactMap { Double($0) }
                guard parts.count == 2 else { fail("Unbekanntes Format \(text)") }
                options.paper = .custom(widthMM: parts[0], heightMM: parts[1])
            }
        case "--long-narrow": options.paper = .longNarrow(lengthMM: millimeters(argument))
        case "--long-wide": options.paper = .longWide(lengthMM: millimeters(argument))
        case "--auto-size": options.autoSize = true
        case "-d", "--duplex":
            switch optionalValue() {
            case nil, "long": options.duplex = .longEdge
            case "short": options.duplex = .shortEdge
            case let other?: fail("Unbekannter Duplexmodus \(other)")
            }
        case "--deskew": options.deskew = true
        case "-b", "--brightness": options.brightness = number(argument)
        case "-c", "--contrast": options.contrast = number(argument)
        case "--jpeg-quality":
            switch value(argument) {
            case "high": options.jpegQuality = .high
            case "normal": options.jpegQuality = .normal
            case let other: fail("Unbekannte Qualität \(other)")
            }
        case "--lossless": options.lossless = true
        case "--no-multifeed": options.multifeedDetection = false
        case "--remove-blank":
            if let level = optionalValue() {
                guard let n = Int(level) else { fail("--remove-blank: \(level) ist keine Zahl") }
                options.blankPageRemovalLevel = n
            } else {
                options.blankPageRemovalLevel = 5
            }
        case "--reduce-noise": options.reduceNoise = true
        case "--edge-fill":
            let parts = value(argument).split(separator: ":")
            let numbers = parts[0].split(separator: ",").compactMap { Double($0) }
            guard numbers.count == 4 else { fail("--edge-fill erwartet vier Werte: links,oben,rechts,unten") }
            let color: EdgeFillColor = parts.count > 1 && parts[1] == "black" ? .black : .white
            options.edgeFill = EdgeFill(left: numbers[0], top: numbers[1], right: numbers[2], bottom: numbers[3], color: color)
        case "--rotate": options.rotation = number(argument)
        default: fail("Unbekannte Option \(argument)\n\n\(usage)")
        }
        i += 1
    }
    return (options, output, overwrite)
}

func outputFormat(for path: String) -> OutputFormat {
    switch (path as NSString).pathExtension.lowercased() {
    case "tif", "tiff": return .tiff
    case "jpg", "jpeg": return .jpeg
    case "png": return .png
    case "pdf": return .pdf
    case let other: fail("Unbekanntes Ausgabeformat .\(other), möglich sind .pdf .tif .jpg .png")
    }
}

// Ctrl-C stops the running scan cleanly instead of leaving the device in a session.
nonisolated(unsafe) var cancelRequested = false
signal(SIGINT) { _ in cancelRequested = true }

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail(usage) }

do {
    switch command {
    case "-h", "--help", "help":
        print(usage)
    case "list":
        for d in USBTransport.enumerate() {
            print("\(d.model.name)\t\(d.serial ?? "-")\t\(d.model.tested ? "getestet" : "ungetestet")")
        }
    case "status":
        let session = try ScannerSession(transport: try USBTransport())
        print(try session.documentState())
        session.close()
    case "info":
        let transport = try USBTransport()
        let session = try ScannerSession(transport: transport)
        print("Modell:     \(transport.model.name)")
        print("Seriennr.:  \(transport.serial ?? "-")")
        print("Protokoll:  \(try session.query())")
        print("Einzug:     \(try session.documentState())")
        for dpi in ScanOptions.deviceResolutions {
            let p = try session.actualParameters(resolutionX: dpi, resolutionY: dpi, mode: "CGRAY", duplex: false)
            print("  \(dpi) dpi: \(p.widthPixels) px breit (\(p.widthMillimeters) mm)")
        }
        session.close()
    case "scan":
        let (options, output, overwrite) = try parseScanArguments(Array(args.dropFirst()))
        try options.validate()
        let writer = try PageWriters.make(format: outputFormat(for: output), url: URL(fileURLWithPath: output),
                                          overwrite: overwrite)
        let session: ScannerSession
        do {
            session = try ScannerSession(transport: try USBTransport())
        } catch {
            writer.discard()
            throw error
        }
        defer { session.close() }
        var count = 0
        var dropped = 0
        var scanError: Error?
        do {
            try Scanner(session: session).scan(options: options, shouldCancel: { cancelRequested }) { page in
                guard let processed = try postProcess(page, options: options) else {
                    dropped += 1
                    print("Seite \(page.number)\(page.isBack ? " Rückseite" : ""): leer, entfernt")
                    return
                }
                try writer.add(processed)
                count += 1
                print("Seite \(page.number)\(page.isBack ? " Rückseite" : ""): gespeichert")
            }
        } catch {
            scanError = error
        }
        // Pages that were read before a jam or a cancel are kept.
        if count > 0 {
            for url in try writer.finish() { print("→ \(url.path)") }
        } else {
            writer.discard()
        }
        print("\(count) Seiten\(dropped > 0 ? ", \(dropped) Leerseiten entfernt" : "")")
        if let scanError { throw scanError }
    case "raw":
        // brscan raw <out-file> [--stop-after-first] KEY=VALUE...  : sends an X command, stores the reply and
        // summarises its records. --stop-after-first cancels the scan once the first sheet has been read.
        guard args.count >= 2 else { fail("Verwendung: brscan raw <datei> [--stop-after-first] R=300,300 M=CGRAY ...") }
        let parameters = args.dropFirst(2).filter { $0 != "--stop-after-first" }
        let stopAfterFirst = args.contains("--stop-after-first")
        var stopSent = false
        let transport = try USBTransport()
        let session = try ScannerSession(transport: transport)
        let state = try session.documentState()
        print("Einzug: \(state)")
        guard state == .loaded else { fail("Kein Papier im Einzug") }
        try transport.write(Command.raw("X", lines: Array(parameters)))
        FileManager.default.createFile(atPath: args[1], contents: nil)
        let handle = FileHandle(forWritingAtPath: args[1])!
        var parser = StreamParser()
        var counts: [String: (records: Int, bytes: Int)] = [:]
        var total = 0
        var last = Date()
        var done = false
        func note(_ key: String, _ bytes: Int) {
            let c = counts[key] ?? (0, 0)
            counts[key] = (c.records + 1, c.bytes + bytes)
        }
        while !done, Date().timeIntervalSince(last) < 30 {
            let chunk = try transport.read()
            if chunk.isEmpty {
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }
            last = Date()
            total += chunk.count
            handle.write(Data(chunk))
            parser.append(chunk)
            while let record = parser.next() {
                switch record {
                case let .image(type, page, lines, data):
                    let key = String(format: "bild typ=0x%02x seite=%d", type, page)
                    note(key, data.count)
                    if counts[key]?.records == 1, counts.count < 12 {
                        print(String(format: "  erster Block typ=0x%02x seite=%d zeilen=%d len=%d: ", type, page, lines, data.count)
                            + data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " "))
                    }
                case let .pageEnd(page):
                    print("  Seitenende \(page)")
                    if stopAfterFirst, !stopSent {
                        stopSent = true
                        print("  sende Abbruch nach dem ersten Blatt")
                        try transport.write(Command.raw("R"))
                    }
                case let .imageSize(page, w, h): print("  Bildgröße Seite \(page): \(w) x \(h)")
                case let .corners(page, pts): print("  Ecken Seite \(page): \(pts)")
                case .allPagesDone: print("  alle Seiten fertig"); done = true
                case .cancelled: print("  abgebrochen"); done = true
                case .stopped: print("  am Gerät gestoppt"); done = true
                case let .status(code):
                    print(String(format: "  Status 0x%02x: ", code) + deviceStatusMessage(code))
                    if code >= 0xC0 { done = true }
                }
            }
        }
        if !done {
            print("  kein Abschluss vom Gerät, sende Abbruch")
            try transport.write(Command.raw("R"))
        }
        for (k, v) in counts.sorted(by: { $0.key < $1.key }) { print("  \(k): \(v.records) Blöcke, \(v.bytes) Bytes") }
        print("gesamt \(total) Bytes, Rest im Parser \(parser.pendingByteCount)")
        session.close()
    default:
        fail("Unbekannter Befehl \(command)\n\n\(usage)")
    }
} catch {
    fail("Fehler: \(error)")
}
