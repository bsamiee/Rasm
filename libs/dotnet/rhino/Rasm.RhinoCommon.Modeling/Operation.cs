using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Operands<T>(Seq<T> First, Option<Seq<T>> Second = default) where T : GeometryBase {
    internal Seq<T> Others => Second.IfNone([]);
    internal Seq<T> All => First + Others;
    internal Seq<GeometryBase> Held => [.. All];

    internal IO<TOut> Detached<TOut>(Func<Operands<T>, IO<TOut>> work)
        => Operations.Detached(All, held => work(new(held.Take(First.Count).Strict(), Second.Map(_ => held.Skip(First.Count).Strict()))));
}

public interface IOperation<in TSubject> {
    public IO<Shapes> Shape(Conditions conditions, TSubject subject);
}

public interface IOperation<in TSubject, TShapes> : IOperation<TSubject> where TShapes : Shapes {
    public IO<TShapes> Run(Conditions conditions, TSubject subject);

    public IO<TShapes> Attempt(Conditions conditions, TSubject subject) => Run(conditions, subject);

    IO<Shapes> IOperation<TSubject>.Shape(Conditions conditions, TSubject subject) => Run(conditions, subject).Map(static Shapes (made) => made);
}

public interface ISingleOperation<in TSubject, T> : IOperation<TSubject, Shapes<T>> where T : GeometryBase {
    public new IO<T> Run(Conditions conditions, TSubject subject);

    IO<Shapes<T>> IOperation<TSubject, Shapes<T>>.Run(Conditions conditions, TSubject subject) => Run(conditions, subject).Map(static piece => new Shapes<T>(piece));
}

public abstract record GeometryEdit<T> : ISingleOperation<T, T> where T : GeometryBase {
    internal virtual bool SelfContained => false;

    public abstract Step<T> Stepped(Conditions conditions);

    internal virtual IO<Step<T>> Prepared(Conditions conditions) => IO.lift(() => Stepped(conditions));

    public virtual IO<T> Run(Conditions conditions, T subject) => new EditSequence<T>(this).Run(conditions, subject);

    public virtual IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects) => new EditSequence<T>(this).Run(conditions, subjects);

    private protected Step<T> Modified(Func<T, T?> change, Seq<GeometryBase> guides = default, [CallerArgumentExpression(nameof(change))] string expression = "")
        => new(staged => Calls.OnGeometry(guides, Calls.Of(() => change(staged), expression))
            | @catch(static error => error.IsExceptional && !error.WasCancelled, error => IO.fail<T>(Fault.Of(RhinoReason.Declined, this, inner: error))), this);

    private protected static unsafe Step<T> Fitted<TSource>(Tolerances tolerances, rhino_fit_kind kind, Func<T, IO<TSource>> input) where TSource : T
        => Step.Then<T>(staged => input(staged).Bind(source => IO.lift(() => {
            Fin<T> result = Native.Geometry<T>(kind, made => ModelingNative.rhino_fit_create(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(source), kind, tolerances.Absolute, (ON_Geometry**)made), source);
            return kind is rhino_fit_kind.straighten ? result.Found.Map(fit => fit.IfNone(staged)) : result;
        })).Bracket());
}

public sealed record EditSequence<T>(params Seq<GeometryEdit<T>> Steps) : ISingleOperation<T, T> where T : GeometryBase {
    internal static EditStage<T> Stage { get; } = EditStage.Geometry<T>() with { Unchanged = ReferenceEquals };

    public IO<T> Run(Conditions conditions, T subject)
        => from token in cancelToken
           from steps in IO.lift(() => Steps.Map(edit => edit.Stepped(conditions.Until(token))).Strict())
           from edited in Steps.ForAll(static edit => edit.SelfContained)
               ? Operations.Abandonable(Seq(subject), held => Edited(held[0], steps),
                   owned: held => (Stage with { Copy = IO.pure, Unchanged = static (_, _) => false }).Apply(held[0], steps))
               : Apply(subject, steps)
           select edited;

    public IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects)
        => Steps.MapM(edit => edit.Prepared(conditions)).Bind(steps => Copies(subjects, [steps])).Bracket();

    internal static IO<T> Apply(T subject, params Seq<Step<T>> steps) => Operations.Detached(Seq(subject), held => Edited(held[0], steps));

    private static IO<T> Edited(T subject, Seq<Step<T>> steps)
        => Stage.Apply(subject, steps).Bind(edited => ReferenceEquals(edited, subject) ? Calls.Copied(subject) : IO.pure(edited));

    internal static IO<Shapes<T>> Copies(Seq<T> subjects, Seq<Seq<Step<T>>> placements) {
        Seq<Seq<int>> sources = subjects.Map(static (_, index) => Seq(index)).Strict();
        return Scopes.Transfer(placements.Bind(steps => subjects.Map(subject => Apply(subject, steps))))
            .Map(copies => new Shapes<T>(copies) { Sources = placements.Bind(_ => sources).Strict() });
    }
}

file sealed class ProgressPart(IProgress<double> target, int index, int count) : IProgress<double> {
    public void Report(double value) => target.Report((index + double.Clamp(value, 0d, 1d)) / count);
}

file sealed class ProgressUntil(IProgress<double> target, CancellationToken token) : IProgress<double> {
    public void Report(double value) => Conversions.Present(!token.IsCancellationRequested, target).Iter(live => live.Report(value));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Operations {
    private static readonly AtomHashMap<Task, long> s_left = AtomHashMap<Task, long>();

    // --- [THREADS]

    internal static IO<TOut> Detached<T, TOut>(Seq<T> sources, Func<Seq<T>, IO<TOut>> work) where T : GeometryBase
        => IO.lift(() => !RhinoApp.IsOnMainThread && sources.Exists(static source => source.IsDocumentControlled)).Bind(apart => apart
            ? sources.MapM(static source => source.IsDocumentControlled ? Scopes.Acquired(Calls.Copied(source)) : IO.pure(source)).Bind(work).Bracket()
            : Calls.OnGeometry([.. sources], work(sources)));

    internal static IO<TOut> Abandonable<T, TOut>(Seq<T> sources, Func<Seq<T>, IO<TOut>> work, Func<Seq<T>, IO<TOut>>? owned = null) where T : GeometryBase where TOut : IDisposable
        => IO.env.Bind(scope => RhinoApp.IsOnMainThread || !scope.Token.CanBeCanceled
            ? Detached(sources, work)
            : (from size in Calls.OnGeometry([.. sources], IO.lift(() => sources.Sum(static source => (long)source.MemoryEstimate())))
               from room in IO.liftAsync(() => Room(size, scope.Token))
               from copies in Scopes.Transfer(sources.Map(static source => Calls.Copied(source))).Scoped(Some(scope))
               from running in Session.Detached(IO.pure(copies).Bind(owned ?? work).Ensuring(ended =>
                   IO.lift(() => Calls.Disposed(copies.Filter(copy => !ended.Map(made => ReferenceEquals(made, copy)).IfFail(false)))))).Scoped(Some(scope))
               from outcome in IO.liftAsync(() => Awaited(running, size, scope.Token))
               from made in IO.lift(outcome)
               select made).Uninterrupted);

    private static async Task<Unit> Room(long size, CancellationToken token) {
        long memory = GC.GetGCMemoryInfo().TotalAvailableMemoryBytes;
        for (HashMap<Task, long> left = s_left.ToHashMap(); size > memory / 100 && !left.IsEmpty && size + left.Values.Sum(static held => held) > memory / 2; left = s_left.ToHashMap())
            _ = await Task.WhenAny(left.Keys).WaitAsync(token).ConfigureAwait(false);
        return unit;
    }

    private static Task<Fin<T>> Awaited<T>(Task<Fin<T>> running, long size, CancellationToken token) where T : IDisposable
        => running.WaitAsync(token).ContinueWith(Fin<T> (waited) => waited switch {
            { IsCompletedSuccessfully: true } => waited.Result,
            { Exception: { } cause } => Error.New(cause),
            _ => Abandoned(running, size).Return(Errors.Cancelled),
        }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);

    private static Unit Abandoned<T>(Task<Fin<T>> running, long size) where T : IDisposable {
        TaskCompletionSource released = new(TaskCreationOptions.RunContinuationsAsynchronously);
        s_left.Add(released.Task, size);
        return ignore(running.ContinueWith(ended => {
            _ = Try.lift(() => ended.IsCompletedSuccessfully ? ended.Result.Iter(static made => made.Dispose()) : unit).Run();
            s_left.Remove(released.Task);
            released.SetResult();
        }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default));
    }

    // --- [PROGRESS]

    extension(CancellationToken token) {
        internal IO<Unit> Active => IO.lift(() => token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit);
    }

    extension(Conditions conditions) {
        internal Conditions Part(int index, int count)
            => conditions with { Progress = conditions.Progress.Map<IProgress<double>>(target => new ProgressPart(target, index, count)) };

        internal Conditions Until(CancellationToken token)
            => conditions with { Progress = conditions.Progress.Map<IProgress<double>>(target => new ProgressUntil(target, token)) };

        internal IO<Unit> Report(double fraction, CancellationToken token)
            => IO.lift(() => conditions.Progress.Iter(progress => progress.Report(fraction))) >> token.Active;
    }

    // --- [RUNS]

    extension<TSubject, T>(IOperation<TSubject, Shapes<T>> operation) where T : GeometryBase {
        public IO<T> Single(Conditions conditions, TSubject subject) => operation.With(conditions, subject, static made => made.Only);
    }

    extension<TSubject, TShapes>(IOperation<TSubject, TShapes> operation) where TShapes : Shapes {
        public IO<TResult> With<TResult>(Conditions conditions, TSubject subject, Func<TShapes, IO<TResult>> use)
            => Scopes.Acquired(operation.Run(conditions, subject)).Bind(use).Bracket();

        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects) => Batched(conditions, subjects, operation.Run);

        public IO<Batch<TShapes>> AttemptEach(Conditions conditions, Seq<TSubject> subjects) => Batched(conditions, subjects, operation.Attempt);
    }

    extension<TShapes>(TShapes shapes) where TShapes : Shapes {
        public IO<TShapes> Whole => IO.lift(() => shapes.Complete.Map(_ => shapes).MapFail(error => Calls.Disposed(Seq<IDisposable>(shapes)).Return(error)));
    }

    private static IO<Batch<TShapes>> Batched<TSubject, TShapes>(Conditions conditions, Seq<TSubject> subjects, Func<Conditions, TSubject, IO<TShapes>> run) where TShapes : Shapes
        => subjects.Map(static (subject, source) => (Source: source, Item: subject))
            .Apart(conditions, subject => Scopes.Acquired(IO.pure(subject).Bind(held => run(conditions with { Progress = None }, held))))
            .Map(static rows => new Batch<TShapes>(rows.Made, rows.Refused))
            .BracketFail();

    extension<T>(Seq<(int Source, T Item)> rows) {
        internal IO<(Seq<(int Source, TMade Made)> Made, Seq<(Seq<int> At, Error Error)> Refused)> Apart<TMade>(Conditions conditions, Func<T, IO<TMade>> run) {
            (Seq<(int Source, TMade Made)> Made, Seq<(Seq<int> At, Error Error)> Refused) empty = ([], []);
            return cancelToken.Bind(token => rows.Map(static (row, at) => (row.Source, row.Item, At: at)).FoldM(empty, (held, row) =>
                from next in run(row.Item).Map(made => (Made: held.Made.Add((row.Source, made)), held.Refused))
                    | @catch(static error => !error.WasCancelled, error => IO.pure((held.Made, Refused: held.Refused.Add((Seq(row.Source), error)))))
                from reported in conditions.Report((row.At + 1d) / rows.Count, token)
                select next));
        }
    }

    // --- [ERRORS]

    extension(Error error) {
        internal bool WasCancelled => error.CausalChain().Any(static cause => cause.IsCancellation || cause.HasException<OperationCanceledException>());

        public Seq<Finding> Findings => error.Faults<RhinoReason>().Bind(static fault => fault.Subject is Seq<Finding> findings ? findings : []).Strict();
    }
}
