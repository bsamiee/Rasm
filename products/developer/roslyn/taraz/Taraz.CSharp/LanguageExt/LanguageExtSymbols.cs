using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class LanguageExtSymbols(CompilationStart host, INamedTypeSymbol? prelude) {
    private static readonly ImmutableArray<string> s_maps = ["T:LanguageExt.AtomHashMap`2", "T:LanguageExt.AtomHashMap`3"];
    private static readonly ImmutableArray<string> s_atoms = [
        .. s_maps, "T:LanguageExt.Atom`1", "T:LanguageExt.Atom`2", "T:LanguageExt.AtomSeq`1", "T:LanguageExt.AtomQue`1", "T:LanguageExt.Ref`1",
        "T:LanguageExt.VersionHashMap`2", "T:LanguageExt.VersionHashMap`3", "T:LanguageExt.VersionHashMap`6",
    ];
    private readonly INamedTypeSymbol? _lower = Type(host, prelude, "T:LanguageExt.Lower");
    private readonly ImmutableArray<INamedTypeSymbol> _failures = [.. new[] { host.Type(typeof(Exception)), Type(host, prelude, "T:LanguageExt.Common.Error") }.OfType<INamedTypeSymbol>()];
    private readonly ImmutableHashSet<ISymbol> _results = [
        with(SymbolEqualityComparer.Default),
        .. Resolve(host, prelude,
            "T:LanguageExt.Fin`1", "T:LanguageExt.Either`2", "T:LanguageExt.Validation`2", "T:LanguageExt.Try`1", "T:LanguageExt.Option`1",
            "T:LanguageExt.Fin", "T:LanguageExt.Either`1", "T:LanguageExt.Validation`1", "T:LanguageExt.Try", "T:LanguageExt.Option"),
    ];
    private readonly ImmutableHashSet<ISymbol> _effects = [
        with(SymbolEqualityComparer.Default),
        .. Resolve(host, prelude, "T:LanguageExt.IO`1", "T:LanguageExt.IO", "T:LanguageExt.Eff", "T:LanguageExt.Eff`1", "T:LanguageExt.Eff`2"),
    ];
    private readonly ImmutableArray<ISymbol> _scopes = Resolve(host, prelude, "M:LanguageExt.IO`1.Bracket", "M:LanguageExt.IO`1.BracketFail", "O:LanguageExt.IO`1.Fork");
    private readonly ConcurrentDictionary<string, ImmutableArray<IMethodSymbol>> _overloads = new(StringComparer.Ordinal);
    private readonly ImmutableArray<INamedTypeSymbol> _types = prelude is null
        ? []
        : [.. prelude.ContainingNamespace.GetTypeMembers().SelectMany(static type => type.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(type))];

    internal LanguageExtSymbols(CompilationStart host) : this(host, host.Type("T:LanguageExt.Prelude")) { }

    internal INamedTypeSymbol? Prelude { get; } = prelude;

    internal INamedTypeSymbol? Fin { get; } = Type(host, prelude, "T:LanguageExt.Fin`1");

    internal INamedTypeSymbol? Validation { get; } = Type(host, prelude, "T:LanguageExt.Validation`2");

    internal INamedTypeSymbol? Either { get; } = Type(host, prelude, "T:LanguageExt.Either`2");

    internal INamedTypeSymbol? Try { get; } = Type(host, prelude, "T:LanguageExt.Try`1");

    internal INamedTypeSymbol? Option { get; } = Type(host, prelude, "T:LanguageExt.Option`1");

    internal INamedTypeSymbol? Seq { get; } = Type(host, prelude, "T:LanguageExt.Seq`1");

    internal INamedTypeSymbol? IOModule { get; } = Type(host, prelude, "T:LanguageExt.IO");

    internal INamedTypeSymbol? IO { get; } = Type(host, prelude, "T:LanguageExt.IO`1");

    internal INamedTypeSymbol? EnvIO { get; } = Type(host, prelude, "T:LanguageExt.EnvIO");

    internal INamedTypeSymbol? Kind { get; } = Type(host, prelude, "T:LanguageExt.Traits.K`2");

    internal INamedTypeSymbol? Unit { get; } = Type(host, prelude, "T:LanguageExt.Unit");

    internal INamedTypeSymbol? Error { get; } = Type(host, prelude, "T:LanguageExt.Common.Error");

    internal INamedTypeSymbol? Expected { get; } = Type(host, prelude, "T:LanguageExt.Common.Expected");

    internal ImmutableArray<INamedTypeSymbol> AtomMaps { get; } = [.. Resolve(host, prelude, s_maps).OfType<INamedTypeSymbol>()];

    internal ImmutableArray<INamedTypeSymbol> Atoms { get; } = [.. Resolve(host, prelude, s_atoms).OfType<INamedTypeSymbol>()];

    internal ImmutableArray<INamedTypeSymbol> Maps { get; }
        = [.. Resolve(host, prelude, "T:LanguageExt.HashMap`2", "T:LanguageExt.HashMap`3", "T:LanguageExt.Map`2", "T:LanguageExt.Map`3").OfType<INamedTypeSymbol>()];

    internal ImmutableArray<ISymbol> ErrorFactories { get; } = Resolve(host, prelude, "O:LanguageExt.Common.Error.New");

    internal ImmutableArray<ISymbol> Lifts { get; } = Resolve(host, prelude, "O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    internal ImmutableArray<ISymbol> Transactions { get; } = Resolve(host, prelude,
        "O:LanguageExt.Prelude.atomic", "O:LanguageExt.Prelude.atomicIO", "O:LanguageExt.Prelude.snapshot", "O:LanguageExt.Prelude.serial");

    internal ImmutableArray<ISymbol> Runs { get; } = Resolve(host, prelude,
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.Run", "O:LanguageExt.IOExtensions.RunAsync",
        "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync",
        "O:LanguageExt.EffExtensions.Run", "O:LanguageExt.EffExtensions.RunAsync", "O:LanguageExt.EffExtensions.RunUnsafe", "O:LanguageExt.EffExtensions.RunUnsafeAsync");

    internal ImmutableArray<ISymbol> EnvIOFactories { get; } = Resolve(host, prelude, "O:LanguageExt.EnvIO.New");

    internal ImmutableArray<ISymbol> SuccessTests { get; } = Resolve(host, prelude,
        "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Validation`2.IsSuccess");

    internal ImmutableArray<ISymbol> FailureTests { get; } = Resolve(host, prelude,
        "P:LanguageExt.Option`1.IsNone", "P:LanguageExt.Fin`1.IsFail", "P:LanguageExt.Either`2.IsLeft", "P:LanguageExt.Validation`2.IsFail");

    internal ImmutableArray<ISymbol> Matches { get; } = Resolve(host, prelude,
        "O:LanguageExt.Fin`1.Match", "O:LanguageExt.Option`1.Match", "O:LanguageExt.Either`2.Match", "O:LanguageExt.Validation`2.Match", "O:LanguageExt.Try`1.Match");

    internal ImmutableArray<ISymbol> Fallbacks { get; } = Resolve(host, prelude, "O:LanguageExt.Option`1.IfNone");

    internal ImmutableArray<ISymbol> Nones { get; } = Resolve(host, prelude, "F:LanguageExt.Prelude.None", "F:LanguageExt.Option`1.None");

    internal ImmutableArray<ISymbol> Somes { get; } = Resolve(host, prelude, "O:LanguageExt.Prelude.Some");

    internal ImmutableArray<ISymbol> Pures { get; } = Resolve(host, prelude,
        "O:LanguageExt.IO.pure", "O:LanguageExt.Fin.Succ", "O:LanguageExt.Try.Succ", "O:LanguageExt.Validation.Success", "O:LanguageExt.Either.Right",
        "O:LanguageExt.Eff`1.Pure", "O:LanguageExt.Eff`2.Pure", "O:LanguageExt.Prelude.Some", "O:LanguageExt.Prelude.Pure", "O:LanguageExt.Prelude.Right",
        "O:LanguageExt.Prelude.Success", "O:LanguageExt.Prelude.FinSucc", "O:LanguageExt.Prelude.SuccessEff");

    internal ImmutableArray<ISymbol> ErrorThrows { get; } = Resolve(host, prelude, "M:LanguageExt.Common.Error.Throw", "M:LanguageExt.Common.Error.Throw``1");

    internal ImmutableArray<ISymbol> Uses { get; } = Resolve(host, prelude, "O:LanguageExt.Prelude.use");

    internal ImmutableArray<ISymbol> Acquisitions { get; } = Resolve(host, prelude, "O:LanguageExt.Prelude.use", "O:LanguageExt.Prelude.useAsync");

    internal ISymbol? Bracket { get; } = Resolve(host, prelude, "M:LanguageExt.IO`1.Bracket").FirstOrDefault();

    internal ImmutableArray<ISymbol> TryRuns { get; } = Resolve(host, prelude, "O:LanguageExt.TryExtensions.Run");

    internal ImmutableHashSet<ISymbol> Narrowings
        => field ??= [
            with(DeclarationComparer.s_shared),
            .. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
                .Where(method => method.Parameters is [{ Type: var carrier }, .. var markers] && IsSame(carrier, Kind) && markers.All(marker => IsSame(marker.Type, _lower))),
        ];

    internal ImmutableArray<IMethodSymbol> Methods(params ImmutableArray<string> names)
        => [.. names.SelectMany(name => _overloads.GetOrAdd(name, key => [.. _types.SelectMany(type => type.GetMembers(key)).OfType<IMethodSymbol>()]))];

    // --- [TYPES]

    internal bool IsKind(ITypeSymbol? type) => Kind is not null && type is not null && (IsSame(type, Kind) || type.AllInterfaces.Any(contract => IsSame(contract, Kind)));

    internal bool IsResult(ITypeSymbol? type) => HasCarrier(type, _results);

    internal bool IsEffect(ITypeSymbol? type) => HasCarrier(type, _effects);

    internal bool IsFailure(ITypeSymbol? type) => _failures.Any(root => InheritsFrom(type, root));

    private bool HasCarrier(ITypeSymbol? type, ImmutableHashSet<ISymbol> carriers)
        => type is not null
        && (carriers.Contains(type.OriginalDefinition)
            || (type is INamedTypeSymbol { TypeArguments: [var carrier, _] } && IsSame(type, Kind) && carriers.Contains(carrier.OriginalDefinition)));

    // --- [OPERATIONS]

    internal bool IsUnwrap(IMethodSymbol method)
        => (method.ContainingType?.ExtensionParameter, OriginalDeclaration(method)) switch {
            ( { Type: var receiver }, _) => (method.OriginalDefinition, receiver, 0),
            (null, IMethodSymbol { IsExtensionMethod: true, Parameters: [var receiver, ..] } definition) => (definition, receiver.Type, 1),
            (null, IMethodSymbol { IsStatic: false } definition) => (definition, definition.ContainingType, 0),
            _ => default,
        } is ( { } declared, INamedTypeSymbol { TypeArguments: [.., var element] } carrier, var skipped)
        && IsKind(carrier) && SymbolEqualityComparer.Default.Equals(declared.ReturnType, element)
        && !(declared.Name is "Flatten" or "flatten" && InAssemblyOf(declared, Prelude))
        && declared.Parameters.Skip(skipped).All(static parameter => parameter.IsOptional);

    internal IOperation? NarrowedOperand(IOperation operation)
        => operation switch {
            IInvocationOperation call when HasNoArguments(call) && Narrowings.Contains(call.TargetMethod) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Narrowings.Contains(method) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Narrowings.Contains(method) => binary.LeftOperand,
            _ => null,
        };

    internal IOperation? BoundSource(IOperation read, CancellationToken token)
        => read switch {
            { Syntax: IdentifierNameSyntax name, SemanticModel: { } model }
                when model.GetSymbolInfo(name, token).Symbol is IRangeVariableSymbol { DeclaringSyntaxReferences: [var declaration] }
                => Iterate(declaration.GetSyntax(token) switch {
                    FromClauseSyntax { Expression: var source } => source,
                    LetClauseSyntax { Expression: var value } => value,
                    _ => null,
                }, static expression => (expression as ParenthesizedExpressionSyntax)?.Expression).LastOrDefault() is { } bound
                    ? Root(read).Descendants().FirstOrDefault(operation => operation.Syntax == bound)
                    : null,
            IParameterReferenceOperation { IsImplicit: false, Parameter: { } parameter }
                when FirstAncestor<IAnonymousFunctionOperation>(read, function => IsSame(function.Symbol, parameter.ContainingSymbol)) is { Symbol.Parameters.Length: 1 } step
                && DelegateArgument(step) is { Parameter: { } continuation, Parent: IInvocationOperation call }
                && (call.Instance is not null || continuation.Ordinal > 0) && InAssemblyOf(call.TargetMethod, Prelude) => Receiver(call),
            _ => null,
        };

    internal static IArgumentOperation? DelegateArgument(IOperation function)
        => ExplicitParent(function) is IDelegateCreationOperation creation ? ExplicitParent(creation) as IArgumentOperation : null;

    // --- [RESOURCES]

    internal IInvocationOperation? AcquiringCall(IOperation read, CancellationToken token)
        => read.Parent is IPropertyReferenceOperation { Syntax: var outer } && outer == read.Syntax ? null
            : Iterate(BoundSource(read, token), source => NarrowedOperand(source) ?? (SkipConversions(source) is var operand && operand != source ? operand : null))
                .OfType<IInvocationOperation>().FirstOrDefault(call => IsOneOf(call.TargetMethod, Acquisitions));

    internal IOperation? AcquiredValue(IOperation acquisition)
        => Lambda(acquisition) is { } function ? SingleOperation(function.Body)
            : SkipConversions(acquisition) is not IInvocationOperation { Arguments: [{ Value: var argument }], TargetMethod: var lift } ? null
            : IsOneOf(lift, Pures) ? SkipConversions(argument)
            : IsOneOf(lift, Lifts) && Lambda(argument) is { } thunk ? SingleOperation(thunk.Body)
            : null;

    internal IInvocationOperation? EnclosingScope(IOperation acquisition)
        => Iterate(acquisition.Parent, ancestor => IsScopeEnd(ancestor) || !IsSequenced(ancestor) ? null : ancestor.Parent).LastOrDefault(IsScopeEnd) as IInvocationOperation;

    private bool IsScopeEnd(IOperation operation)
        => operation is IInvocationOperation { TargetMethod: var method }
        && (IsOneOf(method, _scopes) || (IsOneOf(method, Runs) && !method.Parameters.Any(parameter => IsSame(parameter.Type, EnvIO))));

    private bool IsSequenced(IOperation operation)
        => operation is IArgumentOperation or IDelegateCreationOperation or IAnonymousFunctionOperation or IBlockOperation or IReturnOperation or IConversionOperation
            or IConditionalOperation or ISwitchExpressionOperation or ISwitchExpressionArmOperation or ITranslatedQueryOperation
        || (operation is IBinaryOperation { OperatorMethod: { } method } && InAssemblyOf(method, Prelude))
        || (operation is IInvocationOperation call && InAssemblyOf(call.TargetMethod, Prelude) && IsEffect(call.Type)
            && Receiver(call) is { } receiver && IsEffect(receiver.Type)
            && !(call.Type is INamedTypeSymbol { TypeArguments: [.., var inner] } && IsEffect(inner)))
        || NarrowedOperand(operation) is not null;

    private static INamedTypeSymbol? Type(CompilationStart host, INamedTypeSymbol? prelude, string id) => prelude is null ? null : host.Type(id);

    private static ImmutableArray<ISymbol> Resolve(CompilationStart host, INamedTypeSymbol? prelude, params ImmutableArray<string> ids) => prelude is null ? [] : host.Members(ids);
}
