public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct EditorSyntax: Sendable, Equatable {
    // --- [ROLES]

    public enum Role: CaseIterable, Hashable, Sendable {
        case plain
        case keyword
        case type
        case function
        case variable
        case string
        case number
        case comment
        case `operator`
        case punctuation
        case lineNumber
    }

    public enum Highlight: Sendable {
        case currentLine
        case selection
        case addition
        case removal
        case modification
    }

    // --- [FOREGROUND]

    private let overrides: [Role: Color]

    public init(_ overrides: [Role: Color] = [:]) {
        self.overrides = overrides
    }

    func foreground(for role: Role, in environment: EnvironmentValues, on background: Color) -> Color {
        let palette = environment.interfaceTheme.colors
        let fallback: Color =
            switch role {
                case .plain, .variable: palette.primary
                case .keyword: .purple
                case .type: .teal
                case .function: palette.accent
                case .string: palette[.destructive]
                case .number: .indigo
                case .comment, .operator, .punctuation, .lineNumber: palette.secondary
            }
        return palette.foreground(overrides[role] ?? fallback, on: background, in: environment)
    }

    // --- [HIGHLIGHTS]

    public func highlight(_ mark: Highlight, in environment: EnvironmentValues) -> Color {
        let palette = environment.interfaceTheme.colors
        let increased = environment.colorSchemeContrast == .increased
        let statusOpacity = increased ? 0.23 : 0.12

        let (role, opacity, target): (InterfacePalette.Role, Double, Double?)
        switch mark {
            case .currentLine: (role, opacity, target) = (.accent, 0.1, increased ? 1.2 : 1.1)
            case .addition: (role, opacity, target) = (.success, statusOpacity, nil)
            case .removal: (role, opacity, target) = (.destructive, statusOpacity, nil)
            case .modification: (role, opacity, target) = (.info, statusOpacity, nil)
            case .selection: return palette.selection
        }
        let canvas = palette.opaque(palette.canvas, in: environment)
        let wash = palette[role].opacity(opacity).resolve(in: environment).composited(over: canvas)
        return Color(target.flatMap { wash.adjustedContrast(against: canvas, minimum: $0) } ?? wash)
    }
}
