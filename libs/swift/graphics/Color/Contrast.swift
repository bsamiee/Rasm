internal import Algorithms
internal import MemberwiseInit
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct Contrast: Codable, Hashable, Sendable {
    public enum Algorithm: String, CaseIterable, Codable, Hashable, Sendable {
        case wcag21
        case apca
    }

    public enum Preference: String, CaseIterable, Codable, Hashable, Sendable {
        case standard
        case increased
    }

    public enum Direction: String, CaseIterable, Codable, Hashable, Sendable {
        case darker
        case lighter
    }

    public struct Solution: Hashable, Sendable {
        public let color: PerceptualColor
        public let margin: Double

        public var isMet: Bool { margin >= 1 }
    }

    public static let body = Self(wcag21: 7, apca: 75)
    public static let text = Self(wcag21: 4.5, apca: 60)
    public static let large = Self(wcag21: 3, apca: 45)
    public static let ui = Self(wcag21: 3, apca: 30)

    public var wcag21: Double?
    public var apca: Double?

    var checks: [(algorithm: Algorithm, minimum: Double)] {
        let minimums: [(Algorithm, Double?)] = [(.wcag21, wcag21), (.apca, apca)]
        return minimums.compactMap { algorithm, minimum in minimum.flatMap { minimum in minimum <= 0 ? nil : (algorithm, minimum) } }
    }

    public func raised(to other: Self) -> Self { Self(wcag21: wcag21.map { minimum in max(minimum, other.wcag21 ?? 0) }, apca: apca.map { minimum in max(minimum, other.apca ?? 0) }) }

    public func promoted(for preference: Preference, through levels: [Self] = [.large, .text, .body]) -> Self {
        switch preference {
        case .standard: self
        case .increased: levels.lazy.map(raised).first { level in level != self } ?? self
        }
    }
}

extension Contrast {
    struct Evaluation {
        private struct Reading {
            let wcag21: Double
            let apca: Double
            private let response: SIMD4<Double>

            init(_ color: PerceptualColor) {
                let encoded = simd_clamp(color.encoded(.sRGB), .zero, .one)
                let luminance = simd_dot(pow(encoded, SIMD3(repeating: 2.4)), SIMD3(0.2126729, 0.7151522, 0.0721750))
                wcag21 = color.relativeLuminance
                apca = luminance >= 0.022 ? luminance : luminance + pow(0.022 - luminance, 1.414)
                response = pow(SIMD4(repeating: apca), SIMD4(0.56, 0.57, 0.65, 0.62))
            }

            subscript(algorithm: Algorithm) -> Double {
                switch algorithm {
                case .wcag21: wcag21
                case .apca: apca
                }
            }

            func contrast(against background: Self, _ algorithm: Algorithm) -> Double {
                switch algorithm {
                case .wcag21: return (max(background.wcag21, wcag21) + 0.05) / (min(background.wcag21, wcag21) + 0.05)
                case .apca:
                    let difference = 1.14 * (background.apca > apca ? background.response.x - response.y : background.response.z - response.w)
                    return abs(background.apca - apca) < 0.0005 || abs(difference) < 0.1 ? 0 : 100 * (difference - copysign(0.027, difference))
                }
            }
        }

        struct Measurement {
            let backdrop: Int
            let algorithm: Algorithm
            let minimum: Double
            let measured: Double
            let isLighter: Bool

            var margin: Double { minimum.isFinite ? abs(measured) / minimum : 0 }
        }

        private struct Probe {
            let point: Double
            let color: PerceptualColor
            let margin: Double
            let isLighter: Bool?
        }

        private let surfaces: [(color: PerceptualColor, reading: Reading)]?
        private let view: (PerceptualColor) -> PerceptualColor

        init(backdrops: [PerceptualColor], backing: PerceptualColor? = nil, view: @escaping (PerceptualColor) -> PerceptualColor) {
            let rendered = backdrops.map { backdrop in backing.map(backdrop.composited) ?? backdrop }
            surfaces = rendered.allSatisfy { color in color.alpha == 1 } ? rendered.map { color in (color, Reading(view(color))) } : nil
            self.view = view
        }

        var lightnesses: [Double] { surfaces?.map(\.color.oklch.lightness) ?? [] }

        // --- [MEASUREMENTS]

        func measurements(of color: PerceptualColor, _ checks: [(algorithm: Algorithm, minimum: Double)]) -> some Sequence<Measurement> {
            let opaque = color.alpha == 1 ? Reading(view(color)) : nil
            return (surfaces ?? []).enumerated().lazy.flatMap { index, surface in
                let reading = opaque ?? Reading(view(color.composited(over: surface.color)))
                return checks.lazy.map { algorithm, minimum in
                    Measurement(
                        backdrop: index, algorithm: algorithm, minimum: minimum, measured: reading.contrast(against: surface.reading, algorithm),
                        isLighter: reading[algorithm] > surface.reading[algorithm])
                }
            }
        }

        private func tightest(of color: PerceptualColor, _ checks: [(algorithm: Algorithm, minimum: Double)]) -> (margin: Double, isLighter: Bool?) {
            measurements(of: color, checks).min { lhs, rhs in lhs.margin < rhs.margin }.map { reading in (reading.margin, reading.isLighter) } ?? (surfaces == nil ? 0 : .infinity, nil)
        }

        func margin(of color: PerceptualColor, _ minimum: Contrast) -> Double { tightest(of: color, minimum.checks).margin }

        // --- [SOLVING]

        func solve(_ minimum: Contrast, from start: Double, toward destinations: [Double], landmarks: [Double] = [], along curve: (Double) -> PerceptualColor) -> Solution {
            let checks = minimum.checks
            func probe(_ point: Double) -> Probe {
                let color = curve(point)
                let (margin, isLighter) = tightest(of: color, checks)
                return Probe(point: point, color: color, margin: margin, isLighter: isLighter)
            }
            func isNearer(_ lhs: Probe, _ rhs: Probe) -> Bool { abs(lhs.point - start) < abs(rhs.point - start) }

            func peak(between bounds: (Double, Double)) -> Probe {
                let share = (3 - 5.0.squareRoot()) / 2
                let reach = share * (bounds.1 - bounds.0)
                let initial = (start: bounds.0, near: probe(bounds.0 + reach), far: probe(bounds.1 - reach), end: bounds.1)
                let narrowed = (0...Float.significandBitCount).reduce(initial) { held, _ in
                    held.near.margin < held.far.margin
                        ? (held.near.point, held.far, probe(held.end - share * (held.end - held.near.point)), held.end)
                        : (held.start, probe(held.start + share * (held.far.point - held.start)), held.near, held.far.point)
                }
                return narrowed.near.margin < narrowed.far.margin ? narrowed.far : narrowed.near
            }

            func nearest(toward end: Double, from initial: Probe) -> Probe {
                let regular = (1...12).map { step in start + (end - start) * (Double(step) / 12) }
                let points = (regular + landmarks.filter { point in (min(start, end)...max(start, end)).contains(point) }).uniqued().filter { point in point != start }
                let samples = [initial] + points.map(probe).sorted(by: isNearer)
                let limit = samples.first { sample in sample.margin >= 1 }.map { sample in abs(sample.point - start) } ?? .infinity
                let isRising = end > start
                let crossings = samples.adjacentPairs().filter { near, far in near.isLighter == isRising && far.isLighter == !isRising }.map { near, far in (near.point, far.point) }
                let summits = samples.windows(ofCount: 3).compactMap { window -> (Double, Double)? in
                    let (near, middle, far): (Probe, Probe, Probe) = (window[window.startIndex], window[window.startIndex + 1], window[window.startIndex + 2])
                    let isSummit = middle.margin >= max(near.margin, far.margin) && middle.margin > min(near.margin, far.margin)
                    return isSummit ? (near.point, far.point) : nil
                }
                let peaks = (crossings + summits).filter { bounds in abs(bounds.0 - start) < limit }.map(peak)
                let ordered = (samples + peaks).sorted(by: isNearer)
                let bracket = ordered.adjacentPairs().first { _, far in far.margin >= 1 }
                return bracket.map { failed, passed in
                    firstAccepted(from: failed.point, to: passed.point) { point in
                        point == failed.point ? failed : point == passed.point ? passed : probe(point)
                    } where: { sample in
                        sample.margin >= 1
                    } ?? passed
                } ?? ordered.max { lhs, rhs in lhs.margin < rhs.margin } ?? initial
            }

            let initial = probe(start)
            let results = initial.margin >= 1 || surfaces == nil ? [initial] : destinations.map { end in nearest(toward: end, from: initial) }
            let best = results.lazy.filter { result in result.margin >= 1 }.min(by: isNearer) ?? results.max { lhs, rhs in lhs.margin < rhs.margin } ?? initial
            return Solution(color: best.color, margin: best.margin)
        }
    }
}

extension PerceptualColor {
    fileprivate var relativeLuminance: Double { simd_dot(simd_clamp(linear(.sRGB), .zero, .one), SIMD3(0.2126, 0.7152, 0.0722)) }

    public var prefersLightForeground: Bool { relativeLuminance <= sqrt(0.05 * 1.05) - 0.05 }

    // --- [CONTRAST]

    public func contrast(against background: Self, backing: Self? = nil, algorithm: Contrast.Algorithm = .wcag21, view: @escaping (Self) -> Self = \.self) -> Double? {
        Contrast.Evaluation(backdrops: [background], backing: backing, view: view).measurements(of: self, [(algorithm, 1)]).first { _ in true }?.measured
    }

    public func margin(_ minimum: Contrast, against backdrops: [Self], backing: Self? = nil, view: @escaping (Self) -> Self = \.self) -> Double {
        Contrast.Evaluation(backdrops: backdrops, backing: backing, view: view).margin(of: self, minimum)
    }

    public func meets(_ minimum: Contrast, against backdrops: [Self], backing: Self? = nil, view: @escaping (Self) -> Self = \.self) -> Bool {
        margin(minimum, against: backdrops, backing: backing, view: view) >= 1
    }

    // --- [SOLVING]

    public func withContrast(
        _ minimum: Contrast, against backdrops: [Self], in gamut: Gamut? = nil, toward direction: Contrast.Direction? = nil, backing: Self? = nil, view: @escaping (Self) -> Self = \.self
    ) -> Contrast.Solution {
        let evaluation = Contrast.Evaluation(backdrops: backdrops, backing: backing, view: view)
        let target = gamut ?? self.gamut ?? .sRGB
        let initial = gamut == nil && evaluation.margin(of: self, minimum) >= 1 ? self : gamutMapped(to: target)
        let start = min(max(initial.oklch.lightness, 0), 1)
        let destinations: [Double] =
            switch direction {
            case nil: [0, 1]
            case .darker: [0]
            case .lighter: [1]
            }
        return evaluation.solve(minimum, from: start, toward: destinations, landmarks: evaluation.lightnesses) { lightness in
            lightness == start ? initial : adjusted(in: target) { color in color.lightness = lightness }
        }
    }

    public func tones(
        _ minimums: [Contrast], against backdrops: [Self], in gamut: Gamut = .sRGB, hueShift: Double = 0, backing: Self? = nil, view: @escaping (Self) -> Self = \.self
    ) -> [Contrast.Solution] {
        let seed = oklch
        let share = seed.hue.map { hue in min(seed.chroma / (self.gamut ?? gamut).cusp(hue: hue).chroma, 1) } ?? 0
        func tone(_ lightness: Double) -> Self {
            let hue = seed.hue.map { hue in hue + hueShift * (lightness - seed.lightness) }
            let chroma = hue.map { hue in share * gamut.maximumChroma(lightness: lightness, hue: hue) } ?? 0
            return Self(oklch: OKLCH(lightness: lightness, chroma: chroma, hue: hue, alpha: alpha), headroom: headroom).gamutMapped(to: gamut)
        }

        let evaluation = Contrast.Evaluation(backdrops: backdrops, backing: backing, view: view)
        func reach(_ color: Self) -> Double { minimums.lazy.map { minimum in evaluation.margin(of: color, minimum) }.min() ?? 0 }
        let extreme = reach(tone(0)) > reach(tone(1)) ? 0.0 : 1.0
        let landmarks = evaluation.lightnesses.map { lightness in min(max(lightness, 0), 1) }
        let start = landmarks.min { lhs, rhs in abs(extreme - lhs) < abs(extreme - rhs) } ?? 0.5
        return minimums.map { minimum in
            func solution(toward end: Double) -> Contrast.Solution { evaluation.solve(minimum, from: start, toward: [end], landmarks: landmarks, along: tone) }
            let preferred = solution(toward: extreme)
            return preferred.isMet ? preferred : [preferred, solution(toward: 1 - extreme)].max { lhs, rhs in lhs.margin < rhs.margin } ?? preferred
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func firstAccepted<Value>(from start: Double, to end: Double, steps: Int = Float.significandBitCount + 1, along curve: (Double) -> Value, where accepts: (Value) -> Bool) -> Value? {
    func accepted(_ point: Double) -> Value? {
        let value = curve(point)
        return accepts(value) ? value : nil
    }
    func refine(_ final: Value) -> Value {
        let initial = (failed: start, passed: end, value: final)
        let result = (0..<steps).reduce(initial) { bracket, _ in
            let middle = (bracket.failed + bracket.passed) / 2
            switch accepted(middle) {
            case let next?: return (bracket.failed, middle, next)
            case nil: return (middle, bracket.passed, bracket.value)
            }
        }
        return result.value
    }
    return accepted(start) ?? accepted(end).map(refine)
}
