using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class EffectSdk(CompilationStart host) {
    private INamedTypeSymbol? Lower { get; } = host.Type("T:LanguageExt.Lower");

    internal ImmutableArray<ISymbol> EffectLifts { get; } = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.pure");

    internal ImmutableArray<ISymbol> Sequences => field.IsDefault ? field = [
        .. from method in host.Members("O:LanguageExt.IOExtensions.op_RightShift").OfType<IMethodSymbol>()
           where method.Parameters is [_, { Type: var next }] && !IsSame(next, Lower)
           select method,
    ] : field;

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

    internal IOperation? Unwrap(IOperation value)
        => value switch {
            IInvocationOperation { Arguments: [var lifted] } lift when IsOneOf(lift.TargetMethod, EffectLifts) => lifted.Value,
            IAnonymousFunctionOperation { Body: var body } => SingleOperation(body),
            _ => null,
        };

    internal bool IsReleaseArgument(IInvocationOperation call, IParameterSymbol parameter)
        => (IsOneOf(call.TargetMethod, Uses) && parameter.Ordinal is 1)
        || (IsOneOf(call.TargetMethod, Finalizers) && parameter.Ordinal == call.TargetMethod.Parameters.Length - 1);
}

internal sealed class EffectSteps(EffectSdk effects, ClosingPairs pairs, DataFlow flow) {
    internal static (IOperation Earlier, IOperation Later)? Sequence(IOperation operation, EffectSdk effects)
        => SkipConversions(operation) switch {
            ITranslatedQueryOperation { Operation: var query } => Sequence(query, effects),
            IBinaryOperation { LeftOperand: var earlier, RightOperand: var later, OperatorMethod: var sequence } when IsOneOf(sequence, effects.Sequences) => (earlier, later),
            IInvocationOperation bind when IsOneOf(bind.TargetMethod, effects.Binds) && Receiver(bind) is { } earlier
                && Argument(bind, bind.Instance is null ? 1 : 0) is { } next && Lambda(next) is { } continuation && SingleOperation(continuation.Body) is { } later
                => (earlier, later),
            _ => null,
        };

    internal IEnumerable<Diagnostic> UnprotectedPairs(IOperation first, IOperation second, bool isUninterruptible) {
        ImmutableArray<IOperation> earlier = [.. Flatten(first)];
        ImmutableArray<IOperation> later = [.. Flatten(second)];
        return [
            .. from opening in earlier.Select((step, index) => (Step: step, After: earlier.Length - index - 1))
               from call in HostCalls(opening.Step)
               where pairs.Close(TargetSymbol(call)) is not null
               from closing in later.Select((step, index) => (Step: step, Before: index))
               let isSeparated = opening.After + closing.Before > 0
               from release in flow.ReachingDefinitions(closing.Step).OfType<IInvocationOperation>()
               from released in release.Arguments.Where(argument
                       => argument.Parameter is { } parameter && effects.IsReleaseArgument(release, parameter) && (isSeparated || !isUninterruptible))
                   .Select(static argument => argument.Value).Concat(isSeparated ? [release] : [])
               from finding in PairFindings(call, release, released)
               select finding,
            .. from step in earlier.Any(IsUnitScope) ? later.Where(IsUnitScope).Take(1) : []
               from use in flow.ReachingDefinitions(step).OfType<IInvocationOperation>()
               from call in Argument(use, 0) is { } acquire ? HostCalls(acquire) : []
               from finding in Argument(use, 1) is { } release ? PairFindings(call, use, release) : []
               select finding,
        ];
    }

    private IEnumerable<IOperation> Flatten(IOperation operation) => Sequence(operation, effects) is (var earlier, var later) ? Flatten(earlier).Concat(Flatten(later)) : [operation];

    private bool IsUnitScope(IOperation step)
        => flow.ReachingDefinitions(step) is [IInvocationOperation { TargetMethod: { TypeArguments: [var resource] } use }] && IsOneOf(use, effects.Uses)
        && IsSame(resource, effects.Unit);

    private IEnumerable<IOperation> HostCalls(IOperation effect)
        => flow.ReachingDefinitions(effect, effects.Unwrap).Where(static origin => origin is IInvocationOperation or IMethodReferenceOperation);

    private IEnumerable<Diagnostic> PairFindings(IOperation open, IOperation site, IOperation release)
        => TargetSymbol(open) is { } member && pairs.Close(member) is { } close
            ? from end in HostCalls(release)
              where IsSame(TargetSymbol(end), close) && ClosingPairs.IsSameReceiver(flow, CallGraph.Instance(open), CallGraph.Instance(end))
              select ClosingPairs.Finding(site, member, close)
            : [];
}
