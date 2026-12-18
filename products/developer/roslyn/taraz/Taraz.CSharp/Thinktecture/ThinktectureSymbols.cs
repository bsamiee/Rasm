using System.CodeDom.Compiler;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Thinktecture;

// --- [SERVICES] ------------------------------------------------------------------------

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
    private readonly ISymbol? _keyName = host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberName").FirstOrDefault();
    private readonly ISymbol? _keyAccess = host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberAccessModifier").FirstOrDefault();
    private readonly ISymbol? _keyKind = host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberKind").FirstOrDefault();
    private readonly ImmutableArray<ISymbol> _privateAccess = host.Members("F:Thinktecture.AccessModifier.Private");
    private readonly ImmutableArray<ISymbol> _fieldKind = host.Members("F:Thinktecture.MemberKind.Field");
    private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<ISymbol>> _cases = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<IMethodSymbol>> _switches = new(SymbolEqualityComparer.Default);

    internal INamedTypeSymbol? ValueObjectAttribute { get; } = host.Type("T:Thinktecture.ValueObjectAttributeBase");

    internal INamedTypeSymbol? AdHoc { get; } = host.Type("T:Thinktecture.UnionAttributeBase");

    internal INamedTypeSymbol? ValidationError { get; } = host.Type("T:Thinktecture.IValidationError`1");

    internal INamedTypeSymbol? KeyComparer { get; } = host.Type("T:Thinktecture.KeyMemberEqualityComparerAttribute`2");

    internal INamedTypeSymbol? Accessors { get; } = host.Type("T:Thinktecture.ComparerAccessors");

    internal INamedTypeSymbol? OrdinalAccessor { get; } = host.Type("T:Thinktecture.ComparerAccessors.StringOrdinal");

    internal INamedTypeSymbol? OrdinalIgnoreCaseAccessor { get; } = host.Type("T:Thinktecture.ComparerAccessors.StringOrdinalIgnoreCase");

    internal ImmutableArray<ISymbol> Items { get; } = host.Members("P:Thinktecture.ISmartEnum`3.Items");

    internal ImmutableArray<ISymbol> Gets { get; } = host.Members("M:Thinktecture.ISmartEnum`3.Get(`0)");

    internal ImmutableArray<ISymbol> TryGets { get; } = host.Members("M:Thinktecture.ISmartEnum`3.TryGet(`0,`1@)");

    internal ImmutableArray<ISymbol> KeyConversions { get; } = host.Members("M:Thinktecture.IConvertible`1.ToValue");

    internal ImmutableArray<ISymbol> Validates { get; } = host.Members("M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)");

    // --- [TYPES]

    internal AttributeData? ValueObject(ITypeSymbol type) => FindGenerator(type, ValueObjectAttribute);

    internal AttributeData? Closed(ITypeSymbol type) => FindGenerator(type, _keyedEnum, _keylessEnum, _regularUnion, _union, AdHoc);

    internal bool IsSmartEnum(ITypeSymbol type) => FindGenerator(type, _keyedEnum, _keylessEnum) is not null;

    internal bool IsRegularUnion(ITypeSymbol type) => FindGenerator(type, _regularUnion, _union) is not null;

    internal ImmutableArray<ISymbol> Cases(INamedTypeSymbol owner)
        => _cases.GetOrAdd(owner, type =>
            FindGenerator(type, AdHoc) is not null
                ? [.. type.GetMembers().OfType<IPropertySymbol>()
                    .Where(property => !property.IsStatic && property.Name.StartsWith("As", StringComparison.Ordinal) && IsGenerated(property)).Select(static property => property.Type)]
            : IsSmartEnum(type) ? [.. type.GetMembers().OfType<IFieldSymbol>().Where(item => item.IsStatic && IsSame(item.Type, type))]
            : IsRegularUnion(type) ? [.. type.UnionCaseTypes, .. type.GetTypeMembers().Where(nested => !IsSame(nested, type) && InheritsFrom(nested, type))]
            : []);

    internal ImmutableArray<IMethodSymbol> Switches(INamedTypeSymbol owner)
        => Closed(owner) is null ? [] : _switches.GetOrAdd(owner, type => [
            .. GetMethods(type, "Switch", "SwitchPartially").Where(method => !method.IsStatic && IsGenerated(method)),
        ]);

    private static AttributeData? FindGenerator(ITypeSymbol type, params ImmutableArray<INamedTypeSymbol?> generators)
        => type.GetAttributes().FirstOrDefault(attribute => generators.Any(generator => generator is not null && InheritsFrom(attribute.AttributeClass, generator)));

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
        && string.Equals(method.Name, attribute.Option(_factoryName).Value as string ?? "Create", StringComparison.Ordinal);

    internal bool IsUnionValue(IPropertySymbol property)
        => FindGenerator(property.ContainingType, AdHoc) is { } attribute && IsGenerated(property)
        && string.Equals(property.Name, attribute.Option(_unionValueName).Value as string ?? "Value", StringComparison.Ordinal);

    internal bool IsKeyMember(ITypeSymbol owner, ISymbol member)
        => member is IPropertySymbol or IFieldSymbol && FindGenerator(owner, _keyedEnum) is { } attribute
        && string.Equals(member.Name, attribute.Option(_keyName).Value as string
            ?? (HasOption(attribute, _keyAccess, _privateAccess) && HasOption(attribute, _keyKind, _fieldKind) ? "_key" : "Key"), StringComparison.Ordinal);

    private static bool HasOption(AttributeData attribute, ISymbol? option, ImmutableArray<ISymbol> items)
        => items is [IFieldSymbol { ConstantValue: { } value }] && value.Equals(attribute.Option(option).Value);
}
