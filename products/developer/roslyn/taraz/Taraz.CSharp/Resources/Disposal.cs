using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Resources;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Disposal(CompilationStart host) {
    private readonly INamedTypeSymbol _disposable = host.Compilation.GetSpecialType(SpecialType.System_IDisposable);
    private readonly INamedTypeSymbol? _asyncDisposable = host.Type("T:System.IAsyncDisposable");
    private readonly INamedTypeSymbol? _task = host.Type(typeof(Task));
    private readonly INamedTypeSymbol? _asyncStateMachine = host.Type("T:System.Runtime.CompilerServices.AsyncStateMachineAttribute");
    private readonly ConcurrentDictionary<ITypeSymbol, bool> _isDisposable = new(SymbolEqualityComparer.Default);

    internal ImmutableArray<IMethodSymbol> DisposeMethods { get; } = [
        .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)),
        .. GetMethods(host.Type("T:System.IAsyncDisposable"), "DisposeAsync"),
    ];
    internal ImmutableArray<ISymbol> SuspendingDisposals { get; } = host.Members(MemberRole.SuspendingDisposal);

    internal bool IsDisposable(ITypeSymbol? type)
        => type is not null && _isDisposable.GetOrAdd(type, candidate => !InheritsFrom(candidate, _task)
            && candidate.AllInterfaces.Prepend(candidate).Any(contract => IsSame(contract, _disposable) || IsSame(contract, _asyncDisposable)));

    internal bool IsDispose(IMethodSymbol method) => OverridesOrImplements(method, contract => IsOneOf(contract, DisposeMethods));

    internal bool HasAsyncDispose(ITypeSymbol? type)
        => type is not null && DisposeMethods.FirstOrDefault(static contract => !contract.ReturnsVoid) is { } contract
        && type.FindImplementationForInterfaceMember(contract) is IMethodSymbol method
        && (method.IsAsync || FindAttribute(method, _asyncStateMachine) is not null || IsOneOf(method, SuspendingDisposals));

    internal IOperation? ReleasedValue(IOperation? operation)
        => (operation is null ? null : SkipConversions(operation)) switch {
            IExpressionStatementOperation statement => ReleasedValue(statement.Operation),
            IAwaitOperation awaited => ReleasedValue(awaited.Operation),
            IDelegateCreationOperation creation => ReleasedValue(creation.Target),
            IAnonymousFunctionOperation function => ReleasedValue(SingleOperation(function.Body)),
            IConditionalAccessOperation access => ReleasedValue(access.WhenNotNull),
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } => IsDispose(method) ? ReleasedReceiver(instance) : ReleasedValue(instance),
            IMethodReferenceOperation { Instance: { } instance, Method: var method } when IsDispose(method) => ReleasedReceiver(instance),
            _ => null,
        };

    private static IOperation? ReleasedReceiver(IOperation instance)
        => instance is IConditionalAccessInstanceOperation conditional ? ConditionalReceiver(conditional) : instance;
}
