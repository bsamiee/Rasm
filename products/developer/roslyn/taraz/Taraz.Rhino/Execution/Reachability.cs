using System.Collections.Immutable;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.Grasshopper.Solutions;

namespace Taraz.Rhino.Execution;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ExecutionThread {
    Inherited,
    Interface,
    Worker,
    Unknown,
    Uncaptured,
    SingleIteration,
}

internal closed record Observation {
    internal sealed record Call(CallGraph.Edge Edge, (ExecutionThread Thread, ISymbol? Worker) Context, string? Read, bool RequiresMultipleIterations, bool OnCoreThread) : Observation;
    internal sealed record ParameterInvocation(IParameterSymbol Parameter, (ExecutionThread Thread, ISymbol? Worker) Context) : Observation;
    internal sealed record Constructor(ISymbol Owner, IMethodSymbol Target) : Observation;
    internal sealed record Mode(ISymbol Owner, ExecutionThread Thread, ISymbol? Field = null) : Observation;
    internal sealed record Document(Location Site, ISymbol? Parameter, ImmutableArray<object> Identity, ImmutableArray<ISymbol> Origins) : Observation;
    internal sealed record Record(Location Site, ImmutableArray<object> Identity) : Observation;
    internal sealed record ParallelCall(Location Site, Location Name, IMethodSymbol Method) : Observation;

    internal sealed record Loop(ISymbol Body, SyntaxReference Syntax) : Observation {
        internal Location Site => Syntax.SyntaxTree.GetLocation(Syntax.Span);
    }

    internal sealed record TokenUse(ISymbol Source, ISymbol? Parameter, Location Site) : Observation;
    internal sealed record AssemblyResolver(IMethodSymbol Owner) : Observation;
    internal sealed record Unconditional(Location Site) : Observation;
    internal sealed record SdkReference(ISymbol Body, ISymbol Member, Location Site) : Observation {
        internal string Name => Member is ITypeSymbol type ? type.ToDisplayString(s_displayFormat) : DisplayName(Member);
    }
}

internal sealed class Reachability(CompilationStart host, RhinoCommonSymbols rhino, GrasshopperSymbols grasshopper)
    : ScopeAnalyzer<Observation, CompilationAnalysisContext> {
    private sealed record Body(bool ChangesThread, bool TestsIterations, ImmutableArray<IOperation> Records);

    private readonly ComponentThreading _components = new(host, grasshopper);
    private readonly ThreadAccess _threads = new(host, rhino, grasshopper);
    private readonly EffectCalls _effects = host.Table(static start => new EffectCalls(start));
    private readonly DocumentEdits _documents = new(host, rhino);
    private readonly SolutionWork? _solution = grasshopper.Processes.IsEmpty && grasshopper.BatchProcess is null ? null : new(host, rhino, grasshopper);

    private readonly ConditionalWeakTable<IOperation, Body> _bodies = new();

    private readonly ImmutableArray<ISymbol> _resolvers = host.Members("O:RhinoInside.Resolver.Initialize");
    private readonly INamedTypeSymbol? _moduleInitializer = host.Type("T:System.Runtime.CompilerServices.ModuleInitializerAttribute");

    private readonly ImmutableArray<ISymbol> _resolverEvents = host.Members(
        "E:System.Runtime.Loader.AssemblyLoadContext.Resolving", $"E:{typeof(AppDomain).FullName}.{nameof(AppDomain.AssemblyResolve)}");

    private readonly ImmutableArray<ISymbol> _defaultLoadContexts = host.Members(
        "P:System.Runtime.Loader.AssemblyLoadContext.Default", $"P:{typeof(AppDomain).FullName}.{nameof(AppDomain.CurrentDomain)}");

    private readonly ImmutableArray<ISymbol> _assemblyLoaders = host.Members(
        "O:System.Runtime.Loader.AssemblyLoadContext.LoadFromAssemblyPath", $"O:{typeof(Assembly).FullName}.{nameof(Assembly.LoadFrom)}");
    private readonly ImmutableArray<ISymbol> _equals = host.Members("O:System.String.Equals");
    private readonly ImmutableArray<ISymbol> _paths = host.Members("O:System.IO.Path.Combine", "O:System.IO.Path.Join");
    private readonly ImmutableArray<ISymbol> _simpleNames = host.Members($"P:{typeof(AssemblyName).FullName}.{nameof(AssemblyName.Name)}");
    private readonly ImmutableArray<ISymbol> _displayNames = host.Members($"P:{typeof(ResolveEventArgs).FullName}.{nameof(ResolveEventArgs.Name)}");

    internal override ImmutableArray<OperationKind> Kinds => field.IsDefault ? field = [
        .. CallGraph.s_kinds,
        .. grasshopper.Tokens.IsEmpty ? [] : new[] { OperationKind.Loop },
        .. _resolvers.IsEmpty ? [] : new[] {
            OperationKind.FieldReference, OperationKind.MethodReference, OperationKind.TypeOf, OperationKind.DefaultValue, OperationKind.IsType,
            OperationKind.VariableDeclarator, OperationKind.TypePattern, OperationKind.DeclarationPattern, OperationKind.RecursivePattern,
        },
    ] : field;

    internal override bool ReadsBlocks => grasshopper.InterfaceThread is not null;

    protected override IEnumerable<Observation> Facts(OperationBlockAnalysisContext block) => _components.Facts(block);

    protected override IEnumerable<Observation> Facts(IOperation operation, OperationAnalysisContext analysis) {
        ImmutableArray<CallGraph.Edge> edges = [.. _effects.Edges(operation, analysis, includeDeferred: !grasshopper.Processes.IsEmpty)];
        DataFlow? flow = null;
        DataFlow Flow() => flow ??= host.Flow(analysis);
        return [
            .. edges.IsEmpty ? [] : Calls(operation, edges, Flow, analysis.CancellationToken),
            .. _threads.InvokedParameter(operation, analysis.ContainingSymbol, Flow) is { } invocation ? new[] { invocation } : [],
            .. _solution?.Facts(operation, analysis, Flow) ?? [],
            .. _resolvers.IsEmpty ? [] : ResolverFacts(operation, analysis, edges, Flow),
        ];
    }

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<Observation> facts, CompilationAnalysisContext end) {
        ImmutableArray<Observation.Call> calls = [.. facts.OfType<Observation.Call>()];
        CallGraph graph = new(host, calls.Where(static call => !call.Edge.Deferred).Select(static call => call.Edge));
        CallGraph callbacks = calls.Any(static call => call.Edge.Deferred) ? new(host, calls.Select(static call => call.Edge)) : graph;
        ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> commands = [.. graph.Implementations(rhino.RunCommand)];
        ImmutableArray<(IMethodSymbol Process, ImmutableArray<ExecutionThread> Threads)> solves = [.. _components.Solves(graph, facts)];
        ImmutableArray<(ISymbol Solve, ImmutableArray<ISymbol> Bodies)> solutions = [
            .. from solve in solves.Select(static solve => CallGraph.Node(solve.Process)).Distinct(SymbolEqualityComparer.Default)
               select (solve, Bodies(graph, [solve], static _ => false).ToImmutableArray()),
        ];
        ImmutableArray<Observation.Document> documents = [.. facts.OfType<Observation.Document>()];
        ImmutableHashSet<Location> headless = _documents.HeadlessSites(documents);
        return [
            .. Scripts(graph, commands, calls),
            .. _documents.Unrecorded(graph, documents, facts.OfType<Observation.Record>(), headless, end.CancellationToken),
            .. _threads.Find(callbacks, calls, commands, solves, facts.OfType<Observation.ParameterInvocation>(), headless, end.CancellationToken),
            .. _solution is null || solutions.IsEmpty ? [] : _solution.Find(graph, facts, solutions, headless, end.CancellationToken),
            .. _resolvers.IsEmpty ? [] : ResolverOrder(graph, facts),
        ];
    }

    internal static IEnumerable<ISymbol> Bodies(CallGraph graph, IEnumerable<ISymbol> roots, Func<ISymbol, bool> stops)
        => TraverseBreadthFirst(roots.Select(CallGraph.Node), body => graph.EdgesFrom(body, stops).SelectMany(static edge => edge.Bodies), SymbolEqualityComparer.Default);

    internal static string? Source(Location site, CancellationToken token) => site.SourceTree?.GetText(token).ToString(site.SourceSpan);

    private IEnumerable<Observation> Calls(IOperation operation, ImmutableArray<CallGraph.Edge> edges, Func<DataFlow> flow, CancellationToken token) {
        Body body = _bodies.GetValue(ContainingBody(operation), Describe);
        return [
            .. _threads.Calls(operation, edges, body.ChangesThread, body.TestsIterations, flow, token),
            .. _documents.Facts(operation, edges, body.Records, flow),
        ];
    }

    private Body Describe(IOperation body) {
        ImmutableArray<IOperation> steps = [.. body.DescendantsAndSelf(step => step == body || InSameFunction(step))];
        return new(steps.Any(step => step is IAwaitOperation || rhino.TestsThread(step)),
            steps.Any(step => IsOneOf(TargetSymbol(step), grasshopper.Iterations)), [.. steps.Where(step => _documents.IsUndoStart(TargetSymbol(step)))]);
    }

    private IEnumerable<Diagnostic> Scripts(CallGraph graph, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> commands,
        ImmutableArray<Observation.Call> calls) {
        ILookup<ISymbol?, CallGraph.Edge> subscriptions = calls.Select(static call => call.Edge).Where(static edge => edge.Taker is IEventSymbol)
            .ToLookup(static edge => edge.Taker, SymbolEqualityComparer.Default);
        bool IsPosted(ISymbol member) => IsOneOf(member, rhino.AsynchronousDispatchers);
        return [
            .. from watcher in rhino.Deletions.Concat(rhino.CommandLineEvents)
               let commandLine = IsOneOf(watcher, rhino.CommandLineEvents)
               from call in graph.Reached(subscriptions[watcher].SelectMany(static edge => edge.Bodies),
                   member => rhino.Edits.Scripts.Contains(member) || (commandLine && IsOneOf(member, rhino.CommandInput)), IsPosted)
               group DisplayName(watcher) by call.Site into sites
               select Diagnostic.Create(Descriptors.ScriptInEventWatcher, sites.Key, sites.OrderBy(static name => name, StringComparer.Ordinal).First()),
            .. from command in commands
               where !rhino.ScriptsSynchronously(command.Type)
               where graph.Reached([command.Method], rhino.Edits.Scripts.Contains, member => IsPosted(member) || rhino.Workers.Contains(member)).Any()
               from location in command.Type.Locations.Where(static location => location.IsInSource).Take(1)
               select Diagnostic.Create(Descriptors.ScriptRunner, location, command.Type.Name),
        ];
    }

    private IEnumerable<Observation> ResolverFacts(IOperation operation, OperationAnalysisContext analysis, ImmutableArray<CallGraph.Edge> edges, Func<DataFlow> flow)
        => operation switch {
            IEventAssignmentOperation { Adds: true, EventReference: IEventReferenceOperation { Event: var raised, Instance: { } instance } }
                when IsOneOf(raised, _resolverEvents) && analysis.ContainingSymbol is IMethodSymbol owner
                    && ContainingBody(operation) == Root(operation)
                    && flow().ReachingDefinitions(instance) is [var context] && IsOneOf(TargetSymbol(context), _defaultLoadContexts)
                    && edges.Where(static edge => edge.Taker is IEventSymbol).SelectMany(static edge => edge.Bodies).Any(handler => LoadsRhino(handler, analysis.CancellationToken))
                    && flow().Before(Root(operation), step => step == operation) is ( { IsEmpty: false }, false) => [new Observation.AssemblyResolver(owner)],
            _ when operation.ConstantValue.HasValue || IsInside<INameOfOperation>(operation) || IsInside<IAttributeOperation>(operation) => [],
            _ when ReferencedSdkMember(operation) is { } member => [new Observation.SdkReference(CallGraph.Caller(operation, analysis), member, operation.Syntax.GetLocation())],
            _ when edges.Any(edge => edge.Taker is null && (!edge.Bodies.IsEmpty || IsOneOf(edge.Member, _resolvers))) && ContainingBody(operation) == Root(operation)
                && flow().Before(Root(operation), step => step == operation) is ( { IsEmpty: false }, false) => [new Observation.Unconditional(operation.Syntax.GetLocation())],
            _ => [],
        };

    private bool LoadsRhino(ISymbol handler, CancellationToken token) {
        if (rhino.Document?.ContainingAssembly.Name is not { } name || handler is not IMethodSymbol { Parameters: [var sender, var request] }
            || handler.DeclaringSyntaxReferences is not [var declaration] || host.Operation(declaration.GetSyntax(token), token) is not { } body) return false;

        if (ControlFlowGraph.Create(Root(body).Syntax, host.Model(body.Syntax.SyntaxTree), token) is not { } root) return false;
        DataFlow flow = host.Flow(body, root, token);
        IOperation Source(IOperation value) => flow.ReachingDefinitions(value) is [var origin] ? origin : value;
        bool Original(IOperation owner, ISymbol input)
            => IsSame(Variable(Source(owner)), input) && flow.Before(owner, step => step is IPropertyReferenceOperation property && IsWrite(property)
                && IsOneOf(property.Property, _simpleNames) && property.Instance is { } receiver && IsSame(Variable(Source(receiver)), input)).Nearest.IsEmpty;

        bool Requested(IOperation value)
            => Source(value) is IPropertyReferenceOperation { Property: var property, Instance: { } owner } && IsOneOf(property, _simpleNames)
            && (Original(owner, request) || (Source(owner) is IObjectCreationOperation { Arguments: [{ Value: var display }] }
                && Source(display) is IPropertyReferenceOperation { Property: var full, Instance: { } args }
                && IsOneOf(full, _displayNames) && Original(args, request)));

        bool? Matches(IOperation condition) {
            bool? Equal(IOperation left, IOperation right, StringComparison comparison = StringComparison.Ordinal)
                => (Requested(left) ? Source(right) : Requested(right) ? Source(left) : null)?.ConstantValue.Value is string expected
                    ? string.Equals(name, expected, comparison) : null;
            return Source(condition) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } test
                    when Equal(test.LeftOperand, test.RightOperand) is bool same => same == (test.OperatorKind is BinaryOperatorKind.Equals),
                IInvocationOperation call when IsOneOf(call.TargetMethod, _equals) && Receiver(call) is { } left
                    && Argument(call, call.Instance is null ? 1 : 0) is { } right
                    => Equal(left, right, Argument(call, call.Instance is null ? 2 : 1)?.ConstantValue.Value is (int)StringComparison.OrdinalIgnoreCase
                        ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal),
                IIsPatternOperation { Value: var tested, Pattern: IConstantPatternOperation pattern } => Equal(tested, pattern.Value),
                IIsPatternOperation { Value: var tested, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation pattern } } => !Equal(tested, pattern.Value),
                IConstantPatternOperation pattern when MatchedValue(pattern) is { } tested => Equal(tested, pattern.Value),
                _ => null,
            };
        }

        bool FileName(IOperation value)
            => Source(value) switch {
                { ConstantValue.Value: string path } => string.Equals(path[(path.LastIndexOfAny(['/', '\\']) + 1)..], $"{name}.dll", StringComparison.OrdinalIgnoreCase),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, LeftOperand: var stem, RightOperand.ConstantValue.Value: ".dll" } => Requested(stem),
                IInterpolatedStringOperation {
                    Parts: [IInterpolationOperation { Expression: var stem, Alignment: null, FormatString: null },
                    IInterpolatedStringTextOperation { Text.ConstantValue.Value: ".dll" }]
                } => Requested(stem),
                IInvocationOperation combine when IsOneOf(combine.TargetMethod, _paths)
                    && Argument(combine, combine.TargetMethod.Parameters.Length - 1) is { } last => FileName(last),
                _ => false,
            };

        bool Excluded(IOperation operation) => flow.Guarded(operation, (condition, outcome) => Matches(condition) is bool expected && outcome != expected);

        return body.DescendantsAndSelf(step => step == body || InSameFunction(step)).OfType<IReturnOperation>()
            .Select(static result => result.ReturnedValue).OfType<IOperation>().Where(result => !Excluded(result))
            .SelectMany(result => flow.ReachingDefinitions(result)).OfType<IInvocationOperation>()
            .Any(call => IsOneOf(call.TargetMethod, _assemblyLoaders) && Argument(call, 0) is { } path && FileName(path) && !Excluded(call)
                && (call.Instance is null || ((Original(call.Instance, sender) || IsOneOf(TargetSymbol(Source(call.Instance)), _defaultLoadContexts))
                    && (Source(path).ConstantValue.Value is not string constant || !IsRelativePath(constant)))));
    }

    private IEnumerable<Diagnostic> ResolverOrder(CallGraph graph, ImmutableArray<Observation> facts) {
        ImmutableHashSet<Location> unconditional = [.. facts.OfType<Observation.Unconditional>().Select(static call => call.Site)];
        ImmutableHashSet<ISymbol> registrations = [with(DeclarationComparer.s_shared), .. facts.OfType<Observation.AssemblyResolver>().Select(static fact => fact.Owner)];
        bool HasResolver(IMethodSymbol method)
            => registrations.Contains(method) || graph.Reached([method], registrations.Contains, static _ => false,
                edge => edge.Taker is not null || !unconditional.Contains(edge.Site)).Any();
        bool moduleResolves = !registrations.IsEmpty && _moduleInitializer is not null
            && CallGraph.Types(host.Compilation.Assembly.GlobalNamespace).SelectMany(static type => type.GetMembers()).OfType<IMethodSymbol>()
                .Any(method => FindAttribute(method, _moduleInitializer) is not null && HasResolver(method));
        bool Initializes(ISymbol member) => IsOneOf(member, _resolvers);
        return from references in facts.OfType<Observation.SdkReference>().GroupBy(static reference => reference.Body, SymbolEqualityComparer.Default)
               where !moduleResolves || (_moduleInitializer is not null && FindAttribute(references.Key, _moduleInitializer) is not null)
               where registrations.IsEmpty || references.Key.ContainingType?.StaticConstructors
                   .Any(constructor => !constructor.IsImplicitlyDeclared && !IsSame(constructor, references.Key) && HasResolver(constructor)) is not true
               where graph.EdgesFrom(references.Key, static _ => false, static edge => edge.Taker is not null).Any(edge => Initializes(edge.Member)
                   || graph.Reached(edge.Bodies, Initializes, static _ => false, inner => inner.Taker is not null || !unconditional.Contains(inner.Site)).Any())
               let first = references.OrderBy(static reference => reference.Site.SourceSpan)
                   .ThenBy(static reference => reference.Site.SourceTree?.FilePath, StringComparer.Ordinal).ThenBy(static reference => reference.Name, StringComparer.Ordinal).First()
               select Diagnostic.Create(Descriptors.TypeBeforeResolver, first.Site, first.Name, DisplayName(_resolvers[0]));
    }

    private ISymbol? ReferencedSdkMember(IOperation operation)
        => operation switch {
            ITypeOfOperation reference => SdkType(reference.TypeOperand),
            IIsTypeOperation test => SdkType(test.TypeOperand),
            IVariableDeclaratorOperation declaration => SdkType(declaration.Symbol.Type),
            IPatternOperation pattern => SdkType(pattern.NarrowedType),
            _ when TargetSymbol(operation) is { } target && InAssemblyOf(target, rhino.Document) => target,
            _ when TargetSymbol(operation) is IMethodSymbol method
                => method.TypeArguments.Select(SdkType).FirstOrDefault(static type => type is not null) ?? SdkType(method.ContainingType) ?? SdkType(operation.Type),
            _ => SdkType(TargetSymbol(operation)?.ContainingType) ?? SdkType(operation.Type),
        };

    private ITypeSymbol? SdkType(ITypeSymbol? type)
        => type switch {
            null => null,
            _ when InAssemblyOf(type, rhino.Document) => type,
            IArrayTypeSymbol array => SdkType(array.ElementType),
            IPointerTypeSymbol pointer => SdkType(pointer.PointedAtType),
            INamedTypeSymbol named => named.TypeArguments.Select(SdkType).FirstOrDefault(static found => found is not null) ?? SdkType(named.ContainingType),
            IFunctionPointerTypeSymbol { Signature: var signature }
                => SdkType(signature.ReturnType) ?? signature.Parameters.Select(parameter => SdkType(parameter.Type)).FirstOrDefault(static found => found is not null),
            _ => null,
        };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CallReachabilityRule() : CompilationStartAnalyzer(
    Descriptors.ScriptRunner, Descriptors.ScriptInEventWatcher, Descriptors.UnrecordedEdit, Descriptors.BackgroundControl, Descriptors.MainThreadDispatch, Descriptors.UiThreadRead,
    Descriptors.UiThreadSolve, Descriptors.UnbudgetedParallel, Descriptors.SolveWrite, Descriptors.UncancelledSolve, Descriptors.TypeBeforeResolver) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Table(static start => new RhinoCommonSymbols(start)) is var rhino && host.Table(static start => new GrasshopperSymbols(start)) is var grasshopper
            && (rhino.Document is not null || rhino.Control is not null || grasshopper.Component is not null)
            ? [new AnalyzerAction.CompilationEnd(new Reachability(host, rhino, grasshopper))]
            : [];
}
