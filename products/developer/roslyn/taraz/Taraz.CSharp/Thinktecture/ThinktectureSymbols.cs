using System.CodeDom.Compiler;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Thinktecture;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ThinktectureSymbols(CompilationStart host) {
    internal const string ValidationHookName = "ValidateFactoryArguments";
    private const string GeneratorName = "Thinktecture.Runtime.Extensions.SourceGenerator";
    private readonly INamedTypeSymbol? _generatedCode = host.Type(typeof(GeneratedCodeAttribute));
    private readonly INamedTypeSymbol? _keyedEnum = host.Type("T:Thinktecture.SmartEnumAttribute`1");
    private readonly INamedTypeSymbol? _keylessEnum = host.Type("T:Thinktecture.SmartEnumAttribute");
    private readonly INamedTypeSymbol? _regularUnion = host.Type("T:Thinktecture.RegularUnionAttribute");
    private readonly INamedTypeSymbol? _union = host.Type("T:Thinktecture.UnionAttribute");
    private readonly ISymbol? _factoryName = host.Members("P:Thinktecture.ValueObjectAttributeBase.CreateFactoryMethodName").FirstOrDefault();
    private readonly ISymbol? _unionValueName = host.Members("P:Thinktecture.UnionAttributeBase.ValueMemberName").FirstOrDefault();
    private readonly ISymbol? _defaultComparer = host.Members($"P:{typeof(EqualityComparer<>).FullName}.{nameof(EqualityComparer<>.Default)}").FirstOrDefault();
    private readonly ImmutableArray<(ISymbol? Property, INamedTypeSymbol? Accessor, StringComparison Comparison)> _stringComparers = [
        .. from comparison in Enum.GetValues(typeof(StringComparison)).Cast<StringComparison>()
           let name = comparison.ToString()
           let accessor = comparison is StringComparison.Ordinal or StringComparison.OrdinalIgnoreCase ? $"String{name}" : name
           select (host.Type(typeof(StringComparer))?.GetMembers(name).FirstOrDefault(), host.Type($"T:Thinktecture.ComparerAccessors.{accessor}"), comparison),
    ];
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _attributes = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<ISymbol>> _cases = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<IMethodSymbol>> _switches = new(SymbolEqualityComparer.Default);

    internal INamedTypeSymbol? ValueObjectAttribute { get; } = host.Type("T:Thinktecture.ValueObjectAttributeBase");

    internal INamedTypeSymbol? AdHoc { get; } = host.Type("T:Thinktecture.UnionAttributeBase");

    internal INamedTypeSymbol? ValidationError { get; } = host.Type("T:Thinktecture.IValidationError`1");

    internal INamedTypeSymbol? KeyComparer { get; } = host.Type("T:Thinktecture.KeyMemberEqualityComparerAttribute`2");

    internal INamedTypeSymbol? DefaultAccessor { get; } = host.Type("T:Thinktecture.ComparerAccessors.Default`1");

    internal ImmutableArray<ISymbol> Items { get; } = host.Members("P:Thinktecture.ISmartEnum`3.Items");

    internal ImmutableArray<ISymbol> Gets { get; } = host.Members("M:Thinktecture.ISmartEnum`3.Get(`0)");

    internal ImmutableArray<ISymbol> TryGets { get; } = host.Members("M:Thinktecture.ISmartEnum`3.TryGet(`0,`1@)");

    internal ImmutableArray<ISymbol> KeyConversions { get; } = host.Members("M:Thinktecture.IConvertible`1.ToValue");

    internal ImmutableArray<ISymbol> Validates { get; } = host.Members("M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)");

    // --- [TYPE_KINDS]

    internal AttributeData? ValueObject(ITypeSymbol type)
        => PrimaryAttribute(type) is { } attribute && InheritsFrom(attribute.AttributeClass, ValueObjectAttribute) ? attribute : null;

    internal AttributeData? Closed(ITypeSymbol type)
        => PrimaryAttribute(type) is { } attribute && !InheritsFrom(attribute.AttributeClass, ValueObjectAttribute) ? attribute : null;

    internal bool IsSmartEnum(ITypeSymbol type)
        => PrimaryAttribute(type) is { } attribute && (InheritsFrom(attribute.AttributeClass, _keyedEnum) || InheritsFrom(attribute.AttributeClass, _keylessEnum));

    internal bool IsRegularUnion(ITypeSymbol type)
        => PrimaryAttribute(type) is { } attribute && (InheritsFrom(attribute.AttributeClass, _regularUnion) || InheritsFrom(attribute.AttributeClass, _union));

    internal StringComparison? StringComparisonFor(ISymbol comparer)
        => IsSame(comparer, DefaultAccessor) || IsSame(comparer, _defaultComparer) ? StringComparison.Ordinal
            : _stringComparers.Where(row => IsSame(comparer, row.Accessor) || IsSame(comparer, row.Property))
                .Select(static row => (StringComparison?)row.Comparison).FirstOrDefault();

    internal ImmutableArray<ISymbol> Cases(INamedTypeSymbol owner)
        => _cases.GetOrAdd(owner, type =>
            PrimaryAttribute(type) is { } attribute && InheritsFrom(attribute.AttributeClass, AdHoc)
                ? [.. type.GetMembers().OfType<IPropertySymbol>()
                    .Where(property => !property.IsStatic && property.Name.StartsWith("As", StringComparison.Ordinal) && IsGenerated(property)).Select(static property => property.Type)]
            : IsSmartEnum(type) ? [.. type.GetMembers().OfType<IFieldSymbol>().Where(item => item.IsStatic && SymbolEqualityComparer.Default.Equals(item.Type, type))]
            : IsRegularUnion(type) ? [.. type.UnionCaseTypes, .. type.GetTypeMembers().Where(nested => !IsSame(nested, type) && InheritsFrom(nested, type))]
            : []);

    internal ImmutableArray<IMethodSymbol> Switches(INamedTypeSymbol owner)
        => Closed(owner) is null ? [] : _switches.GetOrAdd(owner, type => [
            .. GetMethods(type, "Switch", "SwitchPartially").Where(method => !method.IsStatic && IsGenerated(method)),
        ]);

    private AttributeData? PrimaryAttribute(ITypeSymbol type)
        => _attributes.GetOrAdd(type.OriginalDefinition, definition => definition.GetAttributes().FirstOrDefault(attribute =>
            InheritsFrom(attribute.AttributeClass, ValueObjectAttribute) || InheritsFrom(attribute.AttributeClass, _keyedEnum)
            || InheritsFrom(attribute.AttributeClass, _keylessEnum) || InheritsFrom(attribute.AttributeClass, _regularUnion)
            || InheritsFrom(attribute.AttributeClass, _union) || InheritsFrom(attribute.AttributeClass, AdHoc)));

    // --- [MEMBERS]

    internal bool IsGenerated(ISymbol member) => FindAttribute(member, _generatedCode)?.ConstructorArguments is [{ Value: GeneratorName }, _];

    internal IMethodSymbol? ValidationHook(ISymbol symbol)
        => symbol is IMethodSymbol { Name: ValidationHookName, IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..], ContainingType: var owner } method
        && ValueObject(owner) is not null
        && (!IsInSource(method) || (method.PartialDefinitionPart is { } definition && owner.GetMembers().Where(IsGenerated).SelectMany(static member => member.Locations)
            .Any(generated => definition.Locations.Any(declaration => declaration.SourceTree == generated.SourceTree))))
            ? method : null;

    internal bool IsFactoryMethod(IMethodSymbol method)
        => method is { IsStatic: true, ContainingType: { } owner } && ValueObject(owner) is { } attribute && IsGenerated(method)
        && OptionName(attribute, _factoryName, "Create") is var name
        && (string.Equals(method.Name, name, StringComparison.Ordinal) || string.Equals(method.Name, name + "Core", StringComparison.Ordinal));

    internal bool IsUnionValue(IPropertySymbol property)
        => PrimaryAttribute(property.ContainingType) is { } attribute && InheritsFrom(attribute.AttributeClass, AdHoc) && IsGenerated(property)
        && string.Equals(property.Name, OptionName(attribute, _unionValueName, "Value"), StringComparison.Ordinal);

    internal bool IsKeyMember(ITypeSymbol owner, ISymbol member)
        => member is IPropertySymbol { IsStatic: false, IsIndexer: false, SetMethod: null } or IFieldSymbol { IsStatic: false, IsReadOnly: true }
        && IsSame(member.ContainingType, owner) && IsGenerated(member)
        && Items is [{ ContainingType: var smartEnum }] && owner.AllInterfaces.Any(contract => IsSame(contract, smartEnum)
            && SymbolEqualityComparer.Default.Equals(MemberType(member), contract.TypeArguments[0]));

    private static string OptionName(AttributeData attribute, ISymbol? option, string fallback)
        => attribute.Option(option).Value is string value && !string.IsNullOrWhiteSpace(value) ? value.Trim() : fallback;
}
