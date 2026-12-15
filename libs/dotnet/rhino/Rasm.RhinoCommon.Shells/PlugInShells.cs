using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.RhinoCommon.Shells;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly struct EquatableArray<T>(ImmutableArray<T> items) : IEquatable<EquatableArray<T>> where T : IEquatable<T> {
    public ImmutableArray<T> Items => items.IsDefault ? [] : items;

    public bool IsEmpty => Items.IsEmpty;

    public bool Equals(EquatableArray<T> other) => Items.AsSpan().SequenceEqual(other.Items.AsSpan());

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is EquatableArray<T> other && Equals(other);

    public override int GetHashCode() => Items.Aggregate(17, static (hash, item) => unchecked(hash * 31 + item.GetHashCode()));
}

internal readonly record struct ShellSpec(string Type, string? Exposed, string Suffix);

internal readonly record struct ShellOptions(string Body, EquatableArray<ShellSpec> Shells);

internal readonly record struct Place(string Path, TextSpan Span, LinePositionSpan Lines) {
    public static Place Of(Location location) => new(location.SourceTree?.FilePath ?? "", location.SourceSpan, location.GetLineSpan().Span);
}

internal readonly record struct Finding(string Id, EquatableArray<string> Arguments, Place? At) {
    public static Finding Of(string id, params string[] arguments) => new(id, new([.. arguments]), At: null);
}

internal readonly record struct BindSpec(
    string ContainingType,
    string MethodName,
    string? Exposed,
    string Suffix,
    string ReturnType,
    string? ProjectedType,
    string? ProjectedValue,
    string ParameterList,
    string ArgumentList,
    EquatableArray<string> Constraints,
    EquatableArray<string> Namespaces,
    EquatableArray<Finding> Findings);

internal readonly record struct ClassSpec(string Name, string? Namespace, EquatableArray<string> Interfaces, Place Place);

// --- [COMPOSITION] ---------------------------------------------------------------------

[Generator(LanguageNames.CSharp)]
public sealed class PlugInShells : IIncrementalGenerator {

    // --- [DESCRIPTORS]

    private static readonly ImmutableDictionary<string, DiagnosticDescriptor> s_rules = new[] {
        Rule("SHELL001", "Shell row names no type", "PlugInShellTypes row '{0}' names no type"),
        Rule("SHELL002", "Bind parameter names no host member", "{0} parameter {1} names no member of host {2}"),
        Rule("SHELL003", "Body member matches no overridable host member", "{0} member {1} matches no overridable member of host {2}"),
        Rule("SHELL004", "Binds give one definition one class name", "{0} receives class name {1} from more than one bind"),
    }.ToImmutableDictionary(static rule => rule.Id, StringComparer.Ordinal);

    private static DiagnosticDescriptor Rule(string id, string title, string message)
        => new(id, title, message, typeof(PlugInShells).Namespace!, DiagnosticSeverity.Error, isEnabledByDefault: true);

    // --- [PIPELINE]

    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<ShellOptions> options = context.AnalyzerConfigOptionsProvider.Select(static (config, _) => ShellReader.Options(config.GlobalOptions));

        IncrementalValueProvider<(EquatableArray<BindSpec> Binds, EquatableArray<Finding> Findings)> bound = context.CompilationProvider
            .Combine(options)
            .Select(static (held, _) => held.Right.Body.Length > 0 ? ShellReader.Binds(held.Left, held.Right.Shells.Items) : default);

        IncrementalValuesProvider<ClassSpec> classes = context.SyntaxProvider.CreateSyntaxProvider(
                static (node, _) => node is ClassDeclarationSyntax { BaseList: not null, Parent: BaseNamespaceDeclarationSyntax or CompilationUnitSyntax },
                static (syntax, token) => ShellReader.Class(syntax, token))
            .Where(static item => item is not null)
            .Select(static (item, _) => item!.Value);

        context.RegisterSourceOutput(bound.Select(static (held, _) => held.Findings), static (output, findings) => Report(output, findings));

        context.RegisterSourceOutput(
            classes.Combine(bound).Select(static (entered, _) => ShellWriter.Entering(entered.Left, entered.Right.Binds.Items)),
            static (output, written) => Emitted(output, written));

        context.RegisterSourceOutput(
            context.CompilationProvider.Combine(options).Select(static (held, _) => held.Right.Body.Length > 0 ? ShellWriter.Shells(held.Left, held.Right) : default),
            static (output, written) => Emitted(output, written));
    }

    private static void Emitted(SourceProductionContext output, (string HintName, string? Source, EquatableArray<Finding> Findings) written) {
        Report(output, written.Findings);
        if (written.Source is { } source) output.AddSource(written.HintName, source);
    }

    private static void Report(SourceProductionContext output, EquatableArray<Finding> findings) {
        foreach (Finding finding in findings.Items)
            output.ReportDiagnostic(Diagnostic.Create(s_rules[finding.Id], finding.At is { } at ? Location.Create(at.Path, at.Span, at.Lines) : Location.None, [.. finding.Arguments.Items]));
    }
}
