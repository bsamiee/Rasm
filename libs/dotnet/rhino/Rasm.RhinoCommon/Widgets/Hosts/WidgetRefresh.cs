using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WidgetRefresh {
    private enum Frame { Closed, Idle, Queued, Drawing, Dirty }

    internal static IO<IO<Unit>> Open(IO<Unit> update)
        => from frame in Scopes.Acquired(IO.lift(static () => Ref(Frame.Idle)), held => held.Exchange(static _ => Frame.Closed).Map(unit))
           let finished = frame.Exchange(static held => held switch {
               Frame.Drawing => Frame.Idle,
               Frame.Dirty => Frame.Queued,
               _ => held,
           })
           let schedule = Schedule(frame, update, finished)
           select frame.Exchange(static held => held switch {
               Frame.Idle => Frame.Queued,
               Frame.Drawing => Frame.Dirty,
               _ => held,
           }).Bind(prior => prior is Frame.Idle ? schedule : unitIO).Uninterrupted;

    private static IO<Unit> Schedule(Ref<Frame> frame, IO<Unit> update, IO<Frame> finished)
        => MainLoop.Post(frame.Exchange(static held => held is Frame.Queued ? Frame.Drawing : held)
            .Bind(prior => prior is Frame.Queued
                ? IO.lift(() => ignore(Session.StartAsync(update.Ensuring(
                    finished.Bind(previous => previous is Frame.Dirty ? Schedule(frame, update, finished) : unitIO).Uninterrupted), nameof(WidgetRefresh))))
                : unitIO));
}
