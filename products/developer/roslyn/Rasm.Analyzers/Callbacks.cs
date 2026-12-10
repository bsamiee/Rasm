using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CapturedWriteAnalyzer() : RasmAnalyzer(s_rule) {

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM3104",
        "Callback value passed out through a captured write, return it in the result",
        "`{0}` passes a value out of a callback through a write outside its result",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Return callback values in the call's result instead of assigning captured locals or mutating captured collections and reading them afterward outside the callback that wrote them.",
        Link());

    private static readonly ImmutableArray<Type> s_collections = [
        typeof(List<>), typeof(Dictionary<,>), typeof(HashSet<>), typeof(SortedSet<>), typeof(SortedDictionary<,>), typeof(SortedList<,>), typeof(Queue<>), typeof(Stack<>), typeof(LinkedList<>),
        typeof(ICollection<>), typeof(IList<>), typeof(IDictionary<,>), typeof(ISet<>), typeof(IList), typeof(IDictionary),
        typeof(ImmutableArray<>.Builder), typeof(ImmutableList<>.Builder), typeof(ImmutableHashSet<>.Builder),
        typeof(ImmutableSortedSet<>.Builder), typeof(ImmutableDictionary<,>.Builder), typeof(ImmutableSortedDictionary<,>.Builder),
    ];

    protected override void Start(CompilationStartAnalysisContext start) {
        Compilation compilation = start.Compilation;
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<string> atoms = ["Atom", "AtomHashMap", "AtomSeq", "AtomQue", "Ref", "VersionHashMap"];
        ImmutableArray<INamedTypeSymbol> owners = [
            .. atoms.SelectMany(name => package.Root?.GetTypeMembers(name) ?? []),
            .. s_collections.Select(type => types.GetOrCreateTypeByMetadataName(type.FullName)).OfType<INamedTypeSymbol>(),
        ];
        ImmutableHashSet<ISymbol> mutations = [
            with(SymbolEqualityComparer.Default),
            .. owners.SelectMany(static owner => Members(owner,
                "Swap", "SwapIO", "SwapMaybe", "SwapMaybeIO", "SwapKey", "Add", "AddOrUpdate", "AddOrUpdateRange", "AddRange", "Append", "Clear",
                "FilterInPlace", "MapInPlace", "BindInPlace", "FindOrAdd", "FindOrMaybeAdd", "Insert", "InsertRange", "Push", "Pop",
                "Remove", "RemoveAll", "RemoveAt", "RemoveRange", "SetItem", "SetItems", "TryAdd", "TryAddRange", "TrySetItem", "TrySetItems",
                "Enqueue", "Dequeue", "DequeueUnsafe", "TryDequeue", "TryPop", "Update", "Commute",
                "Concat", "Intersperse", "Skip", "Take", "TakeWhile", "Except", "Intersect", "Subtract", "SymmetricExcept", "Union", "RemoveOlderThan", "RemoveDeletedItemsOlderThan",
                "UnionWith", "IntersectWith", "ExceptWith", "SymmetricExceptWith", "RemoveWhere", "Sort", "AddFirst", "AddLast", "AddBefore", "AddAfter", "RemoveFirst", "RemoveLast")),
            .. owners.SelectMany(static owner => Members(owner, "Reverse")).Where(static method => method.ReturnsVoid),
            .. owners.SelectMany(static owner => owner.GetMembers()).OfType<IPropertySymbol>().Where(static property => property is { SetMethod: not null } and ({ IsIndexer: true } or { Type: ITypeParameterSymbol })),
            .. Members(package.Prelude, "swap", "commute"),
        ];
        ImmutableArray<IMethodSymbol> suspended = [
            .. Members(package.IOModule, "lift", "liftAsync", "liftVAsync"),
            .. Members(package.Prelude, "atomic", "atomicIO", "snapshot", "serial"),
        ];
        ConcurrentDictionary<ISymbol, bool> mutating = new(SymbolEqualityComparer.Default);
        bool Mutates(ISymbol member) => mutating.GetOrAdd(member.OriginalDefinition, held => mutations.Contains(held)
            || held.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers())
                .Any(contract => mutations.Contains(contract.OriginalDefinition) && Same(held.ContainingType.FindImplementationForInterfaceMember(contract), held)));
        ConcurrentDictionary<ISymbol, int?> limits = new(SymbolEqualityComparer.Default);
        bool Combinator(IInvocationOperation call) => call.Arguments.Count(static argument => !argument.IsImplicit) <= limits.GetOrAdd(call.TargetMethod.OriginalDefinition, static method => method switch {
            _ when Among(method, Members(method.ContainingType, "Switch")) => int.MaxValue,
            _ when Among(method, Members(method.ContainingType, "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold", "Match")) => 2,
            _ => null,
        });
        start.RegisterOperationBlockAction(block => {
            CancellationToken token = block.CancellationToken;
            IEnumerable<IOperation> operations = block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf());
            if (!operations.Any(static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation)) return;
            ILookup<ISymbol?, IOperation> bodies = operations.ToLookup(static operation => Ancestor<IOperation>(operation, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
                IAnonymousFunctionOperation function => function.Symbol,
                ILocalFunctionOperation function => function.Symbol,
                _ => null,
            }, SymbolEqualityComparer.Default);
            SemanticModel model = block.OperationBlocks[0].SemanticModel!;
            ISymbol? Symbol(IOperation operation) => operation switch {
                { Syntax: IdentifierNameSyntax name } when name.FirstAncestorOrSelf<QueryExpressionSyntax>() is not null && model.GetSymbolInfo(name, token).Symbol is IRangeVariableSymbol range => range,
                IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation } field => field.Field,
                _ => Variable(operation),
            };
            ImmutableArray<(ISymbol? Symbol, IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> uses = [..
                ControlFlow.Trace(
                    new (ISymbol? Function, ImmutableArray<IInvocationOperation> Calls, ImmutableHashSet<ISymbol> Seen)[] { (null, [], [with(SymbolEqualityComparer.Default)]) },
                    step => (
                        from argument in bodies[step.Function].OfType<IArgumentOperation>().Reverse()
                        where argument.Parameter?.Type.TypeKind is TypeKind.Delegate || argument.Value.DescendantsAndSelf().Any(static held => held is IAnonymousFunctionOperation)
                        from calls in argument.Parent switch {
                            IInvocationOperation call when Combinator(call) => new[] { step.Calls.Add(call) },
                            IInvocationOperation call when Among(call.TargetMethod, suspended) => [step.Calls],
                            _ => [],
                        }
                        from target in flow.Targets(ControlFlow.At(argument.Value), token)
                        let function = target.OriginalDefinition
                        where bodies.Contains(function) && !step.Seen.Contains(function)
                        select ((ISymbol?)function, calls, step.Seen.Add(function)),
                        from operation in bodies[step.Function]
                        from use in operation switch {
                            IAnonymousFunctionOperation or ILocalFunctionOperation => [],
                            IVariableDeclaratorOperation { Initializer.Value: { } initializer } variable => new[] { (Symbol: (ISymbol?)variable.Symbol, Source: operation, Value: initializer) },
                            IInvocationOperation call when Mutates(call.TargetMethod) && Receiver(call) is { } receiver => [(null, call, Stripped(receiver))],
                            IArrayElementReferenceOperation element when Written(element) => [(null, element, Stripped(element.ArrayReference))],
                            IPropertyReferenceOperation { Instance: { } receiver } reference when Written(reference) && Mutates(reference.Property) => [(null, reference, Stripped(receiver))],
                            { Parent: { } writer } when Written(operation) && Symbol(operation) is { } symbol => [(symbol, writer, operation)],
                            _ when Symbol(operation) is { } symbol => [(symbol, operation, operation)],
                            _ => [],
                        }
                        select (use.Symbol, use.Source, use.Value, step.Calls)),
                    depthFirst: true, token)];
            ImmutableArray<(ISymbol? Symbol, IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> writes = [.. uses.Where(static use => !use.Calls.IsEmpty && use.Source != use.Value && use.Source is not IVariableDeclaratorOperation)];
            if (writes.IsEmpty) return;
            ConcurrentDictionary<(IOperation Value, ImmutableArray<IInvocationOperation> Calls), ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)>> origins = [];
            ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)> Origins(IOperation source, ImmutableArray<IInvocationOperation> calls) => origins.GetOrAdd((source, calls), _ => [..
                ControlFlow.Trace<ControlFlow.Value, (SyntaxTree Tree, TextSpan Span)>([ControlFlow.At(source)], current => {
                    IOperation value = Stripped(current.Operation);
                    ISymbol? symbol = Symbol(value);
                    ImmutableArray<Optional<ControlFlow.Value>> definitions = (value, symbol) switch {
                        (IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } conversion, _) => [current.With(conversion.Operand)],
                        (IConditionalAccessInstanceOperation conditional, _) when Ancestor<IConditionalAccessOperation>(conditional, access => access.Operation.Syntax == conditional.Syntax) is { Operation: var receiver } => [current.With(receiver)],
                        (_, IRangeVariableSymbol range) when range.DeclaringSyntaxReferences[0].GetSyntax(token) is LetClauseSyntax let && model.GetOperation(let.Expression, token) is { } aliased && Symbol(Stripped(aliased)) is not null => [ControlFlow.At(aliased)],
                        (ILocalReferenceOperation or IParameterReferenceOperation, not IRangeVariableSymbol) => flow.Values(current.With(value), calls, token),
                        (IFlowCaptureReferenceOperation, _) => [.. flow.Values(current.With(value), token).Where(static definition => definition.HasValue)],
                        _ => [default],
                    };
                    return (definitions.Where(static definition => definition.HasValue).Select(static definition => definition.Value),
                        definitions.Where(static definition => !definition.HasValue).SelectMany(_ => symbol?.DeclaringSyntaxReferences.Select(static declaration => (declaration.SyntaxTree, declaration.Span)) ?? [(value.Syntax.SyntaxTree, value.Syntax.Span)]));
                }, depthFirst: true, token)]);
            foreach (ISymbol symbol in
                from named in uses.GroupBy(static use => use.Symbol, SymbolEqualityComparer.Default)
                where (
                    from bound in named.Key switch {
                        IRangeVariableSymbol range when range.DeclaringSyntaxReferences[0].GetSyntax(token) is QueryClauseSyntax clause
                            && (clause switch { FromClauseSyntax drawn => drawn.Expression, LetClauseSyntax alias => alias.Expression, _ => null }) is { } expression && model.GetOperation(expression, token) is { } source
                            && clause.FirstAncestorOrSelf<QueryExpressionSyntax>() is { } query && named.First() is var first =>
                            [(source, first.Value, model.GetOperation(query, token)!, [.. first.Calls.TakeWhile(held => !query.Span.Contains(held.Syntax.Span))])],
                        _ =>
                            from use in named
                            from value in use.Source switch { IVariableDeclaratorOperation => new[] { use.Value }, ISimpleAssignmentOperation { Target: ILocalReferenceOperation } assigned => [assigned.Value], _ => [] }
                            select (Value: value, Origin: value, Within: value, use.Calls),
                    }
                    let captured = (
                        from write in writes
                        where bound.Calls.Length < write.Calls.Length && bound.Calls.SequenceEqual(write.Calls.Take(bound.Calls.Length)) && flow.Precedes(bound.Value, write.Calls[bound.Calls.Length], bound.Within, token)
                            && (write.Symbol is null ? Origins(bound.Origin, bound.Calls).Overlaps(Origins(write.Value, write.Calls)) : Same(write.Symbol, named.Key))
                        select write).ToImmutableArray()
                    where !captured.IsEmpty && (captured.Any(static write => write.Symbol is not null) || uses.Any(read =>
                        read.Source == read.Value && captured.All(write => write.Value != read.Value) && Origins(bound.Origin, bound.Calls).Overlaps(Origins(read.Value, read.Calls))
                        && captured.Any(write => flow.Precedes(write.Calls[bound.Calls.Length], read.Calls.ElementAtOrDefault(bound.Calls.Length) ?? read.Value, bound.Within, token))))
                    select bound).Any()
                select named.Key) block.ReportDiagnostic(Diagnostic.Create(s_rule, symbol.Locations[0], symbol.Name));
        });
    }
}
