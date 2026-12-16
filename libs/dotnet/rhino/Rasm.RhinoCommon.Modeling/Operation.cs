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

    public IO<Shapes<T>> Run(Conditions conditions, T subject) => Apply(conditions, subject, this);

    internal static IO<Shapes<T>> Apply(Conditions conditions, T subject, params Seq<GeometryEdit<T>> edits)
        => IO.lift(() => edits.Map(edit => edit.Stepped(conditions)).Strict())
            .Bind(steps => EditStage.Geometry<T>().Apply(subject, steps))
            .Bind(edited => ReferenceEquals(edited, subject) ? Calls.Copied(subject) : IO.pure(edited))
            .Map(static edited => new Shapes<T>(edited));
}

public sealed record Recipe<T>(params Seq<GeometryEdit<T>> Steps) : IOperation<T, Shapes<T>> where T : GeometryBase {
    public IO<Shapes<T>> Run(Conditions conditions, T subject) => GeometryEdit<T>.Apply(conditions, subject, Steps);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Operations {
    extension<TSubject, TShapes>(IOperation<TSubject, TShapes> operation) where TShapes : Shapes {
        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects) {
            Conditions single = conditions with { Progress = None };
            (Seq<(int Source, TShapes Made)> Made, Seq<(int Source, Error Error)> Refused, Seq<Finding> Findings) empty = ([], [], []);
            return subjects.Map(static (subject, index) => (Subject: subject, Index: index))
                .FoldM(empty, (batch, row) =>
                    from next in Scopes.Acquired(IO.pure(row.Subject).Bind(subject => operation.Run(single, subject)))
                        .Map(made => (Made: batch.Made.Add((row.Index, made)), batch.Refused, Findings: batch.Findings + made.Findings))
                        | @catch(static error => !error.Is(Errors.Cancelled) && !error.HasException<OperationCanceledException>(),
                            error => IO.pure((batch.Made, Refused: batch.Refused.Add((row.Index, error)), batch.Findings)))
                    from reported in IO.lift(() => conditions.Progress.Iter(progress => progress.Report((row.Index + 1d) / subjects.Count)))
                    select next)
                .Map(static batch => new Batch<TShapes>(batch.Made, batch.Refused) { Findings = batch.Findings })
                .BracketFail();
        }
    }

    extension(Error error) {
        public Seq<Finding> Findings
            => toSeq(error.AsIterable().Bind(static leaf =>
                leaf is Fault<RhinoReason> { Subject: Seq<Finding> findings } ? findings.AsIterable() : Iterable<Finding>())).Strict();
    }
}
