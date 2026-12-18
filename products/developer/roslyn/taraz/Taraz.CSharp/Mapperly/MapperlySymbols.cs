using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Mapperly;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MapperlySymbols(CompilationStart host) {
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _mappers = new(SymbolEqualityComparer.Default);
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

    internal ISymbol? CaseInsensitive { get; } = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.CaseInsensitive").FirstOrDefault();

    internal ISymbol? SnakeCase { get; } = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.SnakeCase").FirstOrDefault();

    internal ISymbol? UpperSnakeCase { get; } = host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.UpperSnakeCase").FirstOrDefault();

    // --- [SETTINGS]

    internal AttributeData? FindMapper(ISymbol owner)
        => owner is ITypeSymbol type ? _mappers.GetOrAdd(type.OriginalDefinition, definition => FindAttribute(definition, MapperAttribute)) : null;

    internal IFieldSymbol? NamingStrategy(AttributeData mapper)
        => _strategies.FirstOrDefault(item => Setting(mapper, _namingStrategy).Value is { } value
            ? value.Equals(item.ConstantValue)
            : string.Equals(item.Name, BuildProperty(_namingStrategy), StringComparison.OrdinalIgnoreCase));

    internal bool HasIncludedMembers(AttributeData mapper) => Setting(mapper, _includedMembers).Value is not null || BuildProperty(_includedMembers) is not null;

    internal bool PreferParameterlessConstructors(AttributeData mapper) => IsEnabled(mapper, _preferParameterlessConstructors, isDefault: true);

    private bool IsEnabled(AttributeData mapper, ISymbol? option, bool isDefault)
        => Setting(mapper, option).Value as bool? ?? (bool.TryParse(BuildProperty(option), out bool isSet) ? isSet : isDefault);

    private TypedConstant Setting(AttributeData mapper, ISymbol? option) => mapper.Option(option) is { IsNull: false } value ? value : _defaults.Option(option);

    private string? BuildProperty(ISymbol? option)
        => host.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue($"build_property.Mapperly{option?.Name}", out string? value) && !string.IsNullOrWhiteSpace(value)
            ? value : null;

    // --- [MAPPINGS]

    internal bool IsMapping(IMethodSymbol method)
        => method.MethodKind is MethodKind.Ordinary && FindMapper(method.ContainingType) is { } mapper && FindAttribute(method, _objectFactory) is null
        && ((method.IsPartialDefinition && !method.IsAsync) || (FindAttribute(method, _userMapping) is var user && user.Option(_ignore).Value is not true
            && (user is not null || Uses(method).Any()
                || (IsEnabled(mapper, _autoUserMappings, isDefault: true)
                    && method.Parameters.All(static parameter => parameter.RefKind is RefKind.None)
                    && OverriddenMembersAndSelf(method).All(static member => member.ContainingType.SpecialType is not SpecialType.System_Object)
                    && method.Parameters.Count(parameter => FindAttribute(parameter, _referenceHandler) is null
                        && FindAttribute(parameter, _mappingTarget) is null && FindAttribute(parameter, _mappingTargetOriginalValue) is null) is 1
                    && (method.ReturnsVoid
                        ? method.Parameters.Count(parameter => FindAttribute(parameter, _mappingTarget) is not null) is 1
                            && !method.Parameters.Any(parameter => FindAttribute(parameter, _mappingTargetOriginalValue) is not null)
                        : !method.Parameters.Any(parameter => FindAttribute(parameter, _mappingTarget) is not null))))));

    internal bool IsMemberProjection(IMethodSymbol method)
        => IsMapping(method) && !method.IsPartialDefinition && method is { ContainingType: var owner, ReturnType: var output, Parameters: [{ Type: var input }] }
        && FindMapper(owner) is { } mapper && !IsDefaultMapping(method, mapper) && !IsEnabled(mapper, _useDeepCloning, isDefault: false)
        && !owner.GetMembers().Prepend(owner).Prepend(owner.ContainingAssembly).SelectMany(static member => member.GetAttributes())
            .Any(attribute => IsOneOf(attribute.AttributeClass, _usedMappers))
        && !owner.GetMembers().OfType<IMethodSymbol>().Any(other => other is { MethodKind: MethodKind.Ordinary, Parameters: [{ RefKind: RefKind.None, Type: var source }] }
            && (other.IsGenericMethod || (SymbolEqualityComparer.Default.Equals(source, output) && SymbolEqualityComparer.Default.Equals(other.ReturnType, output)))
            && IsDefaultMapping(other, mapper))
        && Uses(method).ToImmutableArray() is { IsEmpty: false } uses && uses.All(use => IsSame(use.Attribute.AttributeClass, _mapFromSource)
            && use.Attribute.NamedArguments.Length is 1
            && use.Mapping is { Parameters: [{ Type: var source }], ReturnType: INamedTypeSymbol target } && SymbolEqualityComparer.IncludeNullability.Equals(input, source)
            && use.Attribute.ConstructorArguments is [var path] && path.Kind is TypedConstantKind.Primitive && path.Value is string name
            && BaseTypesAndSelf(target).SelectMany(type => type.GetMembers(name))
                .Any(member => MemberType(member) is { } type && SymbolEqualityComparer.IncludeNullability.Equals(type, output)));

    private bool IsDefaultMapping(IMethodSymbol method, AttributeData mapper)
        => FindAttribute(method, _userMapping) is var user && user.Option(_ignore).Value is not true && user.Option(_default).Value is not false
        && (user is not null || method.IsPartialDefinition || IsEnabled(mapper, _autoUserMappings, isDefault: true));

    internal IEnumerable<(IMethodSymbol Mapping, AttributeData Attribute)> Uses(IMethodSymbol method)
        => _uses.GetOrAdd(method.ContainingType, owner => (
            from mapping in owner.GetMembers().OfType<IMethodSymbol>()
            where mapping.IsPartialDefinition
            from attribute in mapping.GetAttributes()
            from option in _useOptions
            where IsSame(attribute.AttributeClass, option.ContainingType)
            from name in new[] { attribute.Option(option).Value }.OfType<string>()
            select (Name: name, Mapping: mapping, Attribute: attribute)).ToLookup(static row => row.Name, static row => (row.Mapping, row.Attribute), StringComparer.Ordinal))[
                FindAttribute(method, _namedMapping)?.ConstructorArguments is [{ Value: string mappingName }] ? mappingName : method.Name];

    internal static bool IsIgnored(IMethodSymbol mapping, INamedTypeSymbol? attribute, string name, StringComparer comparer)
        => mapping.GetAttributes().Any(ignored => IsSame(ignored.AttributeClass, attribute)
            && ignored.ConstructorArguments is [{ Value: string member }, ..] && comparer.Equals(member, name));
}
