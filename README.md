# Nativer arm64-Treiber für den Brother ADS-2600W

Swift-Paket ohne Fremdabhängigkeiten, spricht den Scanner über Apples `IOUSBHost`. Root und Entitlements sind
nicht nötig. Das Protokoll ist in [docs/PROTOCOL.md](docs/PROTOCOL.md) beschrieben.

## Benutzung

```sh
swift build -c release
.build/release/brscan info
.build/release/brscan scan -o dokument.pdf -d --remove-blank
.build/release/brscan --help
```

Der Scanner zieht immer den gesamten Einzug durch, eine Begrenzung der Blattzahl gibt es am Gerät nicht.

## Stand

Am Gerät getestet:
- Abfragen, Papiererkennung, Stapeleinzug (13 Blätter)
- `brscan scan` als Farb-PDF beidseitig, Graustufen-TIFF mit Leerseiten-Entfernung, S/W-PDF
- Fehlermeldung bei Papierstau, bereits gelesene Seiten bleiben erhalten (nur als TIFF am Gerät erlebt, für PDF
  nachgerüstet und per Unit-Test geprüft, aber noch ohne echten Stau)

Nur per Unit-Test oder Rohdaten geprüft, noch kein vollständiger Lauf mit `brscan scan`:
- Verlustfreie Farbe (`--lossless`): Ein Lauf endete mit Papierstau nach Seite 1
- Fehlerdiffusion, Rauschreduzierung, Randfüllung, Drehen, 1200 dpi, JPEG- und PNG-Ausgabe

Noch nicht geprüft oder nicht fertig:
- `--auto-size`: Das Gerät schickte mit A4-Papier weder Größe noch Ecken. Der Test mit kleinerem Papier fehlt
- `--deskew`: läuft fehlerfrei, die Korrekturwirkung ist nicht gemessen
- Doppeleinzugserkennung: nie ausgelöst, Fehlercode unbekannt
- Langpapier und Formate schmaler als A4: Das Zentrieren ist noch nicht am Gerät bestätigt
- Scan-Tasten am Gerät: nicht implementiert
- **ICA-Modul (`Sources/BrotherICA`, `Sources/CBrotherICA`): nur ein protokollierender Prototyp, der kompiliert,
  aber noch nie gestartet wurde und nicht scannen kann. Der Scanner erscheint damit noch nicht in „Digitale Bilder".**

## Nächster Schritt: ICA-Modul

1. App-Bundle mit `DeviceInfo.plist` und `DeviceMatchingInfo.plist` (`usb` → `IOUSBDevice`, `idVendor` `0x04f9`,
   `idProduct` `0x60a5`) bauen. Vorlage ist Brothers `Brother_ScannerDrivers_ICA_1_12_0.dmg`.
2. Prüfen, ob `icdd` das Modul aus `~/Library/Image Capture/Devices` lädt. `/Library/Image Capture/Devices` braucht
   `sudo`.
3. `GetParameters` nach Brothers Struktur füllen: `device` mit `functionalUnits`, Einzug hat `type` 3, dazu
   `ICAP_*`-Einträge im TWAIN-Stil. `Start` liest `userScanArea`, `document folder`, `document name` und
   `progressNotificationWithData`.
4. Wenn das nicht trägt, ist die Alternative ein lokaler eSCL-Dienst, den Apples `AirScanScanner` nutzen kann.
