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

public interface IOperation<in TSubject> {
    public IO<Shapes> Shape(Conditions conditions, TSubject subject);
}

public interface IOperation<in TSubject, TShapes> : IOperation<TSubject> where TShapes : Shapes {
    public IO<TShapes> Run(Conditions conditions, TSubject subject);

    IO<Shapes> IOperation<TSubject>.Shape(Conditions conditions, TSubject subject) => Run(conditions, subject).Map(static Shapes (made) => made);
}

public interface ISingleOperation<in TSubject, T> : IOperation<TSubject, Shapes<T>> where T : GeometryBase {
    public new IO<T> Run(Conditions conditions, TSubject subject);

    IO<Shapes<T>> IOperation<TSubject, Shapes<T>>.Run(Conditions conditions, TSubject subject) => Run(conditions, subject).Map(static piece => new Shapes<T>(piece));
}

public abstract record GeometryEdit<T> : IOperation<T, Shapes<T>> where T : GeometryBase {
    internal virtual bool SelfContained => false;

    public abstract Step<T> Stepped(Conditions conditions);

    internal virtual IO<Step<T>> Prepared(Conditions conditions) => IO.lift(() => Stepped(conditions));

    public virtual IO<Shapes<T>> Run(Conditions conditions, T subject) => new EditSequence<T>(this).Run(conditions, subject);

    public virtual IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects) => new EditSequence<T>(this).Run(conditions, subjects);

    private protected Step<T> Modified(Func<T, T?> change, Seq<GeometryBase> guides = default, [CallerArgumentExpression(nameof(change))] string expression = "")
        => new(staged => Calls.OnGeometry(guides, Calls.Of(() => change(staged), expression))
            | @catch(static error => error.IsExceptional && !error.WasCancelled, error => IO.fail<T>(Fault.Of(RhinoReason.Declined, this, inner: error))), this);

    private protected static unsafe Step<T> Fitted<TSource>(Tolerances tolerances, rhino_fit_kind kind, Func<T, IO<TSource>> input) where TSource : T
        => Step.Then<T>(staged => input(staged).Bind(source => IO.lift(() => {
            Fin<T> result = Native.Geometry<T>(kind, made => ModelingNative.rhino_fit_create(
                (void*)Interop.NativeGeometryConstPointer(source), kind, tolerances.Absolute, (void**)made), source);
            return kind is rhino_fit_kind.straighten ? result.Found.Map(fit => fit.IfNone(staged)) : result;
        })).Bracket());
}

public sealed record EditSequence<T>(params Seq<GeometryEdit<T>> Steps) : IOperation<T, Shapes<T>> where T : GeometryBase {
    internal static EditStage<T> Stage { get; } = EditStage.Geometry<T>() with { Unchanged = ReferenceEquals };

    public IO<Shapes<T>> Run(Conditions conditions, T subject)
        => from token in cancelToken
           from steps in IO.lift(() => Steps.Map(edit => edit.Stepped(conditions.Until(token))).Strict())
           from edited in Steps.ForAll(static edit => edit.SelfContained)
               ? Operations.Abandonable(Seq(subject), held => Edited(held[0], steps))
               : Apply(subject, steps)
           select new Shapes<T>(edited);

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

    // --- [THREADS]

    internal static IO<TOut> Detached<T, TOut>(Seq<T> sources, Func<Seq<T>, IO<TOut>> work) where T : GeometryBase
        => IO.lift(() => !RhinoApp.IsOnMainThread && sources.Exists(static source => source.IsDocumentControlled)).Bind(apart => apart
            ? sources.MapM(static source => source.IsDocumentControlled ? Scopes.Acquired(Calls.Copied(source)) : IO.pure(source)).Bind(work).Bracket()
            : Calls.OnGeometry([.. sources], work(sources)));

    internal static IO<TOut> Abandonable<T, TOut>(Seq<T> sources, Func<Seq<T>, IO<TOut>> work) where T : GeometryBase where TOut : IDisposable
        => IO.env.Bind(scope => RhinoApp.IsOnMainThread || !scope.Token.CanBeCanceled
            ? Detached(sources, work)
            : (from copies in Scopes.Transfer(sources.Map(static source => Calls.Copied(source))).Scoped(Some(scope))
               from running in Session.Detached(Scopes.Acquired(IO.pure(copies)).Bind(work).Bracket()).Scoped(Some(scope))
               from outcome in IO.liftAsync(() => Awaited(running, scope.Token))
               from made in IO.lift(outcome)
               select made).Uninterrupted);

    private static Task<Fin<T>> Awaited<T>(Task<Fin<T>> running, CancellationToken token) where T : IDisposable
        => running.WaitAsync(token).ContinueWith(Fin<T> (waited) => waited switch {
            { IsCompletedSuccessfully: true } => waited.Result,
            { Exception: { } cause } => Error.New(cause),
            _ => ignore(running.ContinueWith(static ended => ended.Result.Iter(static made => made.Dispose()),
                CancellationToken.None, TaskContinuationOptions.OnlyOnRanToCompletion | TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default))
                .Return(Errors.Cancelled),
        }, CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);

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

        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects)
            => subjects.Map(static (subject, source) => (Source: source, Item: subject))
                .Apart(conditions, subject => Scopes.Acquired(IO.pure(subject).Bind(held => operation.Run(conditions with { Progress = None }, held))))
                .Map(static rows => new Batch<TShapes>(rows.Made, rows.Refused) {
                    Findings = rows.Made.Bind(static row => row.Made.Findings + row.Made.Refusals.Bind(static refusal => refusal.Error.Findings)).Strict(),
                })
                .BracketFail();
    }

    extension<T>(Seq<(int Source, T Item)> rows) {
        internal IO<(Seq<(int Source, TMade Made)> Made, Seq<(int Source, Error Error)> Refused)> Apart<TMade>(Conditions conditions, Func<T, IO<TMade>> run) {
            (Seq<(int Source, TMade Made)> Made, Seq<(int Source, Error Error)> Refused) empty = ([], []);
            return cancelToken.Bind(token => rows.Map(static (row, at) => (row.Source, row.Item, At: at)).FoldM(empty, (held, row) =>
                from next in run(row.Item).Map(made => (Made: held.Made.Add((row.Source, made)), held.Refused))
                    | @catch(static error => !error.WasCancelled, error => IO.pure((held.Made, Refused: held.Refused.Add((row.Source, error)))))
                from reported in conditions.Report((row.At + 1d) / rows.Count, token)
                select next));
        }
    }

    extension<T>(Seq<T> inputs) where T : GeometryBase {
        internal IO<TShapes> Usable<TShapes>(Conditions conditions, Func<T, IO<T>> ready, Func<Seq<(int Source, T Item)>, IO<TShapes>> make) where TShapes : Shapes<T>
            => from sorted in inputs.Map(static (input, source) => (Source: source, Item: input)).Apart(conditions with { Progress = None }, ready)
               from made in sorted.Made.IsEmpty && !sorted.Refused.IsEmpty
                   ? IO.fail<TShapes>(sorted.Refused.Joined)
                   : make(sorted.Made.Map(static row => (row.Source, Item: row.Made)).Strict())
               let whole = made with { Refusals = sorted.Refused + made.Refusals }
               from kept in IO.lift(whole.Values.IsEmpty && !inputs.IsEmpty && whole.Refusals.Count == inputs.Count
                   ? Fin.Fail<TShapes>(whole.Refusals.Joined)
                   : Fin.Succ(whole))
               select kept;
    }

    extension(Seq<(int Source, Error Error)> refusals) {
        internal Error Joined => Error.Many(refusals.Map(static row => row.Error.Indexed(row.Source)).Strict());
    }

    // --- [ERRORS]

    internal static unsafe Fin<T> Refusing<T>(SentEntry<int, Fin<T>> call) {
        int refused = -1;
        Fin<T> answer = call(&refused);
        Option<int> index = Conversions.Present(refused);
        return answer.MapFail(error => index.Fold(error, static (held, at) => held.Indexed(at)));
    }

    extension(Error error) {
        internal Error Indexed(int index) => Error.Many(error.FoldM(leaf => Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault.At(index) : leaf)).As());

        internal bool WasCancelled => error.CausalChain().Any(static cause => cause.IsCancellation || cause.HasException<OperationCanceledException>());

        public Seq<Finding> Findings => error.Faults<RhinoReason>().Bind(static fault => fault.Subject is Seq<Finding> findings ? findings : []).Strict();
    }
}
