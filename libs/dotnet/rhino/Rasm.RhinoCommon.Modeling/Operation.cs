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
        public IO<Batch<TShapes>> Each(Conditions conditions, Seq<TSubject> subjects)
            => subjects.Map(static (subject, at) => (Subject: subject, At: at)).MapM(row =>
                    from made in Products.Acquired(operation.Run(conditions with { Progress = None }, row.Subject)).Map(Fin.Succ)
                        | @catch(static error => !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<TShapes>(error)))
                    from told in IO.lift(() => conditions.Progress.Iter(receiver => receiver.Report((row.At + 1d) / subjects.Count)))
                    select (Source: row.At, Made: made))
                .Map(Batch<TShapes>.Of)
                .BracketFail();
    }
}
