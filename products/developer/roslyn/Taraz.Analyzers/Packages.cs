using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class Known<T> where T : class {
    private static readonly ConditionalWeakTable<Compilation, T> s_compilations = new();

    internal static T For(Compilation compilation, Func<WellKnownTypeProvider, T> make)
        => s_compilations.GetValue(compilation, held => make(WellKnownTypeProvider.GetOrCreate(held)));
}

internal sealed class LanguageExtTypes {
    private static readonly ImmutableArray<string> s_atomMaps = ["LanguageExt.AtomHashMap`2", "LanguageExt.AtomHashMap`3"];
    private static readonly ImmutableArray<string> s_atoms = [
        "LanguageExt.Atom`1", "LanguageExt.Atom`2", "LanguageExt.AtomSeq`1", "LanguageExt.AtomQue`1", "LanguageExt.Ref`1",
        "LanguageExt.VersionHashMap`2", "LanguageExt.VersionHashMap`3", "LanguageExt.VersionHashMap`6",
    ];
    private static readonly ImmutableArray<string> s_resultModules = ["LanguageExt.Fin", "LanguageExt.Either`1", "LanguageExt.Validation`1", "LanguageExt.Try", "LanguageExt.Option"];
    private static readonly ImmutableArray<string> s_effectModules = ["LanguageExt.Eff", "LanguageExt.Eff`1", "LanguageExt.Eff`2"];
    private readonly ImmutableArray<IMethodSymbol> _narrowings;
    private readonly ImmutableArray<INamedTypeSymbol> _results;
    private readonly ImmutableArray<INamedTypeSymbol> _effects;

    private LanguageExtTypes(WellKnownTypeProvider types) {
        Prelude = types.GetOrCreateTypeByMetadataName("LanguageExt.Prelude");
        Fin = types.GetOrCreateTypeByMetadataName("LanguageExt.Fin`1");
        Validation = types.GetOrCreateTypeByMetadataName("LanguageExt.Validation`2");
        Either = types.GetOrCreateTypeByMetadataName("LanguageExt.Either`2");
        Try = types.GetOrCreateTypeByMetadataName("LanguageExt.Try`1");
        Option = types.GetOrCreateTypeByMetadataName("LanguageExt.Option`1");
        Seq = types.GetOrCreateTypeByMetadataName("LanguageExt.Seq`1");
        IOModule = types.GetOrCreateTypeByMetadataName("LanguageExt.IO");
        IO = types.GetOrCreateTypeByMetadataName("LanguageExt.IO`1");
        Kind = types.GetOrCreateTypeByMetadataName("LanguageExt.Traits.K`2");
        Unit = types.GetOrCreateTypeByMetadataName("LanguageExt.Unit");
        Error = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.Error");
        ManyErrors = types.GetOrCreateTypeByMetadataName("LanguageExt.Common.ManyErrors");
        ApplicativeExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.ApplicativeExtensions");
        OptionExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.OptionExtensions");
        UnsafeValueAccessExtensions = types.GetOrCreateTypeByMetadataName("LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions");
        AtomMaps = types.Present(s_atomMaps);
        Atoms = [.. AtomMaps, .. types.Present(s_atoms)];
        _results = [.. new[] { Fin, Either, Validation, Try, Option }.OfType<INamedTypeSymbol>(), .. types.Present(s_resultModules)];
        _effects = [.. new[] { IO, IOModule }.OfType<INamedTypeSymbol>(), .. types.Present(s_effectModules)];
        INamedTypeSymbol? lower = types.GetOrCreateTypeByMetadataName("LanguageExt.Lower");
        _narrowings = [.. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
            .Where(method => method.Parameters.Skip(1).All(parameter => Same(parameter.Type, lower)))];
    }

    internal INamespaceSymbol? Root => Prelude?.ContainingNamespace;

    internal INamedTypeSymbol? Prelude { get; }

    internal INamedTypeSymbol? Fin { get; }

    internal INamedTypeSymbol? Validation { get; }

    internal INamedTypeSymbol? Either { get; }

    internal INamedTypeSymbol? Try { get; }

    internal INamedTypeSymbol? Option { get; }

    internal INamedTypeSymbol? Seq { get; }

    internal INamedTypeSymbol? IOModule { get; }

    internal INamedTypeSymbol? IO { get; }

    internal INamedTypeSymbol? Kind { get; }

    internal INamedTypeSymbol? Unit { get; }

    internal INamedTypeSymbol? Error { get; }

    internal INamedTypeSymbol? ManyErrors { get; }

    internal INamedTypeSymbol? ApplicativeExtensions { get; }

    internal INamedTypeSymbol? OptionExtensions { get; }

    internal INamedTypeSymbol? UnsafeValueAccessExtensions { get; }

    internal ImmutableArray<INamedTypeSymbol> AtomMaps { get; }

    internal ImmutableArray<INamedTypeSymbol> Atoms { get; }

    internal static LanguageExtTypes For(Compilation compilation) => Known<LanguageExtTypes>.For(compilation, static types => new(types));

    internal ImmutableArray<IMethodSymbol> Methods(params ImmutableArray<string> names) => Root is { } root ? [.. root.GetTypeMembers().SelectMany(type => Members(type, names))] : [];

    internal bool Wrapper(ITypeSymbol? type) => Kind is not null && type is not null && (Same(type, Kind) || type.AllInterfaces.Any(face => Same(face, Kind)));

    internal bool Result(ITypeSymbol? type) => Among(type, _results) || Among(Carrier(type), _results);

    internal bool Effect(ITypeSymbol? type) => Among(type, _effects) || Among(Carrier(type), _effects);

    internal bool Unwrap(IMethodSymbol method)
        => (method.ReducedFrom ?? method).OriginalDefinition is var definition
        && (definition switch {
            { IsExtensionMethod: true, Parameters: [var receiver, ..] } => receiver.Type,
            { IsStatic: false, ContainingType: { IsExtension: true, ExtensionParameter: { } receiver } } => receiver.Type,
            { IsStatic: false } => definition.ContainingType,
            _ => null,
        }) is INamedTypeSymbol { TypeArguments: [.., var element] } carrier
        && Wrapper(carrier) && SymbolEqualityComparer.Default.Equals(definition.ReturnType, element)
        && !(definition.Name is "Flatten" or "flatten" && Same(definition.ReturnType, carrier) && Same(definition.ContainingAssembly, Prelude?.ContainingAssembly))
        && definition.Parameters.Skip(definition.IsExtensionMethod ? 1 : 0).All(static parameter => parameter.IsOptional);

    internal IOperation? Narrowed(IOperation operation)
        => operation switch {
            IInvocationOperation call when Parameterless(call) && Among(call.TargetMethod, _narrowings) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Among(method, _narrowings) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Among(method, _narrowings) => binary.LeftOperand,
            _ => null,
        };

    private ITypeSymbol? Carrier(ITypeSymbol? type) => type is INamedTypeSymbol { TypeArguments: [var carrier, _] } named && Same(named, Kind) ? carrier : null;
}

internal sealed class Generated {
    internal const string Hook = "ValidateFactoryArguments";
    private static readonly ImmutableArray<string> s_regular = ["Thinktecture.RegularUnionAttribute", "Thinktecture.UnionAttribute"];
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _marks = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _keyed;
    private readonly INamedTypeSymbol? _valued;
    private readonly ImmutableArray<INamedTypeSymbol> _regular;
    private readonly ImmutableArray<INamedTypeSymbol> _enumerated;
    private readonly ImmutableArray<INamedTypeSymbol> _kinds;
    private readonly IFieldSymbol? _private;
    private readonly IFieldSymbol? _field;

    private Generated(WellKnownTypeProvider types) {
        AdHoc = types.GetOrCreateTypeByMetadataName("Thinktecture.UnionAttributeBase");
        _private = types.GetOrCreateTypeByMetadataName("Thinktecture.AccessModifier")?.GetMembers("Private").OfType<IFieldSymbol>().FirstOrDefault();
        _field = types.GetOrCreateTypeByMetadataName("Thinktecture.MemberKind")?.GetMembers("Field").OfType<IFieldSymbol>().FirstOrDefault();
        _keyed = types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute`1");
        _valued = types.GetOrCreateTypeByMetadataName("Thinktecture.ValueObjectAttributeBase");
        _regular = types.Present(s_regular);
        _enumerated = [.. new[] { types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute"), _keyed }.OfType<INamedTypeSymbol>()];
        _kinds = [.. _regular, .. _enumerated, .. new[] { AdHoc, _valued }.OfType<INamedTypeSymbol>()];
    }

    internal INamedTypeSymbol? AdHoc { get; }

    internal static Generated For(Compilation compilation) => Known<Generated>.For(compilation, static types => new(types));

    internal AttributeData? ValueObject(ITypeSymbol type) => Mark(type) is { AttributeClass: var held } mark && _valued is not null && Derives(held, _valued) ? mark : null;

    internal AttributeData? Closed(ITypeSymbol type) => Mark(type) is { AttributeClass: var held } mark && (_valued is null || !Derives(held, _valued)) ? mark : null;

    internal bool SmartEnum(ITypeSymbol type) => Among(Mark(type)?.AttributeClass, _enumerated);

    internal bool RegularUnion(ITypeSymbol type) => Among(Mark(type)?.AttributeClass, _regular);

    internal ImmutableArray<ISymbol> Cases(INamedTypeSymbol owner)
        => Closed(owner) switch {
            null => [],
            { AttributeClass: { } union } mark when AdHoc is not null && Derives(union, AdHoc) => [.. union.TypeArguments, .. mark.ConstructorArguments.Select(static held => held.Value).OfType<ITypeSymbol>()],
            _ when SmartEnum(owner) => [.. owner.GetMembers().OfType<IFieldSymbol>().Where(item => item.IsStatic && Same(item.Type, owner))],
            _ => [.. owner.UnionCaseTypes, .. owner.GetTypeMembers().Where(nested => !Same(nested, owner) && Derives(nested, owner))],
        };

    internal bool KeyMember(ITypeSymbol owner, ISymbol member)
        => member is IPropertySymbol or IFieldSymbol && _keyed is not null && Closed(owner) is { AttributeClass: var attribute } mark && Same(attribute, _keyed)
        && string.Equals(member.Name, (Argument(mark, "KeyMemberName").Value, Chosen(mark, "KeyMemberAccessModifier", _private) && Chosen(mark, "KeyMemberKind", _field)) switch {
            (string named, _) => named,
            (_, true) => "_key",
            _ => "Key",
        }, StringComparison.Ordinal);

    private static TypedConstant Argument(AttributeData mark, string option) => mark.NamedArguments.FirstOrDefault(named => string.Equals(named.Key, option, StringComparison.Ordinal)).Value;

    private static bool Chosen(AttributeData mark, string option, IFieldSymbol? item) => item is { ConstantValue: { } value } && value.Equals(Argument(mark, option).Value);

    private AttributeData? Mark(ITypeSymbol type) => _marks.GetOrAdd(type, held => held.GetAttributes().FirstOrDefault(data => _kinds.Any(kind => Derives(data.AttributeClass, kind))));
}

internal sealed class Mappers {
    private static readonly ImmutableArray<string> s_uses = [
        "Riok.Mapperly.Abstractions.MapPropertyAttribute", "Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute", "Riok.Mapperly.Abstractions.MapValueAttribute",
    ];
    private readonly INamedTypeSymbol? _mapper;
    private readonly INamedTypeSymbol? _user;
    private readonly INamedTypeSymbol? _named;
    private readonly INamedTypeSymbol? _factory;
    private readonly bool? _automatic;
    private readonly ImmutableArray<INamedTypeSymbol> _uses;
    private readonly ConcurrentDictionary<IMethodSymbol, (bool Discovered, bool ReplacesMember)> _mappings = new(SymbolEqualityComparer.Default);

    private Mappers(WellKnownTypeProvider types) {
        _mapper = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperAttribute");
        _user = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.UserMappingAttribute");
        _named = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.NamedMappingAttribute");
        _factory = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.ObjectFactoryAttribute");
        _automatic = Setting(Marked(types.Compilation.Assembly, types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperDefaultsAttribute")), "AutoUserMappings");
        _uses = types.Present(s_uses);
    }

    internal bool Present => _mapper is not null;

    internal static Mappers For(Compilation compilation) => Known<Mappers>.For(compilation, static types => new(types));

    internal (bool Discovered, bool ReplacesMember) Mapping(IMethodSymbol method, AnalyzerConfigOptions options)
        => method is { MethodKind: MethodKind.Ordinary, ContainingType: { } owner } && Marked(owner, _mapper) is { } mapper
            ? _mappings.TryGetValue(method, out (bool Discovered, bool ReplacesMember) found)
                ? found
                : _mappings.GetOrAdd(method, held => Discover(held, owner, mapper, options))
            : default;

    private (bool Discovered, bool ReplacesMember) Discover(IMethodSymbol method, INamedTypeSymbol owner, AttributeData mapper, AnalyzerConfigOptions options)
        => (method, Marked(method, _user), Marked(method, _factory)) switch {
            (_, _, not null) => default,
            ({ IsPartialDefinition: true }, _, _) => (true, false),
            (_, var mark, _) when Setting(mark, "Ignore") is not true
                && (Setting(mapper, "AutoUserMappings") ?? _automatic ?? (!options.TryGetValue("build_property.MapperlyAutoUserMappings", out string? configured)
                    || !bool.TryParse(configured, out bool automatic) || automatic)) is var auto
                && (Marked(method, _named)?.ConstructorArguments is [{ Value: string named }] ? named : method.Name) is var name
                && owner.GetMembers().OfType<IMethodSymbol>().Any(candidate => candidate.IsPartialDefinition
                    && candidate.GetAttributes().Any(data => Among(data.AttributeClass, _uses)
                        && data.NamedArguments.Any(argument => argument is { Key: "Use", Value.Value: string requested } && string.Equals(requested, name, StringComparison.Ordinal)))) is var used =>
                (mark is not null || used || (auto && method is { ReturnsVoid: false, Parameters: [{ RefKind: RefKind.None }] }),
                    used && (Setting(mark, "Default") is false || (!auto && mark is null))),
            _ => default,
        };

    private static bool? Setting(AttributeData? mark, string name)
        => mark?.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, name, StringComparison.Ordinal)).Value.Value is bool value ? value : null;
}

internal sealed class Mutations {
    private static readonly ImmutableArray<Type> s_collections = [
        typeof(List<>), typeof(Dictionary<,>), typeof(HashSet<>), typeof(SortedSet<>), typeof(SortedDictionary<,>), typeof(SortedList<,>), typeof(Queue<>), typeof(Stack<>), typeof(LinkedList<>),
        typeof(ICollection<>), typeof(IList<>), typeof(IDictionary<,>), typeof(ISet<>), typeof(IList), typeof(IDictionary),
        typeof(ImmutableArray<>.Builder), typeof(ImmutableList<>.Builder), typeof(ImmutableHashSet<>.Builder),
        typeof(ImmutableSortedSet<>.Builder), typeof(ImmutableDictionary<,>.Builder), typeof(ImmutableSortedDictionary<,>.Builder),
    ];
    private static readonly ImmutableArray<string> s_transitions = ["Swap", "SwapIO", "SwapMaybe", "SwapMaybeIO", "SwapKey", "AddOrUpdate", "MapInPlace", "FilterInPlace", "BindInPlace", "Commute"];
    private static readonly ImmutableArray<string> s_writes = [
        .. s_transitions, "Add", "AddOrUpdateRange", "AddRange", "Append", "Clear", "FindOrAdd", "FindOrMaybeAdd", "Insert", "InsertRange", "Push", "Pop",
        "Remove", "RemoveAll", "RemoveAt", "RemoveRange", "SetItem", "SetItems", "TryAdd", "TryAddRange", "TrySetItem", "TrySetItems",
        "Enqueue", "Dequeue", "DequeueUnsafe", "TryDequeue", "TryPop", "Update",
        "Concat", "Intersperse", "Skip", "Take", "TakeWhile", "Except", "Intersect", "Subtract", "SymmetricExcept", "Union", "RemoveOlderThan", "RemoveDeletedItemsOlderThan",
        "UnionWith", "IntersectWith", "ExceptWith", "SymmetricExceptWith", "RemoveWhere", "Sort", "AddFirst", "AddLast", "AddBefore", "AddAfter", "RemoveFirst", "RemoveLast",
    ];
    private readonly ConcurrentDictionary<ISymbol, bool> _mutates = new(SymbolEqualityComparer.Default);
    private readonly ImmutableHashSet<ISymbol> _mutators;
    private readonly ImmutableArray<IMethodSymbol> _transitions;
    private readonly ImmutableArray<IMethodSymbol> _writes;
    private readonly ImmutableArray<IMethodSymbol> _suspended;
    private readonly ImmutableArray<IMethodSymbol> _factories;
    private readonly ImmutableArray<IMethodSymbol> _lazy;
    private readonly INamedTypeSymbol? _mode;
    private readonly IFieldSymbol? _publication;

    private Mutations(WellKnownTypeProvider types) {
        LanguageExtTypes package = LanguageExtTypes.For(types.Compilation);
        ImmutableArray<INamedTypeSymbol> collections = [.. s_collections.Select(types.Resolved).OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> owners = [.. package.Atoms, .. collections];
        ImmutableArray<IMethodSymbol> swaps = Members(package.Prelude, "swap", "commute");
        _transitions = [.. package.Atoms.SelectMany(static atom => Members(atom, s_transitions)), .. swaps];
        _writes = [.. package.Atoms.SelectMany(static atom => Members(atom, s_writes)), .. swaps];
        _mutators = [
            with(SymbolEqualityComparer.Default),
            .. _writes,
            .. collections.SelectMany(static owner => Members(owner, s_writes)),
            .. owners.SelectMany(static owner => Members(owner, nameof(List<>.Reverse))).Where(static method => method.ReturnsVoid),
            .. owners.SelectMany(static owner => owner.GetMembers()).OfType<IPropertySymbol>()
                .Where(static property => property is { SetMethod: not null } and ({ IsIndexer: true } or { Type: ITypeParameterSymbol })),
        ];
        _suspended = [.. Members(package.IOModule, "lift", "liftAsync", "liftVAsync"), .. Members(package.Prelude, "atomic", "atomicIO", "snapshot", "serial")];
        _factories = [
            .. Members(types.Resolved(typeof(ConcurrentDictionary<,>)), nameof(ConcurrentDictionary<,>.GetOrAdd), nameof(ConcurrentDictionary<,>.AddOrUpdate), nameof(ConcurrentDictionary<,>.TryAdd)),
            .. package.AtomMaps.SelectMany(static map => Members(map, "FindOrAdd", "FindOrMaybeAdd", "AddOrUpdate")),
            .. Members(types.Resolved(typeof(ImmutableInterlocked)), nameof(ImmutableInterlocked.GetOrAdd), nameof(ImmutableInterlocked.AddOrUpdate), nameof(ImmutableInterlocked.Update)),
            .. Members(types.Resolved(typeof(LazyInitializer)), nameof(LazyInitializer.EnsureInitialized))
                .Where(static method => method.Parameters.Count(static parameter => parameter.RefKind is RefKind.Ref) is 1),
        ];
        _mode = types.Resolved(typeof(LazyThreadSafetyMode));
        _lazy = [.. types.Resolved(typeof(Lazy<>))?.InstanceConstructors.Where(made => made.Parameters.Any(parameter => Same(parameter.Type, _mode))) ?? []];
        _publication = _mode?.GetMembers(nameof(LazyThreadSafetyMode.PublicationOnly)).OfType<IFieldSymbol>().FirstOrDefault();
    }

    internal static Mutations For(Compilation compilation) => Known<Mutations>.For(compilation, static types => new(types));

    internal bool Mutates(ISymbol member)
        => _mutates.GetOrAdd(member.OriginalDefinition, held => _mutators.Contains(held)
            || (held.ContainingType is { } owner && owner.AllInterfaces.SelectMany(static face => face.GetMembers())
                .Any(contract => _mutators.Contains(contract.OriginalDefinition) && Same(owner.FindImplementationForInterfaceMember(contract), held))));

    internal IOperation? Transition(IInvocationOperation call) => Among(call.TargetMethod, _transitions) ? Receiver(call) : null;

    internal IOperation? Mutated(IInvocationOperation call) => Among(call.TargetMethod, _writes) ? Receiver(call) : null;

    internal bool Suspended(IInvocationOperation call) => Among(call.TargetMethod, _suspended);

    internal ImmutableArray<IArgumentOperation> Factories(IOperation operation)
        => operation switch {
            IInvocationOperation { TargetMethod.OriginalDefinition: var method } call when Among(method, _factories) && method switch {
                { IsStatic: false, ContainingType.TypeArguments: [.., var value] } => value,
                { Parameters: [{ RefKind: RefKind.Ref, Type: INamedTypeSymbol { IsGenericType: true, TypeArguments: [.., var value] } }, ..] } => value,
                { Parameters: [{ RefKind: RefKind.Ref, Type: var value }, ..] } => value,
                _ => null,
            } is var held =>
                [.. call.Arguments.Where(argument => argument.Parameter?.OriginalDefinition is { RefKind: RefKind.None, Type: var type }
                    && (type.TypeKind is TypeKind.Delegate || SymbolEqualityComparer.Default.Equals(type, held)))],
            IObjectCreationOperation { Constructor: { } made } creation when Among(made, _lazy)
                && creation.Arguments.Any(argument => Same(argument.Parameter?.Type, _mode) && _publication is { ConstantValue: { } publication } && publication.Equals(argument.Value.ConstantValue.Value)) =>
                [.. creation.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)],
            _ => [],
        };
}
