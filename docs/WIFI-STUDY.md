# Study: scanning over Wi-Fi

Goal: scan from an iX500 or iX1300 over Wi-Fi, with no vendor software,
in the sandboxed App Store build.

**Verdict: it can be done.** The Wi-Fi protocol is no longer
undocumented. Since early 2026 several independent projects have written it
up, most under MIT or Apache licences, and between them they cover both
models Cendatur supports. The one-time setup can go over USB, through the
same diagnostic channel the driver already uses, so ScanSnap Home is never
needed.

The cost is a second driver, not a second transport under the first one.
Over Wi-Fi the scanner refuses the USB command set and sends finished JPEG
pages instead of raw rows.

Research done 2026-12-21. No Wi-Fi traffic has been sent from Cendatur yet;
everything below comes from other people's write-ups and is unconfirmed on
our own scanners.

## What was built

The driver, the Mac app's use of it and an iPhone and iPad app followed the
same day, and then met a real iX500: it admitted Cendatur on its factory
password alone and scanned a sheet, both sides. Where they differ from the
plan below:

- **No step needs USB.** The plan had each scanner set up over USB first, but
  an iX500 admits a client on its password alone, which leaves its host table
  untouched, and an iX1300 tells anyone its registered host ID, which can be
  used without evicting its owner. PROTOCOL.md §8.5 has the details.
- **Joining a network** (phase 2) is built for the Mac, without registering a
  host ID. WPS still does it with no computer. PROTOCOL.md §8.11 says what has
  been confirmed.
- **Pages aren't turned.** Sources disagree on which way up the iX500 sends
  them, and Auto-rotate settles it either way.

The open questions below are still open unless PROTOCOL.md §8 marks them
[confirmed].

## Sources

| Project | Licence | Models | Good for |
|---|---|---|---|
| [zer0pwned/ix1300-wifi](https://github.com/zer0pwned/ix1300-wifi/blob/main/PROTOCOL.md) | MIT | iX1300 | The best write-up. Every item is marked tested or not (firmware 0J00), including the USB setup |
| [elte0/scansnack](https://github.com/elte0/scansnack/blob/main/docs/protocol-ix500.md) | MIT | iX500, iX1500 | The iX500 as ScanSnap Home speaks to it; tested on firmware 0U00 and 0M00 |
| [mzyy94/AirScap](https://github.com/mzyy94/AirScap/blob/master/protocol.en.md) | MIT | iX500 | The first full write-up (February 2026), from the old ScanSnap Connect mobile app |
| [thomergil/open-scansnap](https://github.com/thomergil/open-scansnap/blob/main/AGENTS.md) | MIT | iX500 | Which USB commands Wi-Fi refuses; host ID registration over USB; a Mac app |
| [jollyjinx/scannerserver](https://github.com/jollyjinx/scannerserver/blob/main/docs/protocol.md) | MIT | iX500 | Swift. Hard-won notes on keeping the Scan button armed |
| [Ariazonaa/lectoscan](https://github.com/Ariazonaa/lectoscan/blob/main/docs/scanners-scansnap-wifi.md) | MIT or Apache | all | A survey comparing every model's dialect, with licences |
| [P4suta/scansnap-vens](https://github.com/P4suta/scansnap-vens) | MIT or Apache | iX1300 | Rust bridge to eSCL |
| [holgerkrupp/Scan](https://github.com/holgerkrupp/Scan), [ryanhunt/scansnipswift](https://github.com/ryanhunt/scansnipswift) | MIT | several | Swift code for the same protocol |
| bramheerink/scansnap, appositeit/panelbeater, mxovd/sane-backends-scansnap | GPL | iX500, iX1500, iX1300 | Facts only, no code |

Some of these facts came from static analysis of ScanSnap Home (scansnack
and open-scansnap say so); the rest from packet captures. Facts aren't
copyrightable, and MIT would even allow taking code with a notice. Still,
I'd keep the method of CLEANROOM-STUDY.md: write the spec, confirm each
item by capture on our own scanners, then implement.

## How the protocol works

Everything is big-endian, unencrypted, and framed with the magic `VENS`.

| Port | Side | Protocol | Use |
|---|---|---|---|
| 52217 | scanner | UDP | Discovery and keep-alive |
| 53219 | scanner | TCP | Reserve and release the scanner |
| 53218 | scanner | TCP | SCSI commands in a VENS frame |
| trigger port | Mac | UDP | Scan button and power events. The Mac names the port in its reservation; 55265 by default |
| 53220 | Mac | UDP | "Scanner powered on" broadcast |

**Reservation.** Before anything else the Mac reserves the scanner on
53219. The reservation carries a host ID, the trigger port, the time and an
encoded password: for each character `"%03d" % (ord(K[i]) + ord(c) + 11)`
with `K = "pFusCANsNapFiPfu"`. On the iX500 the default password is the last
four digits of the serial number, which the scanner announces in discovery.
The iX1300 has no password unless one was set. Replies: 0 accepted, −2/−3
password wrong, −4 busy with another host (or plugged in over USB), −6/−7
host ID unknown.

**Keep-alive.** A reservation lapses after about 40 s on the iX500 unless a
keep-alive goes to UDP 52217 at least every 10 s. The iX1300 wants one every
15 s. Only one host can hold the scanner at a time.

**SCSI tunnel.** Port 53218 carries CDBs much as the USB framing does. But
the firmware refuses the commands our USB driver is built on: TEST UNIT
READY, SET WINDOW, SCAN, OBJECT POSITION, SEND, MODE SELECT/SENSE, the
diagnostics and `F1` all fail with sense key 5, ASC 0x20. What it accepts is
INQUIRY, REQUEST SENSE, `C2`, READ and a set of vendor job commands.

**A scan job.**

| Step | CDB | What it does |
|---|---|---|
| Clear | `D8` | Cancel any pending read |
| Pre-read | `E9` + 32 bytes | Resolution, window width and length |
| Parameters | `D4` + 80 bytes | Duplex, double-feed, colour, JPEG quality, paper size |
| Start | `D5 00 00 00 08 08` | Start the job |
| Each sheet | `E0` | Feed the next sheet; sense 3/80/03 means the feeder is empty |
| | READ window `00`, then `80` | One JPEG per side |
| | READ type `80` | The side's real pixel size |
| End | `D6` | End the job |

**Images.** Each side arrives as one baseline colour JPEG, usually in a
single read at 300 dpi. The iX500 sends colour only. The iX1300 has a gray
code, but only colour is tested. Either way grayscale and black and white
can be made on the host, as Cendatur already does over USB.
The iX500's pages arrive turned 180°. The iX1300's are padded to the full
window length (about 895 mm), and the pixel-size read gives the real
height. 150, 200, 300 and 600 dpi are encoded, but only 300 dpi is widely
tested.

**Scan button.** The scanner sends a 48-byte notice to the trigger port,
three times. It only goes to the host holding the reservation, so to watch
the button the Mac has to hold the scanner while idle. On one iX500,
open-scansnap saw no notice at all, only a one-poll pulse in `C2`; a driver
should listen for both.

## Setup without ScanSnap Home

A scanner needs two things before it will talk over Wi-Fi: the network's
name and key, and this Mac's host ID in its table. Both are written over USB
with SEND DIAGNOSTIC and RECEIVE DIAGNOSTIC, the ASCII command channel the
driver already uses for `GET DEVICE ID` and `SET PRE READMODE`.

- `SETUP NET START`, then `SETUP NET CMD` with ope `0x1006` (SSID, WPA2,
  encoded key) and ope `0x1106` (boot as a Wi-Fi client, not its own access
  point), then poll ope `0x0007` until it reports an IP address, then
  `SETUP NET END`. The scanner can also list the networks it sees, so the
  app doesn't need CoreWLAN or location access.
- `CLR HOSTID ADATA`, then `REG HOSTID DATA ` with an 8-byte ID of our own
  and 8 zero bytes.

One change to the driver: `ScannerCommands.sendDiagnostic` and
`readDiagnostic` put the length in one byte. The network message is 284
bytes and the saved-networks reply is nearly 4 KB, so both need the 16-bit
length in CDB bytes 3–4.

On the iX1300 all of this is tested on hardware. On the iX500 reading the
host table is tested, but joining a network and registering a host ID are
not, and its network key may use a different encoding. The iX500 can also
join a network by WPS, which needs no app.

**Registering evicts every other computer.** The scanner keeps one host ID,
so ScanSnap Home on another Mac loses the scanner, and takes it back the
next time it connects. The setup sheet must say so.

Several projects skip registration and reuse the host ID ScanSnap Home left
in the table (discovery offset 124, or `C2` bytes 0x20–0x27 on the iX1300).
That only works where ScanSnap Home was used once, and it borrows another
computer's identity. I'd keep it as a fallback at most.

## What it means for Cendatur

**What carries over.** `ScannerLink` (`send(cdb:dataOut:dataIn:)` returning
status and data) is the shape of the Wi-Fi tunnel too, so a `VENSLink` can
implement it. CDB building, REQUEST SENSE handling and the sense verdicts
are reused. `ScannerLink` returns `USBTransport.CommandStatus` today; that
type would move out to a neutral name.

**What doesn't.** The job sequence in `NativeScanner` (`prepare`,
`readSheet`, MODE SELECT pages, SET WINDOW) is USB-only. A separate
`WiFiScanner` actor with the same surface (`open`, `close`, `scanBatch`
emitting `BatchEvent`, button state) is the clean split.

**The engine.** `ScannerEngine` calls `NativeScanner.shared` directly in
five places: detection, scanning, cancel, the button watch and close. These
move behind a small backend protocol. Rule: USB when the scanner is plugged
in, Wi-Fi otherwise. A scanner on USB answers −4 over Wi-Fi anyway.

**Presence.** `USBWatcher` gives presence today. Over Wi-Fi it comes from
discovery replies, the power-on broadcast on 53220, and keep-alives that go
unanswered.

**Button.** The USB watch polls `C2` every second. Over Wi-Fi the notice
arrives on a UDP socket, and the reservation is held while idle. That blocks
other computers from the scanner, so it belongs behind the existing
hardware-button setting. Use an ephemeral trigger port rather than 55265,
which ScanSnap Home may already hold.

**Images.** Decode the JPEG to a `CGImage` and send `pageComplete`. Turn
the iX500's pages 180°, crop the iX1300's padding to the reported height,
and skip the inversion the USB path needs. Cropping, straightening,
orientation, blank-page removal and the Contrast setting all apply as they
are.

**What gets worse.**

- *No live preview.* Each side arrives whole, so pages no longer appear
  while the paper moves. AirScap describes 256 KB reads that block until
  data is ready. If those return data before the side is finished,
  `CGImageSourceCreateIncremental` could bring the preview back. Unknown.
- *Two lossy passes.* The scanner compresses to JPEG and Cendatur
  compresses again for the PDF. Ask for the scanner's highest JPEG quality,
  and compare the same sheet scanned over USB and over Wi-Fi.
- *Speed.* The iX500's Wi-Fi is 2.4 GHz 802.11n only. A 300 dpi A4 side is
  about 1.2 MB, so this should be fine, but measure it.

**Sandbox.** Add `com.apple.security.network.client` and
`com.apple.security.network.server` (to bind the trigger port and 53220),
plus `NSLocalNetworkUsageDescription` for the Local Network prompt. The
multicast entitlement isn't needed on macOS
([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)).
Keep a changed scanner password in the Keychain. The Wi-Fi key is used once
at setup and need not be stored.

**Diagnostics.** `TransferRecorder` should record Wi-Fi exchanges too.
Its reports become our captures, as they are for USB.

**Spec.** Add Wi-Fi sections to PROTOCOL.md with a new provenance mark,
**[third-party]**, for facts taken from the write-ups above. Promote each
to **[capture]** once seen on our own scanners.

## Open questions

Settle these by capture before building on them:

1. Does the iX500 accept `REG HOSTID` and ope `0x1006` over USB as the
   iX1300 does, and with which key encoding?
2. On the iX500, does the Scan button send a UDP notice, or only pulse
   `C2`? The sources disagree.
3. Can a READ return part of a JPEG before the side is finished?
4. Does 600 dpi work over Wi-Fi, and how slow is it?
5. scannerserver saw an iX500 end a transfer after 18 duplex sheets with
   paper still in the feeder; a new session picked up the rest. How often,
   and on the iX1300 too?
6. iX500 firmware 0M00 and 0U00 differ (interface version 4 against 6, some
   queries refused). Our users will have both.
7. Stopping mid-stack: `D8` then `D6` feeds the rest out unscanned on the
   iX1300. Is there a gentler cancel?

## Phases and effort

| Phase | Work | Estimate |
|---|---|---|
| 1 | Spec: Wi-Fi sections in PROTOCOL.md from the write-ups; VENS discovery and reservation in DriverProbe; record sessions with tcpdump | 1–2 days |
| 2 | USB setup in DriverProbe: network, boot mode, host ID; confirm on both models | 1–2 days |
| 3 | `VENSLink`, discovery, reservation, keep-alive, release | 2 days |
| 4 | `WiFiScanner`: `E9`/`D4`, the `E0` loop, JPEG reads, pixel size, rotation and padding, transfer batches | 3–4 days, bound by hardware iteration |
| 5 | Engine: backend protocol, USB first, presence, button over UDP, entitlements, Local Network prompt, setup sheet in Settings | 2–3 days |
| 6 | Same sheet over USB and Wi-Fi compared; Wi-Fi in the diagnostics report; README | 1 day |

Realistic total: **two to three weeks part-time**, about what the USB driver
took. Start with the iX1300: its whole path, from USB setup to scan, is
tested in one write-up. The iX500's scanning is the better trodden, but its
USB setup is not.

The README's line that Cendatur doesn't speak Wi-Fi because the protocol
was never documented should change either way. The second half is no longer
true.
