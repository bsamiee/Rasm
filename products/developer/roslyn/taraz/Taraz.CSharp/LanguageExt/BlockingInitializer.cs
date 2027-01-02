using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class BlockingInitializerRule() : CompilationStartAnalyzer(Descriptors.BlockingInitializer) {
    private sealed record Execution(ISymbol Owner, ISymbol? Target = null, Location? Run = null, Source? Origin = null, IParameterSymbol? Slot = null);
    private sealed record Source(Location? Producer, IParameterSymbol? Input);

    private sealed class Initializers(CompilationStart host, LanguageExtSymbols effects) : ScopeAnalyzer<Execution, CompilationAnalysisContext> {
        private readonly INamedTypeSymbol? _lazy = host.Type(typeof(Lazy<>));
        private readonly ImmutableArray<ISymbol> _schedules = host.Members("O:System.Threading.Tasks.Task.Run", "O:System.Threading.Tasks.TaskFactory.StartNew",
            "O:System.Threading.Tasks.TaskFactory`1.StartNew");
        private readonly EffectCalls _calls = host.Table(static start => new EffectCalls(start));
        private readonly TaskFacts _tasks = host.Table(static start => new TaskFacts(start));
        private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Source>> _summaries = new(SymbolEqualityComparer.Default);

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.PropertyReference];

        protected override IEnumerable<Execution> Facts(IOperation operation, OperationAnalysisContext analysis) {
            if (IsInside<INameOfOperation>(operation) || IsCapturedAsSyntax(operation, host)) return [];
            ISymbol owner = CallGraph.Caller(operation, analysis);
            return operation switch {
                IObjectCreationOperation creation when IsSame(creation.Type, _lazy)
                    => from argument in creation.Arguments
                       where argument.Parameter?.OriginalDefinition.Type.TypeKind is TypeKind.Delegate
                       from factory in CallGraph.Targets(host, argument.Value, analysis)
                       select new Execution(CallGraph.Node(factory)),
                IObjectCreationOperation { Constructor: { } constructor } when IsInSource(constructor)
                    => [new(owner, CallGraph.Node(constructor)), new(owner, CallGraph.Node(constructor.ContainingType))],
                IInvocationOperation call when IsOneOf(call.TargetMethod, effects.BlockingRuns) && Receiver(call) is { } effect
                    => Producers(effect, host.Flow(analysis), analysis.CancellationToken).Select(source => new Execution(owner, Run: call.Syntax.GetLocation(), Origin: source)),
                IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } value }
                    => host.Flow(analysis).ReachingDefinitions(value) is [IParameterReferenceOperation input]
                        ? [new(owner, input.Parameter.OriginalDefinition)]
                        : CallGraph.Targets(host, value, analysis).Select(target => new Execution(owner, CallGraph.Node(target))),
                IInvocationOperation { TargetMethod: var method } call when IsInSource(method) && !method.IsIterator && !method.IsAsync
                    && (!call.IsVirtual || IsNonVirtual(method)) => [
                        new(owner, CallGraph.Node(method)),
                        .. call.Arguments.SelectMany(argument => argument.Parameter is { } slot && effects.IsEffect(argument.Value.Type)
                            ? Producers(argument.Value, host.Flow(analysis), analysis.CancellationToken).Select(source =>
                                new Execution(owner, Origin: source, Slot: slot.OriginalDefinition))
                            : []),
                        .. call.Arguments.SelectMany(argument => argument.Parameter is { Type.TypeKind: TypeKind.Delegate } slot
                            ? CallGraph.Targets(host, argument.Value, analysis).Select(target =>
                                new Execution(owner, CallGraph.Node(target), Slot: slot.OriginalDefinition))
                            : []),
                    ],
                IPropertyReferenceOperation { Property.GetMethod: { } getter } when IsInSource(getter) && IsNonVirtual(getter) && !IsWriteOnly(operation)
                    => [new(owner, CallGraph.Node(getter))],
                _ => [],
            };
        }

        private IEnumerable<Source> Producers(IOperation effect, DataFlow flow, CancellationToken token) {
            HashSet<IOperation> visited = [];
            HashSet<ISymbol> active = [with(SymbolEqualityComparer.Default)];
            ImmutableArray<Source> Summary(IMethodSymbol method)
                => _summaries.TryGetValue(method, out ImmutableArray<Source> known) ? known
                    : active.Add(method) && host.ReturnedValue(method, token) is { } value
                        ? _summaries.GetOrAdd(method, _ => [.. Sources(value, local: false)]) : [];

            IEnumerable<IOperation> Origins(IOperation value, bool local)
                => local && Root(value) == Root(effect) ? flow.ReachingDefinitions(value, effects.NarrowedOperand)
                    : TraverseBreadthFirst([value], step => Next(step) is { } next ? [next] : []).Where(step => Next(step) is null);

            IOperation? Next(IOperation value)
                => effects.NarrowedOperand(value) ?? value switch {
                    ITranslatedQueryOperation query => query.Operation,
                    IDelegateCreationOperation creation => creation.Target,
                    IConversionOperation { OperatorMethod: null } conversion => conversion.Operand,
                    _ => null,
                };

            IEnumerable<IOperation> Outputs(IOperation callback, bool local, bool awaits)
                => from origin in Origins(callback, local)
                   let body = origin is IMethodReferenceOperation method && IsNonVirtual(method.Method)
                       ? DeclaredOperations.Block(host.Declaration(method.Method, token)) : DeclaredOperations.Block(origin)
                   where body is not null
                   from step in body.Descendants(InSameFunction)
                   let asynchronous = origin is IAnonymousFunctionOperation { Symbol.IsAsync: true } or IMethodReferenceOperation { Method.IsAsync: true }
                   where awaits && asynchronous ? step is IAwaitOperation : step is IReturnOperation { ReturnedValue: not null }
                   select step is IAwaitOperation pending ? pending.Operation : ((IReturnOperation)step).ReturnedValue;

            IEnumerable<Source> Sources(IOperation input, bool local) {
                token.ThrowIfCancellationRequested();
                return Origins(input, local).Where(visited.Add).SelectMany(IEnumerable<Source> (origin) => origin switch {
                    IParameterReferenceOperation parameter => [new(Producer: null, parameter.Parameter)],
                    IInvocationOperation call when IsOneOf(call.TargetMethod, effects.AsyncLifts) && EffectCalls.Continuation(call) is { } callback
                        => from output in Outputs(callback, local, awaits: true)
                           from task in Origins(output, local)
                           let work = _tasks.ConfiguredTask(task) ?? task
                           where work is IInvocationOperation scheduled && IsOneOf(scheduled.TargetMethod, _schedules)
                           select new Source(work.Syntax.GetLocation(), Input: null),
                    IInvocationOperation call when IsOneOf(call.TargetMethod, _calls.Forwards) && Receiver(call) is { } source => Sources(source, local),
                    IInvocationOperation call when IsOneOf(call.TargetMethod, _calls.Binds) && Receiver(call) is { } source && EffectCalls.Continuation(call) is { } bind
                        => Sources(source, local).Concat(Outputs(bind, local, awaits: false).SelectMany(value => Sources(value, local))),
                    IPropertyReferenceOperation { Property.GetMethod: { } getter } read when IsInSource(getter) && IsNonVirtual(getter) && effects.IsEffect(read.Type)
                        => Summary(getter.OriginalDefinition),
                    IInvocationOperation { TargetMethod: var method } call when IsInSource(method) && IsNonVirtual(method) && effects.IsEffect(call.Type)
                        => Summary(method.OriginalDefinition).SelectMany(IEnumerable<Source> (item) => item.Input is { } parameter
                            && IsSame(parameter.ContainingSymbol, method) && Argument(call, parameter.Ordinal) is { } argument ? Sources(argument, local) : [item]),
                    _ => [],
                });
            }

            return Sources(effect, local: true);
        }

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Execution> facts, CompilationAnalysisContext end) {
            ILookup<ISymbol, Execution> calls = facts.Where(static fact => fact.Slot is null).ToLookup(static fact => fact.Owner, SymbolEqualityComparer.Default);
            ILookup<ISymbol, Execution> inputs = facts.Where(static fact => fact.Slot is not null).ToLookup(static ISymbol (fact) => fact.Slot!, SymbolEqualityComparer.Default);
            IEnumerable<ISymbol> roots = facts.Where(static fact => fact is { Target: null, Run: null, Slot: null }
                || fact.Owner is IMethodSymbol { MethodKind: MethodKind.StaticConstructor } or IFieldSymbol { IsStatic: true } or IPropertySymbol { IsStatic: true })
                .Select(static fact => fact.Owner);

            ImmutableHashSet<ISymbol> direct = TraverseBreadthFirst(roots, owner => calls[owner].Select(static fact => fact.Target).OfType<ISymbol>(),
                SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);
            ImmutableHashSet<ISymbol> reached = TraverseBreadthFirst(direct, owner => calls[owner].Concat(inputs[owner].Where(input => direct.Contains(input.Owner)))
                .Select(static fact => fact.Target).OfType<ISymbol>(), SymbolEqualityComparer.Default).ToImmutableHashSet(SymbolEqualityComparer.Default);

            Location? Producer(Source demand)
                => TraverseBreadthFirst([demand], source => source.Input is { } input
                    ? inputs[input].Where(call => reached.Contains(call.Owner)).Select(static call => call.Origin).OfType<Source>() : [])
                    .Select(static source => source.Producer).FirstOrDefault(static producer => producer is not null);

            return reached.SelectMany(owner => calls[owner]).Select(run =>
                        run is { Run: { SourceTree: { } tree } site, Origin: { } demand } && Producer(demand) is { } producer
                            ? Diagnostic.Create(Descriptors.BlockingInitializer, site, [producer], tree.GetText(end.CancellationToken).ToString(site.SourceSpan))
                            : null).OfType<Diagnostic>().GroupBy(static finding => finding.Location).Select(static group => group.First());
        }
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => LanguageExtSymbols.For(host) is { BlockingRuns.IsEmpty: false } effects ? [new AnalyzerAction.CompilationEnd(new Initializers(host, effects))] : [];
}
