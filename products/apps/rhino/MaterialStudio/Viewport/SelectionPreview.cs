using MaterialStudio.Interface;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.Editing;
using Rasm.Skia.Mounting;
using Rhino;
using Rhino.Render;

namespace MaterialStudio.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SelectionPreview(RhinoDoc document) {
    private readonly Atom<Option<MaterialPreview>> _open = Atom(Option<MaterialPreview>.None);
    private readonly Ref<Option<Key>> _page = Ref(Option<Key>.None);

    internal HostEvent<Unit> Changes => DocumentEvents.SelectionChanged.In(document).Signal() + DocumentEvents.AttributesChanged.In(document).Signal()
        + DocumentEvents.UnitsChanged.In(document).Signal() + DocumentEvents.MappingChanged.In(document).Signal()
        + DocumentEvents.LayersChanged.In(document).Signal() + DocumentEvents.ObjectMappingChanged.In(document).Signal()
        + DocumentEvents.ContentsChanged.In(document).Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, unit))
        + ContentEvent.Family.Of<ContentEvent.Associated>().In(document).Choose(static change => change switch {
            ContentEvent.Added added => Conversions.Present(added.Content is RenderMaterial, unit),
            ContentEvent.Removed or ContentEvent.Replaced => Some(unit),
            ContentEvent.Changed { Content: var content } => Conversions.Present((content.TopLevelParent ?? content) is RenderMaterial { DocumentOwner: not null }, unit),
            ContentEvent.TextChanged or ContentEvent.BlossomBegan or ContentEvent.BlossomEnded or ContentEvent.GroupChanged
                or ContentEvent.Removing or ContentEvent.Renamed or ContentEvent.Replacing => None,
        })
        + DocumentEvents.ObjectReplaced.In(document).Signal() + DocumentEvents.ObjectDeleted.In(document).Signal()
        + DocumentEvents.UndoRedone.In(document).Choose(static args => Conversions.Present(args.IsEndUndo || args.IsEndRedo, unit));

    internal IO<Unit> Observe(StateReading<Option<SessionView>> view, IO<Unit> restore) {
        IO<Unit> visible = from shown in view.Read
                           let current = shown.Filter(static panel => !panel.Hidden && panel.Panel != PanelState.Closed)
                               .Map(static panel => panel.Tool)
                           from prior in _page.Exchange(_ => current)
                           from refreshed in when(prior != current, restore).As()
                           select unit;
        return from preview in MaterialPreview.Open(document)
               from opened in _open.SwapIO(_ => Some(preview))
               from closed in Scopes.Released(_page.Exchange(static _ => None).Map(unit) >> _open.SwapIO(static _ => None).Map(unit))
               from watched in HostEvent.Of(view.Changed).Within(_ => visible) >> Changes.PerTurn().Within(_ => restore) >> visible
               select unit;
    }

    internal IO<Unit> WhileEditing(IO<Unit> work)
        => atomicIO(() => _page.Value == Some(MaterialEditor.Edit.Key)).Bind(editing => editing ? work : Clear);

    internal IO<Unit> Clear => _open.ValueIO.Bind(static open => open.Map(static preview => preview.Clear).IfNone(unitIO));

    internal IO<Unit> Show(MaterialAppearance appearance, MaterialTarget.Surfaces target, Option<MaterialPlacement> placement = default)
        => from page in atomicIO(() => _page.Value)
           from open in _open.ValueIO
           from shown in open.Filter(_ => page.IsSome && !target.Rows.IsEmpty).Map(preview => preview.Show(appearance, target, placement)).IfNone(() => Clear)
           select unit;
}
