using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemberDispatch(Compilation compilation) {
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<ISymbol>> _contracts = new(DeclarationComparer.s_shared);

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)>> _implementations = new(DeclarationComparer.s_shared);

    private readonly Lazy<ILookup<ISymbol, (INamedTypeSymbol Type, INamedTypeSymbol Contract)>> _receivers = new(() => (
        from type in CallGraph.Types(compilation.Assembly.GlobalNamespace)
        where !type.IsAbstract
        from contract in type.AllInterfaces.Concat(Iterate(type.BaseType, static ancestor => ancestor.BaseType))
        select (Type: type, Contract: contract)).ToLookup(static ISymbol (pair) => pair.Contract, DeclarationComparer.s_shared));

    internal IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(ImmutableArray<ISymbol> members)
        => members.Distinct(DeclarationComparer.s_shared).SelectMany(member => _implementations.GetOrAdd(member, ImplementationsOf));

    private ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> ImplementationsOf(ISymbol member)
        => member.ContainingType is not { } owner ? [] : [
            .. from receiver in _receivers.Value[owner]
               let method = receiver.Contract.TypeKind is TypeKind.Interface
                   ? receiver.Contract.GetMembers(member.Name).Where(contract => IsSame(contract, member))
                       .Select(receiver.Type.FindImplementationForInterfaceMember).OfType<IMethodSymbol>().FirstOrDefault()
                   : BaseTypesAndSelf(receiver.Type).TakeWhile(ancestor => !IsSame(ancestor, owner)).SelectMany(ancestor => ancestor.GetMembers(member.Name)).OfType<IMethodSymbol>()
                       .FirstOrDefault(method => OverriddenMembersAndSelf(method).Any(overridden => IsSame(overridden, member)))
               where method is not null
               select (receiver.Type, method),
        ];

    internal AnalyzerAction.Operation Bind(IEnumerable<AnalyzerAction.MemberReference> actions) {
        ILookup<ISymbol, Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>> members = actions
            .SelectMany(static action => action.Members.Distinct(DeclarationComparer.s_shared).Select(member => (Member: member, action.Find)))
            .ToLookup(static row => row.Member, static row => row.Find, DeclarationComparer.s_shared);
        bool interfaces = members.Any(static group => group.Key.ContainingType?.TypeKind is TypeKind.Interface);

        IEnumerable<Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>> Find(ISymbol target)
            => !interfaces && !target.IsOverride ? members[target]
                : (interfaces ? _contracts.GetOrAdd(target, static member => [.. OverriddenOrImplementedMembers(member).Distinct(DeclarationComparer.s_shared)])
                    : OverriddenMembersAndSelf(target)).SelectMany(contract => members[contract]).Distinct();

        return new([.. members.SelectMany(static group => ReferenceKinds(group.Key)).Distinct()], (operation, context)
            => TargetSymbol(operation) is { } target && !IsInside<INameOfOperation>(operation)
                ? Find(target).SelectMany(find => find(operation, context))
                : []);
    }

    private static IEnumerable<OperationKind> ReferenceKinds(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.Constructor } => [OperationKind.ObjectCreation, OperationKind.Invocation],
            IMethodSymbol { MethodKind: MethodKind.Conversion } => [OperationKind.Conversion],
            IMethodSymbol { MethodKind: MethodKind.UserDefinedOperator } method => method.Name switch {
                WellKnownMemberNames.IncrementOperatorName or WellKnownMemberNames.CheckedIncrementOperatorName
                    or WellKnownMemberNames.IncrementAssignmentOperatorName or WellKnownMemberNames.CheckedIncrementAssignmentOperatorName => [OperationKind.Increment],
                WellKnownMemberNames.DecrementOperatorName or WellKnownMemberNames.CheckedDecrementOperatorName
                    or WellKnownMemberNames.DecrementAssignmentOperatorName or WellKnownMemberNames.CheckedDecrementAssignmentOperatorName => [OperationKind.Decrement],
                _ when !method.IsStatic => [OperationKind.CompoundAssignment],
                _ when method.Parameters.Length is 2 => [OperationKind.Binary, OperationKind.CompoundAssignment],
                _ => [OperationKind.Unary],
            },
            IMethodSymbol => [OperationKind.Invocation, OperationKind.MethodReference],
            IPropertySymbol => [OperationKind.PropertyReference],
            IFieldSymbol => [OperationKind.FieldReference],
            IEventSymbol => [OperationKind.EventReference],
            _ => [],
        };
}
