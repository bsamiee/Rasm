using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Rhino;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CallGraph(ControlFlow flow, Func<ISymbol, ImmutableArray<IOperation>> bodies, CancellationToken token) {
    private readonly ConcurrentDictionary<IMethodSymbol, ImmutableArray<IOperation>> _operations = new(SymbolEqualityComparer.Default);

    internal static IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(
        INamespaceSymbol space, IMethodSymbol entry, ImmutableArray<IMethodSymbol> implementations, CancellationToken token)
        => implementations.IsEmpty
            ? []
            : from type in ControlFlow.Trace<INamespaceOrTypeSymbol, INamedTypeSymbol>([space],
                  owner => (owner switch {
                      INamespaceSymbol directory => directory.GetMembers(),
                      INamedTypeSymbol container => container.GetTypeMembers().Cast<INamespaceOrTypeSymbol>(),
                      _ => [],
                  }, owner is INamedTypeSymbol { IsAbstract: false } candidate && Derives(candidate, entry.ContainingType) ? [candidate] : []),
                  depthFirst: true, token)
              from method in Bases(type).OfType<INamedTypeSymbol>()
                  .SelectMany(owner => owner.GetMembers(entry.Name).OfType<IMethodSymbol>())
                  .Where(candidate => Among(candidate, implementations)).Take(1)
              select (type, method);

    internal ImmutableArray<IOperation> Operations(IMethodSymbol method)
        => _operations.GetOrAdd(method.OriginalDefinition, held => [.. ControlFlow.Trace<IOperation, IOperation>(
            held.MethodKind is MethodKind.LocalFunction or MethodKind.AnonymousFunction
                ? from body in bodies(Enclosing(held))
                  from function in body.DescendantsAndSelf()
                  from nested in function switch {
                      ILocalFunctionOperation { Body: { } child } local when Same(local.Symbol, held) => [child],
                      IAnonymousFunctionOperation lambda when Same(lambda.Symbol, held) => [lambda.Body],
                      _ => Enumerable.Empty<IOperation>(),
                  }
                  select nested
                : bodies(held),
            static operation => operation is ILocalFunctionOperation or IAnonymousFunctionOperation ? ([], []) : (operation.ChildOperations, [operation]),
            depthFirst: true, token)]);

    internal IEnumerable<IMethodSymbol> Invoked(IOperation operation)
        => operation switch {
            IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } instance } => Delegates(instance),
            IInvocationOperation call when Sourced(call.TargetMethod) && (!call.IsVirtual || call.TargetMethod.IsSealed || call.TargetMethod.ContainingType.IsSealed)
                => [call.TargetMethod.OriginalDefinition],
            IPropertyReferenceOperation { Property.GetMethod: { } getter } property when Sourced(getter)
                && ((!getter.IsVirtual && !getter.IsOverride && !getter.IsAbstract) || getter.IsSealed || getter.ContainingType.IsSealed)
                && (Consumer(property) is not ISimpleAssignmentOperation assignment || assignment.Target != property)
                => [getter.OriginalDefinition],
            _ => [],
        };

    internal IEnumerable<IMethodSymbol> Delegates(IOperation value)
        => flow.Targets(ControlFlow.At(value), token).OfType<IMethodSymbol>();
}
