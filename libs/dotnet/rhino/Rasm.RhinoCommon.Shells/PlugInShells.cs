using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.RhinoCommon.Shells;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum HostOutputKind {
    Unspecified,
    PlugIn,
    Skin,
}

internal readonly struct EquatableArray<T>(ImmutableArray<T> items) : IEquatable<EquatableArray<T>> where T : IEquatable<T> {
    private readonly ImmutableArray<T> _items = items.IsDefault ? [] : items;

    internal ImmutableArray<T> Items => _items.IsDefault ? [] : _items;

    internal int Length => Items.Length;

    internal bool IsEmpty => Items.IsEmpty;

    internal T this[int index] => Items[index];

    public ImmutableArray<T>.Enumerator GetEnumerator() => Items.GetEnumerator();

    public bool Equals(EquatableArray<T> other) => Items.AsSpan().SequenceEqual(other.Items.AsSpan());

    public override bool Equals(object? obj) => obj is EquatableArray<T> other && Equals(other);

    public override int GetHashCode()
        => Items.Aggregate(0, static (hash, item) => unchecked((hash * 397) ^ EqualityComparer<T>.Default.GetHashCode(item)));

    public static bool operator ==(EquatableArray<T> left, EquatableArray<T> right) => left.Equals(right);

    public static bool operator !=(EquatableArray<T> left, EquatableArray<T> right) => !left.Equals(right);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ShellBindRow(string TypeId, string? ExposedName, string Suffix);

internal sealed record ShellOptions(
    string Body,
    HostOutputKind OutputKind,
    EquatableArray<ShellBindRow> Shells,
    EquatableArray<string> Registrations);

internal sealed record SyntaxCandidate(
    string MetadataName,
    string TreePath,
    int IdentifierStart,
    string SimpleName,
    bool IsFileLocal,
    bool HasBaseList);

internal sealed record SourceSite(TextSpan Span, FileLinePositionSpan Line, FileLinePositionSpan Mapped) {
    internal static SourceSite None { get; } = new(default, default, default);

    internal string SortPath => Line.IsValid ? Line.Path : "";

    internal static SourceSite From(Location location)
        => location.IsInSource ? new(location.SourceSpan, location.GetLineSpan(), location.GetMappedLineSpan()) : None;

    internal Location ToLocation()
        => this switch {
            { Line.IsValid: false } => Location.None,
            (var span, var line, { IsValid: true } mapped) when !line.Equals(mapped) => Location.Create(line.Path, span, line.Span, mapped.Path, mapped.Span),
            (var span, var line, _) => Location.Create(line.Path, span, line.Span),
        };
}

internal closed record ShellFinding(SourceSite Site) {
    internal sealed record MissingType(string Row, SourceSite Site) : ShellFinding(Site);

    internal sealed record MissingInput(string Bind, string Member, string Host, SourceSite Site) : ShellFinding(Site);

    internal sealed record MissingOverride(string Bind, string Member, string Host, SourceSite Site) : ShellFinding(Site);

    internal sealed record DuplicateShell(string Definition, string Name, SourceSite Site) : ShellFinding(Site);

    internal sealed record UnreachableType(string Type, SourceSite Site) : ShellFinding(Site);

    internal sealed record AmbiguousRegistration(string Type, string Candidates, SourceSite Site) : ShellFinding(Site);

    internal sealed record AmbiguousHostMember(string Subject, string Member, string Host, string Candidates, SourceSite Site) : ShellFinding(Site);

    internal sealed record MissingAbstractMember(string Subject, string Member, string Host, SourceSite Site) : ShellFinding(Site);

    internal sealed record CollidingProjection(string Subject, string Member, string Conflicting, SourceSite Site) : ShellFinding(Site);

    internal sealed record OutputContract(string OutputKind, string Subject, string Detail, SourceSite Site) : ShellFinding(Site);

    internal (string RuleId, string Path, int Start, string Key) OrderKey
        => this switch {
            MissingType finding => (PlugInShells.s_missingType.Id, Site.SortPath, Site.Span.Start, finding.Row),
            MissingInput finding => (PlugInShells.s_missingInput.Id, Site.SortPath, Site.Span.Start, $"{finding.Bind}:{finding.Member}:{finding.Host}"),
            MissingOverride finding => (PlugInShells.s_missingOverride.Id, Site.SortPath, Site.Span.Start, $"{finding.Bind}:{finding.Member}:{finding.Host}"),
            DuplicateShell finding => (PlugInShells.s_duplicate.Id, Site.SortPath, Site.Span.Start, $"{finding.Definition}:{finding.Name}"),
            UnreachableType finding => (PlugInShells.s_unreachable.Id, Site.SortPath, Site.Span.Start, finding.Type),
            AmbiguousRegistration finding => (PlugInShells.s_ambiguousRegistration.Id, Site.SortPath, Site.Span.Start, $"{finding.Type}:{finding.Candidates}"),
            AmbiguousHostMember finding => (PlugInShells.s_ambiguousMember.Id, Site.SortPath, Site.Span.Start, $"{finding.Subject}:{finding.Member}:{finding.Host}:{finding.Candidates}"),
            MissingAbstractMember finding => (PlugInShells.s_missingAbstract.Id, Site.SortPath, Site.Span.Start, $"{finding.Subject}:{finding.Member}:{finding.Host}"),
            CollidingProjection finding => (PlugInShells.s_collidingProjection.Id, Site.SortPath, Site.Span.Start, $"{finding.Subject}:{finding.Member}:{finding.Conflicting}"),
            OutputContract finding => (PlugInShells.s_outputContract.Id, Site.SortPath, Site.Span.Start, $"{finding.OutputKind}:{finding.Subject}:{finding.Detail}"),
        };

    internal Diagnostic ToDiagnostic()
        => this switch {
            MissingType finding => Diagnostic.Create(PlugInShells.s_missingType, Site.ToLocation(), finding.Row),
            MissingInput finding => Diagnostic.Create(PlugInShells.s_missingInput, Site.ToLocation(), finding.Bind, finding.Member, finding.Host),
            MissingOverride finding => Diagnostic.Create(PlugInShells.s_missingOverride, Site.ToLocation(), finding.Bind, finding.Member, finding.Host),
            DuplicateShell finding => Diagnostic.Create(PlugInShells.s_duplicate, Site.ToLocation(), finding.Definition, finding.Name),
            UnreachableType finding => Diagnostic.Create(PlugInShells.s_unreachable, Site.ToLocation(), finding.Type),
            AmbiguousRegistration finding => Diagnostic.Create(PlugInShells.s_ambiguousRegistration, Site.ToLocation(), finding.Type, finding.Candidates),
            AmbiguousHostMember finding => Diagnostic.Create(PlugInShells.s_ambiguousMember, Site.ToLocation(), finding.Subject, finding.Member, finding.Host, finding.Candidates),
            MissingAbstractMember finding => Diagnostic.Create(PlugInShells.s_missingAbstract, Site.ToLocation(), finding.Subject, finding.Member, finding.Host),
            CollidingProjection finding => Diagnostic.Create(PlugInShells.s_collidingProjection, Site.ToLocation(), finding.Subject, finding.Member, finding.Conflicting),
            OutputContract finding => Diagnostic.Create(PlugInShells.s_outputContract, Site.ToLocation(), finding.OutputKind, finding.Subject, finding.Detail),
        };
}

internal sealed record BodyParameterPlan(string? Declaration, string ArgumentExpression);

internal sealed record BodyProjectionPlan(string MemberName, string TypeText, string ValueExpression);

internal sealed record BodyEntryPlan(
    string MethodName,
    string HostParameterName,
    string HostTypeText,
    string RawReturnTypeText,
    string CallExpression,
    EquatableArray<BodyParameterPlan> Parameters,
    EquatableArray<BodyProjectionPlan> Projections,
    bool IsSingleUnprojected);

internal sealed record RegistrationSetPlan(string ElementTypeText, string PropertyName, EquatableArray<string> Calls);

internal sealed record BodyPlan(EquatableArray<BodyEntryPlan> Entries, EquatableArray<RegistrationSetPlan> RegistrationSets);

internal sealed record HostBodyIdentity(
    string RelativePath,
    string AssemblyName,
    string AssemblyVersion,
    string PublicKeyToken,
    string EntryTypeName,
    EquatableArray<string> HostAssemblies);

internal sealed record HostMirrorDelegatePlan(string DelegateName, string ReturnTypeText, EquatableArray<string> ParameterDeclarations);

internal sealed record HostOverridePlan(string MemberName, string AccessibilityKeyword, string SignatureText, string BodyText);

internal closed record HostExportPlan(string ClassName) {
    internal sealed record Exposed(string ClassName, string EntryMethodName, string DelegateTypeText) : HostExportPlan(ClassName);

    internal sealed record HostedClass(
        string ClassName,
        string HostTypeText,
        string EntryMethodName,
        string BindDelegateTypeText,
        string ReturnTypeText,
        string BoundFieldName,
        string MembersFieldName,
        string BindMethodName,
        EquatableArray<HostMirrorDelegatePlan> Mirrors,
        EquatableArray<string> BindArguments,
        EquatableArray<HostOverridePlan> Overrides) : HostExportPlan(ClassName);
}

internal sealed record HostPlan(HostBodyIdentity Body, EquatableArray<HostExportPlan> Exports);

internal sealed record ShellPlan(BodyPlan? Body, HostPlan? Host, EquatableArray<ShellFinding> Findings) {
    internal static ShellPlan Empty { get; } = new(null, null, default);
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
    internal static readonly DiagnosticDescriptor s_ambiguousRegistration = Rule("SHELL006", "Incomparable registration constraints match one type",
        "{0} matches multiple incomparable registrations: {1}");
    internal static readonly DiagnosticDescriptor s_ambiguousMember = Rule("SHELL007", "Host member match is ambiguous",
        "{0} member {1} ambiguously matches host {2} members: {3}");
    internal static readonly DiagnosticDescriptor s_missingAbstract = Rule("SHELL008", "Abstract host member is not implemented",
        "{0} does not implement required abstract member {1} of host {2}");
    internal static readonly DiagnosticDescriptor s_collidingProjection = Rule("SHELL009", "Projected callback name collides",
        "{0} projects colliding member {1} from {2}");
    internal static readonly DiagnosticDescriptor s_outputContract = Rule("SHELL010", "Host output contract is violated",
        "Host output kind {0} is incompatible with {1}: {2}");

    private static DiagnosticDescriptor Rule(string id, string title, string message)
        => new(id, title, message, typeof(PlugInShells).Namespace, DiagnosticSeverity.Error, isEnabledByDefault: true);

    // --- [PIPELINE]

    public void Initialize(IncrementalGeneratorInitializationContext context) {
        IncrementalValueProvider<ShellOptions> options = context.AnalyzerConfigOptionsProvider
            .Select(static (config, _) => ShellReader.ReadOptions(config.GlobalOptions));

        IncrementalValueProvider<EquatableArray<SyntaxCandidate>> candidates = context.SyntaxProvider
            .CreateSyntaxProvider(
                predicate: static (node, _) => ShellReader.IsCandidateDeclaration(node),
                transform: static (syntax, token) => ShellReader.ReadSyntaxCandidate(syntax, token))
            .Where(static candidate => candidate is not null)
            .Select(static (candidate, _) => candidate!)
            .Collect()
            .Select(static (collected, _) => ShellReader.NormalizeCandidates(collected));

        IncrementalValueProvider<ShellPlan> plan = context.CompilationProvider
            .Combine(options)
            .Combine(candidates)
            .Select(static (input, token) => ShellReader.Plan(input.Left.Left, input.Left.Right, input.Right, token));

        context.RegisterSourceOutput(plan, static (output, model) => ShellWriter.Emit(output, model));
    }
}
