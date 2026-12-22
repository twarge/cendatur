import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// The Wi-Fi side of DriverProbe:
//
//   DriverProbe --wifi [address]           list the scanners on the network,
//                                          reading only what they announce
//   DriverProbe --wifi [address] --scan    reserve the first one and scan, with
//               [--duplex] [--resolution N] [--paper Auto|Letter|A4|Legal]
//               [--password P] [--out DIR] [--trace]
//   DriverProbe --simulate-wifi [iX500|iX1300]
//                                          be a scanner on this Mac, at
//                                          127.0.0.1; Return presses its button

func argument(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: name), index + 1 < args.count,
        !args[index + 1].hasPrefix("--")
    else { return nil }
    return args[index + 1]
}

func writePage(_ image: CGImage, index: Int, prefix: String) {
    let directory = URL(
        fileURLWithPath: argument("--out") ?? FileManager.default.currentDirectoryPath)
    let url = directory.appendingPathComponent("\(prefix)-page-\(index + 1).png")
    guard
        let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return }
    CGImageDestinationAddImage(destination, image, nil)
    if CGImageDestinationFinalize(destination) { print("    wrote \(url.path)") }
}

func probeWiFi() async -> Never {
    let known = argument("--wifi").map { text in
        guard let address = IPv4Address(text) else { fail("“\(text)” isn't an IPv4 address") }
        return address
    }
    print(known.map { "asking \($0)…" } ?? "looking for scanners…")
    let scanners = await WiFiDiscovery.scanners(
        known: known.map { [$0] } ?? [], searching: known == nil)
    guard !scanners.isEmpty else { fail(WiFiError.noAnswer.localizedDescription) }
    for scanner in scanners {
        print(
            """
            \(scanner.name)
              model      \(scanner.modelName)\(scanner.model == nil ? " (not supported)" : "")
              address    \(scanner.address), scan \(scanner.scanPort), control \(scanner.controlPort)
              MAC        \(hex(scanner.mac))
              interface  \(scanner.interfaceVersion)
              password   \(scanner.hasPassword.map { $0 ? "set" : "none" } ?? "not said")
              USB        \(scanner.isInUseOverUSB ? "in use" : "free")
            """)
    }
    let waitsForButton = CommandLine.arguments.contains("--button")
    guard CommandLine.arguments.contains("--scan") || waitsForButton else { exit(0) }
    guard let scanner = scanners.first(where: { $0.model != nil }) else {
        fail("none of them can be scanned from")
    }

    var settings = ScanSettings()
    settings.source = CommandLine.arguments.contains("--duplex") ? .duplex : .front
    settings.resolution = argument("--resolution").flatMap(Int.init) ?? 300
    settings.paperSize = argument("--paper").flatMap(PaperSize.init) ?? .auto
    let recorder = TransferRecorder()
    await WiFiScanner.shared.setRecorder(recorder)
    if waitsForButton {
        let stop = CancelFlag()
        let patience = argument("--button").flatMap(Int.init) ?? 120
        let timer = Task {
            try await Task.sleep(for: .seconds(patience))
            stop.cancel()
        }
        print("reserved — press the scanner's Scan button within \(patience) s")
        do {
            let pressed = try await WiFiScanner.shared.waitForButton(
                on: scanner, password: argument("--password"), until: stop)
            timer.cancel()
            guard pressed else {
                await WiFiScanner.shared.endSession()
                fail("no press arrived")
            }
        } catch {
            fail("waiting: \(error.localizedDescription)")
        }
        print("the Scan button was pressed")
    }
    recorder.begin(step: "Wi-Fi scan")
    print("scanning on \(scanner.name), \(settings.source.rawValue), \(settings.resolution) dpi")
    var failure: Error?
    do {
        let result = try await WiFiScanner.shared.scanBatch(
            on: scanner, password: argument("--password"), settings: settings, startingAtPage: 0
        ) { event in
            guard case .pageComplete(let index, let image) = event else { return }
            print("  page \(index + 1): \(image.width)x\(image.height)")
            Task { @MainActor in writePage(image, index: index, prefix: "wifi") }
        }
        print(
            "scan finished: \(result.pagesScanned) page(s)"
                + (result.feederWasEmpty ? " — feeder was empty" : ""))
    } catch {
        failure = error
    }
    if failure != nil || CommandLine.arguments.contains("--trace") {
        for exchange in recorder.transcript.flatMap(\.exchanges) {
            print(
                "  \(hex(exchange.cdb)) → \(exchange.statusSummary), "
                    + "\(exchange.receivedCount) bytes: \(hex(exchange.received.prefix(48)))")
        }
    }
    if let failure { fail("scan: \(failure.localizedDescription)") }
    try? await Task.sleep(for: .milliseconds(200))  // the last page's file
    exit(0)
}

// MARK: - Simulating

func simulateWiFi() async -> Never {
    let sheets = [
        [simulatedPage("Invoice 2041", "Harbour Lighting Supply", 0), blankPage()],
        [simulatedPage("Terms of Sale", "Harbour Lighting Supply", 1),
         simulatedPage("Returns", "Harbour Lighting Supply", 2)],
    ]
    let behavior: SimulatedWiFiScanner.Behavior =
        argument("--simulate-wifi") == "iX1300" ? .iX1300(sheets: sheets) : .iX500(sheets: sheets)
    let scanner: SimulatedWiFiScanner
    do {
        scanner = try SimulatedWiFiScanner(behavior, discoveryPort: VENS.discoveryPort)
    } catch {
        fail("can't simulate a scanner: \(error.localizedDescription)")
    }
    print("\(behavior.name) is at 127.0.0.1 — Return presses its Scan button, ctrl-C stops it")
    Thread.detachNewThread {
        while readLine() != nil {
            scanner.pressButton()
            print("pressed Scan")
        }
    }
    while true {
        try? await Task.sleep(for: .seconds(2))
        if scanner.isEmpty {
            scanner.load(sheets)
            print("loaded \(sheets.count) sheets; so far \(scanner.log.releases) releases")
        }
    }
}

private func page(_ draw: (CGContext) -> Void) -> Data {
    let size = CGSize(width: 2550, height: 3300)  // Letter at 300 dpi
    guard
        let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return Data() }
    context.setFillColor(CGColor(red: 0.97, green: 0.96, blue: 0.94, alpha: 1))
    context.fill(CGRect(origin: .zero, size: size))
    draw(context)
    let data = NSMutableData()
    guard let image = context.makeImage(),
        let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil)
    else { return Data() }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func blankPage() -> Data { page { _ in } }

private func simulatedPage(_ title: String, _ company: String, _ hue: Int) -> Data {
    page { context in
        func line(_ text: String, size: CGFloat, y: CGFloat, bold: Bool = false) {
            let font = CTFontCreateWithName(
                (bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
            let string = NSAttributedString(
                string: text,
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                        CGColor(gray: 0.12, alpha: 1),
                ])
            context.textPosition = CGPoint(x: 260, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(string), context)
        }
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.12, 0.35, 0.60), (0.55, 0.25, 0.15), (0.15, 0.45, 0.30),
        ]
        let color = colors[hue % colors.count]
        context.setFillColor(CGColor(red: color.0, green: color.1, blue: color.2, alpha: 1))
        context.fill(CGRect(x: 260, y: 2960, width: 2030, height: 24))
        line(company, size: 64, y: 3020, bold: true)
        line(title, size: 110, y: 2780, bold: true)
        for row in 0..<24 {
            line(
                "Line \(row + 1): brass wall lamp, dimmable, delivered to the workshop entrance.",
                size: 46, y: 2600 - CGFloat(row) * 90)
        }
    }
}

/// `--network`: Wi-Fi setup over USB.
func probeNetwork() async -> Never {
    func show(_ state: NetworkSetup.State) {
        print("scanner:  \(state.scannerName)  \(state.mac)")
        print("network:  \(state.network.isEmpty ? "none" : state.network)")
        print("address:  \(state.address?.description ?? "none")")
    }
    do {
        let overview = try await NativeScanner.shared.readNetworks()
        show(overview.state)
        for network in overview.networks ?? [] {
            print("  \(network.signal) dBm  \(network.authentication)/\(network.cipher)  \(network.name)")
        }
        if overview.networks == nil { print("this model doesn't list networks") }

        if CommandLine.arguments.contains("--rejoin") {
            print("joining the same network again…")
            guard let state = try await NativeScanner.shared.rejoinNetwork() else {
                fail("the scanner has no network to join again")
            }
            show(state)
        } else if let name = argument("--join") {
            let network =
                overview.networks?.first { $0.name == name } ?? NetworkSetup.Network(name: name)
            var password = ""
            if !network.isOpen {
                guard let typed = getpass("Password for \(name): ") else { fail("no password") }
                password = String(cString: typed)
            }
            print("joining…")
            show(try await NativeScanner.shared.joinNetwork(network, password: password))
        }
    } catch {
        fail(error.localizedDescription)
    }
    await NativeScanner.shared.close()
    exit(0)
}
