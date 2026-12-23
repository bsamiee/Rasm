using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EditTransaction {
    private readonly Stack<IO<Unit>> _restorations = new();
    private readonly EnvIO _scope;
    private bool _closed;

    private EditTransaction(EnvIO scope) => _scope = scope;

    public static IO<T> Run<T>(Func<EditTransaction, IO<T>> body)
        => IO.env.Bind(scope => new EditTransaction(scope).Executed(body)).Bracket().OnMainThread;

    private IO<T> Executed<T>(Func<EditTransaction, IO<T>> body)
        => IO.lift(() => body(this)).Flatten().Ensuring(outcome => IO.lift(() => Closed(outcome.IsFail))
            .Bind(static rest => Calls.Each(rest).Map(unit)));

    private Seq<IO<Unit>> Closed(bool failed) {
        _closed = true;
        Seq<IO<Unit>> restore = failed ? toSeq(_restorations).Strict() : [];
        _restorations.Clear();
        return restore;
    }

    public IO<T> Apply<T>(IO<T> write, Func<T, IO<Unit>> restore)
        => (from open in IO.lift(() => Fault.Unless(!_closed, RhinoReason.Unavailable, nameof(EditTransaction)))
            from written in write
            from registered in IO.lift(() => _restorations.Push(IO.lift(() => restore(written)).Flatten()))
            select written).Uninterrupted.OnMainThread;

    internal IO<T> Hold<T>(IO<T> acquire) where T : IDisposable => Scopes.Acquired(acquire).Scoped(Some(_scope));
}
