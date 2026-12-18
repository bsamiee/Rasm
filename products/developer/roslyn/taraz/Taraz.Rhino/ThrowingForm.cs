using System.Collections.Immutable;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record KeyContract(IMethodSymbol Attempt, ImmutableArray<ISymbol> Tests, ImmutableArray<ISymbol> Removals, IPropertySymbol? Keys);

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class KeySymbols(CompilationStart host) {
    private readonly ISymbol? _enumReader = host.Members("M:Rhino.Collections.ArchivableDictionary.GetEnumValue``1").FirstOrDefault();

    private readonly ISymbol? _childReader = host.Members("M:Rhino.PersistentSettings.GetChild(System.String)").FirstOrDefault();

    private readonly ImmutableArray<ISymbol> _childAttempts = host.Members("O:Rhino.PersistentSettings.TryGetChild");

    private readonly IPropertySymbol? _childKeys = host.Members("P:Rhino.PersistentSettings.ChildKeys").OfType<IPropertySymbol>().FirstOrDefault();

    private readonly ImmutableArray<IPropertySymbol> _valueKeys = [
        .. host.Members("P:Rhino.PersistentSettings.Keys", "P:Rhino.Collections.ArchivableDictionary.Keys").OfType<IPropertySymbol>(),
    ];

    private readonly ImmutableArray<ISymbol> _containsKeys = host.Members(
        "M:Rhino.PersistentSettings.ContainsKey(System.String)", "M:Rhino.Collections.ArchivableDictionary.ContainsKey(System.String)");

    private readonly ImmutableArray<ISymbol> _childRemovals = host.Members("M:Rhino.PersistentSettings.DeleteChild(System.String)");

    private readonly ImmutableArray<ISymbol> _valueRemovals = host.Members(
        "M:Rhino.PersistentSettings.DeleteItem(System.String)", "M:Rhino.Collections.ArchivableDictionary.Remove(System.String)",
        "O:Rhino.Collections.ArchivableDictionary.RemoveEnumValue", "M:Rhino.Collections.ArchivableDictionary.Clear",
        "M:Rhino.Collections.ArchivableDictionary.ReplaceContentsWith(Rhino.Collections.ArchivableDictionary)");

    internal INamedTypeSymbol? MissingKey { get; } = host.Type(typeof(KeyNotFoundException));

    internal ImmutableArray<ISymbol> Projections { get; } = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");

    internal ImmutableArray<ISymbol> Containments { get; } = host.Members(
        $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Contains)}", $"M:{typeof(ICollection<>).FullName}.{nameof(ICollection<>.Contains)}(`0)",
        "O:System.MemoryExtensions.Contains");

    internal ImmutableArray<ISymbol> SpanTypes { get; } = host.Members("T:System.ReadOnlySpan`1", "T:System.Span`1");

    internal ImmutableArray<ISymbol> MemberNames { get; } = host.Members($"P:{typeof(MemberInfo).FullName}.{nameof(MemberInfo.Name)}");

    internal ImmutableDictionary<ISymbol, KeyContract> Contracts
        => field ??= (
        from owner in host.Members("T:Rhino.PersistentSettings", "T:Rhino.Collections.ArchivableDictionary").OfType<INamedTypeSymbol>()
        let methods = owner.GetMembers().OfType<IMethodSymbol>().Where(static method => method is { IsStatic: false, DeclaredAccessibility: Accessibility.Public })
            .ToLookup(static method => method.Name, StringComparer.Ordinal)
        from reader in methods.SelectMany(static overloads => overloads)
        from attempt in methods[AttemptName(reader)]
        where IsAttemptOf(attempt, reader)
        let member = AssociatedMember(reader)
        select (Reader: member, Contract: IsSame(member, _childReader)
            ? new KeyContract(attempt, [attempt], _childRemovals, _childKeys)
            : new KeyContract(attempt, [
                .. _containsKeys.Where(contains => IsSame(contains.ContainingType, owner)),
                .. methods.SelectMany(static overloads => overloads).Where(method => !IsOneOf(method, _childAttempts) && IsKeyAttempt(method)),
            ], _valueRemovals, _valueKeys.FirstOrDefault(keys => IsSame(keys.ContainingType, owner)))))
        .ToImmutableDictionary(static row => row.Reader, static row => row.Contract, SymbolEqualityComparer.Default);

    internal (IOperation? Owner, IOperation? Key, IOperation? Fallback, ITypeSymbol? EnumType) Read(IOperation operation)
        => operation switch {
            IInvocationOperation { Instance: var owner, TargetMethod: { TypeArguments: [{ TypeKind: TypeKind.Enum or TypeKind.TypeParameter } enumeration] } method }
                when IsSame(method, _enumReader) => (owner, null, null, enumeration),
            IInvocationOperation { Instance: var owner } call when Argument(call, 0) is { } key => (owner, key, Argument(call, 1), null),
            IPropertyReferenceOperation { Instance: var owner, Arguments: [{ Value: var key }] } access when !IsWriteOnly(access) => (owner, key, null, null),
            _ => default,
        };

    private static string AttemptName(IMethodSymbol reader)
        => reader switch {
            { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsIndexer: true } } => "TryGetValue",
            { MethodKind: MethodKind.Ordinary, Name: ['G', 'e', 't', ..] } => $"Try{reader.Name}",
            _ => "",
        };

    private static bool IsKeyAttempt(IMethodSymbol method)
        => method is {
            Name: ['T', 'r', 'y', 'G', 'e', 't', ..], ReturnType.SpecialType: SpecialType.System_Boolean,
            Parameters: [{ Type.SpecialType: SpecialType.System_String }, { RefKind: RefKind.Out }],
        };

    private bool IsAttemptOf(IMethodSymbol attempt, IMethodSymbol reader)
        => attempt.Arity == reader.Arity && attempt.ReturnType.SpecialType is SpecialType.System_Boolean
        && (attempt.IsGenericMethod ? attempt.Construct([.. reader.TypeParameters]) : attempt).Parameters
            is [{ RefKind: RefKind.None, Type.SpecialType: SpecialType.System_String } key, { RefKind: RefKind.Out, Type: var result }, .. var fallbacks]
        && SymbolEqualityComparer.Default.Equals(result, reader.ReturnType)
        && (IsSame(reader, _enumReader)
            ? fallbacks.IsEmpty
            : reader.Parameters.Length == fallbacks.Length + 1 && reader.Parameters.Zip([key, .. fallbacks], static (parameter, counterpart)
                => parameter.RefKind == counterpart.RefKind && SymbolEqualityComparer.Default.Equals(parameter.Type, counterpart.Type)).All(static isSame => isSame));
}

file sealed class KeyRead(
    IOperation read, IOperation owner, IOperation? key, IOperation? fallback, ITypeSymbol? enumType, KeyContract contract, KeySymbols sdk, DataFlow flow) {
    private readonly ImmutableArray<IOperation> _keys = key is null ? [] : flow.ReachingDefinitions(key);

    internal bool IsUnchecked
        => (!IsListed() && !flow.Guarded(read, (condition, outcome) => outcome && IsTest(condition)))
        || flow.Before(read, step => IsTest(step) || IsRemoval(step)).Nearest.Any(step => IsRemoval(step) && flow.Reaches(step, read, IsTest));

    // --- [KEYS]

    private bool IsSameOwner(IOperation other) => flow.SameOrigin(owner, other, static _ => true);

    private bool MatchesEnumKey(ImmutableArray<IOperation> origins, ITypeSymbol type)
        => origins is [var origin]
        && ((origin is IPropertyReferenceOperation { Instance: { } operand, Property: var property } && IsOneOf(property, sdk.MemberNames)
                && flow.ReachingDefinitions(operand) is [ITypeOfOperation { TypeOperand: var named }] && SymbolEqualityComparer.Default.Equals(named, type))
            || (type.TypeKind is TypeKind.Enum && origin.ConstantValue is { HasValue: true, Value: string constant } && string.Equals(constant, type.MetadataName, StringComparison.Ordinal)));

    private bool IsSameKey(IOperation other)
        => (enumType, _keys) switch {
            ( { } type, _) => MatchesEnumKey(flow.ReachingDefinitions(other), type),
            (null, [{ ConstantValue: { HasValue: true, Value: var text } }])
                => flow.ReachingDefinitions(other) is [{ ConstantValue: { HasValue: true, Value: var constant } }] && Equals(constant, text),
            _ => flow.SameOrigin(key, other, static _ => true),
        };

    private bool IsKeyList(IOperation source)
        => flow.ReachingDefinitions(source, step => step is IConversionOperation { IsImplicit: true, Operand: var operand, Type: var type } && IsOneOf(type, sdk.SpanTypes) ? operand : null)
            is [IPropertyReferenceOperation { Instance: { } listed, Property: var keys }]
        && IsSame(keys, contract.Keys) && IsSameOwner(listed);

    private bool IsListed()
        => ((key is not null && Variable(SkipConversions(key)) is ILocalSymbol { IsForEach: true, RefKind: RefKind.None } iterator ? iterator
            : _keys is [var origin] ? Variable(origin) : null) is { } variable && Iterate(read.Parent, static child => child.Parent)
            .TakeWhile(static ancestor => ancestor is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
            .OfType<IForEachLoopOperation>().Any(loop => loop.Locals.Any(local => IsSame(local, variable)) && IsKeyList(loop.Collection)))
        || (_keys is [IParameterReferenceOperation { Parameter: { Ordinal: 0, ContainingSymbol: var function } }]
            && FirstAncestor<IAnonymousFunctionOperation>(read, static _ => true) is {
                Symbol: var selector, Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation projection } },
            }
            && IsSame(function, selector) && IsOneOf(projection.TargetMethod, sdk.Projections) && Receiver(projection) is { } source && IsKeyList(source));

    // --- [TESTS]

    private bool IsTest(IOperation operation)
        => SkipConversions(operation) is IInvocationOperation { TargetMethod: var method, Arguments: var arguments } test && (IsOneOf(method, sdk.Containments)
            ? arguments.Length == (test.Instance is null ? 2 : 1) && Argument(test, arguments.Length - 1) is { } element && IsSameKey(element)
                && Receiver(test) is { } listed && IsKeyList(listed)
            : test.Instance is { } tested && Argument(test, 0) is { } name && IsSameKey(name) && IsSameOwner(tested)
                && (IsOneOf(method, contract.Tests) || (IsSame(method, contract.Attempt)
                    && fallback is not null && Argument(test, 2) is { } alternative && flow.SameOrigin(fallback, alternative, static _ => true))));

    private bool IsRemoval(IOperation operation)
        => operation is IInvocationOperation { Instance: { } edited, TargetMethod: var method } edit && IsOneOf(method, contract.Removals) && IsSameOwner(edited)
        && (Argument(edit, 0), method.TypeArguments) switch {
            ( { Type.SpecialType: SpecialType.System_String } removed, _) => IsSameKey(removed),
            (_, [var removedType]) => enumType is not null ? SymbolEqualityComparer.Default.Equals(enumType, removedType) : MatchesEnumKey(_keys, removedType),
            _ => true,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncheckedKeyReadRule() : CompilationStartAnalyzer(Descriptors.UncheckedKeyRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:Rhino.PersistentSettings") is null && host.Type("T:Rhino.Collections.ArchivableDictionary") is null) return [];

        KeySymbols sdk = host.Table(static start => new KeySymbols(start));

        bool IsCaught(IOperation read)
            => Iterate(read.Parent, static child => child.Parent).TakeWhile(static ancestor => ancestor is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .Any(ancestor => ancestor.Parent is ITryOperation attempt && ancestor == attempt.Body
                    && attempt.Catches.Any(handler => handler.ExceptionType is INamedTypeSymbol caught && InheritsFrom(sdk.MissingKey, caught)
                        && SingleOperation(handler.Handler) is not IThrowOperation
                        && handler.Filter is null or { ConstantValue: { HasValue: true, Value: true } }));

        return sdk.Contracts.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. sdk.Contracts.Keys], (read, analysis)
                => TargetSymbol(read) is { } member && sdk.Contracts.TryGetValue(OriginalDeclaration(member), out KeyContract? contract)
                    && sdk.Read(read) is ({ } owner, var key, var fallback, var enumType) && !IsCapturedAsSyntax(read, host) && !IsCaught(read)
                    && new KeyRead(read, owner, key, fallback, enumType, contract, sdk, host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken)).IsUnchecked
                    ? [Diagnostic.Create(Descriptors.UncheckedKeyRead, read.Syntax.GetLocation(), read.Syntax, DisplayName(contract.Attempt))]
                    : []),
        ];
    }
}
