using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.LanguageExt;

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
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");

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

    internal ImmutableArray<ISymbol> Matches { get; } = host.Members(
        "O:LanguageExt.Fin`1.Match", "O:LanguageExt.Option`1.Match", "O:LanguageExt.Either`2.Match", "O:LanguageExt.Validation`2.Match", "O:LanguageExt.Try`1.Match");

    internal ImmutableArray<ISymbol> Fallbacks { get; } = host.Members("O:LanguageExt.Option`1.IfNone");

    internal ImmutableArray<ISymbol> Nones { get; } = host.Members("F:LanguageExt.Prelude.None", "F:LanguageExt.Option`1.None");

    internal ImmutableArray<ISymbol> Somes { get; } = host.Members("O:LanguageExt.Prelude.Some");

    internal IMethodSymbol? Add { get; } = host.Members("M:LanguageExt.Seq`1.Add(`0)").OfType<IMethodSymbol>().FirstOrDefault();

    internal IMethodSymbol? Cons { get; } = host.Members("M:LanguageExt.Prelude.Cons``1(``0,LanguageExt.Seq{``0})").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Leaves { get; } = host.Members(
        "P:LanguageExt.Common.Error.Head", "O:LanguageExt.Common.Error.AsIterable", "O:LanguageExt.Common.Error.FoldM", "O:LanguageExt.Common.Error.ForAllM",
        "P:LanguageExt.Common.ManyErrors.Errors");

    internal ImmutableArray<ISymbol> Filters { get; } = host.Members("O:LanguageExt.Iterable`1.Filter", "O:LanguageExt.Iterable`1.Where");

    internal ImmutableArray<ISymbol> Throws { get; } = host.Members("M:LanguageExt.Common.Error.Throw", "M:LanguageExt.Common.Error.Throw``1");

    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    internal ImmutableArray<ISymbol> TryLifts { get; } = host.Members("O:LanguageExt.Try.lift");

    internal ImmutableArray<ISymbol> TryRuns { get; } = host.Members("O:LanguageExt.TryExtensions.Run");

    internal ImmutableArray<ISymbol> Handlers { get; } = host.Members("O:LanguageExt.Prelude.catch");

    internal ImmutableArray<ISymbol> Catches { get; } = host.Members("O:LanguageExt.IO`1.Catch");

    internal ImmutableArray<INamedTypeSymbol> Failures { get; } = [.. new[] { host.Type(typeof(Exception)), host.Type("T:LanguageExt.Common.Error") }.OfType<INamedTypeSymbol>()];

    private ImmutableHashSet<ISymbol> Narrowings => field ??= [
        with(SymbolEqualityComparer.Default),
        .. Methods("As", WellKnownMemberNames.UnaryPlusOperatorName, WellKnownMemberNames.RightShiftOperatorName)
            .Where(method => method.Parameters is [{ Type: var carrier }, .. var lowered] && Same(carrier, Kind) && lowered.All(parameter => Same(parameter.Type, _lower))),
    ];

    internal static INamedTypeSymbol? Module(INamedTypeSymbol? carrier) => carrier?.ContainingNamespace.GetTypeMembers(carrier.Name, 0).FirstOrDefault();

    private readonly ConcurrentDictionary<string, ImmutableArray<IMethodSymbol>> _overloads = new(StringComparer.Ordinal);
    private readonly ImmutableArray<INamedTypeSymbol> _owners = [
        .. host.Type("T:LanguageExt.Prelude")?.ContainingNamespace.GetTypeMembers() ?? [],
    ];

    internal ImmutableArray<IMethodSymbol> Methods(params ImmutableArray<string> names)
        => [.. names.SelectMany(name => _overloads.GetOrAdd(name, key => [
            .. _owners.SelectMany(type => type.GetMembers(key)).OfType<IMethodSymbol>(),
        ]))];

    internal bool Wrapper(ITypeSymbol? type) => Kind is not null && type is not null && (Same(type, Kind) || type.AllInterfaces.Any(face => Same(face, Kind)));

    internal bool Result(ITypeSymbol? type) => Carried(type, _results);

    internal bool Effect(ITypeSymbol? type) => Carried(type, _effects);

    internal bool Failure(ITypeSymbol? type) => Failures.Any(root => Derives(type, root));

    internal bool Unwrap(IMethodSymbol method)
        => Declaration(method) is IMethodSymbol definition
        && (definition switch {
            { IsExtensionMethod: true, Parameters: [var receiver, ..] } => receiver.Type,
            { IsStatic: false } => definition.ContainingType,
            _ => null,
        }) is INamedTypeSymbol { TypeArguments: [.., var element] } carrier
        && Wrapper(carrier) && SymbolEqualityComparer.Default.Equals(definition.ReturnType, element)
        && !(definition.Name is "Flatten" or "flatten" && Same(definition.ReturnType, carrier) && Same(definition.ContainingAssembly, Prelude?.ContainingAssembly))
        && definition.Parameters.Skip(definition.IsExtensionMethod ? 1 : 0).All(static parameter => parameter.IsOptional);

    internal IOperation? Narrowed(IOperation operation)
        => operation switch {
            IInvocationOperation call when Parameterless(call) && Narrowings.Contains(Declaration(call.TargetMethod)) => Receiver(call),
            IUnaryOperation { OperatorMethod: { } method } unary when Narrowings.Contains(Declaration(method)) => unary.Operand,
            IBinaryOperation { OperatorMethod: { } method } binary when Narrowings.Contains(Declaration(method)) => binary.LeftOperand,
            _ => null,
        };

    private bool Carried(ITypeSymbol? type, ImmutableHashSet<ISymbol> carriers)
        => type is not null
        && (carriers.Contains(type.OriginalDefinition)
            || (type is INamedTypeSymbol { TypeArguments: [var carrier, _] } && Same(type, Kind) && carriers.Contains(carrier.OriginalDefinition)));
}
