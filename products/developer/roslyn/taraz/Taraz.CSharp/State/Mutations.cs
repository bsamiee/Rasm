using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.State;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Mutations(CompilationStart host, LanguageExtSymbols package) {
    private static readonly ImmutableArray<Type> s_collections = [
        typeof(List<>), typeof(Dictionary<,>), typeof(HashSet<>), typeof(SortedSet<>), typeof(SortedDictionary<,>), typeof(SortedList<,>),
        typeof(Queue<>), typeof(Stack<>), typeof(LinkedList<>), typeof(ICollection<>), typeof(IList<>), typeof(IDictionary<,>), typeof(ISet<>), typeof(IList), typeof(IDictionary),
        typeof(ImmutableArray<>.Builder), typeof(ImmutableList<>.Builder), typeof(ImmutableHashSet<>.Builder),
        typeof(ImmutableSortedSet<>.Builder), typeof(ImmutableDictionary<,>.Builder), typeof(ImmutableSortedDictionary<,>.Builder),
    ];

    private static readonly ImmutableArray<string> s_runtimeCollections = [
        "T:System.Collections.Generic.PriorityQueue`2", "T:System.Collections.Generic.OrderedDictionary`2", "T:System.Collections.Generic.CollectionExtensions",
    ];

    private static readonly ImmutableArray<string> s_mutatorNames = [
        nameof(List<>.Add), nameof(List<>.AddRange), nameof(List<>.Clear), nameof(List<>.Insert), nameof(List<>.InsertRange), nameof(List<>.Remove), nameof(List<>.RemoveAll),
        nameof(List<>.RemoveAt), nameof(List<>.RemoveRange), nameof(List<>.Reverse), nameof(List<>.Sort), nameof(LinkedList<>.AddAfter), nameof(LinkedList<>.AddBefore),
        nameof(LinkedList<>.AddFirst), nameof(LinkedList<>.AddLast), nameof(LinkedList<>.RemoveFirst), nameof(LinkedList<>.RemoveLast), nameof(HashSet<>.ExceptWith),
        nameof(HashSet<>.IntersectWith), nameof(HashSet<>.RemoveWhere), nameof(HashSet<>.SymmetricExceptWith), nameof(HashSet<>.UnionWith), nameof(Queue<>.Dequeue),
        nameof(Queue<>.Enqueue), nameof(Stack<>.Pop), nameof(Stack<>.Push), nameof(ImmutableList<>.Builder.Replace),
        "DequeueEnqueue", "EnqueueDequeue", "EnqueueRange", "SetAt", "SetValueAtIndex", "TryAdd", "TryDequeue", "TryPop",
    ];

    private static readonly ImmutableArray<string> s_cellWriteVerbs = ["Swap", "Commute", "Dequeue", "FindOr"];

    private readonly ConcurrentDictionary<ISymbol, bool> _isMutator = new(SymbolEqualityComparer.Default);
    private readonly INamedTypeSymbol? _ref = host.Type("T:LanguageExt.Ref`1");
    private readonly ImmutableArray<ISymbol> _refValue = host.Members("P:LanguageExt.Ref`1.Value");
    private readonly INamedTypeSymbol? _dictionary = host.Type(typeof(IDictionary<,>));

    private readonly ImmutableHashSet<ISymbol> _insertions = [
        with(SymbolEqualityComparer.Default),
        .. from map in package.AtomMaps
           from method in map.GetMembers().OfType<IMethodSymbol>()
           where method.Name is "FindOrAdd" or "FindOrMaybeAdd" or "TryAdd"
           select method,
        .. host.Members(
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetValue",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.GetOrAdd",
            "O:System.Runtime.CompilerServices.ConditionalWeakTable`2.TryAdd",
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.GetOrAdd)}",
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.TryAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.GetOrAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.TryAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.InterlockedInitialize)}",
            $"O:{typeof(LazyInitializer).FullName}.{nameof(LazyInitializer.EnsureInitialized)}"),
    ];

    private readonly ImmutableHashSet<ISymbol> _updates = [
        with(SymbolEqualityComparer.Default),
        .. from map in package.AtomMaps
           from method in map.GetMembers().OfType<IMethodSymbol>()
           where method.Name is "TrySetItem" || (method.Name is "AddOrUpdate" && TakesDelegate(method))
           select method,
        .. host.Members(
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.AddOrUpdate)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.AddOrUpdate)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.Update)}"),
    ];

    private readonly ImmutableArray<ISymbol> _lazy = host.Members($"T:{typeof(Lazy<>).FullName}", "T:Microsoft.VisualStudio.Threading.AsyncLazy`1");
    private readonly INamedTypeSymbol? _mode = host.Type(typeof(LazyThreadSafetyMode));

    private readonly IFieldSymbol? _publication = host.Member($"F:{typeof(LazyThreadSafetyMode).FullName}.{nameof(LazyThreadSafetyMode.PublicationOnly)}") as IFieldSymbol;

    private readonly ImmutableArray<INamedTypeSymbol> _concurrent = [
        .. new[] { typeof(ConcurrentBag<>), typeof(ConcurrentQueue<>), typeof(ConcurrentStack<>), typeof(ConcurrentDictionary<,>), typeof(BlockingCollection<>) }
            .Select(host.Type).OfType<INamedTypeSymbol>(),
    ];

    private readonly ImmutableArray<ISymbol> _persistent = [
        .. new[] { typeof(IImmutableList<>), typeof(IImmutableSet<>), typeof(IImmutableQueue<>), typeof(IImmutableStack<>), typeof(IImmutableDictionary<,>) }
            .Select(host.Type).OfType<ISymbol>(),
        .. host.Members(
            "T:System.Collections.Frozen.FrozenSet`1", "T:System.Collections.Frozen.FrozenDictionary`2", "T:LanguageExt.Seq`1", "T:LanguageExt.Arr`1", "T:LanguageExt.Lst`1",
            "T:LanguageExt.Set`1", "T:LanguageExt.HashSet`1"), .. package.Maps,
    ];

    private readonly ImmutableArray<ISymbol> _reorders = host.Members(
        $"O:{typeof(List<>).FullName}.{nameof(List<>.Sort)}", $"O:{typeof(List<>).FullName}.{nameof(List<>.Reverse)}",
        "O:System.Collections.Immutable.ImmutableArray`1.Builder.Sort", "O:System.Collections.Immutable.ImmutableArray`1.Builder.Reverse");

    private readonly ConcurrentDictionary<ITypeSymbol, bool> _isMutable = new(SymbolEqualityComparer.Default);

    internal ImmutableHashSet<ISymbol> CellWrites { get; } = [
        with(SymbolEqualityComparer.Default),
        .. from owner in package.Atoms
           from method in owner.GetMembers().OfType<IMethodSymbol>()
           where method is { MethodKind: MethodKind.Ordinary, IsStatic: false } && (s_cellWriteVerbs.Any(verb => method.Name.StartsWith(verb, StringComparison.Ordinal))
               || (IsSame(method.ReturnType, package.Unit) && method.Name is not "Strict"
                   && !method.Parameters.Any(static parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnsVoid: true })))
           select method,
        .. package.Prelude is null ? [] : host.Members(
            "O:LanguageExt.Prelude.swap", "O:LanguageExt.Prelude.swapIO", "O:LanguageExt.Prelude.commute", "O:LanguageExt.Prelude.commuteIO", "O:LanguageExt.Prelude.writeIO"),
    ];

    internal static Mutations For(CompilationStart host) => host.Table(static start => new Mutations(start, LanguageExtSymbols.For(start)));

    private ImmutableHashSet<ISymbol> CellReads
        => field ??= [
            with(SymbolEqualityComparer.Default),
            .. package.Atoms.SelectMany(static owner => owner.GetMembers()).Where(member => !CellWrites.Contains(member) && member switch {
                IPropertySymbol { IsStatic: false } => true,
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false, IsOverride: false } method => !IsSame(method.ReturnType, package.Unit),
                IMethodSymbol { MethodKind: MethodKind.Conversion, Parameters: [{ Type: var source }] } => IsSame(source, member.ContainingType),
                _ => false,
            }),
            .. package.Prelude is null ? [] : host.Members("O:LanguageExt.Prelude.valueIO", "O:LanguageExt.AtomSeqExtensions.HeadOrInvalid", "O:LanguageExt.AtomSeqExtensions.LastOrInvalid"),
        ];

    private ImmutableArray<INamedTypeSymbol> Collections => field.IsDefault
        ? field = [.. host.Members(s_runtimeCollections).OfType<INamedTypeSymbol>(), .. s_collections.Select(host.Type).OfType<INamedTypeSymbol>()]
        : field;

    private ImmutableHashSet<ISymbol> Mutators => field ??= [
        with(SymbolEqualityComparer.Default),
        .. Collections.Concat(package.Atoms)
            .SelectMany(static owner => owner.GetMembers()).Where(static member => member switch {
                IMethodSymbol method => s_mutatorNames.Contains(method.Name, StringComparer.Ordinal),
                IPropertySymbol { SetMethod: not null } property => property.IsIndexer || property.Type is ITypeParameterSymbol,
                _ => false,
            }),
    ];

    // --- [COLLECTIONS]

    internal bool IsMutator(ISymbol member)
        => _isMutator.GetOrAdd(OriginalDeclaration(member), declaration => OverriddenOrImplementedMembers(declaration).Select(OriginalDeclaration)
            .Any(contract => CellWrites.Contains(contract) || Mutators.Contains(contract)));

    internal bool IsUnsynchronized(IOperation receiver, bool keyed = false)
        => BaseTypesAndSelf(SkipConversions(receiver).Type).Any(type => type is { TypeKind: TypeKind.Class, IsStatic: false } && IsOneOf(type, Collections)
            && (!keyed || type.AllInterfaces.Any(contract => IsSame(contract, _dictionary))));

    internal bool IsReorder(ISymbol member) => IsOneOf(member, _reorders);
    internal bool IsConcurrent(ITypeSymbol? type) => BaseTypesAndSelf(type).Any(owner => IsOneOf(owner, _concurrent));
    internal bool IsCollection(ITypeSymbol type) => IsPersistent(type) || IsMutable(type);

    internal bool IsMutable(ITypeSymbol? type)
        => type switch {
            IArrayTypeSymbol => true,
            INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var value] } => IsMutable(value),
            { OriginalDefinition: var definition } => _isMutable.GetOrAdd(definition, candidate => !IsPersistent(candidate)
                && (IsConcurrent(candidate) || IsOneOf(candidate, Collections)
                    || BaseTypesAndSelf(candidate).Concat(candidate.TypeKind is TypeKind.Interface ? candidate.AllInterfaces.CastArray<ITypeSymbol>() : [])
                        .SelectMany(static owner => owner.GetMembers()).Any(member => member.DeclaredAccessibility is Accessibility.Public && IsMutator(member)))),
            _ => false,
        };

    internal ISymbol? Change(IOperation read, ISymbol state)
        => IsWrite(read) ? state : read.Parent switch {
            IConversionOperation { OperatorMethod: null } conversion => Change(conversion, state),
            IInvocationOperation { Instance: var instance, TargetMethod: var method } when instance == read && IsMutator(method) => method.OriginalDefinition,
            IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { Instance: null, TargetMethod: var method } } when IsMutator(method)
                => method.OriginalDefinition,
            IMemberReferenceOperation { Instance: var instance, Member: var member } reference when instance == read && IsWrite(reference) => member.OriginalDefinition,
            IArrayElementReferenceOperation { ArrayReference: var array } element when array == read && IsWrite(element) => array.Type,
            _ => null,
        };

    private bool IsPersistent(ITypeSymbol type) => IsOneOf(type, _persistent) || type.AllInterfaces.Any(contract => IsOneOf(contract, _persistent));

    // --- [CELLS]

    internal IOperation? CellRead(IOperation operation)
        => operation switch {
            IInvocationOperation call when CellReads.Contains(OriginalDeclaration(call.TargetMethod)) => Receiver(call),
            IPropertyReferenceOperation { Instance: { } cell, Property: var property } when CellReads.Contains(property.OriginalDefinition) => cell,
            IConversionOperation { OperatorMethod: { } method, Operand: var cell } when CellReads.Contains(method.OriginalDefinition) => cell,
            _ => null,
        };

    internal IOperation? CellWritten(IInvocationOperation call) => CellWrites.Contains(OriginalDeclaration(call.TargetMethod)) ? Receiver(call) : null;
    internal IOperation? CellTransitioned(IInvocationOperation call) => TakesDelegate(call.TargetMethod) ? CellWritten(call) : null;

    internal bool IsTransactionalWrite(IOperation operation)
        => operation switch {
            IExpressionStatementOperation statement => IsTransactionalWrite(statement.Operation),
            IInvocationOperation call => IsSame(CellWritten(call)?.Type, _ref) && package.EvaluatesHere(call),
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var property } } => IsOneOf(property, _refValue),
            _ => false,
        };

    // --- [RETRIES]

    internal bool IsInsertion(IMethodSymbol method) => _insertions.Contains(OriginalDeclaration(method));
    internal bool IsStoredArgument(IParameterSymbol? parameter)
        => parameter?.OriginalDefinition is { Type.TypeKind: not TypeKind.Delegate, ContainingSymbol: IMethodSymbol method }
        && (_insertions.Contains(method) || _updates.Contains(method));

    internal bool IsLazyConstructor(ISymbol member) => member is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var type } && IsOneOf(type, _lazy);

    internal static bool TakesDelegate(IMethodSymbol method) => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate);

    internal IEnumerable<IArgumentOperation> RetriedArguments(IOperation operation)
        => operation switch {
            IInvocationOperation call when StoredType(call.TargetMethod.OriginalDefinition) is var stored && (stored is not null || CellTransitioned(call) is not null)
                => call.Arguments.Where(argument => argument.Parameter?.OriginalDefinition is { RefKind: RefKind.None, Type: var type }
                    && (type.TypeKind is TypeKind.Delegate || SymbolEqualityComparer.Default.Equals(type, stored))),
            IObjectCreationOperation { Constructor: { } constructor } creation when IsLazyConstructor(constructor)
                && creation.Arguments.Any(argument => IsSame(argument.Parameter?.Type, _mode)
                    && argument.Value.ConstantValue is { HasValue: true, Value: { } mode } && mode.Equals(_publication?.ConstantValue))
                => creation.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate),
            _ => [],
        };

    private ITypeSymbol? StoredType(IMethodSymbol method)
        => !_insertions.Contains(method) && !_updates.Contains(method) ? null : method switch {
            { Parameters: [{ RefKind: RefKind.Ref }, { RefKind: RefKind.Ref }, ..] } => null,
            { IsStatic: false, ContainingType.TypeArguments: [.., var value] } => value,
            { Parameters: [{ RefKind: RefKind.Ref, Type: INamedTypeSymbol { TypeArguments: [.., var value] } }, ..] } => value,
            { Parameters: [{ RefKind: RefKind.Ref, Type: var value }, ..] } => value,
            _ => null,
        };
}
