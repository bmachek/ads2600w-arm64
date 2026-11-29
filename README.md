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
- Doppeleinzugserkennung: meldet `0xEA` (am Gerät gesehen, Bedeutung aus Brothers Fehlertabelle)
- Langpapier und Formate schmaler als A4: Das Zentrieren ist noch nicht am Gerät bestätigt
- Scan-Tasten am Gerät: nicht implementiert
- **ICA-Modul: gebaut, aber noch nie von macOS geladen, siehe unten.**

## ICA-Modul („Digitale Bilder", Vorschau)

```sh
scripts/build-ica-pkg.sh
sudo installer -pkg dist/BrotherICA-0.1.0.pkg -target /
```

Das Paket installiert `/Library/Image Capture/Devices/BrotherICA.app` und startet `icdd` neu. Aus
`~/Library/Image Capture/Devices` lud `icdd` das Modul im Test nicht, es braucht also die Installation mit `sudo`.
Das Modul ist ad hoc signiert und das Paket unsigniert, das reicht für diesen Mac. Für andere Macs nimmt das Skript
Developer-ID-Zertifikate über `CODESIGN_IDENTITY` und `INSTALLER_IDENTITY` an.

Entfernen:

```sh
sudo rm -rf "/Library/Image Capture/Devices/BrotherICA.app"
sudo pkgutil --forget local.brscan.BrotherICA
```

Das Modul gilt nur für den ADS-2600W und bietet nur den Einzug an. Den USB-Zugriff belegt es nur während eines Scans,
`brscan` bleibt also nutzbar. Protokoll: `~/Library/Logs/BrotherICA.log`.

Noch nicht geprüft:
- Laden durch `icdd` und Anzeige in „Digitale Bilder"
- Parameter: Der Aufbau stammt aus Brothers Modul, nur per Unit-Test geprüft. Dass der Scanbereich in 1/200 Zoll kommt,
  ist aus dessen Code abgeleitet
- Scan über das Modul, Dateiausgabe und Bilddaten für den Client, Abbruch, Fehlermeldungen
- Schreibzugriff des Moduls auf geschützte Ordner wie „Bilder" oder „Dokumente"

Falls das Modul nicht trägt, ist die Alternative ein lokaler eSCL-Dienst, den Apples `AirScanScanner` nutzen kann.
