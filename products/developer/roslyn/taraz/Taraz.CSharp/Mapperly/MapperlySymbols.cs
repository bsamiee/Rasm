using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Mapperly;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MapperlySymbols(CompilationStart host) {
    private readonly ConcurrentDictionary<INamedTypeSymbol, ILookup<string, (IMethodSymbol Mapping, AttributeData Attribute)>> _uses = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _userMapping = host.Type("T:Riok.Mapperly.Abstractions.UserMappingAttribute");
    private readonly INamedTypeSymbol? _namedMapping = host.Type("T:Riok.Mapperly.Abstractions.NamedMappingAttribute");
    private readonly INamedTypeSymbol? _objectFactory = host.Type("T:Riok.Mapperly.Abstractions.ObjectFactoryAttribute");
    private readonly INamedTypeSymbol? _mapFromSource = host.Type("T:Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute");
    private readonly INamedTypeSymbol? _referenceHandler = host.Type("T:Riok.Mapperly.Abstractions.ReferenceHandling.ReferenceHandlerAttribute");
    private readonly INamedTypeSymbol? _mappingTarget = host.Type("T:Riok.Mapperly.Abstractions.MappingTargetAttribute");
    private readonly INamedTypeSymbol? _mappingTargetOriginalValue = host.Type("T:Riok.Mapperly.Abstractions.MappingTargetOriginalValueAttribute");
    private readonly AttributeData? _defaults = FindAttribute(host.Compilation.Assembly, host.Type("T:Riok.Mapperly.Abstractions.MapperDefaultsAttribute"));
    private readonly ImmutableArray<ISymbol> _usedMappers = host.Members(
        "T:Riok.Mapperly.Abstractions.UseMapperAttribute", "T:Riok.Mapperly.Abstractions.UseStaticMapperAttribute", "T:Riok.Mapperly.Abstractions.UseStaticMapperAttribute`1");
    private readonly ImmutableArray<ISymbol> _useOptions = host.Members(
        "P:Riok.Mapperly.Abstractions.MapPropertyAttribute.Use", "P:Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute.Use",
        "P:Riok.Mapperly.Abstractions.MapValueAttribute.Use");
    private readonly ISymbol? _ignore = host.Members("P:Riok.Mapperly.Abstractions.UserMappingAttribute.Ignore").FirstOrDefault();
    private readonly ISymbol? _default = host.Members("P:Riok.Mapperly.Abstractions.UserMappingAttribute.Default").FirstOrDefault();
    private readonly ISymbol? _autoUserMappings = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.AutoUserMappings").FirstOrDefault();
    private readonly ISymbol? _useDeepCloning = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.UseDeepCloning").FirstOrDefault();
    private readonly ISymbol? _includedMembers = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.IncludedMembers").FirstOrDefault();
    private readonly ISymbol? _preferParameterlessConstructors = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.PreferParameterlessConstructors").FirstOrDefault();
    private readonly ISymbol? _namingStrategy = host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.PropertyNameMappingStrategy").FirstOrDefault();
    private readonly ImmutableArray<IFieldSymbol> _strategies = [
        .. host.Type("T:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy")?.GetMembers().OfType<IFieldSymbol>().Where(static item => item.HasConstantValue) ?? [],
    ];

    internal INamedTypeSymbol? MapperAttribute { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperAttribute");

    internal INamedTypeSymbol? MapProperty { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapPropertyAttribute");

    internal INamedTypeSymbol? Ignore { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreAttribute");

    internal INamedTypeSymbol? IgnoreSource { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreSourceAttribute");

    internal INamedTypeSymbol? IgnoreTarget { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreTargetAttribute");

    internal INamedTypeSymbol? IncludeConfiguration { get; } = host.Type("T:Riok.Mapperly.Abstractions.IncludeMappingConfigurationAttribute");

    internal INamedTypeSymbol? MapperConstructor { get; } = host.Type("T:Riok.Mapperly.Abstractions.MapperConstructorAttribute");

    private readonly ISymbol? _caseInsensitive = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.CaseInsensitive").FirstOrDefault();
    private readonly ISymbol? _snakeCase = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.SnakeCase").FirstOrDefault();
    private readonly ISymbol? _upperSnakeCase = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.UpperSnakeCase").FirstOrDefault();

    // --- [SETTINGS]

    internal (StringComparer Comparer, bool? LowerSnakeCase) Naming(AttributeData mapper) {
        IFieldSymbol? strategy = Setting(mapper, _namingStrategy).Value is { } configured
            ? _strategies.FirstOrDefault(item => Equals(item.ConstantValue, configured))
            : BuildProperty(_namingStrategy) is { } option
                ? _strategies.FirstOrDefault(item => string.Equals(item.Name, option, StringComparison.OrdinalIgnoreCase)) : null;
        return (IsSame(strategy, _caseInsensitive) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal,
            IsSame(strategy, _snakeCase) ? true : IsSame(strategy, _upperSnakeCase) ? false : null);
    }

    internal bool HasIncludedMembers(AttributeData mapper) => Setting(mapper, _includedMembers).Value is not null || BuildProperty(_includedMembers) is not null;

    internal bool PreferParameterlessConstructors(AttributeData mapper) => IsEnabled(mapper, _preferParameterlessConstructors, isDefault: true);

    private bool IsEnabled(AttributeData mapper, ISymbol? option, bool isDefault)
        => Setting(mapper, option).Value is bool configured ? configured : bool.TryParse(BuildProperty(option), out bool isSet) ? isSet : isDefault;

    private TypedConstant Setting(AttributeData mapper, ISymbol? option) => mapper.Option(option) is { IsNull: false } value ? value : _defaults.Option(option);

    private string? BuildProperty(ISymbol? option)
        => host.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue($"build_property.Mapperly{option?.Name}", out string? value) && !string.IsNullOrWhiteSpace(value)
            ? value : null;

    // --- [MAPPINGS]

    internal bool IsMapping(IMethodSymbol method, AttributeData mapper)
        => method.MethodKind is MethodKind.Ordinary && FindAttribute(method, _objectFactory) is null
        && ((method.IsPartialDefinition && !method.IsAsync) || (FindAttribute(method, _userMapping) is var user && user.Option(_ignore).Value is not true
            && (user is not null || Uses(method).Any() || (IsEnabled(mapper, _autoUserMappings, isDefault: true) && HasMappingParameters(method)))));

    private bool HasMappingParameters(IMethodSymbol method) {
        if (method.Parameters.Any(static parameter => parameter.RefKind is not RefKind.None)
            || OverriddenMembersAndSelf(method).Any(static member => member.ContainingType.SpecialType is SpecialType.System_Object)) return false;

        ImmutableArray<INamedTypeSymbol?> roles = [.. method.Parameters.Select(parameter => parameter.GetAttributes()
            .Select(static attribute => attribute.AttributeClass)
            .FirstOrDefault(role => IsSame(role, _referenceHandler) || IsSame(role, _mappingTarget) || IsSame(role, _mappingTargetOriginalValue)))];
        int sources = roles.Count(static role => role is null);
        int targets = roles.Count(role => IsSame(role, _mappingTarget));
        return !roles.Where(role => IsSame(role, _referenceHandler)).Skip(1).Any() && (method.ReturnsVoid
            ? sources == (targets is 1 ? 1 : 2) && targets <= 1 && !roles.Any(role => IsSame(role, _mappingTargetOriginalValue))
            : sources is 1 && targets is 0 && !roles.Where(role => IsSame(role, _mappingTargetOriginalValue)).Skip(1).Any());
    }

    internal ImmutableArray<(IMethodSymbol Mapping, AttributeData Attribute)> Projections(IMethodSymbol method, AttributeData mapper)
        => !method.IsPartialDefinition && method is { ContainingType: var owner, ReturnType: var output, Parameters: [{ Type: var input }] }
        && !IsDefaultMapping(method, mapper) && !IsEnabled(mapper, _useDeepCloning, isDefault: false)
        && Uses(method).ToImmutableArray() is { IsEmpty: false } uses
        && !owner.GetMembers().Prepend(owner).Prepend(owner.ContainingAssembly).SelectMany(static member => member.GetAttributes())
            .Any(attribute => IsOneOf(attribute.AttributeClass, _usedMappers))
        && !owner.GetMembers().OfType<IMethodSymbol>().Any(other => other is { MethodKind: MethodKind.Ordinary, Parameters: [{ RefKind: RefKind.None, Type: var source }] }
            && (other.IsGenericMethod || (SymbolEqualityComparer.Default.Equals(source, output) && SymbolEqualityComparer.Default.Equals(other.ReturnType, output)))
            && IsDefaultMapping(other, mapper))
        && uses.All(use => IsSame(use.Attribute.AttributeClass, _mapFromSource)
            && use.Attribute.NamedArguments.Length is 1
            && use.Mapping is { Parameters: [{ Type: var source }], ReturnType: INamedTypeSymbol target } && SymbolEqualityComparer.IncludeNullability.Equals(input, source)
            && use.Attribute.ConstructorArguments is [var path] && path.Kind is TypedConstantKind.Primitive && path.Value is string name
            && BaseTypesAndSelf(target).SelectMany(type => type.GetMembers(name))
                .Any(member => MemberType(member) is { } type && SymbolEqualityComparer.IncludeNullability.Equals(type, output))) ? uses : [];

    private bool IsDefaultMapping(IMethodSymbol method, AttributeData mapper)
        => FindAttribute(method, _userMapping) is var user && user.Option(_ignore).Value is not true && user.Option(_default).Value is not false
        && (user is not null || method.IsPartialDefinition || IsEnabled(mapper, _autoUserMappings, isDefault: true));

    private IEnumerable<(IMethodSymbol Mapping, AttributeData Attribute)> Uses(IMethodSymbol method)
        => _uses.GetOrAdd(method.ContainingType, owner => (
            from mapping in owner.GetMembers().OfType<IMethodSymbol>()
            where mapping.IsPartialDefinition
            from attribute in mapping.GetAttributes()
            from name in _useOptions.Where(option => IsSame(attribute.AttributeClass, option.ContainingType)).Select(option => attribute.Option(option).Value).OfType<string>()
            select (Name: name, Mapping: mapping, Attribute: attribute)).ToLookup(static row => row.Name, static row => (row.Mapping, row.Attribute), StringComparer.Ordinal))[
                FindAttribute(method, _namedMapping)?.ConstructorArguments is [{ Value: string mappingName }] ? mappingName : method.Name];

    internal static bool IsIgnored(IMethodSymbol mapping, INamedTypeSymbol? attribute, string name, StringComparer comparer)
        => mapping.GetAttributes().Any(ignored => IsSame(ignored.AttributeClass, attribute)
            && ignored.ConstructorArguments is [{ Value: string member }, ..] && comparer.Equals(member, name));
}
