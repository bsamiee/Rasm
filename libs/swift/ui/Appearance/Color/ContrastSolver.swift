internal import Algorithms
internal import Foundation
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum SchemeVariant: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case fidelity
    case tonal
    case vibrant
    case monochrome
}

public enum SchemeContrast: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case standard
    case high

    fileprivate var swiftUIContrast: ColorSchemeContrast {
        switch self {
            case .standard: .standard
            case .high: .increased
        }
    }
}

public enum SchemeMode: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case light
    case dark

    fileprivate var roomTarget: Double {
        switch self {
            case .light: 1.0
            case .dark: 0.0
        }
    }
}

public enum SchemeRoleKey: String, CaseIterable, Codable, CodingKeyRepresentable, Hashable, Sendable {
    case canvas
    case surface
    case panel
    case overlay
    case elevated
    case disabledSurface
    case hover
    case pressed
    case highlight
    case selected
    case dangerSurface
    case foreground
    case secondary
    case muted
    case accent
    case success
    case warning
    case danger
    case info
    case disabled
    case controlBorder
    case borderFocused
    case borderAccent
    case borderDanger
    case inverse
    case foregroundHover
    case foregroundPressed
    case accentForeground
    case accentHover
    case accentPressed
    case dangerForeground
    case dangerHover
    case dangerPressed
    case borderSubtle
    case border
    case scrim
    case shadow
}

// --- [CONSTANTS] -----------------------------------------------------------------------

private let rankedContrastRequirements: [ContrastRequirement] = [
    .ui,
    .large,
    .text,
    .body,
]

private let precisionDigits: Double = 6.0

private let groundOrder: [SchemeRoleKey] = [.canvas, .surface, .panel, .overlay, .elevated]
private let planeOrder: [SchemeRoleKey] = [.canvas, .surface, .panel]
private let raisedOrder: [SchemeRoleKey] = [.overlay, .elevated]

private enum WashInkKind {
    case pole
    case accent
    case danger
}

private let washSpecs: [(key: SchemeRoleKey, ink: WashInkKind, steps: Double)] = [
    (.hover, .pole, 2.0),
    (.pressed, .pole, 4.0),
    (.highlight, .accent, 2.0),
    (.selected, .accent, 4.0),
    (.dangerSurface, .danger, 4.0),
    (.disabledSurface, .pole, 1.0),
]

private let verificationContrastRoles: [(key: SchemeRoleKey, requirement: ContrastRequirement)] = [
    (.foreground, .body),
    (.secondary, .text),
    (.muted, .text),
    (.accent, .text),
    (.success, .text),
    (.warning, .text),
    (.danger, .text),
    (.info, .text),
    (.disabled, .ui),
    (.controlBorder, .ui),
    (.borderFocused, .ui),
    (.borderAccent, .ui),
    (.borderDanger, .ui),
]

private let verificationLabelGroups: [(key: SchemeRoleKey, fills: [SchemeRoleKey])] = [
    (.inverse, [.foreground, .foregroundHover, .foregroundPressed]),
    (.accentForeground, [.accent, .accentHover, .accentPressed]),
    (.dangerForeground, [.danger, .dangerHover, .dangerPressed]),
]

// --- [MODELS] --------------------------------------------------------------------------

public struct ColorScale: Equatable, Hashable, Sendable {
    public let backdrops: [PerceptualColor]
    public let stops: [PerceptualColor]

    public init(backdrops: [PerceptualColor], stops: [PerceptualColor]) {
        self.backdrops = backdrops
        self.stops = stops
    }

    public static func solve(
        seed: PerceptualColor,
        backdrops: [PerceptualColor],
        targets: [ContrastRequirement],
        gamut: ColorGamut = .sRGB,
        shift: Double = 0.0,
        view: (PerceptualColor) -> PerceptualColor = \.self,
    ) -> Self {
        let lch = seed.oklch
        let anchor = lch.lightness
        let chroma = lch.chroma
        let hue = lch.hue
        let share: Double =
            hue.map { angle in
                let sourceGamut = seed.gamut ?? gamut
                let cusp = sourceGamut.findCuspOKLCH(hueDegrees: angle).chroma
                return cusp > 0 ? min(max(chroma / cusp, 0.0), 1.0) : 0.0
            } ?? 0.0
        func tone(_ lightness: Double) -> PerceptualColor {
            let toneHue = hue.map { angle in constrainAngle(angle + shift * (lightness - anchor)) }
            let toneChroma = toneHue.map { angle in share == 0 ? 0.0 : share * gamut.maximumChroma(lightness: lightness, hueDegrees: angle) } ?? 0.0
            return toneChroma <= 4e-6
                ? PerceptualColor(oklchLightness: lightness, chroma: 0.0, hue: nil, alpha: seed.alpha)
                : PerceptualColor(oklchLightness: lightness, chroma: toneChroma, hue: toneHue, alpha: seed.alpha)
        }
        let extreme =
            [0.0, 1.0].max { lhs, rhs in
                let leftColor = tone(lhs)
                let rightColor = tone(rhs)
                let leftMin = targets.map { level in leftColor.margin(against: backdrops, requirement: level, view: view) }.min() ?? 0.0
                let rightMin = targets.map { level in rightColor.margin(against: backdrops, requirement: level, view: view) }.min() ?? 0.0
                return leftMin < rightMin
            } ?? 1.0
        let backdropLightnesses: [Double] = backdrops.map(\.oklch.lightness)
        let start =
            backdropLightnesses.min { lhs, rhs in
                abs(extreme - lhs) < abs(extreme - rhs)
            } ?? 0.5
        let rawStops = targets.map { level in
            PerceptualColor.solve(
                curve: tone,
                accepts: { candidate in candidate.meetsMinimum(against: backdrops, requirement: level, view: view) },
                from: start,
                to: extreme,
            ) ?? tone(extreme)
        }
        let orderedStops: [PerceptualColor] =
            targets.count <= 1
            ? rawStops
            : Array(
                rawStops
                    .sorted { lhs, rhs in abs(extreme - lhs.oklch.lightness) > abs(extreme - rhs.oklch.lightness) }
                    .uniqued()
            )
        return Self(backdrops: backdrops, stops: orderedStops)
    }

    public func color(meeting requirement: ContrastRequirement) -> PerceptualColor? {
        stops.first { stop in stop.meetsMinimum(against: backdrops, requirement: requirement) }
    }
}

public struct SchemeSeeds: Codable, Equatable, Hashable, Sendable {
    public var light: PerceptualColor
    public var dark: PerceptualColor
    public var accent: PerceptualColor
    public var success: PerceptualColor
    public var warning: PerceptualColor
    public var danger: PerceptualColor
    public var info: PerceptualColor

    public init(
        light: PerceptualColor = PerceptualColor(oklchLightness: 0.96, chroma: 0.008, hue: 260.0),
        dark: PerceptualColor = PerceptualColor(oklchLightness: 0.15, chroma: 0.008, hue: 260.0),
        accent: PerceptualColor = PerceptualColor(oklchLightness: 0.60, chroma: 0.18, hue: 32.0),
        success: PerceptualColor = PerceptualColor(oklchLightness: 0.60, chroma: 0.16, hue: 148.0),
        warning: PerceptualColor = PerceptualColor(oklchLightness: 0.70, chroma: 0.16, hue: 80.0),
        danger: PerceptualColor = PerceptualColor(oklchLightness: 0.58, chroma: 0.20, hue: 25.0),
        info: PerceptualColor = PerceptualColor(oklchLightness: 0.60, chroma: 0.16, hue: 245.0),
    ) {
        self.light = light
        self.dark = dark
        self.accent = accent
        self.success = success
        self.warning = warning
        self.danger = danger
        self.info = info
    }
}

public struct SolvedSchemeRoles: Codable, Equatable, Hashable, Sendable {
    public let values: [SchemeRoleKey: PerceptualColor]
    public let chart: [PerceptualColor]
    public let sequential: [PerceptualColor]
    public let diverging: [PerceptualColor]

    public subscript(key: SchemeRoleKey) -> PerceptualColor {
        values[key] ?? .clear
    }
}

public enum VerificationFinding: Equatable, Hashable, Sendable {
    case contrast(
        mode: SchemeMode,
        role: SchemeRoleKey,
        index: Int,
        backdrop: [SchemeRoleKey],
        algorithm: ContrastAlgorithm,
        measured: Double,
        minimum: Double,
    )
    case distinction(
        mode: SchemeMode,
        role: SchemeRoleKey,
        backdrop: SchemeRoleKey,
        distance: Double,
        minimum: Double,
    )

    fileprivate var ratio: Double {
        switch self {
            case .contrast(_, _, _, _, _, let measured, let minimum):
                measured / max(minimum, 1e-12)
            case .distinction(_, _, _, let distance, let minimum):
                distance / max(minimum, 1e-12)
        }
    }

    fileprivate var residual: Double {
        switch self {
            case .contrast(_, _, _, _, _, let measured, let minimum):
                minimum - measured
            case .distinction(_, _, _, let distance, let minimum):
                minimum - distance
        }
    }

    fileprivate var descriptionSubject: String {
        switch self {
            case .contrast(let mode, let role, let index, let backdrop, let algorithm, _, _):
                ([mode.rawValue, role.rawValue, String(index + 1), "on"] + backdrop.map(\.rawValue) + [algorithm.rawValue]).joined(separator: " ")
            case .distinction(let mode, let role, let backdrop, _, _):
                [mode.rawValue, role.rawValue, "from", backdrop.rawValue].joined(separator: " ")
        }
    }
}

public struct SolvedColorScheme: Equatable, Hashable, Sendable {
    // --- [DEFAULT]

    public static let `default`: Self = {
        let fallbackSeeds = SchemeSeeds(
            light: PerceptualColor(oklchLightness: 0.98, chroma: 0.0, hue: nil),
            dark: PerceptualColor(oklchLightness: 0.12, chroma: 0.0, hue: nil),
        )
        switch derive().flatMapError({ _ in derive(seeds: fallbackSeeds) }) {
            case .success(let scheme): return scheme
            case .failure(let error): preconditionFailure("Default color scheme failed verification: \(error)")
        }
    }()

    // --- [PROPERTIES]

    public let seeds: SchemeSeeds
    public let variant: SchemeVariant
    public let contrast: SchemeContrast
    public let distinction: Double
    public let gamut: ColorGamut
    public let lightViewing: ViewingConditions
    public let darkViewing: ViewingConditions
    public let light: SolvedSchemeRoles
    public let dark: SolvedSchemeRoles

    // --- [DERIVATION]

    public static func derive(
        seeds: SchemeSeeds = SchemeSeeds(),
        variant: SchemeVariant = .fidelity,
        contrast: SchemeContrast = .standard,
        distinction: Double = PerceptualColor.jnd,
        gamut: ColorGamut = .sRGB,
        viewing: (light: ViewingConditions, dark: ViewingConditions)? = nil,
    ) -> Result<Self, ThemeError> {
        let settled = settleSeeds(seeds, variant: variant, gamut: gamut, viewing: viewing)
        let lines = (
            accent: settled.lightViewing.correlates(of: settled.hues.accent),
            success: settled.lightViewing.correlates(of: settled.hues.success),
            warning: settled.lightViewing.correlates(of: settled.hues.warning),
            danger: settled.lightViewing.correlates(of: settled.hues.danger),
            info: settled.lightViewing.correlates(of: settled.hues.info),
        )
        let lightSolved = deriveRoles(
            canvas: settled.tuned.light,
            pole: settled.tuned.dark,
            hues: settled.hues,
            lines: lines,
            contrast: contrast,
            gamut: gamut,
            distinction: distinction,
            viewing: settled.lightViewing,
        )
        let darkSolved = deriveRoles(
            canvas: settled.tuned.dark,
            pole: settled.tuned.light,
            hues: settled.hues,
            lines: lines,
            contrast: contrast,
            gamut: gamut,
            distinction: distinction,
            viewing: settled.darkViewing,
        )
        let bands = contrastLadder(for: contrast).count
        let separationMinimum = 2.0 * distinction
        func growChart(
            heldLight: [PerceptualColor],
            heldDark: [PerceptualColor],
            index: Int,
            misses: Int,
        ) -> (light: [PerceptualColor], dark: [PerceptualColor]) {
            let nextLight = lightSolved.candidate(index)
            let nextDark = darkSolved.candidate(index)
            let lightConfusable = heldLight.contains { existing in
                ColorDeficiency.isConfusable(existing, nextLight, minimumDistance: separationMinimum, method: .ok)
            }
            let darkConfusable = heldDark.contains { existing in
                ColorDeficiency.isConfusable(existing, nextDark, minimumDistance: separationMinimum, method: .ok)
            }
            let isFresh = !lightConfusable && !darkConfusable
            let nextHeldLight = isFresh ? heldLight + [nextLight] : heldLight
            let nextHeldDark = isFresh ? heldDark + [nextDark] : heldDark
            let nextMisses = isFresh ? 0 : misses + 1
            return nextMisses >= bands
                ? (nextHeldLight, nextHeldDark)
                : growChart(heldLight: nextHeldLight, heldDark: nextHeldDark, index: index + 1, misses: nextMisses)
        }
        let chart = growChart(heldLight: [lightSolved.candidate(0)], heldDark: [darkSolved.candidate(0)], index: 1, misses: 0)
        let lightRoles = SolvedSchemeRoles(
            values: lightSolved.values,
            chart: chart.light,
            sequential: lightSolved.sequential,
            diverging: lightSolved.diverging,
        )
        let darkRoles = SolvedSchemeRoles(
            values: darkSolved.values,
            chart: chart.dark,
            sequential: darkSolved.sequential,
            diverging: darkSolved.diverging,
        )
        let scheme = Self(
            seeds: seeds,
            variant: variant,
            contrast: contrast,
            distinction: max(distinction, PerceptualColor.jnd),
            gamut: gamut,
            lightViewing: settled.lightViewing,
            darkViewing: settled.darkViewing,
            light: lightRoles,
            dark: darkRoles,
        )
        let findings = scheme.verify()
        guard let worst = findings.min(by: { lhs, rhs in lhs.ratio < rhs.ratio }) else {
            return .success(scheme)
        }
        return .failure(ThemeError(subject: worst.descriptionSubject, reason: .unsolvedContrast(residual: worst.residual)))
    }

    public static func solve(
        mode: SchemeMode,
        seeds: SchemeSeeds = SchemeSeeds(),
        variant: SchemeVariant = .fidelity,
        contrast: SchemeContrast = .standard,
        distinction: Double = PerceptualColor.jnd,
        gamut: ColorGamut = .sRGB,
    ) -> Result<Self, ThemeError> {
        let initial = derive(seeds: seeds, variant: variant, contrast: contrast, distinction: distinction, gamut: gamut)
        if case .success = initial { return initial }
        let startSeed = mode == .light ? seeds.light : seeds.dark
        let atLightness: (Double) -> PerceptualColor = { lightness in
            startSeed.withOKLCH(lightness: { _ in lightness }, in: gamut)
        }
        let withSeed: (PerceptualColor) -> SchemeSeeds = { candidate in
            SchemeSeeds(
                light: mode == .light ? candidate : seeds.light,
                dark: mode == .dark ? candidate : seeds.dark,
                accent: seeds.accent,
                success: seeds.success,
                warning: seeds.warning,
                danger: seeds.danger,
                info: seeds.info,
            )
        }
        let startL = startSeed.oklch.lightness
        guard
            let hosted = PerceptualColor.solve(
                curve: atLightness,
                accepts: { candidate in
                    let settled = settleSeeds(withSeed(candidate), variant: variant, gamut: gamut, viewing: nil)
                    let canvas = mode == .light ? settled.tuned.light : settled.tuned.dark
                    let pole = mode == .light ? settled.tuned.dark : settled.tuned.light
                    let viewing = mode == .light ? settled.lightViewing : settled.darkViewing
                    return arrangeGrounds(
                        canvas: canvas,
                        pole: pole,
                        hues: settled.hues,
                        contrast: contrast,
                        gamut: gamut,
                        distinction: distinction,
                        viewing: viewing,
                    ).admissible
                },
                from: startL,
                to: mode.roomTarget,
            )
        else { return initial }
        guard
            let solvedSeed = PerceptualColor.solve(
                curve: atLightness,
                accepts: { candidate in
                    (try? derive(seeds: withSeed(candidate), variant: variant, contrast: contrast, distinction: distinction, gamut: gamut).get()) != nil
                },
                from: hosted.oklch.lightness,
                to: mode.roomTarget,
            )
        else { return initial }
        return derive(seeds: withSeed(solvedSeed), variant: variant, contrast: contrast, distinction: distinction, gamut: gamut)
    }

    public static func mode(for canvas: PerceptualColor) -> SchemeMode {
        let whiteMargin = PerceptualColor.white.margin(against: [canvas], requirement: .text)
        let blackMargin = PerceptualColor.black.margin(against: [canvas], requirement: .text)
        return whiteMargin > blackMargin ? .dark : .light
    }

    // --- [QUERIES]

    public func roles(for mode: SchemeMode) -> SolvedSchemeRoles {
        switch mode {
            case .light: light
            case .dark: dark
        }
    }

    public func token(_ key: SchemeRoleKey) -> (light: PerceptualColor, dark: PerceptualColor, isAdaptive: Bool) {
        let lightColor = light[key]
        let darkColor = dark[key]
        return (lightColor, darkColor, lightColor != darkColor)
    }

    public func requirement(for key: SchemeRoleKey) -> ContrastRequirement? {
        let base: ContrastRequirement? =
            verificationContrastRoles.first { pair in pair.key == key }?.requirement
            ?? (verificationLabelGroups.contains { group in group.key == key } ? .text : nil)
        return base?.promoted(for: contrast.swiftUIContrast)
    }

    public func separation(role: SchemeRoleKey, ground: SchemeRoleKey) -> Double? {
        washSpecs.first { item in item.key == role }.map { spec in spec.steps * distinction }
            ?? (role != ground && groundOrder.contains(role) ? distinction : nil)
    }

    public func verify() -> [VerificationFinding] {
        let contexts: [(mode: SchemeMode, roles: SolvedSchemeRoles, backdrops: [(layers: [SchemeRoleKey], color: PerceptualColor)], sight: SightModel)] = [
            (.light, light, buildBackdrops(from: light.values), lightViewing.sight),
            (.dark, dark, buildBackdrops(from: dark.values), darkViewing.sight),
        ]
        let contrastSpecs: [(role: SchemeRoleKey, requirement: ContrastRequirement, overrideBackdrops: [SchemeRoleKey]?)] =
            verificationContrastRoles.map { pair in (pair.key, pair.requirement, nil) }
            + verificationLabelGroups.map { group in (group.key, .text, group.fills) }
        func checkContrast(
            context: (mode: SchemeMode, roles: SolvedSchemeRoles, backdrops: [(layers: [SchemeRoleKey], color: PerceptualColor)], sight: SightModel),
            role: SchemeRoleKey,
            index: Int,
            color: PerceptualColor,
            requirement: ContrastRequirement,
            behind: [(layers: [SchemeRoleKey], color: PerceptualColor)],
        ) -> [VerificationFinding] {
            let checks = requirement.promoted(for: contrast.swiftUIContrast).checks
            return product(behind, checks).compactMap { backdrop, check in
                let measured = abs(color.contrast(against: backdrop.color, algorithm: check.algorithm, view: context.sight.view))
                return isShort(measured, minimum: check.minimum)
                    ? VerificationFinding.contrast(
                        mode: context.mode,
                        role: role,
                        index: index,
                        backdrop: backdrop.layers,
                        algorithm: check.algorithm,
                        measured: measured,
                        minimum: check.minimum,
                    )
                    : nil
            }
        }
        let contrastFindings: [VerificationFinding] = product(contexts, contrastSpecs).flatMap { context, spec in
            let behind: [(layers: [SchemeRoleKey], color: PerceptualColor)] =
                spec.overrideBackdrops.map { fills in
                    fills.map { fill in ([fill], context.roles[fill]) }
                } ?? context.backdrops
            return checkContrast(
                context: context,
                role: spec.role,
                index: 0,
                color: context.roles[spec.role],
                requirement: spec.requirement,
                behind: behind,
            )
        }
        let seriesContrastFindings: [VerificationFinding] = contexts.flatMap { context in
            context.roles.chart.enumerated().flatMap { index, color in
                checkContrast(
                    context: context,
                    role: .accent,
                    index: index,
                    color: color,
                    requirement: .ui,
                    behind: context.backdrops,
                )
            }
        }
        let separationRoles = groundOrder + washSpecs.map(\.key)
        let distinctionFindings: [VerificationFinding] = product(contexts, product(separationRoles, groundOrder)).compactMap { context, pair in
            let (role, base) = pair
            guard let minimum = separation(role: role, ground: base) else { return nil }
            let composited = context.roles[role].composited(over: context.roles[base])
            let distance = context.sight.distance(from: context.roles[base], to: composited, method: .ok)
            return isShort(distance, minimum: minimum)
                ? VerificationFinding.distinction(
                    mode: context.mode,
                    role: role,
                    backdrop: base,
                    distance: distance,
                    minimum: minimum,
                )
                : nil
        }
        return contrastFindings + seriesContrastFindings + distinctionFindings
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func contrastLadder(for contrast: SchemeContrast) -> [ContrastRequirement] {
    let swiftUIContrast = contrast.swiftUIContrast
    return Array(rankedContrastRequirements.map { requirement in requirement.promoted(for: swiftUIContrast) }.uniqued())
}

private func isShort(_ measured: Double, minimum: Double) -> Bool {
    roundToPrecision(measured, digits: precisionDigits) < minimum
}

private func roundToPrecision(_ value: Double, digits: Double) -> Double {
    guard value != 0, value.isFinite else { return value }
    let intDigits = floor(log10(abs(value))) + 1.0
    let multiplier = pow(10.0, digits - intDigits)
    return floor(value * multiplier + 0.5) / multiplier
}

private func settleSeeds(
    _ seeds: SchemeSeeds,
    variant: SchemeVariant,
    gamut: ColorGamut,
    viewing: (light: ViewingConditions, dark: ViewingConditions)?,
) -> (
    tuned: SchemeSeeds,
    hues: (accent: PerceptualColor, success: PerceptualColor, warning: PerceptualColor, danger: PerceptualColor, info: PerceptualColor),
    lightViewing: ViewingConditions,
    darkViewing: ViewingConditions,
) {
    func fit(_ color: PerceptualColor) -> PerceptualColor {
        color.inGamut(gamut, epsilon: 0) ? color : color.gamutMapped(to: gamut)
    }
    func tuneMode(_ color: PerceptualColor) -> PerceptualColor {
        switch variant {
            case .fidelity: fit(color)
            case .tonal: fit(color.withOKLCH(hue: { _ in seeds.accent.oklch.hue ?? (color.oklch.hue ?? 0.0) }, in: gamut))
            case .vibrant: fit(color)
            case .monochrome: fit(color.withOKLCH(chroma: { _ in 0.0 }, in: gamut))
        }
    }
    func tuneHue(_ color: PerceptualColor) -> PerceptualColor {
        switch variant {
            case .fidelity, .tonal:
                return fit(color)
            case .vibrant:
                let lch = color.oklch
                guard let hue = lch.hue else { return fit(color) }
                let maxChroma = gamut.maximumChroma(lightness: lch.lightness, hueDegrees: hue)
                return fit(PerceptualColor(oklchLightness: lch.lightness, chroma: maxChroma, hue: hue, alpha: color.alpha))
            case .monochrome:
                return fit(color.withOKLCH(chroma: { _ in 0.0 }, in: gamut))
        }
    }
    let tuned = SchemeSeeds(
        light: tuneMode(seeds.light),
        dark: tuneMode(seeds.dark),
        accent: tuneHue(seeds.accent),
        success: tuneHue(seeds.success),
        warning: tuneHue(seeds.warning),
        danger: tuneHue(seeds.danger),
        info: tuneHue(seeds.info),
    )
    let reference = ViewingConditions.srgb
    let luminance = reference.adapting / max(reference.background, 1e-12)
    func conditions(for canvas: PerceptualColor) -> ViewingConditions {
        ViewingConditions(
            white: reference.white,
            luminance: luminance,
            surround: reference.surround * luminance,
            glare: reference.glare,
            background: SightModel.reference.seen(canvas),
        )
    }
    let lightViewing = viewing?.light ?? conditions(for: tuned.light)
    let darkViewing = viewing?.dark ?? conditions(for: tuned.dark)
    return (tuned, (tuned.accent, tuned.success, tuned.warning, tuned.danger, tuned.info), lightViewing, darkViewing)
}

private func arrangeGrounds(
    canvas: PerceptualColor,
    pole: PerceptualColor,
    hues: (accent: PerceptualColor, success: PerceptualColor, warning: PerceptualColor, danger: PerceptualColor, info: PerceptualColor),
    contrast: SchemeContrast,
    gamut: ColorGamut,
    distinction: Double,
    viewing: ViewingConditions,
) -> (grounds: [SchemeRoleKey: PerceptualColor], admissible: Bool) {
    let sight = viewing.sight
    let isDarkerPreference = canvas.luminance > pole.luminance
    let extreme = isDarkerPreference ? PerceptualColor(gamut: gamut, linear: .zero) : PerceptualColor(gamut: gamut, linear: .one)
    let opposite = isDarkerPreference ? PerceptualColor(gamut: gamut, linear: .one) : PerceptualColor(gamut: gamut, linear: .zero)
    let white = PerceptualColor(gamut: gamut, linear: .one)
    let strictest = contrastLadder(for: contrast).last ?? .body
    func keeps(_ ground: PerceptualColor) -> Bool {
        let washBackdrops = washSpecs.map { spec -> PerceptualColor in
            let ink: PerceptualColor =
                switch spec.ink {
                    case .pole: pole
                    case .accent: hues.accent
                    case .danger: hues.danger
                }
            return sight.wash(ink, minimumDistance: spec.steps * distinction, over: [ground]).composited(over: ground)
        }
        return extreme.meetsMinimum(against: [ground] + washBackdrops, requirement: strictest, view: sight.view)
    }
    func admissible(_ grounds: [SchemeRoleKey: PerceptualColor]) -> Bool {
        let ordered = groundOrder.compactMap { key in grounds[key] }
        return ordered.enumerated().allSatisfy { index, ground in
            keeps(ground)
                && ordered.prefix(index).allSatisfy { prior in
                    !isShort(sight.distance(from: prior, to: ground), minimum: distinction)
                }
        }
    }
    func ray(from start: PerceptualColor, to end: PerceptualColor) -> (Double) -> PerceptualColor {
        { step in sight.toward(start, end, step: step * distinction) }
    }
    let planeCount = planeOrder.count
    let planeLayouts: [[SchemeRoleKey: PerceptualColor]] = (0..<planeCount).map { index in
        let poleward = planeCount - 1 - index
        let planes = Dictionary(
            uniqueKeysWithValues: planeOrder.enumerated().map { step, key -> (SchemeRoleKey, PerceptualColor) in
                let color = step <= poleward ? ray(from: canvas, to: pole)(Double(step)) : ray(from: canvas, to: opposite)(Double(step - poleward))
                return (key, color)
            }
        )
        let lightest = planeOrder.compactMap { key in planes[key] }.max { lhs, rhs in lhs.luminance < rhs.luminance } ?? canvas
        let raised = Dictionary(
            uniqueKeysWithValues: raisedOrder.enumerated().map { idx, key in
                (key, ray(from: lightest, to: white)(Double(idx + 1)))
            }
        )
        return planes.merging(raised) { _, rhs in rhs }
    }
    if let valid = planeLayouts.first(where: admissible) {
        return (valid, true)
    }
    let anchorLab = sight.seen(canvas).oklab
    let poleOffset = sight.seen(pole).oklab - anchorLab
    let tintHue = PerceptualColor(oklab: SIMD3(0.0, poleOffset.y, poleOffset.z)).oklch.hue
    func apexRays(for end: PerceptualColor) -> [(Double) -> PerceptualColor] {
        let span = sight.seen(end).oklab - anchorLab
        let spanDot = simd_dot(span, span)
        guard spanDot > 0, let hueAngle = tintHue else { return [] }
        let direction = PerceptualColor(oklchLightness: 0.0, chroma: 1.0, hue: hueAngle).oklab
        let across = direction - span * (simd_dot(direction, span) / spanDot)
        let acrossDot = simd_dot(across, across)
        guard acrossDot > 0 else { return [] }
        let midpoint = anchorLab + span * 0.5
        return [1.0, -1.0].map { sign in
            let height = sign * (sqrt(3.0) / 2.0) * sqrt(spanDot) / sqrt(acrossDot)
            let apex = sight.unseen(PerceptualColor(oklab: midpoint + across * height))
            return ray(from: canvas, to: apex)
        }
    }
    let rays = [ray(from: canvas, to: pole), ray(from: canvas, to: opposite)] + apexRays(for: pole) + apexRays(for: opposite)
    let origin = ray(from: canvas, to: pole)(0.0)
    let scattered = groundOrder.dropFirst().reduce((grounds: [SchemeRoleKey.canvas: origin], placed: [(index: Int, color: PerceptualColor)]())) { state, key in
        let candidates = rays.enumerated().map { index, next -> (index: Int, color: PerceptualColor) in
            let count = state.placed.count { item in item.index == index }
            return (index, next(Double(count + 1)))
        }
        let chosen =
            candidates.first { candidate in
                keeps(candidate.color)
                    && ([origin] + state.placed.map(\.color)).allSatisfy { other in
                        !isShort(sight.distance(from: other, to: candidate.color), minimum: distinction)
                    }
            } ?? candidates[0]
        return (state.grounds.merging([key: chosen.color]) { _, rhs in rhs }, state.placed + [chosen])
    }
    return (scattered.grounds, admissible(scattered.grounds))
}

private func deriveRoles(
    canvas: PerceptualColor,
    pole: PerceptualColor,
    hues: (accent: PerceptualColor, success: PerceptualColor, warning: PerceptualColor, danger: PerceptualColor, info: PerceptualColor),
    lines: (accent: CAMCorrelates, success: CAMCorrelates, warning: CAMCorrelates, danger: CAMCorrelates, info: CAMCorrelates),
    contrast: SchemeContrast,
    gamut: ColorGamut,
    distinction: Double,
    viewing: ViewingConditions,
) -> (values: [SchemeRoleKey: PerceptualColor], sequential: [PerceptualColor], diverging: [PerceptualColor], candidate: (Int) -> PerceptualColor) {
    let ladder = contrastLadder(for: contrast)
    let sight = viewing.sight
    let prefer: LightnessPreference = canvas.luminance > pole.luminance ? .darker : .lighter
    let white = PerceptualColor(gamut: gamut, linear: .one)
    let black = PerceptualColor(gamut: gamut, linear: .zero)
    let grounds = arrangeGrounds(canvas: canvas, pole: pole, hues: hues, contrast: contrast, gamut: gamut, distinction: distinction, viewing: viewing).grounds
    let groundColors = groundOrder.compactMap { key in grounds[key] }
    let washes = Dictionary(
        uniqueKeysWithValues: washSpecs.map { spec -> (SchemeRoleKey, PerceptualColor) in
            let ink: PerceptualColor =
                switch spec.ink {
                    case .pole: pole
                    case .accent: hues.accent
                    case .danger: hues.danger
                }
            return (spec.key, sight.wash(ink, minimumDistance: spec.steps * distinction, over: groundColors))
        }
    )
    let groundAndWashLayers = grounds.merging(washes) { _, rhs in rhs }
    let behind = buildBackdrops(from: groundAndWashLayers).map(\.color)
    func fit(_ color: PerceptualColor) -> PerceptualColor {
        color.inGamut(gamut, epsilon: 0) ? color : color.gamutMapped(to: gamut)
    }
    func solve(_ start: PerceptualColor, _ requirement: ContrastRequirement) -> PerceptualColor {
        start.withContrast(against: behind, requirement: requirement, gamut: gamut, prefer: prefer, view: sight.view)
    }
    let extremeJ = viewing.correlates(of: prefer == .darker ? black : white).j
    func hued(_ target: CAMCorrelates, _ requirement: ContrastRequirement) -> PerceptualColor {
        let curve: (Double) -> PerceptualColor = { lightness in
            PerceptualColor.solve(
                curve: { colorfulness in viewing.color(from: CAMInput(j: lightness, m: colorfulness, h: target.h)) },
                accepts: { color in color.inGamut(gamut) },
                from: target.m,
                to: 0.0,
            ) ?? viewing.color(from: CAMInput(j: lightness, m: 0.0, h: target.h)).gamutMapped(to: gamut)
        }
        return PerceptualColor.solve(
            curve: curve,
            accepts: { color in color.meetsMinimum(against: behind, requirement: requirement, view: sight.view) },
            from: target.j,
            to: extremeJ,
        ) ?? curve(extremeJ)
    }
    let swiftUIContrast = contrast.swiftUIContrast
    let textReq = ContrastRequirement.text.promoted(for: swiftUIContrast)
    let bodyReq = ContrastRequirement.body.promoted(for: swiftUIContrast)
    let uiReq = ContrastRequirement.ui.promoted(for: swiftUIContrast)
    func fill(_ rest: PerceptualColor) -> (hover: PerceptualColor, pressed: PerceptualColor, label: PerceptualColor) {
        let candidates: [PerceptualColor] = [canvas, pole]
        let label =
            candidates.max { lhs, rhs in
                lhs.margin(against: [rest], requirement: textReq, view: sight.view) < rhs.margin(against: [rest], requirement: textReq, view: sight.view)
            } ?? pole
        let probe = sight.toward(rest, label, step: 4.0 * distinction)
        let target =
            label.meetsMinimum(against: [probe], requirement: textReq, view: sight.view)
            ? label
            : rest.withOKLCH(lightness: { _ in label.luminance > rest.luminance ? 0.0 : 1.0 }, in: gamut)
        let hover = fit(sight.toward(rest, target, step: 2.0 * distinction))
        let pressed = fit(sight.toward(rest, target, step: 4.0 * distinction))
        let resolvedLabel = label.withContrast(against: [rest, hover, pressed], requirement: textReq, gamut: gamut, view: sight.view)
        return (hover, pressed, resolvedLabel)
    }
    let threshold = solve(canvas, uiReq)
    let muted = solve(canvas, textReq)
    let foreground = solve(pole, bodyReq)
    let accent = hued(lines.accent, textReq)
    let danger = hued(lines.danger, textReq)
    let edge = hued(lines.accent, uiReq)
    let strong = fill(foreground)
    let primary = fill(accent)
    let destructive = fill(danger)
    let farthestGround =
        groundOrder.compactMap { key in groundAndWashLayers[key] }.max { lhs, rhs in
            sight.distance(from: canvas, to: lhs) < sight.distance(from: canvas, to: rhs)
        } ?? canvas
    let borderSubtle = fit(farthestGround.mixed(with: threshold, ratio: 1.0 / 3.0))
    let border = fit(farthestGround.mixed(with: threshold, ratio: 2.0 / 3.0))
    let targetScrimDistance = sight.distance(from: canvas, to: threshold)
    let scrim =
        PerceptualColor.solve(
            curve: { alpha in black.withAlpha(alpha) },
            accepts: { veil in
                sight.distance(from: veil.composited(over: canvas), to: veil.composited(over: foreground)) <= targetScrimDistance
            },
            from: 0.0,
            to: 1.0,
        ) ?? black
    let shadow = sight.wash(black, minimumDistance: 4.0 * distinction, over: groundColors)
    let values: [SchemeRoleKey: PerceptualColor] = groundAndWashLayers.merging([
        .foreground: foreground,
        .secondary: solve(foreground.mixed(with: muted), textReq),
        .muted: muted,
        .accent: accent,
        .success: hued(lines.success, textReq),
        .warning: hued(lines.warning, textReq),
        .danger: danger,
        .info: hued(lines.info, textReq),
        .disabled: threshold,
        .controlBorder: threshold,
        .borderFocused: edge,
        .borderAccent: edge,
        .borderDanger: hued(lines.danger, uiReq),
        .inverse: strong.label,
        .foregroundHover: strong.hover,
        .foregroundPressed: strong.pressed,
        .accentForeground: primary.label,
        .accentHover: primary.hover,
        .accentPressed: primary.pressed,
        .dangerForeground: destructive.label,
        .dangerHover: destructive.hover,
        .dangerPressed: destructive.pressed,
        .borderSubtle: borderSubtle,
        .border: border,
        .scrim: scrim,
        .shadow: shadow,
    ]) { _, rhs in rhs }
    func turn(_ degrees: Double) -> PerceptualColor {
        hues.accent.withOKLCH(hue: { hue in hue + degrees }, in: gamut)
    }
    func arm(_ seed: PerceptualColor) -> [PerceptualColor] {
        let solvedStops = ColorScale.solve(
            seed: seed,
            backdrops: behind,
            targets: [ladder.first ?? .ui, ladder.last ?? .body],
            gamut: gamut,
            view: sight.view,
        ).stops
        return sampleArcLength(stops: solvedStops, count: rankedContrastRequirements.count, gamut: gamut)
    }
    let sequential = arm(hues.accent)
    let opposing = arm(turn(180.0))
    let diverging = Array(opposing.reversed()) + [threshold] + sequential
    let candidate: (Int) -> PerceptualColor = { index in
        let golden = Double(index) * 180.0 * (3.0 - sqrt(5.0))
        let target = ladder[index % ladder.count]
        return ColorScale.solve(seed: turn(golden), backdrops: behind, targets: [target], gamut: gamut, view: sight.view).stops.first ?? hues.accent
    }
    return (values, sequential, diverging, candidate)
}

private func buildBackdrops(from roles: [SchemeRoleKey: PerceptualColor]) -> [(layers: [SchemeRoleKey], color: PerceptualColor)] {
    groundOrder.flatMap { ground -> [(layers: [SchemeRoleKey], color: PerceptualColor)] in
        let base = roles[ground] ?? .clear
        let washLayers = washSpecs.map { spec -> (layers: [SchemeRoleKey], color: PerceptualColor) in
            let washColor = roles[spec.key] ?? .clear
            return ([spec.key, ground], washColor.composited(over: base))
        }
        return [([ground], base)] + washLayers
    }
}

private func sampleArcLength(stops: [PerceptualColor], count: Int, gamut: ColorGamut) -> [PerceptualColor] {
    guard stops.count >= 2, count > 0 else {
        return Array(repeating: stops.first ?? .black, count: max(count, 1))
    }
    let sampleT: (Double) -> PerceptualColor = { t in
        let clamped = min(max(t, 0.0), 1.0)
        let segmentCount = Double(stops.count - 1)
        let scaled = clamped * segmentCount
        let index = min(Int(floor(scaled)), stops.count - 2)
        let localT = scaled - Double(index)
        return stops[index].mixed(with: stops[index + 1], ratio: localT, in: .oklab)
    }
    let backdrops: [PerceptualColor] = [
        PerceptualColor(gamut: gamut, linear: .zero),
        PerceptualColor(gamut: gamut, linear: .one),
    ]
    func measure(_ points: [(t: Double, color: PerceptualColor)]) -> [(t: Double, color: PerceptualColor, sum: Double)] {
        let distances = points.adjacentPairs().map { pair -> Double in
            backdrops.map { backdrop in
                pair.0.color.composited(over: backdrop).deltaE(to: pair.1.color.composited(over: backdrop), method: .ok)
            }.max() ?? 0.0
        }
        let cumulative = distances.reductions(0.0, +)
        return zip(points, cumulative).map { point, sum in (point.t, point.color, sum) }
    }
    func refine(_ knots: [(t: Double, color: PerceptualColor, sum: Double)], depth: Int) -> [(t: Double, color: PerceptualColor, sum: Double)] {
        let pairs = knots.adjacentPairs().flatMap { pair -> [(t: Double, color: PerceptualColor)] in
            let midT = (pair.0.t + pair.1.t) / 2.0
            return [(midT, sampleT(midT)), (pair.1.t, pair.1.color)]
        }
        let first = knots.first.map { point in [(point.t, point.color)] } ?? []
        let finer = measure(first + pairs)
        let delta = abs((finer.last?.sum ?? 0.0) - (knots.last?.sum ?? 0.0))
        return (delta < 1e-6 || depth >= 6) ? finer : refine(finer, depth: depth + 1)
    }
    let pieces = max(stops.count - 1, 1)
    let initial = (0...pieces).map { idx -> (t: Double, color: PerceptualColor) in
        let t = Double(idx) / Double(pieces)
        return (t, sampleT(t))
    }
    let knots = refine(measure(initial), depth: 0)
    let totalLength = knots.last?.sum ?? 0.0
    return (0..<count).map { idx in
        let fraction = count > 1 ? Double(idx) / Double(count - 1) : 0.5
        let target = totalLength * fraction
        let above = min(max(knots.prefix { knot in knot.sum < target }.count, 1), knots.count - 1)
        let from = knots[above - 1]
        let into = knots[above]
        let span = into.sum - from.sum
        let localRatio = span > 0 ? (target - from.sum) / span : 0.0
        let raw = sampleT(from.t + (into.t - from.t) * localRatio)
        return raw.inGamut(gamut, epsilon: 0) ? raw : raw.gamutMapped(to: gamut)
    }
}
