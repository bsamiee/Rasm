using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class GeneratorSteps(CompilationStart host) {
    private readonly ImmutableArray<IMethodSymbol> _withComparer = GetMethods(host.Type(typeof(IncrementalValueProviderExtensions)), nameof(IncrementalValueProviderExtensions.WithComparer));

    private readonly ImmutableArray<IMethodSymbol> _trackingName = GetMethods(host.Type(typeof(IncrementalValueProviderExtensions)), nameof(IncrementalValueProviderExtensions.WithTrackingName));

    internal ImmutableArray<ISymbol> Projections { get; } = [
        .. GetMethods(host.Type(typeof(IncrementalValueProviderExtensions)), nameof(IncrementalValueProviderExtensions.Select), nameof(IncrementalValueProviderExtensions.SelectMany)),
        .. GetMethods(host.Type(typeof(SyntaxValueProvider)), nameof(SyntaxValueProvider.CreateSyntaxProvider), nameof(SyntaxValueProvider.ForAttributeWithMetadataName)),
    ];

    internal bool UsesDefault(IOperation value)
        => TraverseBreadthFirst([value], step => Usages(step).Select(Continuation).OfType<IOperation>())
            .SelectMany(static step => Usages(step)).Any(use => Continuation(use) is null
                && (ExplicitParent(use) is not IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation call } || !IsOneOf(call.TargetMethod, _withComparer)
                    || (Argument(call, 1) is { } comparer && host.Table(static start => new ComparerContracts(start)).IsDefault(comparer))));

    private IOperation? Continuation(IOperation use)
        => ExplicitParent(use) switch {
            IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation call } when IsOneOf(call.TargetMethod, _trackingName) => call,
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: RefKind.None } } => use,
            _ => null,
        };
}

internal sealed class ComparerContracts(CompilationStart host) {
    private readonly ConcurrentDictionary<IMethodSymbol, IParameterSymbol?> _comparers = new(SymbolEqualityComparer.Default);

    private readonly ImmutableArray<INamedTypeSymbol> _contracts
        = [.. new[] { host.Type(typeof(IEqualityComparer<>)), host.Type(typeof(IComparer<>)) }.OfType<INamedTypeSymbol>()];

    private readonly ImmutableArray<ISymbol> _defaults = host.Members(
        "P:System.Collections.Generic.EqualityComparer`1.Default", "P:System.Collections.Generic.Comparer`1.Default", "P:System.StringComparer.Ordinal");

    internal static ImmutableArray<IOperation> Operands(IInvocationOperation call)
        => (call.Instance, Argument(call, 0), Argument(call, 1)) switch {
            ( { } receiver, { } other, null) => [receiver, other],
            ( { Type.SpecialType: SpecialType.System_String } text, { } other, _) => [text, other],
            (_, { } left, { } right) => [left, right],
            _ => [],
        };

    internal bool IsDefault(IOperation comparer) => SkipConversions(comparer) is IMemberReferenceOperation { Member: var member } && IsOneOf(member, _defaults);

    internal static IEnumerable<IArgumentOperation> Arguments(IOperation operation)
        => operation is ICollectionExpressionOperation collection ? collection.ConstructArguments.OfType<IArgumentOperation>() : CallGraph.Arguments(operation);

    private bool IsComparer(IParameterSymbol parameter) => IsOneOf(parameter.OriginalDefinition.Type, _contracts);

    internal IParameterSymbol? Comparer(IMethodSymbol method)
        => _comparers.GetOrAdd(method, bound => bound.Parameters.FirstOrDefault(IsComparer) ?? (
            from overload in bound.Alternatives()
            where overload.Parameters.Length == bound.Parameters.Length + 1
            from parameter in overload.Parameters
            where IsComparer(parameter) && bound.HasParameters(overload.Parameters.RemoveAt(parameter.Ordinal), SymbolEqualityComparer.Default)
            select parameter).FirstOrDefault());

    internal IArgumentOperation? Supplied(IOperation operation)
        => Arguments(operation).FirstOrDefault(argument => argument.Parameter is { } parameter && IsComparer(parameter) && !IsNullConstant(SkipConversions(argument.Value)));

    internal IParameterSymbol? Omitted(IOperation operation)
        => (operation is ICollectionExpressionOperation collection ? collection.ConstructMethod : TargetSymbol(operation)) is IMethodSymbol method
        && Comparer(method) is { } comparer && Supplied(operation) is null ? comparer : null;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueEqualityRule() : CompilationStartAnalyzer(Descriptors.ValueEquality) {
    private sealed class ComparedTypes(CompilationStart host) : ScopeAnalyzer<(ITypeSymbol Type, (Location Location, string Name)? Output), CompilationAnalysisContext> {
        private readonly ComparerContracts _comparers = host.Table(static start => new ComparerContracts(start));

        private readonly INamedTypeSymbol? _immutableArray = host.Type(typeof(ImmutableArray<>));

        private readonly ImmutableArray<ISymbol> _equals = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. GetMethods(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
        ];

        private readonly INamedTypeSymbol? _equatable = host.Type(typeof(IEquatable<>));

        private readonly ImmutableArray<ISymbol> _defaultComparers = host.Members("P:System.Collections.Generic.EqualityComparer`1.Default");

        private readonly INamedTypeSymbol? _equalityComparer = host.Type(typeof(IEqualityComparer<>));

        private readonly INamedTypeSymbol? _option = host.Table(static start => new LanguageExtSymbols(start)).Option;

        private readonly ImmutableArray<ISymbol> _hashedCollections = host.Members("T:LanguageExt.HashMap`2", "T:LanguageExt.AtomHashMap`2", "T:LanguageExt.HashSet`1");

        private readonly GeneratorSteps _steps = host.Table(static start => new GeneratorSteps(start));

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.Binary, OperationKind.TupleBinary, OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.CollectionExpression];

        protected override IEnumerable<(ITypeSymbol Type, (Location Location, string Name)? Output)> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation { Type: INamedTypeSymbol { TypeArguments: [var output] } provider } call && IsOneOf(call.TargetMethod, _steps.Projections)
                ? _steps.UsesDefault(call) ? [(output, (NameLocation(call), provider.ToDisplayString(s_displayFormat)))] : []
                : OperandTypes(operation).OfType<INamedTypeSymbol>().Where(static type => type is { SpecialType: SpecialType.None, TypeKind: not TypeKind.Enum })
                    .Select(static type => ((ITypeSymbol)type, ((Location, string)?)null));

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<(ITypeSymbol Type, (Location Location, string Name)? Output)> facts, CompilationAnalysisContext end)
            => (from comparisons in facts.GroupBy(static fact => fact.Type, SymbolEqualityComparer.Default)
                from member in CollectionMembers(comparisons.First().Type, end.CancellationToken)
                from site in member.Symbol is { } symbol
                    ? symbol.Locations.Take(1).Select(location => (Location: location, Name: DisplayName(symbol)))
                    : comparisons.Select(static fact => fact.Output).OfType<(Location Location, string Name)>()
                where site.Location.IsInSource
                group (site.Name, member.Type) by site.Location)
                .Select(static members => Diagnostic.Create(
                    Descriptors.ValueEquality, members.Key, members.First().Name, members.First().Type.ToDisplayString(s_displayFormat)));

        // --- [COMPARISONS]

        private IEnumerable<ITypeSymbol?> OperandTypes(IOperation operation)
            => operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: not null } binary
                    => NonNullTypes(binary.LeftOperand, binary.RightOperand),
                ITupleBinaryOperation tuples => NonNullTypes(tuples.LeftOperand, tuples.RightOperand),
                IInvocationOperation { TargetMethod: var method } call
                    when (method.Name is nameof(Equals) || !method.ExplicitInterfaceImplementations.IsEmpty) && OverriddenOrImplementedMembers(method).Any(member => IsOneOf(member, _equals))
                    => NonNullTypes(ComparerContracts.Operands(call)),
                IInvocationOperation { Instance: IPropertyReferenceOperation { Property: var property }, Arguments: var arguments } when IsOneOf(property, _defaultComparers)
                    => NonNullTypes([.. arguments.Select(static argument => argument.Value)]),
                IInvocationOperation { Instance.Type: INamedTypeSymbol { TypeArguments: [var key, ..] } collection } when IsOneOf(collection, _hashedCollections) => [key],
                IInvocationOperation or IObjectCreationOperation or ICollectionExpressionOperation
                    when _comparers.Omitted(operation) is { Type: INamedTypeSymbol { TypeArguments: [var key] } contract } && IsSame(contract, _equalityComparer) => [key],
                _ => [],
            };

        private static IEnumerable<ITypeSymbol?> NonNullTypes(params ImmutableArray<IOperation> operands)
            => operands.Any(static operand => IsNullConstant(SkipConversions(operand)))
                ? []
                : operands.Select(static operand => Iterate(operand, static value => value is IConversionOperation { OperatorMethod: null, Operand: var source } ? source : null).Last().Type);

        // --- [MEMBERS]

        private IEnumerable<TypeComponent> CollectionMembers(ITypeSymbol compared, CancellationToken token)
            => TypeComponent.From([compared], member => member.Type switch {
                _ when IsComparedByReference(member.Type) => [],
                INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(element => member with { Type = element.Type }),
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } => [member with { Type = underlying }],
                INamedTypeSymbol { IsRecord: true } record when IsInSource(record) => [
                    .. BaseTypesAndSelf(record).TakeWhile(HasSynthesizedEquals).SelectMany(TypeComponent.Fields),
                    .. TypeComponent.Variants(record, member.Symbol, token),
                ],
                INamedTypeSymbol container when IsSame(container, _option)
                    || (container.AllInterfaces.Any(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T)
                        && container.AllInterfaces.Any(face => IsSame(face, _equatable) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], container)))
                    => container.TypeArguments.Select(argument => member with { Type = argument }),
                _ => [],
            }).Where(member => IsComparedByReference(member.Type));

        private bool IsComparedByReference(ITypeSymbol type)
            => type is IArrayTypeSymbol
            || IsSame(type, _immutableArray)
            || (type is INamedTypeSymbol { TypeKind: TypeKind.Class } named
                && ContainingSymbols(named.ContainingNamespace).Any(static space
                    => space is INamespaceSymbol { Name: "Collections", ContainingNamespace: { Name: "System", ContainingNamespace.IsGlobalNamespace: true } })
                && named.AllInterfaces.Any(static contract => contract.SpecialType is SpecialType.System_Collections_IEnumerable)
                && !BaseTypesAndSelf(named).TakeWhile(static ancestor => ancestor.SpecialType is not SpecialType.System_Object)
                    .Any(static owner => owner.GetMembers(nameof(Equals)).OfType<IMethodSymbol>()
                        .Any(static method => method is { IsOverride: true, Parameters: [{ Type.SpecialType: SpecialType.System_Object }] })));

        private static bool HasSynthesizedEquals(ITypeSymbol type)
            => type.IsRecord && type.GetMembers(nameof(Equals)).OfType<IMethodSymbol>().Any(method
                => method is { IsImplicitlyDeclared: true, Parameters: [{ Type: var other }] } && SymbolEqualityComparer.Default.Equals(other, type));
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new ComparedTypes(host))];
}
