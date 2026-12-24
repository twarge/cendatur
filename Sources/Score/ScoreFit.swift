import Foundation

/// Finds the page's shape from its staves: the bend, and the camera's pose,
/// that make every staff line level and every bar line upright once flat.
///
/// Staff lines do more than show which way is level. The more of the photo the
/// page's height fills, the nearer the paper is there, so together they
/// measure its distance all the way across.
nonisolated struct ScoreFit {
    /// A point seen on a staff line or bar line. Which line matters, but not
    /// where on the page it should be.
    struct Sighting {
        var x: Double
        var y: Double
        var line: Int
        var isBar = false
    }

    let camera: PageCamera
    let page: BentPage
    /// How far the lines are from straight once flat, root mean square, in
    /// pixels of the photo.
    let residual: Double

    func flat(x: Double, y: Double) -> (u: Double, v: Double) {
        page.flat(from: camera.position, along: camera.ray(x, y))
    }

    func pixel(u: Double, v: Double) -> (x: Double, y: Double) {
        camera.pixel(of: page.point(u, v))
    }

    // Where each unknown sits in the list the solver works on, scaled so that
    // a step of the same size means about as much in each.
    private enum Unknown {
        static let sideways = 0
        static let roll = 1
        static let tilt = 2
        static let skew = 3
        static let taper = 4
        static let focal = 5
        static let slopes = 6
    }

    /// - Parameters:
    ///   - focal: in pixels.
    ///   - fitsFocal: the focal length is only a guess, to be improved on.
    ///   - scale: the photo's pixels per nominal millimetre.
    /// - Returns: nil when there's nothing to fit.
    init?(
        _ sightings: [Sighting], focal: Double, fitsFocal: Bool,
        centre: (x: Double, y: Double), scale: Double
    ) {
        guard sightings.count > 60, let left = sightings.map(\.x).min(),
            let right = sightings.map(\.x).max(), right - left > 40 * scale
        else { return nil }
        let width = (right - left) / scale

        // The page's slope at these places, with a smooth curve between. They
        // crowd toward both sides, as either can be the binding.
        let inside = [
            0, 0.03, 0.06, 0.10, 0.15, 0.22, 0.32, 0.45, 0.58, 0.69, 0.78, 0.85, 0.90, 0.945,
            0.985, 1.03, 1.10,
        ]
        let nodes = [-40] + inside.map { $0 * width } + [1.25 * width + 40]
        let range = nodes.first!...nodes.last!

        func build(_ p: [Double]) -> (PageCamera, BentPage) {
            let f = focal * (1 + p[Unknown.focal])
            let camera = PageCamera(
                focal: f, centre: centre,
                position: Vector(p[Unknown.sideways] * 100, 0, f / scale),
                roll: p[Unknown.roll], tilt: p[Unknown.tilt])
            let curve = Self.curve(through: Array(p[Unknown.slopes...]), at: nodes)
            let page = BentPage(
                taper: p[Unknown.taper] / 1000, skew: p[Unknown.skew], range: range, angle: curve)
            return (camera, page)
        }

        let tolerance = 0.5 + 0.1 * scale
        func misfit(
            _ p: [Double], to sightings: [Sighting], isRobust: Bool
        ) -> [Double] {
            let (camera, page) = build(p)
            var result = [Double](repeating: 0, count: sightings.count)
            var sums = [Double](repeating: 0, count: sightings.map(\.line).max()! + 1)
            var counts = sums
            for (i, sighting) in sightings.enumerated() {
                let place = page.flat(
                    from: camera.position, along: camera.ray(sighting.x, sighting.y))
                result[i] = sighting.isBar ? place.u : place.v
                sums[sighting.line] += result[i]
                counts[sighting.line] += 1
            }
            for (i, sighting) in sightings.enumerated() {
                let error = (result[i] - sums[sighting.line] / counts[sighting.line]) * scale
                // Far-out points pull no harder than those at the tolerance.
                result[i] =
                    isRobust && abs(error) > tolerance
                    ? (tolerance * (2 * abs(error) - tolerance)).squareRoot()
                        * (error < 0 ? -1 : 1)
                    : error
            }
            // Paper prefers to bend evenly.
            for i in 1..<(nodes.count - 1) {
                let slopes = Unknown.slopes
                let after = (p[slopes + i + 1] - p[slopes + i]) / (nodes[i + 1] - nodes[i])
                let before = (p[slopes + i] - p[slopes + i - 1]) / (nodes[i] - nodes[i - 1])
                result.append(0.5 * scale * (after - before))
            }
            // Weak leanings, for whatever the page itself doesn't settle.
            result.append(0.02 * (p[Unknown.sideways] - start[Unknown.sideways]))
            result.append(0.05 * p[Unknown.taper])
            result.append(2 * p[Unknown.skew])
            result.append(5 * p[Unknown.focal])
            return result
        }

        var start = [Double](repeating: 0, count: Unknown.slopes + nodes.count)
        start[Unknown.sideways] = (centre.x - left) / scale / 100
        start[Unknown.roll] = -Self.typicalSlope(of: sightings)
        let free = start.indices.filter { fitsFocal || $0 != Unknown.focal }
        // A page can seem to rise where it falls, so it's tried bent each way,
        // on a share of the points, before settling on one. Plain least
        // squares comes first: from a poor start, everything looks like an
        // outlier.
        let few = Self.renumbered(
            sightings.enumerated().filter { $0.offset % 4 == 0 }.map(\.element))
        let tries = [0, 0.6, -0.6].map { lift -> [Double] in
            var bent = start
            for (i, node) in nodes.enumerated() {
                let away = lift > 0 ? node : width - node
                bent[Unknown.slopes + i] = lift * exp(-max(away, 0) / 25)
            }
            return bent
        }
        let results = Self.concurrentMap(tries) { start in
            Self.minimize(start, free: free, rounds: 14) {
                misfit($0, to: few, isRobust: false)
            }
        }
        guard var best = results.min(by: { $0.cost < $1.cost })?.point else { return nil }
        for isRobust in [false, true] {
            best = Self.minimize(best, free: free, rounds: 25) {
                misfit($0, to: sightings, isRobust: isRobust)
            }.point
        }
        guard best.allSatisfy(\.isFinite) else { return nil }
        (camera, page) = build(best)
        let errors = misfit(best, to: sightings, isRobust: true).prefix(sightings.count)
        residual = (errors.reduce(0) { $0 + $1 * $1 } / Double(sightings.count)).squareRoot()
    }

    /// The angle at which staff lines mostly cross the photo.
    private static func typicalSlope(of sightings: [Sighting]) -> Double {
        let lines = Dictionary(grouping: sightings.filter { !$0.isBar }, by: \.line)
        let slopes = lines.values.compactMap { points -> Double? in
            guard let a = points.min(by: { $0.x < $1.x }), let b = points.max(by: { $0.x < $1.x }),
                b.x - a.x > 20
            else { return nil }
            return (b.y - a.y) / (b.x - a.x)
        }.sorted()
        return slopes.isEmpty ? 0 : atan(slopes[slopes.count / 2])
    }

    /// Lines counted from 0 again after some were left out.
    private static func renumbered(_ sightings: [Sighting]) -> [Sighting] {
        var numbers: [Int: Int] = [:]
        return sightings.map { sighting in
            var sighting = sighting
            let number = numbers[sighting.line] ?? numbers.count
            numbers[sighting.line] = number
            sighting.line = number
            return sighting
        }
    }

    /// A smooth curve through the values at the nodes.
    private static func curve(
        through values: [Double], at nodes: [Double]
    ) -> (Double) -> Double {
        let last = nodes.count - 1
        let rates = nodes.indices.map { i -> Double in
            let a = max(0, i - 1), b = min(last, i + 1)
            return (values[b] - values[a]) / (nodes[b] - nodes[a])
        }
        return { s in
            var i = 0
            while i < last - 1, s > nodes[i + 1] { i += 1 }
            let length = nodes[i + 1] - nodes[i]
            let t = min(max((s - nodes[i]) / length, 0), 1)
            let t2 = t * t, t3 = t * t * t
            let ends = (2 * t3 - 3 * t2 + 1) * values[i] + (3 * t2 - 2 * t3) * values[i + 1]
            let leaving = (t3 - 2 * t2 + t) * length * rates[i]
            let arriving = (t3 - t2) * length * rates[i + 1]
            return ends + leaving + arriving
        }
    }

    // MARK: - Solver

    /// Levenberg–Marquardt with derivatives by differences.
    private static func minimize(
        _ start: [Double], free: [Int], rounds: Int, misfit: ([Double]) -> [Double]
    ) -> (point: [Double], cost: Double) {
        func cost(_ values: [Double]) -> Double { values.reduce(0) { $0 + $1 * $1 } }
        var point = start
        var errors = misfit(point)
        var current = cost(errors)
        var damping = 1e-3
        for _ in 0..<rounds {
            let slopes = concurrentMap(free) { index -> [Double] in
                // A taper this side of nothing is taken as none, so its step
                // has to clear that.
                let step = index == Unknown.taper ? 0.02 : 1e-5
                var moved = point
                moved[index] += step
                let after = misfit(moved)
                return errors.indices.map { (after[$0] - errors[$0]) / step }
            }
            let n = free.count
            var normal = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
            var gradient = [Double](repeating: 0, count: n)
            for a in 0..<n {
                for b in a..<n {
                    var sum = 0.0
                    for i in errors.indices { sum += slopes[a][i] * slopes[b][i] }
                    normal[a][b] = sum
                    normal[b][a] = sum
                }
                for i in errors.indices { gradient[a] -= slopes[a][i] * errors[i] }
            }
            var isSettled = true
            for _ in 0..<8 {
                var damped = normal
                for i in 0..<n { damped[i][i] = normal[i][i] * (1 + damping) + 1e-9 }
                let step = solve(damped, gradient)
                var moved = point
                for (i, index) in free.enumerated() { moved[index] += step[i] }
                let after = misfit(moved)
                let reached = cost(after)
                if reached < current {
                    isSettled = current - reached < 1e-5 * current
                    (point, errors, current) = (moved, after, reached)
                    damping = max(damping / 5, 1e-9)
                    break
                }
                damping *= 6
            }
            if isSettled { break }
        }
        return (point, current)
    }

    private static func concurrentMap<Input, Output>(
        _ inputs: [Input], _ transform: (Input) -> Output
    ) -> [Output] {
        [Output](unsafeUninitializedCapacity: inputs.count) { buffer, count in
            nonisolated(unsafe) let outputs = buffer.baseAddress!
            nonisolated(unsafe) let inputs = inputs
            nonisolated(unsafe) let transform = transform
            DispatchQueue.concurrentPerform(iterations: inputs.count) { i in
                (outputs + i).initialize(to: transform(inputs[i]))
            }
            count = inputs.count
        }
    }

    /// Gaussian elimination, taking the largest pivot.
    private static func solve(_ matrix: [[Double]], _ right: [Double]) -> [Double] {
        var a = matrix, b = right
        let n = b.count
        for i in 0..<n {
            let pivot = (i..<n).max { abs(a[$0][i]) < abs(a[$1][i]) }!
            a.swapAt(i, pivot)
            b.swapAt(i, pivot)
            for row in (i + 1)..<max(n, i + 1) {
                let factor = a[row][i] / a[i][i]
                guard factor != 0 else { continue }
                for column in i..<n { a[row][column] -= factor * a[i][column] }
                b[row] -= factor * b[i]
            }
        }
        for i in (0..<n).reversed() {
            for column in (i + 1)..<max(n, i + 1) { b[i] -= a[i][column] * b[column] }
            b[i] /= a[i][i]
        }
        return b
    }
}
