using System.CodeDom.Compiler;
using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record LanguageExtTypes(Host Host) {
    private static readonly ImmutableArray<string> s_maps = ["T:LanguageExt.AtomHashMap`2", "T:LanguageExt.AtomHashMap`3"];
    private static readonly ImmutableArray<string> s_atoms = [
        .. s_maps, "T:LanguageExt.Atom`1", "T:LanguageExt.Atom`2", "T:LanguageExt.AtomSeq`1", "T:LanguageExt.AtomQue`1", "T:LanguageExt.Ref`1",
        "T:LanguageExt.VersionHashMap`2", "T:LanguageExt.VersionHashMap`3", "T:LanguageExt.VersionHashMap`6",
    ];
    private readonly INamedTypeSymbol? _lower = Host.Type("T:LanguageExt.Lower");
    private readonly ImmutableHashSet<ISymbol> _results = [
        with(SymbolEqualityComparer.Default),
        .. Host.Members("T:LanguageExt.Fin`1", "T:LanguageExt.Either`2", "T:LanguageExt.Validation`2", "T:LanguageExt.Try`1", "T:LanguageExt.Option`1",
            "T:LanguageExt.Fin", "T:LanguageExt.Either`1", "T:LanguageExt.Validation`1", "T:LanguageExt.Try", "T:LanguageExt.Option"),
    ];
    private readonly ImmutableHashSet<ISymbol> _effects = [
        with(SymbolEqualityComparer.Default),
        .. Host.Members("T:LanguageExt.IO`1", "T:LanguageExt.IO", "T:LanguageExt.Eff", "T:LanguageExt.Eff`1", "T:LanguageExt.Eff`2"),
    ];

    internal INamedTypeSymbol? Prelude { get; } = Host.Type("T:LanguageExt.Prelude");

    internal INamedTypeSymbol? Fin { get; } = Host.Type("T:LanguageExt.Fin`1");

    internal INamedTypeSymbol? Validation { get; } = Host.Type("T:LanguageExt.Validation`2");

    internal INamedTypeSymbol? Either { get; } = Host.Type("T:LanguageExt.Either`2");

    internal INamedTypeSymbol? Try { get; } = Host.Type("T:LanguageExt.Try`1");

    internal INamedTypeSymbol? Option { get; } = Host.Type("T:LanguageExt.Option`1");

    internal INamedTypeSymbol? Seq { get; } = Host.Type("T:LanguageExt.Seq`1");

    internal INamedTypeSymbol? IOModule { get; } = Host.Type("T:LanguageExt.IO");

    internal INamedTypeSymbol? IO { get; } = Host.Type("T:LanguageExt.IO`1");

    internal INamedTypeSymbol? EnvIO { get; } = Host.Type("T:LanguageExt.EnvIO");

    internal INamedTypeSymbol? Kind { get; } = Host.Type("T:LanguageExt.Traits.K`2");

    internal INamedTypeSymbol? Unit { get; } = Host.Type("T:LanguageExt.Unit");

    internal INamedTypeSymbol? Error { get; } = Host.Type("T:LanguageExt.Common.Error");

    internal INamedTypeSymbol? Expected { get; } = Host.Type("T:LanguageExt.Common.Expected");

    internal INamedTypeSymbol? Exceptional { get; } = Host.Type("T:LanguageExt.Common.Exceptional");

    internal INamedTypeSymbol? ManyErrors { get; } = Host.Type("T:LanguageExt.Common.ManyErrors");

    internal ImmutableArray<INamedTypeSymbol> AtomMaps { get; } = [.. Host.Members(s_maps).OfType<INamedTypeSymbol>()];

    internal ImmutableArray<INamedTypeSymbol> Atoms { get; } = [.. Host.Members(s_atoms).OfType<INamedTypeSymbol>()];

    internal ImmutableArray<ISymbol> Errors { get; } = Host.Members("O:LanguageExt.Common.Error.New");

    internal ImmutableArray<ISymbol> Applies { get; } = Host.Members("O:LanguageExt.ApplicativeExtensions.Apply");

    internal ImmutableArray<ISymbol> Nullables { get; } = Host.Members("O:LanguageExt.OptionExtensions.ToNullable");

    internal ImmutableArray<ISymbol> Unchecked { get; } = Host.Members("O:LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions.ValueUnsafe");

    internal ImmutableArray<ISymbol> Lifts { get; } = Host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    internal ImmutableArray<ISymbol> Transactions { get; } = Host.Members(
        "O:LanguageExt.Prelude.atomic", "O:LanguageExt.Prelude.atomicIO", "O:LanguageExt.Prelude.snapshot", "O:LanguageExt.Prelude.serial");

    internal ImmutableArray<ISymbol> Runs { get; } = Host.Members(
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");

    internal ImmutableArray<ISymbol> Finalizers { get; } = Host.Members(
        "O:LanguageExt.IO`1.Finally", "O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally");

    internal INamedTypeSymbol? Ref { get; } = Host.Type("T:LanguageExt.Ref`1");

    internal INamedTypeSymbol? Fallible { get; } = Host.Type("T:LanguageExt.Traits.Fallible`2");

    internal ImmutableArray<INamedTypeSymbol> Maps { get; }
        = [.. Host.Members("T:LanguageExt.HashMap`2", "T:LanguageExt.HashMap`3", "T:LanguageExt.Map`2", "T:LanguageExt.Map`3").OfType<INamedTypeSymbol>()];

    internal ImmutableArray<ISymbol> Identities { get; } = Host.Members("O:LanguageExt.Prelude.identity");

    internal ISymbol? Case { get; } = Host.Members("P:LanguageExt.Option`1.Case").FirstOrDefault();

    internal ImmutableArray<ISymbol> Succeeded { get; } = Host.Members(
        "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Validation`2.IsSuccess");

    internal ImmutableArray<ISymbol> Failed { get; } = Host.Members(
        "P:LanguageExt.Option`1.IsNone", "P:LanguageExt.Fin`1.IsFail", "P:LanguageExt.Either`2.IsLeft", "P:LanguageExt.Validation`2.IsFail");

    internal ImmutableArray<ISymbol> Matches { get; } = Host.Members(
        "O:LanguageExt.Fin`1.Match", "O:LanguageExt.Option`1.Match", "O:LanguageExt.Either`2.Match", "O:LanguageExt.Validation`2.Match", "O:LanguageExt.Try`1.Match");

    internal ImmutableArray<ISymbol> Fallbacks { get; } = Host.Members("O:LanguageExt.Option`1.IfNone");

    internal ImmutableArray<ISymbol> Nones { get; } = Host.Members("F:LanguageExt.Prelude.None", "F:LanguageExt.Option`1.None");

    internal ImmutableArray<ISymbol> Somes { get; } = Host.Members("O:LanguageExt.Prelude.Some");

    internal IMethodSymbol? Add { get; } = Host.Members("M:LanguageExt.Seq`1.Add(`0)").OfType<IMethodSymbol>().FirstOrDefault();

    internal IMethodSymbol? Cons { get; } = Host.Members("M:LanguageExt.Prelude.Cons``1(``0,LanguageExt.Seq{``0})").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Leaves { get; } = Host.Members(
        "P:LanguageExt.Common.Error.Head", "O:LanguageExt.Common.Error.AsIterable", "O:LanguageExt.Common.Error.FoldM", "O:LanguageExt.Common.Error.ForAllM",
        "P:LanguageExt.Common.ManyErrors.Errors");

    internal ImmutableArray<ISymbol> Filters { get; } = Host.Members("O:LanguageExt.Iterable`1.Filter", "O:LanguageExt.Iterable`1.Where");

    internal ImmutableArray<ISymbol> Throws { get; } = Host.Members("M:LanguageExt.Common.Error.Throw", "M:LanguageExt.Common.Error.Throw``1");

    internal ImmutableArray<ISymbol> Uses { get; } = Host.Members("O:LanguageExt.Prelude.use");

    internal ImmutableArray<ISymbol> TryLifts { get; } = Host.Members("O:LanguageExt.Try.lift");

    internal ImmutableArray<ISymbol> TryRuns { get; } = Host.Members("O:LanguageExt.TryExtensions.Run");

    internal ImmutableArray<ISymbol> Handlers { get; } = Host.Members("O:LanguageExt.Prelude.catch");

    internal ImmutableArray<ISymbol> Catches { get; } = Host.Members("O:LanguageExt.IO`1.Catch");

    internal ImmutableArray<INamedTypeSymbol> Failures => field.IsDefault ? field = [.. new[] { Host.Type(typeof(Exception)), Error }.OfType<INamedTypeSymbol>()] : field;

    internal ImmutableArray<ISymbol> Rejections
        => field.IsDefault
            ? field = [
                .. Host.Members("O:LanguageExt.Fin.Fail", "O:LanguageExt.Either.Left"),
                .. Host.Members("O:LanguageExt.Prelude.Left").Where(method => method is IMethodSymbol { ReturnType: var made } && Same(made, Either)),
            ]
            : field;

    private ImmutableHashSet<ISymbol> Narrowings => field ??= [
        with(SymbolEqualityComparer.Default),
        .. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
            .Where(method => method.Parameters is [{ Type: var carrier }, .. var lowered] && Same(carrier, Kind) && lowered.All(parameter => Same(parameter.Type, _lower))),
    ];

    internal static INamedTypeSymbol? Module(INamedTypeSymbol? carrier) => carrier?.ContainingNamespace.GetTypeMembers(carrier.Name, 0).FirstOrDefault();

    internal ImmutableArray<IMethodSymbol> Methods(params ImmutableArray<string> names)
        => [
            .. from type in (Prelude is { ContainingNamespace: var space } ? Host.Compilation.GetCompilationNamespace(space) : null)?.GetTypeMembers() ?? []
               from name in names
               from method in type.GetMembers(name).OfType<IMethodSymbol>()
               select method,
        ];

    internal bool Wrapper(ITypeSymbol? type) => Kind is not null && type is not null && (Same(type, Kind) || type.AllInterfaces.Any(face => Same(face, Kind)));

    internal bool Result(ITypeSymbol? type) => Carried(type, _results);

    internal bool Effect(ITypeSymbol? type) => Carried(type, _effects);

    internal bool Failure(ITypeSymbol? type) => Failures.Any(root => Derives(type, root));

    internal bool Unwrap(IMethodSymbol method)
        => Declaration(method) is IMethodSymbol definition
        && (definition switch {
            { IsExtensionMethod: true, Parameters: [var receiver, ..] } => receiver.Type,
            { IsStatic: false } => definition.ContainingType,
            _ => null,
        }) is INamedTypeSymbol { TypeArguments: [.., var element] } carrier
        && Wrapper(carrier) && SymbolEqualityComparer.Default.Equals(definition.ReturnType, element)
        && !(definition.Name is "Flatten" or "flatten" && Same(definition.ReturnType, carrier) && Same(definition.ContainingAssembly, Prelude?.ContainingAssembly))
        && definition.Parameters.Skip(definition.IsExtensionMethod ? 1 : 0).All(static parameter => parameter.IsOptional);

    internal IOperation? Narrowed(IOperation operation)
        => operation switch {
            IInvocationOperation call when Parameterless(call) && Narrowings.Contains(Declaration(call.TargetMethod)) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Narrowings.Contains(Declaration(method)) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Narrowings.Contains(Declaration(method)) => binary.LeftOperand,
            _ => null,
        };

    private bool Carried(ITypeSymbol? type, ImmutableHashSet<ISymbol> carriers)
        => type is not null
        && (carriers.Contains(type.OriginalDefinition)
            || (type is INamedTypeSymbol { TypeArguments: [var carrier, _] } && Same(type, Kind) && carriers.Contains(carrier.OriginalDefinition)));
}

internal sealed record Generated(Host Host) {
    internal const string Hook = "ValidateFactoryArguments";
    private const string Generator = "Thinktecture.Runtime.Extensions.SourceGenerator";
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _marks = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _generated = Host.Type($"T:{typeof(GeneratedCodeAttribute).FullName}");
    private readonly INamedTypeSymbol? _valued = Host.Type("T:Thinktecture.ValueObjectAttributeBase");
    private readonly INamedTypeSymbol? _keyed = Host.Type("T:Thinktecture.SmartEnumAttribute`1");
    private readonly INamedTypeSymbol? _keyless = Host.Type("T:Thinktecture.SmartEnumAttribute");
    private readonly INamedTypeSymbol? _regular = Host.Type("T:Thinktecture.RegularUnionAttribute");
    private readonly INamedTypeSymbol? _union = Host.Type("T:Thinktecture.UnionAttribute");
    private readonly ISymbol? _factory = Host.Members("P:Thinktecture.ValueObjectAttributeBase.CreateFactoryMethodName").FirstOrDefault();
    private readonly ISymbol? _payload = Host.Members("P:Thinktecture.UnionAttributeBase.ValueMemberName").FirstOrDefault();
    private readonly ISymbol? _keyName = Host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberName").FirstOrDefault();
    private readonly ISymbol? _keyAccess = Host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberAccessModifier").FirstOrDefault();
    private readonly ISymbol? _keyKind = Host.Members("P:Thinktecture.SmartEnumAttribute`1.KeyMemberKind").FirstOrDefault();
    private readonly IFieldSymbol? _private = Host.Members("F:Thinktecture.AccessModifier.Private").OfType<IFieldSymbol>().FirstOrDefault();
    private readonly IFieldSymbol? _field = Host.Members("F:Thinktecture.MemberKind.Field").OfType<IFieldSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? AdHoc { get; } = Host.Type("T:Thinktecture.UnionAttributeBase");

    internal INamedTypeSymbol? ValidationError { get; } = Host.Type("T:Thinktecture.IValidationError`1");

    internal INamedTypeSymbol? KeyComparer { get; } = Host.Type("T:Thinktecture.KeyMemberEqualityComparerAttribute`2");

    internal INamedTypeSymbol? Accessors { get; } = Host.Type("T:Thinktecture.ComparerAccessors");

    internal INamedTypeSymbol? OrdinalAccessor { get; } = Host.Type("T:Thinktecture.ComparerAccessors.StringOrdinal");

    internal INamedTypeSymbol? OrdinalIgnoreCaseAccessor { get; } = Host.Type("T:Thinktecture.ComparerAccessors.StringOrdinalIgnoreCase");

    internal ImmutableArray<ISymbol> Listings { get; } = Host.Members("P:Thinktecture.ISmartEnum`3.Items");

    internal ImmutableArray<ISymbol> Gets { get; } = Host.Members("M:Thinktecture.ISmartEnum`3.Get(`0)");

    internal ImmutableArray<ISymbol> TryGets { get; } = Host.Members("M:Thinktecture.ISmartEnum`3.TryGet(`0,`1@)");

    internal ImmutableArray<ISymbol> Keys { get; } = Host.Members("M:Thinktecture.IConvertible`1.ToValue");

    internal ImmutableArray<ISymbol> Validates { get; } = Host.Members("M:Thinktecture.IObjectFactory`3.Validate(`1,System.IFormatProvider,`0@)");

    internal AttributeData? ValueObject(ITypeSymbol type) => Mark(type) is { } mark && Kind(mark, _valued) ? mark : null;

    internal AttributeData? Closed(ITypeSymbol type) => Mark(type) is { } mark && !Kind(mark, _valued) ? mark : null;

    internal bool SmartEnum(ITypeSymbol type) => Mark(type) is { } mark && (Kind(mark, _keyed) || Kind(mark, _keyless));

    internal bool RegularUnion(ITypeSymbol type) => Mark(type) is { } mark && (Kind(mark, _regular) || Kind(mark, _union));

    internal bool Emitted(ISymbol member) => Marked(member, _generated)?.ConstructorArguments is [{ Value: Generator }, _];

    internal IMethodSymbol? ValidationHook(ISymbol symbol)
        => symbol is IMethodSymbol { Name: Hook, IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..] } method
        && ValueObject(method.ContainingType) is not null
        && (!Sourced(method) || (method.PartialDefinitionPart is { } definition && definition.DeclaringSyntaxReferences.Any(declaration =>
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

    internal ImmutableArray<ISymbol> Cases(INamedTypeSymbol owner)
        => Closed(owner) switch {
            null => [],
            { } mark when Kind(mark, AdHoc) => [.. owner.GetMembers().OfType<IPropertySymbol>()
                .Where(property => !property.IsStatic && property.Name.StartsWith("As", StringComparison.Ordinal) && Emitted(property)).Select(static property => property.Type)],
            _ when SmartEnum(owner) => [.. owner.GetMembers().OfType<IFieldSymbol>().Where(item => item.IsStatic && Same(item.Type, owner))],
            _ => [.. owner.UnionCaseTypes, .. owner.GetTypeMembers().Where(nested => !Same(nested, owner) && Derives(nested, owner))],
        };

    internal ImmutableArray<IMethodSymbol> Switches(INamedTypeSymbol owner)
        => Closed(owner) is null ? [] : [.. Members(owner, "Switch", "SwitchPartially").Where(method => !method.IsStatic && Emitted(method))];

    private static bool Kind(AttributeData mark, INamedTypeSymbol? kind) => kind is not null && Derives(mark.AttributeClass, kind);

    private static bool Chosen(AttributeData mark, ISymbol? option, IFieldSymbol? item) => item is { ConstantValue: { } value } && value.Equals(mark.Option(option).Value);

    private AttributeData? Mark(ITypeSymbol type)
        => _marks.GetOrAdd(type, held => held.GetAttributes().FirstOrDefault(mark =>
            Kind(mark, _valued) || Kind(mark, _keyed) || Kind(mark, _keyless) || Kind(mark, _regular) || Kind(mark, _union) || Kind(mark, AdHoc)));
}

internal sealed record Mappers(Host Host) {
    private readonly ConcurrentDictionary<IMethodSymbol, (bool Discovered, bool ReplacesMember)> _mappings = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _mapper = Host.Type("T:Riok.Mapperly.Abstractions.MapperAttribute");
    private readonly INamedTypeSymbol? _user = Host.Type("T:Riok.Mapperly.Abstractions.UserMappingAttribute");
    private readonly INamedTypeSymbol? _named = Host.Type("T:Riok.Mapperly.Abstractions.NamedMappingAttribute");
    private readonly INamedTypeSymbol? _factory = Host.Type("T:Riok.Mapperly.Abstractions.ObjectFactoryAttribute");
    private readonly INamedTypeSymbol? _fromSource = Host.Type("T:Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute");
    private readonly AttributeData? _defaults = Marked(Host.Compilation.Assembly, Host.Type("T:Riok.Mapperly.Abstractions.MapperDefaultsAttribute"));
    private readonly ImmutableHashSet<ISymbol> _imports = [
        with(SymbolEqualityComparer.Default),
        .. new[] {
            Host.Type("T:Riok.Mapperly.Abstractions.UseMapperAttribute"),
            Host.Type("T:Riok.Mapperly.Abstractions.UseStaticMapperAttribute"),
            Host.Type("T:Riok.Mapperly.Abstractions.UseStaticMapperAttribute`1"),
        }.OfType<ISymbol>(),
    ];
    private readonly ImmutableDictionary<ISymbol, ISymbol> _uses = Host.Members(
            "P:Riok.Mapperly.Abstractions.MapPropertyAttribute.Use",
            "P:Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute.Use",
            "P:Riok.Mapperly.Abstractions.MapValueAttribute.Use")
        .ToImmutableDictionary(static ISymbol (use) => use.ContainingType, SymbolEqualityComparer.Default);
    private readonly ISymbol? _ignored = Host.Members("P:Riok.Mapperly.Abstractions.UserMappingAttribute.Ignore").FirstOrDefault();
    private readonly ISymbol? _chosen = Host.Members("P:Riok.Mapperly.Abstractions.UserMappingAttribute.Default").FirstOrDefault();
    private readonly ISymbol? _automatic = Host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.AutoUserMappings").FirstOrDefault();
    private readonly ISymbol? _cloning = Host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.UseDeepCloning").FirstOrDefault();
    private readonly ISymbol? _included = Host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.IncludedMembers").FirstOrDefault();
    private readonly ISymbol? _naming = Host.Members("P:Riok.Mapperly.Abstractions.MapperAttribute.PropertyNameMappingStrategy").FirstOrDefault();
    private readonly ImmutableArray<IFieldSymbol> _strategies = [
        .. Host.Type("T:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy")?.GetMembers().OfType<IFieldSymbol>().Where(static item => item.HasConstantValue) ?? [],
    ];

    internal bool Present => _mapper is not null;

    internal INamedTypeSymbol? Property { get; } = Host.Type("T:Riok.Mapperly.Abstractions.MapPropertyAttribute");

    internal INamedTypeSymbol? Ignore { get; } = Host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreAttribute");

    internal INamedTypeSymbol? IgnoreSource { get; } = Host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreSourceAttribute");

    internal INamedTypeSymbol? IgnoreTarget { get; } = Host.Type("T:Riok.Mapperly.Abstractions.MapperIgnoreTargetAttribute");

    internal INamedTypeSymbol? Include { get; } = Host.Type("T:Riok.Mapperly.Abstractions.IncludeMappingConfigurationAttribute");

    internal ISymbol? CaseInsensitive { get; } = Host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.CaseInsensitive").FirstOrDefault();

    internal ISymbol? SnakeCase { get; } = Host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.SnakeCase").FirstOrDefault();

    internal ISymbol? UpperSnakeCase { get; } = Host.Members("F:Riok.Mapperly.Abstractions.PropertyNameMappingStrategy.UpperSnakeCase").FirstOrDefault();

    internal AttributeData? Mapper(ISymbol owner) => Marked(owner, _mapper);

    internal IFieldSymbol? Naming(AttributeData mapper)
        => (Stated(mapper, _naming).Value, Configured(_naming)) switch {
            ( { } stated, _) => _strategies.FirstOrDefault(item => stated.Equals(item.ConstantValue)),
            (_, var configured) => _strategies.FirstOrDefault(item => string.Equals(item.Name, configured, StringComparison.OrdinalIgnoreCase)),
        };

    internal bool Widened(AttributeData mapper) => Stated(mapper, _included).Value is not null || Configured(_included) is not null;

    internal (bool Discovered, bool ReplacesMember) Mapping(IMethodSymbol method)
        => _mappings.TryGetValue(method, out (bool Discovered, bool ReplacesMember) found) ? found : _mappings.GetOrAdd(method, held =>
            held is { MethodKind: MethodKind.Ordinary, ContainingType: { } owner } && Mapper(owner) is { } mapper ? Discover(held, owner, mapper) : default);

    private static bool WholeSource(IMethodSymbol implementation, IMethodSymbol mapping, AttributeData use)
        => implementation.Parameters is [{ Type: var accepts }]
        && mapping is { Parameters: [{ Type: var source }], ReturnType: INamedTypeSymbol target }
        && SymbolEqualityComparer.IncludeNullability.Equals(accepts, source)
        && use.ConstructorArguments is [{ Value: string name }]
        && target.GetMembers(name).Any(member => Typed(member) is { } type && SymbolEqualityComparer.IncludeNullability.Equals(type, implementation.ReturnType));

    private (bool Discovered, bool ReplacesMember) Discover(IMethodSymbol method, INamedTypeSymbol owner, AttributeData mapper)
        => (method, Marked(method, _user), Marked(method, _factory)) switch {
            (_, _, not null) => default,
            ( { IsPartialDefinition: true }, _, _) => (true, false),
            (_, var mark, _) when mark.Option(_ignored).Value is not true
                && Enabled(mapper, _automatic, otherwise: true) is var auto
                && (Marked(method, _named)?.ConstructorArguments is [{ Value: string named }] ? named : method.Name) is var name
                && (from candidate in owner.GetMembers().OfType<IMethodSymbol>()
                    where candidate.IsPartialDefinition
                    from use in candidate.GetAttributes()
                    where use.AttributeClass is { } kind && _uses.TryGetValue(kind.OriginalDefinition, out ISymbol? option)
                        && string.Equals(use.Option(option).Value as string, name, StringComparison.Ordinal)
                    select (Mapping: candidate, Attribute: use)).ToImmutableArray() is var uses =>
                (mark is not null || !uses.IsEmpty || (auto && method is { ReturnsVoid: false, Parameters: [{ RefKind: RefKind.None }] }),
                    !uses.IsEmpty && (mark.Option(_chosen).Value is false || (!auto && mark is null))
                    && DirectLeaf(owner, method, mapper, auto)
                    && uses.All(use => Same(use.Attribute.AttributeClass, _fromSource) && WholeSource(method, use.Mapping, use.Attribute))),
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
            && Marked(candidate, _user) is var mark
            && (candidate.IsPartialDefinition || auto || mark is not null)
            && mark.Option(_ignored).Value is not true && mark.Option(_chosen).Value is not false);

    private TypedConstant Stated(AttributeData mapper, ISymbol? option) => mapper.Option(option) is { IsNull: false } stated ? stated : _defaults.Option(option);

    private string? Configured(ISymbol? option)
        => Host.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue($"build_property.Mapperly{option?.Name}", out string? value) && !string.IsNullOrWhiteSpace(value)
            ? value : null;

    private bool Enabled(AttributeData mapper, ISymbol? option, bool otherwise)
        => Stated(mapper, option).Value as bool? ?? (bool.TryParse(Configured(option), out bool configured) ? configured : otherwise);
}

internal sealed record Mutations(Host Host, LanguageExtTypes Package) {
    private static readonly ImmutableArray<Type> s_collections = [
        typeof(List<>), typeof(Dictionary<,>), typeof(HashSet<>), typeof(SortedSet<>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
        typeof(Queue<>), typeof(Stack<>), typeof(LinkedList<>), typeof(ICollection<>), typeof(IList<>), typeof(IDictionary<,>), typeof(ISet<>), typeof(IList), typeof(IDictionary),
        typeof(ImmutableArray<>.Builder), typeof(ImmutableList<>.Builder), typeof(ImmutableHashSet<>.Builder),
        typeof(ImmutableSortedSet<>.Builder), typeof(ImmutableDictionary<,>.Builder), typeof(ImmutableSortedDictionary<,>.Builder),
    ];
    private static readonly ImmutableArray<string> s_later = [
        "T:System.Collections.Generic.PriorityQueue`2", "T:System.Collections.Generic.OrderedDictionary`2", "T:System.Collections.Generic.CollectionExtensions",
    ];
    private static readonly ImmutableArray<string> s_edits = [
        "Add", "AddAfter", "AddBefore", "AddFirst", "AddLast", "AddRange", "Clear", "Dequeue", "DequeueEnqueue", "Enqueue", "EnqueueDequeue", "EnqueueRange", "ExceptWith",
        "Insert", "InsertRange", "IntersectWith", "Pop", "Push", "Remove", "RemoveAll", "RemoveAt", "RemoveFirst", "RemoveLast", "RemoveRange", "RemoveWhere", "Replace",
        "SetAt", "SetValueAtIndex", "Sort", "SymmetricExceptWith", "TryAdd", "TryDequeue", "TryPop", "UnionWith",
    ];
    private static readonly ImmutableArray<string> s_answered = ["Swap", "Commute", "Dequeue", "FindOr"];
    private readonly ConcurrentDictionary<ISymbol, bool> _mutates = new(SymbolEqualityComparer.Default);
    private readonly ImmutableHashSet<ISymbol> _observations = [
        with(SymbolEqualityComparer.Default),
        .. Reading(Package),
        .. Host.Members("O:LanguageExt.Prelude.valueIO", "O:LanguageExt.AtomSeqExtensions.HeadOrInvalid", "O:LanguageExt.AtomSeqExtensions.LastOrInvalid"),
    ];
    private readonly ImmutableHashSet<ISymbol> _suspended = [with(SymbolEqualityComparer.Default), .. Package.Lifts, .. Package.Transactions];
    private readonly ImmutableHashSet<ISymbol> _mutators = [
        with(SymbolEqualityComparer.Default),
        .. Host.Members(s_later).OfType<INamedTypeSymbol>().Concat(s_collections.Select(Host.Type).OfType<INamedTypeSymbol>()).Concat(Package.Atoms)
            .SelectMany(static owner => owner.GetMembers()).Where(Changing),
    ];
    private readonly ImmutableHashSet<ISymbol> _factories = [
        with(SymbolEqualityComparer.Default),
        .. from map in Package.AtomMaps
           from method in map.GetMembers().OfType<IMethodSymbol>()
           where method.Name is "FindOrAdd" or "FindOrMaybeAdd" or "TryAdd" or "TrySetItem" || (method.Name is "AddOrUpdate" && Computed(method))
           select method,
        .. Host.Members(
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.GetOrAdd)}",
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.AddOrUpdate)}",
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.TryAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.GetOrAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.AddOrUpdate)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.Update)}"),
        .. Host.Members($"O:{typeof(LazyInitializer).FullName}.{nameof(LazyInitializer.EnsureInitialized)}").OfType<IMethodSymbol>()
            .Where(static method => method.Parameters.Count(static parameter => parameter.RefKind is RefKind.Ref) is 1),
    ];
    private readonly INamedTypeSymbol? _lazy = Host.Type(typeof(Lazy<>));
    private readonly INamedTypeSymbol? _mode = Host.Type(typeof(LazyThreadSafetyMode));
    private readonly IFieldSymbol? _publication
        = Host.Members($"F:{typeof(LazyThreadSafetyMode).FullName}.{nameof(LazyThreadSafetyMode.PublicationOnly)}").OfType<IFieldSymbol>().FirstOrDefault();

    internal Mutations(Host host) : this(host, host.Table(static held => new LanguageExtTypes(held))) { }

    internal ImmutableHashSet<ISymbol> Writes { get; } = [
        with(SymbolEqualityComparer.Default),
        .. Writing(Package),
        .. Host.Members(
            "O:LanguageExt.Prelude.swap", "O:LanguageExt.Prelude.swapIO", "O:LanguageExt.Prelude.commute", "O:LanguageExt.Prelude.commuteIO", "O:LanguageExt.Prelude.writeIO"),
    ];

    internal bool Mutates(ISymbol member)
        => _mutates.GetOrAdd(Declaration(member), held => Changes(held)
            || (held.ContainingType is { } owner && owner.AllInterfaces.SelectMany(static face => face.GetMembers())
                .Any(contract => Changes(contract.OriginalDefinition) && Same(owner.FindImplementationForInterfaceMember(contract), held))));

    internal IOperation? Mutated(IInvocationOperation call) => Writes.Contains(Declaration(call.TargetMethod)) ? Receiver(call) : null;

    internal IOperation? Transition(IInvocationOperation call) => Computed(call.TargetMethod) ? Mutated(call) : null;

    internal bool Defers(ISymbol taker) => taker is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var made } && Same(made, _lazy);

    internal IOperation? Observed(IOperation operation)
        => operation switch {
            IInvocationOperation call when _observations.Contains(Declaration(call.TargetMethod)) => Receiver(call),
            IPropertyReferenceOperation { Instance: { } cell, Property: var property } when _observations.Contains(property.OriginalDefinition) => cell,
            IConversionOperation { OperatorMethod: { } method, Operand: var cell } when _observations.Contains(method.OriginalDefinition) => cell,
            _ => null,
        };

    internal bool Suspended(IInvocationOperation call) => _suspended.Contains(Declaration(call.TargetMethod));

    internal ImmutableArray<IArgumentOperation> Factories(IOperation operation)
        => operation switch {
            IInvocationOperation { TargetMethod.OriginalDefinition: var method } call when _factories.Contains(method) && method switch {
                { IsStatic: false, ContainingType.TypeArguments: [.., var value] } => value,
                { Parameters: [{ RefKind: RefKind.Ref, Type: INamedTypeSymbol { IsGenericType: true, TypeArguments: [.., var value] } }, ..] } => value,
                { Parameters: [{ RefKind: RefKind.Ref, Type: var value }, ..] } => value,
                _ => null,
            } is var held =>
                [.. call.Arguments.Where(argument => argument.Parameter?.OriginalDefinition is { RefKind: RefKind.None, Type: var type }
                    && (type.TypeKind is TypeKind.Delegate || SymbolEqualityComparer.Default.Equals(type, held)))],
            IObjectCreationOperation { Constructor.ContainingType: var made } creation when Same(made, _lazy)
                && creation.Arguments.Any(argument => Same(argument.Parameter?.Type, _mode)
                    && argument.Value.ConstantValue is { HasValue: true, Value: { } mode } && mode.Equals(_publication?.ConstantValue)) =>
                [.. creation.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)],
            _ => [],
        };

    private static bool Computed(IMethodSymbol method) => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate);

    private static IEnumerable<IMethodSymbol> Writing(LanguageExtTypes package)
        => from owner in package.Atoms
           from method in owner.GetMembers().OfType<IMethodSymbol>()
           where method is { MethodKind: MethodKind.Ordinary, IsStatic: false } && (s_answered.Any(verb => method.Name.StartsWith(verb, StringComparison.Ordinal))
               || (Same(method.ReturnType, package.Unit) && method.Name is not "Strict"
                   && !method.Parameters.Any(static parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnsVoid: true })))
           select method;

    private static IEnumerable<ISymbol> Reading(LanguageExtTypes package)
        => package.Atoms.SelectMany(static owner => owner.GetMembers()).Where(member => member switch {
            IPropertySymbol { IsStatic: false } => true,
            IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false, IsOverride: false } method => !Same(method.ReturnType, package.Unit),
            IMethodSymbol { MethodKind: MethodKind.Conversion, Parameters: [{ Type: var source }] } => Same(source, member.ContainingType),
            _ => false,
        }).Except(Writing(package), SymbolEqualityComparer.Default);

    private static bool Changing(ISymbol member)
        => member switch {
            IMethodSymbol { Name: nameof(List<>.Reverse), ReturnsVoid: true } => true,
            IMethodSymbol method => s_edits.Contains(method.Name, StringComparer.Ordinal),
            IPropertySymbol { SetMethod: not null } property => property.IsIndexer || property.Type is ITypeParameterSymbol,
            _ => false,
        };

    private bool Changes(ISymbol member) => Writes.Contains(member) || _mutators.Contains(member);
}

internal sealed record Runtime(Host Host) {
    private readonly INamedTypeSymbol? _import = Host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");

    internal ImmutableArray<ISymbol> Wide { get; } = Host.Members("T:System.Int128", "T:System.UInt128");

    internal ImmutableArray<ISymbol> Spans { get; } = Host.Members($"O:{typeof(MemoryExtensions).FullName}.{nameof(MemoryExtensions.AsSpan)}");

    internal ImmutableArray<IMethodSymbol> Releases { get; } = [
        .. Members(Host.Compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)),
        .. Members(Host.Type("T:System.IAsyncDisposable"), "DisposeAsync"),
    ];

    internal bool Imported(IMethodSymbol method) => method.GetDllImportData() is not null || Marked(method, _import) is not null;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeOptions {
    extension(AttributeData? mark) {
        internal TypedConstant Option(ISymbol? option)
            => mark?.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, option?.Name, StringComparison.Ordinal)).Value ?? default;
    }
}
