using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [SERVICES] ------------------------------------------------------------------------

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
    private readonly ImmutableHashSet<ISymbol> _suspensions = [with(SymbolEqualityComparer.Default), .. package.Lifts, .. package.Transactions];
    private ImmutableHashSet<ISymbol> Mutators => field ??= [
        with(SymbolEqualityComparer.Default),
        .. host.Members(s_runtimeCollections).OfType<INamedTypeSymbol>().Concat(s_collections.Select(host.Type).OfType<INamedTypeSymbol>()).Concat(package.Atoms)
            .SelectMany(static owner => owner.GetMembers()).Where(static member => member switch {
                IMethodSymbol method => s_mutatorNames.Contains(method.Name, StringComparer.Ordinal),
                IPropertySymbol { SetMethod: not null } property => property.IsIndexer || property.Type is ITypeParameterSymbol,
                _ => false,
            }),
    ];
    private readonly ImmutableHashSet<ISymbol> _insertions = [
        with(SymbolEqualityComparer.Default),
        .. from map in package.AtomMaps
           from method in map.GetMembers().OfType<IMethodSymbol>()
           where method.Name is "FindOrAdd" or "FindOrMaybeAdd" or "TryAdd"
           select method,
        .. host.Members(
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
    private readonly INamedTypeSymbol? _lazy = host.Type(typeof(Lazy<>));
    private readonly INamedTypeSymbol? _mode = host.Type(typeof(LazyThreadSafetyMode));
    private readonly IFieldSymbol? _publication
        = host.Members($"F:{typeof(LazyThreadSafetyMode).FullName}.{nameof(LazyThreadSafetyMode.PublicationOnly)}").OfType<IFieldSymbol>().FirstOrDefault();

    internal Mutations(CompilationStart host) : this(host, host.Table(static start => new LanguageExtSymbols(start))) { }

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

    internal bool IsMutator(ISymbol member)
        => _isMutator.GetOrAdd(OriginalDeclaration(member), declaration => OverriddenOrImplementedMembers(declaration).Select(OriginalDeclaration)
            .Any(contract => CellWrites.Contains(contract) || Mutators.Contains(contract)));

    internal bool IsInsertion(IMethodSymbol method) => _insertions.Contains(OriginalDeclaration(method));

    internal bool IsSuspension(IInvocationOperation call) => _suspensions.Contains(OriginalDeclaration(call.TargetMethod));

    internal bool IsLazyConstructor(ISymbol member) => member is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var type } && IsSame(type, _lazy);

    internal IOperation? CellRead(IOperation operation)
        => operation switch {
            IInvocationOperation call when CellReads.Contains(OriginalDeclaration(call.TargetMethod)) => Receiver(call),
            IPropertyReferenceOperation { Instance: { } cell, Property: var property } when CellReads.Contains(property.OriginalDefinition) => cell,
            IConversionOperation { OperatorMethod: { } method, Operand: var cell } when CellReads.Contains(method.OriginalDefinition) => cell,
            _ => null,
        };

    internal IOperation? CellWritten(IInvocationOperation call) => CellWrites.Contains(OriginalDeclaration(call.TargetMethod)) ? Receiver(call) : null;

    internal IOperation? CellTransitioned(IInvocationOperation call) => TakesDelegate(call.TargetMethod) ? CellWritten(call) : null;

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

    internal static bool TakesDelegate(IMethodSymbol method) => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate);
}

internal sealed class RuntimeSymbols(CompilationStart host) {
    private readonly INamedTypeSymbol? _import = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");
    private readonly INamedTypeSymbol _disposable = host.Compilation.GetSpecialType(SpecialType.System_IDisposable);
    private readonly INamedTypeSymbol? _asyncDisposable = host.Type("T:System.IAsyncDisposable");
    private readonly INamedTypeSymbol? _task = host.Type(typeof(Task));
    private readonly INamedTypeSymbol? _taskOfResult = host.Type(typeof(Task<>));
    private readonly INamedTypeSymbol? _valueTaskOfResult = host.Type("T:System.Threading.Tasks.ValueTask`1");
    private readonly INamedTypeSymbol? _asyncStateMachine = host.Type("T:System.Runtime.CompilerServices.AsyncStateMachineAttribute");
    private readonly ConcurrentDictionary<ITypeSymbol, bool> _isDisposable = new(SymbolEqualityComparer.Default);

    internal INamedTypeSymbol? Half { get; } = host.Type("T:System.Half");

    internal INamedTypeSymbol? Int128 { get; } = host.Type("T:System.Int128");

    internal INamedTypeSymbol? UInt128 { get; } = host.Type("T:System.UInt128");

    internal ImmutableArray<ISymbol> WideIntegers => field.IsDefault ? field = [.. new[] { Int128, UInt128 }.OfType<ISymbol>()] : field;

    internal INamedTypeSymbol? Accessor { get; } = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");

    internal INamedTypeSymbol? AccessorType { get; } = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");

    internal ImmutableArray<ISymbol> Spans { get; } = host.Members($"O:{typeof(MemoryExtensions).FullName}.{nameof(MemoryExtensions.AsSpan)}");

    internal ImmutableArray<IMethodSymbol> DisposeMethods { get; } = [
        .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)),
        .. GetMethods(host.Type("T:System.IAsyncDisposable"), "DisposeAsync"),
    ];

    // --- [VALUES]

    internal int IntegerBits(ITypeSymbol? type)
        => type?.SpecialType switch {
            SpecialType.System_SByte => 7,
            SpecialType.System_Byte => 8,
            SpecialType.System_Int16 => 15,
            SpecialType.System_UInt16 or SpecialType.System_Char => 16,
            SpecialType.System_Int32 => 31,
            SpecialType.System_UInt32 => 32,
            SpecialType.System_Int64 or SpecialType.System_IntPtr => 63,
            SpecialType.System_UInt64 or SpecialType.System_UIntPtr => 64,
            _ when IsSame(type, Int128) => 127,
            _ when IsSame(type, UInt128) => 128,
            _ => 0,
        };

    internal static bool IsTotal(IOperation expression)
        => expression.ConstantValue.HasValue || expression switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IInstanceReferenceOperation or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation => true,
            IConversionOperation {
                OperatorMethod: null, IsChecked: false, Conversion: { IsUnion: false, IsImplicit: var implicitConversion }, IsTryCast: var tryCast,
                Operand: { Type.TypeKind: not TypeKind.Dynamic } source,
            } => (implicitConversion || tryCast) && IsTotal(source),
            IUnaryOperation { OperatorMethod: null, IsChecked: false, Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not SpecialType.System_Decimal }, Operand: var operand }
                => IsTotal(operand),
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null,
                LeftOperand.Type.SpecialType: SpecialType.System_String, RightOperand.Type.SpecialType: SpecialType.System_String,
            } or IBinaryOperation {
                OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder),
                Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not (SpecialType.System_Decimal or SpecialType.System_String) },
            } or IParenthesizedOperation or ICoalesceOperation { ValueConversion.IsIdentity: true } or ITupleOperation or IConditionalOperation or IIsTypeOperation or IIsNullOperation
                => expression.ChildOperations.All(IsTotal),
            _ => false,
        };

    internal bool IsPlainData(ITypeSymbol? type)
        => type switch {
            IArrayTypeSymbol { ElementType: var element } => IsPlainData(element),
            ITypeSymbol { TypeKind: TypeKind.Enum } or { SpecialType: >= SpecialType.System_Boolean and <= SpecialType.System_String } => true,
            INamedTypeSymbol { TypeArguments: [var value] } generic => IsPlainData(value)
                && (generic.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T || IsSame(generic, _taskOfResult) || IsSame(generic, _valueTaskOfResult)),
            _ => false,
        };

    // --- [RESOURCES]

    internal bool IsDisposable(ITypeSymbol? type)
        => type is not null && _isDisposable.GetOrAdd(type, candidate => !InheritsFrom(candidate, _task)
            && candidate.AllInterfaces.Prepend(candidate).Any(contract => IsSame(contract, _disposable) || IsSame(contract, _asyncDisposable)));

    internal bool IsDispose(IMethodSymbol method) => OverridesOrImplements(method, contract => IsOneOf(contract, DisposeMethods));

    internal IOperation? DisposedValue(IOperation callback)
        => SkipConversions(callback) switch {
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method, Instance: { } instance } } when IsDispose(method) => instance,
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation function }
                when (SingleOperation(function.Body) switch { IAwaitOperation { Operation: var task } => task, var direct => direct })
                    is IInvocationOperation { Instance: { } instance, TargetMethod: var method } && IsDispose(method) => instance,
            _ => null,
        };

    internal bool HasAsyncDispose(ITypeSymbol? type)
        => type is not null && DisposeMethods.FirstOrDefault(static contract => !contract.ReturnsVoid) is { } contract
        && type.FindImplementationForInterfaceMember(contract) is IMethodSymbol method && (method.IsAsync || FindAttribute(method, _asyncStateMachine) is not null);

    internal bool IsImported(IMethodSymbol method) => method.GetDllImportData() is not null || FindAttribute(method, _import) is not null;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeOptions {
    extension(AttributeData? attribute) {
        internal TypedConstant Option(ISymbol? option) => attribute?.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, option?.Name, StringComparison.Ordinal)).Value ?? default;
    }
}
