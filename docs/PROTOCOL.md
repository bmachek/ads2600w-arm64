# USB-Protokoll Brother ADS-2600W

Reverse-Engineering aus Brothers TWAIN-Treiber (`libScanCoreApi`, `libUsbDevAccs`) und Tests am echten Gerät
(`04F9:60A5`, Protokollgeneration 1, `CommandVersion_2012` = `0x09`).

Legende: ✅ am Gerät bestätigt, 📖 nur aus dem Treiber abgeleitet, ❓ offen.

## USB

Zusammengesetztes Gerät mit drei herstellerspezifischen Interfaces (`FF/FF/FF`):

| Interface | Endpoints | Funktion |
|---|---|---|
| 0 | Bulk `01` / `82` | laut INF `USB_Install` (WinUSB) |
| 1 | Bulk `04` / `85`, Interrupt `86` | **Scanner** ✅ |
| 2 | Bulk `07` / `88`, Interrupt `89` | Remote Setup Port (seriell) |

Sitzung: Vendor-Request `bmRequestType=0xC0`, `wValue=2`, `wIndex=0`, `wLength=255`.
`bRequest=1` öffnet, `bRequest=2` schließt. Antwort `05 10 <bRequest> 02 <status>`. ✅

- Bit 7 von `status` gesetzt: Es läuft noch eine Sitzung, etwa nach einem abgestürzten Programm. Ein
  Close-Request löst das. ✅
- Antworten können stark verspätet kommen und dem nächsten Befehl zugeordnet werden, wenn man nicht wartet. Beim
  Sitzungsstart werden daher offene Antworten verworfen. ✅
- Lesen auf `85` liefert sofort 0 Bytes, solange keine Daten bereitstehen. Es muss gepollt werden. ✅
- Der Befehl direkt nach `Q` wird von der Firmware verschluckt, auch mit Pause dazwischen. Eine neue Sitzung
  (Close, Open) behebt das. Brothers Treiber sieht das nie, weil er jeden Befehl einzeln klammert. ✅

## Befehle

Format: `ESC <Buchstabe> \n [Zeile \n ...] 0x80` auf Bulk OUT.

| Befehl | Zeilen | Antwort | Stand |
|---|---|---|---|
| `Q` | - | `C1 00 <len inkl. len-Byte> <daten>`, `daten[0]` ≤ `0x0F` = Generation 1 | ✅ |
| `D` | Quelle (`ADF`, `FB`, `AUTO`) | ein Byte: `80` Papier, `C2`/`EE` kein Papier, `D0` Quelle nicht vorhanden | ✅ `80`, `C2`, `D0` |
| `S` | Quelle | ein Byte, `80` = OK | ✅ |
| `I` | `R=`, `M=`, `D=` | `<result> <u16 len> "xres,yres,?,breite_mm,breite_px,hoehe_mm,hoehe_px,"` | ✅ |
| `X` | siehe unten | Bilddatenstrom | ✅ |
| `R` | - | beendet die Datenübertragung, im Strom folgt `83` | ✅ |
| `K` | - | Tastenparameter mit `30`-Kennung, ohne Ereignis `D0` | ✅ `D0`, Rest 📖 |
| `P` | - | Palette, 770 Bytes (2 Bytes Länge + 256 × RGB) | ✅ |
| `E` | wie `I` | keine Antwort in 5 s, Bedeutung unbekannt | ❓ |

`QDI` und die übrigen Generation-2-Befehle (`CKD`, `SSP`, `XSC`, `ABT` usw.) gelten nicht für dieses Gerät.
`QDI` wird wie `Q` beantwortet.

## Parameter von `X`

In dieser Reihenfolge, wie Brothers Treiber sie sendet:

| Zeile | Werte | Bemerkung |
|---|---|---|
| `R=x,y` | 100, 150, 200, 300, 400, 600 | Alles andere wird eingeklemmt (75 → 100, 1200 → 600). 1200 dpi ist reine Interpolation des Treibers ✅ |
| `M=` | `TEXT`, `ERRDIF`, `GRAY256`, `CGRAY`, `C256` | `C256` meldet Brothers Tabelle als nicht unterstützt 📖 |
| `C=` | `JPEG`, `RLENGTH`, `NONE` | **`GRAY256` mit `JPEG` liefert nie Daten** ✅ (2×) |
| `J=` | `MIN`, `MID` | JPEG-Kompression, `MIN` = beste Qualität ✅ |
| `B=`, `N=` | 0 bis 100, neutral 50 | Helligkeit und Kontrast. Wirkung gemessen ✅ |
| `A=l,o,r,u` | Pixel | Links, oben, rechts, unten. **`x=0` ist die linke Sensorkante**, das Papier läuft aber mittig. Der Host muss zentrieren ✅ |
| `D=` | `SIN`, `DUP` | ✅ |
| `S=` | `NORMAL_SCAN`, `SKEW_ADJUST`, `AUTO_SIZE_SCAN`, `CORNER_SCAN`, `EDGE_SCAN`, `ORIGINAL_SCAN` | `SKEW_ADJUST` läuft fehlerfrei, die Korrekturwirkung ist nicht gemessen ✅. `AUTO_SIZE_SCAN` ❓ |
| `P=` | `1` | **`P=0` lieferte keine Daten**, obwohl das Papier durchlief ✅ (2×). `P=1` begrenzt die Blattzahl nicht |
| `E=` | Bit 0: Doppeleinzugserkennung | Brothers Treiber setzt Bit 0, wenn die Erkennung aktiv ist 📖. `E=1` und `E=0` scannen fehlerfrei ✅. Ausgelöst meldet das Gerät `EA` im Datenstrom ✅ |
| `G=`, `L=` | Hintergrundentfernung | Laut Tabelle für dieses Modell nicht unterstützt 📖 |

Sensorbreite aus `I`: 212 mm, 2504 Pixel bei 300 dpi. Letter (216 mm) ist damit breiter als der Sensor. ✅

**Das Gerät zieht immer den gesamten Einzug durch**, auch nach `R` und auch wenn es keine Daten sendet. Eine
Begrenzung der Blattzahl gibt es nicht (`xferCount: NOXFERCOUNT` in Brothers Tabelle). ✅

## Bilddatenstrom

Datensätze, das erste Byte ist der Typ:

| Typ | Bedeutung |
|---|---|
| `00`-`3F` | wird von Brothers Parser als Fehler behandelt 📖 |
| `40`-`7F` | Bilddaten, siehe unten ✅ |
| `80` | alle Seiten fertig ✅ |
| `82` | Seitenende ✅ |
| `83` | abgebrochen durch `R` ✅ |
| `86` | abgebrochen, laut Treiber per Taste am Gerät 📖 |
| `87` | Dokumentecken 📖 |
| `88` | Bildgröße (`u32` Breite, `u32` Höhe) 📖 |
| `C2` | kein Papier ✅ |
| `C3` | Papierstau ✅ |
| `C5` | Am Display steht eine Meldung an (z. B. nach einem Stau). `I` antwortet dann erst nach etwa 30 s, mit `C5` als Ergebnisbyte. Bestätigen am Gerät löst den Zustand ✅ |
| `EA` | Doppeleinzug. Am Gerät gesehen (Duplex, mitten im 3. Blatt) ✅. Bedeutung aus Brothers Tabelle: `ConvertDeviceErrorToBSRSLT` macht daraus `0x50000093`, `CSdkError::GetErrorInformation` daraus `TWCC_PAPERDOUBLEFEED` 📖 |

Kopf von Bilddaten und `82`: `Typ`, `u16 7`, `u16 Seite`, `u8 0x84`, `u32 Zeilen`. Bei Bilddaten folgt
`u16 Länge` und die Daten. Alles little endian. ✅

- **`Zeilen`** zählt bei JPEG die bisher gelesenen Zeilen. Der letzte Wert ist die echte Blattlänge (z. B. 3490
  bei angeforderten 3508). Bei Zeilendaten ist das Feld 0. ✅
- **Seitennummern** laufen durch: im Duplex 1, 2, 3, 4, wobei gerade Nummern Rückseiten sind. Die Blöcke von
  Vorder- und Rückseite sind verschachtelt, und die Rückseite wird oft zuerst fertig. Der Host muss sortieren. ✅
- Das Byte `0x84` änderte sich nie, auch nicht bei Rückseiten. Der Treiber prüft zwar auf `0x85`, wofür das
  steht, ist unklar. ❓
- Rückseiten stehen aufrecht und sind nicht gespiegelt. ✅

### Typbyte der Bilddaten

- Bit 5 (`0x20`) gesetzt: JPEG, Typ `0x64`. Die Blöcke einer Seite ergeben aneinandergehängt eine JFIF-Datei. ✅
- Sonst Zeilendaten: Bits 0-1 = `2` bedeutet PackBits, sonst unkomprimiert. Bits 2-4 geben die Ebene an. ✅

| Typ | Inhalt |
|---|---|
| `42` | Graustufen (2480 Bytes pro Zeile, weiß = 255) oder S/W (1 Bit pro Pixel, 1 = schwarz), PackBits ✅ |
| `44`, `48`, `4C` | Farbe als **YCbCr** in der Reihenfolge Cr, Y, Cb, je eine Zeile ✅ |

Die Reihenfolge Cr, Y, Cb ist über echte Handschrift in blauem Stift bestätigt. Weißes Papier ergibt `80/FF/80`.

### Seitenende

- JPEG hat immer die angeforderte Höhe: Unterhalb des Blattes füllt das Gerät mit Grau (128) auf. Die echte Höhe
  steht im letzten `Zeilen`-Wert. Wird die Höhe im SOF-Marker darauf gesenkt, verschwindet das Band ohne
  Neukodierung, ImageIO liest das korrekt. ✅
- Zeilendaten enden am echten Blattende, die Seite ist dann kürzer als angefordert. ✅

## Vom Treiber gemeldete Fähigkeiten

Ausgelesen, indem Brothers Bibliothek unter Rosetta gegen das echte Gerät lief:

- Optisch 600×600 dpi, ADF einfach und beidseitig, zwei CIS-Sensoren, kein Flachbett, kein Kartenschacht
- Farbmodi: S/W, Fehlerdiffusion, Graustufen, 24-Bit-Farbe
- Dokumentgröße 51×70 mm bis 215,9×355,6 mm, Langpapier einseitig bis 863 mm
- Unterstützt: `deskew`, `detectEndOfPage`, `reduceNoise`, `edgeFill` (weiß, schwarz), `blankRemoval` (Stufe 0-10,
  Standard 5), `multifeedDetect`, Scan-Tasten (Bild, OCR, E-Mail, Datei)
- Nicht unterstützt: `autoRotate`, `rotateImage`, Hintergrundentfernung, Trägerblatt, Plastikkarte, 2-in-1, Barcode

## Noch nicht geprüft

- `AUTO_SIZE_SCAN` und die Datensätze `87`, `88`
- Tatsächliche Wirkung von `SKEW_ADJUST` und der Doppeleinzugserkennung
- Scan-Tasten am Gerät (Interrupt-Endpoint `86`)
- Fehlercode für offene Abdeckung
- Langpapier
