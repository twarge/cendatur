import CoreGraphics
import Foundation
import Testing

@testable import Cendatur

struct PageTurnWatcherTests {
    /// A page of dark bands, no two numbers alike, with a hand over it or not.
    private func frame(page: Int, hand: Double? = nil, brightness: Double = 1) -> CGImage {
        let context = CGContext(
            data: nil, width: 320, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0.8 * brightness, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        context.setFillColor(gray: 0.3 * brightness, alpha: 1)
        for band in 0..<8 {
            let x = (band * 37 + page * 53) % 200
            context.fill(CGRect(x: x, y: band * 28 + 8, width: 90, height: 9))
        }
        if let hand {
            context.setFillColor(gray: 0.45, alpha: 1)
            context.fill(CGRect(x: hand * 320, y: 0, width: 130, height: 200))
        }
        return context.makeImage()!
    }

    /// Feeds it frames ten times a second, and counts the pictures asked for.
    private struct Session {
        var watcher = PageTurnWatcher()
        var time = 0.0
        mutating func show(_ frames: [CGImage]) -> Int {
            frames.count { frame in
                time += 0.1
                return watcher.see(frame, at: time)
            }
        }
    }

    private func turning(to page: Int) -> [CGImage] {
        (0..<8).map { frame(page: page, hand: Double($0) / 10) }
    }

    @Test func eachPageIsPhotographedOnce() {
        var session = Session()
        for page in 0..<3 {
            #expect(session.show(turning(to: page)) == 0)
            #expect(session.show([CGImage](repeating: frame(page: page), count: 40)) == 1)
        }
    }

    @Test func aHandPassingOverTakesNothing() {
        var session = Session()
        #expect(session.show([CGImage](repeating: frame(page: 1), count: 20)) == 1)
        #expect(session.show(turning(to: 1)) == 0)
        #expect(session.show([CGImage](repeating: frame(page: 1), count: 30)) == 0)
    }

    @Test func aChangeOfLightTakesNothing() {
        var session = Session()
        #expect(session.show([CGImage](repeating: frame(page: 1), count: 20)) == 1)
        let dimmer = frame(page: 1, brightness: 0.85)
        #expect(session.show([CGImage](repeating: dimmer, count: 30)) == 0)
    }

    @Test func aPageTakenByHandIsntTakenAgain() {
        var session = Session()
        _ = session.show(Array(repeating: frame(page: 1), count: 3))
        session.watcher.notePhotograph()
        #expect(session.show([CGImage](repeating: frame(page: 1), count: 30)) == 0)
    }
}

struct SonySessionTests {
    /// Three properties as a camera sends them: one plain, one with a range
    /// and one with a list of values.
    @Test func thePropertyTableIsRead() throws {
        var table = PTPWriter()
        table.u32(3)
        table.u32(0)
        for (code, value) in [(SonyProperty.objectInMemory, UInt16(0x8001)), (0x5007, 560)] {
            table.u16(code)
            table.u16(PTPDataType.uint16)
            table.u8(0)
            table.u8(1)
            table.u16(0)
            table.u16(value)
            if code == 0x5007 {
                table.u8(1)
                for bound in [280, 2200, 10] as [UInt16] { table.u16(bound) }
            } else {
                table.u8(0)
            }
        }
        table.u16(SonyProperty.stillImageDestination)
        table.u16(PTPDataType.uint8)
        table.u8(1)
        table.u8(1)
        table.u8(1)
        table.u8(1)
        table.u8(2)
        table.u16(3)
        for choice in [1, 17, 16] as [UInt8] { table.u8(choice) }

        let properties = try SonySession.parseProperties(table.data)
        #expect(properties.count == 3)
        #expect(properties[SonyProperty.objectInMemory]?.currentValue.rawBits == 0x8001)
        let destination = try #require(properties[SonyProperty.stillImageDestination])
        #expect(destination.writable)
        #expect(destination.currentValue.rawBits == 1)
        #expect(destination.allowedValues.count == 3)
    }

    @Test func aTableCutShortGivesWhatItCan() throws {
        var table = PTPWriter()
        table.u32(9)
        table.u32(0)
        table.u16(0xD213)
        table.u16(PTPDataType.uint8)
        for byte in [0, 1, 0, 2, 0] as [UInt8] { table.u8(byte) }
        table.u16(0xD215)
        let properties = try SonySession.parseProperties(table.data)
        #expect(properties[SonyProperty.focusFound]?.currentValue.rawBits == 2)
        #expect(properties.count == 1)
    }

    @Test func theJPEGIsFoundInALiveViewFrame() {
        let jpeg = Data([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
        #expect(SonySession.jpeg(in: Data([9, 0, 0, 7]) + jpeg + Data([0, 0])) == jpeg)
        #expect(SonySession.jpeg(in: Data([1, 2, 3])) == nil)
    }

    @Test func aCommandIsLaidOutAsPTPAsks() {
        let command = PTPCommand.container(
            code: PTPOperation.sonySetControlDeviceB, parameters: [UInt32(SonyProperty.shutter)])
        #expect(
            [UInt8](command)
                == [16, 0, 0, 0, 1, 0, 0x07, 0x92, 0, 0, 0, 0, 0xC2, 0xD2, 0, 0])
    }
}
