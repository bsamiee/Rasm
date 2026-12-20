using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Presentation.Editing;
using Rhino;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Following {
    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Each each) where TState : notnull
        => from shown in IO.lift(static () => Ref(HashMap<uint, Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc =>
               Scopes.Acquired(
                   Scopes.Replace(shown, doc.RuntimeSerialNumber, definition.Shown(each.In(doc))),
                   _ => Scopes.Clear(shown, doc.RuntimeSerialNumber)).Map(unit))
           from joined in Joined(shown)
           select joined;

    internal static IO<ShownWidget> Show<TState>(WidgetDefinition<TState> definition, WidgetSource<TState>.Following following) where TState : notnull
        => from widgets in IO.lift(static () => Ref(HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>()))
           from followed in DocumentEvents.Each(doc => Followed(doc, definition, following, widgets))
           from joined in Joined(widgets)
           select joined;

    private static IO<ShownWidget> Joined<TKey>(Ref<HashMap<TKey, Owned<ShownWidget>>> children) where TKey : notnull
        => from scope in IO.env
           from pictures in atomIO(HashMap<uint, CameraSample>())
           from watch in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let widgets = IO.lift(() => toSeq(children.Value.Values))
           let merge = Scopes.Replace(watch, widgets.Bind(rows => Merged(rows, pictures))).Scoped(Some(scope))
           from installed in HostEvent.Of(children).Within(_ => merge)
           from initial in merge
           select new ShownWidget(
               widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Bounds).As()).Map(static boxes => boxes.Fold(BoundingBox.Empty, BoundingBox.Union)),
               WidgetNeeds.None) {
               Pictures = pictures,
               Targets = widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Targets).As())
                .Map(static targets => targets.Fold(HashMap<Key, Point3d>(), static (all, held) => all + held)),
               Painted = pipeline => widgets.Bind(shown => shown.Traverse(owned => owned.Value.Draw(pipeline)).As()).Map(static _ => unit),
               Refreshed = widgets.Bind(static shown => shown.Traverse(static owned => owned.Value.Refresh()).As()).Map(static _ => unit),
               IsAdopting = () => children.Value.Values.Any(static owned => !owned.Value.IsPresented),
           };

    private static IO<Unit> Merged(Seq<Owned<ShownWidget>> rows, Atom<HashMap<uint, CameraSample>> pictures) {
        Seq<Atom<HashMap<uint, CameraSample>>> children = rows.Map(static owned => owned.Value.Pictures).Strict();
        IO<Unit> merge = pictures.SwapIO(_ => children.Fold(HashMap<uint, CameraSample>(), static (all, child) => all + child.Value)).Map(static _ => unit);
        return Monoid.combine(children.Map(static child => HostEvent.Of(child).Signal())).Within(_ => merge) >> merge;
    }

    private static IO<Unit> Followed<TState>(
        RhinoDoc doc, WidgetDefinition<TState> definition, WidgetSource<TState>.Following following, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => from scope in IO.env
           let synced = Synced(doc, definition, following, widgets).Scoped(Some(scope))
           from cleared in Scopes.Released(IO.lift(() => toSeq(widgets.Value.Keys).Filter(key => key.Document == doc.RuntimeSerialNumber))
               .Bind(keys => keys.Traverse(key => Scopes.Clear(widgets, key)).As().Map(static _ => unit)))
           from watched in (DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.ObjectReplaced.In(doc).Signal()).PerTurn().Within(_ => synced)
           from first in synced
           select unit;

    private static IO<Unit> Synced<TState>(
        RhinoDoc doc, WidgetDefinition<TState> definition, WidgetSource<TState>.Following following, Ref<HashMap<(uint Document, Guid Owner), Owned<ShownWidget>>> widgets)
        where TState : notnull
        => (from owners in new ObjectTarget.Selected(GripTargets.Owners).In(doc)
            let selected = toHashSet(owners.Filter(following.Owns).Map(static owner => owner.Id))
            let shown = toHashSet(widgets.Value.Keys.Where(key => key.Document == doc.RuntimeSerialNumber).Select(static key => key.Owner))
            from removed in toSeq(shown).Filter(id => !selected.Contains(id)).Traverse(id => Scopes.Clear(widgets, (doc.RuntimeSerialNumber, id))).As()
            from added in toSeq(selected).Filter(id => !shown.Contains(id))
                .Traverse(id => Scopes.Replace(widgets, (doc.RuntimeSerialNumber, id), definition.Shown(following.In(doc, id))))
                .As()
            select unit).OnMainThread;
}
