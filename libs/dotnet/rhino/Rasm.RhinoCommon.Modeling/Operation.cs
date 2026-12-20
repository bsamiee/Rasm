using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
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

// --- [MODELS] --------------------------------------------------------------------------

public abstract record GeometryEdit<T> : IOperation<T, Shapes<T>> where T : GeometryBase {
    public abstract Step<T> Stepped(Conditions conditions);

    internal virtual IO<Step<T>> Prepared(Conditions conditions) => IO.lift(() => Stepped(conditions));

    public virtual IO<Shapes<T>> Run(Conditions conditions, T subject) => new Recipe<T>(this).Run(conditions, subject);

    public virtual IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects) => new Recipe<T>(this).Run(conditions, subjects);

    private protected Step<T> Modified(Func<T, T?> change, Seq<GeometryBase> guides = default, [CallerLineNumber] int line = 0)
        => new(staged => Calls.OnGeometry(guides, Calls.Of(() => change(staged), nameof(Stepped), line))
            | @catch(static error => error.IsExceptional && !error.WasCancelled, error => IO.fail<T>(Fault.Of(RhinoReason.Declined, this, inner: error))), this);

    private protected static unsafe Step<T> Fitted<TSource>(Tolerances tolerances, rhino_fit_kind kind, Func<T, IO<TSource>> input) where TSource : T
        => Step.Then<T>(staged => input(staged).Bind(source => IO.lift(() => {
            Fin<T> result = Native.Geometry<T>(kind, made => ModelingNative.rhino_fit_create(
                (void*)Interop.NativeGeometryConstPointer(source), kind, tolerances.Absolute, (void**)made), source);
            return kind is rhino_fit_kind.straighten ? result.Found.Map(fit => fit.IfNone(staged)) : result;
        })).Bracket());
}

public sealed record Recipe<T>(params Seq<GeometryEdit<T>> Steps) : IOperation<T, Shapes<T>> where T : GeometryBase {
    internal static EditStage<T> Stage { get; } = EditStage.Geometry<T>() with { Unchanged = ReferenceEquals };

    public IO<Shapes<T>> Run(Conditions conditions, T subject)
        => IO.lift(() => Steps.Map(edit => edit.Stepped(conditions)).Strict())
            .Bind(steps => Apply(subject, steps))
            .Map(static edited => new Shapes<T>(edited));

    public IO<Shapes<T>> Run(Conditions conditions, Seq<T> subjects)
        => Steps.MapM(edit => edit.Prepared(conditions)).Bind(steps => Copies(subjects, [steps])).Bracket();

    internal static IO<T> Apply(T subject, params Seq<Step<T>> steps)
        => Stage.Apply(subject, steps).Bind(edited => ReferenceEquals(edited, subject) ? Calls.Copied(subject) : IO.pure(edited));

    internal static IO<Shapes<T>> Copies(Seq<T> subjects, Seq<Seq<Step<T>>> placements) {
        Seq<Seq<int>> sources = subjects.Map(static (_, index) => Seq(index)).Strict();
        return Scopes.Transfer(placements.Bind(steps => subjects.Map(subject => Apply(subject, steps))))
            .Map(copies => new Shapes<T>(copies) { Sources = placements.Bind(_ => sources).Strict() });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Operations {
    extension(CancellationToken token) {
        internal IO<Unit> Active => IO.lift(() => token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit);
    }

    extension(Conditions conditions) {
        internal Conditions Part(int index, int count)
            => conditions with { Progress = conditions.Progress.Map<IProgress<double>>(target => new ProgressPart(target, index, count)) };

        internal IO<Unit> Report(double fraction, CancellationToken token)
            => IO.lift(() => conditions.Progress.Iter(progress => progress.Report(fraction))) >> token.Active;
    }

    extension<TSubject, T>(IOperation<TSubject, Shapes<T>> operation) where T : GeometryBase {
        public IO<T> Single(Conditions conditions, TSubject subject) => operation.With(conditions, subject, static made => made.Only);
    }

    extension<TSubject, TShapes>(IOperation<TSubject, TShapes> operation) where TShapes : Shapes {
        public IO<TResult> With<TResult>(Conditions conditions, TSubject subject, Func<TShapes, IO<TResult>> use)
            => Scopes.Acquired(operation.Run(conditions, subject)).Bind(use).Bracket();

        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects) {
            Conditions single = conditions with { Progress = None };
            (Seq<(int Source, TShapes Made)> Made, Seq<(int Source, Error Error)> Refused) empty = ([], []);
            return cancelToken.Bind(token => subjects.Map(static (subject, index) => (Subject: subject, Index: index))
                .FoldM(empty, (batch, row) =>
                    from next in Scopes.Acquired(IO.pure(row.Subject).Bind(subject => operation.Run(single, subject)))
                        .Map(made => (Made: batch.Made.Add((row.Index, made)), batch.Refused))
                        | @catch(static error => !error.WasCancelled,
                            error => IO.pure((batch.Made, Refused: batch.Refused.Add((row.Index, error)))))
                    from reported in conditions.Report((row.Index + 1d) / subjects.Count, token)
                    select next)
                .Map(static batch => new Batch<TShapes>(batch.Made, batch.Refused) { Findings = batch.Made.Bind(static row => row.Made.Findings).Strict() })
                .BracketFail());
        }
    }

    extension(Error error) {
        internal Error Indexed(int index) => Error.Many(error.FoldM(leaf => Seq(leaf is Fault<RhinoReason> { Index.IsNone: true } fault ? fault.At(index) : leaf)).As());

        internal bool WasCancelled => error.CausalChain().Any(static cause => cause.IsCancellation || cause.HasException<OperationCanceledException>());

        public Seq<Finding> Findings => error.Faults<RhinoReason>().Bind(static fault => fault.Subject is Seq<Finding> findings ? findings : []).Strict();
    }
}

file sealed class ProgressPart(IProgress<double> target, int index, int count) : IProgress<double> {
    public void Report(double value) => target.Report((index + double.Clamp(value, 0d, 1d)) / count);
}
