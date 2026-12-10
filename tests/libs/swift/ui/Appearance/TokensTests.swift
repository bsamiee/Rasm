@testable import Appearance
import CasePathsCore
import CustomDump
import Errors
import Foundation
import SwiftUI
import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct TokensTests {
    @Test
    func typographyRolesAndJsonValidationEnforceKnownKeysAndFiniteScales() throws {
        let scale = try #require(Typography.Scale(rawValue: 1.15))
        let typography = Typography(
            faces: [.code: .custom(postScriptName: "Menlo-Regular")],
            scale: scale,
        )
        let resolved = typography.font(for: .code)
        let encoded = try JSONEncoder().encode(typography)
        let decoded = try JSONDecoder().decode(Typography.self, from: encoded)
        let unknownKeyJSON = Data(#"{"scale":1.0,"extra":"invalid"}"#.utf8)
        let unknownFaceJSON = Data(#"{"unknown":{}}"#.utf8)
        let invalidScaleJSON = Data(#"{"scale":9.0}"#.utf8)
        let missingFontFallback = Typography(faces: [.body: .custom(postScriptName: "NonExistentFontXYZ-Regular")])
        let distinctCodeFont = resolved != typography.font(for: .body)
        let roleCountMatches = Typography.Role.allCases.count == 13
        let missingFallsBack = missingFontFallback.font(for: .body) == Font.system(.body)

        expectNoDifference(decoded, typography)
        #expect(distinctCodeFont)
        #expect(roleCountMatches)
        #expect(missingFallsBack)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Typography.self, from: unknownKeyJSON)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Typography.Face.self, from: unknownFaceJSON)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(Typography.self, from: invalidScaleJSON)
        }
    }

    @Test
    func metricsDensitiesAreMonotonicAndHairlineScalesWithContrast() throws {
        let compact = Density.compact
        let regular = Density.regular
        let comfortable = Density.comfortable
        let standardHairline = hairlineStrokeWidth(pixelLength: 0.5, contrast: .standard)
        let increasedHairline = hairlineStrokeWidth(pixelLength: 0.5, contrast: .increased)
        let negativeSpacingJSON = Data(#"{"itemSpacing":-4}"#.utf8)
        let unknownMetricKeyJSON = Data(#"{"density":"compact","bogus":12}"#.utf8)
        let spacingMonotonic = compact.spacingScale.md <= regular.spacingScale.md && regular.spacingScale.md <= comfortable.spacingScale.md
        let radiiMonotonic = compact.cornerRadii.panel <= regular.cornerRadii.panel && regular.cornerRadii.panel <= comfortable.cornerRadii.panel
        let hairlineExact = abs(standardHairline - 0.5) < 1e-6 && abs(increasedHairline - 1.0) < 1e-6

        #expect(spacingMonotonic)
        #expect(radiiMonotonic)
        #expect(hairlineExact)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(MetricsOverride.self, from: negativeSpacingJSON)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(MetricsOverride.self, from: unknownMetricKeyJSON)
        }
    }

    @Test
    func themeUniformsMatchShaderABILayoutAndProjectDisplayP3ChannelsAndMetrics() {
        let theme = Theme.default
        let darkUniforms = theme.uniforms(colorScheme: .dark, contrast: .standard, pixelLength: 0.5)
        let lightIncreasedUniforms = theme.uniforms(colorScheme: .light, contrast: .increased, pixelLength: 0.5)
        let tiers: Set<SurfaceTier> = [
            .panel,
            .clearPanel,
            .notchBezel(expanded: true),
            .control(),
            .field(isFocused: true),
            .selection(strength: .selected),
            .track(.ultraThin),
            .opaque(.panel),
        ]
        let layoutMatchesABI =
            MemoryLayout<ThemeUniforms>.size == 224
            && MemoryLayout<ThemeUniforms>.stride == 224
            && MemoryLayout<ThemeUniforms>.alignment == 16
            && MemoryLayout<ThemeUniforms>.offset(of: \.canvas) == 0
            && MemoryLayout<ThemeUniforms>.offset(of: \.shadow) == 192
            && MemoryLayout<ThemeUniforms>.offset(of: \.cornerRadius) == 208
            && MemoryLayout<ThemeUniforms>.offset(of: \.hairlineWidth) == 212
            && MemoryLayout<ThemeUniforms>.offset(of: \.contrastScale) == 216
            && MemoryLayout<ThemeUniforms>.offset(of: \.pixelScale) == 220
        let tierCountCorrect = tiers.count == 8
        let colorsAdapt = darkUniforms.canvas != lightIncreasedUniforms.canvas && darkUniforms.primaryInk != darkUniforms.canvas
        let metricsMatch =
            darkUniforms.cornerRadius == Float(theme.radii.panel)
            && darkUniforms.hairlineWidth == Float(0.5)
            && lightIncreasedUniforms.hairlineWidth == Float(1.0)
            && darkUniforms.contrastScale == Float(1.0)
            && lightIncreasedUniforms.contrastScale == Float(1.5)
            && darkUniforms.pixelScale == Float(2.0)

        #expect(layoutMatchesABI)
        #expect(tierCountCorrect)
        #expect(colorsAdapt)
        #expect(metricsMatch)
    }

    @Test
    func themeErrorCoversAllReasonsWithLocalizedRecoveryAndUnderlyingCause() {
        let sampleID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
        let otherID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
        let sampleURL = URL(filePath: "/tmp/theme.json")
        let underlying = NSError(domain: "AppearanceTests", code: 42)
        let allReasons: [ThemeError.Reason] = [
            .unsupportedVersion(2),
            .invalidName(sampleID),
            .invalidColor(sampleID),
            .missingParent(document: otherID, parent: sampleID),
            .inheritanceCycle(document: otherID, ancestor: sampleID),
            .duplicateDocument(sampleID),
            .mismatchedReplacement(original: sampleID, replacement: otherID),
            .staleDocument(sampleID),
            .staleFile(sampleURL),
            .oversizedDocument(sampleID, bytes: 2_000_000),
            .oversizedFile(sampleURL, bytes: 2_000_000),
            .invalidFileURL(sampleURL),
            .invalidDirectory(sampleURL),
            .notRegularFile(sampleURL),
            .decoding(cause: underlying),
            .encoding(cause: underlying),
            .filesystem(cause: underlying),
            .coordination(directory: sampleURL, file: sampleURL, cause: underlying),
            .unsolvedContrast(residual: 0.25),
        ]
        let allHaveRecovery = allReasons.allSatisfy { reason in
            let suggestion = ThemeError(subject: "theme", reason: reason).recoverySuggestion
            return !(suggestion?.isEmpty ?? true)
        }
        let missing = ThemeError(document: otherID, reason: .missingParent(document: otherID, parent: sampleID))
        let decoding = ThemeError(subject: "theme.json", reason: .decoding(cause: underlying))
        let hasMissingCase = missing.reason.is(\.missingParent)
        let hasDecodingCase = decoding.reason.is(\.decoding)
        let exposesCause = (decoding.errorUserInfo[NSUnderlyingErrorKey] as? NSError) == underlying

        let expectedReasonCount = allReasons.count == 19

        #expect(expectedReasonCount)
        #expect(allHaveRecovery)
        #expect(hasMissingCase)
        #expect(hasDecodingCase)
        #expect(exposesCause)
    }
}
