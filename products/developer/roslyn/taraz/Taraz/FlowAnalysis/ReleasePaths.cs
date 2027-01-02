using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ReleasePaths(CompilationStart host) {
    private sealed record Step(IMethodSymbol Method, bool? Argument, bool Finalizing, IInvocationOperation? Incoming = null);

    private readonly ImmutableArray<ISymbol> _disposals = host.Members("M:System.IDisposable.Dispose", "M:System.IAsyncDisposable.DisposeAsync");
    private readonly ImmutableArray<ISymbol> _yield = host.Members("M:System.Threading.Tasks.Task.Yield");
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Step>> _paths = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<IOperation, ControlFlowGraph> _graphs = new();

    internal bool Reaches(IMethodSymbol method, IOperation site, Func<DataFlow> flow, CancellationToken token, bool finalizing = false,
        Func<IInvocationOperation, DataFlow, bool>? protectedCall = null)
        => _paths.GetOrAdd(method.ContainingType, type => Paths((INamedTypeSymbol)type, token))
            .Any(step => (!finalizing || step.Finalizing) && IsSame(step.Method, method) && Feasible(site, step, flow())
                && (protectedCall is null || step.Incoming is not { } call || !protectedCall(call, Flow(call, token))));

    private DataFlow Flow(IOperation operation, CancellationToken token)
        => host.Flow(operation, _graphs.GetOrAdd(Root(operation), root => ControlFlowGraph.Create((IMethodBodyOperation)root, token)), token);

    private ImmutableArray<Step> Paths(INamedTypeSymbol owner, CancellationToken token) {
        ImmutableArray<ITypeSymbol> chain = [.. BaseTypesAndSelf(owner)];

        static bool OverridesRelease(IMethodSymbol method)
            => method is { IsOverride: true, ReturnsVoid: true, Parameters: [{ Type.SpecialType: SpecialType.System_Boolean }] }
            && OverriddenMembersAndSelf(method).Last() is { Name: nameof(IDisposable.Dispose) } contract && !IsInSource(contract)
            && contract.ContainingType.AllInterfaces.Any(static type => type.SpecialType is SpecialType.System_IDisposable);

        IEnumerable<Step> roots = from type in chain
                                  where IsInSource(type)
                                  from method in type.GetMembers().OfType<IMethodSymbol>()
                                  where method.MethodKind is MethodKind.Destructor || OverridesRelease(method)
                                      || OverridesOrImplements(method, member => IsOneOf(member, _disposals))
                                  select new Step(method, Argument: null, method.MethodKind is MethodKind.Destructor);

        IEnumerable<Step> Calls(Step current)
            => from reference in current.Method.DeclaringSyntaxReferences
               let body = host.Operation(reference.GetSyntax(token), token)
               where body is IMethodBodyOperation
               from call in body.Descendants(InSameFunction).OfType<IInvocationOperation>()
               where (call.TargetMethod.IsStatic || call.Instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                   && chain.Any(type => IsSame(type, call.TargetMethod.ContainingType))
               let target = call.IsVirtual ? MemberDispatch.Implementation(owner, call.TargetMethod) : call.TargetMethod
               where target is { IsIterator: false } && IsInSource(target) && Feasible(call, current, Flow(call, token))
               select new Step(target.OriginalDefinition, call.Arguments is [var argument] ? Value(argument.Value, current, Flow(call, token)) : null,
                   current.Finalizing, call);
        return [.. TraverseBreadthFirst(roots, Calls)];
    }

    private static bool? Value(IOperation condition, Step step, DataFlow flow)
        => condition switch {
            { ConstantValue.Value: bool literal } => literal,
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null } negated => !Value(negated.Operand, step, flow),
            _ when step.Argument is { } incoming && flow.ReachingDefinitions(condition) is [IParameterReferenceOperation { Parameter: var input }]
                && IsSame(input.ContainingSymbol, step.Method) => incoming,
            _ => null,
        };

    private bool Feasible(IOperation site, Step step, DataFlow flow)
        => !(step.Finalizing && step.Method.IsAsync && flow.Before(site, operation =>
                operation is IAwaitOperation wait && IsOneOf(TargetSymbol(wait.Operation), _yield)) is ( { IsEmpty: false }, false))
            && (step.Argument is null || !flow.Guarded(site, (condition, outcome) => Value(condition, step, flow) is { } value && outcome != value));
}
