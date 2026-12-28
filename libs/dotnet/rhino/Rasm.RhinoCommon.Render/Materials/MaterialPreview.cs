using System.ComponentModel;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Draws an appearance on surfaces of a model without an edit, as a graphics processor can")]
public interface ISurfacePainter {
    [Description("Answers the surfaces it can't draw. A mapping lays the appearance on every surface of the object it is listed under")]
    public IO<Seq<ReachedSurface>> Paint(MaterialAppearance appearance, Seq<ReachedSurface> surfaces, HashMap<Guid, TexturePlacement> mappings);

    public IO<Unit> Clear { get; }
}

public sealed class MaterialPreview {
    private sealed record Request(MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement);

    private sealed record Laying(
        (MaterialTarget Target, Option<MaterialPlacement> Placement, Option<UnitsNet.Length> Repeat) Asked, Seq<ReachedSurface> Surfaces, HashMap<Guid, TexturePlacement> Mappings);

    private sealed record Dressing(HashSet<Guid> Covered, Option<ViewConduit> Conduit);

    private sealed record Relief(int Channel, double Width, Option<(RenderTexture Texture, double Half)> Height) {
        internal IO<TexturePlacement> Mapping(PlacedObject piece)
            => TexturePlacement.Of(piece, Channel, Width).Bind(found => found.Match(
                Some: IO.pure,
                None: () => Scopes.Acquired(Calls.Of(TextureMapping.CreateSurfaceParameterMapping)).Map(mapping => new TexturePlacement(Channel, mapping))));

        internal IO<Seq<Mesh>> Displaced(TexturePlacement placement, Transform instance, Seq<Mesh> meshes)
            => Height.Match(
                Some: map => {
                    MeshDisplacementInfo settings = new(map.Texture, placement.Mapping) {
                        ChannelNumber = 1, MappingTransform = placement.Local.IfNone(Transform.Identity), InstanceTransform = instance,
                        BlackMove = -map.Half, WhiteMove = map.Half,
                    };
                    return meshes.MapM(mesh => Scopes.Acquired(Calls.Of(() => mesh.WithDisplacement(settings)))).OffMainThread;
                },
                None: () => IO.pure(meshes));
    }

    private readonly RhinoDoc _document;
    private readonly EnvIO _scope;
    private readonly Option<ISurfacePainter> _painter;
    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Ref<Option<Owned<Func<Guid, bool>>>> _work = Ref(Option<Owned<Func<Guid, bool>>>.None);
    private readonly Ref<Option<Owned<Laying>>> _laid = Ref(Option<Owned<Laying>>.None);
    private readonly Atom<Option<(Atom<ViewLine> Line, bool Opposite)>> _side = Atom(Option<(Atom<ViewLine> Line, bool Opposite)>.None);
    private readonly Ref<Option<Owned<Dressing>>> _dressed = Ref(Option<Owned<Dressing>>.None);
    private readonly Ref<Option<Owned<Unit>>> _shown = Ref(Option<Owned<Unit>>.None);

    private MaterialPreview(RhinoDoc document, EnvIO scope, Option<ISurfacePainter> painter) => (_document, _scope, _painter) = (document, scope, painter);

    public static IO<MaterialPreview> Open(RhinoDoc document, Option<IO<ISurfacePainter>> painter = default)
        => from scope in IO.env
           from painting in painter.Traverse(identity).As()
           let preview = new MaterialPreview(document, scope, painting)
           from followed in HostEvent.Of(preview._requested).Within(preview.Follow)
           from split in HostEvent.Of(preview._side).Within(_ => preview._painter.IsSome
               ? preview._requested.ValueIO.Bind(preview.Follow)
               : IO.lift(() => preview._dressed.Value).Bind(held => held.Traverse(owned => preview.Drawn(owned.Value)).As().Map(unit)))
           from changed in (DocumentEvents.AttributesChanged.In(document).Signal() + DocumentEvents.LayersChanged.In(document).Signal()
                   + DocumentEvents.MappingChanged.In(document).Signal() + DocumentEvents.ObjectMappingChanged.In(document).Signal()
                   + DocumentEvents.ObjectAdded.In(document).Signal() + DocumentEvents.ObjectUndeleted.In(document).Signal()
                   + DocumentEvents.UnitsChanged.In(document).Signal() + Contents.Changes.In(document).Choose(preview.Shows))
               .PerTurn().Within(_ => Scopes.Clear(preview._laid) >> preview._requested.ValueIO.Bind(preview.Follow))
           from left in (DocumentEvents.ObjectReplacing.In(document).Choose(args => preview.Covers(args.ObjectId))
                   + DocumentEvents.ObjectDeleted.In(document).Choose(args => preview.Covers(args.ObjectId)) + DocumentEvents.BlocksChanged.In(document).Signal())
               .Within(_ => preview.Clear)
           from released in Scopes.Released(preview.Follow(None))
           select preview;

    public IO<Unit> Show(MaterialAppearance appearance, MaterialTarget target, Option<MaterialPlacement> placement = default, Option<(Atom<ViewLine> Line, bool Opposite)> side = default)
        => _side.SwapMaybeIO(prior => Conversions.Present(prior != side, side)).Map(unit).OnMainThread >> Requested(Some(new Request(appearance, target, placement)));

    public IO<Unit> Clear => Requested(None);

    private IO<Unit> Requested(Option<Request> next)
        => _requested.SwapMaybeIO(prior => Conversions.Present(prior != next, next)).Map(unit).OnMainThread;

    private Option<Unit> Covers(Guid owner)
        => Conversions.Present(_work.Value.Exists(held => held.Value(owner)) || _dressed.Value.Exists(held => held.Value.Covered.Contains(owner)), unit);

    private Option<Unit> Shows(ContentChange change)
        => _requested.Value.Bind(request => request.Appearance switch {
            StoredMaterial stored => Conversions.Present(change.Covers(stored.Content.Id), unit),
            _ => None,
        });

    // --- [DRAWING]

    private IO<Unit> Follow(Option<Request> request)
        => request.Match(
            Some: next => Scopes.Replace(_work,
                from pending in atomIO(HashSet<Guid>())
                from started in Scopes.Forked(Formed(next, pending) | @catch(RhinoResults.NotCancelled,
                    error => IO.fail<Unit>(error).Ensuring(when(IO.lift(() => _requested.Value == Some(next)), Blank).As().OnMainThread)))
                select fun((Guid owner) => pending.Value.Contains(owner))).Map(unit),
            None: () => Scopes.Clear(_work).Ensuring(Blank)).Scoped(Some(_scope));

    private IO<Unit> Blank
        => Seq(_painter.Traverse(static painter => painter.Clear).As().Map(unit), Scopes.Clear(_shown), Scopes.Clear(_dressed), Scopes.Clear(_laid))
            .RunEvery().Uninterrupted.Scoped(Some(_scope));

    private IO<Unit> Drawn(Dressing dressing)
        => Scopes.Replace(_shown, dressing.Conduit.Traverse(conduit => (conduit with { Side = _side.Value }).Enable()).As().Map(unit))
            .Scoped(Some(_scope)).OnMainThread;

    private IO<Unit> Formed(Request request, Atom<HashSet<Guid>> pending)
        => from content in IO.lift(() => request.Appearance is StoredMaterial { Content: IAppearanceContent stored } ? Some(stored) : None)
           from stated in content.Match(Some: static stored => stored.Appearance, None: () => IO.pure(request.Appearance))
           let placement = request.Placement.Map(static place => place.OnMesh())
           let shown = placement.Map(place => place.Applied(stated, channel: 1)).IfNone(stated)
           let relief = shown.OnDisplacedMesh()
           from laid in Laid(request.Target, placement, shown.Repeat, relief.IsSome)
           from covered in IO.lift(() => toHashSet(laid.Surfaces.Bind(static row => row.Placed.Path))).Bind(paths => pending.SwapIO(_ => paths)).OnMainThread
           let appearance = relief.Map(static held => held.Appearance).IfNone(shown)
           from left in Painted(request, appearance, laid, relief.IsSome)
           from drawn in left.IsEmpty
               ? Replaced(request, IO.pure(new Dressing(covered, None)))
               : IO.lift(() => content.Match(Some: stored => stored.Simulated(_document, appearance), None: () => appearance.Simulated(_document))).OnMainThread
                   .Bind(stages => stages.IterM(stage => stage.Bind(surface => Replaced(request, Dressed(left, laid.Mappings, surface, relief.Map(static held => held.Projection))
                       .Map(conduit => new Dressing(covered, Some(conduit)))))))
           select unit;

    private IO<Laying> Laid(MaterialTarget target, Option<MaterialPlacement> placement, Option<UnitsNet.Length> repeat, bool displaced) {
        (MaterialTarget, Option<MaterialPlacement>, Option<UnitsNet.Length>) asked = (target, placement, repeat);
        IO<Laying> reached = target.Reached(_document, placement, repeat).Map(rows => new Laying(asked, rows.Surfaces, rows.Mappings));
        return displaced ? reached : IO.lift(() => _laid.Value.Map(static held => held.Value).Filter(held => held.Asked == asked)).Bind(held => held.Match(
            Some: IO.pure,
            None: () => Scopes.Replace(_laid, reached))).Scoped(Some(_scope)).OnMainThread;
    }

    private IO<Seq<ReachedSurface>> Painted(Request request, MaterialAppearance appearance, Laying laid, bool displaced)
        => IO.lift(() => (_requested.Value == Some(request), displaced || _side.Value.IsSome)).Bind(state => state switch {
            (false, _) => IO.pure(Seq<ReachedSurface>()),
            (true, false) => _painter.Match(Some: painter => painter.Paint(appearance, laid.Surfaces, laid.Mappings), None: () => IO.pure(laid.Surfaces)),
            (true, true) => _painter.Traverse(static painter => painter.Clear).As().Map(_ => laid.Surfaces),
        }).OnMainThread;

    private IO<Unit> Replaced(Request request, IO<Dressing> dressed)
        => IO.env.Bind(worker => when(IO.lift(() => _requested.Value == Some(request)),
            Scopes.Replace(_dressed,
                from display in IO.env
                from dressing in dressed.Scoped(display.Resources).Scoped(Some(worker))
                from current in IO.lift(() => !worker.Token.IsCancellationRequested && _requested.Value == Some(request)
                    ? Fin.Succ(dressing) : Errors.Cancelled).Bind(active => Drawn(active).Map(_ => active)).OnMainThread
                select current)
                .Map(unit).Scoped(Some(_scope))).As().OnMainThread);

    private IO<ViewConduit> Dressed(Seq<ReachedSurface> rows, HashMap<Guid, TexturePlacement> laid, Material simulated, Option<TextureProjection> projection)
        => from surface in use(() => new Material(simulated))
           from relief in projection.Traverse(held => ReliefOf(surface, held)).As()
           from shading in use(() => new DisplayMaterial(surface))
           let split = rows.Map(row => (Row: row, Restyled: projection.IsNone && laid.IsEmpty && row.Faces.IsEmpty && row.Placed.Within.IsEmpty)).Strict()
           let whole = split.Filter(static held => held.Restyled).Map(static held => held.Row.Placed.Object.Id).Strict()
           let shown = split.Filter(static held => !held.Restyled && held.Row.Placed.Shows()).Map(static held => held.Row).Strict()
           let hidden = relief.Exists(static held => held.Height.IsSome) ? toSeq(shown.Map(static row => row.Placed.Owner).DistinctBy(static owner => owner.Id)).Strict() : []
           let looks = (hidden, whole) switch {
               ([], []) => Seq<ObjectLook>(),
               ([], _) => Seq(new ObjectLook(new ObjectScope(whole)) { Material = surface }),
               _ => Seq(new ObjectLook(new ObjectScope(hidden.Map(static owner => owner.Id).Strict())) { Hidden = true }),
           }
           from listed in IO.lift(() => _document.Objects.FindByObjectType(ObjectType.ClipPlane).OfType<ClippingPlaneObject>().Any(static plane => plane.ClippingPlaneGeometry.ParticipationListsEnabled))
           from kept in hidden.IsEmpty ? IO.pure(Seq<Graphic>()) : Remaining(hidden, shown)
           from graphics in Shaded(shown, shading, laid, listed, relief)
           let drawing = !hidden.IsEmpty ? kept + graphics : Seq<Graphic>(new Graphic.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, graphics))
           select new ViewConduit(_document) {
               Presence = ConduitPresence.LiveOnly,
               Graphics = Atom(graphics.IsEmpty ? [] : drawing),
               Looks = Atom(looks),
           };

    private IO<Relief> ReliefOf(Material surface, TextureProjection projection)
        => from found in Scopes.Acquired(Calls.Maybe(() => surface.GetTexture(TextureType.PBR_Displacement)))
           from height in found.Filter(static picture => picture.Enabled).Traverse(picture =>
               from file in IO.lift(FilePath.From(picture.FileName))
               let image = MaterialTexture.Image(TextureType.PBR_Displacement, file) with { Projection = Some<TextureProjection>(projection.OnChannel(1)) }
               from texture in Contents.Pending(image.Texture(_document))
               select (texture, Half(picture))).As()
           select new Relief(projection is TextureProjection.Mapped map ? map.Channel : 0,
               projection is TextureProjection.Boxed box ? Quantities.As(box.Width, _document.ModelUnits) : 1d, height);

    private static double Half(Texture picture) {
        picture.GetAlphaBlendValues(out double span, out _, out _, out _, out _);
        return span / 2d;
    }

    [Description("A look hides a whole object. Put its untouched faces and the other members of its block back in the same places")]
    private static IO<Seq<Graphic>> Remaining(Seq<RhinoObject> hidden, Seq<ReachedSurface> shown) {
        HashMap<Seq<Guid>, ReachedSurface> reached = toHashMap(shown.Map(static row => (row.Placed.Path, row)));
        return Instances.Placed(hidden).Bind(pieces => pieces.Filter(static piece => piece.Shows()).Strict().MapM(piece => reached.Find(piece.Path).Match(
            Some: row => row.Faces.IsEmpty ? IO.pure(Seq<Graphic>()) : Kept(row),
            None: () => IO.pure(Seq<Graphic>(Placed(piece.Placement, piece.Path, new Graphic.Object(piece.Object))))))).Map(static rows => rows.Flatten().Strict());

        static IO<Seq<Graphic>> Kept(ReachedSurface row) {
            RhinoObject owner = row.Placed.Object;
            Seq<ComponentIndex> assigned = Conversions.Rows(owner.SubobjectMaterialComponents);
            return SurfaceTarget.FacesOf(owner.Geometry).Filter(face => !row.Faces.Exists(face.Equals)).Strict().MapM(face =>
                Calls.Of(() => assigned.Exists(face.Equals) ? owner.GetMaterial(face) : row.Wearer.GetMaterial(frontMaterial: true))
                    .Bind(material => use(() => new DisplayMaterial(material)))
                    .Map<Graphic>(material => Placed(row.Placed.Placement, row.Placed.Path, new Graphic.Geometry(material, owner.Geometry) { Faces = [face] })));
        }
    }

    private static Graphic.Held Placed(Transform placement, Seq<Guid> path, Graphic graphic)
        => new Graphic.Held(new DrawState { ModelTransform = Conversions.Present(!placement.IsIdentity, placement), StandsFor = path }, [graphic]);

    [Description("One drawing for each placement, and one for each object where a clipping plane lists what it cuts or spares")]
    private static IO<Seq<Graphic>> Shaded(Seq<ReachedSurface> rows, DisplayMaterial shading, HashMap<Guid, TexturePlacement> laid, bool listed, Option<Relief> relief) {
        (uint Object, Seq<ComponentIndex> Faces, Transform Placement) Key(ReachedSurface row)
            => (row.Placed.Object.RuntimeSerialNumber, row.Faces, relief.IsSome ? row.Placed.Placement : Transform.Identity);

        return from pieces in IO.lift(() => rows.Map(row => (Row: row, Key: Key(row), row.Placed.Placement,
                   Path: listed ? row.Placed.Path : [], Mapping: laid.Find(row.Placed.Object.Id))).Strict()).OnMainThread
               from drawn in toSeq(pieces.DistinctBy(static piece => piece.Key))
                   .MapM(piece => Drawable(piece.Row, piece.Mapping, relief).OnMainThread.Map(shapes => (piece.Key, shapes)))
               let shapes = toHashMap(drawn)
               select toSeq(pieces.GroupBy(static piece => (piece.Placement, piece.Path))).Map<Graphic>(placed =>
                   Placed(placed.Key.Placement, placed.Key.Path, new Graphic.Geometry(shading, toSeq(placed).Bind(piece => shapes[piece.Key]).Strict()))).Strict();
    }

    private static IO<Seq<GeometryBase>> Drawable(ReachedSurface row, Option<TexturePlacement> mapping, Option<Relief> relief)
        => from geometry in Calls.Of(() => row.Placed.Object.Geometry)
           from shape in geometry.DuplicateFaces(row.Faces)
           from placed in mapping.IsSome || relief.IsNone ? IO.pure(mapping) : relief.Traverse(value => value.Mapping(row.Placed)).As()
           from drawn in placed.Match(
               Some: projection => use(Calls.Of(() => row.Placed.Object.GetRenderMeshParameters())).Bind(meshing => projection.Projected(meshing, shape))
                   .Bind(meshes => relief.Match(Some: value => value.Displaced(projection, row.Placed.Placement, meshes), None: () => IO.pure(meshes)))
                   .Map(static meshes => meshes.Map<GeometryBase>(static mesh => mesh).Strict()),
               None: () => shape is Surface surface
                   ? Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(surface))).Map(static brep => Seq<GeometryBase>(brep))
                   : IO.pure(Seq(shape)))
           select drawn;
}
