# Cendatur

<p style="text-align:center;">
  <a href="https://apps.apple.com/us/app/id6796118741?mt=12">
    <img class="appstore-badge" alt="Download Cendatur on the App Store" src="https://twarge.com/img/app-store-badge.svg">
  </a>
</p>

Cendatur turns a stack of paper into a searchable PDF with a Fujitsu ScanSnap iX500 or iX1300. Load the feeder and press **Scan** in the app or on the scanner.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Cendatur-Main-dark.avif">
  <img src="docs/screenshots/Cendatur-Main.avif" alt="Cendatur scanning a three-page newsletter: the pages in a grid, the name read from them selected in the name field, and earlier scans in the sidebar">
</picture>

Cendatur talks directly to the scanner over USB or Wi-Fi. You don't need to install ScanSnap Home, separate drivers or background helpers.

## Scanning

Watch the pages appear as you scan. If the document takes more than one stack, load the next stack and press **Scan** again. Press **Done** to finish the PDF.

- **Paper: Auto** measures each sheet. A letter page comes out letter-sized. Close matches round to the nearest standard size, and odd sizes keep their own dimensions.
- Cendatur straightens pages, rotates them upright, whitens the paper and darkens the print. It skips blank backs. Use **Put Back** to restore them.
- Your Mac recognises the text on each page and adds an invisible text layer to the PDF. You can copy text, search with ⌘F and find the document in Spotlight.
- Apple's on-device model suggests a filename from the first few pages. The name is already selected, so just type to replace it. The pages stay on your Mac during naming.

Drag pages to reorder them, rotate them with ⌘L and ⇧⌘L, or delete them. Press ⌘Z to undo any of these edits. The Compression row shows the file size at each setting.

## Reading

Click any scan in the sidebar to read it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Cendatur-Review-dark.avif">
  <img src="docs/screenshots/Cendatur-Review.avif" alt="A saved scan open in Cendatur's viewer, selected in the sidebar among earlier scans">
</picture>

Moving or renaming a scan in Finder keeps its place in the sidebar. Click a selected scan again to rename it. Drag it into Finder to move it, hold Option while dragging to copy it, or right-click it to reveal it in Finder.

## Settings

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Cendatur-Settings-dark.avif">
  <img src="docs/screenshots/Cendatur-Settings.avif" alt="Cendatur's Settings window: scan, cleanup, saving, scanner and app settings">
</picture>

Use the toolbar to change paper size, sides, colour mode (colour, grayscale or black & white) and resolution (150 to 600 dpi) between stacks. You can also change these in Settings and choose where to save scans. The default folder is Cendatur in iCloud Drive.

While idle, Cendatur listens for the scanner's **Scan** button.

**Menu bar mode** hides the Dock icon. Press **Scan** on the scanner to open a small preview beside the menu bar with the scanned page and a **Done** button.

## Wi-Fi, iPhone and iPad

Once the scanner is on your network, unplug the USB cable to scan over Wi-Fi. The preview updates one page at a time instead of line by line. You can edit and save pages as usual.

- **With a Mac**, connect the scanner over USB and choose **Put the Scanner on Wi-Fi…** in Settings.
- **With WPS**, join the scanner to your network using its WPS button, then choose **Set Up a Scanner…** in the app.

You can set up and scan from an iPhone or iPad without a computer. iCloud syncs your scanner and scan settings across devices. All three platforms save to the same Cendatur folder in iCloud Drive. The iPhone and iPad app isn't on the App Store yet. You can [build it from source](https://github.com/twarge/cendatur/blob/main/docs/development.md).

**Wi-Fi testing is limited.** We've scanned one double-sided sheet on an iX500 and tested the iX1300 only in simulation. If you try Wi-Fi, please share your results on [GitHub](https://github.com/twarge/cendatur/issues).

## Shortcuts and widgets

Run *Scan a Document* from Shortcuts or Siri to scan and return the PDF. *Get Latest Scan* returns the newest PDF. The *Recent Scans* widget lists recent scans alongside a Scan button. You can also add a Scan control to Control Center or the menu bar.

## Requirements

You'll need macOS 27 or later or iOS 27 or later, and a Fujitsu ScanSnap iX500 or iX1300. Connect it to your Mac over USB or put it on the same Wi-Fi network as your device.

Cendatur also tries other ScanSnap models over USB and labels them untested. Some features or the entire scan may fail. To help diagnose problems, save a report with Help ▸ Scanner Diagnostics and share it on [GitHub](https://github.com/twarge/cendatur/issues).

## Support

Cendatur is free and open source under the Apache 2.0 licence. Source and issues live on [GitHub](https://github.com/twarge/cendatur).

We wrote the USB driver from captures of scanner traffic and the Wi-Fi driver from published protocol notes. The [protocol specification](https://github.com/twarge/cendatur/blob/main/docs/PROTOCOL.md) documents both.

Cendatur is an independent product and is not affiliated with, endorsed by, or sponsored by Fujitsu, PFU, or Ricoh.

To build Cendatur or work on it, see [docs/development.md](https://github.com/twarge/cendatur/blob/main/docs/development.md).
