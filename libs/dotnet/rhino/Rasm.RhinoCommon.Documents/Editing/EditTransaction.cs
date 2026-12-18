using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class EditTransaction {
    private readonly Stack<IO<Unit>> _restorations = new();

    private EditTransaction() { }

    public static IO<T> Run<T>(Func<EditTransaction, IO<T>> body)
        => IO.env.Bind(scope => {
            EditTransaction edit = new();
            return IO.liftVAsync(() => body(edit).RunAsync(scope)).Try().Run().As().Bind(result => result.Match(
                Succ: IO.pure,
                Fail: original => Calls.Each(toSeq(edit._restorations))
                    .MapFail(restoration => Error.Many(Seq(original, restoration))) >> IO.fail<T>(original)));
        }).Uninterrupted.OnMainThread;

    public IO<T> Apply<T>(IO<T> write, Func<T, IO<Unit>> restore)
        => write.Bind(written => IO.lift(() => {
            _restorations.Push(restore(written));
            return written;
        })).Uninterrupted.OnMainThread;
}
