using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OpenHostStateRule() : CompilationStartAnalyzer(Descriptors.OpenHostState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        EffectSdk effects = host.Table(static held => new EffectSdk(held));

        ImmutableHashSet<ISymbol> closings = [with(SymbolEqualityComparer.Default), .. sdk.Closes.Values];

        static bool SameReceiver(DataFlow flow, IOperation? left, IOperation? right)
            => flow.SameOrigin(left, right, static property => !IsInSource(property));

        static IOperation? Instance(IOperation held)
            => held switch {
                IInvocationOperation call => call.Instance,
                IMemberReferenceOperation reference => reference.Instance,
                _ => null,
            };

        static bool Reads(DataFlow flow, IPropertyReferenceOperation property, IOperation value)
            => Stripped(value) is IPropertyReferenceOperation read && Same(property.Property, read.Property) && SameReceiver(flow, property.Instance, read.Instance);

        static bool Restores(DataFlow flow, ISimpleAssignmentOperation open, IPropertyReferenceOperation property, ISimpleAssignmentOperation write)
            => Reads(flow, property, write.Target) && flow.ReachingDefinitions(write.Value) is { IsEmpty: false } origins
            && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: true }
                ? flow.Guarded(open, (condition, enabled) => enabled && Reads(flow, property, condition))
                : Reads(flow, property, origin) && flow.Before(open, held => held.Syntax == origin.Syntax) is ( { IsEmpty: false }, false));

        bool Leaks(DataFlow flow, IOperation open, ISymbol close) {
            bool undo = open is IInvocationOperation record && Among(record.TargetMethod, sdk.UndoRecords);
            bool Serial(IOperation value) => flow.ReachingDefinitions(value) is [var source] && source.Syntax == open.Syntax;
            bool Rejected(IOperation condition, bool outcome)
                => DataFlow.UndoState(condition, outcome) is (var value, false) && Serial(value);
            bool Nested(IOperation held)
                => open is IInvocationOperation start && held is IInvocationOperation next
                    && sdk.Closes.TryGetValue(Declaration(next.TargetMethod), out ISymbol? release) && Same(close, release)
                    && SameReceiver(flow, start.Instance, next.Instance);
            bool Closed(IOperation held)
                => (open, held) switch {
                    (ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property } assignment, ISimpleAssignmentOperation write)
                        => Restores(flow, assignment, property, write),
                    (IInvocationOperation start, IInvocationOperation end) when Same(end.TargetMethod, close)
                        => SameReceiver(flow, start.Instance, end.Instance)
                        && (!undo || (Argument(end, 0) is { } serial && Serial(serial))),
                    _ => false,
                };

            return undo ? flow.Escapes(open, Closed, rejected: Rejected)
                : Among(close.ContainingType, sdk.Streams) ? flow.Exits(open, Closed, Nested)
                : flow.Escapes(open, Closed, open is IInvocationOperation ? Nested : null);
        }

        bool Runs(IMethodSymbol method, int opening, int closing, bool explicitly, CancellationToken cancellation) {
            IMethodSymbol held = (method.PartialImplementationPart ?? method).OriginalDefinition;
            return held.DeclaringSyntaxReferences.Select(declared => host.Operation(declared.GetSyntax(cancellation), cancellation)).OfType<IOperation>().All(code
                => code.Descendants().Any(Closes) && (code is not IMethodBodyOperation { Parent: null } body || code.Descendants().OfType<IInvocationOperation>()
                    .Where(call => call.Instance is { } called && Same(Variable(called), held.Parameters[opening])
                        && !Inside<IAnonymousFunctionOperation>(call) && !Inside<ILocalFunctionOperation>(call))
                    .All(call => host.Flow(call, ControlFlowGraph.Create(body, cancellation), cancellation) is var flow
                        && !(explicitly ? flow.Exits(call, Settles) : flow.Escapes(call, Settles)))));

            bool Closes(IOperation step) => Same(Variable(step), held.Parameters[closing]);
            bool Settles(IOperation step) => Closes(step) || (step is IAnonymousFunctionOperation function && function.Body.Descendants().Any(Closes));
        }

        bool Deferred(DataFlow flow, IOperation found, ISymbol close, CancellationToken cancellation) {
            return Ancestor<IOperation>(found, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) is IAnonymousFunctionOperation lambda
                && Consumer(lambda) is IDelegateCreationOperation made
                && Consumer(made) is IArgumentOperation { Parameter: { } opening, Parent: IInvocationOperation { TargetMethod: var taker } call } argument
                && (Among(taker, effects.Lifts)
                    || call.Arguments.Any(other => other != argument && other.Parameter is { } closing && other.Value.DescendantsAndSelf().Any(Ends)
                        && (effects.Releasing(call, closing) || (Stripped(other.Value) is IDelegateCreationOperation
                            && Runs(taker, opening.Ordinal, closing.Ordinal, Among(close.ContainingType, sdk.Streams), cancellation)))));

            bool Ends(IOperation step)
                => Same(Target(step), close) && (SameReceiver(flow, Instance(found), Instance(step))
                    || Instance(step)?.DescendantsAndSelf().Any(static part => Variable(part) is IParameterSymbol {
                        ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction }
                    }) is true);
        }

        bool Drawing(IOperation found, ISymbol container, DataFlow flow, ImmutableArray<ISymbol> callbacks)
            => container is IMethodSymbol { IsOverride: true } method && Overridden(method).Any(held => Among(held, callbacks))
            && found is IInvocationOperation { Instance: { } pipeline } && !Inside<IAnonymousFunctionOperation>(found) && !Inside<ILocalFunctionOperation>(found)
            && flow.ReachingDefinitions(pipeline) is [IPropertyReferenceOperation { Instance: { } receiver } property]
            && Among(property.Property, sdk.DrawPipeline) && flow.ReachingDefinitions(receiver) is [IParameterReferenceOperation argument]
            && Same(argument.Parameter.ContainingSymbol, method);

        static Diagnostic Missing(IOperation open, ISymbol member, ISymbol close)
            => Diagnostic.Create(Descriptors.OpenHostState, open.Syntax.GetLocation(), Label(member), Label(close));

        static int Least(DataFlow flow, IOperation start, ImmutableArray<IInvocationOperation> pops, int limit) {
            bool Pops(IOperation held) => pops.Any(pop => pop.Syntax == held.Syntax);
            return limit is 0 || flow.Exits(start, Pops) ? 0
                : 1 + pops.Where(pop => flow.Reaches(start, pop, Pops)).Select(pop => Least(flow, pop, pops, limit - 1)).DefaultIfEmpty(0).Min();
        }

        (IOperation Earlier, IOperation Later)? Step(IOperation held)
            => Stripped(held) switch {
                ITranslatedQueryOperation { Operation: var query } => Step(query),
                IBinaryOperation { LeftOperand: var earlier, RightOperand: var later, OperatorMethod: var sequence } when Among(sequence, effects.Sequences) => (earlier, later),
                IInvocationOperation bind when Among(bind.TargetMethod, effects.Binds) && Receiver(bind) is { } earlier
                    && Argument(bind, bind.Instance is null ? 1 : 0) is { } next && Lambda(next) is { } follow && Sole(follow.Body) is { } later
                    => (earlier, later),
                _ => null,
            };

        ImmutableArray<IOperation> Steps(IOperation held) => Step(held) is (var earlier, var later) ? [.. Steps(earlier), .. Steps(later)] : [held];

        IEnumerable<IOperation> Run(DataFlow flow, IOperation source)
            => flow.ReachingDefinitions(source).SelectMany(IEnumerable<IOperation> (origin) => origin switch {
                IInvocationOperation { Arguments: [var lifted] } lift when Among(lift.TargetMethod, effects.Lifts) => Run(flow, lifted.Value),
                IAnonymousFunctionOperation { Body: var body } when Sole(body) is { } step => Run(flow, step),
                IInvocationOperation or IMethodReferenceOperation => [origin],
                _ => [],
            });

        IEnumerable<Diagnostic> Closings(DataFlow flow, IEnumerable<IOperation> opens, IOperation site, IOperation release)
            => from open in opens
               from close in Target(open) is { } member && sdk.Closes.TryGetValue(Declaration(member), out ISymbol? paired) ? [paired] : Array.Empty<ISymbol>()
               from end in Run(flow, release)
               where Same(Target(end), close) && SameReceiver(flow, Instance(open), Instance(end))
               select Missing(site, Target(open)!, close);

        IEnumerable<Diagnostic> Separated(DataFlow flow, ImmutableArray<IOperation> earlier, ImmutableArray<IOperation> later, bool masked) {
            bool Scoped(IOperation step) => flow.ReachingDefinitions(step) is [IInvocationOperation use] && Among(use.TargetMethod, effects.Uses)
                && use.TargetMethod.TypeArguments is [var resource] && Same(resource, effects.Unit);
            return [
                .. from opening in earlier.Select((step, index) => (Step: step, After: earlier.Length - index - 1))
                   from closing in later.Select((step, index) => (Step: step, Before: index))
                   let apart = opening.After + closing.Before > 0
                   from release in flow.ReachingDefinitions(closing.Step).OfType<IInvocationOperation>()
                   from ended in release.Arguments.Where(argument => argument.Parameter is { } parameter && effects.Releasing(release, parameter) && (apart || !masked))
                       .Select(static argument => argument.Value).Concat(apart ? [release] : [])
                   from finding in Closings(flow, Run(flow, opening.Step), release, ended)
                   select finding,
                .. from step in earlier.Any(Scoped) ? later.Where(Scoped).Take(1) : []
                   from use in flow.ReachingDefinitions(step).OfType<IInvocationOperation>()
                   from finding in Argument(use, 0) is { } acquire && Argument(use, 1) is { } release ? Closings(flow, Run(flow, acquire), use, release) : []
                   select finding,
            ];
        }

        bool Unended(DataFlow flow, IOperation encoder) {
            bool Made(IOperation held) => flow.ReachingDefinitions(held).Any(origin => origin.Syntax == encoder.Syntax);
            bool Ends(IOperation held)
                => (held is IInvocationOperation { Instance: { } ended, TargetMethod: var method } && Fulfills(method, member => Same(member, sdk.EndEncoding)) && Made(ended))
                || Handed(held, read => Variable(read) is not null && Made(read));
            bool Absent(IOperation condition, bool outcome)
                => condition switch {
                    IIsNullOperation { Operand: var tested } => outcome && Made(tested),
                    IIsPatternOperation { Value: var tested, Pattern: var pattern } => Unmatched(pattern, outcome) && Made(tested),
                    _ => DataFlow.Compared(condition, []) is (var left, var right, var equal) && outcome == equal
                        && ((Null(left) && Made(right)) || (Null(right) && Made(left))),
                };
            return !Handed(encoder, static _ => true) && flow.Escapes(encoder, Ends, rejected: Absent);

            static bool Unmatched(IPatternOperation pattern, bool outcome)
                => pattern switch {
                    INegatedPatternOperation { Pattern: var negated } => Unmatched(negated, !outcome),
                    IConstantPatternOperation => outcome,
                    _ => !outcome,
                };
        }

        return [
            new AnalyzerAction.MemberReference([.. sdk.Closes.Keys], (found, analysis) => {
                if (Target(found) is { } member && sdk.Closes.TryGetValue(Declaration(member), out ISymbol? close)
                    && (found is IInvocationOperation || (found.Parent is ISimpleAssignmentOperation write && write.Target == found))
                    && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && !Deferred(flow, found, close, analysis.CancellationToken)
                    && (found switch {
                        IInvocationOperation call when !Drawing(call, analysis.ContainingSymbol, flow, sdk.BeforeDraw) => (IOperation)call,
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation set } property when flow.ReachingDefinitions(set.Value) is { IsEmpty: false } origins
                            && origins.All(static held => held.ConstantValue is { HasValue: true, Value: false })
                            && !flow.Guarded(set, (condition, enabled) => !enabled && Reads(flow, property, condition)) => set,
                        _ => null,
                    }) is { } open && ((open is IInvocationOperation undo && Among(member, sdk.UndoRecords) && Discarded(undo)) || Leaks(flow, open, close)))
                    analysis.ReportDiagnostic(Missing(open, member, close));
            }),
            new AnalyzerAction.SymbolStart(scope => {
                if (scope.Symbol is INamedTypeSymbol owner && sdk.Conduit is { } conduit && Derives(owner, conduit)) {
                    ConcurrentBag<(ISymbol Close, bool Always, Diagnostic Finding)> opened = [];
                    ConcurrentBag<(ISymbol Close, int Least, int Written)> closed = [];
                    scope.RegisterOperationBlockAction(analysis => {
                        if (analysis.OwningSymbol is not IMethodSymbol { IsOverride: true } method || !Same(method.ContainingType, owner)
                            || analysis.OperationBlocks.FirstOrDefault(static block => block is IBlockOperation or IMethodBodyOperation) is not { } body
                            || body.Descendants().OfType<IInvocationOperation>().Where(call
                                => sdk.Closes.ContainsKey(Declaration(call.TargetMethod)) || closings.Contains(Declaration(call.TargetMethod)))
                                .ToImmutableArray() is not { IsEmpty: false } calls)
                            return;

                        DataFlow flow = host.Flow(body, analysis.GetControlFlowGraph(body), analysis.CancellationToken);
                        IOperation entry = body.Descendants().First(static held
                            => held.ChildOperations.Count is 0 && !Inside<IAnonymousFunctionOperation>(held) && !Inside<ILocalFunctionOperation>(held));
                        foreach (IInvocationOperation call in calls)
                            if (sdk.Closes.TryGetValue(Declaration(call.TargetMethod), out ISymbol? close) && Drawing(call, method, flow, sdk.BeforeDraw) && Leaks(flow, call, close))
                                opened.Add((close, !flow.Exits(entry, held => held.Syntax == call.Syntax), Missing(call, call.TargetMethod, close)));
                        foreach (IGrouping<ISymbol, IInvocationOperation> pops in calls
                            .Where(call => closings.Contains(Declaration(call.TargetMethod)) && Drawing(call, method, flow, sdk.AfterDraw))
                            .GroupBy(static call => Declaration(call.TargetMethod), SymbolEqualityComparer.Default))
                            closed.Add((pops.Key, Least(flow, entry, [.. pops], pops.Count()), pops.Count()));
                    });
                    scope.RegisterSymbolEndAction(end => {
                        foreach (Diagnostic finding in
                            from pushes in opened.GroupBy(static row => row.Close, SymbolEqualityComparer.Default)
                            let pops = closed.Where(row => Same(row.Close, pushes.Key)).ToImmutableArray()
                            let always = pushes.Count(static row => row.Always)
                            from finding in pushes.Where(static row => row.Always).Select(static row => row.Finding)
                                .OrderByDescending(static finding => finding.Location.SourceSpan.Start).Skip(pops.Sum(static row => row.Least))
                                .Concat(pops.Sum(static row => row.Written) > always ? [] : pushes.Where(static row => !row.Always).Select(static row => row.Finding))
                            select finding)
                            end.ReportDiagnostic(finding);
                    });
                }
            }),
            new AnalyzerAction.MemberReference([.. effects.Sequences, .. effects.Binds], (found, analysis) => {
                if (Step(found) is (var earlier, var later)
                    && Root(found).Descendants().Any(held => Target(held) is { } member && sdk.Closes.ContainsKey(Declaration(member))))
                    foreach (Diagnostic finding in Separated(
                        host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), Steps(earlier), Steps(later),
                        Ancestor<IInvocationOperation>(found, call => Among(call.TargetMethod, effects.Masks)) is not null))
                        analysis.ReportDiagnostic(finding);
            }),
            new AnalyzerAction.MemberReference(sdk.Encoders, (found, analysis) => {
                if (found is IInvocationOperation or IPropertyReferenceOperation && Target(found) is { } member && sdk.EndEncoding is { } end
                    && Unended(host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken), found))
                    analysis.ReportDiagnostic(Missing(found, member, end));
            }),
        ];
    }
}
