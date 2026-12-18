using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Mapperly;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MapperlySymbols(CompilationStart host) {
    private readonly ConcurrentDictionary<INamedTypeSymbol, ILookup<string, (IMethodSymbol Mapping, AttributeData Attribute)>> _usesByName = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<IMethodSymbol, (bool Discovered, bool ReplacesMember)> _mappings = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _mapper = host.Type("T:Riok.Mapperly.Abstractions.MapperAttribute");
    private readonly INamedTypeSymbol? _user = host.Type("T:Riok.Mapperly.Abstractions.UserMappingAttribute");
    private readonly INamedTypeSymbol? _named = host.Type("T:Riok.Mapperly.Abstractions.NamedMappingAttribute");
    private readonly INamedTypeSymbol? _factory = host.Type("T:Riok.Mapperly.Abstractions.ObjectFactoryAttribute");
    private readonly INamedTypeSymbol? _fromSource = host.Type("T:Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute");
    private readonly AttributeData? _defaults = FindAttribute(host.Compilation.Assembly, host.Type("T:Riok.Mapperly.Abstractions.MapperDefaultsAttribute"));
    private readonly ImmutableHashSet<ISymbol> _imports = [
        with(SymbolEqualityComparer.Default),
        .. new[] {
            host.Type("T:Riok.Mapperly.Abstractions.UseMapperAttribute"),
            host.Type("T:Riok.Mapperly.Abstractions.UseStaticMapperAttribute"),
            host.Type("T:Riok.Mapperly.Abstractions.UseStaticMapperAttribute`1"),
        }.OfType<ISymbol>(),
    ];
    private readonly ImmutableDictionary<ISymbol, ISymbol> _uses = host.Members(
            "P:Riok.Mapperly.Abstractions.MapPropertyAttribute.Use",
            "P:Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute.Use",
            "P:Riok.Mapperly.Abstractions.MapValueAttribute.Use")
        .ToImmutableDictionary(static ISymbol (use) => use.ContainingType, SymbolEqualityComparer.Default);
    private readonly ISymbol? _ignored = host.Members("P:Riok.Mapperly.Abstractions.UserMappingAttribute.Ignore").FirstOrDefault();
    private readonly ISymbol? _chosen = host.Members("P:Riok.Mapperly.Abstractions.UserMappingAttribute.Default").FirstOrDefault();
    private readonly ISymbol? _automatic = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.AutoUserMappings").FirstOrDefault();
    private readonly ISymbol? _cloning = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.UseDeepCloning").FirstOrDefault();
    private readonly ISymbol? _included = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.IncludedMembers").FirstOrDefault();
    private readonly ISymbol? _naming = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.PropertyNameMappingStrategy").FirstOrDefault();
    private readonly ImmutableArray<IFieldSymbol> _strategies = [
        .. host.Type("T:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy")?.GetMembers().OfType<IFieldSymbol>().Where(static item => item.HasConstantValue) ?? [],
    ];

    internal bool Present => _mapper is not null;

    internal INamedTypeSymbol? Property { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapPropertyAttribute");

    internal INamedTypeSymbol? Ignore { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreAttribute");

    internal INamedTypeSymbol? IgnoreSource { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreSourceAttribute");

    internal INamedTypeSymbol? IgnoreTarget { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreTargetAttribute");

    internal INamedTypeSymbol? Include { get; } = host.Type("T:Riok.Mapperly.Abstractions.IncludeMappingConfigurationAttribute");

    internal ISymbol? CaseInsensitive { get; } = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.CaseInsensitive").FirstOrDefault();

    internal ISymbol? SnakeCase { get; } = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.SnakeCase").FirstOrDefault();

    internal ISymbol? UpperSnakeCase { get; } = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.UpperSnakeCase").FirstOrDefault();

    internal AttributeData? Mapper(ISymbol owner) => FindAttribute(owner, _mapper);

    internal IFieldSymbol? Naming(AttributeData mapper)
        => (Stated(mapper, _naming).Value, Configured(_naming)) switch {
            ( { } stated, _) => _strategies.FirstOrDefault(item => stated.Equals(item.ConstantValue)),
            (_, var configured) => _strategies.FirstOrDefault(item => string.Equals(item.Name, configured, StringComparison.OrdinalIgnoreCase)),
        };

    internal bool Widened(AttributeData mapper) => Stated(mapper, _included).Value is not null || Configured(_included) is not null;

    internal (bool Discovered, bool ReplacesMember) Mapping(IMethodSymbol method)
        => _mappings.GetOrAdd(method, held =>
            held is { MethodKind: MethodKind.Ordinary, ContainingType: { } owner } && Mapper(owner) is { } mapper ? Discover(held, owner, mapper) : default);

    internal IEnumerable<(IMethodSymbol Mapping, AttributeData Attribute)> Uses(IMethodSymbol projection)
        => _usesByName.GetOrAdd(projection.ContainingType, Named)[FindAttribute(projection, _named)?.ConstructorArguments is [{ Value: string named }] ? named : projection.Name];

    private ILookup<string, (IMethodSymbol Mapping, AttributeData Attribute)> Named(INamedTypeSymbol owner)
        => (from mapping in owner.GetMembers().OfType<IMethodSymbol>()
            where mapping.IsPartialDefinition
            from attribute in mapping.GetAttributes()
            let option = attribute.AttributeClass is { } kind && _uses.TryGetValue(kind.OriginalDefinition, out ISymbol? property) ? property : null
            from name in new[] { attribute.Option(option).Value }.OfType<string>()
            select (Name: name, Mapping: mapping, Attribute: attribute)).ToLookup(static row => row.Name, static row => (row.Mapping, row.Attribute), StringComparer.Ordinal);

    internal bool Maps(IMethodSymbol projection, ISymbol first)
        => Uses(projection).All(use => FindAttribute(use.Mapping, Include) is null
            && !use.Mapping.GetAttributes().Any(attribute => IsSame(attribute.AttributeClass, IgnoreSource)
                && attribute.ConstructorArguments is [{ Value: string ignored }, ..]
                && string.Equals(first.Name, ignored, StringComparison.Ordinal)));

    private static bool WholeSource(IMethodSymbol implementation, IMethodSymbol mapping, AttributeData use)
        => implementation.Parameters is [{ Type: var accepts }]
        && mapping is { Parameters: [{ Type: var source }], ReturnType: INamedTypeSymbol target }
        && SymbolEqualityComparer.IncludeNullability.Equals(accepts, source)
        && use.ConstructorArguments is [{ Value: string name }]
        && target.GetMembers(name).Any(member => MemberType(member) is { } type && SymbolEqualityComparer.IncludeNullability.Equals(type, implementation.ReturnType));

    private (bool Discovered, bool ReplacesMember) Discover(IMethodSymbol method, INamedTypeSymbol owner, AttributeData mapper)
        => (method, FindAttribute(method, _user), FindAttribute(method, _factory)) switch {
            (_, _, not null) => default,
            ( { IsPartialDefinition: true }, _, _) => (true, false),
            (_, var mark, _) when mark.Option(_ignored).Value is not true
                && Enabled(mapper, _automatic, otherwise: true) is var auto
                && Uses(method).ToImmutableArray() is var uses =>
                (mark is not null || !uses.IsEmpty || (auto && method is { ReturnsVoid: false, Parameters: [{ RefKind: RefKind.None }] }),
                    !uses.IsEmpty && (mark.Option(_chosen).Value is false || (!auto && mark is null))
                    && DirectLeaf(owner, method, mapper, auto)
                    && uses.All(use => IsSame(use.Attribute.AttributeClass, _fromSource) && WholeSource(method, use.Mapping, use.Attribute))),
            _ => default,
        };

    private bool DirectLeaf(INamedTypeSymbol owner, IMethodSymbol projection, AttributeData mapper, bool auto)
        => !Enabled(mapper, _cloning, otherwise: false)
        && !owner.GetAttributes().Concat(owner.ContainingAssembly.GetAttributes())
            .Concat(owner.GetMembers().SelectMany(static member => member.GetAttributes()))
            .Any(attribute => attribute.AttributeClass is { } kind && _imports.Contains(kind.OriginalDefinition))
        && !owner.GetMembers().OfType<IMethodSymbol>().Any(candidate => candidate is {
            MethodKind: MethodKind.Ordinary, Parameters: [{ RefKind: RefKind.None, Type: var input }], ReturnType: var output,
        }
            && (candidate.IsGenericMethod
                || (SymbolEqualityComparer.Default.Equals(input, projection.ReturnType) && SymbolEqualityComparer.Default.Equals(output, projection.ReturnType)))
            && FindAttribute(candidate, _user) is var mark
            && (candidate.IsPartialDefinition || auto || mark is not null)
            && mark.Option(_ignored).Value is not true && mark.Option(_chosen).Value is not false);

    private TypedConstant Stated(AttributeData mapper, ISymbol? option) => mapper.Option(option) is { IsNull: false } stated ? stated : _defaults.Option(option);

    private string? Configured(ISymbol? option)
        => host.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue($"build_property.Mapperly{option?.Name}", out string? value) && !string.IsNullOrWhiteSpace(value)
            ? value : null;

    private bool Enabled(AttributeData mapper, ISymbol? option, bool otherwise)
        => Stated(mapper, option).Value as bool? ?? (bool.TryParse(Configured(option), out bool configured) ? configured : otherwise);
}
