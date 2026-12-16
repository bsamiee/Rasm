using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Telemetry;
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
        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects)
            => subjects.Map(static (subject, index) => (Subject: subject, Index: index)).MapM(row =>
                    from made in Products.Acquired(operation.Run(conditions with { Progress = None }, row.Subject)).Map(Fin.Succ)
                        | @catch(static error => error.IsExpected && !error.IsCancellation, static error => IO.pure(Fin.Fail<TShapes>(error)))
                    from reported in IO.lift(() => conditions.Progress.Iter(progress => progress.Report((row.Index + 1d) / subjects.Count)))
                    select (Source: row.Index, Made: made))
                .Map(Batch<TShapes>.Of)
                .BracketFail();
    }

    extension(Error error) {
        public Seq<Finding> Findings => toSeq(error.AsIterable()).Bind(static leaf => leaf is Fault<RhinoReason> { Subject: Seq<Finding> findings } ? findings : []).Strict();
    }
}
