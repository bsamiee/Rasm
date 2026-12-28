using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Operands<T>(Seq<T> First, Option<Seq<T>> Second = default) where T : GeometryBase {
    internal Seq<T> Others => Second.IfNone([]);
    internal Seq<T> All => First + Others;
    internal Seq<GeometryBase> Held => [.. All];

    internal IO<TOut> Detached<TOut>(Func<Operands<T>, IO<TOut>> work)
        => Operations.Detached(All, held => work(new(held.Take(First.Count).Strict(), Second.Map(_ => held.Skip(First.Count).Strict()))));
}

[Description("""
    A place on a curve or a surface: a parameter of the curve or both of the surface, a length or share of the curve, a parameter of one of its segments,
    or the nearest place to a point, no farther than a distance where one is stated
    """)]
public readonly union GeometryAddress(double, (CurveMeasure Measure, double Value), (int Segment, double Parameter), Point2d, Point3d, (Point3d To, double Within));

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
        => IO.lift(static () => RhinoApp.IsOnMainThread)
            .Bind(main => sources.MapM(source => !main && source is { IsDocumentControlled: true } and not BrepFace ? Scopes.Acquired(Calls.Copied(source)) : IO.pure(source)))
            .Bind(held => Calls.OnGeometry([.. held], work(held)))
            .Bracket();

    internal static IO<TOut> Abandonable<T, TOut>(Seq<T> sources, Func<Seq<T>, IO<TOut>> work, Func<Seq<T>, IO<TOut>>? owned = null) where T : GeometryBase where TOut : IDisposable
        => IO.env.Bind(scope => RhinoApp.IsOnMainThread || !scope.Token.CanBeCanceled
            ? Detached(sources, work)
            : (from size in Calls.OnGeometry([.. sources], IO.lift(() => sources.Sum(static source => (long)source.MemoryEstimate())))
               from room in IO.liftAsync(() => Room(size, scope.Token))
               from copies in Scopes.Transfer(sources.Map(static source => Calls.Copied(source))).Scoped(Some(scope))
               from running in Session.Detached(IO.pure(copies).Bind(owned ?? work).Ensuring(ended =>
                   IO.lift(() => Calls.Disposed(copies.Filter(copy => !ended.Map(made => ReferenceEquals(made, copy)).IfFail(alternative: false)))))).Scoped(Some(scope))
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

    // --- [COPIES]

    internal static IO<T> Edited<T>(T subject, params Seq<Step<T>> steps) where T : GeometryBase
        => Detached(Seq(subject), held => EditStage.Geometry<T>().Apply(held[0], steps).Bind(edited => ReferenceEquals(edited, held[0]) ? Calls.Copied(held[0]) : IO.pure(edited)));

    internal static IO<Shapes<T>> Copies<T>(Seq<T> subjects, Seq<Seq<Step<T>>> placements) where T : GeometryBase {
        Seq<Seq<int>> sources = subjects.Map(static (_, index) => Seq(index)).Strict();
        return Scopes.Transfer(placements.Bind(steps => subjects.Map(subject => Edited(subject, steps))))
            .Map(copies => new Shapes<T>(copies) { Sources = placements.Bind(_ => sources).Strict() });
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
