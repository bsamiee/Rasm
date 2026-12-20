using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.Traversals;
using Rhino;

namespace Rasm.RhinoCommon.Render.Sessions;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RenderWatch(Func<RenderSession, RenderSession> frame) {
    private readonly Atom<(HashSet<Guid> Failed, HashMap<Guid, Guid> Clones, bool Closed)> _changes = Atom((HashSet<Guid>(), HashMap<Guid, Guid>(), false));
    private readonly AsyncAutoResetEvent _turns = new();

    internal Func<RenderSession, RenderSession> Frame { get; } = frame;

    internal IO<Unit> Listen(RhinoDoc doc)
        => from ends in RenderingEvent.Events.Of<RenderingEvent.Finished>().WithHeadless().In(doc).Within(ended =>
               _changes.SwapIO(held => (ended.Succeeded ? held.Failed.Remove(ended.Session) : held.Failed.TryAdd(ended.Session), held.Clones, held.Closed)).Bind(_ => Changed))
           from clones in RenderingEvent.Events.Of<RenderingEvent.Cloned>().WithHeadless().Within(clone =>
               _changes.SwapIO(held => Traced(held.Clones, clone.To) == clone.From ? held : (held.Failed, held.Clones.AddOrUpdate(clone.From, clone.To), held.Closed)).Bind(_ => Changed))
           from closing in DocumentEvents.Closing.WithHeadless().In(doc).Signal().Within(_ => _changes.SwapIO(held => (held.Failed, held.Clones, true)).Bind(_ => Changed))
           select unit;

    private IO<Unit> Changed => IO.lift(_turns.Set);

    internal Guid Resolve(Guid session) => Traced(_changes.Value.Clones, session);

    private static Guid Traced(HashMap<Guid, Guid> clones, Guid session)
        => clones.Find(session).Match(Some: next => Traced(clones, next), None: () => session);

    internal IO<Option<RenderSession>> Read(Guid session)
        => IO.lift(() => Resolve(session)).Bind(RenderSession.Find).Map(found => found.Map(Frame));

    internal IO<Unit> Release(Guid session, bool stop, bool close)
        => when(stop || close, Read(session).Bind(found => found.Traverse(held =>
            when(stop, held.Stop).As().Ensuring(when(close, held.Close))).As().Map(unit))).As();

    internal IO<RenderSession> Follow(Guid session)
        => (from id in IO.lift(() => Resolve(session))
            from found in RenderSession.Find(id)
            from done in found.Match(
                    Some: current => Observe(session, current),
                    None: () => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unavailable, id)))
                .Catch(error => error.Only(RhinoReason.Missing, RhinoReason.Unavailable) && Resolve(session) != id
                    ? IO.pure(Option<RenderSession>.None) : IO.fail<Option<RenderSession>>(error)).As()
            select done).RepeatUntil(static found => found.IsSome)
            .Bind(found => IO.lift(Conversions.Required(found, subject: session)));

    private IO<Option<RenderSession>> Observe(Guid original, RenderSession current)
        => (from watching in current.Events.Of<RenderWindowEvent.SessionStateChanged>().WithHeadless().Within(_ => Changed)
            from result in (from state in current.State
                            from held in _changes.ValueIO
                            from done in state.Status switch {
                                _ when held.Closed => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unavailable, current.Id)),
                                _ when Traced(held.Clones, original) != current.Id => IO.pure(Option<RenderSession>.None),
                                _ when state.Canceled || state.Status is RenderStatus.Canceled => IO.fail<Option<RenderSession>>(Errors.Cancelled),
                                RenderStatus.Completed when !held.Failed.Contains(current.Id) => Completed(Frame(current)).Map(Some),
                                var status when status.Live && !held.Failed.Contains(current.Id) =>
                                    Session.Waited(token => _turns.WaitAsync(token).ToUnit()).Map(static _ => Option<RenderSession>.None),
                                _ => IO.fail<Option<RenderSession>>(Fault.Of(RhinoReason.Unfinished, (current.Id, state.Status))),
                            }
                            select done).RepeatUntil(done => done.IsSome || Resolve(original) != current.Id)
            select result).Bracket();

    private static IO<RenderSession> Completed(RenderSession session)
        => session.Frame.Size.Bind(size => IO.lift(Fault.Unless(RenderRegion.Fits(session.DataWindow, size)
                && (session.Overscan is 0d || session.SourceCamera.ForAll(camera => camera.Pixels == size)),
                RhinoReason.Mismatched, (size, session.DataWindow, session.Id))
            .Map(_ => session)));
}
