using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Collections.ObjectModel;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ComparerContracts(CompilationStart host) {
    private readonly ConcurrentDictionary<IMethodSymbol, INamedTypeSymbol?> _overloads = new(SymbolEqualityComparer.Default);

    private readonly ImmutableArray<INamedTypeSymbol> _contracts
        = [.. new[] { host.Type(typeof(IEqualityComparer<>)), host.Type(typeof(IComparer<>)) }.OfType<INamedTypeSymbol>()];

    private readonly ImmutableArray<ISymbol> _defaults = host.Members(
        "P:System.Collections.Generic.EqualityComparer`1.Default", "P:System.Collections.Generic.Comparer`1.Default", "P:System.StringComparer.Ordinal");

    internal IArgumentOperation? Supplied(IEnumerable<IArgumentOperation> arguments)
        => arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter?.Type, _contracts) && !IsNullConstant(SkipConversions(argument.Value)));

    internal bool Default(IOperation comparer) => SkipConversions(comparer) is IMemberReferenceOperation { Member: var member } && IsOneOf(member, _defaults);

    internal INamedTypeSymbol? Omitted(IMethodSymbol method, IEnumerable<IArgumentOperation> arguments)
        => arguments.FirstOrDefault(argument => IsOneOf(argument.Parameter?.Type, _contracts)) switch {
            { Value: var supplied, Parameter.OriginalDefinition.Type: INamedTypeSymbol stated } => IsNullConstant(SkipConversions(supplied)) ? stated : null,
            _ => _overloads.GetOrAdd(method.OriginalDefinition, Overload),
        };

    internal static ITypeSymbol? Key(IMethodSymbol method, INamedTypeSymbol contract)
        => contract.TypeArguments[0] switch {
            ITypeParameterSymbol { DeclaringMethod: not null, Ordinal: var ordinal } => method.TypeArguments[ordinal],
            ITypeParameterSymbol { DeclaringType: var owner, Ordinal: var ordinal } => IsSame(owner, method.ContainingType) ? method.ContainingType.TypeArguments[ordinal] : null,
            var stated => stated,
        };

    private INamedTypeSymbol? Overload(IMethodSymbol method)
        => method.ContainingType.GetMembers(method.Name).OfType<IMethodSymbol>()
            .Where(other => other.Arity == method.Arity && other.IsStatic == method.IsStatic && other.Parameters.Length == method.Parameters.Length + 1)
            .Select(other => other.Arity is 0 ? other : other.Construct([.. method.TypeParameters]))
            .Where(other => other.Parameters.Select(static parameter => parameter.Type).Where(type => !IsOneOf(type, _contracts))
                .SequenceEqual(method.Parameters.Select(static parameter => parameter.Type), SymbolEqualityComparer.Default))
            .SelectMany(static other => other.Parameters).Select(static parameter => parameter.Type).OfType<INamedTypeSymbol>()
            .FirstOrDefault(type => IsOneOf(type, _contracts));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueEqualityRule() : CompilationStartAnalyzer(Descriptors.ValueEquality) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) => [new AnalyzerAction.CompilationEnd(() => new Comparisons(new Equality(host)))];

    private sealed class Equality(CompilationStart host) {
        private static readonly ImmutableArray<Type> s_referenced = [
            typeof(ImmutableArray<>), typeof(ImmutableList<>), typeof(ImmutableHashSet<>), typeof(ImmutableSortedSet<>), typeof(ImmutableQueue<>), typeof(ImmutableStack<>),
            typeof(ImmutableDictionary<,>), typeof(ImmutableSortedDictionary<,>), typeof(ReadOnlyCollection<>), typeof(ReadOnlyDictionary<,>),
            typeof(List<>), typeof(Dictionary<,>), typeof(HashSet<>), typeof(SortedSet<>), typeof(SortedDictionary<,>), typeof(SortedList<,>), typeof(Queue<>), typeof(Stack<>),
        ];

        private readonly ComparerContracts _comparers = host.Table(static held => new ComparerContracts(held));

        private readonly ImmutableArray<ISymbol> _referenced = [
            .. s_referenced.Select(host.Type).OfType<ISymbol>(), .. host.Members("T:System.Collections.Frozen.FrozenSet`1", "T:System.Collections.Frozen.FrozenDictionary`2"),
        ];

        private readonly ImmutableArray<ISymbol> _equals = [
            .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(Equals)),
            .. GetMethods(host.Type(typeof(IEquatable<>)), nameof(IEquatable<>.Equals)),
        ];

        private readonly INamedTypeSymbol? _equatable = host.Type(typeof(IEquatable<>));

        private readonly ImmutableArray<ISymbol> _default = host.Members("P:System.Collections.Generic.EqualityComparer`1.Default");

        private readonly INamedTypeSymbol? _comparer = host.Type(typeof(IEqualityComparer<>));

        private readonly INamedTypeSymbol? _option = host.Table(static held => new LanguageExtSymbols(held)).Option;

        private readonly ImmutableArray<ISymbol> _keyed = host.Members("T:LanguageExt.HashMap`2", "T:LanguageExt.AtomHashMap`2", "T:LanguageExt.HashSet`1");

        private readonly ImmutableArray<ISymbol> _providers
            = host.Members("T:Microsoft.CodeAnalysis.IncrementalValueProvider`1", "T:Microsoft.CodeAnalysis.IncrementalValuesProvider`1");

        private readonly ImmutableArray<ISymbol> _configured = host.Members("O:Microsoft.CodeAnalysis.IncrementalValueProviderExtensions.WithComparer");

        // --- [COMPARISONS]

        internal IEnumerable<(ITypeSymbol? Type, IOperation? Output)> Compared(IOperation found)
            => found switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: not null } binary
                    => Values(binary.LeftOperand, binary.RightOperand),
                ITupleBinaryOperation tuples => Values(tuples.LeftOperand, tuples.RightOperand),
                IInvocationOperation { TargetMethod: var method } call when OverriddenOrImplementedMembers(method).Any(member => IsOneOf(member, _equals))
                    => Values([.. call.Arguments.Select(static argument => argument.Value), .. call.Instance is { } held ? [held] : ImmutableArray<IOperation>.Empty]),
                IInvocationOperation { Instance: IPropertyReferenceOperation { Property: var shared }, Arguments: var given } when IsOneOf(shared, _default)
                    => Values([.. given.Select(static argument => argument.Value)]),
                IInvocationOperation { Type: INamedTypeSymbol { TypeArguments: [var cached] } provided } call
                    when IsOneOf(provided, _providers) && Makes(call.TargetMethod.OriginalDefinition) && !Configured(call) => [(cached, call)],
                IInvocationOperation { Instance.Type: INamedTypeSymbol { TypeArguments: [var key, ..] } map } when IsOneOf(map, _keyed) => [(key, null)],
                IInvocationOperation call => [(Key(call.TargetMethod, call.Arguments), null)],
                IObjectCreationOperation { Constructor: { } constructor } creation => [(Key(constructor, creation.Arguments), null)],
                ICollectionExpressionOperation { ConstructMethod: { MethodKind: MethodKind.Constructor } constructor } collection
                    => [(Key(constructor, [.. collection.ConstructArguments.OfType<IArgumentOperation>()]), null)],
                _ => [],
            };

        private static IEnumerable<(ITypeSymbol? Type, IOperation? Output)> Values(params ImmutableArray<IOperation> operands)
            => operands.Any(static operand => IsNullConstant(SkipConversions(operand))) ? [] : operands.Select(static operand => (Uncast(operand).Type, (IOperation?)null));

        private static IOperation Uncast(IOperation value) => value is IConversionOperation { OperatorMethod: null, Operand: var operand } ? Uncast(operand) : value;

        private ITypeSymbol? Key(IMethodSymbol method, ImmutableArray<IArgumentOperation> arguments)
            => _comparers.Omitted(method, arguments) is { } contract && IsSame(contract, _comparer) ? ComparerContracts.Key(method, contract) : null;

        private bool Makes(IMethodSymbol method)
            => method.ReturnType is INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol made] }
            && !method.Parameters.Any(parameter => IsOneOf(parameter.Type, _providers) && ContainsTypeParameter(parameter.Type, made));

        private bool Configured(IOperation provider)
            => ExplicitParent(provider) switch {
                IArgumentOperation { Parent: IInvocationOperation next } => IsOneOf(next.TargetMethod, _configured)
                    || (SymbolEqualityComparer.Default.Equals(next.Type, provider.Type) && Configured(next)),
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: var held } } => References(provider, held).Any(Configured),
                _ => false,
            };

        // --- [MEMBERS]

        internal IEnumerable<(ISymbol? Member, ITypeSymbol Type)> Referenced(ITypeSymbol compared, CancellationToken token)
            => TraverseBreadthFirst<(ISymbol? Member, ITypeSymbol Type)>([(null, compared)], row => ByReference(row.Type) ? [] : row.Type switch {
                INamedTypeSymbol { IsTupleType: true } tuple => tuple.TupleElements.Select(element => (row.Member, element.Type)),
                INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var held] } => [(row.Member, held)],
                INamedTypeSymbol { IsRecord: true, OriginalDefinition: var made } when IsInSource(made) => [
                    .. BaseTypesAndSelf(made).Select(static owner => owner.OriginalDefinition).TakeWhile(Synthesized).SelectMany(static owner => owner.GetMembers())
                        .OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => (field.AssociatedSymbol ?? field, field.Type)),
                    .. (made.IsClosed ? made.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes : made.GetTypeMembers().Where(nested => InheritsFrom(nested.BaseType, made)))
                        .Select(derived => (row.Member, (ITypeSymbol)derived)),
                ],
                INamedTypeSymbol held when IsSame(held, _option) || Structural(held)
                    => held.TypeArguments.Where(static argument => argument.IsRecord).Select(argument => (row.Member, argument)),
                _ => [],
            }).Where(row => ByReference(row.Type));

        private bool ByReference(ITypeSymbol type) => type is IArrayTypeSymbol || IsOneOf(type, _referenced);

        private static bool Synthesized(ITypeSymbol type)
            => type.IsRecord && type.GetMembers(nameof(Equals)).OfType<IMethodSymbol>().Any(member
                => member is { IsImplicitlyDeclared: true, Parameters: [{ Type: var other }] } && SymbolEqualityComparer.Default.Equals(other, type));

        private bool Structural(INamedTypeSymbol type)
            => type.AllInterfaces.Any(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T)
            && type.AllInterfaces.Any(face => IsSame(face, _equatable) && SymbolEqualityComparer.Default.Equals(face.TypeArguments[0], type));
    }

    private sealed class Comparisons(Equality known) : CompilationAnalyzer {
        private readonly ConcurrentDictionary<ITypeSymbol, byte> _compared = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentQueue<(ITypeSymbol Type, Location Site, string Name)> _outputs = new();

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.Binary, OperationKind.TupleBinary, OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.CollectionExpression];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            foreach ((ITypeSymbol? type, IOperation? output) in known.Compared(found))
                if (type is not null && output is { Type: { } provided })
                    _outputs.Enqueue((type, NameLocation(output), provided.ToDisplayString(s_displayFormat)));
                else if (type is INamedTypeSymbol { SpecialType: SpecialType.None, TypeKind: not TypeKind.Enum })
                    _compared.TryAdd(type, 0);
        }

        internal override void End(CompilationAnalysisContext end) {
            foreach ((Location site, string name, ITypeSymbol held) in _compared.Keys.Select(static type => (Type: type, Site: (Location?)null, Name: ""))
                .Concat(_outputs.Select(static row => (row.Type, Site: (Location?)row.Site, row.Name)))
                .SelectMany(row => known.Referenced(row.Type, end.CancellationToken).Select(held => held.Member is { } member
                    ? (Site: member.Locations.FirstOrDefault(), Name: DisplayName(member), held.Type)
                    : (row.Site, row.Name, held.Type)))
                .Where(static row => row.Site is { IsInSource: true }).GroupBy(static row => row.Site!).Select(static rows => (rows.Key, rows.First().Name, rows.First().Type)))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.ValueEquality, site, name, held.ToDisplayString(s_displayFormat)));
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DroppedComparerRule() : CompilationStartAnalyzer(Descriptors.DroppedComparer) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ComparerContracts comparers = host.Table(static held => new ComparerContracts(held));
        ImmutableArray<ISymbol> keys = host.Members("P:System.Collections.Generic.KeyValuePair`2.Key");
        INamedTypeSymbol? symbol = host.Type("T:Microsoft.CodeAnalysis.ISymbol");
        static (IMethodSymbol Method, IEnumerable<IArgumentOperation> Arguments, IOperation Source)? Rebuilt(IOperation found)
            => found switch {
                IObjectCreationOperation { Constructor: { } constructor, Arguments: [{ Value: var source }, ..] arguments } => (constructor, arguments, source),
                IInvocationOperation { TargetMethod: var method, Arguments: var arguments } call when Receiver(call) is { } source => (method, arguments, source),
                ICollectionExpressionOperation { ConstructMethod: { MethodKind: MethodKind.Constructor } constructor, Elements: [ISpreadOperation { Operand: var source }] } built
                    => (constructor, built.ConstructArguments.OfType<IArgumentOperation>(), source),
                _ => null,
            };
        static INamedTypeSymbol? Retained(ITypeSymbol? built, INamedTypeSymbol contract, ITypeSymbol key)
            => BaseTypesAndSelf(built).SelectMany(static owner => owner.GetMembers()).OfType<IPropertySymbol>().Select(static property => property.Type).OfType<INamedTypeSymbol>()
                .FirstOrDefault(type => IsSame(type, contract) && SymbolEqualityComparer.Default.Equals(type.TypeArguments[0], key));
        bool Covered(ITypeSymbol key, IOperation found)
            => (key.SpecialType is SpecialType.System_String && found is not ICollectionExpressionOperation) || IsSame(key, symbol) || key.AllInterfaces.Any(face => IsSame(face, symbol));
        bool KeepsKey(IArgumentOperation argument)
            => Lambda(argument.Value) is { Symbol.Parameters: [var entry], Body: var body } && SingleOperation(body) is { } returned
            && IsSame(Variable(SkipConversions(returned is IPropertyReferenceOperation { Property: var property, Instance: { } pair } && IsOneOf(property, keys) ? pair : returned)), entry);
        bool PassesElements(IInvocationOperation call, IOperation source)
            => !IsInSource(call.TargetMethod) && comparers.Supplied(call.Arguments) is null && comparers.Omitted(call.TargetMethod, call.Arguments) is null
            && (SymbolEqualityComparer.Default.Equals(call.Type, SkipConversions(source).Type)
                || (call.TargetMethod.OriginalDefinition is {
                    ReturnType: INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol made] }, Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [ITypeParameterSymbol read] } }, ..],
                } && SymbolEqualityComparer.Default.Equals(made, read)));
        IArgumentOperation? Comparer(IOperation built)
            => comparers.Supplied(built switch {
                IObjectCreationOperation creation => creation.Arguments,
                IInvocationOperation call => call.Arguments,
                ICollectionExpressionOperation collection => collection.ConstructArguments.OfType<IArgumentOperation>(),
                _ => [],
            });
        IOperation? Initial(IMemberReferenceOperation read, CancellationToken cancellation)
            => read.Member is IFieldSymbol { IsReadOnly: true } or IPropertySymbol { SetMethod: null }
            && read.Member.ContainingType.Constructors.Where(constructor => constructor.IsStatic == read.Member.IsStatic)
                .SelectMany(static constructor => constructor.DeclaringSyntaxReferences).All(declared => declared.GetSyntax(cancellation) is TypeDeclarationSyntax)
            && read.Member.DeclaringSyntaxReferences is [var reference]
            && (reference.GetSyntax(cancellation) switch {
                VariableDeclaratorSyntax field => field.Initializer,
                PropertyDeclarationSyntax property => property.Initializer,
                _ => null,
            }) is { Value: var written } && host.Operation(written, cancellation) is { } value && Comparer(SkipConversions(value)) is not null ? SkipConversions(value) : null;
        return [
            new AnalyzerAction.Operation([OperationKind.ObjectCreation, OperationKind.Invocation, OperationKind.CollectionExpression], (found, analysis) => {
                if (Rebuilt(found) is (var method, var arguments, var source) && comparers.Omitted(method, arguments) is { } contract
                    && ComparerContracts.Key(method, contract) is { } key && !Covered(key, found) && Retained(found.Type, contract, key) is { } retained
                    && arguments.Where(argument => argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var made }
                        && SymbolEqualityComparer.Default.Equals(made, contract.TypeArguments[0])).All(KeepsKey)
                    && host.Flow(source, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(source, origin => origin switch {
                            IInvocationOperation call when Receiver(call) is { } passed && PassesElements(call, passed) => passed,
                            IMemberReferenceOperation read => Initial(read, analysis.CancellationToken),
                            _ => null,
                        }).Where(origin => Retained(origin.Type, contract, key) is not null).Select(Comparer).OfType<IArgumentOperation>()
                        .FirstOrDefault(given => SymbolEqualityComparer.Default.Equals(given.Parameter?.Type, retained) && !comparers.Default(given.Value)) is { } dropped)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DroppedComparer, NameLocation(found), DisplayName(method), source.Syntax, dropped.Value.Syntax));
            }),
        ];
    }
}
