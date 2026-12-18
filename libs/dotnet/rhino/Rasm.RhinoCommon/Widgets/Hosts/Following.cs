using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Following {
    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Each each) where TState : notnull
        => from shown in IO.lift(static () => Ref(HashMap<uint, Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc =>
               from opened in Scopes.Replace(shown, doc.RuntimeSerialNumber, definition.Shown(each.In(doc)))
               from closed in Scopes.Released(Scopes.Clear(shown, doc.RuntimeSerialNumber).Map(static _ => unit))
               select unit)
           from joined in Joined(shown)
           select joined;

    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Following following) where TState : notnull
        => from widgets in IO.lift(static () => Ref(HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc => Followed(doc, definition, following, widgets))
           from joined in Joined(widgets)
           select joined;

    private static IO<ShownWidget> Joined<TKey>(Ref<HashMap<TKey, Owned<ShownWidget>>> children) where TKey : notnull
        => from tones in atomIO(HashMap<uint, ToneField.Grid>())
           from watch in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let widgets = IO.lift(() => toSeq(children.Value.Values))
           from installed in HostEvent.Of(children).Within(_ => Scopes.Replace(watch, widgets.Bind(rows => Merged(rows, tones))))
           from initial in Scopes.Replace(watch, widgets.Bind(rows => Merged(rows, tones)))
           select new ShownWidget(
               widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Bounds).As()).Map(static boxes => boxes.Fold(BoundingBox.Empty, BoundingBox.Union)),
               WidgetNeeds.None) {
               Tones = tones,
               Targets = widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Targets).As())
                .Map(static targets => targets.Fold(HashMap<Key, Point3d>(), static (all, held) => all + held)),
               Painted = pipeline => widgets.Bind(shown => shown.Traverse(owned => owned.Value.Draw(pipeline)).As()).Map(static _ => unit),
           };

    private static IO<Unit> Merged(Seq<Owned<ShownWidget>> rows, Atom<HashMap<uint, ToneField.Grid>> tones) {
        Seq<Atom<HashMap<uint, ToneField.Grid>>> children = rows.Map(static owned => owned.Value.Tones).Strict();
        IO<Unit> merge = tones.SwapIO(_ => children.Fold(HashMap<uint, ToneField.Grid>(), static (all, child) => all + child.Value)).Map(static _ => unit);
        return Monoid.combine(children.Map(static child => HostEvent.Of(child).Signal)).Within(_ => merge) >> merge;
    }

    private static IO<Unit> Followed<TState>(
        RhinoDoc doc, WidgetDefinition<TState> definition, WidgetSource<TState>.Following following, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => from scope in IO.env
           let synced = Synced(doc, definition, following, widgets).Scoped(Some(scope))
           from watched in (DocumentEvents.SelectionChanged.In(doc).Signal + DocumentEvents.ObjectReplaced.In(doc).Signal).PerTurn.Within(_ => synced)
           from first in synced
           from cleared in Scopes.Released(IO.lift(() => toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber))
               .Bind(keys => keys.Traverse(key => Scopes.Clear(widgets, key)).As().Map(static _ => unit)))
           select unit;

    private static IO<Unit> Synced<TState>(
        RhinoDoc doc, WidgetDefinition<TState> definition, WidgetSource<TState>.Following following, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => (from owners in new ObjectTarget.Selected(GripTargets.Owners).In(doc)
            let selected = owners.Filter(following.Owns).Map(static owner => owner.Id).Distinct().Strict()
            let shown = toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber)
            from removed in shown.Filter(key => !selected.Exists(id => id == key.Owner)).Traverse(key => Scopes.Clear(widgets, key)).As()
            from added in selected.Filter(id => !shown.Exists(key => key.Owner == id))
                .Traverse(id => Scopes.Replace(widgets, (doc.RuntimeSerialNumber, id), definition.Shown(following.In(doc, id))))
                .As()
            select unit).OnMainThread;
}
