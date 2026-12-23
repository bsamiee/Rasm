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

    internal ImmutableArray<ISymbol> EffectLifts { get; } = [
        .. host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync").OfType<IMethodSymbol>()
            .Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
    ];

    private readonly ImmutableArray<ISymbol> _synchronousRuns = host.Members("O:LanguageExt.IO`1.Run", "O:LanguageExt.IOExtensions.Run");

    internal IInvocationOperation? ImmediateRun(IInvocationOperation lift)
        => (ExplicitParent(lift) is IArgumentOperation argument ? argument.Parent : ExplicitParent(lift)) is IInvocationOperation run
        && IsOneOf(run.TargetMethod, _synchronousRuns) && Receiver(run) is { } source && SkipConversions(source).Syntax == lift.Syntax
            ? run : null;

    internal ImmutableArray<ISymbol> Binds { get; } = host.Members(
        "O:LanguageExt.IO`1.Bind", "O:LanguageExt.IO`1.SelectMany", "O:LanguageExt.IOExtensions.SelectMany", "O:LanguageExt.MonadExtensions.Bind",
        "O:LanguageExt.MonadExtensions.SelectMany");

    private readonly ImmutableArray<ISymbol> _actions = host.Members("O:LanguageExt.IOExtensions.Action", "O:LanguageExt.MonadExtensions.Action");

    internal ImmutableArray<ISymbol> UninterruptibleScopes { get; } = host.Members("O:LanguageExt.Prelude.uninterruptible", "O:LanguageExt.IO`1.Uninterruptible");

    internal INamedTypeSymbol? Unit { get; } = host.Type("T:LanguageExt.Unit");

    internal ImmutableArray<ISymbol> Uses { get; } = host.Members("O:LanguageExt.Prelude.use");

    private ImmutableArray<ISymbol> Finalizers { get; } = [
        .. host.Members("O:LanguageExt.Traits.Final`1.Finally", "O:LanguageExt.Traits.FinalExtensions.Finally"),
        .. host.Members(MemberRole.Cleanup),
    ];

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

    private bool IsEffect(ITypeSymbol? type)
        => IsSame(type, _io) || (type is INamedTypeSymbol { TypeArguments: [var trait, _] } named && IsSame(named, _kind) && IsSame(trait, _ioTrait));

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
}

internal sealed class EffectSteps(EffectSdk effects, ClosingPairs pairs, DataFlow flow) {
    private sealed record Acquisition(int Stage, IOperation Call, ISymbol Open, ISymbol Close);

    internal IEnumerable<Diagnostic> UnprotectedPairs(IOperation first, IOperation second, bool isUninterruptible) {
        ImmutableArray<IOperation> earlier = [.. Stages(first, [])];
        ImmutableArray<IOperation> later = [.. Stages(second, [])];
        (ImmutableArray<Acquisition> Pending, ImmutableArray<(IOperation Site, ISymbol Open, ISymbol Close)> Findings) seed = ([], []);
        IEnumerable<(int Index, IOperation Site, IOperation Call, ISymbol Member, bool Attached)> operations =
            from stage in earlier.Concat(later).Select(static (step, index) => (Step: step, Index: index))
            from work in Operations(stage.Step, [])
            let member = TargetSymbol(work.Call)
            where member is not null
            select (stage.Index, Site: StageSite(stage.Step, work.Site), work.Call, Member: member, work.Attached);
        return operations.Aggregate(seed, (held, work) => {
            ISymbol? close = work.Attached ? null : pairs.Close(work.Member);
            Acquisition? pending = held.Pending.LastOrDefault(open => (work.Attached || open.Stage != work.Index) && Closes(open.Call, open.Close, work.Call));
            return (close, pending) switch {
                (IMethodSymbol end, _) => (held.Pending.Add(new(work.Index, work.Call, work.Member, end)), held.Findings),
                (_, Acquisition open) => (held.Pending.Remove(open), work.Index >= earlier.Length && open.Stage != work.Index
                    && (!isUninterruptible || (work.Index - open.Stage > 1 && !work.Attached))
                    ? held.Findings.Add((work.Site, open.Open, open.Close)) : held.Findings),
                _ => held,
            };
        }).Findings.Concat(
                from use in earlier.Any(stage => UnitAcquisition(stage) is not null)
                    ? later.Select(UnitAcquisition).OfType<IInvocationOperation>().Take(1) : []
                from open in HostCalls(Argument(use, 0))
                from close in HostCalls(Argument(use, 1))
                let member = TargetSymbol(open)
                let end = TargetSymbol(close)
                where member is not null && end is not null && pairs.Close(member) is { } expected && Closes(open, expected, close)
                select (Site: (IOperation)use, Open: member, Close: end))
            .GroupBy(static finding => (finding.Site.Syntax, finding.Open, finding.Close))
            .Select(static group => group.First())
            .Select(static finding => ClosingPairs.Finding(finding.Site, finding.Open, finding.Close));
    }

    private IEnumerable<IOperation> Stages(IOperation operation, ImmutableHashSet<IOperation> seen)
        => !seen.Contains(operation) && (effects.Sequence(operation)
                ?? (flow.ReachingDefinitions(operation) is [var source] ? effects.Sequence(source) : null)) is (var earlier, var later)
            ? Stages(earlier, seen.Add(operation)).Concat(Stages(later, seen.Add(operation))) : [operation];

    private IEnumerable<(IOperation Site, IOperation Call, bool Attached)> Operations(IOperation effect, ImmutableHashSet<IOperation> seen)
        => seen.Contains(effect) ? [] : flow.ReachingDefinitions(effect).SelectMany(site => effects.Cleanup(site) is (var body, var release)
            ? Operations(body, seen.Add(effect)).Concat(HostCalls(release).Select(call => (site, call, true)))
            : HostCalls(site).Select(call => (site, call, false)));

    private IInvocationOperation? UnitAcquisition(IOperation step)
        => flow.ReachingDefinitions(step) is [IInvocationOperation { TargetMethod: { TypeArguments: [.., var resource] } use } acquisition]
            && IsOneOf(use, effects.Uses) && IsSame(resource, effects.Unit) ? acquisition : null;

    private IEnumerable<IOperation> HostCalls(IOperation? effect)
        => effect is null ? [] : flow.ReachingDefinitions(effect, effects.Prepared).Where(static origin => origin is IInvocationOperation or IMethodReferenceOperation);

    private bool Closes(IOperation open, ISymbol expected, IOperation close)
        => OverriddenMembersAndSelf(TargetSymbol(close)).Any(member => IsSame(member, expected))
        && ClosingPairs.IsSameReceiver(flow, CallGraph.Instance(open), CallGraph.Instance(close));

    private static IOperation StageSite(IOperation stage, IOperation definition)
        => stage.Syntax.Span.Contains(definition.Syntax.Span) && stage.Syntax.SyntaxTree == definition.Syntax.SyntaxTree ? definition : stage;
}
