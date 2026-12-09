// Draws the sample pages that screenshot mode's fake scanner turns into
// documents (see Sources/Cendatur/ScreenshotMode.swift):
//
//   swift scripts/screenshots/make-pages.swift [<folder>]
//
// into scripts/screenshots/pages unless told otherwise, one folder per
// document, named "<yyyy-MM-dd HH.mm> <document name>". The pages are
// committed, so a screenshot run doesn't depend on this Mac's fonts; run this
// again only to change them. Every word and picture is made up here: a
// community garden's newsletter, a seed-saving handout, a cycling club's ride
// list and an orchard's pressing-day flyer, with no real names, addresses or
// numbers. Each page is printed on slightly warm paper, folded in three,
// softened and given a little grain, so it looks scanned rather than drawn.
import AppKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let output = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("pages")

// MARK: - Paper and ink

let ink = NSColor(srgbRed: 0.13, green: 0.12, blue: 0.11, alpha: 1)
let grey = NSColor(srgbRed: 0.40, green: 0.38, blue: 0.36, alpha: 1)
let paper = NSColor(srgbRed: 0.968, green: 0.958, blue: 0.934, alpha: 1)
let garden = NSColor(srgbRed: 0.20, green: 0.38, blue: 0.27, alpha: 1)
let leaf = NSColor(srgbRed: 0.86, green: 0.91, blue: 0.84, alpha: 1)
let cream = NSColor(srgbRed: 0.98, green: 0.95, blue: 0.86, alpha: 1)
let terracotta = NSColor(srgbRed: 0.72, green: 0.33, blue: 0.22, alpha: 1)
let straw = NSColor(srgbRed: 0.86, green: 0.76, blue: 0.52, alpha: 1)
let soil = NSColor(srgbRed: 0.47, green: 0.34, blue: 0.25, alpha: 1)
let sky = NSColor(srgbRed: 0.26, green: 0.42, blue: 0.62, alpha: 1)

func font(_ name: String, _ size: CGFloat) -> NSFont {
    guard let font = NSFont(name: name, size: size) else { fatalError("no font \(name)") }
    return font
}

/// SplitMix64: the same grain on every run.
struct Grain {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Drawing in points, from the top left

let pageWidth: CGFloat = 612, pageHeight: CGFloat = 792  // US Letter
let margin: CGFloat = 44

func style(_ alignment: NSTextAlignment = .left, leading: CGFloat = 0, hyphenate: Bool = false)
    -> NSParagraphStyle
{
    let style = NSMutableParagraphStyle()
    style.alignment = alignment
    style.lineSpacing = leading
    style.hyphenationFactor = hyphenate ? 0.9 : 0
    return style
}

func attributed(
    _ string: String, _ font: NSFont, _ color: NSColor = ink,
    _ alignment: NSTextAlignment = .left, leading: CGFloat = 0, kern: CGFloat = 0
) -> NSAttributedString {
    NSAttributedString(
        string: string,
        attributes: [
            .font: font, .foregroundColor: color, .kern: kern,
            .paragraphStyle: style(alignment, leading: leading),
        ])
}

/// Draws text into a box and returns the height it took.
@discardableResult
func text(
    _ string: String, _ font: NSFont, _ color: NSColor = ink, in rect: CGRect,
    _ alignment: NSTextAlignment = .left, leading: CGFloat = 0, kern: CGFloat = 0
) -> CGFloat {
    let string = attributed(string, font, color, alignment, leading: leading, kern: kern)
    string.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    return ceil(
        string.boundingRect(
            with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height)
}

/// Body copy: paragraphs, each optionally led by a bold run-in.
func body(_ paragraphs: [(lead: String?, text: String)], size: CGFloat = 9.6) -> NSAttributedString {
    let result = NSMutableAttributedString()
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .justified
    paragraph.hyphenationFactor = 0.9
    paragraph.lineSpacing = 1.4
    paragraph.paragraphSpacing = 6
    for (index, item) in paragraphs.enumerated() {
        if let lead = item.lead {
            result.append(
                NSAttributedString(
                    string: lead + " ",
                    attributes: [
                        .font: font("Charter-Bold", size), .foregroundColor: garden,
                        .paragraphStyle: paragraph,
                    ]))
        }
        result.append(
            NSAttributedString(
                string: item.text + (index == paragraphs.count - 1 ? "" : "\n"),
                attributes: [
                    .font: font("Charter-Roman", size), .foregroundColor: ink,
                    .paragraphStyle: paragraph,
                ]))
    }
    return result
}

/// Lays text out through columns in turn, as a newspaper does.
func flow(_ string: NSAttributedString, through columns: [CGRect], label: String) {
    let storage = NSTextStorage(attributedString: string)
    let layout = NSLayoutManager()
    storage.addLayoutManager(layout)
    var containers: [NSTextContainer] = []
    for column in columns {
        let container = NSTextContainer(size: column.size)
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        containers.append(container)
    }
    var laidOut = 0
    for (container, column) in zip(containers, columns) {
        let glyphs = layout.glyphRange(for: container)
        layout.drawBackground(forGlyphRange: glyphs, at: column.origin)
        layout.drawGlyphs(forGlyphRange: glyphs, at: column.origin)
        laidOut = NSMaxRange(glyphs)
    }
    if laidOut < layout.numberOfGlyphs {
        FileHandle.standardError.write(
            Data("warning: \(label) runs over by \(layout.numberOfGlyphs - laidOut) glyphs\n".utf8))
    }
}

func fill(_ rect: CGRect, _ color: NSColor) {
    color.setFill()
    rect.fill()
}

func rule(_ x0: CGFloat, _ y: CGFloat, _ x1: CGFloat, _ color: NSColor = ink, width: CGFloat = 0.6) {
    let path = NSBezierPath()
    path.move(to: CGPoint(x: x0, y: y))
    path.line(to: CGPoint(x: x1, y: y))
    path.lineWidth = width
    color.setStroke()
    path.stroke()
}

func oval(_ center: CGPoint, _ rx: CGFloat, _ ry: CGFloat, _ color: NSColor) {
    color.setFill()
    NSBezierPath(ovalIn: CGRect(x: center.x - rx, y: center.y - ry, width: rx * 2, height: ry * 2)).fill()
}

func polygon(_ points: [CGPoint], _ color: NSColor) {
    let path = NSBezierPath()
    path.move(to: points[0])
    points.dropFirst().forEach { path.line(to: $0) }
    path.close()
    color.setFill()
    path.fill()
}

func frame(_ rect: CGRect, _ color: NSColor = ink, width: CGFloat = 0.6) {
    let path = NSBezierPath(rect: rect)
    path.lineWidth = width
    color.setStroke()
    path.stroke()
}

func pageFooter(_ left: String, _ number: Int) {
    rule(margin, pageHeight - 40, pageWidth - margin, grey, width: 0.4)
    text(left, font("AvenirNext-Medium", 7.5), grey, in: CGRect(x: margin, y: pageHeight - 36, width: 300, height: 12))
    text(
        "\(number)", font("AvenirNext-Medium", 7.5), grey,
        in: CGRect(x: pageWidth - margin - 40, y: pageHeight - 36, width: 40, height: 12), .right)
}

/// A table with a header row, ruled rows and an optional tint every other row.
func table(
    _ rows: [[String]], widths: [CGFloat], at origin: CGPoint, rowHeight: CGFloat = 19,
    size: CGFloat = 8.8, header: NSColor = garden, tint: NSColor? = leaf
) -> CGFloat {
    let total = widths.reduce(0, +)
    var y = origin.y
    for (index, row) in rows.enumerated() {
        if index == 0 {
            fill(CGRect(x: origin.x, y: y, width: total, height: rowHeight), header)
        } else if let tint, index % 2 == 0 {
            fill(CGRect(x: origin.x, y: y, width: total, height: rowHeight), tint)
        }
        var x = origin.x
        for (cell, width) in zip(row, widths) {
            text(
                cell,
                index == 0 ? font("AvenirNext-DemiBold", size - 0.4) : font("Charter-Roman", size),
                index == 0 ? cream : ink,
                in: CGRect(x: x + 6, y: y + (rowHeight - size * 1.3) / 2, width: width - 10, height: rowHeight))
            x += width
        }
        y += rowHeight
        if index > 0 { rule(origin.x, y, origin.x + total, grey.withAlphaComponent(0.5), width: 0.35) }
    }
    return y
}

// MARK: - Printing, scanning

/// Prints a page: draws it on paper at `dpi`, folds it, softens it, gives
/// it grain, and writes it as a JPEG that knows its resolution.
func printPage(_ url: URL, dpi: CGFloat, seed: UInt64, draw: () -> Void) throws {
    let width = Int(pageWidth / 72 * dpi), height = Int(pageHeight / 72 * dpi)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { fatalError("no context") }
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: dpi / 72, y: -dpi / 72)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    fill(CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight), paper)
    draw()
    // Folded in three for the post: each crease a faint ridge and valley.
    for crease in [pageHeight / 3, pageHeight * 2 / 3] {
        let gradient = NSGradient(colors: [
            .black.withAlphaComponent(0), .black.withAlphaComponent(0.05),
            .white.withAlphaComponent(0.10), .black.withAlphaComponent(0),
        ])!
        gradient.draw(in: CGRect(x: 0, y: crease - 2.5, width: pageWidth, height: 5), angle: 90)
    }
    // The scanner's light falls off a touch at the sheet's edges.
    for (x, angle) in [(CGFloat(0), CGFloat(0)), (pageWidth - 14, 180)] {
        NSGradient(colors: [.black.withAlphaComponent(0.035), .black.withAlphaComponent(0)])!
            .draw(in: CGRect(x: x, y: 0, width: 14, height: pageHeight), angle: angle)
    }
    NSGraphicsContext.current = nil
    guard let drawn = context.makeImage() else { fatalError("no image") }

    // Softened as a scanner's optics do, then grain.
    let soft = CIImage(cgImage: drawn).clampedToExtent()
        .applyingGaussianBlur(sigma: Double(dpi) / 300 * 0.55)
        .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    let ci = CIContext(options: [.workingColorSpace: space, .useSoftwareRenderer: true])
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    ci.render(
        soft, toBitmap: &pixels, rowBytes: width * 4,
        bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: space)
    // Grain in brightness only, and light: a scanner's, not a camera's,
    // and what JPEG has to keep makes the files grow fast.
    var grain = Grain(state: seed)
    for index in stride(from: 0, to: pixels.count, by: 4) {
        let shift = Int(grain.next() % 5) - 2
        for channel in 0..<3 {
            pixels[index + channel] = UInt8(clamping: Int(pixels[index + channel]) + shift)
        }
        pixels[index + 3] = 255
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    let scanned = CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!

    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard
        let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { fatalError("can't write \(url.path)") }
    CGImageDestinationAddImage(
        destination, scanned,
        [
            kCGImageDestinationLossyCompressionQuality: 0.72,
            kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
        ] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fatalError("can't write \(url.path)") }
    print(url.path.replacingOccurrences(of: FileManager.default.currentDirectoryPath + "/", with: ""))
}

// MARK: - Pictures

/// The garden after the first frost: hills, a shed, and beds, some under
/// straw for the winter and some still in leeks and kale.
func gardenPicture(in r: CGRect) {
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: r).addClip()
    NSGradient(
        starting: NSColor(srgbRed: 0.74, green: 0.83, blue: 0.89, alpha: 1),
        ending: NSColor(srgbRed: 0.96, green: 0.93, blue: 0.84, alpha: 1))!
        .draw(in: CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.62), angle: -90)
    oval(CGPoint(x: r.maxX - 64, y: r.minY + 42), 20, 20, NSColor(srgbRed: 0.99, green: 0.86, blue: 0.58, alpha: 1))
    let hills: [(CGFloat, CGFloat, CGFloat, NSColor)] = [
        (0.36, 11, 1.7, NSColor(srgbRed: 0.66, green: 0.75, blue: 0.67, alpha: 1)),
        (0.46, 9, 2.6, NSColor(srgbRed: 0.50, green: 0.63, blue: 0.48, alpha: 1)),
        (0.56, 7, 1.2, NSColor(srgbRed: 0.40, green: 0.53, blue: 0.37, alpha: 1)),
    ]
    for (level, height, waves, color) in hills {
        var points = [CGPoint(x: r.minX, y: r.maxY)]
        for step in 0...60 {
            let x = r.minX + r.width * CGFloat(step) / 60
            let phase = CGFloat(step) / 60 * .pi * 2 * waves
            points.append(CGPoint(x: x, y: r.minY + r.height * level - sin(phase + level * 9) * height))
        }
        points.append(CGPoint(x: r.maxX, y: r.maxY))
        polygon(points, color)
    }
    // The shed, its roof, its door.
    let shed = CGRect(x: r.minX + r.width * 0.70, y: r.minY + r.height * 0.43, width: 58, height: 40)
    fill(shed, NSColor(srgbRed: 0.62, green: 0.33, blue: 0.25, alpha: 1))
    polygon(
        [CGPoint(x: shed.minX - 6, y: shed.minY), CGPoint(x: shed.midX, y: shed.minY - 20),
         CGPoint(x: shed.maxX + 6, y: shed.minY)],
        NSColor(srgbRed: 0.28, green: 0.24, blue: 0.22, alpha: 1))
    fill(CGRect(x: shed.minX + 10, y: shed.minY + 14, width: 13, height: 26), NSColor(srgbRed: 0.36, green: 0.21, blue: 0.16, alpha: 1))
    fill(CGRect(x: shed.minX + 32, y: shed.minY + 10, width: 16, height: 12), NSColor(srgbRed: 0.85, green: 0.89, blue: 0.86, alpha: 1))
    // Beds, nearer and wider toward the bottom.
    var y = r.maxY
    var height: CGFloat = 30
    var index = 0
    while y > r.minY + r.height * 0.60 {
        let inset = (r.maxY - y) * 0.9 + 10
        let bed = CGRect(x: r.minX + inset, y: y - height, width: r.width - inset * 2, height: height * 0.72)
        let mulched = index % 2 == 0
        fill(bed, mulched ? straw : soil)
        if mulched {
            for stroke in stride(from: bed.minX + 3, to: bed.maxX - 3, by: 5) {
                rule(stroke, bed.midY + sin(stroke) * bed.height * 0.25, stroke + 3,
                     NSColor(srgbRed: 0.70, green: 0.58, blue: 0.34, alpha: 1), width: 0.6)
            }
        } else {
            let spacing = max(7, height * 0.42)
            for x in stride(from: bed.minX + spacing / 2, to: bed.maxX, by: spacing) {
                oval(CGPoint(x: x, y: bed.midY - height * 0.05), spacing * 0.32, height * 0.24,
                     NSColor(srgbRed: 0.28, green: 0.45, blue: 0.30, alpha: 1))
            }
        }
        y -= height
        height *= 0.78
        index += 1
    }
    // A fence along the left.
    for post in stride(from: r.minX + 8, to: r.minX + r.width * 0.26, by: 16) {
        fill(CGRect(x: post, y: r.minY + r.height * 0.52, width: 2.4, height: 26), NSColor(srgbRed: 0.93, green: 0.90, blue: 0.82, alpha: 1))
    }
    for rail in [0.55, 0.62] {
        rule(r.minX, r.minY + r.height * rail, r.minX + r.width * 0.26,
             NSColor(srgbRed: 0.93, green: 0.90, blue: 0.82, alpha: 1), width: 1.6)
    }
    NSGraphicsContext.restoreGraphicsState()
    frame(r, ink, width: 0.5)
}

/// The garden's plots for next year, from above.
func plotMap(in r: CGRect) {
    fill(r, NSColor(srgbRed: 0.91, green: 0.87, blue: 0.77, alpha: 1))
    frame(r, ink, width: 0.5)
    let plotsWidth = r.width * 0.62
    let columns = 4, rows = 4
    let cellWidth = (plotsWidth - 18) / CGFloat(columns), cellHeight = (r.height - 18) / CGFloat(rows)
    let shared: Set<Int> = [6, 11]
    for row in 0..<rows {
        for column in 0..<columns {
            let number = row * columns + column + 1
            let cell = CGRect(
                x: r.minX + 9 + CGFloat(column) * cellWidth + 3, y: r.minY + 9 + CGFloat(row) * cellHeight + 3,
                width: cellWidth - 6, height: cellHeight - 6)
            fill(cell, shared.contains(number)
                 ? NSColor(srgbRed: 0.96, green: 0.85, blue: 0.52, alpha: 1)
                 : NSColor(srgbRed: 0.70, green: 0.82, blue: 0.64, alpha: 1))
            frame(cell, garden, width: 0.5)
            text("\(number)", font("AvenirNext-DemiBold", 9), garden,
                 in: CGRect(x: cell.minX + 4, y: cell.minY + 3, width: 24, height: 12))
        }
    }
    let right = CGRect(x: r.minX + plotsWidth, y: r.minY + 9, width: r.width - plotsWidth - 9, height: r.height - 18)
    // The orchard: two rows of trees.
    for row in 0..<2 {
        for column in 0..<3 {
            let center = CGPoint(x: right.minX + 18 + CGFloat(column) * (right.width - 36) / 2,
                                 y: right.minY + 16 + CGFloat(row) * 30)
            oval(center, 11, 11, NSColor(srgbRed: 0.27, green: 0.45, blue: 0.29, alpha: 1))
            oval(CGPoint(x: center.x - 3, y: center.y - 3), 4, 4, NSColor(srgbRed: 0.38, green: 0.57, blue: 0.38, alpha: 1))
        }
    }
    let greenhouse = CGRect(x: right.minX + 4, y: right.minY + 72, width: right.width - 8, height: 34)
    fill(greenhouse, NSColor(srgbRed: 0.78, green: 0.88, blue: 0.92, alpha: 1))
    frame(greenhouse, sky, width: 0.5)
    text("Greenhouse", font("AvenirNext-Medium", 7.5), sky, in: greenhouse.insetBy(dx: 0, dy: 11), .center)
    let shed = CGRect(x: right.minX + 4, y: greenhouse.maxY + 8, width: (right.width - 14) / 2, height: 26)
    fill(shed, NSColor(srgbRed: 0.62, green: 0.33, blue: 0.25, alpha: 1))
    text("Shed", font("AvenirNext-Medium", 7.5), cream, in: shed.insetBy(dx: 0, dy: 7), .center)
    for bay in 0..<3 {
        fill(CGRect(x: shed.maxX + 6 + CGFloat(bay) * ((right.width - 14) / 2 - 4) / 3, y: shed.minY,
                    width: ((right.width - 14) / 2 - 10) / 3, height: 26), soil)
    }
    for tap in [CGPoint(x: r.minX + plotsWidth / 2, y: r.minY + r.height / 2),
                CGPoint(x: right.midX, y: right.maxY - 6)] {
        oval(tap, 4, 4, sky)
    }
}

func seedPacket(in r: CGRect, _ name: String, _ color: NSColor, picture: (CGRect) -> Void) {
    fill(r, cream)
    fill(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.58), color)
    picture(CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height * 0.58))
    frame(r, ink, width: 0.5)
    text(name, font("Charter-Bold", 9.5), ink, in: CGRect(x: r.minX + 6, y: r.minY + r.height * 0.62, width: r.width - 12, height: 26), .center)
    text("saved 2026", font("Charter-Italic", 7.5), grey, in: CGRect(x: r.minX + 6, y: r.maxY - 16, width: r.width - 12, height: 12), .center)
}

// MARK: - The newsletter (the scan in progress, and the one reviewed)

let newsletter = "2026-11-11 10.15 Millbrook Garden Notes Winter 2026"
let footer = "Millbrook Garden Notes  ·  Winter 2026"

try printPage(output.appendingPathComponent("\(newsletter)/page-1.jpg"), dpi: 200, seed: 1) {
    // Masthead.
    let masthead = CGRect(x: margin, y: 38, width: pageWidth - margin * 2, height: 84)
    fill(masthead, garden)
    text("Millbrook Garden Notes", font("Baskerville-SemiBold", 40), cream,
         in: CGRect(x: masthead.minX + 18, y: masthead.minY + 10, width: masthead.width - 36, height: 50))
    text("THE NEWSLETTER OF THE MILLBROOK COMMUNITY GARDEN", font("AvenirNext-DemiBold", 8.2),
         straw, in: CGRect(x: masthead.minX + 20, y: masthead.minY + 60, width: 330, height: 14), kern: 1.2)
    text("WINTER 2026  ·  ISSUE 31", font("AvenirNext-DemiBold", 8.2), straw,
         in: CGRect(x: masthead.maxX - 200, y: masthead.minY + 60, width: 180, height: 14), .right, kern: 1.2)

    // The picture, and what's inside.
    let picture = CGRect(x: margin, y: 136, width: 352, height: 196)
    gardenPicture(in: picture)
    text("The east beds after the first frost, as the Thursday sketching group saw them.",
         font("Charter-Italic", 8), grey, in: CGRect(x: margin, y: picture.maxY + 4, width: picture.width, height: 12))
    let contents = CGRect(x: picture.maxX + 16, y: picture.minY, width: pageWidth - margin - picture.maxX - 16, height: picture.height)
    fill(contents, leaf)
    text("In this issue", font("Baskerville-SemiBold", 16), garden,
         in: CGRect(x: contents.minX + 12, y: contents.minY + 10, width: contents.width - 24, height: 22))
    let items = [
        ("Putting the beds to sleep", "1"), ("Winter workshops", "2"), ("The plot map for 2027", "2"),
        ("Plot renewals", "2"), ("Seed swap in January", "3"), ("Tool shed rota", "3"),
    ]
    for (index, item) in items.enumerated() {
        let y = contents.minY + 40 + CGFloat(index) * 24
        text(item.0, font("Charter-Roman", 10), ink, in: CGRect(x: contents.minX + 12, y: y, width: contents.width - 40, height: 14))
        text(item.1, font("AvenirNext-DemiBold", 10), garden, in: CGRect(x: contents.maxX - 28, y: y, width: 16, height: 14), .right)
        if index < items.count - 1 {
            rule(contents.minX + 12, y + 17, contents.maxX - 12, garden.withAlphaComponent(0.35), width: 0.4)
        }
    }

    // The lead story.
    text("Putting the beds to sleep", font("Baskerville-SemiBold", 25), ink,
         in: CGRect(x: margin, y: 352, width: pageWidth - margin * 2, height: 32))
    text("Six jobs for the last mild weekends of the year, and why the leaves stay where they fall.",
         font("Charter-Italic", 11.5), grey, in: CGRect(x: margin, y: 386, width: pageWidth - margin * 2, height: 18))
    rule(margin, 410, pageWidth - margin, ink, width: 0.5)
    let gap: CGFloat = 14
    let columnWidth = (pageWidth - margin * 2 - gap * 2) / 3
    let columns = (0..<3).map { CGRect(x: margin + CGFloat($0) * (columnWidth + gap), y: 420, width: columnWidth, height: 322) }
    flow(body([
        (nil, "The frost came early this year, three nights before the harvest supper, and took the last of the beans and the dahlias with it. What it left is a garden that wants putting to bed rather than tidying, and the difference matters: a bare, raked bed in November is a bed that loses its soil to the rain by March."),
        ("Leave the leaves.", "Fallen leaves on the beds are not mess. Spread them a hand deep over anything empty and they keep the rain from beating the surface flat, feed the worms all winter, and are mostly gone by planting time. Wet them down so they don't blow onto the paths."),
        ("Cover what you can.", "Straw, cardboard or an old sheet held down with bricks all do the same job. The straw bales by the shed are for everyone; take what you need and leave a note of the plot number on the board."),
        ("Cut back, but not too far.", "Hollow stems of sunflowers, fennel and the asters are where the ladybirds spend the winter. Cut them to knee height and leave the rest standing until spring."),
        ("Lift the dahlias.", "Once the frost has blackened the leaves, dig the tubers, shake off the soil and dry them upside down for a week in the greenhouse. Store them in a box of dry compost somewhere cool that doesn't freeze."),
        ("Sow the green manure.", "There is still time on the south beds for winter rye and field beans. Broadcast thickly, rake in lightly and water once. Dig it in three weeks before you want the bed in April."),
        ("Empty the water butts halfway.", "A full butt that freezes splits. Leave each about half full, and open the tap on the standpipe by the orchard so it drains; the committee will close it again in March."),
        ("Bring the canes in.", "Bamboo canes left in the ground rot at the foot and split in the frost. Pull them, knock the soil off, and stand them in the rack at the back of the shed, tall ones at the back, so the first person in spring can find a matching set."),
        ("Mind the hedgehogs.", "Before you fork over the compost or move a pile of prunings, look underneath. Two hedgehogs spent last winter under the pallets by the orchard, and the log pile there is theirs again this year, so please leave it be."),
        ("Write it down.", "What grew well, what sulked, and where. The notebook on the shelf by the kettle is for everyone; a line or two now saves a season of guessing when you plan next year's beds in January."),
        (nil, "None of this needs doing in a weekend. Pick one job each visit, and the garden will thank you in spring with dark, crumbly soil that needs nothing more than a fork through it before the first sowings."),
    ]), through: columns, label: "page 1")
    pageFooter(footer, 1)
}

try printPage(output.appendingPathComponent("\(newsletter)/page-2.jpg"), dpi: 200, seed: 2) {
    text("Winter workshops", font("Baskerville-SemiBold", 22), ink, in: CGRect(x: margin, y: 40, width: 400, height: 30))
    text("Free, and open to anyone, plot or no plot. Each runs about two hours; the kettle will be on.",
         font("Charter-Italic", 10.5), grey, in: CGRect(x: margin, y: 70, width: pageWidth - margin * 2, height: 16))
    let bottom = table([
        ["Date", "Workshop", "Where", "Bring"],
        ["Sat 5 Dec", "Pruning apples and pears", "Orchard corner", "Secateurs and gloves"],
        ["Sat 12 Dec", "Wreaths from the hedge trimmings", "Greenhouse", "Nothing, all supplied"],
        ["Sun 10 Jan", "Planning a four-year rotation", "Greenhouse", "Last year's notes"],
        ["Sat 23 Jan", "Sharpening and oiling tools", "Tool shed", "Your bluntest spade"],
        ["Sat 6 Feb", "Starting onions and leeks indoors", "Greenhouse", "Seed trays if you have them"],
        ["Sun 21 Feb", "Building a cold frame", "East beds", "Old windows welcome"],
    ], widths: [70, 196, 104, 154], at: CGPoint(x: margin, y: 96))
    rule(margin, bottom + 16, pageWidth - margin, ink, width: 0.5)

    text("The plot map for 2027", font("Baskerville-SemiBold", 22), ink,
         in: CGRect(x: margin, y: bottom + 28, width: 400, height: 30))
    let map = CGRect(x: margin, y: bottom + 66, width: 330, height: 236)
    plotMap(in: map)
    let legend: [(NSColor, String)] = [
        (NSColor(srgbRed: 0.70, green: 0.82, blue: 0.64, alpha: 1), "Members' plots"),
        (NSColor(srgbRed: 0.96, green: 0.85, blue: 0.52, alpha: 1), "Shared beds: herbs and cut flowers"),
        (NSColor(srgbRed: 0.27, green: 0.45, blue: 0.29, alpha: 1), "Orchard: apples, pears, a quince"),
        (soil, "Compost bays: turn left to right"),
        (sky, "Standpipes"),
    ]
    for (index, entry) in legend.enumerated() {
        let y = map.maxY + 10 + CGFloat(index / 3) * 15
        let x = margin + CGFloat(index % 3) * 178
        fill(CGRect(x: x, y: y + 2, width: 9, height: 9), entry.0)
        text(entry.1, font("Charter-Roman", 8.4), ink, in: CGRect(x: x + 14, y: y, width: 156, height: 12))
    }
    let side = CGRect(x: map.maxX + 16, y: map.minY, width: pageWidth - margin - map.maxX - 16, height: 300)
    flow(body([
        ("Plot renewals.", "Renewal forms are in the box by the shed door and are due back by the last Saturday in January. The fee is unchanged, and no one who wants to keep growing will lose a plot for being unable to pay it: have a word with any committee member."),
        ("Two shared beds.", "Plots 6 and 11 become shared beds next year, for herbs and for flowers to cut. Anyone may pick from them; we ask only that you help weed them once a month."),
        ("The waiting list", "has nine names on it. If you will not need all of your plot next year, half plots are welcome and make two gardeners happy."),
    ], size: 9.2), through: [side], label: "page 2 side")

    // Rain at the garden, by month, beside the long-run average.
    let chartTop = map.maxY + 59
    rule(margin, chartTop - 12, pageWidth - margin, ink, width: 0.5)
    text("Rain at the garden this year", font("Baskerville-SemiBold", 18), ink,
         in: CGRect(x: margin, y: chartTop, width: 360, height: 24))
    text("Inches a month, from the gauge by the greenhouse. The pale bars are the average since the garden began.",
         font("Charter-Italic", 9.5), grey, in: CGRect(x: margin, y: chartTop + 26, width: pageWidth - margin * 2, height: 14))
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov"]
    let rain: [CGFloat] = [3.4, 2.9, 3.8, 3.1, 2.6, 1.9, 1.2, 1.6, 2.8, 4.6, 3.9]
    let usual: [CGFloat] = [3.1, 2.7, 3.2, 3.0, 2.9, 2.4, 2.1, 2.3, 2.9, 3.5, 3.6]
    let plot = CGRect(x: margin + 24, y: chartTop + 46, width: pageWidth - margin * 2 - 24, height: 88)
    for inches in stride(from: 0, through: 5, by: 1) {
        let y = plot.maxY - plot.height * CGFloat(inches) / 5
        rule(plot.minX, y, plot.maxX, grey.withAlphaComponent(inches == 0 ? 0.8 : 0.25), width: 0.4)
        text("\(inches)", font("AvenirNext-Medium", 7.5), grey, in: CGRect(x: margin, y: y - 6, width: 16, height: 10), .right)
    }
    let slot = plot.width / CGFloat(months.count)
    for (index, month) in months.enumerated() {
        let x = plot.minX + slot * CGFloat(index)
        let usualHeight = plot.height * usual[index] / 5, rainHeight = plot.height * rain[index] / 5
        fill(CGRect(x: x + slot * 0.18, y: plot.maxY - usualHeight, width: slot * 0.34, height: usualHeight), leaf)
        fill(CGRect(x: x + slot * 0.44, y: plot.maxY - rainHeight, width: slot * 0.34, height: rainHeight), sky)
        text(month, font("AvenirNext-Medium", 7.5), grey, in: CGRect(x: x, y: plot.maxY + 4, width: slot, height: 10), .center)
    }
    pageFooter(footer, 2)
}

try printPage(output.appendingPathComponent("\(newsletter)/page-3.jpg"), dpi: 200, seed: 3) {
    let band = CGRect(x: margin, y: 40, width: pageWidth - margin * 2, height: 214)
    fill(band, cream)
    frame(band, terracotta, width: 1.2)
    text("Seed Swap", font("Futura-Bold", 58), terracotta, in: CGRect(x: band.minX, y: band.minY + 14, width: band.width, height: 72), .center)
    text("SATURDAY 30 JANUARY  ·  10 UNTIL 1  ·  IN THE GREENHOUSE", font("AvenirNext-DemiBold", 10.5), ink,
         in: CGRect(x: band.minX, y: band.minY + 86, width: band.width, height: 16), .center, kern: 1.4)
    let packets: [(String, NSColor, (CGRect) -> Void)] = [
        ("Cherry tomato", terracotta, { r in
            for (dx, dy) in [(-12.0, 4.0), (8.0, -6.0), (10.0, 12.0)] {
                oval(CGPoint(x: r.midX + dx, y: r.midY + dy), 11, 11, NSColor(srgbRed: 0.90, green: 0.36, blue: 0.24, alpha: 1))
            }
            oval(CGPoint(x: r.midX - 2, y: r.midY - 12), 7, 3, NSColor(srgbRed: 0.30, green: 0.50, blue: 0.28, alpha: 1))
        }),
        ("Runner bean", garden, { r in
            for i in 0..<3 {
                let path = NSBezierPath(roundedRect: CGRect(x: r.midX - 26 + CGFloat(i) * 18, y: r.midY - 18, width: 12, height: 38), xRadius: 6, yRadius: 6)
                NSColor(srgbRed: 0.62, green: 0.80, blue: 0.45, alpha: 1).setFill()
                path.fill()
            }
        }),
        ("Calendula", NSColor(srgbRed: 0.88, green: 0.62, blue: 0.20, alpha: 1), { r in
            for petal in 0..<10 {
                let angle = CGFloat(petal) / 10 * .pi * 2
                oval(CGPoint(x: r.midX + cos(angle) * 13, y: r.midY + sin(angle) * 13), 7, 7, NSColor(srgbRed: 0.99, green: 0.80, blue: 0.30, alpha: 1))
            }
            oval(CGPoint(x: r.midX, y: r.midY), 8, 8, NSColor(srgbRed: 0.62, green: 0.36, blue: 0.12, alpha: 1))
        }),
        ("Lettuce mix", NSColor(srgbRed: 0.36, green: 0.55, blue: 0.33, alpha: 1), { r in
            for (dx, size) in [(-14.0, 14.0), (14.0, 14.0), (0.0, 17.0)] {
                oval(CGPoint(x: r.midX + dx, y: r.midY + 4), size, size * 0.8, NSColor(srgbRed: 0.72, green: 0.87, blue: 0.52, alpha: 1))
            }
        }),
    ]
    let packetWidth: CGFloat = 104, spacing = (band.width - packetWidth * 4) / 5
    for (index, packet) in packets.enumerated() {
        seedPacket(in: CGRect(x: band.minX + spacing + CGFloat(index) * (packetWidth + spacing), y: band.minY + 112, width: packetWidth, height: 90),
                   packet.0, packet.1, picture: packet.2)
    }

    text("How it works", font("Baskerville-SemiBold", 18), ink, in: CGRect(x: margin, y: 276, width: 250, height: 24))
    let steps = [
        "Bring seed you saved yourself, or packets you won't use, in envelopes marked with what it is and the year.",
        "Leave them on the long bench, sorted by kind: beans and peas, roots, leaves, flowers, fruiting crops.",
        "Take whatever you will grow. Bringing nothing is fine; there is always more than we need.",
        "Write a line in the book about how each variety did for you, so next year's growers know.",
    ]
    var y: CGFloat = 306
    for (index, step) in steps.enumerated() {
        oval(CGPoint(x: margin + 8, y: y + 7), 8, 8, terracotta)
        text("\(index + 1)", font("AvenirNext-Bold", 9), cream, in: CGRect(x: margin, y: y + 1, width: 16, height: 12), .center)
        y += text(step, font("Charter-Roman", 9.8), ink, in: CGRect(x: margin + 24, y: y, width: 230, height: 60), leading: 1.4) + 8
    }

    let rotaX: CGFloat = 330
    text("Tool shed rota", font("Baskerville-SemiBold", 18), ink, in: CGRect(x: rotaX, y: 276, width: 220, height: 24))
    _ = table([
        ["Weeks of", "Plots", "Job"],
        ["7 Dec", "1 to 4", "Sweep, check the first aid box"],
        ["14 Dec", "5 to 8", "Oil the hand tools"],
        ["4 Jan", "9 to 12", "Tidy the pots and canes"],
        ["11 Jan", "13 to 16", "Clean the wheelbarrows"],
        ["18 Jan", "1 to 4", "Sort the seed tins"],
        ["25 Jan", "5 to 8", "Sweep, check the first aid box"],
    ], widths: [52, 50, 136], at: CGPoint(x: rotaX, y: 306), rowHeight: 21, size: 8.6)

    rule(margin, 500, pageWidth - margin, ink, width: 0.5)
    text("From the committee", font("Baskerville-SemiBold", 18), ink, in: CGRect(x: margin, y: 512, width: 300, height: 24))
    let gap: CGFloat = 14, width = (pageWidth - margin * 2 - gap) / 2
    flow(body([
        (nil, "Thank you to everyone who came to the harvest supper. We cooked eleven kinds of squash, ran out of bread twice and raised enough for a second water butt by the orchard, which goes in before the spring."),
        ("The greenhouse heater", "goes on only below freezing, to keep the overwintering geraniums and the citrus alive; please don't turn it up. Seed trays started inside in February may share the warm bench."),
        ("Bonfires", "are not allowed, by our lease and out of kindness to the neighbours. Woody prunings go in the cage by the gate, and the chipper comes on the first Saturday of every month."),
        ("Paths", "between plots are everyone's. Keep yours clear and mown in summer, and wide enough for a wheelbarrow at least. When the grass stops growing, a layer of wood chip from the cage keeps the mud down."),
        (nil, "Questions, ideas or a spare hour on a Saturday? Leave a note in the box by the shed door. We read every one at the monthly meeting, and the minutes go up on the board the week after."),
    ], size: 9.4), through: [
        CGRect(x: margin, y: 542, width: width, height: 204),
        CGRect(x: margin + width + gap, y: 542, width: width, height: 204),
    ], label: "page 3")
    pageFooter(footer, 3)
}

// MARK: - Older scans, listed in the sidebar

try printPage(output.appendingPathComponent("2026-10-29 18.40 Seed-Saving Workshop Handout/page-1.jpg"), dpi: 150, seed: 4) {
    text("Saving Your Own Seed", font("Baskerville-SemiBold", 30), garden, in: CGRect(x: margin, y: 50, width: 500, height: 40))
    text("Handout for the October workshop. Keep it with your seed tin.", font("Charter-Italic", 11.5), grey,
         in: CGRect(x: margin, y: 92, width: 500, height: 18))
    rule(margin, 118, pageWidth - margin, garden, width: 1)
    let steps = [
        ("Choose the best plants, not the leftovers.", "Mark the healthiest, truest plants early with a twist of wool, and let them alone."),
        ("Let the seed ripen on the plant.", "Beans and peas rattle in their pods; lettuce goes to fluff; tomatoes are past eating ripe."),
        ("Clean it.", "Dry seed is rubbed out of its pods over a tray. Wet seed is rinsed in a sieve and spread on a plate."),
        ("Dry it thoroughly.", "A week or two somewhere airy, out of the sun, until a bean shatters rather than dents under a hammer."),
        ("Label everything.", "What it is, where it came from, and the year. Unlabelled seed is a guessing game in April."),
        ("Store it cool and dry.", "Paper envelopes in a tin with a sachet of dried rice, in the coolest room you have."),
    ]
    var y: CGFloat = 136
    for (index, step) in steps.enumerated() {
        text("\(index + 1)", font("Baskerville-SemiBold", 26), terracotta, in: CGRect(x: margin, y: y - 6, width: 24, height: 34))
        text(step.0, font("Charter-Bold", 11), ink, in: CGRect(x: margin + 30, y: y, width: 480, height: 16))
        y += text(step.1, font("Charter-Roman", 10.5), ink, in: CGRect(x: margin + 30, y: y + 16, width: 480, height: 40)) + 30
    }
    text("How long seed keeps", font("Baskerville-SemiBold", 18), garden, in: CGRect(x: margin, y: y + 6, width: 300, height: 24))
    _ = table([
        ["Crop", "Years", "Crop", "Years"],
        ["Beans and peas", "3", "Onions and leeks", "1"],
        ["Tomatoes", "4", "Lettuce", "3"],
        ["Squash", "5", "Carrots", "2"],
        ["Beetroot", "4", "Calendula", "3"],
    ], widths: [160, 102, 160, 102], at: CGPoint(x: margin, y: y + 36), rowHeight: 22, size: 10)
    pageFooter("Millbrook Community Garden  ·  Workshop notes", 1)
}

try printPage(output.appendingPathComponent("2026-10-14 09.12 Cedar Hollow Cycling Club Autumn Rides/page-1.jpg"), dpi: 150, seed: 5) {
    let band = CGRect(x: margin, y: 40, width: pageWidth - margin * 2, height: 70)
    fill(band, sky)
    text("Cedar Hollow Cycling Club", font("Futura-Bold", 26), .white, in: CGRect(x: band.minX + 16, y: band.minY + 10, width: 440, height: 34))
    text("AUTUMN RIDES  ·  EVERY SUNDAY  ·  LEAVING THE STATION CAFE AT 8.30", font("AvenirNext-DemiBold", 8.5),
         NSColor(white: 1, alpha: 0.85), in: CGRect(x: band.minX + 18, y: band.minY + 46, width: 480, height: 14), kern: 1)
    let bottom = table([
        ["Date", "Ride", "Miles", "Climb", "Pace"],
        ["Sun 18 Oct", "Reservoir loop", "34", "1,200 ft", "Steady"],
        ["Sun 25 Oct", "Three bridges", "41", "900 ft", "Steady"],
        ["Sun 1 Nov", "Hill climb and coffee", "28", "2,100 ft", "Easy, with regrouping"],
        ["Sun 8 Nov", "River path out and back", "46", "400 ft", "Brisk"],
        ["Sun 15 Nov", "Orchard lanes", "37", "1,050 ft", "Steady"],
        ["Sun 22 Nov", "Mud and leaves (gravel)", "24", "800 ft", "Easy"],
        ["Sun 29 Nov", "Last ride and lunch", "30", "700 ft", "Social"],
    ], widths: [78, 190, 50, 72, 134], at: CGPoint(x: margin, y: 132), rowHeight: 24, size: 10,
       header: sky, tint: NSColor(srgbRed: 0.88, green: 0.92, blue: 0.96, alpha: 1))
    text("Reservoir loop: the climb", font("Baskerville-SemiBold", 17), ink, in: CGRect(x: margin, y: bottom + 26, width: 400, height: 24))
    let chart = CGRect(x: margin, y: bottom + 58, width: pageWidth - margin * 2, height: 150)
    frame(chart, grey, width: 0.4)
    var profile = [CGPoint(x: chart.minX, y: chart.maxY)]
    for step in 0...80 {
        let t = CGFloat(step) / 80
        let height = 0.25 + 0.35 * sin(t * .pi * 1.3) + 0.12 * sin(t * .pi * 7) + 0.18 * t
        profile.append(CGPoint(x: chart.minX + chart.width * t, y: chart.maxY - chart.height * height * 0.95))
    }
    profile.append(CGPoint(x: chart.maxX, y: chart.maxY))
    polygon(profile, NSColor(srgbRed: 0.70, green: 0.80, blue: 0.90, alpha: 1))
    for (index, label) in ["Station", "Dam", "Ridge top", "Village", "Station"].enumerated() {
        text(label, font("AvenirNext-Medium", 8), grey,
             in: CGRect(x: chart.minX + chart.width * CGFloat(index) / 4 - 30, y: chart.maxY + 4, width: 60, height: 12), .center)
    }
    text("Helmets on every ride. Lights from November. If the forecast says ice, the ride is a cafe stop.",
         font("Charter-Italic", 10.5), grey, in: CGRect(x: margin, y: chart.maxY + 30, width: 520, height: 16))
}

try printPage(output.appendingPathComponent("2026-09-26 11.30 Orchard Pressing Day Flyer/page-1.jpg"), dpi: 150, seed: 6) {
    text("Pressing Day", font("Superclarendon-Bold", 54), terracotta,
         in: CGRect(x: margin, y: 60, width: pageWidth - margin * 2, height: 70), .center)
    text("Bring your apples. Take home juice.", font("Charter-Italic", 18), ink,
         in: CGRect(x: margin, y: 136, width: pageWidth - margin * 2, height: 26), .center)
    let colours = [
        NSColor(srgbRed: 0.80, green: 0.22, blue: 0.18, alpha: 1), NSColor(srgbRed: 0.58, green: 0.72, blue: 0.28, alpha: 1),
        NSColor(srgbRed: 0.88, green: 0.62, blue: 0.22, alpha: 1), NSColor(srgbRed: 0.72, green: 0.18, blue: 0.20, alpha: 1),
        NSColor(srgbRed: 0.66, green: 0.78, blue: 0.34, alpha: 1),
    ]
    for (index, colour) in colours.enumerated() {
        let center = CGPoint(x: 140 + CGFloat(index) * 83, y: 250 + (index % 2 == 0 ? 0 : 18))
        oval(center, 34, 31, colour)
        oval(CGPoint(x: center.x - 11, y: center.y - 10), 8, 6, NSColor(white: 1, alpha: 0.25))
        fill(CGRect(x: center.x - 1.5, y: center.y - 44, width: 3, height: 14), soil)
        oval(CGPoint(x: center.x + 9, y: center.y - 38), 9, 4, garden)
    }
    let lines = [
        "Saturday 3 October, from ten until the apples run out",
        "In the orchard corner of the community garden",
        "Bring clean bottles with lids, and a bag of windfalls if you have them",
        "The press and the scratter are the garden's; everyone takes a turn",
    ]
    var y: CGFloat = 340
    for line in lines {
        text(line, font("Charter-Roman", 14), ink, in: CGRect(x: margin, y: y, width: pageWidth - margin * 2, height: 22), .center)
        y += 32
    }
    rule(160, y + 10, pageWidth - 160, terracotta, width: 1)
    text("No apples? Come anyway: there are always more than enough.", font("Charter-Italic", 12), grey,
         in: CGRect(x: margin, y: y + 24, width: pageWidth - margin * 2, height: 18), .center)
}
