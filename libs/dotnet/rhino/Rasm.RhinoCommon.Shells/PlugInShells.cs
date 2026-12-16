using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Rasm.RhinoCommon.Shells;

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

    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<(string Body, string Shells, string Registrations)> options =
            context.AnalyzerConfigOptionsProvider.Select(static (config, _) => ShellReader.Options(config.GlobalOptions));
        IncrementalValueProvider<(ImmutableArray<(string Name, string Source)> Sources, ImmutableArray<Diagnostic> Findings)> generation =
            context.CompilationProvider.Combine(options).Select(static (input, token) =>
                ShellReader.Read(input.Left, input.Right.Body, input.Right.Shells, input.Right.Registrations, token));

        context.RegisterSourceOutput(generation.SelectMany(static (result, _) => result.Findings),
            static (output, finding) => output.ReportDiagnostic(finding));
        context.RegisterSourceOutput(generation.SelectMany(static (result, _) => result.Sources),
            static (output, file) => output.AddSource(file.Name, file.Source));
    }
}
