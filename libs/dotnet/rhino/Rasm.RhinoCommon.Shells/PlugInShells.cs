using System.Collections.Immutable;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.RhinoCommon.Shells;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum HostOutputKind {
    None,
    PlugIn,
    Skin,
}

[CollectionBuilder(typeof(EquatableArray), nameof(EquatableArray.Create))]
internal readonly struct EquatableArray<T>(ImmutableArray<T> items) : IEquatable<EquatableArray<T>> where T : notnull, IEquatable<T> {
    internal ImmutableArray<T> Items { get => field.IsDefault ? [] : field; } = items;

    public ImmutableArray<T>.Enumerator GetEnumerator() => Items.GetEnumerator();

    public bool Equals(EquatableArray<T> other) => Items.AsSpan().SequenceEqual(other.Items.AsSpan());

    public override bool Equals([NotNullWhen(true)] object? obj) => obj is EquatableArray<T> other && Equals(other);

    public override int GetHashCode() => Items.Aggregate(0, static (hash, item) => unchecked((hash * 397) ^ EqualityComparer<T>.Default.GetHashCode(item)));

    public static bool operator ==(EquatableArray<T> left, EquatableArray<T> right) => left.Equals(right);

    public static bool operator !=(EquatableArray<T> left, EquatableArray<T> right) => !left.Equals(right);
}

internal static class EquatableArray {
    internal static EquatableArray<T> Create<T>(ReadOnlySpan<T> items) where T : notnull, IEquatable<T> => new([.. items]);
}

// --- [OPTIONS] -------------------------------------------------------------------------

internal closed record ShellName(string Text) {
    internal sealed record Suffix(string Text) : ShellName(Text);

    internal sealed record Exposed(string Text) : ShellName(Text);

    internal string For(INamedTypeSymbol type)
        => this switch {
            Suffix { Text: var suffix } => type.Name + suffix,
            Exposed { Text: var name } => name,
        };
}

internal sealed record ShellRow(string TypeId, ShellName Name) {
    internal static ShellRow Read(string row)
        => row.IndexOfAny(['=', '+']) switch {
            < 0 => new(row, new ShellName.Suffix("")),
            var at => new(row[..at].Trim(), row[at] switch {
                '=' => new ShellName.Exposed(row[(at + 1)..].Trim()),
                _ => new ShellName.Suffix(row[(at + 1)..].Trim()),
            }),
        };
}

internal sealed record ShellOptions(string Body, HostOutputKind Kind, EquatableArray<ShellRow> Shells, EquatableArray<string> Registrations) {
    internal string BodyName => Path.GetFileNameWithoutExtension(Body);

    internal static ShellOptions Read(AnalyzerConfigOptions global)
        => new(
            Value(global, "PlugInBody"),
            Enum.TryParse(Value(global, "RhinoOutputKind"), ignoreCase: true, out HostOutputKind kind) ? kind : HostOutputKind.None,
            [.. Rows(Value(global, "PlugInShellTypes")).Select(ShellRow.Read).Where(static row => row.TypeId.Length > 0)],
            [.. Rows(Value(global, "PlugInRegistrationTypes")).Distinct(StringComparer.Ordinal).OrderBy(static row => row, StringComparer.Ordinal)]);

    private static string Value(AnalyzerConfigOptions global, string property)
        => global.TryGetValue($"build_property.{property}", out string? value) ? value.Trim() : "";

    private static IEnumerable<string> Rows(string value)
        => value.Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static row => row.Trim()).Where(static row => row.Length > 0);
}

// --- [FINDINGS] ------------------------------------------------------------------------

internal sealed record SourceSite(TextSpan Span, FileLinePositionSpan Line, FileLinePositionSpan Mapped) {
    internal static SourceSite None { get; } = new(default, default, default);

    internal string SortPath => Mapped.IsValid ? Mapped.Path : Line.IsValid ? Line.Path : "";

    internal static SourceSite Of(ISymbol symbol)
        => symbol.Locations
            .Where(static location => location.IsInSource)
            .Select(static location => new SourceSite(location.SourceSpan, location.GetLineSpan(), location.GetMappedLineSpan()))
            .OrderBy(static site => site.SortPath, StringComparer.Ordinal)
            .ThenBy(static site => site.Line.Path, StringComparer.Ordinal)
            .ThenBy(static site => site.Span.Start)
            .FirstOrDefault() ?? None;

    internal Location ToLocation()
        => this switch {
            { Line.IsValid: false } => Location.None,
            { Mapped.IsValid: true } when !Line.Equals(Mapped) => Location.Create(Line.Path, Span, Line.Span, Mapped.Path, Mapped.Span),
            _ => Location.Create(Line.Path, Span, Line.Span),
        };
}

internal closed record ShellFinding(SourceSite Site) {
    internal sealed record MissingType(string Row) : ShellFinding(SourceSite.None);

    internal sealed record MissingInput(string Subject, string Member, string Host, SourceSite Site) : ShellFinding(Site);

    internal sealed record MissingOverride(string Subject, string Member, string Host, SourceSite Site) : ShellFinding(Site);

    internal sealed record DuplicateShell(string Definition, string Name, SourceSite Site) : ShellFinding(Site);

    internal sealed record UnreachableType(string Type, SourceSite Site) : ShellFinding(Site);

    internal sealed record AmbiguousRegistration(string Type, string Candidates, SourceSite Site) : ShellFinding(Site);

    internal sealed record AmbiguousHostMember(string Subject, string Member, string Host, string Candidates, SourceSite Site) : ShellFinding(Site);

    internal sealed record MissingAbstractMember(string Subject, string Member, string Host, SourceSite Site) : ShellFinding(Site);

    internal sealed record CollidingProjection(string Subject, string Member, string Conflicting, SourceSite Site) : ShellFinding(Site);

    internal sealed record OutputContract(HostOutputKind Kind, string Subject, string Detail, SourceSite Site) : ShellFinding(Site);

    private static readonly DiagnosticDescriptor s_missingType = Rule("SHELL001", "Generator row names no type",
        "PlugInShellTypes or PlugInRegistrationTypes row '{0}' names no type");
    private static readonly DiagnosticDescriptor s_missingInput = Rule("SHELL002", "Bind parameter has no compatible host member",
        "{0} parameter {1} has no compatible member of host {2}");
    private static readonly DiagnosticDescriptor s_missingOverride = Rule("SHELL003", "Callback has no compatible override",
        "{0} member {1} matches no overridable signature of host {2}");
    private static readonly DiagnosticDescriptor s_duplicate = Rule("SHELL004", "Shell name is already taken",
        "{0} receives class name {1} from more than one bind");
    private static readonly DiagnosticDescriptor s_unreachable = Rule("SHELL005", "Generated code cannot name a class",
        "Declare {0} and its containing types as internal or public and remove any file modifier");
    private static readonly DiagnosticDescriptor s_ambiguousRegistration = Rule("SHELL006", "Incomparable registration constraints match one type",
        "{0} matches multiple incomparable registrations: {1}");
    private static readonly DiagnosticDescriptor s_ambiguousMember = Rule("SHELL007", "Host member match is ambiguous",
        "{0} member {1} ambiguously matches host {2} members: {3}");
    private static readonly DiagnosticDescriptor s_missingAbstract = Rule("SHELL008", "Abstract host member is not implemented",
        "{0} does not implement required abstract member {1} of host {2}");
    private static readonly DiagnosticDescriptor s_collidingProjection = Rule("SHELL009", "Projected callback name collides",
        "{0} projects colliding member {1} from {2}");
    private static readonly DiagnosticDescriptor s_outputContract = Rule("SHELL010", "Host output contract is violated",
        "Host output kind {0} is incompatible with {1}: {2}");

    internal Diagnostic Diagnostic
        => this switch {
            MissingType held => Diagnostic.Create(s_missingType, Site.ToLocation(), held.Row),
            MissingInput held => Diagnostic.Create(s_missingInput, Site.ToLocation(), held.Subject, held.Member, held.Host),
            MissingOverride held => Diagnostic.Create(s_missingOverride, Site.ToLocation(), held.Subject, held.Member, held.Host),
            DuplicateShell held => Diagnostic.Create(s_duplicate, Site.ToLocation(), held.Definition, held.Name),
            UnreachableType held => Diagnostic.Create(s_unreachable, Site.ToLocation(), held.Type),
            AmbiguousRegistration held => Diagnostic.Create(s_ambiguousRegistration, Site.ToLocation(), held.Type, held.Candidates),
            AmbiguousHostMember held => Diagnostic.Create(s_ambiguousMember, Site.ToLocation(), held.Subject, held.Member, held.Host, held.Candidates),
            MissingAbstractMember held => Diagnostic.Create(s_missingAbstract, Site.ToLocation(), held.Subject, held.Member, held.Host),
            CollidingProjection held => Diagnostic.Create(s_collidingProjection, Site.ToLocation(), held.Subject, held.Member, held.Conflicting),
            OutputContract held => Diagnostic.Create(s_outputContract, Site.ToLocation(), held.Kind.ToString(), held.Subject, held.Detail),
        };

    internal static EquatableArray<ShellFinding> Sorted(IEnumerable<ShellFinding> findings)
        => [
            .. findings.Distinct()
                .Select(static finding => (Finding: finding, finding.Diagnostic))
                .OrderBy(static row => row.Diagnostic.Id, StringComparer.Ordinal)
                .ThenBy(static row => row.Finding.Site.SortPath, StringComparer.Ordinal)
                .ThenBy(static row => row.Finding.Site.Span.Start)
                .ThenBy(static row => row.Diagnostic.GetMessage(CultureInfo.InvariantCulture), StringComparer.Ordinal)
                .Select(static row => row.Finding),
        ];

    private static DiagnosticDescriptor Rule(string id, string title, string message)
        => new(id, title, message, typeof(ShellFinding).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Projection(string Member, string TypeText, string Value);

internal sealed record BodyEntry(
    string Name,
    string Receiver,
    string HostType,
    string ReturnType,
    string Call,
    string Local,
    EquatableArray<string> Parameters,
    EquatableArray<Projection> Projections);

internal sealed record RegistrationSet(string Type, string Property, EquatableArray<string> Calls);

internal sealed record HostIdentity(string Path, string Name, string Version, string Token, EquatableArray<string> Shared);

internal sealed record Mirror(string Name, string ReturnType, EquatableArray<string> Parameters);

internal sealed record HostOverride(string Name, string Accessibility, string Signature, string Body);

internal closed record HostExport(string ClassName, string Entry, string Delegate) {
    internal sealed record Exposed(string ClassName, string Entry, string Delegate) : HostExport(ClassName, Entry, Delegate);

    internal sealed record Hosted(
        string ClassName,
        string Entry,
        string Delegate,
        string HostType,
        string ReturnType,
        string Shell,
        string Field,
        EquatableArray<Mirror> Mirrors,
        EquatableArray<string> Arguments,
        EquatableArray<HostOverride> Overrides) : HostExport(ClassName, Entry, Delegate);
}

internal closed record ShellOutput {
    internal sealed record Nothing : ShellOutput;

    internal sealed record Body(EquatableArray<BodyEntry> Entries, EquatableArray<RegistrationSet> Sets) : ShellOutput;

    internal sealed record Host(HostIdentity Identity, string Context, EquatableArray<HostExport> Exports) : ShellOutput;
}

internal sealed record SyntaxCandidate(string MetadataName, string TreePath, int IdentifierStart, string SimpleName, bool IsFileLocal);

internal sealed record ShellPlan(ShellOutput Output, EquatableArray<ShellFinding> Findings) {
    internal static ShellPlan Empty { get; } = new(new ShellOutput.Nothing(), Findings: []);
}

internal sealed record ShellSource(string Hint, string Text);

// --- [COMPOSITION] ---------------------------------------------------------------------

[Generator(LanguageNames.CSharp)]
public sealed class PlugInShells : IIncrementalGenerator {
    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<EquatableArray<SyntaxCandidate>> candidates = context.SyntaxProvider
            .CreateSyntaxProvider(
                predicate: static (node, _) => ShellReader.IsCandidateDeclaration(node),
                transform: ShellReader.ReadSyntaxCandidate)
            .Where(static candidate => candidate is not null)
            .Select(static (candidate, _) => candidate!)
            .Collect()
            .Select(static (collected, _) => ShellReader.NormalizeCandidates(collected));
        IncrementalValueProvider<ShellPlan> plan = context.AnalyzerConfigOptionsProvider
            .Select(static (config, _) => ShellOptions.Read(config.GlobalOptions))
            .Combine(context.CompilationProvider)
            .Combine(candidates)
            .Select(static (input, token) => ShellReader.Plan(input.Left.Right, input.Left.Left, input.Right, token));
        context.RegisterSourceOutput(plan.SelectMany(static (held, _) => ShellWriter.Sources(held.Output)), static (output, source) => output.AddSource(source.Hint, source.Text));
        context.RegisterSourceOutput(plan.SelectMany(static (held, _) => held.Findings.Items), static (output, finding) => output.ReportDiagnostic(finding.Diagnostic));
    }
}
