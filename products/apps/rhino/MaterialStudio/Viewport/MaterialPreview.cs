using MaterialStudio.Interface;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Editing;
using Rasm.Skia.Mounting;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record PreviewRequest(Seq<SurfaceTarget> Targets) {
    internal sealed record Edited(MaterialSample Sample, Seq<SurfaceTarget> Targets) : PreviewRequest(Targets);
    internal sealed record Stored(MaterialEntry Entry, Seq<SurfaceTarget> Targets) : PreviewRequest(Targets);
    internal sealed record Placed(SurfacePlacement Placement, DocumentUnits Units, Option<MaterialBake> Bake) : PreviewRequest([Placement.Target]);
}

internal sealed class MaterialPreview(RhinoDoc document) {
    private readonly Atom<Option<PreviewRequest>> _requested = Atom(Option<PreviewRequest>.None);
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
        Ref<Option<Owned<ForkIO<Unit>>>> active = Ref(Option<Owned<ForkIO<Unit>>>.None);
        Option<Unit> Affected(Guid id) => Conversions.Present(_requested.Value.Exists(request => request.Targets.Exists(target => target.Object == id)), unit);
        IO<Unit> visible = from shown in view.Read
                           let current = shown.Filter(static panel => !panel.Hidden && panel.Panel != PanelState.Closed)
                               .Map(static panel => panel.Tool)
                           from prior in _page.Exchange(_ => current)
                           from refreshed in when(prior != current, restore).As()
                           select unit;
        return HostEvent.Of(_requested).Within(request => request.Match(
                   Some: next => Scopes.Replace(active, Scopes.Forked(Draw(next))).Map(unit),
                   None: () => Scopes.Clear(active)))
               >> HostEvent.Of(view.Changed).Within(_ => visible)
               >> (DocumentEvents.ObjectReplacing.In(document).Choose(args => Affected(args.ObjectId)) + DocumentEvents.ObjectDeleted.In(document).Choose(args => Affected(args.ObjectId))
                   + DocumentEvents.UnitsChanged.In(document).Signal()).Within(_ => Clear)
               >> Changes.PerTurn().Within(_ => restore)
               >> Scopes.Released((_page.Exchange(static _ => None).Map(unit) >> Clear).Ensuring(Scopes.Clear(active)))
               >> visible;
    }

    internal IO<Unit> WhileEditing(IO<Unit> work)
        => atomicIO(() => _page.Value == Some(MaterialEditor.Edit.Key)).Bind(editing => editing ? work : Clear);

    internal IO<Unit> Clear => Show(None);

    internal IO<Unit> Show(Option<PreviewRequest> request)
        => atomicIO(() => request.Filter(held => _page.Value.IsSome && !held.Targets.IsEmpty))
            .Bind(next => _requested.SwapMaybeIO(prior => Conversions.Present(prior != next, next))).Map(unit).OnMainThread;

    private IO<Unit> Draw(PreviewRequest request) {
        IO<Material> build = request switch {
            PreviewRequest.Edited edited => Surface(edited.Sample, None),
            PreviewRequest.Stored stored => stored.Entry.Finish.Match(
                Some: finish => Surface(finish, None),
                None: () => MaterialEntry.Existing(document, stored.Entry.Id).Bind(Simulated)),
            PreviewRequest.Placed placed => Surface(placed.Placement.Projected(placed.Units), placed.Bake),
        };
        IO<Option<TexturePlacement>> projection = request is PreviewRequest.Placed pick ? pick.Placement.Mapping : IO.pure(Option<TexturePlacement>.None);
        return build.Bind(surface => projection.Bind(mapping => Draw(surface, request.Targets, mapping)).OnMainThread);
    }

    private IO<Material> Surface(MaterialSample sample, Option<MaterialBake> bake)
        => sample switch {
            MaterialSample.Formed formed => Surface(formed.Finish, bake),
            MaterialSample.Physical physical => Scopes.Acquired(physical.Material.Create(document)).Bind(Simulated).OnMainThread,
        };

    private static IO<Material> Simulated(RenderMaterial content)
        => Scopes.Acquired(Calls.Of(() => content.ToMaterial(RenderTexture.TextureGeneration.Allow))).OnMainThread;

    private IO<Material> Surface(MaterialFinish finish, Option<MaterialBake> prepared)
        => from bake in prepared.Match(Some: IO.pure, None: () => MaterialBake.Of(finish.Design, MaterialDetail.Moving, Some(document)))
           from surface in use(static () => new Material()).OnMainThread
           from written in IO.lift(() => bake.Written(surface, document, finish)).OnMainThread
           select surface;

    private IO<Unit> Draw(Material surface, Seq<SurfaceTarget> targets, Option<TexturePlacement> mapping)
        => from shading in use(() => new DisplayMaterial(surface))
           let objects = targets.Filter(target => mapping.IsNone && !target.Part.IsSet).Map(static target => target.Object).Distinct().Strict()
           let parts = targets.Filter(target => mapping.IsSome || target.Part.IsSet)
           from faces in toSeq(parts.GroupBy(static target => target.Object)).MapM(surfaces =>
               Calls.Of(() => document.Objects.FindId(surfaces.Key)).Bind(owner =>
                   Shaded(owner, toSeq(surfaces).Map(static target => target.Part).Filter(static part => part.IsSet).Strict(), shading, mapping)))
           let look = new ObjectLook(new ObjectScope { Objects = objects }, [new LookEffect.Shaded(surface)])
           let raised = new Figure.Held([new DrawState.Bias(ZBiasMode.TowardsCamera)], faces.Strict())
           let overlays = new ConduitChannel.Figures(Atom(Seq<Figure>(raised)), FrameStage.AfterObjects) { IncludeInCapture = false }
           from drawn in new ViewConduit(Conversions.Present<ConduitChannel>(!faces.IsEmpty, overlays).ToSeq()) {
               Binding = new ConduitBinding.Bound(document, [new ViewportSet.Every(ViewTypeFilter.All, Details: true)]),
               LiveOnly = true,
               Looks = Conversions.Present(!objects.IsEmpty, Atom(Seq(look))),
           }.Enable(new Redraw.AllViews(Deferred: true))
           select unit;

    private static IO<Figure> Shaded(RhinoObject owner, Seq<ComponentIndex> parts, DisplayMaterial shading, Option<TexturePlacement> mapping)
        => from shape in Selected(owner.Geometry, parts)
           from geometry in mapping.Match(
               Some: projection => projection.Projected(owner, shape).Map(static meshes => meshes.Map<GeometryBase>(static mesh => mesh).Strict()),
               None: () => IO.pure(Seq(shape)))
           select (Figure)new Figure.Shaded(geometry, new Finish.Material(shading) {
               Faces = Conversions.Present(shape is Mesh && !parts.IsEmpty, parts.Map(static part => part.Index).Strict()),
           });

    private static IO<GeometryBase> Selected(GeometryBase geometry, Seq<ComponentIndex> parts) {
        return geometry switch {
            _ when parts.IsEmpty => IO.pure(geometry),
            Mesh => IO.pure(geometry),
            Brep brep => Patch(brep, parts),
            Extrusion extrusion => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: false)))
                .Bind(brep => Patch(brep, parts.Map(extrusion.GetBrepFormComponentIndex))),
            SubD subd => use(static () => SubDToBrepOptions.DefaultUnpacked).Bind(options => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))))
                .Bind(brep => Patch(brep, toSeq(brep.Faces).Filter(face => face.ProxyBrepSubDFaceId switch {
                    0 => subd.ClosestPoint(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), out Point3d _, out SubDComponentParameter parameter)
                        && parts.Exists(part => part.Index == parameter.ActiveFaceId),
                    var id => parts.Exists(part => part.Index == id),
                })
                    .Map(static face => face.ComponentIndex()).Strict())),
            _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType)),
        };

        IO<GeometryBase> Patch(Brep source, Seq<ComponentIndex> indices)
            => Scopes.Acquired(Calls.Of(() => source.DuplicateSubBrep(indices.Map(static part => part.Index))))
                .Map<GeometryBase>(static brep => brep);
    }
}
