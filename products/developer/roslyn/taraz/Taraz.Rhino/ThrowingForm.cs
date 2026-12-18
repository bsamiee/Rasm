using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record KeyContract(IMethodSymbol Attempt, ImmutableArray<ISymbol> Tests, ImmutableArray<ISymbol> Removals, IPropertySymbol? Keys);

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class KeySymbols(CompilationStart host) {
    private readonly ISymbol? _enumReader = host.Members("M:Rhino.Collections.ArchivableDictionary.GetEnumValue``1").SingleOrDefault();

    private readonly ISymbol? _childReader = host.Members("M:Rhino.PersistentSettings.GetChild(System.String)").SingleOrDefault();

    private readonly ImmutableArray<ISymbol> _childRemovals = host.Members("M:Rhino.PersistentSettings.DeleteChild(System.String)");

    private readonly ImmutableArray<ISymbol> _valueRemovals = host.Members(
        "M:Rhino.PersistentSettings.DeleteItem(System.String)", "M:Rhino.Collections.ArchivableDictionary.Remove(System.String)",
        "O:Rhino.Collections.ArchivableDictionary.RemoveEnumValue", "M:Rhino.Collections.ArchivableDictionary.Clear");

    internal INamedTypeSymbol? MissingKey { get; } = host.Type(typeof(KeyNotFoundException));

    internal ImmutableArray<ISymbol> Projections { get; } = host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Select)}");

    internal ImmutableArray<ISymbol> Containments { get; } = host.Members(
        $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Contains)}", $"M:{typeof(ICollection<>).FullName}.{nameof(ICollection<>.Contains)}(`0)");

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
            ? new KeyContract(attempt, [attempt], _childRemovals, owner.GetMembers("ChildKeys").OfType<IPropertySymbol>().SingleOrDefault())
            : new KeyContract(attempt, [
                .. methods["ContainsKey"], .. methods.Where(static overloads => overloads.Key is not "TryGetChild").SelectMany(static overloads => overloads).Where(IsKeyAttempt),
            ], _valueRemovals, owner.GetMembers("Keys").OfType<IPropertySymbol>().SingleOrDefault())))
        .ToImmutableDictionary(static row => row.Reader, static row => row.Contract, SymbolEqualityComparer.Default);

    internal (IOperation? Owner, IOperation? Key, IOperation? Fallback, string? EnumName) Read(IOperation operation)
        => operation switch {
            IInvocationOperation { Instance: var owner, TargetMethod: { TypeArguments: [{ TypeKind: TypeKind.Enum } enumeration] } method } when IsSame(method, _enumReader)
                => (owner, null, null, enumeration.MetadataName),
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
    IOperation read, IOperation owner, IOperation? key, IOperation? fallback, string? enumName, KeyContract contract, KeySymbols sdk, DataFlow flow) {
    private readonly ImmutableArray<IOperation> _keys = key is null ? [] : flow.ReachingDefinitions(key);

    internal bool IsUnchecked
        => !IsListed()
        && (!flow.Guarded(read, (condition, outcome) => outcome && IsTest(condition))
            || flow.Before(read, step => IsTest(step) || IsRemoval(step)).Nearest.Any(step => IsRemoval(step) && flow.Reaches(step, read, IsTest)));

    // --- [KEYS]

    private static bool IsText(ImmutableArray<IOperation> origins, object? text) => origins is [{ ConstantValue: { HasValue: true, Value: var constant } }] && Equals(constant, text);

    private bool IsSameOwner(IOperation other) => flow.SameOrigin(owner, other, static _ => true);

    private bool IsSameKey(IOperation other)
        => (enumName, _keys) switch {
            ( { } name, _) => IsText(flow.ReachingDefinitions(other), name),
            (null, [{ ConstantValue: { HasValue: true, Value: var text } }]) => IsText(flow.ReachingDefinitions(other), text),
            _ => flow.SameOrigin(key, other, static _ => true),
        };

    private bool IsKeyList(IOperation source)
        => flow.ReachingDefinitions(source) is [IPropertyReferenceOperation { Instance: { } listed, Property: var keys }] && IsSame(keys, contract.Keys) && IsSameOwner(listed);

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
            ( { } removed, _) => IsSameKey(removed),
            (_, [{ MetadataName: var name }]) => enumName is null ? IsText(_keys, name) : string.Equals(enumName, name, StringComparison.Ordinal),
            _ => true,
        };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UncheckedKeyReadRule() : CompilationStartAnalyzer(Descriptors.UncheckedKeyRead) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        KeySymbols sdk = host.Table(static start => new KeySymbols(start));

        bool IsCaught(IOperation read)
            => Iterate(read.Parent, static child => child.Parent).TakeWhile(static ancestor => ancestor is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .Any(ancestor => ancestor.Parent is ITryOperation attempt && ancestor == attempt.Body
                    && attempt.Catches.Any(handler => handler.ExceptionType is INamedTypeSymbol caught && InheritsFrom(sdk.MissingKey, caught)
                        && SingleOperation(handler.Handler) is not IThrowOperation
                        && handler.Filter is null or { ConstantValue: { HasValue: true, Value: true } }));

        return [
            new AnalyzerAction.MemberReference([.. sdk.Contracts.Keys], (read, analysis)
                => TargetSymbol(read) is { } member && sdk.Contracts.TryGetValue(OriginalDeclaration(member), out KeyContract? contract)
                    && sdk.Read(read) is ({ } owner, var key, var fallback, var enumName) && !IsCapturedAsSyntax(read, host) && !IsCaught(read)
                    && new KeyRead(read, owner, key, fallback, enumName, contract, sdk, host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken)).IsUnchecked
                    ? [Diagnostic.Create(Descriptors.UncheckedKeyRead, read.Syntax.GetLocation(), read.Syntax, DisplayName(contract.Attempt))]
                    : []),
        ];
    }
}
