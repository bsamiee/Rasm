using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.UI.Editing;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Following {
    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Following following) where TState : notnull
        => from widgets in IO.lift(static () => Ref(HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc => Followed(doc, definition, following.Objects, widgets))
           select new ShownWidget(
               IO.lift(() => toSeq(widgets.Value.Values)).Bind(static shown => shown.Traverse(static owned => owned.Value.Bounds).As())
                   .Map(static boxes => boxes.Fold(BoundingBox.Empty, BoundingBox.Union)),
               WidgetNeeds.None) {
               Targets = IO.lift(() => toSeq(widgets.Value.Values)).Bind(static shown => shown.Traverse(static owned => owned.Value.Targets).As())
                   .Map(static targets => targets.Fold(HashMap<Key, Point3d>(), static (all, held) => all + held)),
               Painted = pipeline => IO.lift(() => toSeq(widgets.Value.Values)).Bind(shown => shown.Traverse(owned => owned.Value.Draw(pipeline)).As()).Map(static _ => unit),
           };

    private static IO<Unit> Followed<TState>(RhinoDoc doc, WidgetDefinition<TState> definition, CustomObjectDefinition<TState> objects, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => from scope in IO.env
           let synced = Synced(doc, definition, objects, widgets).Scoped(Some(scope))
           from watched in (DocumentEvents.SelectionChanged.In(doc).Signal + DocumentEvents.ObjectReplaced.In(doc).Signal).PerTurn.Within(_ => synced)
           from first in synced
           from cleared in Products.Released(toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber).Traverse(key => Products.Clear(widgets, key)).As().Map(static _ => unit))
           select unit;

    private static IO<Unit> Synced<TState>(RhinoDoc doc, WidgetDefinition<TState> definition, CustomObjectDefinition<TState> objects, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => (from selected in IO.lift(() => Selected(doc, objects))
            let shown = toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber)
            from removed in shown.Filter(key => !selected.Exists(id => id == key.Owner)).Traverse(key => Products.Clear(widgets, key)).As()
            from added in selected.Filter(id => !shown.Exists(key => key.Owner == id))
                .Traverse(id => Products.Replace(widgets, (doc.RuntimeSerialNumber, id), definition.Shown(new WidgetSource<TState>.State(Owner(doc, objects, id), new Residence.Grips(doc, id)), Some(objects))))
                .As()
            select unit).OnMainThread;

    private static Seq<Guid> Selected<TState>(RhinoDoc doc, CustomObjectDefinition<TState> objects) where TState : notnull
        => toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true))
            .Map(static held => held is GripObject grip ? grip.OwnerId : held.Id)
            .Distinct()
            .Filter(id => Optional(doc.Objects.FindId(id)).Exists(owner => objects.State(owner).IsSucc))
            .Strict();

    private static StateSource<TState> Owner<TState>(RhinoDoc doc, CustomObjectDefinition<TState> objects, Guid id) where TState : notnull
        => new(
            IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id).Bind(objects.State).Map(static state => Seq(state))),
            DocumentEvents.ObjectReplaced.In(doc).Choose(replaced => Conversions.Present(replaced.Added.Id == id, unit)).Source,
            commit => Commits.Commit(doc, objects.Codec.Name, IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id)).Bind(owner => objects.Edit(doc, owner, commit.Change)),
                new Redraw.AllViews(Deferred: true)).Map(static _ => unit));
}
