using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Rasm.RhinoCommon.Shells;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum HostOutputKind {
    None,
    PlugIn,
    Skin,
}

internal sealed record ShellRow(string TypeId, string Name, bool Exposed) {
    internal static ShellRow Read(string row)
        => row.IndexOfAny(['=', '+']) switch {
            < 0 => new(row, "", Exposed: false),
            var at => new(row[..at].Trim(), row[(at + 1)..].Trim(), row[at] is '='),
        };
}

internal sealed record ShellOptions(string Body, HostOutputKind Kind, ImmutableArray<ShellRow> Shells, ImmutableArray<string> Registrations, ImmutableArray<string> Fields) {
    internal string Toolbars { get; private init; } = "";
    internal bool WritesToolbars { get; private init; }

    internal string BodyName => Path.GetFileNameWithoutExtension(Body);

    internal static ShellOptions Read(AnalyzerConfigOptions global) {
        string Value(string property) => global.TryGetValue($"build_property.{property}", out string? value) ? value.Trim() : "";

        IEnumerable<string> Rows(string property)
            => Value(property).Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static row => row.Trim()).Where(static row => row.Length > 0);

        return new(
            Value("PlugInBody"),
            Enum.TryParse(Value("RhinoOutputKind"), ignoreCase: true, out HostOutputKind kind) ? kind : HostOutputKind.None,
            [.. Rows("PlugInShellTypes").Select(ShellRow.Read).Where(static row => row.TypeId.Length > 0)],
            [.. Rows("PlugInRegistrationTypes").Distinct(StringComparer.Ordinal)],
            [.. Rows("PlugInProjectedFieldTypes").Distinct(StringComparer.Ordinal)]) {
            Toolbars = Value("PlugInToolbarMember"),
            WritesToolbars = bool.TryParse(Value("WritesRhinoToolbars"), out bool writes) && writes,
        };
    }
}

internal sealed record ShellSource(string Hint, string Text);

internal sealed record ShellPlan(ImmutableArray<ShellSource> Sources, ImmutableArray<Diagnostic> Diagnostics) {
    internal static ShellPlan Empty { get; } = new([], []);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ShellDiagnostics {
    internal static readonly DiagnosticDescriptor s_missingType = new("SHELL001", "Generator row names no type",
        "Shell, registration or projected field row '{0}' names no type", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_missingInput = new("SHELL002", "Nothing supplies a parameter of a shell",
        "{0} parameter {1} is neither host {2} nor registrations it takes", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_missingOverride = new("SHELL003", "Callback has no compatible override",
        "{0} member {1} matches no overridable signature of host {2}", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_duplicate = new("SHELL004", "Shell name is already taken",
        "{0} receives class name {1} from more than one bind", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_unreachable = new("SHELL005", "Generated code cannot name a class",
        "Declare {0} and its containing types as internal or public and remove any file modifier", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_ambiguousRegistration = new("SHELL006", "Incomparable registration constraints match one type",
        "{0} matches multiple incomparable registrations: {1}", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_ambiguousMember = new("SHELL007", "Host member match is ambiguous",
        "{0} member {1} ambiguously matches host {2} members: {3}", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_missingAbstract = new("SHELL008", "Abstract host member is not implemented",
        "{0} does not implement required abstract member {1} of host {2}", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_collidingProjection = new("SHELL009", "Projected callback name collides",
        "{0} projects colliding member {1} from {2}", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_outputContract = new("SHELL010", "Host output contract is violated",
        "Host output kind {0} is incompatible with {1}: {2}", typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
    internal static readonly DiagnosticDescriptor s_unwrittenToolbars = new("SHELL011", "Nothing writes the toolbars and menus a plug-in declares",
        "{0} is set, but this project has no toolbar writer. Rhino reads toolbars and menus from a .rui file beside the plug-in, so it shows none of these.",
        typeof(ShellDiagnostics).Namespace, DiagnosticSeverity.Warning, isEnabledByDefault: true);

    internal static Diagnostic At(this DiagnosticDescriptor rule, Location site, params object[] values) => Diagnostic.Create(rule, site, values);

    internal static Location Site(this ISymbol symbol)
        => symbol.Locations.Where(static location => location.IsInSource)
            .OrderBy(static location => location.GetMappedLineSpan().Path, StringComparer.Ordinal)
            .ThenBy(static location => location.GetLineSpan().Path, StringComparer.Ordinal)
            .ThenBy(static location => location.SourceSpan.Start)
            .FirstOrDefault() is { } first
            ? (first.GetLineSpan(), first.GetMappedLineSpan()) switch {
                (var line, { IsValid: true } mapped) when !line.Equals(mapped) => Location.Create(line.Path, first.SourceSpan, line.Span, mapped.Path, mapped.Span),
                (var line, _) => Location.Create(line.Path, first.SourceSpan, line.Span),
            }
            : Location.None;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[Generator(LanguageNames.CSharp)]
public sealed class PlugInShells : IIncrementalGenerator {
    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<ShellPlan> plan = context.CompilationProvider.Combine(context.AnalyzerConfigOptionsProvider)
            .Select(static (input, token) => new ShellReader(input.Left, ShellOptions.Read(input.Right.GlobalOptions), token).Read());
        context.RegisterSourceOutput(plan.SelectMany(static (held, _) => held.Sources), static (output, source) => output.AddSource(source.Hint, source.Text));
        context.RegisterSourceOutput(plan.SelectMany(static (held, _) => held.Diagnostics.Distinct()
                .OrderBy(static error => error.Id, StringComparer.Ordinal)
                .ThenBy(static error => error.Location.GetMappedLineSpan().Path, StringComparer.Ordinal)
                .ThenBy(static error => error.Location.SourceSpan.Start)
                .ThenBy(static error => error.GetMessage(CultureInfo.InvariantCulture), StringComparer.Ordinal)),
            static (output, error) => output.ReportDiagnostic(error));
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnwrittenToolbars : DiagnosticAnalyzer {
    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; } = [ShellDiagnostics.s_unwrittenToolbars];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(static start => {
            if (ShellOptions.Read(start.Options.AnalyzerConfigOptionsProvider.GlobalOptions) is { Kind: HostOutputKind.PlugIn, WritesToolbars: false, Toolbars: var id }
                && DocumentationCommentId.GetFirstSymbolForDeclarationId(id, start.Compilation) is { } toolbars)
                start.RegisterOperationAction(assignment => {
                    if (assignment.Operation is ISimpleAssignmentOperation { Target: IPropertyReferenceOperation target } && SymbolEqualityComparer.Default.Equals(target.Property, toolbars))
                        assignment.ReportDiagnostic(ShellDiagnostics.s_unwrittenToolbars.At(target.Syntax.GetLocation(), toolbars.ToDisplayString(SymbolDisplayFormat.CSharpShortErrorMessageFormat)));
                }, OperationKind.SimpleAssignment);
        });
    }
}
