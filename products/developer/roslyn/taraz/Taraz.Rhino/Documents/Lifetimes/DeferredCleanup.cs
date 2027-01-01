using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents.Lifetimes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class EffectSdk(CompilationStart host) {
    private readonly INamedTypeSymbol? _lower = host.Type("T:LanguageExt.Lower");
    private readonly INamedTypeSymbol? _extensions = host.Type("T:LanguageExt.IOExtensions");
    private readonly INamedTypeSymbol? _io = host.Type("T:LanguageExt.IO`1");
    private readonly INamedTypeSymbol? _kind = host.Type("T:LanguageExt.Traits.K`2");
    private readonly INamedTypeSymbol? _ioTrait = host.Type("T:LanguageExt.IO");
    private readonly ImmutableArray<ISymbol> _pure = host.Members("O:LanguageExt.IO.pure");
    private readonly ImmutableArray<ISymbol> _synchronousRuns = host.Members("O:LanguageExt.IO`1.Run", "O:LanguageExt.IOExtensions.Run");
    private readonly ImmutableArray<ISymbol> _actions = host.Members("O:LanguageExt.IOExtensions.Action", "O:LanguageExt.MonadExtensions.Action");

    internal ImmutableArray<ISymbol> EffectLifts { get; } = [
        .. host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync").OfType<IMethodSymbol>()
            .Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
    ];

    internal ImmutableArray<ISymbol> Binds { get; } = host.Members(
        "O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.SelectMany", "O:LanguageExt.IOExtensions.SelectMany", "O:LanguageExt.MonadExtensions.Bind",
        "O:LanguageExt.MonadExtensions.SelectMany");

    internal ImmutableArray<ISymbol> UninterruptibleScopes { get; } = host.Members("O:LanguageExt.Prelude.uninterruptible", "O:LanguageExt.IO`1.Uninterruptible");
    internal INamedTypeSymbol? Unit { get; } = host.Type("T:LanguageExt.Unit");
    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    private ImmutableArray<ISymbol> Finalizers { get; } = [
        .. host.Members("O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally"),
        .. host.Members(MemberRole.Cleanup),
    ];

    internal IInvocationOperation? ImmediateRun(IInvocationOperation lift)
        => (ExplicitParent(lift) is IArgumentOperation argument ? argument.Parent : ExplicitParent(lift)) is IInvocationOperation run
        && IsOneOf(run.TargetMethod, _synchronousRuns) && Receiver(run) is { } source && SkipConversions(source).Syntax == lift.Syntax
            ? run : null;

    internal IOperation? Unwrap(IOperation value) => Prepared(value)
        ?? (value is IInvocationOperation { Arguments: [var lifted] } call && IsOneOf(call.TargetMethod, _pure) ? lifted.Value : null);

    internal IOperation? Prepared(IOperation value)
        => SkipConversions(value) switch {
            IInvocationOperation lift when IsOneOf(lift.TargetMethod, EffectLifts)
                => lift.Arguments.FirstOrDefault(static argument => argument.Parameter?.Type.TypeKind is TypeKind.Delegate)?.Value,
            IDelegateCreationOperation creation => creation.Target,
            IAnonymousFunctionOperation { Body: var body } => SingleOperation(body),
            _ => null,
        };

    internal (IOperation Earlier, IOperation Later)? Sequence(IOperation operation)
        => SkipConversions(operation) switch {
            ITranslatedQueryOperation query => Sequence(query.Operation),
            IBinaryOperation { OperatorKind: BinaryOperatorKind.RightShift or BinaryOperatorKind.UnsignedRightShift, OperatorMethod: { } method } binary
                when IsEffect(method.ReturnType) && !IsSame(binary.RightOperand.Type, _lower)
                    && (IsSame(method.ContainingType, _extensions) || IsSame(method.ContainingType, _io)
                        || (method.ContainingType.IsExtension && IsSame(method.ContainingType.ContainingType, _extensions)))
                => (binary.LeftOperand, Lambda(binary.RightOperand) is { } continuation ? SingleOperation(continuation.Body) ?? binary.RightOperand : binary.RightOperand),
            IInvocationOperation bind when IsEffect(bind.Type) && IsOneOf(bind.TargetMethod, Binds) && Receiver(bind) is { } source
                && bind.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>().FirstOrDefault() is { } next
                && SingleOperation(next.Body) is { } later => (source, later),
            IInvocationOperation call when IsEffect(call.Type) && IsOneOf(call.TargetMethod, _actions) && Receiver(call) is { } earlier
                && Argument(call, call.Instance is null && call.TargetMethod.ReducedFrom is null ? 1 : 0) is { } later => (earlier, later),
            _ => null,
        };

    internal bool IsReleaseArgument(IInvocationOperation call, IParameterSymbol parameter)
        => parameter.Ordinal == call.TargetMethod.Parameters.Length - 1
        && (IsOneOf(call.TargetMethod, Finalizers) || (call.TargetMethod.Parameters.Length is 2 && IsOneOf(call.TargetMethod, Uses)));

    internal (IOperation Body, IOperation Release)? Cleanup(IOperation operation)
        => operation is IInvocationOperation call && IsOneOf(call.TargetMethod, Finalizers) && Receiver(call) is { } body
            && Argument(call, call.TargetMethod.Parameters.Length - 1) is { } release ? (body, release) : null;

    private bool IsEffect(ITypeSymbol? type)
        => IsSame(type, _io) || (type is INamedTypeSymbol { TypeArguments: [var trait, _] } named && IsSame(named, _kind) && IsSame(trait, _ioTrait));
}

internal sealed class EffectSteps(EffectSdk effects, ClosingPairs pairs, DataFlow flow) {
    private sealed record Acquisition(int Stage, IOperation Call, ISymbol Open, ISymbol Close);

    internal IEnumerable<Diagnostic> UnprotectedPairs(IOperation first, IOperation second, bool isUninterruptible) {
        ImmutableArray<(IOperation Step, ImmutableArray<IOperation> Origins)> earlier = [.. Stages(first, [])];
        ImmutableArray<(IOperation Step, ImmutableArray<IOperation> Origins)> later = [.. Stages(second, [])];
        IEnumerable<(int Index, SyntaxNode Site, IOperation Call, ISymbol Member, bool Attached)> operations =
            from stage in earlier.Concat(later).Select(static (item, index) => (item.Step, item.Origins, Index: index))
            from work in Operations(stage.Step, stage.Origins, [])
            let member = TargetSymbol(work.Call)
            where member is not null
            select (stage.Index, stage.Step.Syntax.Contains(work.Site.Syntax) ? work.Site.Syntax : stage.Step.Syntax, work.Call, member, work.Attached);
        return operations.Aggregate((Pending: ImmutableList<Acquisition>.Empty, Findings: ImmutableList<(SyntaxNode Site, ISymbol Open, ISymbol Close)>.Empty),
            (held, work) => (work.Attached ? null : pairs.Close(work.Member)) switch {
                IMethodSymbol end => (held.Pending.Add(new(work.Index, work.Call, work.Member, end)), held.Findings),
                _ when held.Pending.FindLastIndex(open => (work.Attached || open.Stage != work.Index)
                    && pairs.Closes(flow, open.Call, open.Close, work.Call)) is >= 0 and var index && held.Pending[index] is var pending
                    => (held.Pending.RemoveAt(index), work.Index >= earlier.Length && pending.Stage != work.Index
                        && (!isUninterruptible || (work.Index - pending.Stage > 1 && !work.Attached))
                        ? held.Findings.Add((work.Site, pending.Open, pending.Close)) : held.Findings),
                _ => held,
            }).Findings.Concat(
                from use in earlier.Any(stage => UnitAcquisition(stage.Origins) is not null)
                    ? later.Select(stage => UnitAcquisition(stage.Origins)).OfType<IInvocationOperation>().Take(1) : []
                from open in HostCalls(Argument(use, 0))
                from close in HostCalls(Argument(use, 1))
                let member = TargetSymbol(open)
                let end = TargetSymbol(close)
                where member is not null && end is not null && pairs.Close(member) is { } expected && pairs.Closes(flow, open, expected, close)
                select (Site: use.Syntax, Open: member, Close: end))
            .Distinct()
            .Select(static finding => ClosingPairs.Finding(finding.Site, finding.Open, finding.Close));
    }

    private IEnumerable<(IOperation Step, ImmutableArray<IOperation> Origins)> Stages(IOperation operation, ImmutableHashSet<IOperation> seen) {
        bool visited = seen.Contains(operation);
        (IOperation Earlier, IOperation Later)? sequence = visited ? null : effects.Sequence(operation);
        ImmutableArray<IOperation> origins = sequence is null ? flow.ReachingDefinitions(operation) : [];
        return !visited && (sequence ?? (origins is [var source] ? effects.Sequence(source) : null)) is (var earlier, var later) && seen.Add(operation) is var path
            ? Stages(earlier, path).Concat(Stages(later, path)) : [(operation, origins)];
    }

    private IEnumerable<(IOperation Site, IOperation Call, bool Attached)> Operations(IOperation effect, ImmutableArray<IOperation> origins, ImmutableHashSet<IOperation> seen)
        => seen.Contains(effect) ? [] : origins.SelectMany(site => effects.Cleanup(site) is (var body, var release)
            ? Operations(body, flow.ReachingDefinitions(body), seen.Add(effect)).Concat(HostCalls(release).Select(call => (site, call, true)))
            : HostCalls(site).Select(call => (site, call, false)));

    private IInvocationOperation? UnitAcquisition(ImmutableArray<IOperation> origins)
        => origins is [IInvocationOperation { TargetMethod: { TypeArguments: [.., var resource] } use } acquisition]
            && IsOneOf(use, effects.Uses) && IsSame(resource, effects.Unit) ? acquisition : null;

    private IEnumerable<IOperation> HostCalls(IOperation? effect)
        => effect is null ? [] : flow.ReachingDefinitions(effect, effects.Prepared).Where(static origin => origin is IInvocationOperation or IMethodReferenceOperation);
}
