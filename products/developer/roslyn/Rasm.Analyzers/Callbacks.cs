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
public sealed class CapturedWriteAnalyzer : DiagnosticAnalyzer {

    private static readonly DiagnosticDescriptor s_rule = new(
        "RASM3104",
        "Callback value passed out through a captured write, return it in the result",
        "`{0}` passes a value out of a callback through a write outside its result",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Return callback values in the call's result instead of assigning captured locals or mutating captured collections and reading them afterward outside the callback that wrote them.",
        Link());

    private static readonly ImmutableArray<string> s_atoms = ["Atom", "AtomHashMap", "AtomSeq", "AtomQue", "Ref", "VersionHashMap"];

    private static readonly ImmutableArray<string> s_collections = [
        "System.Collections.Generic.List`1", "System.Collections.Generic.Dictionary`2", "System.Collections.Generic.HashSet`1", "System.Collections.Generic.SortedSet`1",
        "System.Collections.Generic.SortedDictionary`2", "System.Collections.Generic.SortedList`2", "System.Collections.Generic.Queue`1", "System.Collections.Generic.Stack`1",
        "System.Collections.Generic.LinkedList`1", "System.Collections.Generic.ICollection`1", "System.Collections.Generic.IList`1", "System.Collections.Generic.IDictionary`2",
        "System.Collections.Generic.ISet`1", "System.Collections.IList", "System.Collections.IDictionary",
        "System.Collections.Immutable.ImmutableArray`1+Builder", "System.Collections.Immutable.ImmutableList`1+Builder", "System.Collections.Immutable.ImmutableHashSet`1+Builder",
        "System.Collections.Immutable.ImmutableSortedSet`1+Builder", "System.Collections.Immutable.ImmutableDictionary`2+Builder", "System.Collections.Immutable.ImmutableSortedDictionary`2+Builder",
    ];

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [s_rule];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(Start);
    }

    private static void Start(CompilationStartAnalysisContext context) {
        Compilation compilation = context.Compilation;
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<INamedTypeSymbol> atoms = [.. s_atoms.SelectMany(name => package.Root?.GetTypeMembers(name) ?? [])];
        ImmutableArray<INamedTypeSymbol> collections = [.. s_collections.Select(types.GetOrCreateTypeByMetadataName).OfType<INamedTypeSymbol>()];
        ImmutableHashSet<ISymbol> mutations = ImmutableHashSet.CreateRange<ISymbol>(SymbolEqualityComparer.Default, [
            .. atoms.Concat(collections).SelectMany(static owner => Members(owner,
                "Swap", "SwapIO", "SwapMaybe", "SwapMaybeIO", "SwapKey", "Add", "AddOrUpdate", "AddOrUpdateRange", "AddRange", "Append", "Clear",
                "FilterInPlace", "MapInPlace", "BindInPlace", "FindOrAdd", "FindOrMaybeAdd", "Insert", "InsertRange", "Push", "Pop",
                "Remove", "RemoveAll", "RemoveAt", "RemoveRange", "SetItem", "SetItems", "TryAdd", "TryAddRange", "TrySetItem", "TrySetItems",
                "Enqueue", "Dequeue", "DequeueUnsafe", "TryDequeue", "TryPop", "Update", "Commute",
                "Concat", "Intersperse", "Skip", "Take", "TakeWhile", "Except", "Intersect", "Subtract", "SymmetricExcept", "Union", "RemoveOlderThan", "RemoveDeletedItemsOlderThan",
                "UnionWith", "IntersectWith", "ExceptWith", "SymmetricExceptWith", "RemoveWhere", "Sort", "AddFirst", "AddLast", "AddBefore", "AddAfter", "RemoveFirst", "RemoveLast")),
            .. collections.SelectMany(static owner => Members(owner, "Reverse")).Where(static method => method.ReturnsVoid),
            .. Members(package.Prelude, "swap", "commute"),
            .. collections.SelectMany(static owner => owner.GetMembers()).OfType<IPropertySymbol>().Where(static property => property is { IsIndexer: true, SetMethod: not null }),
            .. atoms.SelectMany(static owner => owner.GetMembers()).OfType<IPropertySymbol>().Where(property => property.SetMethod is not null && !Same(property.Type, package.IO)),
        ]);
        ImmutableHashSet<IMethodSymbol> suspended = ImmutableHashSet.CreateRange<IMethodSymbol>(SymbolEqualityComparer.Default, [
            .. Members(package.IOModule, "lift", "liftAsync", "liftVAsync"),
            .. Members(package.Prelude, "atomic", "atomicIO", "snapshot", "serial"),
        ]);
        static IMethodSymbol Definition(IMethodSymbol method) => (method.ReducedFrom ?? method).OriginalDefinition;
        ConcurrentDictionary<ISymbol, bool> mutating = new(SymbolEqualityComparer.Default);
        bool Mutates(ISymbol member) => mutating.GetOrAdd(member is IMethodSymbol method ? Definition(method) : member.OriginalDefinition, held => mutations.Contains(held)
            || held.ContainingType.AllInterfaces.SelectMany(static face => face.GetMembers())
                .Any(contract => mutations.Contains(contract.OriginalDefinition) && Same(held.ContainingType.FindImplementationForInterfaceMember(contract), held)));
        ConcurrentDictionary<INamedTypeSymbol, (ImmutableHashSet<IMethodSymbol> Calls, ImmutableHashSet<IMethodSymbol> Switches)> combinators = new(SymbolEqualityComparer.Default);
        bool Combinator(IInvocationOperation call) {
            (ImmutableHashSet<IMethodSymbol> calls, ImmutableHashSet<IMethodSymbol> switches) = combinators.GetOrAdd(call.TargetMethod.ContainingType.OriginalDefinition, static owner => (
                Members(owner, "Iter", "IfSome", "IfSucc", "IfFail", "IfNone", "Do", "ForEach", "Traverse", "TraverseM", "Map", "Select", "Bind", "SelectMany", "Filter", "Where", "Choose", "Fold", "Match").ToImmutableHashSet<IMethodSymbol>(SymbolEqualityComparer.Default),
                Members(owner, "Switch").ToImmutableHashSet<IMethodSymbol>(SymbolEqualityComparer.Default)));
            IMethodSymbol method = Definition(call.TargetMethod);
            return switches.Contains(method) || (calls.Contains(method) && !call.Arguments.Where(static argument => !argument.IsImplicit).Skip(2).Any());
        }
        context.RegisterOperationBlockAction(block => {
            if (block.OwningSymbol is IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction }) return;
            CancellationToken token = block.CancellationToken;
            ImmutableArray<IOperation> nodes = [.. block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())
                .Where(static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation)];
            if (nodes.IsEmpty) return;
            Dictionary<ISymbol, IBlockOperation> functions = nodes.OfType<IAnonymousFunctionOperation>().Select(static function => (function.Symbol, function.Body))
                .Concat(nodes.OfType<ILocalFunctionOperation>().Where(static function => function.Body is not null).Select(static function => (function.Symbol, Body: function.Body!)))
                .ToDictionary<(IMethodSymbol Symbol, IBlockOperation Body), ISymbol, IBlockOperation>(static function => function.Symbol.OriginalDefinition, static function => function.Body, SymbolEqualityComparer.Default);
            SemanticModel model = block.OperationBlocks[0].SemanticModel!;
            HashSet<IRangeVariableSymbol> ranges = [with(SymbolEqualityComparer.Default)];
            Dictionary<IRangeVariableSymbol, IOperation> aliases = [with(SymbolEqualityComparer.Default)];
            List<(ISymbol Symbol, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> bindings = [];
            List<(IOperation Value, ImmutableArray<IInvocationOperation> Calls)> reads = [];
            List<(IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> writes = [];
            ISymbol? Symbol(IOperation operation) => operation switch {
                { Syntax: IdentifierNameSyntax name } when name.FirstAncestorOrSelf<QueryExpressionSyntax>() is not null && model.GetSymbolInfo(name, token).Symbol is IRangeVariableSymbol range => range,
                IFieldReferenceOperation { Field.IsReadOnly: true, Instance: null or IInstanceReferenceOperation } field => field.Field,
                _ => Variable(operation),
            };
            IOperation? Mutated(IOperation operation) => operation switch {
                IInvocationOperation call when Mutates(call.TargetMethod) => Receiver(call),
                IArrayElementReferenceOperation element when Written(element) => element.ArrayReference,
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property } reference when Written(reference) && Mutates(property) => receiver,
                _ => null,
            };
            Stack<(IOperation Value, ImmutableArray<IInvocationOperation> Calls, ImmutableHashSet<IMethodSymbol> Seen)> pending = new(
                block.OperationBlocks.Select(static root => (root, ImmutableArray<IInvocationOperation>.Empty, ImmutableHashSet.Create<IMethodSymbol>(SymbolEqualityComparer.Default))));
            while (pending.Count is not 0) {
                token.ThrowIfCancellationRequested();
                (IOperation value, ImmutableArray<IInvocationOperation> calls, ImmutableHashSet<IMethodSymbol> seen) = pending.Pop();
                if (value is IAnonymousFunctionOperation or ILocalFunctionOperation) continue;
                IArgumentOperation? delegated = value is IArgumentOperation { Parameter.Type: { } parameter, Parent: IInvocationOperation call } argument
                    && (parameter.TypeKind is TypeKind.Delegate || argument.Value.DescendantsAndSelf().Any(static held => held is IAnonymousFunctionOperation))
                    && (Combinator(call) || suspended.Contains(Definition(call.TargetMethod))) ? argument : null;
                ImmutableArray<IInvocationOperation> nested = delegated is { Parent: IInvocationOperation receiving } && Combinator(receiving) ? calls.Add(receiving) : calls;
                foreach ((IMethodSymbol target, IBlockOperation body) in
                    from target in (delegated is null ? [] : flow.Targets(ControlFlow.At(delegated.Value), token)).OfType<IMethodSymbol>()
                    let member = target.OriginalDefinition
                    where !seen.Contains(member)
                    let body = functions.TryGetValue(member, out IBlockOperation? found) ? found : null
                    where body is not null
                    select (member, body)) pending.Push((body, nested, seen.Add(target)));
                if (value is IVariableDeclaratorOperation { Initializer.Value: { } initializer } variable) bindings.Add((variable.Symbol, initializer, calls));
                if (value is ISimpleAssignmentOperation { Target: ILocalReferenceOperation local } assigned) bindings.Add((local.Local, assigned.Value, calls));
                ISymbol? symbol = Symbol(value);
                if (symbol is not null && Written(value)) writes.Add((value.Parent!, value, calls));
                else if (symbol is not null) reads.Add((value, calls));
                if (Mutated(value) is { } receiver) writes.Add((value, Stripped(receiver), calls));
                foreach (IOperation child in value.ChildOperations.Reverse()) pending.Push((child, calls, seen));
                if (!(symbol is IRangeVariableSymbol range && ranges.Add(range) && range.DeclaringSyntaxReferences.FirstOrDefault()?.GetSyntax(token) is { } declaration
                    && (declaration switch { FromClauseSyntax from => from.Expression, LetClauseSyntax let => let.Expression, _ => null }) is { } expression
                    && model.GetOperation(expression, token) is { } source)) continue;
                if (declaration is LetClauseSyntax && Symbol(Stripped(source)) is not null) aliases.Add(range, source);
                QueryExpressionSyntax query = declaration.FirstAncestorOrSelf<QueryExpressionSyntax>()!;
                bindings.Add((range, source, [.. calls.TakeWhile(held => !query.Span.Contains(held.Syntax.Span))]));
            }
            if (writes.TrueForAll(static write => write.Calls.IsEmpty)) return;
            ConcurrentDictionary<(IOperation Value, ImmutableArray<IInvocationOperation> Calls), ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)>> origins = [];
            ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)> Origins(IOperation source, ImmutableArray<IInvocationOperation> calls) => origins.GetOrAdd((source, calls), _ => [..
                ControlFlow.Trace<ControlFlow.Value, (SyntaxTree Tree, TextSpan Span)>([ControlFlow.At(source)], current => Stripped(current.Operation) switch {
                    var value => (value, Symbol(value)) switch {
                        (IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } conversion, _) => ([current.With(conversion.Operand)], []),
                        (IConditionalAccessInstanceOperation conditional, _) when Ancestor<IConditionalAccessOperation>(conditional, access => access.Operation.Syntax == conditional.Syntax) is { Operation: var receiver } =>
                            ([current.With(receiver)], []),
                        (_, IFieldSymbol field) => ([], field.DeclaringSyntaxReferences.Select(static declaration => (declaration.SyntaxTree, declaration.Span))),
                        (_, IRangeVariableSymbol range) when aliases.TryGetValue(range, out IOperation? aliased) => ([ControlFlow.At(aliased)], []),
                        (_, IRangeVariableSymbol range) => ([], range.DeclaringSyntaxReferences.Select(static declaration => (declaration.SyntaxTree, declaration.Span))),
                        (ILocalReferenceOperation or IParameterReferenceOperation, { } symbol) => flow.Values(current.With(value), calls, token) switch {
                            var definitions => (definitions.Where(static definition => definition.HasValue).Select(static definition => definition.Value),
                                definitions.Where(static definition => !definition.HasValue).SelectMany(_ => symbol.DeclaringSyntaxReferences).Select(static declaration => (declaration.SyntaxTree, declaration.Span))),
                        },
                        (IFlowCaptureReferenceOperation, _) => (flow.Values(current.With(value), token).Where(static definition => definition.HasValue).Select(static definition => definition.Value), []),
                        _ => ([], [(value.Syntax.SyntaxTree, value.Syntax.Span)]),
                    },
                }, depthFirst: true, token)]);
            static bool Captures(ImmutableArray<IInvocationOperation> binding, ImmutableArray<IInvocationOperation> callback) =>
                binding.Length < callback.Length && binding.SequenceEqual(callback.Take(binding.Length));
            static IOperation Position(IOperation value, ImmutableArray<IInvocationOperation> calls, ImmutableArray<IInvocationOperation> scope) => calls.Length > scope.Length ? calls[scope.Length] : value;
            HashSet<ISymbol> reported = [with(SymbolEqualityComparer.Default)];
            foreach ((ISymbol symbol, IOperation value, ImmutableArray<IInvocationOperation> scope) in bindings) {
                token.ThrowIfCancellationRequested();
                IOperation within = symbol is IRangeVariableSymbol ranged
                    ? model.GetOperation(ranged.DeclaringSyntaxReferences[0].GetSyntax(token).FirstAncestorOrSelf<QueryExpressionSyntax>()!, token)! : value;
                ImmutableHashSet<(SyntaxTree Tree, TextSpan Span)> values = symbol is IRangeVariableSymbol range && !aliases.ContainsKey(range)
                    ? [.. range.DeclaringSyntaxReferences.Select(static declaration => (declaration.SyntaxTree, declaration.Span))] : Origins(value, scope);
                ImmutableArray<(IOperation Source, IOperation Value, ImmutableArray<IInvocationOperation> Calls)> captured = [..
                    from write in writes
                    where Captures(scope, write.Calls) && flow.Precedes(value, Position(write.Source, write.Calls, scope), within, token)
                        && (Written(write.Value) ? Same(Symbol(write.Value), symbol) : values.Overlaps(Origins(write.Value, write.Calls)))
                    select write];
                bool escapes = captured.Any(static write => Written(write.Value)) || reads.Exists(read => !captured.Any(write => write.Value == read.Value) && values.Overlaps(Origins(read.Value, read.Calls))
                    && captured.Any(write => flow.Precedes(Position(write.Source, write.Calls, scope), Position(read.Value, read.Calls, scope), within, token)));
                if (escapes && reported.Add(symbol)) block.ReportDiagnostic(Diagnostic.Create(s_rule, symbol.Locations[0], symbol.Name));
            }
        });
    }
}
