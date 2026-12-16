using Rasm.RhinoCommon.Documents;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Operations {
    extension<TSubject, TShapes>(IOperation<TSubject, TShapes> operation) where TShapes : Shapes {
        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects) {
            Conditions single = conditions with { Progress = None };
            return subjects.Map(static (subject, index) => (Subject: subject, Index: index))
                .FoldM(new Batch<TShapes>([], []), (batch, row) =>
                    from next in Products.Acquired(IO.pure(row.Subject).Bind(subject => operation.Run(single, subject)))
                        .Map(made => batch with {
                            Made = batch.Made.Add((row.Index, made)),
                            Findings = batch.Findings + made.Findings,
                        })
                        | @catch(static error => !error.Is(Errors.Cancelled) && !error.HasException<OperationCanceledException>(),
                            error => IO.pure(batch with { Refused = batch.Refused.Add((row.Index, error)) }))
                    from reported in IO.lift(() => conditions.Progress.Iter(progress => progress.Report((row.Index + 1d) / subjects.Count)))
                    select next)
                .BracketFail();
        }
    }

    extension(Error error) {
        public Seq<Finding> Findings => toSeq(error.AsIterable()).Bind(static leaf => leaf is Fault<RhinoReason> { Subject: Seq<Finding> findings } ? findings : []).Strict();
    }
}
