using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class LanguageExtSymbols(CompilationStart host) {
    private static readonly ImmutableArray<string> s_maps = ["T:LanguageExt.AtomHashMap`2", "T:LanguageExt.AtomHashMap`3"];
    private static readonly ImmutableArray<string> s_atoms = [
        .. s_maps, "T:LanguageExt.Atom`1", "T:LanguageExt.Atom`2", "T:LanguageExt.AtomSeq`1", "T:LanguageExt.AtomQue`1", "T:LanguageExt.Ref`1",
        "T:LanguageExt.VersionHashMap`2", "T:LanguageExt.VersionHashMap`3", "T:LanguageExt.VersionHashMap`6",
    ];
    private readonly INamedTypeSymbol? _lower = host.Type("T:LanguageExt.Lower");
    private readonly ImmutableArray<INamedTypeSymbol> _failures = [.. new[] { host.Type(typeof(Exception)), host.Type("T:LanguageExt.Common.Error") }.OfType<INamedTypeSymbol>()];
    private readonly ImmutableHashSet<ISymbol> _results = [
        with(SymbolEqualityComparer.Default),
        .. host.Members("T:LanguageExt.Fin`1", "T:LanguageExt.Either`2", "T:LanguageExt.Validation`2", "T:LanguageExt.Try`1", "T:LanguageExt.Option`1",
            "T:LanguageExt.Fin", "T:LanguageExt.Either`1", "T:LanguageExt.Validation`1", "T:LanguageExt.Try", "T:LanguageExt.Option"),
    ];
    private readonly ImmutableHashSet<ISymbol> _effects = [
        with(SymbolEqualityComparer.Default),
        .. host.Members("T:LanguageExt.IO`1", "T:LanguageExt.IO", "T:LanguageExt.Eff", "T:LanguageExt.Eff`1", "T:LanguageExt.Eff`2"),
    ];

    internal INamedTypeSymbol? Prelude { get; } = host.Type("T:LanguageExt.Prelude");

    internal INamedTypeSymbol? Fin { get; } = host.Type("T:LanguageExt.Fin`1");

    internal INamedTypeSymbol? Validation { get; } = host.Type("T:LanguageExt.Validation`2");

    internal INamedTypeSymbol? Either { get; } = host.Type("T:LanguageExt.Either`2");

    internal INamedTypeSymbol? Try { get; } = host.Type("T:LanguageExt.Try`1");

    internal INamedTypeSymbol? Option { get; } = host.Type("T:LanguageExt.Option`1");

    internal INamedTypeSymbol? Seq { get; } = host.Type("T:LanguageExt.Seq`1");

    internal INamedTypeSymbol? IOModule { get; } = host.Type("T:LanguageExt.IO");

    internal INamedTypeSymbol? IO { get; } = host.Type("T:LanguageExt.IO`1");

    internal INamedTypeSymbol? EnvIO { get; } = host.Type("T:LanguageExt.EnvIO");

    internal INamedTypeSymbol? Kind { get; } = host.Type("T:LanguageExt.Traits.K`2");

    internal INamedTypeSymbol? Unit { get; } = host.Type("T:LanguageExt.Unit");

    internal INamedTypeSymbol? Error { get; } = host.Type("T:LanguageExt.Common.Error");

    internal INamedTypeSymbol? Expected { get; } = host.Type("T:LanguageExt.Common.Expected");

    internal INamedTypeSymbol? Exceptional { get; } = host.Type("T:LanguageExt.Common.Exceptional");

    internal INamedTypeSymbol? ManyErrors { get; } = host.Type("T:LanguageExt.Common.ManyErrors");

    internal ImmutableArray<INamedTypeSymbol> AtomMaps { get; } = [.. host.Members(s_maps).OfType<INamedTypeSymbol>()];

    internal ImmutableArray<INamedTypeSymbol> Atoms { get; } = [.. host.Members(s_atoms).OfType<INamedTypeSymbol>()];

    internal ImmutableArray<ISymbol> ErrorFactories { get; } = host.Members("O:LanguageExt.Common.Error.New");

    internal ImmutableArray<ISymbol> Applies { get; } = host.Members("O:LanguageExt.ApplicativeExtensions.Apply");

    internal ImmutableArray<ISymbol> ToNullables { get; } = host.Members("O:LanguageExt.OptionExtensions.ToNullable");

    internal ImmutableArray<ISymbol> UnsafeValues { get; } = host.Members("O:LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions.ValueUnsafe");

    internal ImmutableArray<ISymbol> Lifts { get; } = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    internal ImmutableArray<ISymbol> Transactions { get; } = host.Members(
        "O:LanguageExt.Prelude.atomic", "O:LanguageExt.Prelude.atomicIO", "O:LanguageExt.Prelude.snapshot", "O:LanguageExt.Prelude.serial");

    internal ImmutableArray<ISymbol> Runs { get; } = host.Members(
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.Run", "O:LanguageExt.IOExtensions.RunAsync",
        "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync",
        "O:LanguageExt.EffExtensions.Run", "O:LanguageExt.EffExtensions.RunAsync", "O:LanguageExt.EffExtensions.RunUnsafe", "O:LanguageExt.EffExtensions.RunUnsafeAsync");

    internal ImmutableArray<ISymbol> EnvIOFactories { get; } = host.Members("O:LanguageExt.EnvIO.New");

    internal ISymbol? EnvIOToken { get; } = host.Members("F:LanguageExt.EnvIO.Token").FirstOrDefault();

    internal INamedTypeSymbol? Fork { get; } = host.Type("T:LanguageExt.ForkIO`1");

    internal INamedTypeSymbol? Trampoline { get; } = host.Type("T:LanguageExt.Trampoline`1");

    internal INamedTypeSymbol? Ref { get; } = host.Type("T:LanguageExt.Ref`1");

    internal INamedTypeSymbol? Fallible { get; } = host.Type("T:LanguageExt.Traits.Fallible`2");

    internal ImmutableArray<INamedTypeSymbol> Maps { get; }
        = [.. host.Members("T:LanguageExt.HashMap`2", "T:LanguageExt.HashMap`3", "T:LanguageExt.Map`2", "T:LanguageExt.Map`3").OfType<INamedTypeSymbol>()];

    internal ImmutableArray<ISymbol> Identities { get; } = host.Members("O:LanguageExt.Prelude.identity");

    internal ISymbol? CaseProperty { get; } = host.Members("P:LanguageExt.Option`1.Case").FirstOrDefault();

    internal ImmutableArray<ISymbol> SuccessTests { get; } = host.Members(
        "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Validation`2.IsSuccess");

    internal ImmutableArray<ISymbol> FailureTests { get; } = host.Members(
        "P:LanguageExt.Option`1.IsNone", "P:LanguageExt.Fin`1.IsFail", "P:LanguageExt.Either`2.IsLeft", "P:LanguageExt.Validation`2.IsFail");

    internal ImmutableArray<ISymbol> SuccessCases { get; } = host.Members(
        "T:LanguageExt.Fin`1.Succ", "T:LanguageExt.Either`2.Right", "T:LanguageExt.Validation`2.Success");

    internal ImmutableArray<ISymbol> FailureCases { get; } = host.Members(
        "T:LanguageExt.Fin`1.Fail", "T:LanguageExt.Either`2.Left", "T:LanguageExt.Validation`2.Fail");

    internal ImmutableArray<ISymbol> Matches { get; } = host.Members(
        "O:LanguageExt.Fin`1.Match", "O:LanguageExt.Option`1.Match", "O:LanguageExt.Either`2.Match", "O:LanguageExt.Validation`2.Match", "O:LanguageExt.Try`1.Match");

    internal ImmutableArray<ISymbol> Fallbacks { get; } = host.Members("O:LanguageExt.Option`1.IfNone");

    internal ImmutableArray<ISymbol> Nones { get; } = host.Members("F:LanguageExt.Prelude.None", "F:LanguageExt.Option`1.None");

    internal ImmutableArray<ISymbol> Somes { get; } = host.Members("O:LanguageExt.Prelude.Some");

    internal ImmutableArray<ISymbol> Pures { get; } = host.Members(
        "O:LanguageExt.IO.pure", "O:LanguageExt.Fin.Succ", "O:LanguageExt.Prelude.Some", "O:LanguageExt.Prelude.Pure", "O:LanguageExt.Prelude.Right",
        "O:LanguageExt.Prelude.Success", "O:LanguageExt.Prelude.FinSucc", "O:LanguageExt.Prelude.SuccessEff", "O:LanguageExt.Either.Right", "O:LanguageExt.Eff`1.Pure");

    internal IMethodSymbol? Add { get; } = host.Members("M:LanguageExt.Seq`1.Add(`0)").OfType<IMethodSymbol>().FirstOrDefault();

    internal IMethodSymbol? Cons { get; } = host.Members("M:LanguageExt.Prelude.Cons``1(``0,LanguageExt.Seq{``0})").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> ErrorThrows { get; } = host.Members("M:LanguageExt.Common.Error.Throw", "M:LanguageExt.Common.Error.Throw``1");

    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    internal ImmutableArray<ISymbol> Acquisitions { get; } = host.Members("O:LanguageExt.Prelude.use", "O:LanguageExt.Prelude.useAsync");

    internal ISymbol? Bracket { get; } = host.Members("M:LanguageExt.IO`1.Bracket").FirstOrDefault();

    internal ISymbol? BracketFail { get; } = host.Members("M:LanguageExt.IO`1.BracketFail").FirstOrDefault();

    private readonly ImmutableArray<ISymbol> _scopes = host.Members("M:LanguageExt.IO`1.Bracket", "M:LanguageExt.IO`1.BracketFail", "O:LanguageExt.IO`1.Fork");
    private readonly ImmutableArray<ISymbol> _steps
        = host.Members("O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.Map", "O:LanguageExt.IO`1.Select", "O:LanguageExt.IO`1.SelectMany");

    internal ImmutableArray<ISymbol> TryLifts { get; } = host.Members("O:LanguageExt.Try.lift");

    internal ImmutableArray<ISymbol> TryRuns { get; } = host.Members("O:LanguageExt.TryExtensions.Run");

    internal ImmutableHashSet<ISymbol> Narrowings
        => field ??= [
            with(SymbolEqualityComparer.Default),
            .. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
                .Concat(from type in _types
                        from block in type.GetTypeMembers()
                        where block.IsExtension
                        from member in block.GetMembers().OfType<IMethodSymbol>()
                        where member.Name is WellKnownMemberNames.UnaryPlusOperatorName or WellKnownMemberNames.RightShiftOperatorName
                        select member)
                .Where(method => method.Parameters is [{ Type: var carrier }, .. var markers] && IsSame(carrier, Kind) && markers.All(marker => IsSame(marker.Type, _lower))),
        ];

    internal ImmutableArray<ISymbol> Sequences
        => field.IsDefault ? field = [
            .. _types.SelectMany(static type => type.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(type))
                .SelectMany(static type => type.GetMembers(WellKnownMemberNames.RightShiftOperatorName))
                .Where(static member => member is IMethodSymbol { MethodKind: MethodKind.UserDefinedOperator }),
        ] : field;

    private readonly ConcurrentDictionary<string, ImmutableArray<IMethodSymbol>> _overloads = new(StringComparer.Ordinal);
    private readonly ImmutableArray<INamedTypeSymbol> _types = [.. host.Type("T:LanguageExt.Prelude")?.ContainingNamespace.GetTypeMembers() ?? []];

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
        => OriginalDeclaration(method) is IMethodSymbol definition
        && (definition switch {
            { IsExtensionMethod: true, Parameters: [var receiver, ..] } => receiver.Type,
            { IsStatic: false } => definition.ContainingType,
            _ => null,
        }) is INamedTypeSymbol { TypeArguments: [.., var element] } carrier
        && IsKind(carrier) && SymbolEqualityComparer.Default.Equals(definition.ReturnType, element) && !IsOneOf(definition, Methods("Flatten", "flatten"))
        && definition.Parameters.Skip(definition.IsExtensionMethod ? 1 : 0).All(static parameter => parameter.IsOptional);

    internal IOperation? NarrowedOperand(IOperation operation)
        => operation switch {
            IInvocationOperation call when HasNoArguments(call) && Narrowings.Contains(OriginalDeclaration(call.TargetMethod)) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Narrowings.Contains(OriginalDeclaration(method)) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Narrowings.Contains(OriginalDeclaration(method)) => binary.LeftOperand,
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

    private bool IsScopeEnd(IOperation operation) => operation is IInvocationOperation { TargetMethod: var method } && (IsOneOf(method, _scopes) || IsOneOf(method, Runs));

    private bool IsSequenced(IOperation operation)
        => operation is IArgumentOperation or IDelegateCreationOperation or IAnonymousFunctionOperation or IBlockOperation or IReturnOperation or IConversionOperation
            or IConditionalOperation or ISwitchExpressionOperation or ISwitchExpressionArmOperation or ITranslatedQueryOperation
        || (operation is IBinaryOperation { OperatorMethod: { } method } && InAssemblyOf(method, Prelude))
        || (operation is IInvocationOperation call && IsOneOf(call.TargetMethod, _steps)) || NarrowedOperand(operation) is not null;
}
