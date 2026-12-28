using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class MaterialPreview {
    private sealed record Request(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement);

    private readonly RhinoDoc _document;
    private readonly EnvIO _scope;
    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Ref<Option<Owned<ForkIO<Unit>>>> _work = Ref(Option<Owned<ForkIO<Unit>>>.None);
    private readonly Ref<Option<Owned<HashSet<Guid>>>> _drawn = Ref(Option<Owned<HashSet<Guid>>>.None);

    private MaterialPreview(RhinoDoc document, EnvIO scope) => (_document, _scope) = (document, scope);

    public static IO<MaterialPreview> Open(RhinoDoc document)
        => from scope in IO.env
           let preview = new MaterialPreview(document, scope)
           from followed in HostEvent.Of(preview._requested).Within(preview.Follow)
           from changed in (DocumentEvents.AttributesChanged.In(document).Signal() + DocumentEvents.LayersChanged.In(document).Signal()
                   + DocumentEvents.MappingChanged.In(document).Signal() + DocumentEvents.ObjectMappingChanged.In(document).Signal()
                   + ContentEvent.Family.Of<ContentEvent.Changed>().In(document).Choose(change => preview.Shows((change.Content.TopLevelParent ?? change.Content).Id)))
               .PerTurn().Within(_ => preview._requested.ValueIO.Bind(preview.Follow))
           from left in (DocumentEvents.ObjectReplacing.In(document).Choose(args => preview.Covers(args.ObjectId))
                   + DocumentEvents.ObjectDeleted.In(document).Choose(args => preview.Covers(args.ObjectId)) + DocumentEvents.UnitsChanged.In(document).Signal())
               .Within(_ => preview.Clear)
           from released in Scopes.Released(preview.Follow(None))
           select preview;

    public IO<Unit> Show(MaterialAppearance appearance, MaterialTarget target, Option<MaterialPlacement> placement = default)
        => Requested(Some(new Request(appearance, target, placement)));

    public IO<Unit> Clear => Requested(None);

    private IO<Unit> Requested(Option<Request> next)
        => _requested.SwapMaybeIO(prior => Conversions.Present(prior != next, next)).Map(unit).OnMainThread;

    private Option<Unit> Covers(Guid owner) => Conversions.Present(_drawn.Value.Exists(held => held.Value.Contains(owner)), unit);

    private Option<Unit> Shows(Guid content)
        => _requested.Value.Bind(request => request.Appearance switch {
            StoredMaterial stored => Conversions.Present(stored.Content.Id == content, unit),
            _ => None,
        });

    // --- [DRAWING]

    private IO<Unit> Follow(Option<Request> request)
        => request.Match(
            Some: next => Scopes.Replace(_work, Scopes.Forked(Drawn(next))).Map(unit),
            None: () => Scopes.Clear(_work) >> Scopes.Clear(_drawn)).Scoped(Some(_scope));

    private IO<Unit> Drawn(Request request)
        => from stated in request.Appearance is StoredMaterial { Content: IAppearanceContent held } ? held.Appearance : IO.pure(request.Appearance)
           let placement = request.Placement.Map(static place => place.OnMesh)
           let shown = placement.Map(place => place.Applied(stated, channel: 1)).IfNone(stated)
           from drawn in shown switch {
               MaterialFinish finish => Seq(MaterialDetail.Moving, MaterialDetail.Resting).IterM(detail =>
                   MaterialBake.Of(finish, detail, Some(_document)).Bind(bake => Replaced(request, shown, placement, Some(bake)))),
               _ => Replaced(request, shown, placement, None),
           }
           select unit;

    private IO<Unit> Replaced(Request request, MaterialAppearance appearance, Option<MaterialPlacement> placement, Option<MaterialBake> bake)
        => when(IO.lift(() => _requested.Value == Some(request)),
            Scopes.Replace(_drawn, Worn(request.Target, appearance, placement, bake)).Map(unit).Scoped(Some(_scope))).As().OnMainThread;

    private IO<HashSet<Guid>> Worn(MaterialTarget target, MaterialAppearance appearance, Option<MaterialPlacement> placement, Option<MaterialBake> bake)
        => from reached in target.Reached(_document)
           from mapping in placement.Traverse(place => place.Mapping(appearance.Repeat, _document.ModelUnits, channel: 1)).As().Map(static found => found.Bind(identity))
           from surface in appearance switch {
               MaterialFinish finish => use(static () => new Material()).Bind(made => IO.lift(() => bake.Iter(held => ignore(held.Written(made, _document, finish)))).Map(_ => made)),
               _ => Contents.Pending(appearance.Create(_document)).Bind(static content =>
                   Scopes.Acquired(Calls.Of(() => content.ToMaterial(RenderTexture.TextureGeneration.Allow)))),
           }
           from shading in use(() => new DisplayMaterial(surface))
           let whole = reached.Filter(row => mapping.IsNone && row.Faces.IsEmpty && row.Within.IsNone).Map(static row => row.Object.Id).Distinct().Strict()
           from figures in reached.Filter(row => mapping.IsSome || !row.Faces.IsEmpty || row.Within.IsSome).MapM(row => Shaded(row, shading, mapping))
           let raised = new Figure.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, figures.Strict())
           let overlays = new ConduitChannel.Figures(Atom(Seq<Figure>(raised)), FrameStage.AfterObjects) { IncludeInCapture = false }
           from drawn in when(!reached.IsEmpty, new ViewConduit(Conversions.Present<ConduitChannel>(!figures.IsEmpty, overlays).ToSeq()) {
               Binding = new ConduitBinding.Bound(_document, [new ViewportSet.Every(ViewTypeFilter.All, Details: true)]),
               LiveOnly = true,
               Looks = Conversions.Present(!whole.IsEmpty, Atom(Seq(new ObjectLook(new ObjectScope { Objects = whole }, [new LookEffect.Shaded(surface)])))),
           }.Enable(new Redraw.AllViews(Deferred: true))).As()
           select toHashSet(reached.Bind(static row => row.Object.Id.Cons(row.Within.Map(static held => held.Instance.Id).ToSeq())));

    private static IO<Figure> Shaded(ReachedSurface reached, DisplayMaterial shading, Option<TexturePlacement> mapping)
        => from shape in Patch(reached.Object.Geometry, reached.Faces)
           from geometry in mapping.Match(
               Some: projection => projection.Projected(reached.Object, shape).Map(static meshes => meshes.Map<GeometryBase>(static mesh => mesh).Strict()),
               None: () => IO.pure(Seq(shape)))
           let figure = new Figure.Shaded(geometry, new Finish.Material(shading) {
               Faces = Conversions.Present(shape is Mesh && !reached.Faces.IsEmpty, reached.Faces.Map(static face => face.Index).Strict()),
           })
           select reached.Within.Map<Figure>(held => new Figure.Held(new DrawState { ModelTransform = held.Motion }, [figure])).IfNone(figure);

    private static IO<GeometryBase> Patch(GeometryBase geometry, Seq<ComponentIndex> faces) {
        return geometry switch {
            _ when faces.IsEmpty => IO.pure(geometry),
            Mesh => IO.pure(geometry),
            Brep brep => Cut(brep, faces),
            Extrusion extrusion => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: false)))
                .Bind(brep => Cut(brep, faces.Map(extrusion.GetBrepFormComponentIndex))),
            SubD subd => use(static () => SubDToBrepOptions.DefaultUnpacked).Bind(options => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))))
                .Bind(brep => Cut(brep, toSeq(brep.Faces).Filter(face => face.ProxyBrepSubDFaceId switch {
                    0 => subd.ClosestPoint(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), out Point3d _, out SubDComponentParameter parameter)
                        && faces.Exists(part => part.Index == parameter.ActiveFaceId),
                    var id => faces.Exists(part => part.Index == id),
                }).Map(static face => face.ComponentIndex()).Strict())),
            _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType)),
        };

        static IO<GeometryBase> Cut(Brep source, Seq<ComponentIndex> indices)
            => Scopes.Acquired(Calls.Of(() => source.DuplicateSubBrep(indices.Map(static part => part.Index))))
                .Map<GeometryBase>(static brep => brep);
    }
}
