using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class TaskFacts(CompilationStart host) {
    internal ImmutableArray<ISymbol> AwaitConfigurations { get; } = host.Members(
        $"O:{typeof(Task).FullName}.{nameof(Task.ConfigureAwait)}", $"O:{typeof(Task<>).FullName}.{nameof(Task<>.ConfigureAwait)}",
        "O:System.Threading.Tasks.ValueTask.ConfigureAwait", "O:System.Threading.Tasks.ValueTask`1.ConfigureAwait");

    private ImmutableHashSet<ISymbol> Awaiters => field ??= [
        with(DeclarationComparer.s_shared), .. AwaitConfigurations,
        .. host.Members("O:System.Threading.Tasks.Task.GetAwaiter", "O:System.Threading.Tasks.Task`1.GetAwaiter",
            "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable.GetAwaiter", "O:System.Runtime.CompilerServices.ConfiguredTaskAwaitable`1.GetAwaiter"),
    ];

    private readonly ImmutableArray<ISymbol> _completion = host.Members("P:System.Threading.Tasks.Task.IsCompleted", "P:System.Threading.Tasks.Task.IsCompletedSuccessfully",
        "P:System.Threading.Tasks.Task.IsFaulted", "P:System.Threading.Tasks.Task.IsCanceled");
    private readonly INamedTypeSymbol? _task = host.Type(typeof(Task));

    private readonly ImmutableArray<ISymbol> _asTask = host.Members("M:System.Threading.Tasks.ValueTask`1.AsTask");

    internal IOperation? ConfiguredTask(IOperation value)
        => value is IInvocationOperation call && (IsOneOf(call.TargetMethod, AwaitConfigurations) || IsOneOf(call.TargetMethod, _asTask)) ? call.Instance : null;

    internal IOperation? AwaitedTask(IOperation value)
        => value is IInvocationOperation call && Awaiters.Contains(call.TargetMethod) ? call.Instance : null;

    internal bool Completed(IOperation task, IOperation site, DataFlow flow) {
        IOperation Unwrap(IOperation value) => Iterate(value, AwaitedTask).Last();
        IOperation awaited = Unwrap(task);
        if (!InheritsFrom(awaited.Type, _task)) return false;
        ISymbol? variable = Variable(awaited);
        ImmutableArray<IOperation> origins = flow.ReachingDefinitions(awaited);

        bool Unchanged(IOperation start, IOperation end)
            => flow.Before(end, step => step == start || AssignedVariables(step).Any(write => IsSame(write, variable)))
                is ([var nearest], false) && nearest == start;

        bool SameTask(IOperation value)
            => (origins is [var origin] && flow.ReachingDefinitions(value, AwaitedTask) is [var other] && flow.SameOrigin(origin, other, static _ => false))
            || (Unwrap(value) is var otherRead && IsSame(variable, Variable(otherRead)) && (Unchanged(otherRead, awaited) || Unchanged(awaited, otherRead)));

        bool Recreated(IOperation step)
            => origins.Any(origin => origin is IInvocationOperation or IObjectCreationOperation && step.Syntax == origin.Syntax);

        bool Matches(IOperation condition, bool outcome)
            => outcome && SkipConversions(condition) is IPropertyReferenceOperation { Instance: { } tested, Property: var property }
            && IsOneOf(property, _completion) && SameTask(tested)
            && flow.Before(site, step => step == condition || Recreated(step)) is ([var nearest], false) && nearest == condition;

        return flow.Guarded(site, Matches) || (flow.Before(site, step => Recreated(step)
            || (step is IAwaitOperation previous && SameTask(previous.Operation)))
            is ( { IsEmpty: false } nearest, false) && nearest.All(static step => step is IAwaitOperation));
    }
}
