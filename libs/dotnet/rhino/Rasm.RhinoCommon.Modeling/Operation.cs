using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;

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

    public IO<Shapes<T>> Run(Conditions conditions, T subject) => new Recipe<T>(this).Run(conditions, subject);
}

public sealed record Recipe<T>(params Seq<GeometryEdit<T>> Steps) : IOperation<T, Shapes<T>> where T : GeometryBase {
    internal static EditStage<T> Stage { get; } = EditStage.Geometry<T>() with { Unchanged = ReferenceEquals };

    public IO<Shapes<T>> Run(Conditions conditions, T subject)
        => IO.lift(() => Steps.Map(edit => edit.Stepped(conditions)).Strict())
            .Bind(steps => Apply(subject, steps))
            .Map(static edited => new Shapes<T>(edited));

    internal static IO<T> Apply(T subject, params Seq<Step<T>> steps)
        => Stage.Apply(subject, steps).Bind(edited => ReferenceEquals(edited, subject) ? Calls.Copied(subject) : IO.pure(edited));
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

    extension<TSubject, TShapes>(IOperation<TSubject, TShapes> operation) where TShapes : Shapes {
        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects) {
            Conditions single = conditions with { Progress = None };
            (Seq<(int Source, TShapes Made)> Made, Seq<(int Source, Error Error)> Refused) empty = ([], []);
            return cancelToken.Bind(token => subjects.Map(static (subject, index) => (Subject: subject, Index: index))
                .FoldM(empty, (batch, row) =>
                    from next in Scopes.Acquired(IO.pure(row.Subject).Bind(subject => operation.Run(single, subject)))
                        .Map(made => (Made: batch.Made.Add((row.Index, made)), batch.Refused))
                        | @catch(static error => !error.CausalChain().Any(static cause => cause.IsCancellation || cause.HasException<OperationCanceledException>()),
                            error => IO.pure((batch.Made, Refused: batch.Refused.Add((row.Index, error)))))
                    from reported in conditions.Report((row.Index + 1d) / subjects.Count, token)
                    select next)
                .Map(static batch => new Batch<TShapes>(batch.Made, batch.Refused) { Findings = batch.Made.Bind(static row => row.Made.Findings).Strict() })
                .BracketFail());
        }
    }

    extension(Error error) {
        public Seq<Finding> Findings => error.Faults<RhinoReason>().Bind(static fault => fault.Subject is Seq<Finding> findings ? findings : []).Strict();
    }
}

file sealed class ProgressPart(IProgress<double> target, int index, int count) : IProgress<double> {
    public void Report(double value) => target.Report((index + double.Clamp(value, 0d, 1d)) / count);
}
