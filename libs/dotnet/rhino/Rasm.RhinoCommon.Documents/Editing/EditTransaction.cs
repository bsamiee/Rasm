using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class EditTransaction {
    private readonly Stack<IO<Unit>> _restorations = new();
    private readonly EnvIO _scope;
    private bool _closed;

    private EditTransaction(EnvIO scope) => _scope = scope;

    public static IO<T> Run<T>(Func<EditTransaction, IO<T>> body)
        => IO.env.Bind(scope => {
            EditTransaction edit = new(scope);
            return (from outcome in IO.liftVAsync(() => body(edit).RunAsync(scope)).Try().Run().As()
                    from closed in IO.lift(() => edit._closed = true)
                    from result in outcome.Match(
                        Succ: IO.pure,
                        Fail: original => Calls.Each(toSeq(edit._restorations))
                            .MapFail(restoration => Error.Many(Seq(original, restoration))) >> IO.fail<T>(original))
                    select result).Uninterrupted;
        }).Bracket().OnMainThread;

    public IO<T> Apply<T>(IO<T> write, Func<T, IO<Unit>> restore)
        => (from open in IO.lift(() => Fault.Unless(!_closed, RhinoReason.Unavailable, nameof(EditTransaction)))
            from written in write
            from registered in IO.lift(() => _restorations.Push(IO.lift(() => restore(written)).Flatten()))
            select written).Uninterrupted.OnMainThread;

    internal IO<T> Hold<T>(IO<T> acquire) where T : IDisposable => Scopes.Acquired(acquire).Scoped(Some(_scope));
}
