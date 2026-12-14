using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Objects;
using Rhino;
using Rhino.DocObjects;
using SuperLinq;

using Rasm.Traversals;

namespace Rasm.RhinoCommon.Widgets;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Hosts {
    [SupportedOSPlatform("macos")]
    public static IO<Unit> Follow<T>(ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition) where T : notnull
        => Documents.Following(doc =>
            from scope in IO.env
            from handles in IO.lift(static () => Ref(HashMap<Guid, Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>()))
            from panel in IO.lift(static () => Ref(Option<Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>.None))
            let synced = Synced(doc, objects, definition, handles, panel).Scoped(scope)
            from watched in Subscriptions.Merged(Selections(doc), Replaced(doc).Signal).Coalesced(static _ => unit, static _ => unit).Attach(_ => synced)
            from first in synced
            select unit);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Synced<T>(
        RhinoDoc doc,
        ObjectDefinition<T> objects,
        Func<WidgetState<T>, Widget> definition,
        Ref<HashMap<Guid, Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>> handles,
        Ref<Option<Owned<(ShownWidget Widget, IO<Unit> Refreshed)>>> panel) where T : notnull
        => from selected in IO.lift(() => Selected(doc, objects))
           let shown = handles.Value
           let kept = toHashSet(selected.Map(static held => held.Id))
           from removed in Products.Each(toSeq(shown.Keys).Filter(id => !kept.Contains(id)).Map(id => Products.Clear(handles, id)))
           from added in Products.Each(selected.Filter(held => !shown.ContainsKey(held.Id)).Map(held => Products.Replace(handles, held.Id, Handled(doc, objects, definition, held.Id))))
           from paneled in selected.IsEmpty
               ? Products.Clear(panel)
               : panel.Value.Match(Some: static held => held.Value.Refreshed, None: () => Products.Replace(panel, Paneled(doc, objects, definition)).Map(static _ => unit))
           select unit;

    [SupportedOSPlatform("macos")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Handled<T>(RhinoDoc doc, ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition, Guid owner)
        where T : notnull
        => Hosted(
            new WidgetBinding<T>(
                state => Written(doc, objects, Seq((owner, state))),
                IO.lift(() => Conversions.Required(doc.Objects.FindId(owner)).Bind(objects.State))) {
                Changed = Some(Replaced(doc).Choose(id => Conversions.Present(id == owner, unit))),
            },
            fresh => definition(fresh.State) with { Panels = [] },
            new WidgetHost.Grips(doc, owner), Some<Func<T, IO<RhinoObject>>>(state => objects.Construct(doc, state)));

    [SupportedOSPlatform("macos")]
    private static IO<(ShownWidget Widget, IO<Unit> Refreshed)> Paneled<T>(RhinoDoc doc, ObjectDefinition<T> objects, Func<WidgetState<T>, Widget> definition) where T : notnull
        => Hosted(
            new WidgetBinding<Seq<(Guid Id, T State)>>(selection => Written(doc, objects, selection), IO.lift(() => Selected(doc, objects))),
            fresh => fresh.Each(
                    static selection => selection.Map(static held => held.State),
                    static (selection, states) => selection.Zip(states).Map(static pair => (pair.First.Id, pair.Second)))
                .Map(definition)
                .IfNone(Widget.Empty) with { Parts = [] },
            new WidgetHost.Overlay { Document = Some(doc) },
            None);

    public static IO<Seq<Guid>> MorphSelectedGrips(RhinoDoc doc, SpaceMorph morph)
        => (from moves in IO.lift(() => Products.Each(toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true).OfType<GripObject>()), (grip, _) =>
             from owner in Conversions.Required(grip.Owner, subject: grip.OwnerId)
             let previous = grip.CurrentLocation
             let next = morph.MorphPoint(previous)
             from valid in Fault.Unless(next.IsValid, RhinoReason.Invalid, (owner.Id, grip.Index))
             select (Owner: owner, Grip: grip, Previous: previous, Next: next)))
            let owners = toSeq(moves.Filter(static move => move.Previous != move.Next).GroupBy(static move => move.Owner.Id).ToArray())
            let update = owners.MapM(members =>
                IO.lift(() => {
                    members.ForEach(static move => move.Grip.Move(move.Next));
                    return Conversions.Required(doc.Objects.GripUpdate(members.First().Owner, deleteOriginal: true), subject: members.Key).Map(static updated => updated.Id);
                }).Catch(error => IO.lift(() => members.ForEach(static move => move.Grip.Move(move.Previous))) >> IO.fail<Guid>(error)).As())
            from changed in owners.IsEmpty
                ? IO.pure(Seq<Guid>())
                : Commits.Commit(doc, "Morph selected grips", new RedrawPolicy.AllViews(Deferred: true), update).Map(static committed => committed.Value)
            select changed).OnUiThread();

    private static Seq<(Guid Id, T State)> Selected<T>(RhinoDoc doc, ObjectDefinition<T> objects) where T : notnull
        => toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true))
            .Map(static held => held is GripObject grip ? grip.OwnerId : held.Id)
            .Distinct()
            .Choose(id => Optional(doc.Objects.FindId(id)).Bind(owner => objects.State(owner).ToOption()).Map(state => (id, state)))
            .Strict();

    private static IO<Unit> Written<T>(RhinoDoc doc, ObjectDefinition<T> objects, Seq<(Guid Id, T State)> states) where T : notnull
        => Commits.Commit(doc, objects.Codec.Name, new RedrawPolicy.AllViews(Deferred: true), states.MapM(held =>
                from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(held.Id)))
                from current in IO.lift(objects.State(owner))
                from edited in unless(current.Equals(held.State), objects.Edit(doc, owner, _ => held.State)).As()
                select unit))
            .Map(static _ => unit);

    private static HostEvent<Unit> Selections(RhinoDoc doc)
        => Subscriptions.Merged(
            Subscriptions.Merged(
                    Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h),
                    Subscriptions.On<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal,
            Subscriptions.On<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Documents(static args => args.Document).In(doc.RuntimeSerialNumber).Signal);

    [SupportedOSPlatform("macos")]
    private static HostEvent<Guid> Replaced(RhinoDoc doc)
        => Subscriptions.Objects.Of<ObjectEvent.Replaced>().Documents(static replaced => replaced.Added.Document).In(doc.RuntimeSerialNumber).Choose(static replaced => Some(replaced.Added.Id));
}
