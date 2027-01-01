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

    var checks: Self { Self(wcag21: wcag21.flatMap { $0 <= 0 ? nil : $0 }, apca: apca.flatMap { $0 <= 0 ? nil : $0 }) }

    static func strictest(_ minimums: [Self]) -> Self {
        func maximum(_ metric: KeyPath<Self, Double?>) -> Double? { minimums.lazy.compactMap { $0[keyPath: metric] }.map { $0.isNaN ? .infinity : $0 }.max() }
        return Self(wcag21: maximum(\.wcag21), apca: maximum(\.apca)).checks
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
    public struct Evaluation: ~Sendable {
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
            let solution: Solution
            let rank: Double
            let isLighter: Bool?
        }

        private let layers: [(color: PerceptualColor, wcag21: Double, apca: APCA)]?
        private let landmarks: [Double]
        private let view: (PerceptualColor) -> PerceptualColor

        public init(backdrops: [PerceptualColor], backing: PerceptualColor? = nil, view: @escaping (PerceptualColor) -> PerceptualColor = \.self) {
            let rendered = backing.map { backing in backdrops.map { backdrop in backdrop.composited(over: backing) } } ?? backdrops
            layers =
                rendered.allSatisfy { $0.alpha == 1 }
                ? rendered.map { color in
                    let linear = view(color).linear(.sRGB)
                    return (color, relativeLuminance(sRGB: linear), APCA(linear, background: true))
                } : nil
            landmarks = rendered.map { color in min(max(color.oklab.x, 0), 1) }
            self.view = view
        }

        // --- [MEASUREMENTS] ------------------------------------------------------------

        public func margin(of color: PerceptualColor, _ minimum: Contrast) -> Double { probe(color, at: 0, minimum.checks).solution.margin }

        func measurements(of color: PerceptualColor, _ checks: Contrast) -> some Sequence<Measurement> {
            let backgrounds = checks.wcag21 != nil || checks.apca != nil ? layers ?? [] : []
            let opaque = !backgrounds.isEmpty && color.alpha == 1 ? view(color).linear(.sRGB) : nil
            let luminance = checks.wcag21 == nil ? nil : opaque.map(relativeLuminance)
            let response = checks.apca == nil ? nil : opaque.map { APCA($0) }
            return backgrounds.enumerated().lazy.flatMap { index, ground in
                let linear = opaque ?? view(color.composited(over: ground.color)).linear(.sRGB)
                let wcag21 = checks.wcag21.map { minimum in
                    let ink = luminance ?? relativeLuminance(sRGB: linear)
                    return Measurement(backdrop: index, algorithm: .wcag21, minimum: minimum, measured: contrastRatio(ink, ground.wcag21), isLighter: ink > ground.wcag21)
                }
                let apca = checks.apca.map { minimum in
                    let ink = response ?? APCA(linear)
                    return Measurement(backdrop: index, algorithm: .apca, minimum: minimum, measured: ink.contrast(against: ground.apca), isLighter: ink.luminance > ground.apca.luminance)
                }
                return chain(CollectionOfOne(wcag21), CollectionOfOne(apca)).compacted()
            }
        }

        private func probe(_ color: PerceptualColor, at point: Double, _ checks: Contrast, distinction: (PerceptualColor) -> Double = { _ in .infinity }) -> Probe {
            let tightest = measurements(of: color, checks).min { lhs, rhs in lhs.margin < rhs.margin }
            let margin = tightest?.margin ?? (layers == nil ? 0 : .infinity)
            return Probe(point: point, solution: Solution(color: color, margin: margin), rank: min(margin, distinction(color)), isLighter: tightest?.isLighter)
        }

        // --- [SOLVING] -----------------------------------------------------------------

        public func solve(_ minimum: Contrast, from seed: PerceptualColor, in gamut: Gamut? = nil, toward direction: Direction? = nil) -> Solution {
            let checks = minimum.checks
            lazy var target = gamut ?? seed.gamut ?? .sRGB
            func measured(_ color: PerceptualColor) -> Probe { probe(color, at: min(max(color.oklab.x, 0), 1), checks) }
            lazy var fitted = seed.gamutMapped(to: target)
            let stated = gamut == nil ? measured(seed) : nil
            let origin = stated.flatMap { probe in probe.rank >= 1 || fitted == seed ? probe : nil } ?? measured(fitted)
            let destinations: [Double] =
                switch direction {
                case nil: [0, 1]
                case .darker: [0]
                case .lighter: [1]
                }
            lazy var ray = seed.ray
            return search(from: origin, toward: destinations, landmarks: landmarks) { lightness in
                probe(seed.fitted(in: target, lightness: lightness, axis: ray.axis, chroma: ray.chroma, alpha: seed.alpha), at: lightness, checks)
            }.solution
        }

        public func tones(_ minimums: [Contrast], from seed: PerceptualColor, in gamut: Gamut = .sRGB, hueShift: Double = 0) -> [Solution] {
            let polar = seed.oklch
            let share = polar.hue.map { hue in min(polar.chroma / (seed.gamut ?? gamut).cusp(hue: hue).chroma, 1) } ?? 0
            let axis = polar.hue.map(hueDirection) ?? .zero
            func tone(_ lightness: Double) -> PerceptualColor {
                let direction = hueShift == 0 ? axis : polar.hue.map { hueDirection($0 + hueShift * (lightness - polar.lightness)) } ?? .zero
                let limit = share > 0 && share < 1 ? share * gamut.boundary(lightness: lightness, axis: direction, upTo: .infinity).chroma : Double.infinity
                return seed.fitted(in: gamut, lightness: lightness, axis: direction, chroma: limit, alpha: seed.alpha)
            }
            let requirements = minimums.map(\.checks)
            let (dark, light) = (tone(0), tone(1))
            let checks = Contrast.strictest(requirements)
            let extreme = probe(dark, at: 0, checks).solution.margin > probe(light, at: 1, checks).solution.margin ? 0.0 : 1.0
            let start = landmarks.min { lhs, rhs in abs(extreme - lhs) < abs(extreme - rhs) } ?? 0.5
            let origin = tone(start)
            return requirements.map { checks in
                func measured(_ lightness: Double) -> Probe { probe(lightness == 0 ? dark : lightness == 1 ? light : tone(lightness), at: lightness, checks) }
                let initial = probe(origin, at: start, checks)
                let preferred = search(from: initial, toward: [extreme], landmarks: landmarks, measured)
                let alternative = preferred.rank >= 1 ? preferred : search(from: initial, toward: [1 - extreme], landmarks: landmarks, measured)
                return (alternative.rank > preferred.rank ? alternative : preferred).solution
            }
        }

        func solve<Failure: Error>(
            _ minimum: Contrast, from start: Double, toward end: Double, distinction: (PerceptualColor) -> Double = { _ in .infinity }, along curve: (Double) throws(Failure) -> PerceptualColor
        ) throws(Failure) -> (solution: Solution, rank: Double) {
            let checks = minimum.checks
            func measured(_ point: Double) throws(Failure) -> Probe { try probe(curve(point), at: point, checks, distinction: distinction) }
            let best = try search(from: measured(start), toward: [end], landmarks: [], measured)
            return (best.solution, best.rank)
        }

        private func search<Failure: Error>(from initial: Probe, toward destinations: [Double], landmarks: [Double], _ probe: (Double) throws(Failure) -> Probe) throws(Failure) -> Probe {
            let (start, steps, share) = (initial.point, 12, (3 - 5.0.squareRoot()) / 2)
            func isNearer(_ lhs: Probe, _ rhs: Probe) -> Bool { abs(lhs.point - start) < abs(rhs.point - start) }

            func summit(_ first: Double, _ near: Probe, _ far: Probe, _ last: Double, narrowings: Int) throws(Failure) -> Probe {
                let climbs = near.rank < far.rank
                let point = climbs ? last - share * (last - near.point) : first + share * (far.point - first)
                let next = try narrowings > 0 && all(SIMD4(first, near.point, far.point, last) .!= point) ? probe(point) : nil
                return switch next {
                case nil: climbs ? far : near
                case let next? where climbs: try summit(near.point, far, next, last, narrowings: narrowings - 1)
                case let next?: try summit(first, next, near, far.point, narrowings: narrowings - 1)
                }
            }

            func nearest(toward end: Double) throws(Failure) -> Probe {
                let regular = (1...steps).lazy.map { step in step == steps ? end : start + (end - start) * (Double(step) / Double(steps)) }
                let interval = min(start, end)...max(start, end)
                let points = chain(regular, landmarks.lazy.filter(interval.contains)).lazy.filter { $0 != start }.uniqued().sorted { lhs, rhs in abs(lhs - start) < abs(rhs - start) }
                let samples = try [initial] + points.map(probe)
                let limit = samples.first { sample in sample.rank >= 1 }.map { sample in abs(sample.point - start) } ?? .infinity
                let isRising = end > start
                let crossings = samples.adjacentPairs().lazy.compactMap { near, far in near.isLighter == isRising && far.isLighter == !isRising ? SIMD2(near.point, far.point) : nil }
                let summits = samples.windows(ofCount: 3).lazy.compactMap { window -> SIMD2<Double>? in
                    let index = window.startIndex
                    let (left, peak, right) = (window[index], window[index + 1].rank, window[index + 2])
                    return peak >= max(left.rank, right.rank) && peak > min(left.rank, right.rank) ? SIMD2(left.point, right.point) : nil
                }
                let brackets = chain(crossings, summits).lazy.filter { bracket in abs(bracket.x - start) < limit }
                let peaks = try brackets.map { bracket throws(Failure) in
                    let reach = share * (bracket.y - bracket.x)
                    return try summit(bracket.x, probe(bracket.x + reach), probe(bracket.y - reach), bracket.y, narrowings: Float.significandBitCount + 1)
                }
                let ordered = peaks.isEmpty ? samples : chain(samples, peaks).sorted(by: isNearer)
                return switch ordered.adjacentPairs().first(where: { _, far in far.rank >= 1 }) {
                case (let failed, let passed)?: try refined(from: failed.point, to: (passed.point, passed), along: probe) { sample in sample.rank >= 1 }
                case nil: ordered.max { lhs, rhs in lhs.rank < rhs.rank } ?? initial
                }
            }

            let results = try initial.rank >= 1 || layers == nil ? [initial] : destinations.map(nearest)
            return results.lazy.filter { result in result.rank >= 1 }.min(by: isNearer) ?? results.max { lhs, rhs in lhs.rank < rhs.rank } ?? initial
        }
    }
}

private struct APCA {
    let luminance: Double
    private let response: SIMD2<Double>

    init(_ linear: SIMD3<Double>, background: Bool = false) {
        let encoded = simd_clamp(Gamut.sRGB.encode(linear), .zero, .one)
        let value = simd_dot(pow(encoded, SIMD3(repeating: 2.4)), SIMD3(0.2126729, 0.7151522, 0.0721750))
        luminance = value >= 0.022 ? value : value + pow(0.022 - value, 1.414)
        response = pow(SIMD2(repeating: luminance), background ? SIMD2(0.56, 0.65) : SIMD2(0.57, 0.62))
    }

    func contrast(against background: Self) -> Double {
        let difference = 1.14 * (background.luminance > luminance ? background.response.x - response.x : background.response.y - response.y)
        return abs(background.luminance - luminance) < 0.0005 || abs(difference) < 0.1 ? 0 : 100 * (difference - copysign(0.027, difference))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func relativeLuminance(sRGB: SIMD3<Double>) -> Double { simd_dot(simd_clamp(sRGB, .zero, .one), SIMD3(0.2126, 0.7152, 0.0722)) }

private func contrastRatio(_ ink: Double, _ ground: Double) -> Double { (max(ground, ink) + 0.05) / (min(ground, ink) + 0.05) }

extension PerceptualColor {
    public var prefersLightForeground: Bool { relativeLuminance(sRGB: linear(.sRGB)) <= sqrt(0.05 * 1.05) - 0.05 }

    // --- [MEASUREMENTS] ----------------------------------------------------------------

    public func contrast(against background: Self, backing: Self? = nil, algorithm: Contrast.Algorithm = .wcag21, view: (Self) -> Self = \.self) -> Double? {
        let paper = backing.map(background.composited) ?? background
        switch paper.alpha {
        case 1:
            let ground = view(paper).linear(.sRGB)
            let ink = view(alpha == 1 ? self : composited(over: paper)).linear(.sRGB)
            return switch algorithm {
            case .wcag21: contrastRatio(relativeLuminance(sRGB: ink), relativeLuminance(sRGB: ground))
            case .apca: APCA(ink).contrast(against: APCA(ground, background: true))
            }
        default: return nil
        }
    }

    public func margin(_ minimum: Contrast, against backdrops: [Self], backing: Self? = nil, view: @escaping (Self) -> Self = \.self) -> Double {
        Contrast.Evaluation(backdrops: backdrops, backing: backing, view: view).margin(of: self, minimum)
    }

    public func meets(_ minimum: Contrast, against backdrops: [Self], backing: Self? = nil, view: @escaping (Self) -> Self = \.self) -> Bool {
        margin(minimum, against: backdrops, backing: backing, view: view) >= 1
    }

    // --- [SOLVING] ---------------------------------------------------------------------

    public func withContrast(
        _ minimum: Contrast, against backdrops: [Self], in gamut: Gamut? = nil, toward direction: Contrast.Direction? = nil, backing: Self? = nil, view: @escaping (Self) -> Self = \.self
    ) -> Contrast.Solution { Contrast.Evaluation(backdrops: backdrops, backing: backing, view: view).solve(minimum, from: self, in: gamut, toward: direction) }

    public func tones(
        _ minimums: [Contrast], against backdrops: [Self], in gamut: Gamut = .sRGB, hueShift: Double = 0, backing: Self? = nil, view: @escaping (Self) -> Self = \.self
    ) -> [Contrast.Solution] { Contrast.Evaluation(backdrops: backdrops, backing: backing, view: view).tones(minimums, from: self, in: gamut, hueShift: hueShift) }
}

func refined<Value, Failure: Error>(
    from failed: Double, to passed: (point: Double, value: Value), steps: Int = Float.significandBitCount + 1, along curve: (Double) throws(Failure) -> Value, where accepts: (Value) -> Bool
) throws(Failure) -> Value {
    let middle = failed + (passed.point - failed) / 2
    let value = try steps > 0 && middle != failed && middle != passed.point ? curve(middle) : nil
    return switch value {
    case let value? where accepts(value): try refined(from: failed, to: (middle, value), steps: steps - 1, along: curve, where: accepts)
    case .some: try refined(from: middle, to: passed, steps: steps - 1, along: curve, where: accepts)
    case nil: passed.value
    }
}

func firstAccepted<Value, Failure: Error>(
    from start: Double, to end: Double, steps: Int = Float.significandBitCount + 1, along curve: (Double) throws(Failure) -> Value, where accepts: (Value) -> Bool
) throws(Failure) -> Value? {
    let initial = try curve(start)
    let final = try accepts(initial) ? nil : curve(end)
    return switch final {
    case nil: initial
    case let final? where accepts(final): try refined(from: start, to: (end, final), steps: steps, along: curve, where: accepts)
    case .some: nil
    }
}
