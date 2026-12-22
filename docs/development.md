# Working on Cendatur

Notes for building Cendatur and finding your way around it. The app's own
page, for people who use it, is the [README](../README.md).

The supported scanners (the ScanSnap iX500, USB `0x04C5:0x132B`, and
iX1300, `0x04C5:0x162C`) don't speak TWAIN or Apple's
Image Capture protocol, so Cendatur talks to them **directly over USB** with
its own driver: SCSI-2 scanner commands in the device's USB framing, spoken
through IOUSBLib. There are **no third-party components** — no SANE, no
libusb, no vendor software to install. The protocol was derived from USB
captures of the iX500 itself; see [PROTOCOL.md](PROTOCOL.md)
for the specification and [CLEANROOM-STUDY.md](CLEANROOM-STUDY.md)
for how and why it was written.

Over **Wi-Fi** the same scanners speak another protocol, with a driver of
its own in `Sources/WiFi/`, written from other projects' published notes
([PROTOCOL.md](PROTOCOL.md) §8, [WIFI-STUDY.md](WIFI-STUDY.md)). The Mac app
uses it while nothing is plugged in; the iPhone and iPad app uses nothing
else. **It has had one short session with a real iX500 and none with an
iX1300**; the rest is tested against the simulated scanner described under
[Test hooks](#test-hooks).

## Building

```bash
make              # build the app (Release); prints the product path
make test         # unit tests
make ios          # build the iPhone and iPad app for the simulator
make probe        # headless driver check against the scanner (quit Cendatur first)
make screenshots  # retake the README's screenshots (see below)
```

Xcode is the only build system, and there is nothing to build first:
**a fresh checkout is just open the project and ⌘R.** No vendored
libraries, no dependency scripts, no package manager. The app lives only
where Xcode puts it (DerivedData; `make` prints the product path, or use
Product ▸ Show Build Folder). Requires Xcode 27+ and macOS 27.

The bundle identifier is still `com.twarge.snapscan`, from before the app
was renamed; the App Store record and the release workflow use it.

The Mac app and the iPhone and iPad app are one target and one scheme,
`Cendatur`: pick My Mac, a device or a simulator to run on. They share a bundle
identifier, so that they can be one App Store record, and an iCloud container
and settings. Files for one platform only are marked so in the target's Build
Phases, and each platform has its own Info.plist and entitlements. From the
command line always give a `-destination`, since the scheme no longer implies
the Mac. The unit tests run on the Mac. The release workflow builds only the
Mac app so far.

The app is **sandboxed** (USB device and network entitlements for the scanner,
user-selected file access for the scans folder — choosing a folder in
Settings stores a security-scoped bookmark — an iCloud container for the
default scans folder, iCloud's key-value store for settings, and an app group shared with the widget extension).
iCloud entitlements need a provisioning profile, so the first build with a
development team has to be allowed to update provisioning (Xcode does this
itself; from the command line, `xcodebuild -allowProvisioningUpdates`).
Ad-hoc builds — CI, or a checkout without a team — use
`Support/Cendatur-AdHoc.entitlements` instead (`APP_ENTITLEMENTS=…`),
which leaves iCloud and the app group out; such a build saves to
Downloads and its widget stays empty. It builds in the Swift 6
language mode with main-actor default isolation, tests with Swift Testing,
and uses the async Swift Vision API.

## How the pieces fit

- `Sources/Cendatur/USBTransport.swift` — the USB layer: finds the
  scanner, claims its interface, and speaks the 31-byte command / data /
  13-byte status framing. Built on IOUSBLib because IOUSBHost's user
  client cannot be opened inside the App Sandbox.
- `Sources/Cendatur/ScannerCommands.swift` — SCSI command builders and
  response parsers: window descriptors in 1/1200-inch units, mode pages,
  sense decoding, sensor bits.
- `Sources/Cendatur/NativeScanner.swift` — the scan pipeline: device
  setup, feed, streaming reads with live partial pages, duplex window
  alternation, and end-of-page handling.
- `Sources/Cendatur/ScannerLink.swift` — what the USB and Wi-Fi drivers have
  in common: a command and its answer, and the events of a batch.
- `Sources/WiFi/` — the Wi-Fi driver. `VENS.swift` builds and reads the
  messages, `Sockets.swift` carries them, and `WiFiDiscovery.swift` finds
  scanners: by broadcast, or by asking each address where iOS refuses one.
  `WiFiSession.swift` holds a reservation and the ways of being admitted,
  `WiFiJob.swift` what a scan sends and how its JPEGs become pages, and
  `WiFiScanner.swift` runs it all, with the same surface as `NativeScanner`.
  `ScannerEngine+WiFi.swift` and `WiFiSetupView.swift` are the app's side,
  shared by both apps. `NetworkSetup.swift` and `NetworkSetupView.swift`, on
  the Mac only, put a scanner on a network over USB.
- `Sources/CendaturMobile/` — the iPhone and iPad app: its own views over the
  Mac's `ScannerEngine`, and a `ScanLibrary` that lists the scans folders.
  It keeps pages as JPEGs and processes two at a time, to stay within a
  phone's memory.
- `Sources/Cendatur/ScannerDiagnostics.swift` and `DiagnosticsView.swift`
  — Help ▸ Scanner Diagnostics (also in Settings): a guided run that
  records every USB exchange with the attached scanner (identity, mode
  pages read back, the Scan button and paper sensors, each setup step on
  its own, a test scan that goes on past refused steps) and saves a
  plain-text report into the scans folder. Image transfers are kept to
  their first 16 bytes; the test page is added only if the person running
  it asks. `make probe` prints the same report from the command line.
- `Sources/Cendatur/ScannerEngine.swift` — app-facing state machine:
  document lifecycle, direct-save, post-processing, and the hardware-button
  watch (reading the Scan-button sensor over the open USB connection).
  Straightening runs
  per page, concurrently, starting the moment each page lands (spinner on
  the page's cell); the scanner frees as soon as the batch ends, so the
  next scan can start while the previous document is still processing —
  such documents appear as spinner rows in the sidebar until their final
  PDF is written.
- `Sources/Cendatur/BlankPageDetector.swift` — blank-page detection at
  150 dpi: ink is what falls well below the brightest paper within half a
  millimetre, in each pixel's darkest channel (so colour ink counts and
  tinted paper doesn't); marks are grouped, and specks, long hairlines
  (folds, sensor streaks) and column-aligned dashes (a streak from dust
  that touches the sensor intermittently) are discounted. It runs first in
  each page's processing, so a blank page skips the Vision passes.
- `Sources/Cendatur/OrientationDetector.swift` — auto-rotate and deskew.
  Accurate OCR reads text at any rotation but keeps its observation quads
  in the *given* coordinate space, so the circular mean of the text lines'
  topLeft→topRight vectors encodes the page's rotation directly — rounding
  it to the nearest 90° gives the correction in one pass. (An older
  two-step fast/accurate scheme is gone: fast recognition no longer sees
  enough text to vote.) Rotation itself is an exact per-pixel permutation
  (rasterizing a 90° rotation through CGContext corrupts edge pixels).
  "Straighten pages" deskews in-app from the median tilt of Vision's
  text-line quads, gated on evidence (≥4 wide lines, consistent angles,
  0.25–6°) — sparse pages are deliberately left alone. (A backend-side
  deskew was tried and abandoned: its estimator tilts straight-but-sparse
  pages.)
- `Sources/Cendatur/ContentView.swift` and its `ContentView+Sidebar`,
  `+Detail` and `+Toolbar` extensions — the main window, one file per
  region; `CompressionRow.swift`, `PageReordering.swift` and
  `PageGridKeys.swift` hold the page grid's helpers.
- `Sources/CendaturWidgets/` — the widget extension (Recent Scans widget,
  Scan control); `Sources/Shared/WidgetShared.swift` is compiled into both
  it and the app.
- `Support/Localizable.xcstrings` — the String Catalog. English only so
  far; Xcode keeps it in step with the source on each build.
- `Sources/Cendatur/Intents.swift` — the Shortcuts/Spotlight/Siri surface:
  a scan action returning the PDF, a latest-scan action, and an entity
  query over the library. The parameter enums' `AppEnum` conformances live
  in `Models.swift`, since `AppEnum` implies `Sendable` and that has to be
  declared alongside the type.
- `Sources/Cendatur/TextLayer.swift` — recognizes a page's words and draws
  them into the PDF in text rendering mode 3: searchable and selectable,
  never painted. Coordinates are normalized, so they follow the image
  rather than the sheet when a page is size-snapped.
- `Sources/Cendatur/NameSuggester.swift` — reads the first pages with
  Vision and asks the on-device model for a filename; falls back to the
  page's heading where there's no model.
- `Sources/Cendatur/FrameImage.swift` — builds CGImages from raw scanner
  frames (including partial pages mid-scan).
- `Sources/Cendatur/PDFBuilder.swift` — assembles pages into a PDF at true
  physical size (pixels ÷ dpi × 72 points), centering size-snapped pages,
  optionally re-encoding each page as JPEG so the PDF carries the
  compressed stream directly (`/DCTDecode`) instead of raw pixels.
- `Sources/Cendatur/ScreenshotMode.swift` — the launch arguments
  `scripts/screenshots.sh` uses, among them a fake scanner that makes
  documents from sample pages. Nothing changes without
  `-ScreenshotMode YES`.
- `scripts/make-icon.swift` — the app icon's source: writes
  `Support/AppIcon.icon`, the layered Icon Composer bundle Xcode compiles
  into the app. Only run when the design changes.

## How it behaves, and why

The detail behind the README's summary.

**Using it.** Connect the scanner via USB and open the feeder flap (that
powers it on). Launch Cendatur (copy it to /Applications if you like — the
bundle is self-contained). Load paper, then press **Scan** in the app — or the
**hardware Scan button on the scanner itself** (Cendatur polls it about once
a second while idle). Pages are auto-rotated upright, assembled into a PDF
at true physical size, and saved directly into your scans folder. No save
dialog. By default that folder is **Cendatur in iCloud Drive**, so scans
reach your other devices; without iCloud it is `~/Downloads`. Installs that
predate the iCloud default keep saving where they did — Settings ▸ Saving
has a **Use iCloud Drive** button to switch.

**The sidebar** lists the scans this app has made (tracked by file
bookmarks, so a scan moved or renamed in Finder keeps its place; entries
whose file is gone are dropped). Select one to preview it; click a selected
row again (pause, Finder-style) to rename it inline; right-click to reveal
in Finder. Drag a scan into Finder to **move** it there (hold Option to copy
instead).

**The page grid**: pinch to zoom the thumbnails, click to select pages
(⌘-click for multiple), and press delete to remove them. Drag pages to
reorder them — the selection moves together, and a bar shows which side
of the page under the pointer they'll land on — or use Edit ▸ Move Pages
Earlier/Later (⌥⌘← / ⌥⌘→) and the page's Move to Start/End. Edit ▸
Rotate Left/Right (⌘L / ⇧⌘L, or the page's menu) turns the selected
pages a quarter turn; a turned page is read again for its searchable text,
since the old lines would run sideways. Moves, turns and deletions can be
undone. The toolbar shows live scanner presence — driven by IOKit USB
events, so it flips the moment the scanner is plugged in or its flap opens
— and the Scan button enables accordingly.

**The Compression row**, under the document's name, picks how the PDF is
stored — the same setting as in Settings — and shows what the file will
weigh at it. Changing it rewrites the open PDF. The estimate comes from
encoding each page the way the PDF stores it, in the background as pages
finish, so it lands within about half a percent of the saved file;
hovering over it compares all four levels.

**Combining scans**: with "Combine scans into one document" on (the
default), scanning again appends pages to the current PDF — run several
batches through the feeder, then press **Done** to finalize; the next scan
starts a new PDF. With it off, every batch becomes its own PDF. Selecting a
previous scan in the sidebar also finalizes the active one — looking away
commits it.

**The name field** sits above the pages: when a new scan starts it is
focused with the proposed name selected, so just typing and pressing return
renames the PDF.

**Suggested names** (Saving ▸ Suggest a name from the document): the first
two pages are read with Vision and summarized into a filename by Apple's
on-device language model — "Riverside Water Authority Quarterly Statement
2025-04-08" rather than "Scan 2025-04-09 at 11.02.55". It runs entirely on
this Mac; nothing is uploaded. Macs without Apple Intelligence fall back to
picking the page's heading, and a name you type yourself is never replaced.

**Auto paper size** (Paper ▸ Auto): scans full-width with hardware length
detection, crops to the detected paper, and snaps to a standard size
(Letter, A4, Legal, A5, photo sizes, …) when within ~5 mm per axis —
receipts and other odd sizes keep their exact measured dimensions. Snapped
pages are centered on the standard-size PDF page; the page cell shows what
was decided. With a fixed paper size, Cleanup ▸ Crop to sheet crops each
page to the sheet the same way, without snapping, for paper smaller than
the size chosen. The sheet is found against the scanner's light gray
backing, side by side: a side is cut only where it shows plain backing, and
only when two sides agree on it, so a page that reaches the edges is never
trimmed.

**Searchable scans** (Saving ▸ Make scans searchable): every page is read
with Vision and its words are written into the PDF as an invisible text
layer over the image. ⌘F finds them in Preview, text can be selected and
copied, and Spotlight indexes the contents — macOS's own PDF importer reads
embedded text, so there's no importer here. The recognition rides along with
the straightening pass that already runs per page.

**Blank pages** (Cleanup ▸ Skip blank pages, on by default) are left out of
the PDF — chiefly the empty backs of a duplex scan. A page counts as blank
when nothing on it is both sharp and well darker than the paper, so
show-through from the other side, paper texture, dust, the sheet's edge
shadow, and the streak a speck on the sensor draws don't count, while a
word or two, faint pencil or a highlighter stroke does. Blank pages show
dimmed with a "Blank" tag while the batch scans and are taken out when it
finishes; the bottom bar counts them, and **Put Back** returns them to where
they were scanned. A document that's blank throughout is kept as it is —
that's paper fed face down.

**Compression** (Saving ▸ Compression) trades file size against fidelity.
A 300 dpi colour page costs about 12 MB stored losslessly, so a ten-page
duplex batch runs past 100 MB; the lossy levels store each page as JPEG
inside the PDF — roughly 2.5 MB a page on Light, 1 MB on Medium (the
default), 0.5 MB on Maximum. Black & white scans are 1 bit a pixel and are
always stored losslessly, whatever the setting: JPEG would enlarge them and
blur the edges they exist to keep sharp.

**Color** (Color, Grayscale, Black & White): the scanner only ever sends
colour, so the other two are made on the Mac, as the last step of each
page's processing — after it has been straightened and read, which both do
better in colour. Black & white judges each pixel against the paper around
it rather than one level for the whole page, so a shadow along a fold or a
tinted form box goes white while the print on it stays black. It's meant for
documents: photographs come out as hard-edged shapes.

**Contrast** (Cleanup ▸ Contrast: None, Mild, Strong; Mild by default)
stretches a colour or grayscale page's tones, since paper scans as light gray
and print as dark gray. Each page is measured for its own paper level, so
off-white and tinted stock are handled like white. Mild puts white just under
that level — the sheet and the shadows along its folds go white, print goes
toward black. Strong puts it lower, which also clears most of the
show-through from the other side, along with anything else that pale: faint
pencil, a highlighter stroke, a light stamp. A page with no paper to measure
— a photograph that fills the sheet — is left as it is, and Black & White
ignores the setting.

**Sides**: both sides, the front, or the back. The back alone is scanned in
the same single pass as duplex, with the fronts dropped.

**Where the settings are**: the ones that change from one stack of paper to
the next are in the window's toolbar: paper size, sides, color, resolution,
and toggles for cropping to the sheet, skipping blank pages and combining
scans into one PDF. They're fixed while a scan runs. Everything lives in
Cendatur ▸ Settings (⌘,) as well: sides, color mode, 150–600 dpi, paper
size, deskew, crop to sheet, blank-page skip, auto-rotate, contrast, the
scans folder, compression, searchable text, suggested names, the hardware
button toggle, menu-bar-only mode, and start-at-login.

**Menus and keys**: File carries the scanning verbs — Scan ⌘R, Done ⌘↩,
Discard Scan ⌘⌫, Reveal in Finder ⇧⌘R, Share, and Open Scans Folder ⇧⌘O.
Edit adds Delete Pages ⌫, Select All Pages ⇧⌘A and Rename. View resizes the
page thumbnails with ⌘+ and ⌘−, which pinch-to-zoom previously did alone.
Help opens the Cendatur page on twarge.com, and Scanner Diagnostics. The
items route through the focused window, so a menu command and the matching
button do the same thing — Done commits whatever name is typed in the
field, either way.

A menu shortcut is matched before the key window sees the event, so a bare
Delete or Return there would swallow those keys while a name is being
typed. Rename therefore carries no shortcut (the sidebar has its
click-pause-click). Delete Pages does take ⌫, because the page grid can't
catch it itself — SwiftUI drops the grid's focus as soon as a click on a
page lands — and the window disables it whenever a text field has the keys.
The window listens for ⌦ and ⎋ itself.

**Undo** (⌘Z) reverses the destructive actions: deleting pages puts them
back where they were, discarding a scan reinstates it and takes the PDF out
of the Trash, and a rename or a Move to Trash is moved back. It registers
with the window's undo manager, so a focused text field keeps its own undo
while typing.

**Shortcuts, Spotlight and Siri**: *Scan a Document* runs a scan and hands
back the finished PDF, so a shortcut can go straight on to mail or file it;
its sides, colour mode, resolution and name are all optional and fall back
to the settings in the app. *Get Latest Scan* returns the newest PDF without
touching the scanner, and saved scans are available as entities to pick from
in the Shortcuts editor. Both open the app when run — the driver talks to
the scanner from inside this process, so there's no daemon to hand the work
to. An intent waits for straightening, the text layer and the final save
before returning, since the paper stops moving well before the PDF is done.

**Widgets and Control Center**: the *Recent Scans* desktop widget lists
the latest scans — click one to open it — with a Scan button in its medium
and large sizes. A *Scan* control can be added to Control Center or the
menu bar. Neither is there until you add it. Both hand the work to the app,
which is the only process that can reach the scanner: the widget by
`cendatur://` links, the control by an intent that opens the app. The widget
reads a short list of recent scans the app leaves in a container the two
share.

**Menu bar mode** hides the Dock icon and puts a scanner icon in the menu
bar. Its panel is the whole app in that mode, so besides status and a Scan
button it carries Recent Scans (the last five, each opening or revealing),
sides and colour pickers, and Scan To for the destination folder. Scans
started with the scanner's hardware button pop up a floating preview near
the menu bar with the latest page and — in combine mode — a Done button.
Start-at-login uses the system login items (the app should live in
/Applications for that).

**Settings on other devices**: `SettingsSync.swift` keeps the settings about
scanning, and the Wi-Fi scanner, in iCloud's key-value store, an entry for
each. A device writes what its user changes, and never its untouched defaults,
so a new one takes on the others' settings. Folders, the menu bar and login
item, and both Scan button settings stay with the device: were the Wi-Fi one
shared, every device would try to hold the scanner. What arrives during a scan
waits for its end, and a shortcut's own settings aren't passed on. Forgetting
the scanner forgets it everywhere. A password typed in for one goes through
iCloud Keychain. Unit tests and ad-hoc builds sync nothing.

**Putting a scanner on Wi-Fi**: with it plugged in, Settings ▸ Wi-Fi Scanner ▸
Put the Scanner on Wi-Fi lists the networks it sees and joins one, then makes
it the Wi-Fi scanner. The password goes to the scanner and isn't kept. A wrong
one puts the scanner back on its previous network.

**Wi-Fi**: Settings ▸ Wi-Fi Scanner looks for scanners on the network, or
takes an address. An iX500 lets Cendatur in with its password, which out of
the box is the last four digits of its serial number and is read from the
scanner's name; only a changed one is asked for, and kept in the Keychain. An
iX1300 is reserved with the host ID it already holds, so a computer set up
with it stays set up. One that holds none is tried without, and only then,
after asking, given one. USB goes first whenever a scanner is plugged in.
Starting a scan with the Scan button is a setting of its own over Wi-Fi, off
by default: the scanner tells only whoever has it reserved, so nobody else
can use it meanwhile. The iOS app lets go when it leaves the screen.

## Limitations

- On a real iX500, Wi-Fi has scanned one sheet, both sides, at 300 dpi, and
  one side of a sheet started with the Scan button. Still to check there:
  stacks, other resolutions, the button from within the app, and which
  way up pages arrive (that sheet came upside down, but how it was loaded
  wasn't noted; Auto-rotate settles it either way). On an iX1300, everything:
  first that one without a host ID admits a client, and that registering works.
- Syncing settings has been tested against a stand-in for iCloud, not yet
  between two devices.
- Joining a network has been tried on the iX500 only with the network it was
  already on. A typed password, a wrong one and an open network are untested.
- Over Wi-Fi there is no preview while a page feeds, 400 dpi is scanned at
  600 and scaled down, and Auto finds sheets up to 373 mm on the iX500.
- Networks that want a user name, or WPA3 only, can't be joined, and the
  iPhone and iPad app can't put a scanner on a network: that takes a Mac and a
  cable, or the scanner's WPS button.
- Diagnostics reports cover USB only; `DriverProbe --wifi --scan --trace`
  prints the Wi-Fi exchanges.
- One scanner: the app uses the first supported device it finds on USB,
  preferring the iX500 when several are attached.
- Only the iX500 (USB `0x04C5:0x132B`) and the iX1300 (`0x04C5:0x162C`)
  have been tested on real hardware. Any other scanner
  from the same vendor is now attempted on the assumption that the family
  shares this protocol: the app matches on vendor, then asks the device
  what it is, and drives it only if SCSI INQUIRY reports a scanner. An
  untested model is labelled as such next to its name — it may work
  completely, partly, or not at all. For such a model, Help ▸ Scanner
  Diagnostics makes the report its support would be written from.

## Test hooks

Environment variables for checking things by hand or from a script:
`CENDATUR_SUPPRESS_FIRST_RUN` skips the first-run folder prompt,
`CENDATUR_SHOW_ABOUT` opens the About panel, `CENDATUR_TEST_TOAST` shows
the hardware-scan preview, `CENDATUR_TEST_SCAN` starts a scan three seconds
after launch (paper loaded), and `CENDATUR_DRIVER_TRACE` traces the
driver's steps to standard error. `cendatur://scan` and `cendatur://open/<scan id>` are the
widget's links.

DriverProbe tries Wi-Fi without the app. `--network` shows, over USB, the
network a scanner is on and those it sees; `--rejoin` has it join the same one
again, and `--join NAME` another, asking for the password. `--wifi [address]` lists the
scanners that answer and changes nothing on them; adding `--scan` scans, with
`--duplex`, `--resolution`, `--paper`, `--password`, `--out` and `--trace`,
and `--button [seconds]` waits for the Scan button first.
`--simulate-wifi [iX500|iX1300]` is a scanner on this Mac: it answers at
127.0.0.1, feeds itself two sheets at a time, and Return presses its Scan
button. Type that address into either app's setup sheet (the iOS Simulator
shares the Mac's network). It is `SimulatedWiFiScanner`, which the unit tests
use too, and is written from PROTOCOL.md §8, so it shows that the driver
follows the spec and not that the spec is right.

## Screenshots

`scripts/screenshots.sh` (or `make screenshots`, which adds `--install`)
retakes the README's three screenshots, light and dark, into
`docs/screenshots/` as AVIF. It builds the app, makes a copy with its own
bundle identifier and container, and launches it with the launch arguments
`Sources/Cendatur/ScreenshotMode.swift` describes: a fake scanner turns the
sample pages in `scripts/screenshots/pages/` into documents with fixed names
and dates, and nothing touches USB or iCloud. The pages are made up, every
word and picture, by `scripts/screenshots/make-pages.swift`; they're
committed so a run doesn't depend on the Mac's fonts. The run takes the
screen for about a minute and needs Screen Recording permission for
whatever runs it. `scripts/screenshots/` holds the shared screenshot kit,
the same in every Twarge app; `kit.sh` explains the options.

## CI and releases

GitHub Actions builds and tests every push to `main` and every pull request
(`.github/workflows/ci.yml`, ad-hoc signed, app attached as a CI artifact),
and builds the iOS app.
Pushing a `vX.Y` tag — or running the App Store workflow manually — runs CI
first, then archives the app and uploads it to App Store Connect for
TestFlight and review (`.github/workflows/appstore.yml`). It checks first
that the version's train is still open (`scripts/check-appstore-version.swift`),
and sets the build number from the workflow run. The secrets are an App Store
Connect API key (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`), which drives
cloud-managed signing and provisioning, and an Apple Development
certificate (`BUILD_CERTIFICATE_BASE64`, `P12_PASSWORD`) for signing the
archive; the comments at the top of the workflow say where each comes from.

## Licence

Copyright © 2026 Tom Kornack.

Licensed under the Apache License, Version 2.0 — see [LICENSE](../LICENSE).
Distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
KIND. Cendatur bundles no third-party code.
