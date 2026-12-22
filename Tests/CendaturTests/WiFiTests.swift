import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import Cendatur

/// One colour space throughout, so that a colour reads back as it was painted.
nonisolated private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

/// A page of one flat colour, as the scanner would send it.
private func jpeg(red: CGFloat, width: Int = 320, height: Int = 480) throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(
        try #require(CGColor(colorSpace: sRGB, components: [red, 0.5, 0.5, 1])))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

/// The red of an image's middle, 0...1.
private func redness(_ image: CGImage) -> CGFloat {
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = CGContext(
        data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return CGFloat(pixel[0]) / 255
}

nonisolated private final class Pages: Sendable {
    private let stored = Mutex<[(index: Int, image: CGImage)]>([])
    func note(_ event: BatchEvent) {
        if case .pageComplete(let index, let image) = event {
            stored.withLock { $0.append((index, image)) }
        }
    }
    var all: [(index: Int, image: CGImage)] { stored.withLock { $0 } }
}

struct VENSTests {
    let client = Data([0x02, 1, 2, 3, 4, 5])
    let host = IPv4Address(value: 0xC0A8_010A)

    @Test func theProbeCarriesTheHostsAddress() {
        let probe = VENS.probe(.discover, from: host, replyPort: 0x1234)
        #expect(
            hex(probe) == "56 45 4e 53 00 00 00 00 c0 a8 01 0a 00 00 00 00 00 00 00 00 "
                + "00 00 12 34 00 10 00 00 00 00 00 00")
    }

    /// The factory passwords the write-ups give with their encodings.
    @Test(arguments: [
        ("0700", "171136176174"), ("8122", "179130178176"), ("1234", "172131179178"),
    ])
    func passwordsAreEncodedAsPublished(password: String, encoded: String) throws {
        #expect(try VENS.encoded(password: password) == Data(encoded.utf8))
    }

    @Test func aPasswordTooLongIsRefused() {
        #expect(throws: VENS.FormatError.self) {
            try VENS.encoded(password: String(repeating: "x", count: 17))
        }
    }

    @Test func aReservationIsLaidOutAsSpecified() throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        // 2026-01-02 03:04:05 in New York.
        let date = Date(timeIntervalSince1970: 1_767_341_045)
        let request = try VENS.reserve(
            client: client, host: host, interfaceVersion: 6, admission: .password,
            password: "0700", noticePort: 55265, date: date, timeZone: newYork)
        #expect(request.count == 128)
        #expect(request.uint32(at: 0) == 128)
        #expect(request.uint32(at: 8) == 0x11)
        #expect(request[16..<22] == client)
        #expect(request.uint16(at: 32) == 6)
        #expect(request[34] == 0x1E)
        #expect(request.uint32(at: 36) == 1)
        #expect(request.uint32(at: 40) == 1)
        #expect(request[44..<48] == host.bytes)
        #expect(request.uint32(at: 48) == 55265)
        #expect(request[52..<64] == Data("171136176174".utf8))
        #expect([UInt8](request[100..<108]) == [0x07, 0xEA, 1, 2, 3, 4, 5, 0])
        #expect(request[108..<116] == Data(count: 8))
        #expect(request.uint32(at: 116) == 18_000)
    }

    @Test func anAnswerFromSomewhereElseIsIgnored() throws {
        let scanner = try SimulatedWiFiScanner(.iX500())
        defer { scanner.stop() }
        var reply = Data(count: 132)
        reply.replaceSubrange(0..<4, with: VENS.magic)
        reply.replaceSubrange(16..<20, with: host.bytes)
        reply.put(UInt32(53218), at: 20)
        reply.put(UInt32(53219), at: 24)
        #expect(WiFiScannerInfo(reply, from: host, localAddress: host) != nil)
        #expect(WiFiScannerInfo(reply, from: .loopback, localAddress: host) == nil)
        #expect(WiFiScannerInfo(reply.prefix(131), from: host, localAddress: host) == nil)
    }

    @Test(arguments: [
        ("192.168.1.20", true), ("10.0.0.256", false), ("10.0.0", false), ("a.b.c.d", false),
        ("1.2.3.4.5", false), ("1..2.3", false),
    ])
    func addressesAreReadStrictly(text: String, isValid: Bool) {
        #expect(IPv4Address(text)?.description == (isValid ? text : nil))
    }

    @Test func aNetworkListsItsNeighbours() {
        let home = LocalNetwork(address: host, mask: 0xFFFF_FF00)
        #expect(home.broadcast.description == "192.168.1.255")
        #expect(home.neighbours.count == 253)
        #expect(!home.neighbours.contains(host))
        // Too big to ask one by one.
        #expect(LocalNetwork(address: host, mask: 0xFFFF_0000).neighbours.isEmpty)
    }
}

struct WiFiJobTests {
    private func job(_ model: WiFiModel, _ dpi: Int, _ paper: PaperSize) -> WiFiJob {
        var settings = ScanSettings()
        settings.resolution = dpi
        settings.paperSize = paper
        return WiFiJob(model: model, settings: settings)
    }

    /// The one block scansnack publishes as captured from ScanSnap Home:
    /// colour, 300 dpi, automatic size.
    @Test func theIX500BlocksMatchThePublishedOnes() {
        let job = job(.iX500, 300, .auto)
        #expect(
            hex(job.windowBlock.prefix(16))
                == "01 2c 01 2c 00 00 28 d0 00 00 44 dc 05 00 00 00")
        #expect(
            hex(job.parameterBlock.prefix(32))
                == "00 03 01 01 d0 00 c1 80 80 80 90 80 80 00 00 00 "
                + "00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 30")
        #expect(
            hex(job.parameterBlock.dropFirst(32).prefix(20))
                == "00 10 01 2c 01 2c 05 81 00 00 00 00 28 d0 00 00 44 dc 04 00")
    }

    @Test func theIX1300BlocksMatchThePublishedOnes() {
        var job = job(.iX1300, 300, .letter)
        #expect(
            hex(job.parameterBlock.prefix(32))
                == "00 03 01 01 88 00 c1 80 80 80 80 80 80 00 00 00 "
                + "00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 30")
        #expect(
            hex(job.parameterBlock.dropFirst(32).prefix(32))
                == "00 10 01 2c 01 2c 05 82 0d 00 00 00 28 80 00 00 "
                + "a5 43 04 00 00 00 00 00 00 00 00 00 00 00 01 00")
        #expect(job.windowBlock.uint32(at: 8) == 0x4350)
        job.isFrontSlot = true
        #expect(job.windowBlock.uint32(at: 8) == 0x4410)
        #expect(job.parameterBlock[1] == 0x06)
        #expect(job.parameterBlock[4] == 0x00)
    }

    @Test func aResolutionTheScannerLacksIsScannedFiner() throws {
        let job = job(.iX500, 400, .auto)
        #expect(job.scannerDPI == 600)
        let page = try #require(job.page(from: jpeg(red: 1, width: 600, height: 900), sheetLines: nil))
        #expect(page.width == 400)
        #expect(page.height == 600)
    }

    @Test func aPaddedPageIsCutToTheSheet() throws {
        let padded = try jpeg(red: 0.8, width: 320, height: 960)
        let page = try #require(job(.iX500, 300, .auto).page(from: padded, sheetLines: 500))
        #expect(page.height == 500)
        #expect(abs(redness(page) - 0.8) < 0.05)
        // A page already that short is left as it came.
        #expect(WiFiJob.trimmed(padded, toLines: 2000) == padded)
    }

    @Test func aFixedSizeIsCutFromTheIX1300sFullWidth() throws {
        let page = try #require(
            job(.iX1300, 150, .letter).page(
                from: jpeg(red: 1, width: 1296, height: 2000), sheetLines: 2000))
        #expect(page.width == 1275)
        #expect(page.height == 1650)
    }
}

/// The driver against a simulated scanner, over real sockets on loopback.
/// One at a time: they share this device's identity.
@Suite(.serialized) struct WiFiScannerTests {
    private func find(_ scanner: SimulatedWiFiScanner) async throws -> WiFiScannerInfo {
        let found = await WiFiDiscovery.scanners(
            known: [.loopback], searching: false, timeout: .seconds(5),
            port: scanner.discoveryPort, until: { _ in true })
        return try #require(found.first)
    }

    private func sheets(_ count: Int) throws -> [[Data]] {
        try (0..<count).map { sheet in
            [try jpeg(red: 0.2 + 0.2 * CGFloat(sheet)), try jpeg(red: 0.3 + 0.2 * CGFloat(sheet))]
        }
    }

    private func scan(
        _ behavior: SimulatedWiFiScanner.Behavior, source: ScanSource = .duplex,
        password: String? = nil, from index: Int = 0
    ) async throws -> (result: BatchResult, pages: Pages, log: SimulatedWiFiScanner.Log) {
        let scanner = try SimulatedWiFiScanner(behavior)
        defer { scanner.stop() }
        var settings = ScanSettings()
        settings.source = source
        let pages = Pages()
        let result = try await WiFiScanner().scanBatch(
            on: find(scanner), password: password, settings: settings, startingAtPage: index
        ) { pages.note($0) }
        return (result, pages, scanner.log)
    }

    @Test func discoveryReadsWhatTheScannerSays() async throws {
        let scanner = try SimulatedWiFiScanner(.iX500())
        defer { scanner.stop() }
        let info = try await find(scanner)
        #expect(info.model == .iX500)
        #expect(info.name == "iX500-A0XX010700")
        #expect(info.factoryPassword == "0700")
        #expect(info.interfaceVersion == 6)
        #expect(info.address == .loopback)
        #expect(info.localAddress == .loopback)
        #expect(info.hasPassword == nil)
    }

    @Test func anIX500StackArrivesInOrder() async throws {
        let (result, pages, log) = try await scan(.iX500(sheets: sheets(3)), from: 4)
        #expect(result.pagesScanned == 6)
        #expect(!result.feederWasEmpty)
        #expect(pages.all.map(\.index) == [4, 5, 6, 7, 8, 9])
        for (page, red) in zip(pages.all, [0.2, 0.3, 0.4, 0.5, 0.6, 0.7]) {
            #expect(abs(redness(page.image) - red) < 0.05)
        }
        #expect(log.modes == [1], "in by password, leaving the host table alone")
        #expect(log.endedOnJobConnection == false)
        #expect(log.releases == 1)
    }

    @Test func anIX1300IsReservedWithTheIDItHas() async throws {
        let (result, _, log) = try await scan(.iX1300(sheets: sheets(2)))
        #expect(result.pagesScanned == 4)
        #expect(log.modes == [0])
        #expect(log.releases == 1)
        #expect(!log.opcodes.contains(0xDC), "nothing is registered")
    }

    @Test(arguments: [(ScanSource.front, 0.2), (.back, 0.3)])
    func oneSideKeepsOnlyThatSide(source: ScanSource, red: CGFloat) async throws {
        let (result, pages, _) = try await scan(.iX500(sheets: sheets(1)), source: source)
        #expect(result.pagesScanned == 1)
        #expect(pages.all.map(\.index) == [0])
        #expect(abs(redness(try #require(pages.all.first).image) - red) < 0.05)
    }

    @Test func aSideInManyPartsIsPutTogether() async throws {
        var behavior = SimulatedWiFiScanner.Behavior.iX1300(sheets: try sheets(1))
        behavior.longestPart = 700
        behavior.waitsPerSide = 3
        let (_, pages, _) = try await scan(behavior)
        #expect(pages.all.count == 2)
        #expect(pages.all.allSatisfy { $0.image.height == 480 })
    }

    @Test func paddingIsCutOffByTheReportedLength() async throws {
        var behavior = SimulatedWiFiScanner.Behavior.iX1300(sheets: try sheets(1))
        behavior.sheetLines = 300
        let (_, pages, _) = try await scan(behavior)
        #expect(pages.all.map(\.image.height) == [300, 300])
    }

    /// A side's number is one byte, which 128 sheets would overflow.
    @Test(arguments: [true, false])
    func aLongStackIsScannedInSeveralJobs(isIX500: Bool) async throws {
        let page = try jpeg(red: 0.5, width: 16, height: 16)
        let stack = Array(repeating: [page, page], count: 125)
        var behavior: SimulatedWiFiScanner.Behavior =
            isIX500 ? .iX500(sheets: stack) : .iX1300(sheets: stack)
        behavior.waitsPerSide = 0
        let (result, pages, log) = try await scan(behavior, source: .front)
        #expect(result.pagesScanned == 125)
        #expect(!result.feederWasEmpty)
        #expect(pages.all.map(\.index) == Array(0..<125))
        #expect(log.jobs == 2)
        #expect(log.releases == 1)
    }

    @Test func aSideWithNothingOnItIsLeftOut() async throws {
        let (result, pages, _) = try await scan(
            .iX500(sheets: [[try jpeg(red: 0.4), Data()], [try jpeg(red: 0.6), Data()]]))
        #expect(result.pagesScanned == 2)
        #expect(pages.all.map(\.index) == [0, 1])
    }

    @Test func anEmptyFeederIsReported() async throws {
        let (result, _, log) = try await scan(.iX500())
        #expect(result.feederWasEmpty)
        #expect(result.pagesScanned == 0)
        #expect(!log.opcodes.contains(0xD5), "no job is started for nothing")
        #expect(log.releases == 1)
    }

    @Test func aJamEndsTheJobAndLetsGo() async throws {
        let scanner = try SimulatedWiFiScanner(
            { var b = SimulatedWiFiScanner.Behavior.iX500(sheets: try sheets(3)); b.jamAtSheet = 1; return b }())
        defer { scanner.stop() }
        let info = try await find(scanner)
        let pages = Pages()
        await #expect {
            try await WiFiScanner().scanBatch(
                on: info, password: nil, settings: ScanSettings(), startingAtPage: 0
            ) { pages.note($0) }
        } throws: { error in
            guard case .scannerError(3, 0x80, 1) = error as? ScanError else { return false }
            return true
        }
        #expect(pages.all.count == 2, "what came before the jam is kept")
        #expect(scanner.log.opcodes.last { $0 != 0x03 } == 0xD6)
        #expect(scanner.log.releases == 1)
    }

    @Test func aWrongPasswordIsSaidToBeWrong() async throws {
        await #expect(throws: WiFiError.passwordWrong) {
            try await scan(.iX500(sheets: sheets(1)), password: "9999")
        }
    }

    @Test func aRenamedIX500HasToBeGivenItsPassword() async throws {
        var behavior = SimulatedWiFiScanner.Behavior.iX500(sheets: try sheets(1))
        behavior.name = "ix500-upstairs"
        await #expect(throws: WiFiError.passwordNeeded) { try await scan(behavior) }
        let (result, _, _) = try await scan(behavior, password: "0700")
        #expect(result.pagesScanned == 2)
    }

    @Test func aScannerInUseIsBusy() async throws {
        var behavior = SimulatedWiFiScanner.Behavior.iX500(sheets: try sheets(1))
        behavior.isHeldByAnother = true
        await #expect(throws: WiFiError.busy) { try await scan(behavior) }
    }

    @Test func anIX1300WithNoIDIsTriedWithoutOneFirst() async throws {
        let (result, _, log) = try await scan(.iX1300(hostID: nil, sheets: sheets(1)))
        #expect(result.pagesScanned == 2)
        #expect(log.modes == [1])
    }

    @Test func anIX1300ThatInsistsIsRegistered() async throws {
        var behavior = SimulatedWiFiScanner.Behavior.iX1300(hostID: nil, sheets: try sheets(1))
        behavior.admitsMobileClients = false
        let scanner = try SimulatedWiFiScanner(behavior)
        defer { scanner.stop() }
        let info = try await find(scanner)
        let driver = WiFiScanner()
        await #expect(throws: WiFiError.needsRegistration) {
            try await driver.checkIn(with: info, password: nil)
        }
        try await driver.register(with: info, password: nil)
        #expect(scanner.log.modes == [1, 2, 0])
        let result = try await driver.scanBatch(
            on: info, password: nil, settings: ScanSettings(), startingAtPage: 0) { _ in }
        #expect(result.pagesScanned == 2)
    }

    /// Registering evicts whoever is registered, so it must not happen to a
    /// scanner that belongs to someone.
    @Test func aScannerThatHasAnIDIsNeverRegistered() async throws {
        let scanner = try SimulatedWiFiScanner(.iX1300())
        defer { scanner.stop() }
        try await WiFiScanner().register(with: find(scanner), password: nil)
        #expect(!scanner.log.opcodes.contains(0xDC))
        #expect(!scanner.log.modes.contains(2))
    }

    @Test func theScanButtonStartsAScanOnTheSameReservation() async throws {
        let scanner = try SimulatedWiFiScanner(.iX500(sheets: sheets(1)))
        defer { scanner.stop() }
        let info = try await find(scanner)
        let driver = WiFiScanner()
        let waiting = Task { try await driver.waitForButton(on: info, password: nil, until: CancelFlag()) }
        while scanner.log.modes.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        scanner.pressButton()
        #expect(try await waiting.value)

        let result = try await driver.scanBatch(
            on: info, password: nil, settings: ScanSettings(), startingAtPage: 0,
            keepingHold: true) { _ in }
        #expect(result.pagesScanned == 2)
        #expect(scanner.log.modes == [1], "one reservation for both")
        #expect(scanner.log.releases == 0)
        #expect(scanner.log.keepAlives > 0)

        // The press's other two copies don't start another scan.
        let stopped = CancelFlag()
        let stopping = Task {
            try? await Task.sleep(for: .milliseconds(700))
            stopped.cancel()
        }
        defer { stopping.cancel() }
        #expect(try await !driver.waitForButton(on: info, password: nil, until: stopped))
        await driver.endSession()
        #expect(scanner.log.releases == 1)
    }

    @Test func losingTheScannerEndsTheWait() async throws {
        let scanner = try SimulatedWiFiScanner(.iX500())
        defer { scanner.stop() }
        let info = try await find(scanner)
        let driver = WiFiScanner()
        let waiting = Task { try await driver.waitForButton(on: info, password: nil, until: CancelFlag()) }
        while scanner.log.modes.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
        scanner.sendNotice(event: 0x11)
        await #expect(throws: WiFiError.takenOver) { try await waiting.value }
        #expect(await !driver.isHolding(info.mac))
        #expect(scanner.log.releases == 0, "it's no longer ours to release")
    }

    @Test func stoppingAnIX1300RunsTheRestThrough() async throws {
        let scanner = try SimulatedWiFiScanner(.iX1300(sheets: sheets(2)))
        defer { scanner.stop() }
        let info = try await find(scanner)
        let driver = WiFiScanner()
        let result = try await driver.scanBatch(
            on: info, password: nil, settings: ScanSettings(), startingAtPage: 0
        ) { event in
            if case .pageComplete(0, _) = event { driver.cancelFlag.cancel() }
        }
        #expect(result.pagesScanned == 2, "the sheet under way is finished")
        // Cancel read, feed the rest out, end the job.
        let ending = scanner.log.opcodes.filter { $0 != 0xC2 && $0 != 0x03 }.suffix(3)
        #expect(Array(ending) == [0xD8, 0xE0, 0xD6])
    }

    @Test func theDriversExchangesAreRecorded() async throws {
        let scanner = try SimulatedWiFiScanner(.iX500(sheets: sheets(1)))
        defer { scanner.stop() }
        let driver = WiFiScanner()
        let recorder = TransferRecorder()
        await driver.setRecorder(recorder)
        _ = try await driver.scanBatch(
            on: find(scanner), password: nil, settings: ScanSettings(), startingAtPage: 0) { _ in }
        let exchanges = try #require(recorder.transcript.first).exchanges
        #expect(exchanges.contains { $0.cdb.first == 0xE0 && $0.statusSummary == "good" })
        #expect(exchanges.contains { $0.isImageRead && $0.received.count <= TransferRecorder.keptImageBytes })
    }
}
