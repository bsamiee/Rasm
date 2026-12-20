using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GripHost<TState> : CustomObjectGrips where TState : notnull {

    // --- [STATE]

    private static readonly Lazy<Unit> s_enabled = new(static () => fun(static () => RegisterGripsEnabler(
        static owner => Optional(owner.Document?.RuntimeData.TryGetValue<Func<RhinoObject, bool>>((typeof(WidgetHost.Grips), owner.Id)))
            .Iter(attach => ignore(attach(owner))),
        typeof(GripHost<TState>)))());

    private readonly RhinoDoc _document;
    private readonly IO<TState> _draft;
    private readonly ShownWidget _shown;
    private readonly WidgetSource<TState>.State _source;
    private readonly Seq<(CustomGripObject Grip, WidgetPart Part)> _grips;

    private GripHost(WidgetSource<TState>.State source, RhinoDoc document, IO<TState> draft, ShownWidget shown, Widget widget) {
        (_source, _document, _draft, _shown) = (source, document, draft, shown);
        _grips = widget.Parts.Filter(static part => part.Input is PartInput.Hold).Map(part => (Grip: new CustomGripObject(), Part: part)).Strict();
        _grips.Iter(row => {
            row.Grip.OriginalLocation = row.Part.Anchor(ScalarScope.Still);
            AddGrip(row.Grip);
        });
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(
        WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs, IO<Unit> retire, IO<TState> draft)
        => from painted in OverlayHost<TState>.Open(source with { Host = new WidgetHost.Drawn(document) }, document, defined, needs, retire)
           from owner in IO.lift(() => source.Host is WidgetHost.Grips { Object: var id }
               ? Conversions.Required(document.Objects.FindId(id), subject: id)
               : Fault.Of(RhinoReason.Mismatched, source.Host)).OnMainThread
           from enabled in IO.lift(static () => s_enabled.Value).OnMainThread
           let key = (typeof(WidgetHost.Grips), owner.Id)
           let attach = fun((RhinoObject held) => Session.Run(painted.Shown.Defined.Map(widget => new GripHost<TState>(source, document, draft, painted.Shown, widget)))
               .Map(grips => held.EnableCustomGrips(grips) || fun(grips.Dispose)().Return(anything: false)).ThrowIfFail())
           from registered in Scopes.Acquired(
               IO.lift(() => Fault.Unless(document.RuntimeData.TryAdd(key, attach), RhinoReason.Taken, key.Id)).OnMainThread,
               _ => IO.lift(() => ignore(document.RuntimeData.Remove(key))).OnMainThread)
           from grips in Scopes.Acquired(Calls.Accepted(() => attach(owner)).OnMainThread,
               _ => IO.lift(() => Optional(document.Objects.FindId(key.Id))
                   .Filter(static held => held.EnabledGripsId == typeof(GripHost<TState>).GUID).Iter(static held => held.GripsOn = false)).OnMainThread)
           select (painted.Shown with { Unserved = needs }, painted.Refreshed.Bind(_ => Regripped(document, key.Id)));

    private static IO<Unit> Regripped(RhinoDoc document, Guid owner)
        => IO.lift(() => (Dragging(), document.Objects.FindId(owner), document.RuntimeData.TryGetValue<Func<RhinoObject, bool>>((typeof(WidgetHost.Grips), owner))) switch {
            (false, { } held, { } attach) => ignore(attach(held)),
            _ => unit,
        }).Bind(_ => IO.lift(() => document.Views.Redraw(deferred: true))).OnMainThread;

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
           from built in Replacement(dragging).Transferring(
               duplicate => dragging ? IO.pure(duplicate) : Moved(EditPhase.Cancel).Map(_ => duplicate),
               static duplicate => IO.lift(duplicate.Dispose))
           select built;

    private IO<GeometryBase> Replacement(bool dragging)
        => _source.Responses.Replaced.Match(
            Some: made => _draft.Bind(state => made(state, dragging ? Fidelity.Draft : Fidelity.Final))
                .Using(static replacement => Calls.Of(replacement.DuplicateGeometry), static replacement =>
                    when(replacement.Document is null, IO.lift(replacement.Dispose)).As()),
            None: () => Calls.Of(() => _document.Objects.FindId(OwnerObject.Id)?.Geometry.Duplicate()));

    protected override void OnReset() => ignore(Session.Run(Moved(EditPhase.Cancel).Ensuring(IO.lift(base.OnReset))));

    private IO<Unit> Moved(EditPhase phase)
        => _source.Together(_grips.Filter(static row => row.Grip.Moved)
            .Traverse(row => row.Part.Moved(ScalarScope.Still, row.Grip.CurrentLocation, phase)).As().Map(static _ => unit));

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
