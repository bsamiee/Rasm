using System.Collections;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.CallReachability;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Solution(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper) {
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

    internal IEnumerable<Observation> Facts(IOperation operation, OperationAnalysisContext analysis, Func<DataFlow> flow)
        => operation switch {
            ILoopOperation loop => Bounded(loop) ? [] : [new Observation.Loop(CallGraph.Caller(loop, analysis), loop.Syntax.GetLocation())],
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
        ILookup<ISymbol, Location> loops = UncancelledLoops(facts, solutions, calls, sites);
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
           from origin in TokenOrigins(use.Value, flow())
           let source = Variable(origin) ?? TargetSymbol(origin)
           where source is not null && (source is IParameterSymbol || IsOneOf(source, grasshopper.Tokens))
           select new Observation.TokenUse(OriginalDeclaration(source), use.Parameter, operation.Syntax.GetLocation());

    private IEnumerable<(IOperation Value, ISymbol? Parameter)> TokenUses(IOperation operation)
        => operation switch {
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } when IsOneOf(method, _cancellationChecks) => [(instance, null)],
            IPropertyReferenceOperation { Instance: { } instance } check when IsOneOf(check.Property, _cancellationChecks)
                && ExplicitParent(check) is not ISimpleAssignmentOperation { Target: IDiscardOperation } => [(instance, null)],
            IPropertyReferenceOperation { Property: var option, Parent: ISimpleAssignmentOperation { Target: var target, Value: var assigned } }
                when target == operation && IsSame(option.Type, _token) && !IsInSource(option) => [(assigned, null)],
            IInvocationOperation or IObjectCreationOperation when TargetSymbol(operation) is { } method && !IsSame(method.ContainingType, _token) && !IsOneOf(method, _linkedSources)
                => from argument in CallGraph.Arguments(operation)
                   where !argument.IsImplicit && IsSame(argument.Parameter?.Type, _token)
                   select (argument.Value, IsInSource(method) && argument.Parameter is { } parameter ? OriginalDeclaration(parameter) : null),
            _ => [],
        };

    private IEnumerable<IOperation> TokenOrigins(IOperation value, DataFlow flow) {
        IEnumerable<IOperation> Sources(IOperation token)
            => flow.ReachingDefinitions(token, step => step is IPropertyReferenceOperation { Instance: var source } read && IsOneOf(read.Property, _sourceTokens) ? source : null);
        return TraverseBreadthFirst(Sources(value), origin => origin is IInvocationOperation link && IsOneOf(link.TargetMethod, _linkedSources)
            ? link.Arguments.SelectMany(static argument => argument.Value.DescendantsAndSelf()).Where(item => IsSame(item.Type, _token)).SelectMany(Sources)
            : []);
    }

    private ILookup<ISymbol, Location> UncancelledLoops(
        ImmutableArray<Observation> facts, ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solutions, ILookup<ISymbol, CallGraph.Edge> calls, ImmutableHashSet<Location> sites) {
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
        ImmutableHashSet<Location> direct = [.. checks.Select(static use => use.Site)];
        ImmutableHashSet<Location> independent = [.. checks.Where(use => supplied.Contains(use.Source)).Select(static use => use.Site)];
        ILookup<ISymbol, ISymbol> callers = (from body in calls from edge in body from target in edge.Bodies select (Target: target, Body: body.Key))
            .ToLookup(static row => row.Target, static row => row.Body, SymbolEqualityComparer.Default);
        ImmutableHashSet<ISymbol> polling = [
            with(SymbolEqualityComparer.Default),
            .. TraverseBreadthFirst(calls.Where(body => body.Any(edge => independent.Contains(edge.Site))).Select(static body => body.Key), body => callers[body], SymbolEqualityComparer.Default),
        ];
        return facts.OfType<Observation.Loop>().Where(loop => !calls[loop.Body].Any(edge => loop.Site.SourceTree == edge.Site.SourceTree && loop.Site.SourceSpan.Contains(edge.Site.SourceSpan)
                && (direct.Contains(edge.Site) || edge.Bodies.Any(polling.Contains))))
            .ToLookup(static loop => loop.Body, static loop => loop.Site, SymbolEqualityComparer.Default);
    }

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
