using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsharedGateRule() : CompilationStartAnalyzer(Descriptors.UnsharedGate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? lockType = host.Type("T:System.Threading.Lock");
        string monitor = $"O:{typeof(Monitor).FullName}";
        ImmutableArray<ISymbol> acquires = host.Members(
            "O:System.Threading.Lock.Enter", "O:System.Threading.Lock.TryEnter", "O:System.Threading.Lock.EnterScope",
            $"{monitor}.{nameof(Monitor.Enter)}", $"{monitor}.{nameof(Monitor.TryEnter)}");
        ImmutableArray<ISymbol> lockCalls = [.. acquires, .. host.Members("O:System.Threading.Lock.Exit", $"{monitor}.{nameof(Monitor.Exit)}")];
        bool IsNewGate(IOperation value)
            => SkipConversions(value) is IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: { } type }
            && (type.SpecialType is SpecialType.System_Object || IsSame(type, lockType));
        bool IsLocked(IOperation read)
            => ExplicitParent(read) switch {
                ILockOperation => true,
                IInvocationOperation call => IsOneOf(call.TargetMethod, lockCalls),
                IArgumentOperation { Parent: IInvocationOperation call } => IsOneOf(call.TargetMethod, lockCalls),
                _ => false,
            };
        IEnumerable<Diagnostic> Find(IOperation? gate)
            => gate is not null
                && (IsNewGate(gate)
                    || (SkipConversions(gate) is ILocalReferenceOperation { Local: { RefKind: RefKind.None } local }
                        && Root(gate).Descendants().OfType<IVariableDeclaratorOperation>().FirstOrDefault(declaration => IsSame(declaration.Symbol, local))
                            is { Initializer.Value: var initial } declaration
                        && IsNewGate(initial) && References(gate, local).All(read => IsLocked(read) && ContainingBody(read) == ContainingBody(declaration))))
                ? [Diagnostic.Create(Descriptors.UnsharedGate, gate.Syntax.GetLocation(), gate.Syntax)]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.Lock], (operation, _) => Find(((ILockOperation)operation).LockedValue)),
            new AnalyzerAction.MemberReference(acquires, (operation, _) => Find(operation is IInvocationOperation call ? Receiver(call) : null)),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ReadThenSwapRule() : CompilationStartAnalyzer(Descriptors.ReadThenSwap) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        Mutations mutations = host.Table(static start => new Mutations(start));
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        static bool IsStable(IPropertySymbol property) => property is { IsReadOnly: true, GetMethod: { } getter } && IsNonVirtual(getter) && HasBackingField(property);
        static IEnumerable<IOperation> AssignedValues(IOperation write)
            => write switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } => [value],
                ICompoundAssignmentOperation assignment => [assignment.Target, assignment.Value],
                IAssignmentOperation { Value: var value } => [value],
                _ => [],
            };
        bool IsInTransaction(IInvocationOperation call, IOperation receiver)
            => IsSame(receiver.Type, package.Ref)
            && FirstAncestor<IOperation>(call, static ancestor => ancestor is IAnonymousFunctionOperation or ILocalFunctionOperation)
                is IAnonymousFunctionOperation { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation transaction } } }
            && IsOneOf(transaction.TargetMethod, package.Transactions);
        IOperation? EarlierRead(IInvocationOperation call, IOperation receiver, DataFlow flow, CancellationToken token) {
            bool replacesValue = call.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>().ToImmutableArray()
                is [{ Symbol.Parameters: [var current], Body: var transition }] && !transition.Descendants().Any(operation => IsSame(Variable(operation), current));
            bool ReadsReceiver(IOperation value) => mutations.CellRead(value) is { } cell && flow.SameOrigin(cell, receiver, IsStable);
            bool IsOutsideCall(IOperation operation) => !call.Syntax.Span.Contains(operation.Syntax.Span);
            IEnumerable<(IOperation Value, bool IsEarlier)> Sources((IOperation Value, bool IsEarlier) result)
                => result.Value switch {
                    { } read when replacesValue && package.BoundSource(read, token) is { } source && (mutations.CellRead(source) is not null || !package.IsEffect(source.Type))
                        => [(source, result.IsEarlier || IsOutsideCall(source))],
                    ILocalFunctionOperation or INameOfOperation => [],
                    IAnonymousFunctionOperation function => [(function.Body, false)],
                    ILocalReferenceOperation or IParameterReferenceOperation
                        => from write in flow.Definitions(result.Value)
                           from value in AssignedValues(write)
                           select (value, result.IsEarlier || IsOutsideCall(write)),
                    var operation => operation.ChildOperations.Select(child => (child, result.IsEarlier)),
                };
            IOperation? DisposedRead()
                => Root(call).Descendants().OfType<IInvocationOperation>()
                    .Where(step => step.Syntax.SpanStart >= call.Syntax.Span.End && step.Instance is not null && runtime.IsDispose(step.TargetMethod))
                    .SelectMany(step => flow.ReachingDefinitions(step.Instance!, value => value switch {
                        _ when mutations.CellRead(value) is not null => null,
                        _ when package.BoundSource(value, token) is { } source => source,
                        IInvocationOperation inner => Receiver(inner),
                        IMemberReferenceOperation { Instance: var instance } => instance,
                        IForEachLoopOperation { Collection: var collection } => collection,
                        _ => null,
                    }))
                    .FirstOrDefault(origin => origin.Syntax.Span.End <= call.Syntax.SpanStart && ReadsReceiver(origin));
            return TraverseBreadthFirst(call.Arguments.Where(argument => argument.Value != receiver).Select(static argument => (argument.Value, IsEarlier: true)), Sources)
                .Where(static result => result.IsEarlier).Select(static result => result.Value).FirstOrDefault(ReadsReceiver)
                ?? (replacesValue ? DisposedRead() : null);
        }

        return [
            new AnalyzerAction.MemberReference([.. mutations.CellWrites], (operation, analysis) =>
                operation is IInvocationOperation call && mutations.CellWritten(call) is { } receiver && !IsInTransaction(call, receiver)
                && EarlierRead(call, receiver, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), analysis.CancellationToken) is { } read
                    ? [Diagnostic.Create(Descriptors.ReadThenSwap, call.Syntax.GetLocation(), [read.Syntax.GetLocation()], receiver.Syntax, read.Syntax, call.TargetMethod.Name)]
                    : []),
        ];
    }
}
