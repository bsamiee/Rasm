using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RhinoDocLifetime {
    extension(RhinoDoc) {
        public static Option<RhinoDoc> Live(uint serial)
            => serial is not 0u && RhinoDoc.FromRuntimeSerialNumber(serial) is { IsClosing: false } open ? Some(open) : None;
    }

    extension(RhinoDoc doc) {
        public bool IsLive => RhinoDoc.Live(doc.RuntimeSerialNumber).IsSome;

        public IO<Owned<T>> Follow<T>(IO<T> body)
            => from state in atomIO((Life: Option<Owned<T>>.None, Closed: false))
               from life in Scopes.Owned(
                       from scope in IO.env
                       from closing in DocumentEvents.Closing.In(doc).Within(_ => state.SwapIO(static held => (held.Life, true))
                           .Bind(held => held.Life.Match(Some: static owned => owned.Release, None: () => IO.lift(() => scope.Source.Cancel()))))
                       from open in IO.lift(() => Fault.Unless(doc.IsLive, RhinoReason.Missing, doc.RuntimeSerialNumber)).OnMainThread
                       from value in body
                       select value)
                   .Catch(error => error.Is(Errors.Cancelled) && state.Value.Closed, _ => IO.fail<Owned<T>>(Ended(doc))).As()
               from kept in state.SwapIO(held => (Some(life), held.Closed)).Bind(held => held.Closed ? life.Release >> IO.fail<Unit>(Ended(doc)) : unitIO)
               select life;

        public IO<T> WhileOpen<T>(IO<T> work)
            => (from caller in IO.env
                from life in doc.Follow(unitIO)
                let closed = fun(() => life.Scope.Token.IsCancellationRequested && !caller.Token.IsCancellationRequested)
                from result in work.Bracket().Scoped(Some(life.Scope)).Catch(error => error.Is(Errors.Cancelled) && closed(), _ => IO.fail<T>(Ended(doc))).As()
                from current in IO.lift(() => closed() ? Fin.Fail<T>(Ended(doc)) : result)
                select current).Bracket();
    }

    private static Error Ended(RhinoDoc doc) => Fault.Of(RhinoReason.Unfinished, doc.RuntimeSerialNumber);
}
