# Study: replacing SANE with an original, Apache-licensed scanner driver

This study records the original plan and the first four phases of replacing
sane-backends (GPL) and libusb (LGPL) with a Swift driver for the iX500.
Removing those dependencies let us license Cendatur under Apache-2.0,
ship through the Mac App Store and drop the vendored C build, xcframework
and embed phase.

The capture instructions below apply to the old GPL build. The current
driver uses IOUSBLib because the App Sandbox blocks access to IOUSBHost's
user client. See [development.md](development.md) for the current build.

## The legal ground rules

**What is not possible:** porting, translating, or adapting `fujitsu.c`
to Swift. A translation is a derivative work; it stays GPL no matter the
language. "Mining" the code in the sense of transcribing it is exactly
what copyright forbids.

**What is possible:** reimplementing the *protocol*. Copyright protects
expression, not facts, methods of operation, or interfaces (Sega v.
Accolade, Sony v. Connectix, Google v. Oracle). The wire protocol the
iX500 speaks is a fact about Fujitsu's hardware — one the SANE authors
themselves obtained by reverse engineering. An original implementation
of the same protocol, written from a factual specification, is lawful
and can be licensed Apache-2.0.

**Method — spec-then-implement:**

1. Write `PROTOCOL.md`: a purely factual specification — command codes,
   byte layouts, sequences, timing, quirks — with per-item provenance.
2. Implement from the spec alone, never from GPL source: no mirrored
   structure, names, or comments.
3. The gold standard is a two-person clean room (spec author ≠
   implementer). Solo, the discipline is: derive the spec **primarily
   from USB captures and public documents**, quarantine the GPL source
   during the implementation phase, and keep provenance notes. Residual
   risk is modest and mitigable; the GPL-derived *knowledge of which
   facts matter* is not itself infringement.

**Spec sources, in order of cleanliness:**

1. **USB captures.** The GPL build compiles libusb from source. A hook
   in that build can log every inbound and outbound bulk transfer,
   including the payload, while the app drives the scanner.
2. **Public standards and documents.** The core command set is the
   SCSI-2 scanner device class (INQUIRY, SET WINDOW, READ, OBJECT
   POSITION…), a published standard. Fujitsu/PFU has published command
   reference manuals for fi-series scanners covering their vendor
   extensions (GET HW STATUS, endorser, etc.); the iX500 deviates from
   fi-series in places, but the family resemblance is strong.
3. The SANE source, *only as a scoping map* (what exists, which quirks
   to probe for), feeding capture experiments — not feeding code.

## USB framing and scanner commands

- **Transport:** USB bulk pipes carrying SCSI CDBs in a thin Fujitsu
  wrapper: a 0x1F-byte command packet (first byte 0x43) containing the
  CDB, a data phase on the bulk pipes, and a 0x0D-byte status packet.
  Simpler than USB Mass Storage's BOT framing.
- **Core commands (SCSI-2 scanner class):** TEST UNIT READY (0x00),
  REQUEST SENSE (0x03), INQUIRY (0x12), MODE SELECT/SENSE (0x15/0x1A),
  SCAN (0x1B), SET/GET WINDOW (0x24/0x25), READ (0x28), SEND (0x2A),
  OBJECT POSITION (0x31).
- **Vendor commands:** SET SUBWINDOW (0xC0), ENDORSER (0xC1), GET
  HARDWARE STATUS (0xC2 — the Scan button and paper sensors we poll),
  SCANNER CONTROL (0xF1), READ/SEND DIAGNOSTIC (0x1C/0x1D).
- **iX500-specific quirks (small, explicit, must be in the spec):**
  - Scans **color only** natively; grayscale and lineart are synthesized
    in software (we already own that image machinery).
  - Requires a JPEG quantization table download at setup (via SEND) —
    whether color data returns JPEG-compressed or raw in our
    configuration is the **first open question for captures** (our
    current sessions receive raw RGB rows, yet the table is required).
  - Requires a diagnostic pre-read for resolutions above 300 dpi.
  - Check the hopper sensor before OBJECT POSITION; don't wait after it.
  - Color pixels-per-line must be a multiple of 2.
  - Duplex arrives as two logical streams selected by window ID.
  - Options we use map to MODE SELECT pages (double-feed handling,
    background color) and window fields (geometry, resolution, ALD).

## Proposed architecture

- **Transport.** The initial plan assumed the USB entitlement would allow
  IOUSBHost.framework to replace libusb. One actor would own the device,
  claim the interface, handle bulk transfers and implement the 0x43 framing.
- **Driver.** Command builders and a session state machine would preserve
  the `SaneSession` interface for enumeration, opening, configuration,
  sensor reads and streaming partial pages. That limits the changes to
  `ScannerEngine`.
- **Estimated size:** ~1,500–2,500 lines of Swift. (fujitsu.c is 10,318
  lines, but it covers ~150 scanner models, three transports, and
  decades of quirks; we need one model, one transport.)

## Phase 1 status: capture rig ready

`scripts/add-usb-trace.py` injects a bulk-transfer logging hook into the
vendored libusb during `scripts/build-sane.sh` (idempotent; dormant
unless `CENDATUR_USB_TRACE` names an output file, so normal builds are
unaffected). `scripts/capture-session.sh <name> [--scan]` records a
session into `docs/captures/`, and `scripts/decode-capture.py` renders a
raw log as an annotated transcript — Fujitsu USB framing, the SCSI
command inside it, and status packets.

**To record the first sessions** (the scanner must be awake — flap open —
and Cendatur must be quit, since one process at a time can hold it):

```
make smoke                                   # build the capture tool
scripts/capture-session.sh 01-open           # detection + sensors, no paper
scripts/capture-session.sh 02-scan --scan    # with paper loaded
scripts/decode-capture.py docs/captures/01-open.log | less
```

Sessions worth capturing for a complete spec: detection/open; button and
paper sensors; simplex and duplex scans; each color mode; 150/300/600
dpi (the >300 path differs); auto paper size (ALD + black background);
and an error case (feeder empty).

## Status: phases 1–4 complete

The native driver works on real hardware. `USBTransport` (IOUSBHost) and
`ScannerCommands` implement the framing and SCSI layer; `NativeScanner`
runs the full pipeline. Verified: enumeration, sensors, simplex scanning
at 300 dpi, and **duplex** — both sides at 2550 × 3300, correct tone and
geometry, no SANE in the process. `DriverProbe` is the bring-up tool.

Remaining before the GPL stack can be removed:

1. **Oracle comparison** — scan one sheet through SANE and through the
   native driver at identical settings and compare pixels, to catch
   subtle differences (colour calibration, edge rows) that eyeballing
   misses.
2. **Switch `ScannerEngine`** from `SaneSession` to `NativeScanner`
   (the interfaces already match) and exercise the app end to end:
   hardware button, auto paper size, cancel, error paths.
3. **Delete** the vendored stack, xcframework, embed phase, and
   dependency scripts; relicense Apache-2.0.

Smaller gaps, none blocking: the `0xC2` sensor bit assignments (the app
polls the Scan button through this), MODE SELECT page semantics for
double-feed and background colour, and jam/cover-open sense codes.

## Phases and effort

| Phase | Work | Estimate |
|---|---|---|
| 1 | libusb capture hook + record sessions (simplex/duplex, all modes/dpi, ALD, sensors, error cases) | 1–2 days |
| 2 | Write PROTOCOL.md from captures + public docs | 2–3 days |
| 3 | IOUSBHost transport + INQUIRY/status bring-up | 1–2 days |
| 4 | Scan pipeline: window, q-table, pre-read, feed, streaming READ, duplex, ALD | 3–5 days (hardware-iteration bound) |
| 5 | Sensors, MODE SELECT options, gray/lineart synthesis | 1 day |
| 6 | Oracle validation (GPL build as reference: same params → same pixels), cutover, relicense | 1–2 days |

We estimated **two to three weeks part-time**. Most of the uncertainty
was in phase 4, where each change needed a hardware test. The GPL build
provided both the capture rig and reference output for pixel comparisons.

## Payoff and risks

Removing the C dependencies would also eliminate scheme pre-actions and
leave a single Xcode app target. The sandbox and entitlements were already
in place for Mac App Store distribution.

The main unknowns were JPEG quantization tables, diagnostic pre-read
payloads, calibration and firmware recovery after timeouts. We planned to
compare captures and pixel output against the GPL build. If the replacement
driver proved unreliable, we could keep distributing that build through
GitHub Releases.
