using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GripHost : CustomObjectGrips {

    // --- [STATE]

    private static readonly Lazy<Unit> s_enabled = new(static () => fun(static () => RegisterGripsEnabler(
        static owner => Optional(owner.Document?.RuntimeData.TryGetValue<Func<RhinoObject, bool>>((typeof(WidgetHost.Grips), owner.Id)))
            .Iter(attach => ignore(attach(owner))),
        typeof(GripHost)))());

    private readonly ShownWidget _shown;
    private readonly Func<IO<Unit>, IO<Unit>> _together;
    private readonly Func<RhinoObject, bool, IO<GeometryBase>> _replacement;
    private readonly EditSamples _edits;
    private readonly Seq<WidgetPart> _parts;

    private GripHost(ShownWidget shown, Widget widget, Func<IO<Unit>, IO<Unit>> together, Func<RhinoObject, bool, IO<GeometryBase>> replacement, EditSamples edits) {
        (_shown, _together, _replacement, _edits) = (shown, together, replacement, edits);
        _parts = widget.Parts.Filter(static part => part.Input is PartInput.Hold).Strict();
    }

    private bool Attach(RhinoObject owner) {
        _parts.Iter(part => {
            CustomGripObject grip = new() { OriginalLocation = part.Anchor(ScalarScope.Still) };
            _ = Try.lift(() => AddGrip(grip)).Run().MapFail(error => fun(grip.Dispose)().Return(error)).ThrowIfFail();
        });
        return owner.EnableCustomGrips(this);
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open<TState>(WidgetSource<TState>.State source, WidgetHost.Grips host, Widget initial,
        IO<Widget> define, Atom<Seq<CameraPicture>> pictures, WidgetNeeds needs, IO<Unit> retire, IO<TState> draft) where TState : notnull
        => from edits in IO.lift(static () => new EditSamples())
           from painted in OverlayHost<TState>.Open(source with { Host = new WidgetHost.Drawn(host.Document) }, host.Document, initial, define, pictures, needs, retire, edits)
           from owner in IO.lift(() => Conversions.Required(host.Document.Objects.FindId(host.Object), subject: host.Object)).OnMainThread
           from enabled in IO.lift(static () => s_enabled.Value).OnMainThread
           let key = (typeof(WidgetHost.Grips), owner.Id)
           let replacement = fun((RhinoObject held, bool dragging) => source.Responses.Replaced.Match(
               Some: made => draft.Bind(state => made(state, dragging ? Fidelity.Draft : Fidelity.Final))
                   .Using(static shell => Calls.Of(shell.DuplicateGeometry), static shell => when(shell.Document is null, IO.lift(shell.Dispose)).As()),
               None: () => Calls.Of(() => host.Document.Objects.FindId(held.Id)?.Geometry.Duplicate())))
           let attach = fun((RhinoObject held) => Session.Run(painted.Shown.Defined
               .Map(widget => new GripHost(painted.Shown, widget, source.Together, replacement, edits))
               .Transferring(grips => Calls.Accepted(() => grips.Attach(held)), static grips => IO.lift(grips.Dispose))).IsSucc)
           from registered in Scopes.Acquired(
               IO.lift(() => Fault.Unless(host.Document.RuntimeData.TryAdd(key, attach), RhinoReason.Taken, key.Id)).OnMainThread,
               _ => IO.lift(() => ignore(host.Document.RuntimeData.Remove(key))).OnMainThread)
           from grips in Scopes.Acquired(Calls.Accepted(() => attach(owner)).OnMainThread,
               _ => IO.lift(() => Optional(host.Document.Objects.FindId(key.Id))
                   .Filter(static held => held.EnabledGripsId == typeof(GripHost).GUID).Iter(static held => held.GripsOn = false)).OnMainThread)
           select (painted.Shown, painted.Refreshed >> IO.lift(() => {
               Optional(host.Document.Objects.FindId(owner.Id)).Filter(static _ => !Dragging()).Iter(held => ignore(attach(held)));
               host.Document.Views.Redraw(deferred: true);
           }).OnMainThread);

    // --- [GRIPS]

    protected override void OnDraw(GripsDrawEventArgs args) {
        ignore(Session.Run(_shown.Draw(args.Display)));
        base.OnDraw(args);
    }

    protected override GeometryBase NewGeometry()
        => Session.Run(Rebuilt.Ensuring(result => result.Match(Succ: static _ => unitIO, Fail: _ => Moved(EditPhase.Cancel))))
            .IfFail(_ => OwnerObject.Geometry.Duplicate());

    private IO<GeometryBase> Rebuilt
        => from dragging in IO.lift(Dragging)
           from written in Moved(EditPhase.Preview)
           from built in _replacement(OwnerObject, dragging).Transferring(
               duplicate => dragging ? IO.pure(duplicate) : Moved(EditPhase.Cancel).Map(_ => duplicate),
               static duplicate => IO.lift(duplicate.Dispose))
           select built;

    protected override void OnReset() => ignore(Session.Run(Moved(EditPhase.Cancel).Ensuring(IO.lift(base.OnReset))));

    private IO<Unit> Moved(EditPhase phase)
        => (from moved in IO.lift(() => _parts.Map((part, index) => (Part: part, Grip: Grip(index))).Filter(static row => row.Grip.Moved).Strict())
            from started in when(phase == EditPhase.Preview, _edits.Started(moved.Map(static row => row.Part))).As()
            from keys in HeldKeys.Read
            let modifiers = HeldKeys.Modifiers(keys)
            let scope = _edits.Scoped(ScalarScope.Still with { Held = () => modifiers })
            from written in _together(moved.IterM(row => row.Part.Moved(scope, row.Grip.CurrentLocation, phase, feedback: _edits.Feedback)))
            select unit).Ensuring(when(phase == EditPhase.Cancel, _edits.Released).As());

    protected override GripObject NeighborGrip(int gripIndex, int dr, int ds, int dt, bool wrap)
        => (ds, dt, gripIndex + dr) switch {
            (0, 0, var at) when at >= 0 && at < GripCount => Grip(at),
            _ => base.NeighborGrip(gripIndex, dr, ds, dt, wrap),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SelectedGrips {
    public static IO<Seq<Guid>> Morph(RhinoDoc doc, string name, SpaceMorph morph)
        => (from moves in IO.lift(() => Calls.Each(toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true).OfType<GripObject>()), (grip, _) =>
                from owner in Conversions.Required(grip.Owner, subject: grip.OwnerId)
                let previous = grip.CurrentLocation
                let next = morph.MorphPoint(previous)
                from valid in Fault.Unless(next.IsValid, RhinoReason.Invalid, (owner.Id, grip.Index))
                select (Owner: owner, Grip: grip, Previous: previous, Next: next)))
            let owners = toSeq(moves.Filter(static move => move.Previous != move.Next).GroupBy(static move => move.Owner.Id).ToArray())
            let update = owners.MapM(IO<Guid> (IGrouping<Guid, (RhinoObject Owner, GripObject Grip, Point3d Previous, Point3d Next)> members) =>
                IO.lift(Fin<Guid> () => {
                    toSeq(members).Iter(static move => move.Grip.Move(move.Next));
                    return Conversions.Required(doc.Objects.GripUpdate(members.First().Owner, deleteOriginal: true), subject: members.Key).Map(static updated => updated.Id);
                }).Catch(error => IO.lift(() => toSeq(members).Iter(static move => move.Grip.Move(move.Previous))).Bind(_ => IO.fail<Guid>(error))).As())
            from changed in owners.IsEmpty
                ? IO.pure(Seq<Guid>())
                : Commits.Commit(doc, name, update, new Redraw.AllViews(Deferred: true)).Map(static committed => committed.Value)
            select changed).OnMainThread;
}
