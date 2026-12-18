using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.RhinoCommon.Shells;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ShellOutput {
    internal sealed record Source(string Name, string Code) : ShellOutput {
        internal override void Emit(SourceProductionContext output) => output.AddSource(Name, Code);
    }

    internal closed record Finding : ShellOutput {
        internal sealed record MissingType(string Row) : Finding;

        internal sealed record MissingMember(DiagnosticDescriptor Rule, string Bind, string Member, string Host) : Finding;

        internal sealed record Duplicate(string Definition, string Name) : Finding;

        internal sealed record Unreachable(string Type) : Finding;

        private (TextSpan Span, FileLinePositionSpan Line, FileLinePositionSpan Mapped) Site { get; init; }

        internal Finding At(Location location)
            => this with { Site = (location.SourceSpan, location.GetLineSpan(), location.GetMappedLineSpan()) };

        private Location Where => Site switch {
            { Line.IsValid: false } => Location.None,
            (var span, var line, { IsValid: true } mapped) when !line.Equals(mapped) => Location.Create(line.Path, span, line.Span, mapped.Path, mapped.Span),
            (var span, var line, _) => Location.Create(line.Path, span, line.Span),
        };

        internal sealed override void Emit(SourceProductionContext output)
            => output.ReportDiagnostic(this switch {
                MissingType missing => Diagnostic.Create(PlugInShells.s_missingType, Location.None, missing.Row),
                MissingMember missing => Diagnostic.Create(missing.Rule, Where, missing.Bind, missing.Member, missing.Host),
                Duplicate duplicate => Diagnostic.Create(PlugInShells.s_duplicate, Where, duplicate.Definition, duplicate.Name),
                Unreachable unreachable => Diagnostic.Create(PlugInShells.s_unreachable, Where, unreachable.Type),
            });
    }

    internal abstract void Emit(SourceProductionContext output);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[Generator(LanguageNames.CSharp)]
public sealed class PlugInShells : IIncrementalGenerator {

    // --- [DIAGNOSTICS]

    internal static readonly DiagnosticDescriptor s_missingType = Rule("SHELL001", "Generator row names no type",
        "PlugInShellTypes or PlugInRegistrationTypes row '{0}' names no type");
    internal static readonly DiagnosticDescriptor s_missingInput = Rule("SHELL002", "Bind parameter has no compatible host member",
        "{0} parameter {1} has no compatible member of host {2}");
    internal static readonly DiagnosticDescriptor s_missingOverride = Rule("SHELL003", "Callback has no compatible override",
        "{0} member {1} matches no overridable signature of host {2}");
    internal static readonly DiagnosticDescriptor s_duplicate = Rule("SHELL004", "Shell name is already taken",
        "{0} receives class name {1} from more than one bind");
    internal static readonly DiagnosticDescriptor s_unreachable = Rule("SHELL005", "Generated code cannot name a class",
        "Declare {0} and its containing types as internal or public and remove any file modifier");

    private static DiagnosticDescriptor Rule(string id, string title, string message)
        => new(id, title, message, typeof(PlugInShells).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);

    // --- [PIPELINE]

    public void Initialize(IncrementalGeneratorInitializationContext context)
        => context.RegisterSourceOutput(context.CompilationProvider
            .Combine(context.AnalyzerConfigOptionsProvider.Select(static (config, _) => ShellReader.Options(config.GlobalOptions)))
            .SelectMany(static (input, token) => ShellReader.Read(input.Left, input.Right, token)),
            static (output, item) => item.Emit(output));
}
