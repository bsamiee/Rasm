using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsharedGateRule() : CompilationStartAnalyzer(Descriptors.UnsharedGate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? gate = host.Type("T:System.Threading.Lock");
        INamedTypeSymbol? monitor = host.Type(typeof(Monitor));
        ImmutableArray<IMethodSymbol> takes = [
            .. Members(gate, "Enter", "TryEnter", "EnterScope"), .. Members(monitor, nameof(Monitor.Enter), nameof(Monitor.TryEnter)),
        ];
        ImmutableArray<IMethodSymbol> uses = [.. takes, .. Members(gate, "Exit"), .. Members(monitor, nameof(Monitor.Exit))];
        bool Fresh(IOperation value)
            => Stripped(value) is IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: { } made }
            && (made.SpecialType is SpecialType.System_Object || Same(made, gate));
        bool Locks(IOperation read)
            => (Consumer(read) is IArgumentOperation { Parent: { } call } ? call : Consumer(read)) switch {
                ILockOperation => true,
                IInvocationOperation { TargetMethod: var taken } => Among(taken, uses),
                _ => false,
            };
        bool Unshared(IOperation value)
            => Fresh(value)
            || (Stripped(value) is ILocalReferenceOperation { Local: { RefKind: RefKind.None } local }
                && Root(value).Descendants().OfType<IVariableDeclaratorOperation>().FirstOrDefault(row => Same(row.Symbol, local)) is { Initializer.Value: var initial } declared
                && Fresh(initial) && References(value, local).All(read => Locks(read) && Extent(read) == Extent(declared)));
        void Report(IOperation taken, OperationAnalysisContext analysis) {
            if (Unshared(taken)) analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.UnsharedGate, taken.Syntax.GetLocation(), taken.Syntax));
        }

        return [
            new AnalyzerAction.Operation([OperationKind.Lock], (found, analysis) => Report(((ILockOperation)found).LockedValue, analysis)),
            new AnalyzerAction.MemberReference([.. takes], (found, analysis) => {
                if (found is IInvocationOperation call && Receiver(call) is { } taken) Report(taken, analysis);
            }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ReadThenSwapRule() : CompilationStartAnalyzer(Descriptors.ReadThenSwap) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        Mutations mutations = host.Table(static held => new Mutations(held));
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        static bool Stable(ISymbol member)
            => member is IFieldSymbol { IsReadOnly: true }
            || (member is IPropertySymbol { IsReadOnly: true, GetMethod: { } getter } property && FixedDispatch(getter)
                && property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property)));
        static IEnumerable<IOperation> Assigning(IOperation write)
            => write switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } => [value],
                ICompoundAssignmentOperation assignment => [assignment.Target, assignment.Value],
                IAssignmentOperation { Value: var value } => [value],
                _ => [],
            };
        bool Transacted(IInvocationOperation call, IOperation receiver)
            => Same(receiver.Type, package.Ref)
            && Ancestor<IOperation>(call, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation)
                is IAnonymousFunctionOperation { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation transaction } } }
            && Among(transaction.TargetMethod, package.Transactions);
        bool Shared(IOperation? first, IOperation? second, DataFlow flow)
            => (first is null ? null : Stripped(first), second is null ? null : Stripped(second)) switch {
                (null, null) => true,
                (IMemberReferenceOperation left, IMemberReferenceOperation right) when Same(left.Member, right.Member) && Stable(left.Member)
                    => Shared(left.Instance, right.Instance, flow),
                (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: var left },
                    IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: var right }) => Same(left, right),
                ( { } left, { } right) when Variable(left) is not null && Variable(right) is not null
                    && flow.ReachingDefinitions(left) is [var origin] && flow.ReachingDefinitions(right) is [var target]
                    => (origin, target) switch {
                        (IParameterReferenceOperation { Parameter.RefKind: RefKind.None } source, IParameterReferenceOperation sink) => Same(source.Parameter, sink.Parameter),
                        (ILocalReferenceOperation or IParameterReferenceOperation or IFlowCaptureReferenceOperation, _) => false,
                        _ => origin.Syntax.SyntaxTree == target.Syntax.SyntaxTree && origin.Syntax.Span == target.Syntax.Span,
                    },
                _ => false,
            };
        static bool Replaces(IInvocationOperation call)
            => call.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>().ToImmutableArray()
                    is [{ Symbol.Parameters: [var current], Body: var next }]
                && !next.Descendants().Any(held => Same(Variable(held), current));
        IOperation? Yielded(IOperation read, CancellationToken token)
            => package.Bound(read, token) is { } source && (mutations.Observed(source) is not null || !package.Effect(source.Type)) ? source : null;
        IEnumerable<(IOperation Value, bool Earlier)> Next((IOperation Value, bool Earlier) row, IInvocationOperation call, bool replaces, DataFlow flow, CancellationToken token)
            => row.Value switch {
                { } read when replaces && Yielded(read, token) is { } source => [(source, row.Earlier || !call.Syntax.Span.Contains(source.Syntax.Span))],
                ILocalFunctionOperation or INameOfOperation => [],
                IAnonymousFunctionOperation function => [(function.Body, false)],
                ILocalReferenceOperation or IParameterReferenceOperation => flow.Definitions(row.Value)
                    .SelectMany(write => Assigning(write).Select(value => (value, row.Earlier || !call.Syntax.Span.Contains(write.Syntax.Span)))),
                var held => held.ChildOperations.Select(child => (child, row.Earlier)),
            };
        IOperation? Released(IInvocationOperation call, IOperation receiver, DataFlow flow, CancellationToken token)
            => Root(call).Descendants().OfType<IInvocationOperation>()
                .Where(step => step.Syntax.SpanStart >= call.Syntax.Span.End && step.Instance is not null && runtime.Frees(step.TargetMethod))
                .SelectMany(step => flow.ReachingDefinitions(step.Instance!, held => mutations.Observed(held) is not null ? null : package.Bound(held, token) ?? held switch {
                    IInvocationOperation inner => Receiver(inner),
                    IMemberReferenceOperation { Instance: var owner } => owner,
                    IForEachLoopOperation { Collection: var items } => items,
                    _ => null,
                }))
                .FirstOrDefault(origin => origin.Syntax.Span.End <= call.Syntax.SpanStart && mutations.Observed(origin) is { } cell && Shared(cell, receiver, flow));
        IOperation? Read(IInvocationOperation call, IOperation receiver, bool replaces, DataFlow flow, CancellationToken token)
            => Reached(
                    call.Arguments.Where(argument => argument.Value != receiver)
                        .Select(static argument => (argument.Value, Earlier: true)),
                    row => Next(row, call, replaces, flow, token))
                .Where(static row => row.Earlier)
                .Select(static row => row.Value)
                .FirstOrDefault(value => mutations.Observed(value) is { } cell && Shared(cell, receiver, flow))
                ?? (replaces ? Released(call, receiver, flow, token) : null);
        return package.Atoms.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. mutations.Writes], (operation, analysis) => {
            if (operation is IInvocationOperation call && mutations.Mutated(call) is { } receiver && !Transacted(call, receiver)
                && Read(call, receiver, Replaces(call), host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), analysis.CancellationToken) is { } read)
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.ReadThenSwap, call.Syntax.GetLocation(), [read.Syntax.GetLocation()], receiver.Syntax, read.Syntax, call.TargetMethod.Name));
        })];
    }
}
