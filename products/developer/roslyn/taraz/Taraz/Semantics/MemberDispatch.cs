using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class MemberDispatch(Compilation compilation) {
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<ISymbol>> _contracts = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)>> _implementations = new(DeclarationComparer.s_shared);

    private readonly Lazy<ILookup<ISymbol, (INamedTypeSymbol Type, INamedTypeSymbol Contract)>> _receivers = new(() => (
        from type in CallGraph.Types(compilation.Assembly.GlobalNamespace)
        where !type.IsAbstract && type.TypeKind is TypeKind.Class or TypeKind.Struct
        from contract in type.AllInterfaces.Concat(Iterate(type, static ancestor => ancestor.BaseType))
        select (Type: type, Contract: contract)).ToLookup(static ISymbol (pair) => pair.Contract, DeclarationComparer.s_shared));

    internal IEnumerable<(INamedTypeSymbol Type, IMethodSymbol Method)> Implementations(ImmutableArray<ISymbol> members)
        => members.Distinct(DeclarationComparer.s_shared).SelectMany(member => _implementations.GetOrAdd(member, ImplementationsOf));

    internal static IMethodSymbol? Implementation(INamedTypeSymbol receiver, IMethodSymbol method)
        => method.ContainingType.TypeKind is TypeKind.Interface
            ? (method.MethodKind, receiver.FindImplementationForInterfaceMember(AssociatedMember(method.ConstructedFrom))) switch {
                (MethodKind.PropertyGet, IPropertySymbol property) => property.GetMethod,
                (MethodKind.PropertySet, IPropertySymbol property) => property.SetMethod,
                (MethodKind.EventAdd, IEventSymbol notification) => notification.AddMethod,
                (MethodKind.EventRemove, IEventSymbol notification) => notification.RemoveMethod,
                (_, IMethodSymbol implementation) => implementation,
                _ => null,
            }
            : BaseTypesAndSelf(receiver).SelectMany(type => type.GetMembers(method.Name)).OfType<IMethodSymbol>()
                .FirstOrDefault(candidate => OverriddenMembersAndSelf(candidate).Any(overridden => IsSame(overridden, method)));

    internal static bool UsesImplementation(IInvocationOperation call, DataFlow flow, IMethodSymbol contract, bool exact = false)
        => (IsSame(call.TargetMethod, contract) && !call.IsVirtual)
            || (call.Instance is { } receiver && flow.ReachingDefinitions(receiver) is { IsEmpty: false } origins
                && origins.All(origin => origin.Type is INamedTypeSymbol type && (!exact || type.IsSealed || origin is IObjectCreationOperation)
                    && IsSame(Implementation(type, contract), contract)));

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

    private ImmutableArray<(INamedTypeSymbol Type, IMethodSymbol Method)> ImplementationsOf(ISymbol member)
        => member is not IMethodSymbol { ContainingType: { } owner } declaration ? [] : [
            .. from receiver in _receivers.Value[owner]
               from contract in receiver.Contract.GetMembers(declaration.Name).OfType<IMethodSymbol>()
               where IsSame(contract, declaration)
               let method = Implementation(receiver.Type, contract)
               where method is { IsAbstract: false }
               select (receiver.Type, method),
        ];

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
            IPropertySymbol { IsIndexer: true } => [OperationKind.PropertyReference, OperationKind.ImplicitIndexerReference],
            IPropertySymbol => [OperationKind.PropertyReference],
            IFieldSymbol => [OperationKind.FieldReference],
            IEventSymbol => [OperationKind.EventReference],
            _ => [],
        };
}
