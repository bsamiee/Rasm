@testable internal import Appearance
internal import CasePathsCore
internal import CustomDump
internal import Errors
internal import Foundation
internal import SwiftUI
internal import Testing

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

        expectNoDifference(decoded, typography)
        #expect(resolved != typography.font(for: .body))
        #expect(missingFontFallback.font(for: .body) == Font.system(.body))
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
    func customFontValidationPreservesFixedPitchRequirementAcrossRoles() {
        let typography = Typography(faces: [
            .body: .custom(postScriptName: "Helvetica"),
            .code: .custom(postScriptName: "Helvetica"),
        ])
        let customBody = Font.custom("Helvetica", size: 13, relativeTo: .body)
        let systemCode = Font.system(.body, design: .monospaced)

        #expect(typography.font(for: .body) == customBody)
        #expect(typography.font(for: .code) == systemCode)
        #expect(typography.font(for: .body) == customBody)
    }

    @Test
    func surfaceInteractivityInheritsConfigurationOnlyInAutomaticMode() {
        let enabled = SurfaceConfiguration(interactiveGlassByDefault: true)
        let disabled = SurfaceConfiguration(interactiveGlassByDefault: false)
        #expect(SurfaceInteractivity.automatic.isInteractive(in: enabled, isEnabled: true))
        #expect(!SurfaceInteractivity.automatic.isInteractive(in: disabled, isEnabled: true))
        #expect(SurfaceInteractivity.interactive.isInteractive(in: disabled, isEnabled: true))
        #expect(!SurfaceInteractivity.passive.isInteractive(in: enabled, isEnabled: true))
        #expect(!SurfaceInteractivity.automatic.isInteractive(in: enabled, isEnabled: false))
        #expect(!SurfaceInteractivity.interactive.isInteractive(in: enabled, isEnabled: false))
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
        let colorsAdapt = darkUniforms.canvas != lightIncreasedUniforms.canvas && darkUniforms.primaryInk != darkUniforms.canvas
        let metricsMatch =
            darkUniforms.cornerRadius == Float(theme.radii.panel)
            && darkUniforms.hairlineWidth == Float(0.5)
            && lightIncreasedUniforms.hairlineWidth == Float(1.0)
            && darkUniforms.contrastScale == Float(1.0)
            && lightIncreasedUniforms.contrastScale == Float(1.5)
            && darkUniforms.pixelScale == Float(2.0)

        #expect(layoutMatchesABI)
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
            .colorScheme(cause: ColorError(subject: "theme", reason: .unsolvedContrast(residual: 0.25))),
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

        #expect(allHaveRecovery)
        #expect(hasMissingCase)
        #expect(hasDecodingCase)
        #expect(exposesCause)
    }
}
