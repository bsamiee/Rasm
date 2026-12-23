using System.Collections;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Execution;

namespace Taraz.Rhino.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SolutionWork(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper) {
    private sealed record Polling(ImmutableHashSet<ISymbol> Independent, ImmutableHashSet<ISymbol> Supplied);

    private readonly ImmutableArray<ISymbol> _operatorTypes = host.Members($"T:{typeof(ParallelEnumerable).FullName}", $"T:{typeof(Enumerable).FullName}");

    private readonly ImmutableArray<ISymbol> _parallelQueries = host.Members($"O:{typeof(ParallelEnumerable).FullName}.{nameof(ParallelEnumerable.AsParallel)}");

    private readonly ImmutableArray<ISymbol> _deferredTypes = host.Members(
        $"T:{typeof(ParallelQuery).FullName}", $"T:{typeof(ParallelQuery<>).FullName}", $"T:{typeof(OrderedParallelQuery<>).FullName}",
        $"T:{typeof(IEnumerable<>).FullName}", $"T:{typeof(IOrderedEnumerable<>).FullName}");

    private readonly ImmutableArray<ISymbol> _enumerators = host.Members(
        $"M:{typeof(IEnumerable).FullName}.{nameof(IEnumerable.GetEnumerator)}", $"M:{typeof(IEnumerable<>).FullName}.{nameof(IEnumerable<>.GetEnumerator)}");

    private readonly ImmutableArray<ISymbol> _cancellationChecks = host.Members(
        $"M:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.ThrowIfCancellationRequested)}",
        $"P:{typeof(CancellationToken).FullName}.{nameof(CancellationToken.IsCancellationRequested)}",
        $"P:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.IsCancellationRequested)}");

    private readonly ImmutableArray<ISymbol> _linkedSources = host.Members($"O:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.CreateLinkedTokenSource)}");

    private readonly ImmutableArray<ISymbol> _sourceTokens = host.Members($"P:{typeof(CancellationTokenSource).FullName}.{nameof(CancellationTokenSource.Token)}");

    private readonly INamedTypeSymbol? _token = host.Type(typeof(CancellationToken));

    private readonly ImmutableArray<ISymbol> _cancellableCalls = host.Members(
        $"O:{typeof(Task).FullName}.{nameof(Task.Wait)}", $"O:{typeof(Task).FullName}.{nameof(Task.Delay)}",
        $"O:{typeof(SemaphoreSlim).FullName}.{nameof(SemaphoreSlim.Wait)}", $"O:{typeof(SemaphoreSlim).FullName}.{nameof(SemaphoreSlim.WaitAsync)}");

    internal IEnumerable<Observation> Facts(IOperation operation, OperationAnalysisContext analysis, Func<DataFlow> flow)
        => operation switch {
            ILoopOperation loop => Bounded(loop) ? [] : [new Observation.Loop(CallGraph.Caller(loop, analysis), loop.Syntax.GetReference())],
            IInvocationOperation { TargetMethod: var method } call when IsOneOf(method, rhino.ParallelLoops) || (IsOneOf(method, _parallelQueries) && IsExecuted(call, flow()))
                => [new Observation.ParallelCall(call.Syntax.GetLocation(), NameLocation(call), method), .. Tokens(call, flow)],
            _ => Tokens(operation, flow),
        };

    internal IEnumerable<Diagnostic> Find(
        CallGraph graph, ImmutableArray<Observation> facts, ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solutions, ImmutableHashSet<Location> headless, CancellationToken token) {
        ILookup<ISymbol, CallGraph.Edge> calls = (
            from body in solutions.SelectMany(static solution => solution.Bodies).Distinct(SymbolEqualityComparer.Default)
            from edge in graph.EdgesFrom(body, static _ => false)
            select (Body: body, Edge: edge)).ToLookup(static row => row.Body, static row => row.Edge, SymbolEqualityComparer.Default);
        ImmutableHashSet<Location> sites = [.. calls.SelectMany(static body => body).Select(static call => call.Site)];
        ILookup<ISymbol, Location> loops = UncancelledLoops(facts, solutions, calls, sites, token);
        return [
            .. from parallel in facts.OfType<Observation.ParallelCall>()
               where sites.Contains(parallel.Site)
               select Diagnostic.Create(Descriptors.UnbudgetedParallel, parallel.Name, DisplayName(parallel.Method)),
            .. from solution in solutions
               from site in solution.Bodies.SelectMany(body => calls[body]).Where(edge => rhino.Edits.Document.Contains(edge.Member)).Select(static edge => edge.Site).Distinct()
               where !headless.Contains(site)
               select Diagnostic.Create(Descriptors.SolveWrite, site, Reachability.Source(site, token), DisplayName(solution.Solve)),
            .. from solution in solutions
               from body in solution.Bodies
               from loop in loops[body]
               select Diagnostic.Create(Descriptors.UncancelledSolve, loop, DisplayName(solution.Solve)),
        ];
    }

    private bool IsExecuted(IOperation query, DataFlow flow) {
        IEnumerable<IOperation?> Uses(IOperation value) => flow.Copies(value).Select(ExplicitParent);
        bool IsOperator(IInvocationOperation call) => IsOneOf(call.TargetMethod.ContainingType, _operatorTypes);
        return TraverseBreadthFirst([query], value => Uses(value).OfType<IArgumentOperation>().Select(static argument => argument.Parent).OfType<IInvocationOperation>()
                .Where(call => IsOperator(call) && IsOneOf(call.Type, _deferredTypes)))
            .SelectMany(Uses).Any(use => use switch {
                IForEachLoopOperation or ISpreadOperation => true,
                IInvocationOperation call => OverridesOrImplements(call.TargetMethod, member => IsOneOf(member, _enumerators)),
                IArgumentOperation { Parent: IInvocationOperation call } => IsOperator(call) && !IsOneOf(call.Type, _deferredTypes),
                _ => false,
            });
    }

    // --- [TOKENS]

    private IEnumerable<Observation> Tokens(IOperation operation, Func<DataFlow> flow)
        => from use in TokenUses(operation)
           from source in TokenOrigins(use.Value, flow(), [])
           select new Observation.TokenUse(source, use.Parameter, operation.Syntax.GetLocation());

    private IEnumerable<(IOperation Value, ISymbol? Parameter)> TokenUses(IOperation operation)
        => operation switch {
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } when IsOneOf(method, _cancellationChecks) => [(instance, null)],
            IPropertyReferenceOperation { Instance: { } instance } check when IsOneOf(check.Property, _cancellationChecks)
                && ExplicitParent(check) is not ISimpleAssignmentOperation { Target: IDiscardOperation } => [(instance, null)],
            IInvocationOperation call when !IsSame(call.TargetMethod.ContainingType, _token) && !IsOneOf(call.TargetMethod, _linkedSources)
                && (IsInSource(call.TargetMethod) || ObservesCancellation(call))
                => from argument in CallGraph.Arguments(operation)
                   where !argument.IsImplicit && IsSame(argument.Parameter?.Type, _token)
                   select (argument.Value, IsInSource(call.TargetMethod) && argument.Parameter is { } parameter ? OriginalDeclaration(parameter) : null),
            _ => [],
        };

    private bool ObservesCancellation(IInvocationOperation call)
        => (IsOneOf(call.TargetMethod, _cancellableCalls) || IsOneOf(call.TargetMethod, rhino.ParallelLoops))
        && (call.Type is not INamedTypeSymbol type || (!IsSame(type, host.Type(typeof(Task))) && !IsSame(type, host.Type(typeof(Task<>))))
            || FirstAncestor<IAwaitOperation>(call, awaited => awaited.Operation.DescendantsAndSelf().Contains(call)) is not null);

    private ImmutableHashSet<ISymbol> TokenOrigins(IOperation value, DataFlow flow, ImmutableHashSet<IOperation> visited) {
        ImmutableHashSet<ISymbol> empty = ImmutableHashSet<ISymbol>.Empty.WithComparer(DeclarationComparer.s_shared);
        return visited.Contains(value) ? empty : flow.ReachingDefinitions(value,
                step => step is IPropertyReferenceOperation { Instance: var source } read && IsOneOf(read.Property, _sourceTokens) ? source : null)
            .Select(origin => origin switch {
                IInvocationOperation link when IsOneOf(link.TargetMethod, _linkedSources) => empty.Union(
                    from argument in link.Arguments
                    let input = SkipConversions(argument.Value)
                    from token in IsSame(input.Type, _token) ? [input] : RhinoCommonSymbols.InitializedElements(input)
                    from source in TokenOrigins(token, flow, visited.Add(value))
                    select source),
                _ when (Variable(origin) ?? TargetSymbol(origin)) is { } source && (source is IParameterSymbol || IsOneOf(source, grasshopper.Tokens))
                    => empty.Add(OriginalDeclaration(source)),
                _ => empty,
            }).Aggregate((ImmutableHashSet<ISymbol>?)null, static (common, path) => common is null ? path : common.Intersect(path)) ?? empty;
    }

    private ILookup<ISymbol, Location> UncancelledLoops(
        ImmutableArray<Observation> facts, ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solutions,
        ILookup<ISymbol, CallGraph.Edge> calls, ImmutableHashSet<Location> sites, CancellationToken token) {
        ImmutableArray<Observation.TokenUse> uses = [.. facts.OfType<Observation.TokenUse>().Where(use => sites.Contains(use.Site))];
        ILookup<ISymbol?, ISymbol> sources = uses.ToLookup(static use => use.Parameter, static use => use.Source, SymbolEqualityComparer.Default);
        ILookup<ISymbol, ISymbol?> parameters = uses.ToLookup(static use => use.Source, static use => use.Parameter, SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> observed = [with(SymbolEqualityComparer.Default), .. TraverseBreadthFirst(sources[null], source => sources[source], SymbolEqualityComparer.Default)];
        ImmutableHashSet<ISymbol> supplied = [
            with(SymbolEqualityComparer.Default),
            .. grasshopper.Tokens.Select(OriginalDeclaration),
            .. solutions.Select(static solution => solution.Solve).OfType<IMethodSymbol>().SelectMany(static solve => solve.Parameters)
                .Where(parameter => IsSame(parameter.Type, _token)).Select(OriginalDeclaration),
        ];
        ImmutableHashSet<ISymbol> tokens = [
            with(SymbolEqualityComparer.Default), .. TraverseBreadthFirst(supplied, source => parameters[source].OfType<ISymbol>(), SymbolEqualityComparer.Default),
        ];
        ImmutableArray<Observation.TokenUse> checks = [.. uses.Where(use => tokens.Contains(use.Source) && (use.Parameter is null || observed.Contains(use.Parameter)))];
        ImmutableHashSet<Location> direct = [.. checks.Where(use => use.Parameter is null && supplied.Contains(use.Source)).Select(static use => use.Site)];
        ImmutableHashSet<Location> forwarded = [.. checks.Where(static use => use.Parameter is not null).Select(static use => use.Site)];
        ImmutableHashSet<Location> observedInBody = [.. checks.Where(static use => use.Parameter is null).Select(static use => use.Site)];
        (ImmutableHashSet<ISymbol> independent, ImmutableHashSet<ISymbol> dependent) = PollingMethods(calls, direct, forwarded, observedInBody, token);
        return (from loop in facts.OfType<Observation.Loop>()
                let inspections = calls[loop.Body].Where(edge => edge.Site.SourceTree == loop.Syntax.SyntaxTree && loop.Syntax.Span.Contains(edge.Site.SourceSpan)
                    && (observedInBody.Contains(edge.Site) || edge.Bodies.Any(independent.Contains)
                        || (forwarded.Contains(edge.Site) && edge.Bodies.Any(dependent.Contains)))).Select(static edge => edge.Site).ToImmutableHashSet()
                where inspections.IsEmpty || RepeatsWithoutCancellation(loop, inspections, token)
                select loop).ToLookup(static loop => loop.Body, static loop => loop.Site, SymbolEqualityComparer.Default);
    }

    private (ImmutableHashSet<ISymbol> Independent, ImmutableHashSet<ISymbol> Supplied) PollingMethods(ILookup<ISymbol, CallGraph.Edge> calls,
        ImmutableHashSet<Location> direct, ImmutableHashSet<Location> forwarded, ImmutableHashSet<Location> observed, CancellationToken token) {
        ILookup<ISymbol, (IMethodBodyOperation Body, DataFlow Flow)> bodies = (
            from callers in calls
            where callers.Key is IMethodSymbol && callers.Any(edge => observed.Contains(edge.Site) || !edge.Bodies.IsEmpty)
            from declaration in callers.Key.DeclaringSyntaxReferences
            from body in host.Operation(declaration.GetSyntax(token), token) is IMethodBodyOperation { Parent: null } method
                ? [method] : Array.Empty<IMethodBodyOperation>()
            select (Owner: callers.Key, Method: (Body: body, Flow: host.Flow(body, ControlFlowGraph.Create(body, token), token))))
            .ToLookup(static row => row.Owner, static row => row.Method, SymbolEqualityComparer.Default);

        ImmutableHashSet<ISymbol> empty = ImmutableHashSet<ISymbol>.Empty.WithComparer(SymbolEqualityComparer.Default);
        Polling result = Iterate(new Polling(empty, empty), known => {
            ImmutableHashSet<ISymbol> Expand(ImmutableHashSet<ISymbol> present, ImmutableHashSet<Location> checks)
                => present.Union(from method in bodies
                                 where !present.Contains(method.Key)
                                 let sites = calls[method.Key].Where(edge => checks.Contains(edge.Site) || edge.Bodies.Any(known.Independent.Contains)
                                     || (forwarded.Contains(edge.Site) && edge.Bodies.Any(known.Supplied.Contains))).Select(static edge => edge.Site).ToImmutableHashSet()
                                 where !sites.IsEmpty && method.Any(body => body.Flow.Before(body.Body, step => step is IInvocationOperation
                                     && sites.Contains(step.Syntax.GetLocation())) is ( { IsEmpty: false }, false))
                                 select method.Key);
            Polling next = new(Expand(known.Independent, direct), Expand(known.Supplied, observed));
            return next.Independent.Count == known.Independent.Count && next.Supplied.Count == known.Supplied.Count ? null : next;
        }).Last();
        return (result.Independent, result.Supplied);
    }

    private bool RepeatsWithoutCancellation(Observation.Loop loop, ImmutableHashSet<Location> inspections, CancellationToken token) {
        IOperation? operation = host.Operation(loop.Syntax.GetSyntax(token), token);
        return operation is not ILoopOperation syntax || ControlFlowGraph.Create(Root(syntax).Syntax, host.Model(loop.Syntax.SyntaxTree), token) is not { } graph
            || FirstStep(syntax) is not { } entry || host.Flow(entry, graph, token).Reaches(entry, entry,
                step => !loop.Syntax.Span.Contains(step.Syntax.Span)
                    || (step is IInvocationOperation && inspections.Contains(step.Syntax.GetLocation())),
                (condition, outcome) => !outcome && condition is IPropertyReferenceOperation && inspections.Contains(condition.Syntax.GetLocation()));
    }

    private static IOperation? FirstStep(ILoopOperation loop)
        => (loop switch {
            IWhileLoopOperation { Condition: { } condition } => condition,
            IForLoopOperation { Condition: { } condition } => condition,
            _ => loop.Body,
        }).DescendantsAndSelf(static step => step is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).FirstOrDefault(static step => step.ChildOperations.Count is 0);

    // --- [LOOPS]

    private static bool Bounded(ILoopOperation loop)
        => loop switch {
            IForEachLoopOperation { Collection: var items } => SkipConversions(items) switch {
                IArrayCreationOperation { DimensionSizes: var sizes } => sizes.All(static size => size.ConstantValue.HasValue),
                ICollectionExpressionOperation { Elements: var elements } => elements.All(static element => element is not ISpreadOperation),
                _ => false,
            },
            IForLoopOperation {
                Before: [IVariableDeclarationGroupOperation { Declarations: [IVariableDeclarationOperation { Declarators: [var counter] }] }],
                Condition: IBinaryOperation { OperatorMethod: null, LeftOperand: ILocalReferenceOperation left, RightOperand.ConstantValue: { HasValue: true, Value: int limit } } test,
                AtLoopBottom: [IExpressionStatementOperation { Operation: var update }],
            } when counter.Symbol.Type.SpecialType is SpecialType.System_Int32 && counter.Initializer?.Value.ConstantValue.HasValue is true
                && IsSame(left.Local, counter.Symbol) && !loop.Body.DescendantsAndSelf().SelectMany(AssignedVariables).Any(variable => IsSame(variable, counter.Symbol))
                => (test.OperatorKind, Step(update, counter.Symbol)) switch {
                    (BinaryOperatorKind.LessThan, > 0 and var step) => limit - 1L + step <= int.MaxValue,
                    (BinaryOperatorKind.LessThanOrEqual, > 0 and var step) => limit + step <= int.MaxValue,
                    (BinaryOperatorKind.GreaterThan, < 0 and var step) => limit + 1L + step >= int.MinValue,
                    (BinaryOperatorKind.GreaterThanOrEqual, < 0 and var step) => limit + step >= int.MinValue,
                    _ => false,
                },
            _ => false,
        };

    private static long Step(IOperation update, ILocalSymbol counter)
        => update switch {
            IIncrementOrDecrementOperation { OperatorMethod: null, Kind: var kind, Target: var target } when IsSame(Variable(target), counter)
                => kind is OperationKind.Increment ? 1L : -1L,
            ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Add, Target: var target, Value.ConstantValue: { HasValue: true, Value: int step } }
                when IsSame(Variable(target), counter) => step,
            ICompoundAssignmentOperation { OperatorMethod: null, OperatorKind: BinaryOperatorKind.Subtract, Target: var target, Value.ConstantValue: { HasValue: true, Value: int step } }
                when IsSame(Variable(target), counter) => -(long)step,
            _ => 0L,
        };
}
