using System.Diagnostics;
using Rasm.Traversals;

namespace Rasm.Storage;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ExecutionPolicy(Option<Schedule> Retry = default, Option<Func<Error, bool>> RetryWhen = default, Option<ActivitySource> Trace = default) {
    internal bool CanRetry(Replay replay, Error error)
        => StorageFailure.CanReplay(error) && !StorageReason.ContainsCancellation(error) && (replay switch {
            Replay.Once or Replay.Transactional => false,
            Replay.Atomic => StorageFailure.Aborted(error) && StorageReason.All(error, static reason => reason == StorageReason.Contended) && RetryWhen.ForAll(retry => retry(error)),
            Replay.Pure or Replay.Idempotent => RetryWhen.Match(
                Some: retry => !StorageReason.IsPermanentError(error) && retry(error),
                None: () => StorageReason.All(error, static reason => reason.IsTransient)),
        });
}

internal readonly record struct Executed<T>(T Value, Seq<object> Receipts);

internal readonly record struct Submitted<T>(IO<Executed<T>> Read, Seq<object> Receipts);

public sealed class Execution<T> {
    private readonly Either<IO<Executed<T>>, IO<Submitted<T>>> _steps;

    private Execution(Either<IO<Executed<T>>, IO<Submitted<T>>> steps) => _steps = steps;

    private Execution(IO<Executed<T>> run) : this(Left<IO<Executed<T>>, IO<Submitted<T>>>(run)) { }

    private Execution(IO<Submitted<T>> submit) : this(Right<IO<Executed<T>>, IO<Submitted<T>>>(submit)) { }

    internal Execution(IO<T> run, Func<T, object?>? receipt) : this(Record(run, receipt)) { }

    internal Execution(IO<IO<T>> submit, Func<T, object?>? receipt)
        : this(submit.Map(read => new Submitted<T>(Record(read, receipt), []))) { }

    public IO<T> Run() => _steps.IfRight(static submit => submit.Bind(Complete)).Map(static held => held.Value);

    public IO<IO<T>> Submit() => Submission().Map(static held => Complete(held).Map(static result => result.Value));

    public Execution<TResult> Map<TResult>(Func<T, TResult> map) => Then(value => IO.lift(() => map(value)));

    public Execution<TResult> Then<TResult>(Func<T, IO<TResult>> read) {
        IO<Executed<TResult>> Transform(IO<Executed<T>> run)
            => run.Bind(held => Continue(held.Receipts, Record(IO.lift(() => read(held.Value)).Flatten(), receipt: null), StorageFailure.After));

        return new(_steps.BiMap(Left: Transform, Right: submit => submit.Map(held => new Submitted<TResult>(Transform(held.Read), held.Receipts))));
    }

    internal Execution<TResult> Apply<TArgument, TResult>(Execution<TArgument> argument, Func<T, TArgument, TResult> apply) {
        IO<Executed<TResult>> Read(IO<Executed<T>> left, IO<Executed<TArgument>> right)
            => left.Bind(held => Continue(held.Receipts,
                right.Bind(next => Continue(next.Receipts, Record(IO.lift(() => apply(held.Value, next.Value)), receipt: null), StorageFailure.After)),
                StorageFailure.Interrupted));

        return _steps.Match(
            Left: left => argument._steps.Match(Left: right => new Execution<TResult>(Read(left, right)), Right: _ => DeferredPair()),
            Right: _ => DeferredPair());

        Execution<TResult> DeferredPair()
            => new(from left in Submission()
                   from right in argument.Submission().MapFail(error => StorageFailure.Interrupted(left.Receipts, error))
                   select new Submitted<TResult>(Read(left.Read, right.Read), left.Receipts + right.Receipts));
    }

    internal static Execution<Seq<T>> Collect(Seq<Execution<T>> plans) {
        static IO<Executed<Seq<T>>> Read(Seq<IO<Executed<T>>> reads)
            => reads.FoldM(new Executed<Seq<T>>([], []), static (held, read) =>
                Continue(held.Receipts, read.Map(next => new Executed<Seq<T>>(held.Value.Add(next.Value), next.Receipts)), StorageFailure.Interrupted));

        return plans.ForAll(static plan => plan._steps.IsLeft)
            ? new Execution<Seq<T>>(Read(plans.Map(static plan => plan._steps.IfRight(static submit => submit.Bind(Complete)))))
            : new Execution<Seq<T>>(plans
                .FoldM((Reads: Seq<IO<Executed<T>>>(), Receipts: Seq<object>()), static (state, plan) => plan.Submission()
                    .Map(held => (state.Reads.Add(held.Read), state.Receipts + held.Receipts))
                    .MapFail(error => StorageFailure.Interrupted(state.Receipts, error)))
                .Map(held => new Submitted<Seq<T>>(Read(held.Reads), held.Receipts)));
    }

    private IO<Submitted<T>> Submission() => _steps.IfLeft(static run => run.Map(static held => new Submitted<T>(IO.pure(new Executed<T>(held.Value, [])), held.Receipts)));

    private static IO<Executed<T>> Complete(Submitted<T> held) => Continue(held.Receipts, held.Read, StorageFailure.After);

    private static IO<Executed<TResult>> Record<TResult>(IO<TResult> work, Func<TResult, object?>? receipt)
        => work.Map(value => new Executed<TResult>(value, receipt?.Invoke(value) is { } accepted ? Seq(accepted) : []));

    private static IO<Executed<TResult>> Continue<TResult>(Seq<object> receipts, IO<Executed<TResult>> next, Func<Seq<object>, Error, Error> failed)
        => receipts.IsEmpty ? next : next.Map(held => new Executed<TResult>(held.Value, receipts + held.Receipts)).MapFail(error => failed(receipts, error));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Execution {
    public static Execution<T> Direct<T>(IO<T> run, Func<T, object?>? receipt = null) => new(run, receipt);

    public static Execution<T> Deferred<T>(IO<IO<T>> submit, Func<T, object?>? receipt = null) => new(submit, receipt);
}
