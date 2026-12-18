using System.CodeDom.Compiler;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Thinktecture;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ThinktectureSymbols(CompilationStart host) {
    internal const string Hook = "ValidateFactoryArguments";
    private const string Generator = "Thinktecture.Runtime.Extensions.SourceGenerator";
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _marks = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _generated = host.Type($"T:{typeof(GeneratedCodeAttribute).FullName}");
    private readonly INamedTypeSymbol? _valued = host.Type("T:Thinktecture.ValueObjectAttributeBase");
    private readonly INamedTypeSymbol? _keyed = host.Type("T:Thinktecture.SmartEnumAttribute`1");
    private readonly INamedTypeSymbol? _keyless = host.Type("T:Thinktecture.SmartEnumAttribute");
    private readonly INamedTypeSymbol? _regular = host.Type("T:Thinktecture.RegularUnionAttribute");
    private readonly INamedTypeSymbol? _union = host.Type("T:Thinktecture.UnionAttribute");
    private readonly ISymbol? _factory = host.Members("P:Thinktecture.ValueObjectAttributeBase.CreateFactoryMethodName").FirstOrDefault();
    private readonly ISymbol? _payload = host.Members("P:Thinktecture.UnionAttributeBase.ValueMemberName").FirstOrDefault();
    private readonly ISymbol? _keyName = host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberName").FirstOrDefault();
    private readonly ISymbol? _keyAccess = host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberAccessModifier").FirstOrDefault();
    private readonly ISymbol? _keyKind = host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberKind").FirstOrDefault();
    private readonly IFieldSymbol? _private = host.Members("F:Thinktecture.AccessModifier.Private").OfType<IFieldSymbol>().FirstOrDefault();
    private readonly IFieldSymbol? _field = host.Members("F:Thinktecture.MemberKind.Field").OfType<IFieldSymbol>().FirstOrDefault();

    internal bool Present => _valued is not null;

    internal INamedTypeSymbol? AdHoc { get; } = host.Type("T:Thinktecture.UnionAttributeBase");

    internal INamedTypeSymbol? ValidationError { get; } = host.Type("T:Thinktecture.IValidationError`1");

    internal INamedTypeSymbol? KeyComparer { get; } = host.Type("T:Thinktecture.KeyMemberEqualityComparerAttribute`2");

    internal INamedTypeSymbol? Accessors { get; } = host.Type("T:Thinktecture.ComparerAccessors");

    internal INamedTypeSymbol? OrdinalAccessor { get; } = host.Type("T:Thinktecture.ComparerAccessors.StringOrdinal");

    internal INamedTypeSymbol? OrdinalIgnoreCaseAccessor { get; } = host.Type("T:Thinktecture.ComparerAccessors.StringOrdinalIgnoreCase");

    internal ImmutableArray<ISymbol> Listings { get; } = host.Members("P:Thinktecture.ISmartEnum`3.Items");

    internal ImmutableArray<ISymbol> Gets { get; } = host.Members("M:Thinktecture.ISmartEnum`3.Get(`0)");

    internal ImmutableArray<ISymbol> TryGets { get; } = host.Members("M:Thinktecture.ISmartEnum`3.TryGet(`0,`1@)");

    internal ImmutableArray<ISymbol> Keys { get; } = host.Members("M:Thinktecture.IConvertible`1.ToValue");

    internal ImmutableArray<ISymbol> Validates { get; } = host.Members("M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)");

    internal AttributeData? ValueObject(ITypeSymbol type) => Mark(type) is { } mark && Kind(mark, _valued) ? mark : null;

    internal AttributeData? Closed(ITypeSymbol type) => Mark(type) is { } mark && !Kind(mark, _valued) ? mark : null;

    internal bool SmartEnum(ITypeSymbol type) => Mark(type) is { } mark && (Kind(mark, _keyed) || Kind(mark, _keyless));

    internal bool RegularUnion(ITypeSymbol type) => Mark(type) is { } mark && (Kind(mark, _regular) || Kind(mark, _union));

    internal bool Emitted(ISymbol member) => FindAttribute(member, _generated)?.ConstructorArguments is [{ Value: Generator }, _];

    internal IMethodSymbol? ValidationHook(ISymbol symbol)
        => symbol is IMethodSymbol { Name: Hook, IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..] } method
        && ValueObject(method.ContainingType) is not null
        && (!IsInSource(method) || (method.PartialDefinitionPart is { } definition && definition.DeclaringSyntaxReferences.Any(declaration =>
            method.ContainingType.GetMembers().Any(member => Emitted(member)
                && member.DeclaringSyntaxReferences.Any(generated => generated.SyntaxTree == declaration.SyntaxTree)))))
        ? method : null;

    internal bool Factory(IMethodSymbol method)
        => method is { IsStatic: true, ContainingType: { } owner } && ValueObject(owner) is { } mark && Emitted(method)
        && string.Equals(method.Name, mark.Option(_factory).Value as string ?? "Create", StringComparison.Ordinal);

    internal bool Payload(IPropertySymbol property)
        => Mark(property.ContainingType) is { } mark && Kind(mark, AdHoc) && Emitted(property)
        && string.Equals(property.Name, mark.Option(_payload).Value as string ?? "Value", StringComparison.Ordinal);

    internal bool KeyMember(ITypeSymbol owner, ISymbol member)
        => member is IPropertySymbol or IFieldSymbol && Mark(owner) is { } mark && Kind(mark, _keyed)
        && string.Equals(member.Name, (mark.Option(_keyName).Value, Chosen(mark, _keyAccess, _private) && Chosen(mark, _keyKind, _field)) switch {
            (string named, _) => named,
            (_, true) => "_key",
            _ => "Key",
        }, StringComparison.Ordinal);

    private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<ISymbol>> _cases = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<INamedTypeSymbol, ImmutableArray<IMethodSymbol>> _switches = new(SymbolEqualityComparer.Default);

    internal ImmutableArray<ISymbol> Cases(INamedTypeSymbol owner)
        => _cases.GetOrAdd(owner, type => Closed(type) switch {
            null => [],
            { } mark when Kind(mark, AdHoc) => [.. type.GetMembers().OfType<IPropertySymbol>()
                .Where(property => !property.IsStatic && property.Name.StartsWith("As", StringComparison.Ordinal) && Emitted(property)).Select(static property => property.Type)],
            _ when SmartEnum(type) => [.. type.GetMembers().OfType<IFieldSymbol>().Where(item => item.IsStatic && IsSame(item.Type, type))],
            _ => [.. type.UnionCaseTypes, .. type.GetTypeMembers().Where(nested => !IsSame(nested, type) && InheritsFrom(nested, type))],
        });

    internal ImmutableArray<IMethodSymbol> Switches(INamedTypeSymbol owner)
        => Closed(owner) is null ? [] : _switches.GetOrAdd(owner, type => [
            .. GetMethods(type, "Switch", "SwitchPartially").Where(method => !method.IsStatic && Emitted(method)),
        ]);

    private static bool Kind(AttributeData mark, INamedTypeSymbol? kind) => kind is not null && InheritsFrom(mark.AttributeClass, kind);

    private static bool Chosen(AttributeData mark, ISymbol? option, IFieldSymbol? item) => item is { ConstantValue: { } value } && value.Equals(mark.Option(option).Value);

    private AttributeData? Mark(ITypeSymbol type)
        => _marks.GetOrAdd(type, held => held.GetAttributes().FirstOrDefault(mark =>
            Kind(mark, _valued) || Kind(mark, _keyed) || Kind(mark, _keyless) || Kind(mark, _regular) || Kind(mark, _union) || Kind(mark, AdHoc)));
}
