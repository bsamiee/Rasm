using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Generated {
    internal const string Hook = "ValidateFactoryArguments";
    private static readonly ImmutableArray<string> s_regular = ["Thinktecture.RegularUnionAttribute", "Thinktecture.UnionAttribute"];
    private readonly ConcurrentDictionary<ITypeSymbol, AttributeData?> _marks = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _keyed;
    private readonly INamedTypeSymbol? _valued;
    private readonly INamedTypeSymbol? _generatorMark;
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
        _generatorMark = types.Resolved(typeof(System.CodeDom.Compiler.GeneratedCodeAttribute));
        _regular = types.Present(s_regular);
        _enumerated = [.. new[] { types.GetOrCreateTypeByMetadataName("Thinktecture.SmartEnumAttribute"), _keyed }.OfType<INamedTypeSymbol>()];
        _kinds = [.. _regular, .. _enumerated, .. new[] { AdHoc, _valued }.OfType<INamedTypeSymbol>()];
    }

    internal INamedTypeSymbol? AdHoc { get; }

    internal static Generated For(Compilation compilation) => Known<Generated>.For(compilation, static types => new(types));

    internal AttributeData? ValueObject(ITypeSymbol type) => Mark(type) is { AttributeClass: var held } mark && _valued is not null && Derives(held, _valued) ? mark : null;

    internal IMethodSymbol? ValidationHook(ISymbol symbol)
        => symbol is IMethodSymbol { Name: Hook, IsStatic: true, Parameters: [{ RefKind: RefKind.Ref }, ..] } method
        && ValueObject(method.ContainingType) is not null
        && (!Sourced(method) || (method.PartialDefinitionPart is { } definition && definition.DeclaringSyntaxReferences.Any(declaration =>
            method.ContainingType.GetMembers().Any(member => Emitted(member)
                && member.DeclaringSyntaxReferences.Any(generated => generated.SyntaxTree == declaration.SyntaxTree)))))
        ? method : null;

    internal AttributeData? Closed(ITypeSymbol type) => Mark(type) is { AttributeClass: var held } mark && (_valued is null || !Derives(held, _valued)) ? mark : null;

    internal bool SmartEnum(ITypeSymbol type) => Among(Mark(type)?.AttributeClass, _enumerated);

    internal bool Emitted(ISymbol member)
        => Marked(member, _generatorMark)?.ConstructorArguments is [{ Value: "Thinktecture.Runtime.Extensions.SourceGenerator" }, _];

    internal bool RegularUnion(ITypeSymbol type) => Among(Mark(type)?.AttributeClass, _regular);

    internal ImmutableArray<ISymbol> Cases(INamedTypeSymbol owner)
        => Closed(owner) switch {
            null => [],
            { AttributeClass: { } union } when AdHoc is not null && Derives(union, AdHoc) => [.. owner.GetMembers().OfType<IPropertySymbol>()
                .Where(property => !property.IsStatic && property.Name.StartsWith("As", StringComparison.Ordinal) && Emitted(property)).Select(static property => property.Type)],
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
    private readonly INamedTypeSymbol? _mapper;
    private readonly INamedTypeSymbol? _user;
    private readonly INamedTypeSymbol? _named;
    private readonly INamedTypeSymbol? _factory;
    private readonly INamedTypeSymbol? _fromSource;
    private readonly AttributeData? _defaults;
    private readonly ImmutableArray<INamedTypeSymbol> _uses;
    private readonly ImmutableArray<INamedTypeSymbol> _imports;
    private readonly ConcurrentDictionary<IMethodSymbol, (bool Discovered, bool ReplacesMember)> _mappings = new(SymbolEqualityComparer.Default);

    private Mappers(WellKnownTypeProvider types) {
        _mapper = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperAttribute");
        _user = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.UserMappingAttribute");
        _named = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.NamedMappingAttribute");
        _factory = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.ObjectFactoryAttribute");
        _fromSource = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapPropertyFromSourceAttribute");
        _defaults = Marked(types.Compilation.Assembly, types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperDefaultsAttribute"));
        _imports = types.Present("Riok.Mapperly.Abstractions.UseMapperAttribute",
            "Riok.Mapperly.Abstractions.UseStaticMapperAttribute", "Riok.Mapperly.Abstractions.UseStaticMapperAttribute`1");
        Property = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapPropertyAttribute");
        _uses = [.. new[] { Property, _fromSource, types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapValueAttribute") }.OfType<INamedTypeSymbol>()];
        Ignore = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperIgnoreAttribute");
        IgnoreSource = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperIgnoreSourceAttribute");
        IgnoreTarget = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.MapperIgnoreTargetAttribute");
        Include = types.GetOrCreateTypeByMetadataName("Riok.Mapperly.Abstractions.IncludeMappingConfigurationAttribute");
    }

    internal bool Present => _mapper is not null;

    internal INamedTypeSymbol? Property { get; }

    internal INamedTypeSymbol? Ignore { get; }

    internal INamedTypeSymbol? IgnoreSource { get; }

    internal INamedTypeSymbol? IgnoreTarget { get; }

    internal INamedTypeSymbol? Include { get; }

    internal static Mappers For(Compilation compilation) => Known<Mappers>.For(compilation, static types => new(types));

    internal AttributeData? Mapper(ISymbol owner) => Marked(owner, _mapper);

    internal TypedConstant Preference(AttributeData mapper, string name)
        => Option(mapper, name) is { IsNull: false } option ? option : Option(_defaults, name);

    internal (bool Discovered, bool ReplacesMember) Mapping(IMethodSymbol method, AnalyzerConfigOptions options)
        => method is { MethodKind: MethodKind.Ordinary, ContainingType: { } owner } && Marked(owner, _mapper) is { } mapper
            ? _mappings.TryGetValue(method, out (bool Discovered, bool ReplacesMember) found)
                ? found
                : _mappings.GetOrAdd(method, held => Discover(held, owner, mapper, options))
            : default;

    private (bool Discovered, bool ReplacesMember) Discover(IMethodSymbol method, INamedTypeSymbol owner, AttributeData mapper, AnalyzerConfigOptions options)
        => (method, Marked(method, _user), Marked(method, _factory)) switch {
            (_, _, not null) => default,
            ( { IsPartialDefinition: true }, _, _) => (true, false),
            (_, var mark, _) when Option(mark, "Ignore").Value is not true
                && ((Preference(mapper, "AutoUserMappings").Value as bool?) ?? (!options.TryGetValue("build_property.MapperlyAutoUserMappings", out string? configured)
                    || !bool.TryParse(configured, out bool automatic) || automatic)) is var auto
                && (Marked(method, _named)?.ConstructorArguments is [{ Value: string named }] ? named : method.Name) is var name
                && (from candidate in owner.GetMembers().OfType<IMethodSymbol>()
                    where candidate.IsPartialDefinition
                    from data in candidate.GetAttributes()
                    where Among(data.AttributeClass, _uses) && data.NamedArguments.Any(argument =>
                        argument is { Key: "Use", Value.Value: string requested } && string.Equals(requested, name, StringComparison.Ordinal))
                    select (Mapping: candidate, Attribute: data)).ToImmutableArray() is var uses =>
                (mark is not null || !uses.IsEmpty || (auto && method is { ReturnsVoid: false, Parameters: [{ RefKind: RefKind.None }] }),
                    !uses.IsEmpty && (Option(mark, "Default").Value is false || (!auto && mark is null))
                    && DirectLeaf(owner, method, mapper, options, auto)
                    && uses.All(use => Same(use.Attribute.AttributeClass, _fromSource) && WholeSource(method, use.Mapping, use.Attribute))),
            _ => default,
        };

    private bool DirectLeaf(INamedTypeSymbol owner, IMethodSymbol projection, AttributeData mapper, AnalyzerConfigOptions options, bool auto)
        => !(Preference(mapper, "UseDeepCloning").Value as bool?
            ?? (options.TryGetValue("build_property.MapperlyUseDeepCloning", out string? cloning) && bool.TryParse(cloning, out bool enabled) && enabled))
        && !owner.GetAttributes().Concat(owner.ContainingAssembly.GetAttributes())
            .Concat(owner.GetMembers().SelectMany(static member => member.GetAttributes())).Any(attribute => Among(attribute.AttributeClass, _imports))
        && !owner.GetMembers().OfType<IMethodSymbol>().Any(candidate => candidate is {
            MethodKind: MethodKind.Ordinary, Parameters: [{ RefKind: RefKind.None, Type: var input }], ReturnType: var output,
        }
            && (candidate.IsGenericMethod || (SymbolEqualityComparer.Default.Equals(input, projection.ReturnType) && SymbolEqualityComparer.Default.Equals(output, projection.ReturnType)))
            && Marked(candidate, _user) is var mark
            && (candidate.IsPartialDefinition || auto || mark is not null)
            && Option(mark, "Ignore").Value is not true && Option(mark, "Default").Value is not false);

    private static bool WholeSource(IMethodSymbol implementation, IMethodSymbol mapping, AttributeData use)
        => implementation.Parameters is [{ Type: var accepts }]
        && mapping is { Parameters: [{ Type: var source }], ReturnType: INamedTypeSymbol target }
        && SymbolEqualityComparer.IncludeNullability.Equals(accepts, source)
        && use.ConstructorArguments is [{ Value: string name }]
        && target.GetMembers(name).Any(member => (member switch {
            IFieldSymbol field => field.Type,
            IPropertySymbol property => property.Type,
            _ => null,
        }) is { } type && SymbolEqualityComparer.IncludeNullability.Equals(type, implementation.ReturnType));

    private static TypedConstant Option(AttributeData? mark, string name)
        => mark?.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, name, StringComparison.Ordinal)).Value ?? default;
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
