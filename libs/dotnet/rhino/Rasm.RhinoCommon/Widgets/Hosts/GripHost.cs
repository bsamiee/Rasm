using System.Collections.Concurrent;
using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GripHost<TState> : CustomObjectGrips where TState : notnull {

    // --- [STATE]

    private static readonly ConcurrentDictionary<Guid, Func<GripHost<TState>>> s_owners = [];
    private static readonly Lazy<Unit> s_enabled = new(static () => fun(static () => RegisterGripsEnabler(
        static owner => ignore(s_owners.TryGetValue(owner.Id, out Func<GripHost<TState>>? made) && owner.EnableCustomGrips(made())),
        typeof(GripHost<TState>)))());

    private readonly RhinoDoc _document;
    private readonly IO<(Widget Widget, WidgetState<TState> State)> _defined;
    private readonly ShownWidget _shown;
    private readonly Option<CustomObjectDefinition<TState>> _objects;
    private readonly Seq<(CustomGripObject Grip, WidgetPart Part)> _grips;

    private GripHost(RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, ShownWidget shown, Option<CustomObjectDefinition<TState>> objects, Widget widget) {
        (_document, _defined, _shown, _objects) = (document, defined, shown, objects);
        _grips = widget.Parts.Filter(static part => part.Input is PartInput.Hold).Map(part => (Grip: new CustomGripObject(), Part: part)).Strict();
        _grips.Iter(row => {
            row.Grip.OriginalLocation = row.Part.Anchor(Scope);
            AddGrip(row.Grip);
        });
    }

    private static ScalarScope Scope => ScalarScope.Resting(static (_, _) => false, KeyModifiers.None, ModelAidSettings.MousePickboxRadius);

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open(
        WidgetSource<TState>.State source, RhinoDoc document, IO<(Widget Widget, WidgetState<TState> State)> defined, WidgetNeeds needs, Option<CustomObjectDefinition<TState>> objects)
        => from painted in OverlayHost<TState>.Open(source with { Residence = new Residence.Drawn(document) }, document, defined, needs)
           from owner in IO.lift(() => source.Residence is Residence.Grips { Object: var id } ? Conversions.Required(document.Objects.FindId(id), subject: id) : Fault.Of(RhinoReason.Mismatched, source.Residence))
           let enabled = s_enabled.Value
           let made = fun(() => Session.Run(defined.Map(held => new GripHost<TState>(document, defined, painted.Shown, objects, held.Widget))).ThrowIfFail())
           from registered in IO.lift(() => s_owners[owner.Id] = made)
           from grips in Products.Accepted(() => owner.EnableCustomGrips(made()))
           from released in Products.Released(IO.lift(() => ignore(s_owners.TryRemove(owner.Id, out _))).Bind(_ => IO.lift(() => Optional(document.Objects.FindId(owner.Id)).Iter(static held => held.GripsOn = false))))
           select (painted.Shown with { Unserved = needs }, painted.Refreshed.Bind(_ => Regripped(document, owner.Id)));

    private static IO<Unit> Regripped(RhinoDoc document, Guid owner)
        => IO.lift(() => (Dragging(), document.Objects.FindId(owner), s_owners.GetValueOrDefault(owner)) switch {
            (false, { } held, { } made) => ignore(held.EnableCustomGrips(made())),
            _ => unit,
        }).OnMainThread;

    // --- [GRIPS]

    protected override void OnDraw(GripsDrawEventArgs args) {
        ignore(Session.Run(_shown.Draw(args.Display)));
        base.OnDraw(args);
    }

    protected override GeometryBase NewGeometry()
        => Session.Run(
                from written in _grips.Filter(static row => row.Grip.Moved).Traverse(row => row.Part.Moved(Scope, row.Grip.CurrentLocation, EditPhase.Preview)).As()
                from held in _defined
                from built in _objects.Match(
                    Some: definition => definition.Construct(_document, held.State.Value, Some(Dragging() ? Fidelity.Draft : Fidelity.Final)).Map(static made => made.Geometry.Duplicate()),
                    None: () => Products.Of(() => _document.Objects.FindId(OwnerObject.Id)?.Geometry.Duplicate()))
                from settled in Dragging() ? unitIO : _grips.Traverse(row => row.Part.Moved(Scope, row.Grip.CurrentLocation, EditPhase.Cancel)).As().Map(static _ => unit)
                select built)
            .IfFail(_ => OwnerObject.Geometry.Duplicate());

    protected override GripObject NeighborGrip(int gripIndex, int dr, int ds, int dt, bool wrap)
        => (gripIndex + dr + ds + dt, GripCount) switch {
            (var at, > 0 and var count) when wrap => Grip((at % count + count) % count),
            (var at, var count) when at >= 0 && at < count => Grip(at),
            _ => base.NeighborGrip(gripIndex, dr, ds, dt, wrap),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SelectedGrips {
    public static IO<Seq<Guid>> Morph(RhinoDoc doc, string name, SpaceMorph morph)
        => (from moves in IO.lift(() => Products.Each(toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true).OfType<GripObject>()), (grip, _) =>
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
