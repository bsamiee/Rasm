using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.CSharp;

namespace Taraz.Analyzers.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AtomUnderLockRule() : CompilationStartAnalyzer(Descriptors.AtomUnderLock) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Mutations mutations = host.Table(static held => new Mutations(held));
        INamedTypeSymbol? gate = host.Type("T:System.Threading.Lock");
        INamedTypeSymbol? monitor = host.Type(typeof(Monitor));
        ImmutableArray<IMethodSymbol> scopes = Members(gate, "EnterScope");
        ImmutableArray<IMethodSymbol> enters = Members(monitor, nameof(Monitor.Enter));
        ImmutableArray<IMethodSymbol> exits = Members(monitor, nameof(Monitor.Exit));
        bool Fresh(IOperation value)
            => Stripped(value) is IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: { } held }
            && (held.SpecialType is SpecialType.System_Object || Same(held, gate));
        bool Unshared(IOperation value, int sites, CancellationToken token)
            => Fresh(value)
            || (Stripped(value) is ILocalReferenceOperation { Local: { RefKind: RefKind.None, DeclaringSyntaxReferences: [var declared] } local, SemanticModel: { } model }
                && model.GetOperation(declared.GetSyntax(token), token) is IVariableDeclaratorOperation { Initializer.Value: var initializer }
                && Fresh(initializer) && Extent(value).Syntax == Extent(initializer).Syntax
                && References(value, local).Take(sites + 1).Count() == sites);
        IOperation? Scoped(IOperation resource)
            => (resource is IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Initializer.Value: var initial }] }] } ? initial : resource)
                is IInvocationOperation { Instance: { } receiver } call && Among(call.TargetMethod, scopes)
                ? receiver
                : null;
        (IOperation Gate, int Sites, IEnumerable<IOperation> Body)? Protected(IOperation operation)
            => operation switch {
                ILockOperation locked => (locked.LockedValue, 1, [locked.Body]),
                IUsingOperation used when Scoped(used.Resources) is { } held => (held, 1, [used.Body]),
                IUsingDeclarationOperation { DeclarationGroup: var declaration, Parent: IBlockOperation block } used when Scoped(declaration) is { } held
                    => (held, 1, block.Operations.SkipWhile(step => step != used).Skip(1)),
                ITryOperation {
                    Catches.IsEmpty: true, Finally.Operations: [IExpressionStatementOperation { Operation: IInvocationOperation { Arguments: [var released] } exit }],
                    Parent: IBlockOperation block,
                } guarded
                    when Among(exit.TargetMethod, exits) && Stripped(released.Value) is ILocalReferenceOperation { Local: var held }
                    && block.Operations.TakeWhile(step => step != guarded).LastOrDefault()
                        is IExpressionStatementOperation { Operation: IInvocationOperation { Arguments: [var acquired] } enter }
                    && Among(enter.TargetMethod, enters) && Same(Variable(Stripped(acquired.Value)), held) => (released.Value, 2, [guarded.Body]),
                _ => null,
            };
        return host.Table(static held => new LanguageExtSymbols(held)).Atoms.IsEmpty ? [] : [new AnalyzerAction.Operation(
            [OperationKind.Lock, OperationKind.Using, OperationKind.UsingDeclaration, OperationKind.Try], (operation, analysis) => {
                if (Protected(operation) is (var held, var sites, var body) && Unshared(held, sites, analysis.CancellationToken)
                    && Reached(body, static step => step.ChildOperations.Where(static child => child is not (ILocalFunctionOperation or IAnonymousFunctionOperation)))
                        .OfType<IInvocationOperation>().FirstOrDefault(step => mutations.Mutated(step) is not null) is { } call)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.AtomUnderLock, call.Syntax.GetLocation(), [operation.Syntax.GetLocation()], call.Syntax));
            })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ReadThenSwapRule() : CompilationStartAnalyzer(Descriptors.ReadThenSwap) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        Mutations mutations = host.Table(static held => new Mutations(held));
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
        IEnumerable<(IOperation Value, bool Earlier)> Next((IOperation Value, bool Earlier) row, IInvocationOperation call, DataFlow flow)
            => row.Value switch {
                ILocalFunctionOperation or INameOfOperation => [],
                IAnonymousFunctionOperation function => [(function.Body, false)],
                ILocalReferenceOperation or IParameterReferenceOperation => flow.Definitions(row.Value)
                    .SelectMany(write => Assigning(write).Select(value => (value, row.Earlier || !call.Syntax.Span.Contains(write.Syntax.Span)))),
                var held => held.ChildOperations.Select(child => (child, row.Earlier)),
            };
        IOperation? Read(IInvocationOperation call, IOperation receiver, DataFlow flow)
            => Reached(
                    call.Arguments.Where(argument => argument.Value != receiver)
                        .Select(static argument => (argument.Value, Earlier: true)),
                    row => Next(row, call, flow))
                .Where(static row => row.Earlier)
                .Select(static row => row.Value)
                .FirstOrDefault(value => mutations.Observed(value) is { } cell && Shared(cell, receiver, flow));
        return package.Atoms.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. mutations.Writes], (operation, analysis) => {
            if (operation is IInvocationOperation call && mutations.Mutated(call) is { } receiver && !Transacted(call, receiver)
                && Read(call, receiver, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } read)
                analysis.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.ReadThenSwap, call.Syntax.GetLocation(), [read.Syntax.GetLocation()], receiver.Syntax, read.Syntax, call.TargetMethod.Name));
        })];
    }
}
