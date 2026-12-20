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
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation call } => IsOneOf(call.TargetMethod, lockCalls),
                _ => false,
            };
        bool IsUnsharedLocal(IOperation gate, CancellationToken cancellation)
            => SkipConversions(gate) is ILocalReferenceOperation { Local: { RefKind: RefKind.None } local }
            && host.Declaration(local, cancellation, gate.SemanticModel) is IVariableDeclaratorOperation declaration
            && References(gate, local).Where(static read => !IsInside<INameOfOperation>(read)).ToImmutableArray() is var reads
            && (declaration.Initializer is { Value: var initial }
                ? IsNewGate(initial) && reads.All(read => IsLocked(read) && ContainingBody(read) == ContainingBody(declaration))
                : reads.Where(IsWrite).ToImmutableArray() is [var write]
                    && write.Parent is ISimpleAssignmentOperation { Target: var target, Value: var assigned } && target == write
                    && IsNewGate(assigned) && ContainingBody(write) == ContainingBody(declaration)
                    && reads.Where(read => read != write).All(read => IsLocked(read) && ContainingBody(read) == ContainingBody(declaration)));
        IEnumerable<Diagnostic> Find(IOperation? gate, CancellationToken cancellation)
            => gate is not null && (IsNewGate(gate) || IsUnsharedLocal(gate, cancellation))
                ? [Diagnostic.Create(Descriptors.UnsharedGate, gate.Syntax.GetLocation(), gate.Syntax)]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.Lock], (operation, analysis) => Find(((ILockOperation)operation).LockedValue, analysis.CancellationToken)),
            new AnalyzerAction.MemberReference(acquires, (operation, analysis) => Find(operation is IInvocationOperation call ? Receiver(call) : null, analysis.CancellationToken)),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ReadThenSwapRule() : CompilationStartAnalyzer(Descriptors.ReadThenSwap) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        INamedTypeSymbol? reference = host.Type("T:LanguageExt.Ref`1");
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
            => IsSame(receiver.Type, reference)
            && CallGraph.EnclosingFunction(call) is IAnonymousFunctionOperation function
            && SourceOperations.DelegateArgument(function) is { Parent: IInvocationOperation transaction } && IsOneOf(transaction.TargetMethod, package.Transactions);
        IOperation? EarlierRead(IInvocationOperation call, IOperation receiver, DataFlow flow, CancellationToken token) {
            ImmutableArray<IAnonymousFunctionOperation> transitions = [.. call.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()];
            bool replacesValue = call.TargetMethod.Name is "Clear" or "writeIO"
                || (transitions is [{ Symbol.Parameters: [.., var current], Body: var transition }]
                    && !transition.Descendants().Any(operation => IsSame(Variable(operation), current)));
            bool ReadsCurrent(IOperation value)
                => transitions is [{ Symbol.Parameters: [.., var current] }] && value.DescendantsAndSelf().Any(operation => IsSame(Variable(operation), current));
            bool ReadsReceiver(IOperation value) => mutations.CellRead(value) is { } cell && flow.SameOrigin(cell, receiver, IsStable);
            bool IsOutsideCall(IOperation operation) => !call.Syntax.Span.Contains(operation.Syntax.Span);
            IEnumerable<(IOperation Value, bool IsEarlier)> Sources((IOperation Value, bool IsEarlier) result)
                => result.Value switch {
                    { } read when package.BoundSource(read, token) is { } source && IsOutsideCall(source)
                        && (mutations.CellRead(source) is not null || !package.IsEffect(source.Type)) => [(source, true)],
                    ILocalFunctionOperation or INameOfOperation => [],
                    IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                        when ReadsCurrent(left) != ReadsCurrent(right) => [(ReadsCurrent(left) ? left : right, result.IsEarlier)],
                    IAnonymousFunctionOperation function => [(function.Body, false)],
                    ILocalReferenceOperation or IParameterReferenceOperation
                        => from write in flow.Definitions(result.Value)
                           from value in AssignedValues(write)
                           select (value, result.IsEarlier || IsOutsideCall(write)),
                    var operation => operation.ChildOperations.Select(child => (child, result.IsEarlier)),
                };
            IOperation? DisposedRead()
                => Root(call).Descendants()
                    .Where(step => step.Syntax.SpanStart >= call.Syntax.Span.End
                        && ((step is IInvocationOperation { TargetMethod: var invoked } && runtime.IsDispose(invoked))
                            || (step is IMethodReferenceOperation { Method: var referenced } && runtime.IsDispose(referenced))))
                    .Select(CallGraph.Instance).OfType<IOperation>()
                    .SelectMany(instance => flow.ReachingDefinitions(instance, value => value switch {
                        _ when mutations.CellRead(value) is not null => null,
                        _ when package.BoundSource(value, token) is { } source => source,
                        IInvocationOperation inner => Receiver(inner),
                        IMemberReferenceOperation { Instance: var owner } => owner,
                        IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var collection } } => collection,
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
