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

    internal ImmutableArray<ISymbol> Errors { get; } = host.Members("O:LanguageExt.Common.Error.New");

    internal ImmutableArray<ISymbol> Applies { get; } = host.Members("O:LanguageExt.ApplicativeExtensions.Apply");

    internal ImmutableArray<ISymbol> Nullables { get; } = host.Members("O:LanguageExt.OptionExtensions.ToNullable");

    internal ImmutableArray<ISymbol> Unchecked { get; } = host.Members("O:LanguageExt.UnsafeValueAccess.UnsafeValueAccessExtensions.ValueUnsafe");

    internal ImmutableArray<ISymbol> Lifts { get; } = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    internal ImmutableArray<ISymbol> Transactions { get; } = host.Members(
        "O:LanguageExt.Prelude.atomic", "O:LanguageExt.Prelude.atomicIO", "O:LanguageExt.Prelude.snapshot", "O:LanguageExt.Prelude.serial");

    internal ImmutableArray<ISymbol> Runs { get; } = host.Members(
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.Run", "O:LanguageExt.IOExtensions.RunAsync",
        "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync",
        "O:LanguageExt.EffExtensions.Run", "O:LanguageExt.EffExtensions.RunAsync", "O:LanguageExt.EffExtensions.RunUnsafe", "O:LanguageExt.EffExtensions.RunUnsafeAsync");

    internal ImmutableArray<ISymbol> Environments { get; } = host.Members("O:LanguageExt.EnvIO.New");

    internal ISymbol? Token { get; } = host.Members("F:LanguageExt.EnvIO.Token").FirstOrDefault();

    internal INamedTypeSymbol? Fork { get; } = host.Type("T:LanguageExt.ForkIO`1");

    internal INamedTypeSymbol? Trampoline { get; } = host.Type("T:LanguageExt.Trampoline`1");

    internal INamedTypeSymbol? Ref { get; } = host.Type("T:LanguageExt.Ref`1");

    internal INamedTypeSymbol? Fallible { get; } = host.Type("T:LanguageExt.Traits.Fallible`2");

    internal ImmutableArray<INamedTypeSymbol> Maps { get; }
        = [.. host.Members("T:LanguageExt.HashMap`2", "T:LanguageExt.HashMap`3", "T:LanguageExt.Map`2", "T:LanguageExt.Map`3").OfType<INamedTypeSymbol>()];

    internal ImmutableArray<ISymbol> Identities { get; } = host.Members("O:LanguageExt.Prelude.identity");

    internal ISymbol? Case { get; } = host.Members("P:LanguageExt.Option`1.Case").FirstOrDefault();

    internal ImmutableArray<ISymbol> Succeeded { get; } = host.Members(
        "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Validation`2.IsSuccess");

    internal ImmutableArray<ISymbol> Failed { get; } = host.Members(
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

    internal ImmutableArray<ISymbol> Leaves { get; } = host.Members("O:LanguageExt.Common.Error.FoldM", "O:LanguageExt.Common.Error.ForAllM");

    internal ImmutableArray<ISymbol> Parts { get; } = host.Members("P:LanguageExt.Common.Error.Head", "O:LanguageExt.Common.Error.Filter");

    internal ImmutableArray<ISymbol> Searches { get; } = host.Members(
        "O:LanguageExt.Common.Error.IsType", "O:LanguageExt.Common.Error.HasCode", "O:LanguageExt.Common.Error.Is");

    internal ImmutableArray<ISymbol> Throws { get; } = host.Members("M:LanguageExt.Common.Error.Throw", "M:LanguageExt.Common.Error.Throw``1");

    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    internal ImmutableArray<ISymbol> Leases { get; } = host.Members("O:LanguageExt.Prelude.use", "O:LanguageExt.Prelude.useAsync");

    internal ISymbol? Bracket { get; } = host.Members("M:LanguageExt.IO`1.Bracket").FirstOrDefault();

    internal ISymbol? BracketFail { get; } = host.Members("M:LanguageExt.IO`1.BracketFail").FirstOrDefault();

    private readonly ImmutableArray<ISymbol> _scopes = host.Members("M:LanguageExt.IO`1.Bracket", "M:LanguageExt.IO`1.BracketFail", "O:LanguageExt.IO`1.Fork");
    private readonly ImmutableArray<ISymbol> _steps
        = host.Members("O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.Map", "O:LanguageExt.IO`1.Select", "O:LanguageExt.IO`1.SelectMany");

    internal ImmutableArray<ISymbol> TryLifts { get; } = host.Members("O:LanguageExt.Try.lift");

    internal ImmutableArray<ISymbol> TryRuns { get; } = host.Members("O:LanguageExt.TryExtensions.Run");

    internal ImmutableArray<ISymbol> Handlers { get; } = host.Members("O:LanguageExt.Prelude.catch");

    internal ImmutableArray<ISymbol> Catches { get; } = host.Members("O:LanguageExt.IO`1.Catch");

    internal ImmutableArray<ISymbol> Suspensions { get; } = host.Members(
        "O:LanguageExt.IO.pure", "O:LanguageExt.IO`1.Uninterruptible", "O:LanguageExt.IO`1.Timeout", "O:LanguageExt.IO`1.ApplyBack");

    internal ImmutableArray<ISymbol> Alternatives { get; } = host.Members(
        "O:LanguageExt.IO`1.Catch", "O:LanguageExt.IO`1.IfFail", "O:LanguageExt.IO`1.Match", "O:LanguageExt.IO`1.Combine");

    internal ImmutableArray<ISymbol> Recoveries { get; } = host.Members(
        "O:LanguageExt.Prelude.catch", "O:LanguageExt.Prelude.expected", "O:LanguageExt.Prelude.expectedOf", "O:LanguageExt.Prelude.expectedFold",
        "O:LanguageExt.Prelude.expectedOfFold", "O:LanguageExt.FallibleExtensions.Catch", "O:LanguageExt.FallibleExtensions.CatchIO",
        "O:LanguageExt.FallibleExtensionsE.Catch", "O:LanguageExt.IO`1.Catch", "O:LanguageExt.IO`1.IfFail", "O:LanguageExt.Eff`1.IfFail",
        "O:LanguageExt.Eff`1.IfFailEff", "O:LanguageExt.Eff`2.IfFail", "O:LanguageExt.Eff`2.IfFailEff", "O:LanguageExt.Fin`1.IfFail");

    internal ImmutableArray<ISymbol> Refusals { get; } = host.Members(
        "O:LanguageExt.IO.fail", "O:LanguageExt.Fin.Fail", "O:LanguageExt.Try.Fail", "O:LanguageExt.Eff.Fail", "O:LanguageExt.Eff`1.Fail", "O:LanguageExt.Eff`2.Fail",
        "O:LanguageExt.Prelude.Fail", "O:LanguageExt.Prelude.fail", "O:LanguageExt.Prelude.error", "O:LanguageExt.Prelude.FailEff", "O:LanguageExt.Prelude.FinFail",
        "O:LanguageExt.Prelude.raise", "O:LanguageExt.Traits.Fallible.fail", "O:LanguageExt.Traits.Fallible.error", "O:LanguageExt.Common.Error.Throw",
        "M:LanguageExt.Fin`1.Fail.#ctor(LanguageExt.Common.Error)");

    internal ImmutableArray<INamedTypeSymbol> Failures { get; } = [.. new[] { host.Type(typeof(Exception)), host.Type("T:LanguageExt.Common.Error") }.OfType<INamedTypeSymbol>()];

    internal ImmutableHashSet<ISymbol> Narrowings
        => field ??= [
            with(SymbolEqualityComparer.Default),
            .. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
                .Concat(from owner in _owners
                        from block in owner.GetTypeMembers()
                        where block.IsExtension
                        from member in block.GetMembers().OfType<IMethodSymbol>()
                        where member.Name is WellKnownMemberNames.UnaryPlusOperatorName or WellKnownMemberNames.RightShiftOperatorName
                        select member)
                .Where(method => method.Parameters is [{ Type: var carrier }, .. var lowered] && IsSame(carrier, Kind) && lowered.All(parameter => IsSame(parameter.Type, _lower))),
        ];

    internal ImmutableArray<ISymbol> Sequences
        => field.IsDefault ? field = [
            .. _owners.SelectMany(static owner => owner.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(owner))
                .SelectMany(static owner => owner.GetMembers(WellKnownMemberNames.RightShiftOperatorName))
                .Where(static member => member is IMethodSymbol { MethodKind: MethodKind.UserDefinedOperator }),
        ] : field;

    internal static INamedTypeSymbol? Module(INamedTypeSymbol? carrier) => carrier?.ContainingNamespace.GetTypeMembers(carrier.Name, 0).FirstOrDefault();

    private readonly ConcurrentDictionary<string, ImmutableArray<IMethodSymbol>> _overloads = new(StringComparer.Ordinal);
    private readonly ImmutableArray<INamedTypeSymbol> _owners = [
        .. host.Type("T:LanguageExt.Prelude")?.ContainingNamespace.GetTypeMembers() ?? [],
    ];

    internal ImmutableArray<IMethodSymbol> Methods(params ImmutableArray<string> names)
        => [.. names.SelectMany(name => _overloads.GetOrAdd(name, key => [
            .. _owners.SelectMany(type => type.GetMembers(key)).OfType<IMethodSymbol>(),
        ]))];

    internal bool Wrapper(ITypeSymbol? type) => Kind is not null && type is not null && (IsSame(type, Kind) || type.AllInterfaces.Any(face => IsSame(face, Kind)));

    internal bool Result(ITypeSymbol? type) => Carried(type, _results);

    internal bool Effect(ITypeSymbol? type) => Carried(type, _effects);

    internal bool Failure(ITypeSymbol? type) => Failures.Any(root => InheritsFrom(type, root));

    internal bool Unwrap(IMethodSymbol method)
        => OriginalDeclaration(method) is IMethodSymbol definition
        && (definition switch {
            { IsExtensionMethod: true, Parameters: [var receiver, ..] } => receiver.Type,
            { IsStatic: false } => definition.ContainingType,
            _ => null,
        }) is INamedTypeSymbol { TypeArguments: [.., var element] } carrier
        && Wrapper(carrier) && SymbolEqualityComparer.Default.Equals(definition.ReturnType, element)
        && !(definition.Name is "Flatten" or "flatten" && IsSame(definition.ReturnType, carrier) && IsSame(definition.ContainingAssembly, Prelude?.ContainingAssembly))
        && definition.Parameters.Skip(definition.IsExtensionMethod ? 1 : 0).All(static parameter => parameter.IsOptional);

    internal IOperation? Narrowed(IOperation operation)
        => operation switch {
            IInvocationOperation call when HasNoArguments(call) && Narrowings.Contains(OriginalDeclaration(call.TargetMethod)) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Narrowings.Contains(OriginalDeclaration(method)) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Narrowings.Contains(OriginalDeclaration(method)) => binary.LeftOperand,
            _ => null,
        };

    internal IOperation? Bound(IOperation read, CancellationToken token)
        => read switch {
            { Syntax: IdentifierNameSyntax name, SemanticModel: { } model } when model.GetSymbolInfo(name, token).Symbol is IRangeVariableSymbol { DeclaringSyntaxReferences: [var declared] }
                => Iterate(declared.GetSyntax(token) switch {
                    FromClauseSyntax { Expression: var source } => source,
                    LetClauseSyntax { Expression: var value } => value,
                    _ => null,
                }, static held => (held as ParenthesizedExpressionSyntax)?.Expression).LastOrDefault() is { } given
                    ? Root(read).Descendants().FirstOrDefault(held => held.Syntax == given)
                    : null,
            IParameterReferenceOperation { IsImplicit: false, Parameter: { } parameter }
                when FirstAncestor<IAnonymousFunctionOperation>(read, held => IsSame(held.Symbol, parameter.ContainingSymbol)) is { Symbol.Parameters.Length: 1 } step
                && ExplicitParent(step) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parameter: { } taken, Parent: IInvocationOperation call }
                && (call.Instance is not null || taken.Ordinal > 0) && InAssemblyOf(call.TargetMethod, Prelude) => Receiver(call),
            _ => null,
        };

    internal IInvocationOperation? Leased(IOperation read, CancellationToken token)
        => read.Parent is IPropertyReferenceOperation { Syntax: var outer } && outer == read.Syntax ? null
            : Iterate(Bound(read, token), held => Narrowed(held) ?? (SkipConversions(held) is var bare && bare != held ? bare : null))
                .OfType<IInvocationOperation>().FirstOrDefault(call => IsOneOf(call.TargetMethod, Leases));

    internal IOperation? Opened(IOperation acquired)
        => Lambda(acquired) is { } thunk ? SingleOperation(thunk.Body)
            : SkipConversions(acquired) is not IInvocationOperation { Arguments: [{ Value: var given }], TargetMethod: var lift } ? null
            : IsOneOf(lift, Pures) ? SkipConversions(given)
            : IsOneOf(lift, Lifts) && Lambda(given) is { } lifted ? SingleOperation(lifted.Body)
            : null;

    internal IInvocationOperation? Scope(IOperation lease) => Iterate(lease.Parent, held => Closes(held) || !Sequenced(held) ? null : held.Parent).LastOrDefault(Closes) as IInvocationOperation;

    private bool Closes(IOperation held) => held is IInvocationOperation { TargetMethod: var method } && (IsOneOf(method, _scopes) || IsOneOf(method, Runs));

    private bool Sequenced(IOperation held)
        => held is IArgumentOperation or IDelegateCreationOperation or IAnonymousFunctionOperation or IBlockOperation or IReturnOperation or IConversionOperation
            or IConditionalOperation or ISwitchExpressionOperation or ISwitchExpressionArmOperation or ITranslatedQueryOperation
        || (held is IBinaryOperation { OperatorMethod: { } method } && InAssemblyOf(method, Prelude))
        || (held is IInvocationOperation call && IsOneOf(call.TargetMethod, _steps)) || Narrowed(held) is not null;

    private bool Carried(ITypeSymbol? type, ImmutableHashSet<ISymbol> carriers)
        => type is not null
        && (carriers.Contains(type.OriginalDefinition)
            || (type is INamedTypeSymbol { TypeArguments: [var carrier, _] } && IsSame(type, Kind) && carriers.Contains(carrier.OriginalDefinition)));
}
