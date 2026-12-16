using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.UI.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Following {
    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Each each) where TState : notnull
        => from shown in IO.lift(static () => Ref(HashMap<uint, Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc =>
               from opened in Products.Replace(shown, doc.RuntimeSerialNumber, definition.Shown(each.In(doc)))
               from closed in Products.Released(Products.Clear(shown, doc.RuntimeSerialNumber).Map(static _ => unit))
               select unit)
           select Joined(IO.lift(() => toSeq(shown.Value.Values)));

    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Following following) where TState : notnull
        => from widgets in IO.lift(static () => Ref(HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc => Followed(doc, definition, following, widgets))
           select Joined(IO.lift(() => toSeq(widgets.Value.Values)));

    private static ShownWidget Joined(IO<Seq<Owned<ShownWidget>>> widgets)
        => new(widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Bounds).As()).Map(static boxes => boxes.Fold(BoundingBox.Empty, BoundingBox.Union)), WidgetNeeds.None) {
            Targets = widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Targets).As()).Map(static targets => targets.Fold(HashMap<Key, Point3d>(), static (all, held) => all + held)),
            Painted = pipeline => widgets.Bind(shown => shown.Traverse(owned => owned.Value.Draw(pipeline)).As()).Map(static _ => unit),
        };

    private static IO<Unit> Followed<TState>(RhinoDoc doc, WidgetDefinition<TState> definition, WidgetSource<TState>.Following following, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => from scope in IO.env
           let synced = Synced(doc, definition, following, widgets).Scoped(Some(scope))
           from watched in (DocumentEvents.SelectionChanged.In(doc).Signal + DocumentEvents.ObjectReplaced.In(doc).Signal).PerTurn.Within(_ => synced)
           from first in synced
           from cleared in Products.Released(toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber).Traverse(key => Products.Clear(widgets, key)).As().Map(static _ => unit))
           select unit;

    private static IO<Unit> Synced<TState>(RhinoDoc doc, WidgetDefinition<TState> definition, WidgetSource<TState>.Following following, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => (from owners in new ObjectTarget.Selected(GripTargets.Owners).In(doc)
            let selected = owners.Filter(following.Owns).Map(static owner => owner.Id).Distinct().Strict()
            let shown = toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber)
            from removed in shown.Filter(key => !selected.Exists(id => id == key.Owner)).Traverse(key => Products.Clear(widgets, key)).As()
            from added in selected.Filter(id => !shown.Exists(key => key.Owner == id))
                .Traverse(id => Products.Replace(widgets, (doc.RuntimeSerialNumber, id), definition.Shown(following.In(doc, id))))
                .As()
            select unit).OnMainThread;
}
