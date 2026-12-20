using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ComparerContracts(CompilationStart host) {
    private readonly ConcurrentDictionary<IMethodSymbol, INamedTypeSymbol?> _overloadContracts = new(SymbolEqualityComparer.Default);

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

    internal IArgumentOperation? ComparerArgument(IEnumerable<IArgumentOperation> arguments)
        => arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter?.Type, _contracts) && !IsNullConstant(SkipConversions(argument.Value)));

    internal INamedTypeSymbol? OmittedContract(IMethodSymbol method, IEnumerable<IArgumentOperation> arguments)
        => arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter?.Type, _contracts)) switch {
            { Value: var comparer, Parameter.OriginalDefinition.Type: INamedTypeSymbol contract } => IsNullConstant(SkipConversions(comparer)) ? contract : null,
            _ => _overloadContracts.GetOrAdd(method.ReducedFrom?.OriginalDefinition ?? method.OriginalDefinition, definition => (
                from overload in GetMethods(definition.ContainingType, definition.Name)
                where overload.Arity == definition.Arity && overload.IsStatic == definition.IsStatic && overload.Parameters.Length == definition.Parameters.Length + 1
                let types = (overload.Arity is 0 ? overload : overload.Construct([.. definition.TypeParameters])).Parameters.Select(static parameter => parameter.Type).ToImmutableArray()
                where types.Where(type => !IsOneOf(type, _contracts)).SequenceEqual(definition.Parameters.Select(static parameter => parameter.Type), SymbolEqualityComparer.Default)
                from contract in types.OfType<INamedTypeSymbol>()
                where IsOneOf(contract, _contracts)
                select contract).FirstOrDefault()),
        };

    internal static ITypeSymbol? KeyType(IMethodSymbol method, INamedTypeSymbol contract)
        => contract.TypeArguments[0] switch {
            ITypeParameterSymbol { DeclaringMethod: not null, Ordinal: var ordinal } => method.TypeArguments[ordinal],
            ITypeParameterSymbol { DeclaringType: var owner, Ordinal: var ordinal }
                => ContainingSymbols(method.ContainingType).OfType<INamedTypeSymbol>().FirstOrDefault(type => IsSame(type, owner))?.TypeArguments[ordinal],
            var type => type,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueEqualityRule() : CompilationStartAnalyzer(Descriptors.ValueEquality) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new ComparedTypes(host))];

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

        private readonly ImmutableArray<ISymbol> _providers
            = host.Members("T:Microsoft.CodeAnalysis.IncrementalValueProvider`1", "T:Microsoft.CodeAnalysis.IncrementalValuesProvider`1");

        private readonly ImmutableArray<ISymbol> _withComparer = host.Members("O:Microsoft.CodeAnalysis.IncrementalValueProviderExtensions.WithComparer");

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.Binary, OperationKind.TupleBinary, OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.CollectionExpression];

        protected override IEnumerable<(ITypeSymbol Type, (Location Location, string Name)? Output)> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is IInvocationOperation { Type: INamedTypeSymbol { TypeArguments: [var output] } provider } call && IsOneOf(provider, _providers)
                ? ReturnsNewOutput(call.TargetMethod.OriginalDefinition) && !HasComparer(call) ? [(output, (NameLocation(call), provider.ToDisplayString(s_displayFormat)))] : []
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
                IInvocationOperation call => [KeyType(call.TargetMethod, call.Arguments)],
                IObjectCreationOperation { Constructor: { } constructor } creation => [KeyType(constructor, creation.Arguments)],
                ICollectionExpressionOperation { ConstructMethod: { } construct } collection
                    => [KeyType(construct, [.. collection.ConstructArguments.OfType<IArgumentOperation>()])],
                _ => [],
            };

        private static IEnumerable<ITypeSymbol?> NonNullTypes(params ImmutableArray<IOperation> operands)
            => operands.Any(static operand => IsNullConstant(SkipConversions(operand)))
                ? []
                : operands.Select(static operand => Iterate(operand, static value => value is IConversionOperation { OperatorMethod: null, Operand: var source } ? source : null).Last().Type);

        private ITypeSymbol? KeyType(IMethodSymbol method, ImmutableArray<IArgumentOperation> arguments)
            => _comparers.OmittedContract(method, arguments) is { } contract && IsSame(contract, _equalityComparer) ? ComparerContracts.KeyType(method, contract) : null;

        private bool ReturnsNewOutput(IMethodSymbol method)
            => method.ReturnType is INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol output] }
            && !method.Parameters.Any(parameter => IsOneOf(parameter.Type, _providers) && ContainsTypeParameter(parameter.Type, output));

        private bool HasComparer(IOperation provider)
            => ExplicitParent(provider) switch {
                IArgumentOperation { Parent: IInvocationOperation next } => IsOneOf(next.TargetMethod, _withComparer)
                    || (SymbolEqualityComparer.Default.Equals(next.Type, provider.Type) && HasComparer(next)),
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var local } } => References(provider, local).Any(HasComparer),
                _ => false,
            };

        // --- [MEMBERS]

        private IEnumerable<(ISymbol? Symbol, ITypeSymbol Type)> CollectionMembers(ITypeSymbol compared, CancellationToken token)
            => TraverseBreadthFirst<(ISymbol? Symbol, ITypeSymbol Type)>([(null, compared)], member => member.Type switch {
                _ when IsComparedByReference(member.Type) => [],
                INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(element => (member.Symbol, element.Type)),
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } => [(member.Symbol, underlying)],
                INamedTypeSymbol { IsRecord: true, OriginalDefinition: var definition } record when IsInSource(definition) => [
                    .. BaseTypesAndSelf(definition).Select(static type => type.OriginalDefinition).TakeWhile(HasSynthesizedEquals).SelectMany(static type => type.GetMembers())
                        .OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => (field.AssociatedSymbol ?? field, field.Type)),
                    .. from ancestor in BaseTypesAndSelf(record).TakeWhile(static type => HasSynthesizedEquals(type.OriginalDefinition)).OfType<INamedTypeSymbol>()
                       where !ancestor.TypeArguments.IsEmpty
                       let fields = ancestor.OriginalDefinition.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).ToImmutableArray()
                       from pair in ancestor.OriginalDefinition.TypeParameters.Zip(ancestor.TypeArguments, static (parameter, argument) => (Parameter: parameter, Argument: argument))
                       where fields.Any(field => ContainsTypeParameter(field.Type, pair.Parameter))
                       select (member.Symbol, pair.Argument),
                    .. (definition.IsClosed ? definition.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes : definition.GetTypeMembers().Where(nested => InheritsFrom(nested.BaseType, definition)))
                        .Select(derived => (member.Symbol, (ITypeSymbol)derived)),
                ],
                INamedTypeSymbol container when IsSame(container, _option)
                    || (container.AllInterfaces.Any(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T)
                        && container.AllInterfaces.Any(face => IsSame(face, _equatable) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], container)))
                    => container.TypeArguments.Select(argument => (member.Symbol, argument)),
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
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedComparerRule() : CompilationStartAnalyzer(Descriptors.DroppedComparer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ComparerContracts comparers = host.Table(static start => new ComparerContracts(start));
        ImmutableArray<ISymbol> pairKeys = host.Members("P:System.Collections.Generic.KeyValuePair`2.Key");
        INamedTypeSymbol? symbolType = host.Type("T:Microsoft.CodeAnalysis.ISymbol");
        static (IMethodSymbol Method, IEnumerable<IArgumentOperation> Arguments, IOperation Source)? CollectionBuild(IOperation operation)
            => operation switch {
                IObjectCreationOperation { Constructor: { } constructor, Arguments: var arguments }
                    when arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0) is { Value: var source } => (constructor, arguments, source),
                IInvocationOperation { TargetMethod: var method, Arguments: var arguments } call when Receiver(call) is { } source => (method, arguments, source),
                ICollectionExpressionOperation { ConstructMethod: { } construct } collection
                    when collection.Elements.OfType<ISpreadOperation>().ToImmutableArray() is [{ Operand: var source }]
                    => (construct, collection.ConstructArguments.OfType<IArgumentOperation>(), source),
                _ => null,
            };
        static INamedTypeSymbol? ComparerPropertyType(ITypeSymbol? collection, INamedTypeSymbol contract, ITypeSymbol key)
            => BaseTypesAndSelf(collection).SelectMany(static type => type.GetMembers()).OfType<IPropertySymbol>().Select(static property => property.Type).OfType<INamedTypeSymbol>()
                .FirstOrDefault(type => IsSame(type, contract) && SymbolEqualityComparer.Default.Equals(type.TypeArguments[0], key));
        bool HasComparerRule(ITypeSymbol key, IOperation operation)
            => operation is not ICollectionExpressionOperation
            && (key.SpecialType is SpecialType.System_String || IsSame(key, symbolType) || key.AllInterfaces.Any(face => IsSame(face, symbolType)));
        bool KeepsKey(IArgumentOperation selector)
            => Lambda(selector.Value) is { Symbol.Parameters: [var entry], Body: var body } && SingleOperation(body) is { } result
            && IsSame(Variable(SkipConversions(result is IPropertyReferenceOperation { Property: var property, Instance: { } pair } && IsOneOf(property, pairKeys) ? pair : result)), entry);
        bool KeepsElements(IInvocationOperation call, IOperation source)
            => !IsInSource(call.TargetMethod) && comparers.ComparerArgument(call.Arguments) is null && comparers.OmittedContract(call.TargetMethod, call.Arguments) is null
            && (SymbolEqualityComparer.Default.Equals(call.Type, SkipConversions(source).Type)
                || (call.TargetMethod.OriginalDefinition is {
                    ReturnType: INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol output] }, Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol input] } }, ..],
                } && SymbolEqualityComparer.Default.Equals(output, input)));
        IArgumentOperation? ComparerArgument(IOperation collection)
            => comparers.ComparerArgument(collection switch {
                IObjectCreationOperation creation => creation.Arguments,
                IInvocationOperation call => call.Arguments,
                ICollectionExpressionOperation expression => expression.ConstructArguments.OfType<IArgumentOperation>(),
                _ => [],
            });
        IOperation? ComparedInitializer(IMemberReferenceOperation read, CancellationToken cancellation)
            => read.Member is IFieldSymbol { IsReadOnly: true } or IPropertySymbol { SetMethod: null }
            && read.Member.ContainingType.Constructors.Where(constructor => constructor.IsStatic == read.Member.IsStatic)
                .SelectMany(static constructor => constructor.DeclaringSyntaxReferences).All(declaration => declaration.GetSyntax(cancellation) is TypeDeclarationSyntax)
            && read.Member.DeclaringSyntaxReferences is [var reference]
            && (reference.GetSyntax(cancellation) switch {
                VariableDeclaratorSyntax field => field.Initializer,
                PropertyDeclarationSyntax property => property.Initializer,
                _ => null,
            }) is { Value: var initializer } && host.Operation(initializer, cancellation) is { } value && ComparerArgument(SkipConversions(value)) is not null ? SkipConversions(value) : null;
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.Invocation, OperationKind.CollectionExpression], (operation, analysis) =>
                CollectionBuild(operation) is (var method, var arguments, var source) && comparers.OmittedContract(method, arguments) is { } contract
                && ComparerContracts.KeyType(method, contract) is { } key && !HasComparerRule(key, operation) && ComparerPropertyType(operation.Type, contract, key) is { } comparerType
                && arguments.Where(argument => argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var returned }
                    && SymbolEqualityComparer.Default.Equals(returned, contract.TypeArguments[0])).All(KeepsKey)
                && host.Flow(source, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(source, origin => origin switch {
                        IInvocationOperation call when Receiver(call) is { } receiver && KeepsElements(call, receiver) => receiver,
                        IMemberReferenceOperation read => ComparedInitializer(read, analysis.CancellationToken),
                        _ => null,
                    }).Where(origin => ComparerPropertyType(origin.Type, contract, key) is not null).Select(ComparerArgument).OfType<IArgumentOperation>()
                    .FirstOrDefault(comparer => SymbolEqualityComparer.Default.Equals(comparer.Parameter?.Type, comparerType) && !comparers.IsDefault(comparer.Value)) is { } dropped
                    ? [Diagnostic.Create(Descriptors.DroppedComparer, NameLocation(operation), DisplayName(method), source.Syntax, dropped.Value.Syntax)]
                    : []),
        ];
    }
}
