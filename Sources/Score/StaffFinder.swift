import CoreGraphics
import Foundation

/// Finds the staves in a photo of a score, and follows each of their lines
/// from end to end to a fraction of a pixel.
nonisolated struct StaffFinder {
    struct Staff {
        /// The height of each of the five lines at every column, NaN where it
        /// can't be told: under a notehead, say, or a beam.
        var lines: [[Double]]
        var left: Int
        var right: Int
        /// Between one line and the next, in pixels.
        var spacing: Double
    }

    /// Everything here is measured in a copy of the photo scaled to put about
    /// this many pixels between staff lines, whatever took the photo.
    private static let workingSpacing = 20.0

    let image: GrayImage
    /// The copy's size over the photo's.
    let scale: Double
    let staves: [Staff]

    /// Whether the staves run up and down the photo, and how many pixels of it
    /// lie between their lines; nil when it has no staves.
    static func survey(_ photo: CGImage) -> (isSideways: Bool, spacing: Double)? {
        let longSide = Double(max(photo.width, photo.height))
        var best: (count: Int, isSideways: Bool, spacing: Double) = (3, false, 0)
        for size in [1500.0, 2800, 5200] where size < 3.2 * longSide {
            let scale = size / longSide
            guard let upright = GrayImage(photo, scale: scale) else { continue }
            for isSideways in [false, true] {
                let image = isSideways ? upright.turnedClockwise : upright
                let found = stride(from: image.width / 80, to: image.width, by: image.width / 40)
                    .flatMap { seeds(in: image, column: $0) }
                if found.count > best.count {
                    let spacings = found.map { ($0[4] - $0[0]) / 4 }.sorted()
                    best = (found.count, isSideways, spacings[spacings.count / 2] / scale)
                }
            }
        }
        return best.spacing > 0 ? (best.isSideways, best.spacing) : nil
    }

    /// - Parameter spacing: from `survey`. The photo has to be turned so that
    ///   its staves run across it.
    init?(_ photo: CGImage, spacing: Double) {
        let scale = Self.workingSpacing / spacing
        guard let image = GrayImage(photo, scale: scale) else { return nil }
        self.image = image
        self.scale = scale

        // Start from the columns that show the most staves, and take from
        // each those not followed already.
        let columns = stride(from: 12, to: image.width - 12, by: max(8, image.width / 150))
            .map { ($0, Self.seeds(in: image, column: $0)) }
            .sorted { $0.1.count > $1.1.count }
        var staves: [Staff] = []
        for (column, seeds) in columns {
            for seed in seeds {
                let isKnown = staves.contains { staff in
                    guard staff.left - 60 < column, column < staff.right + 60 else { return false }
                    // Any one line will do: the others may be under notes.
                    return zip(staff.lines, seed).contains { line, start in
                        guard let y = Self.height(of: line, near: column) else { return false }
                        return abs(y - start) < 2.5 * staff.spacing
                    }
                }
                if !isKnown, let staff = Self.follow(seed, from: column, in: image) {
                    staves.append(staff)
                }
            }
        }
        self.staves = staves
    }

    /// The staves a column crosses: five thin dark marks, evenly spaced.
    private static func seeds(in image: GrayImage, column x: Int) -> [[Double]] {
        guard image.height > 60 else { return [] }
        var marks: [Double] = []
        var y = 14
        while y < image.height - 15 {
            let value = image[x, y]
            guard value < 215 else { y += 1; continue }
            var white = 0
            for near in (y - 14)...(y + 14) { white = max(white, image[x, near]) }
            guard white > 50, value * 100 < 78 * white else { y += 1; continue }
            var end = y
            var mass = 0.0, moment = 0.0
            while end < image.height - 15, image[x, end] * 100 < 85 * white {
                let ink = Double(white - image[x, end])
                mass += ink
                moment += ink * Double(end)
                end += 1
            }
            if end - y <= 5, mass > 0 { marks.append(moment / mass) }
            y = end + 1
        }
        var found: [[Double]] = []
        var i = 0
        while i + 4 < marks.count {
            let five = Array(marks[i..<(i + 5)])
            let spacing = (five[4] - five[0]) / 4
            let isEven = (0..<4).allSatisfy {
                abs(five[$0 + 1] - five[$0] - spacing) < 0.1 * spacing
            }
            if isEven, spacing > 11, spacing < 40 {
                found.append(five)
                i += 5
            } else {
                i += 1
            }
        }
        return found
    }

    /// Follows a staff's five lines both ways from a column.
    private static func follow(
        _ seed: [Double], from column: Int, in image: GrayImage
    ) -> Staff? {
        let spacing = (seed[4] - seed[0]) / 4
        // Which way it's heading, from where the same staff is a little
        // further along.
        var slope = 0.0
        for ahead in [10, -10, 20, -20] where column + ahead > 2 && column + ahead < image.width - 3 {
            let there = seeds(in: image, column: column + ahead)
                .min { abs($0[2] - seed[2]) < abs($1[2] - seed[2]) }
            if let there, abs(there[2] - seed[2]) < 0.45 * spacing {
                slope = (there[2] - seed[2]) / Double(ahead)
                break
            }
        }
        // The five go together: one that's hidden for a while turns as the
        // others do, which near the binding can be sharply.
        let patience = Int(5 * spacing)
        var lines = [[Double]](
            repeating: [Double](repeating: .nan, count: image.width), count: 5)
        for direction in [1, -1] {
            var heights = seed
            var steps = [Double](repeating: slope * Double(direction), count: 5)
            var missed = 0
            var x = column
            while missed < patience {
                x += direction
                guard x > 2, x < image.width - 3 else { break }
                var isSeen = [Bool](repeating: false, count: 5)
                for i in 0..<5 {
                    heights[i] += steps[i]
                    guard let seen = centre(of: heights[i], column: x, in: image) else { continue }
                    let error = seen - heights[i]
                    guard abs(error) < 2.5 else { continue }
                    heights[i] += 0.22 * error
                    steps[i] += 0.02 * error
                    lines[i][x] = seen
                    isSeen[i] = true
                }
                let seenSteps = (0..<5).filter { isSeen[$0] }.map { steps[$0] }
                missed = seenSteps.count >= 2 ? 0 : missed + 1
                guard seenSteps.count >= 2 else { continue }
                let together = seenSteps.reduce(0, +) / Double(seenSteps.count)
                for i in 0..<5 where !isSeen[i] { steps[i] += 0.2 * (together - steps[i]) }
            }
        }

        // It's a staff only as far as most of its lines go on together.
        let bin = Int(spacing)
        func isStaff(_ start: Int) -> Bool {
            lines.count { line in
                (start..<min(start + bin, image.width)).count { !line[$0].isNaN } > bin / 4
            } >= 3
        }
        var left = column, right = column
        for direction in [1, -1] {
            var gap = 0
            var start = column
            while gap < 6 {
                start += direction * bin
                guard start >= 0, start < image.width else { break }
                gap = isStaff(start) ? 0 : gap + 1
                guard gap == 0 else { continue }
                if direction == 1 {
                    right = min(start + bin, image.width) - 1
                } else {
                    left = start
                }
            }
        }
        guard Double(right - left) > 12 * spacing else { return nil }
        for i in lines.indices {
            for x in 0..<image.width where x < left || x > right { lines[i][x] = .nan }
        }
        return Staff(lines: lines, left: left, right: right, spacing: spacing)
    }

    /// The middle of the thin dark line near `y`. nil where something else is
    /// there too, which would pull it off centre.
    private static func centre(of y: Double, column x: Int, in image: GrayImage) -> Double? {
        let middle = Int(y.rounded())
        guard middle > 11, middle < image.height - 12 else { return nil }
        var white = 0
        for near in (middle - 8)...(middle + 8) { white = max(white, image[x, near]) }
        guard white > 50 else { return nil }
        func ink(_ offset: Int) -> Double {
            0.94 * Double(white) - Double(image[x, middle + offset])
        }
        var peak = 0
        for offset in -3...3 where ink(offset) > ink(peak) { peak = offset }
        let most = ink(peak)
        guard most > 0.14 * Double(white) else { return nil }
        for (offset, share) in [(3, 0.3), (4, 0.25)] {
            if ink(peak - offset) > share * most || ink(peak + offset) > share * most {
                return nil
            }
        }
        var mass = 0.0, moment = 0.0
        for offset in (peak - 2)...(peak + 2) {
            let amount = max(0, ink(offset))
            mass += amount
            moment += amount * Double(offset)
        }
        return Double(middle) + moment / mass
    }

    private static func height(of line: [Double], near x: Int) -> Double? {
        for away in 0..<60 {
            if x + away < line.count, !line[x + away].isNaN { return line[x + away] }
            if x - away >= 0, !line[x - away].isNaN { return line[x - away] }
        }
        return nil
    }

    // MARK: - What the fit goes by

    /// Points along the staves' lines, and along the strokes that cross them,
    /// in the photo's pixels.
    func sightings(on staves: [Staff]) -> [ScoreFit.Sighting] {
        var result: [ScoreFit.Sighting] = []
        var line = 0
        func add(_ x: Double, _ y: Double, isBar: Bool) {
            result.append(
                .init(
                    x: (x + 0.5) / scale - 0.5, y: (y + 0.5) / scale - 0.5, line: line,
                    isBar: isBar))
        }
        // A bar line leans by as much as the photo is turned, give or take the
        // perspective.
        let slopes = staves.compactMap { staff -> Double? in
            let third = (staff.right - staff.left) / 3
            guard let a = Self.height(of: staff.lines[2], near: staff.left + third),
                let b = Self.height(of: staff.lines[2], near: staff.right - third)
            else { return nil }
            return (b - a) / Double(third)
        }.sorted()
        let lean = slopes.isEmpty ? 0 : -slopes[slopes.count / 2]
        for staff in staves {
            let bin = max(16, (staff.right - staff.left) / 44)
            for heights in staff.lines {
                for start in stride(from: staff.left, to: staff.right, by: bin) {
                    let points = (start..<min(start + bin, heights.count))
                        .filter { !heights[$0].isNaN }.map { (Double($0), heights[$0]) }
                    if let point = Self.average(points, atLeast: bin / 3) {
                        add(point.x, point.y, isBar: false)
                    }
                }
                line += 1
            }
            for stroke in strokes(across: staff, leaning: lean) {
                for (x, y) in stroke { add(x, y, isBar: true) }
                line += 1
            }
        }
        return result
    }

    /// The middle of a short stretch of line, leaving out what strays from it.
    private static func average(
        _ points: [(Double, Double)], atLeast count: Int
    ) -> (x: Double, y: Double)? {
        guard points.count >= count, count > 1 else { return nil }
        func means(_ p: [(Double, Double)]) -> (x: Double, y: Double) {
            let n = Double(p.count)
            return (p.reduce(0) { $0 + $1.0 } / n, p.reduce(0) { $0 + $1.1 } / n)
        }
        let all = means(points)
        var across = 0.0, along = 0.0
        for (x, y) in points {
            along += (x - all.x) * (x - all.x)
            across += (x - all.x) * (y - all.y)
        }
        let slope = across / max(along, 1e-9)
        let kept = points.filter { abs($0.1 - all.y - slope * ($0.0 - all.x)) < 0.6 }
        return kept.count >= count ? means(kept) : nil
    }

    /// Bar lines, and any stem as long: whatever inks all four spaces of a
    /// staff in one thin upright stroke. Each is given by its middle in each
    /// space.
    private func strokes(across staff: Staff, leaning lean: Double) -> [[(Double, Double)]] {
        var found: [[(Double, Double)]] = []
        var x = max(20, staff.left - 6)
        let end = min(image.width - 20, staff.right + 6)
        while x < end {
            defer { x += 1 }
            guard let top = Self.height(of: staff.lines[0], near: x),
                let bottom = Self.height(of: staff.lines[4], near: x),
                top > 6, bottom < Double(image.height - 6)
            else { continue }
            let space = (bottom - top) / 4
            guard space > 8, space < 40 else { continue }
            func row(_ position: Double) -> Int { Int((top + space * position).rounded()) }
            var paper = 0
            for near in (x - 12)...(x + 12) { paper = max(paper, image[near, row(1.5)]) }
            for angle in [0, 0.03, -0.03, 0.06, -0.06] {
                func column(_ position: Double) -> Int {
                    x + Int((space * (position - 2) * (lean + angle)).rounded())
                }
                let isInked = (0..<4).allSatisfy { gap in
                    [0.3, 0.5, 0.7].allSatisfy {
                        let position = Double(gap) + $0
                        let across = min(max(column(position), 0), image.width - 1)
                        return image[across, row(position)] * 100 < 66 * paper
                    }
                }
                guard isInked else { continue }
                let stroke = (0..<4).compactMap { gap in
                    middle(
                        ofStrokeNear: column(Double(gap) + 0.5), row: row(Double(gap) + 0.5),
                        leaning: lean + angle, paper: paper)
                }
                if stroke.count == 4 { found.append(stroke) }
                x += 12
                break
            }
        }
        return found
    }

    /// The middle of an upright stroke at one height. nil if it's too thick to
    /// be a bar line.
    private func middle(
        ofStrokeNear x: Int, row: Int, leaning lean: Double, paper: Int
    ) -> (Double, Double)? {
        guard x > 6, x < image.width - 8 else { return nil }
        var mass = 0.0, moment = 0.0
        for offset in -5...6 {
            var ink = 0.0
            for near in -3...3 {
                let across = x + offset + Int((Double(near) * lean).rounded())
                guard across >= 0, across < image.width else { return nil }
                ink += 0.93 * Double(paper) - Double(image[across, row + near])
            }
            ink = max(0, ink)
            mass += ink
            moment += ink * Double(offset)
        }
        guard mass > 0, mass < 32 * Double(paper) else { return nil }
        return (Double(x) + moment / mass, Double(row))
    }

    // MARK: - Pages

    /// The staves of each page in the photo, left to right, and how far across
    /// the photo the page can reach. A spread's two pages are told apart by
    /// the strip down the middle that no staff crosses.
    var pages: [(staves: [Staff], reach: ClosedRange<Double>)] {
        let whole = 0...(Double(image.width) / scale)
        guard staves.count >= 6 else { return staves.isEmpty ? [] : [(staves, whole)] }
        let byLeft = staves.sorted { $0.left < $1.left }
        var rightmost = 0
        for (i, staff) in byLeft.enumerated() {
            if i >= 3, byLeft.count - i >= 3, Double(staff.left - rightmost) > 2 * staff.spacing {
                let sides = [Array(byLeft[..<i]), Array(byLeft[i...])]
                let gutter = Double(darkestColumn(from: rightmost, to: staff.left)) / scale
                let kept = zip(sides, [0...gutter, gutter...whole.upperBound])
                    .filter { isWholePage($0.0, besides: sides) }
                return kept.map { (staves: $0.0, reach: $0.1) }
            }
            rightmost = max(rightmost, staff.right)
        }
        return [(staves, whole)]
    }

    /// False for the slice of the facing page that shows when a photo is of
    /// one page.
    private func isWholePage(_ side: [Staff], besides sides: [[Staff]]) -> Bool {
        func width(_ staves: [Staff]) -> Int { staves.map { $0.right - $0.left }.max() ?? 0 }
        let isCutOff = side.count { $0.left < 12 || $0.right > image.width - 12 } > side.count / 2
        let widest = sides.map(width).max() ?? 0
        return !isCutOff && width(side) * 10 > 6 * widest
    }

    /// Where the binding's shadow is deepest, or the middle if it has none.
    private func darkestColumn(from left: Int, to right: Int) -> Int {
        let rows = stride(from: image.height / 5, to: image.height * 4 / 5, by: 7)
        let levels = (left...right).map { x in
            rows.reduce(0.0) { $0 + Double(image[min(x, image.width - 1), $1]) }
        }
        guard let least = levels.min(), let most = levels.max(), least < 0.85 * most else {
            return (left + right) / 2
        }
        return left + levels.firstIndex(of: least)!
    }
}
