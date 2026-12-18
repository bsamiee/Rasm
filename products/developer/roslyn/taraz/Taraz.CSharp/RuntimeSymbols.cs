using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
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
    private static readonly ImmutableArray<string> s_later = [
        "T:System.Collections.Generic.PriorityQueue`2", "T:System.Collections.Generic.OrderedDictionary`2", "T:System.Collections.Generic.CollectionExtensions",
    ];
    private static readonly ImmutableArray<string> s_edits = [
        "Add", "AddAfter", "AddBefore", "AddFirst", "AddLast", "AddRange", "Clear", "Dequeue", "DequeueEnqueue", "Enqueue", "EnqueueDequeue", "EnqueueRange", "ExceptWith",
        "Insert", "InsertRange", "IntersectWith", "Pop", "Push", "Remove", "RemoveAll", "RemoveAt", "RemoveFirst", "RemoveLast", "RemoveRange", "RemoveWhere", "Replace",
        "SetAt", "SetValueAtIndex", "Sort", "SymmetricExceptWith", "TryAdd", "TryDequeue", "TryPop", "UnionWith",
    ];
    private static readonly ImmutableArray<string> s_answered = ["Swap", "Commute", "Dequeue", "FindOr"];
    private readonly ConcurrentDictionary<ISymbol, bool> _mutates = new(SymbolEqualityComparer.Default);
    private ImmutableHashSet<ISymbol> Observations
        => field ??= [
            with(SymbolEqualityComparer.Default),
            .. package.Atoms.SelectMany(static owner => owner.GetMembers()).Where(member => !Writes.Contains(member) && member switch {
                IPropertySymbol { IsStatic: false } => true,
                IMethodSymbol { MethodKind: MethodKind.Ordinary, IsStatic: false, IsOverride: false } method => !IsSame(method.ReturnType, package.Unit),
                IMethodSymbol { MethodKind: MethodKind.Conversion, Parameters: [{ Type: var source }] } => IsSame(source, member.ContainingType),
                _ => false,
            }),
            .. host.Members("O:LanguageExt.Prelude.valueIO", "O:LanguageExt.AtomSeqExtensions.HeadOrInvalid", "O:LanguageExt.AtomSeqExtensions.LastOrInvalid"),
        ];
    private readonly ImmutableHashSet<ISymbol> _suspended = [with(SymbolEqualityComparer.Default), .. package.Lifts, .. package.Transactions];
    private readonly ImmutableHashSet<ISymbol> _mutators = [
        with(SymbolEqualityComparer.Default),
        .. host.Members(s_later).OfType<INamedTypeSymbol>().Concat(s_collections.Select(host.Type).OfType<INamedTypeSymbol>()).Concat(package.Atoms)
            .SelectMany(static owner => owner.GetMembers()).Where(Changing),
    ];
    private readonly ImmutableHashSet<ISymbol> _factories = [
        with(SymbolEqualityComparer.Default),
        .. from map in package.AtomMaps
           from method in map.GetMembers().OfType<IMethodSymbol>()
           where method.Name is "FindOrAdd" or "FindOrMaybeAdd" or "TryAdd" or "TrySetItem" || (method.Name is "AddOrUpdate" && Computed(method))
           select method,
        .. host.Members(
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.GetOrAdd)}",
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.AddOrUpdate)}",
            $"O:{typeof(ConcurrentDictionary<,>).FullName}.{nameof(ConcurrentDictionary<,>.TryAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.GetOrAdd)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.AddOrUpdate)}",
            $"O:{typeof(ImmutableInterlocked).FullName}.{nameof(ImmutableInterlocked.Update)}"),
        .. host.Members($"O:{typeof(LazyInitializer).FullName}.{nameof(LazyInitializer.EnsureInitialized)}").OfType<IMethodSymbol>()
            .Where(static method => method.Parameters.Count(static parameter => parameter.RefKind is RefKind.Ref) is 1),
    ];
    private readonly INamedTypeSymbol? _lazy = host.Type(typeof(Lazy<>));
    private readonly INamedTypeSymbol? _mode = host.Type(typeof(LazyThreadSafetyMode));
    private readonly IFieldSymbol? _publication
        = host.Members($"F:{typeof(LazyThreadSafetyMode).FullName}.{nameof(LazyThreadSafetyMode.PublicationOnly)}").OfType<IFieldSymbol>().FirstOrDefault();

    internal Mutations(CompilationStart host) : this(host, host.Table(static held => new LanguageExtSymbols(held))) { }

    internal ImmutableHashSet<ISymbol> Writes { get; } = [
        with(SymbolEqualityComparer.Default),
        .. Writing(package),
        .. host.Members(
            "O:LanguageExt.Prelude.swap", "O:LanguageExt.Prelude.swapIO", "O:LanguageExt.Prelude.commute", "O:LanguageExt.Prelude.commuteIO", "O:LanguageExt.Prelude.writeIO"),
    ];

    internal bool Mutates(ISymbol member)
        => _mutates.GetOrAdd(OriginalDeclaration(member), held => Changes(held) || OverriddenOrImplementedMembers(held).Skip(1).Any(member => Changes(OriginalDeclaration(member))));

    internal IOperation? Mutated(IInvocationOperation call) => Writes.Contains(OriginalDeclaration(call.TargetMethod)) ? Receiver(call) : null;

    internal IOperation? Transition(IInvocationOperation call) => Computed(call.TargetMethod) ? Mutated(call) : null;

    internal bool Defers(ISymbol taker) => taker is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var made } && IsSame(made, _lazy);

    internal IOperation? Observed(IOperation operation)
        => operation switch {
            IInvocationOperation call when Observations.Contains(OriginalDeclaration(call.TargetMethod)) => Receiver(call),
            IPropertyReferenceOperation { Instance: { } cell, Property: var property } when Observations.Contains(property.OriginalDefinition) => cell,
            IConversionOperation { OperatorMethod: { } method, Operand: var cell } when Observations.Contains(method.OriginalDefinition) => cell,
            _ => null,
        };

    internal bool Suspended(IInvocationOperation call) => _suspended.Contains(OriginalDeclaration(call.TargetMethod));

    internal ImmutableArray<IArgumentOperation> Factories(IOperation operation)
        => operation switch {
            IInvocationOperation { TargetMethod.OriginalDefinition: var method } call when _factories.Contains(method) && method switch {
                { IsStatic: false, ContainingType.TypeArguments: [.., var value] } => value,
                { Parameters: [{ RefKind: RefKind.Ref, Type: INamedTypeSymbol { IsGenericType: true, TypeArguments: [.., var value] } }, ..] } => value,
                { Parameters: [{ RefKind: RefKind.Ref, Type: var value }, ..] } => value,
                _ => null,
            } is var held =>
                [.. call.Arguments.Where(argument => argument.Parameter?.OriginalDefinition is { RefKind: RefKind.None, Type: var type }
                    && (type.TypeKind is TypeKind.Delegate || SymbolEqualityComparer.Default.Equals(type, held)))],
            IObjectCreationOperation { Constructor.ContainingType: var made } creation when IsSame(made, _lazy)
                && creation.Arguments.Any(argument => IsSame(argument.Parameter?.Type, _mode)
                    && argument.Value.ConstantValue is { HasValue: true, Value: { } mode } && mode.Equals(_publication?.ConstantValue)) =>
                [.. creation.Arguments.Where(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)],
            _ => [],
        };

    private static bool Computed(IMethodSymbol method) => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate);

    private static IEnumerable<IMethodSymbol> Writing(LanguageExtSymbols package)
        => from owner in package.Atoms
           from method in owner.GetMembers().OfType<IMethodSymbol>()
           where method is { MethodKind: MethodKind.Ordinary, IsStatic: false } && (s_answered.Any(verb => method.Name.StartsWith(verb, StringComparison.Ordinal))
               || (IsSame(method.ReturnType, package.Unit) && method.Name is not "Strict"
                   && !method.Parameters.Any(static parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnsVoid: true })))
           select method;

    private static bool Changing(ISymbol member)
        => member switch {
            IMethodSymbol { Name: nameof(List<>.Reverse), ReturnsVoid: true } => true,
            IMethodSymbol method => s_edits.Contains(method.Name, StringComparer.Ordinal),
            IPropertySymbol { SetMethod: not null } property => property.IsIndexer || property.Type is ITypeParameterSymbol,
            _ => false,
        };

    private bool Changes(ISymbol member) => Writes.Contains(member) || _mutators.Contains(member);
}

internal sealed class RuntimeSymbols(CompilationStart host) {
    internal static bool Total(IOperation expression)
        => expression.DescendantsAndSelf().All(static operation => operation.ConstantValue.HasValue || operation switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IDefaultValueOperation or IParenthesizedOperation or ITupleOperation or IConditionalOperation or ICoalesceOperation => true,
            IConversionOperation {
                OperatorMethod: null, IsChecked: false, Conversion: { IsIdentity: true } or { IsImplicit: true },
                Operand.Type.TypeKind: not TypeKind.Dynamic,
            } => true,
            IUnaryOperation { OperatorMethod: null, IsChecked: false, Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not SpecialType.System_Decimal } } => true,
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null,
                LeftOperand.Type.SpecialType: SpecialType.System_String, RightOperand.Type.SpecialType: SpecialType.System_String,
            } => true,
            IBinaryOperation {
                OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder),
                Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not (SpecialType.System_Decimal or SpecialType.System_String) },
            } => true,
            _ => false,
        });

    private readonly INamedTypeSymbol? _import = host.Type("T:System.Runtime.InteropServices.LibraryImportAttribute");

    internal ImmutableArray<ISymbol> Wide { get; } = host.Members("T:System.Int128", "T:System.UInt128");

    internal INamedTypeSymbol? Accessor { get; } = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute");

    internal INamedTypeSymbol? AccessorType { get; } = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");

    internal ImmutableArray<ISymbol> Spans { get; } = host.Members($"O:{typeof(MemoryExtensions).FullName}.{nameof(MemoryExtensions.AsSpan)}");

    internal ImmutableArray<IMethodSymbol> Releases { get; } = [
        .. GetMethods(host.Compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)),
        .. GetMethods(host.Type("T:System.IAsyncDisposable"), "DisposeAsync"),
    ];

    private readonly INamedTypeSymbol _disposable = host.Compilation.GetSpecialType(SpecialType.System_IDisposable);
    private readonly INamedTypeSymbol? _asynchronous = host.Type("T:System.IAsyncDisposable");
    private readonly INamedTypeSymbol? _task = host.Type(typeof(Task));
    private readonly INamedTypeSymbol? _promise = host.Type(typeof(Task<>));
    private readonly INamedTypeSymbol? _answer = host.Type("T:System.Threading.Tasks.ValueTask`1");
    private readonly INamedTypeSymbol? _machine = host.Type("T:System.Runtime.CompilerServices.AsyncStateMachineAttribute");
    private readonly ConcurrentDictionary<ITypeSymbol, bool> _resources = new(SymbolEqualityComparer.Default);

    internal bool Releasing(ITypeSymbol? type)
        => type is not null && _resources.GetOrAdd(type, held => !BaseTypesAndSelf(held).Any(parent => IsSame(parent, _task))
            && (Disposes(held) || held.AllInterfaces.Any(Disposes)));

    internal bool Frees(IMethodSymbol method) => OverridesOrImplements(method, contract => IsOneOf(contract, Releases));

    internal IOperation? Released(IOperation release)
        => SkipConversions(release) switch {
            IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method, Instance: { } instance } } when Frees(method) => instance,
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation function }
                when (SingleOperation(function.Body) switch { IAwaitOperation awaited => awaited.Operation, var direct => direct })
                    is IInvocationOperation { Instance: { } released } called && Frees(called.TargetMethod) => released,
            _ => null,
        };

    internal bool Suspends(ITypeSymbol? type)
        => type is not null && Releases.FirstOrDefault(static contract => !contract.ReturnsVoid) is { } asynchronous
        && type.FindImplementationForInterfaceMember(asynchronous) is IMethodSymbol held && (held.IsAsync || FindAttribute(held, _machine) is not null);

    internal bool Detached(ITypeSymbol? type)
        => type switch {
            IArrayTypeSymbol { ElementType: var element } => Detached(element),
            ITypeSymbol { TypeKind: TypeKind.Enum } or { SpecialType: >= SpecialType.System_Boolean and <= SpecialType.System_String } => true,
            INamedTypeSymbol { TypeArguments: [var value] } held => Detached(value)
                && (held.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T || IsSame(held, _promise) || IsSame(held, _answer)),
            _ => false,
        };

    private bool Disposes(ITypeSymbol face) => IsSame(face, _disposable) || IsSame(face, _asynchronous);

    internal bool Imported(IMethodSymbol method) => method.GetDllImportData() is not null || FindAttribute(method, _import) is not null;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeOptions {
    extension(AttributeData? mark) {
        internal TypedConstant Option(ISymbol? option) => mark?.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, option?.Name, StringComparison.Ordinal)).Value ?? default;
    }
}
