import Foundation

// The shape of an open book's page and the camera looking at it: what's
// needed to go from a pixel of the photo to a place on the flat page, and
// back. docs/BOOK-STUDY.md explains the model.
//
// Lengths are in nominal millimetres: a photo shows shape but not size, so the
// staves are taken to be of ordinary size until the sheet's edges say better.

typealias Vector = SIMD3<Double>

nonisolated func dot(_ a: Vector, _ b: Vector) -> Double { a.x * b.x + a.y * b.y + a.z * b.z }

nonisolated func cross(_ a: Vector, _ b: Vector) -> Vector {
    Vector(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}

/// Looks down at the page from above: x along the staves, y down the page, z
/// up toward the camera.
nonisolated struct PageCamera {
    /// Focal length and optical centre, in pixels.
    var focal: Double
    var centre: (x: Double, y: Double)
    var position: Vector
    var roll = 0.0
    var tilt = 0.0

    /// The direction, in page coordinates, that a pixel looks in.
    func ray(_ x: Double, _ y: Double) -> Vector {
        let a = (x - centre.x) / focal, b = (y - centre.y) / focal
        let y1 = b * cos(tilt) + sin(tilt), z1 = b * sin(tilt) - cos(tilt)
        return Vector(a * cos(roll) - y1 * sin(roll), a * sin(roll) + y1 * cos(roll), z1)
    }

    func pixel(of point: Vector) -> (x: Double, y: Double) {
        let d = point - position
        let x = d.x * cos(roll) + d.y * sin(roll)
        let y1 = d.y * cos(roll) - d.x * sin(roll)
        let y = y1 * cos(tilt) + d.z * sin(tilt)
        let depth = y1 * sin(tilt) - d.z * cos(tilt)
        return (centre.x + focal * x / depth, centre.y + focal * y / depth)
    }
}

/// A sheet bent without stretching: a general cone, whose straight lines
/// (rulings) all point at one far-off apex. With the apex at infinity it's a
/// cylinder, the way a book opened evenly bends; nearer, the book is more open
/// at one end.
///
/// Because nothing stretches, a distance on `flat` is a distance along the
/// paper, which is what puts notes near the binding back to their true width.
nonisolated struct BentPage {
    /// Distance to the apex, signed by which end it's beyond.
    private let apex: Double
    /// The rulings' angle to the page's vertical.
    private let skewCos: Double
    private let skewSin: Double

    // The page's cross-section, tabulated: the direction of each ruling from
    // the apex, and of the paper across it.
    private let start: Double
    private static let step = 0.5
    private var rulings: [Vector]
    private var tangents: [Vector]
    private var bends: [Double]

    /// - Parameters:
    ///   - taper: one over the apex's distance; 0 for a cylinder.
    ///   - range: how far the table runs, in millimetres along the paper.
    ///     It has to include 0.
    ///   - angle: the paper's slope at a distance along it, in radians.
    init(
        taper: Double, skew: Double, range: ClosedRange<Double>, angle: (Double) -> Double
    ) {
        apex = 1 / (abs(taper) < 1e-6 ? 1e-6 : taper)
        skewCos = cos(skew)
        skewSin = sin(skew)
        let step = Self.step
        let origin = Int((-range.lowerBound / step).rounded(.up))
        let count = origin + Int((range.upperBound / step).rounded(.up)) + 1
        start = -Double(origin) * step
        let from = start
        let slopes = (0..<count).map { angle(from + Double($0) * step) }
        rulings = [Vector](repeating: Vector(0, 1, 0), count: count)
        tangents = [Vector](
            repeating: Vector(cos(slopes[origin]), 0, sin(slopes[origin])), count: count)
        bends = [Double](repeating: 0, count: count)
        for i in 0..<(count - 1) { bends[i] = slopes[i + 1] - slopes[i] }
        for i in origin..<(count - 1) {
            (rulings[i + 1], tangents[i + 1]) = advanced(from: i, by: 1, bend: bends[i])
        }
        for i in stride(from: origin, to: 0, by: -1) {
            (rulings[i - 1], tangents[i - 1]) = advanced(from: i, by: -1, bend: bends[i - 1])
        }
    }

    /// The ruling and tangent a fraction of a step on from entry `i`.
    private func advanced(from i: Int, by steps: Double, bend: Double) -> (Vector, Vector) {
        let ruling = rulings[i], tangent = tangents[i]
        let along = steps * Self.step / apex
        let across = steps * bend
        let axis = cross(ruling, tangent) * along - ruling * across
        let angle = dot(axis, axis).squareRoot()
        guard angle > 1e-15 else { return (ruling, tangent) }
        let unit = axis / angle
        let c = cos(angle), s = sin(angle)
        func turned(_ v: Vector) -> Vector {
            let straight = v * c
            let sideways = cross(unit, v) * s
            let held = unit * (dot(unit, v) * (1 - c))
            return straight + sideways + held
        }
        return (turned(ruling), turned(tangent))
    }

    private func section(at s: Double) -> (ruling: Vector, tangent: Vector) {
        let position = min(max((s - start) / Self.step, 0), Double(rulings.count - 1) - 1e-9)
        let i = Int(position)
        return advanced(from: i, by: position - Double(i), bend: bends[i])
    }

    /// Where a point of the flat page is in space.
    func point(_ u: Double, _ v: Double) -> Vector {
        let s = u * skewCos + v * skewSin
        let t = v * skewCos - u * skewSin
        let phi = atan(s / (t + apex))
        let ruling = section(at: apex * phi).ruling
        return ruling * ((t + apex) / cos(phi)) - Vector(0, apex, 0)
    }

    /// The point of the flat page that a camera at `position` sees along `ray`.
    func flat(from position: Vector, along ray: Vector) -> (u: Double, v: Double) {
        let fromApex = position + Vector(0, apex, 0)
        var normal = cross(ray, fromApex)
        normal /= dot(normal, normal).squareRoot()
        // The ruling in the plane of the ray and the apex, first by halving
        // over the table, then exactly.
        var low = 0, high = rulings.count - 1
        let atLow = dot(rulings[low], normal), atHigh = dot(rulings[high], normal)
        let rises = atHigh > atLow
        while high - low > 1 {
            let middle = (low + high) / 2
            if (dot(rulings[middle], normal) < 0) == rises { low = middle } else { high = middle }
        }
        let a = dot(rulings[low], normal), b = dot(rulings[high], normal)
        let share = a == b ? 0 : min(max(-a / (b - a), -1), 2)
        var s = start + Self.step * (Double(low) + share)
        for _ in 0..<2 {
            let (ruling, tangent) = section(at: s)
            let slope = dot(tangent, normal) / apex
            if abs(slope) > 1e-12 { s -= min(max(dot(ruling, normal) / slope, -1), 1) }
        }
        let ruling = section(at: s).ruling
        let across = cross(ruling, ray)
        let reach = dot(cross(fromApex, ray), across) / dot(across, across)
        let phi = s / apex
        let flatS = reach * sin(phi)
        let flatT = reach * cos(phi) - apex
        return (flatS * skewCos - flatT * skewSin, flatS * skewSin + flatT * skewCos)
    }
}
