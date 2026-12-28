using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using CommunityToolkit.HighPerformance;
using Rasm.Drafting;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.ChildSlotNames;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The most texels across one repeat a caller accepts. Memory and forming time grow with their square")]
public sealed record TexelAllowance([property: Range(1, int.MaxValue)] int Most) {
    [Description("Widest a texel may be, in pixels of a picture or dots of a print")]
    [Range(0d, double.MaxValue, MinimumIsExclusive = true)] public double Pixels { get; init; } = 1d;

    [Description("Share of the picture that may stay coarser")]
    [Range(0d, 1d)] public double Share { get; init; }
}

[Description("What a camera sees of a document, with one pixel for each pixel of a picture or dot of a print")]
public sealed record SceneView(CameraView Camera) {
    [Description("Viewport whose hidden layers, hidden objects and clipping planes it draws with")]
    public Option<Guid> Viewport { get; init; }

    public static IO<SceneView> Of(RhinoDoc doc, RenderJob job)
        => (job with { Overscan = 0d }).Inspect(doc, (size, settings) =>
            from view in IO.lift(RenderView.Of(settings))
            from viewport in Viewports.With(doc, job.Start is RenderStart.Region region ? region.Viewport : view.Target, static row => IO.pure(Some(row.Id)))
                | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<Guid>.None))
            from opening in job.Camera.Match(Some: IO.pure, None: () => view.Camera.Read(doc))
            from camera in job.Start.Within(doc, Some(opening), static source => source.WithCamera<CameraView>(IO.pure))
            from framed in IO.lift(camera.In(doc.ModelUnits).Sized(size).Bind(held => held.Overscanned(job.Overscan)))
            select new SceneView(framed.Padded) { Viewport = viewport });

    [Description("Every detail of a layout page, those in perspective included")]
    public static IO<Seq<SceneView>> Printed(RhinoDoc doc, RhinoPageView page, PagePrint print)
        => (from details in Details.Read(new DetailSource.Page(page))
            from views in IO.lift(() => {
                double density = 1d / Quantities.As(print.Dot(DrawingScale.Full), doc.PageUnits);
                return details.Traverse(detail => {
                    Vector3d frame = detail.Boundary.GetBoundingBox(accurate: false).Diagonal;
                    return from dots in CaptureRequest.Pixels(frame.X, frame.Y, density, MidpointRounding.ToPositiveInfinity)
                           from camera in CameraSource.Viewed(detail.Viewport, dots, doc.ModelUnits)
                           select new SceneView(camera) { Viewport = Some(detail.Viewport.Id) };
                }).As();
            })
            select views).Bracket().OnMainThread;
}

internal readonly record struct ShownRepeat(double Across, double Up, double Meters, double Share) {
    public static ShownRepeat operator +(ShownRepeat held, ShownRepeat next)
        => new(double.Max(held.Across, next.Across), double.Max(held.Up, next.Up), double.Max(held.Meters, next.Meters), held.Share + next.Share);

    internal double Texel(Size held) => double.Max(Across / held.Width, Up / held.Height);
}

[Description("Texels one repeat of a material holds, against the pixels it covers where a view shows it")]
public sealed record MaterialResolution(Guid Material, string Name, [property: Description("Texels across and up one repeat now, or a whole object with maps of its own")] Size Held) {
    [Description("Image files with this many texels. Empty for maps the material forms itself")]
    public Seq<string> Pictures { get; init; }

    [Description("Design behind maps formed for one object alone. They get finer as its texels do, where ObjectForming follows the document")]
    public Option<Guid> Design { get; init; }

    internal Seq<Seq<ShownRepeat>> Views { get; init; }

    [Description("Whether Prepare can form it finer")]
    public bool Forms => Pictures.IsEmpty && Design.IsNone;

    [Description("Widest texel anywhere, in pixels")]
    public double Widest => Views.Flatten().Map(row => row.Texel(Held)).Max(0d);

    [Description("What one repeat covers on the surface where its texels are widest, also on a UV channel")]
    public UnitsNet.Length Width => UnitsNet.Length.FromMeters(Quantities.Exact(Views.Flatten().Fold(default(ShownRepeat), (held, row) => row.Texel(Held) > held.Texel(Held) ? row : held).Meters));

    [Description("Share of the picture with texels wider than allowed, in the view where it is largest")]
    public double Coarse(TexelAllowance allowance) => Views.Map(rows => rows.Filter(row => row.Texel(Held) > allowance.Pixels).Sum(static row => row.Share)).Max(0d);

    public bool IsFine(TexelAllowance allowance) => Coarse(allowance) <= allowance.Share;

    [Description("Texels across and up one repeat that would do, whatever the allowance limits them to. A design takes the larger side")]
    public Size Enough(TexelAllowance allowance) {
        ShownRepeat finest = Views.Map(rows => rows.OrderByDescending(row => row.Texel(Held)).Aggregate((Spare: allowance.Share, Kept: default(ShownRepeat)), static (held, row) =>
            held.Spare >= row.Share ? held with { Spare = held.Spare - row.Share } : (double.NegativeInfinity, held.Kept + row)).Kept).Fold(default(ShownRepeat), static (held, next) => held + next);
        return new(Side(finest.Across), Side(finest.Up));

        int Side(double shown) => int.Max(1, int.CreateSaturating(double.Ceiling(shown / allowance.Pixels)));
    }

    // --- [OPERATIONS]

    public static IO<Seq<MaterialResolution>> Read(RhinoDoc doc, params Seq<SceneView> views)
        => views.MapM(view => ShownScene.Of(doc, view).Bind(static scene => scene.Read()).Bracket()).Map(static read =>
            toSeq(read.Flatten().GroupBy(static row => (row.Material, row.Held, row.Pictures))
                .Select(static alike => alike.Aggregate(static (held, next) => held with { Views = held.Views + next.Views }))
                .OrderByDescending(static row => row.Widest)).Strict());

    [Description("Forms finer maps first and changes the document once all of them exist. Answers every row in its place, with the texels its material holds now")]
    public static IO<Seq<MaterialResolution>> Prepare(RhinoDoc doc, TexelAllowance allowance, params Seq<MaterialResolution> rows)
        => from held in IO.lift(() => toSeq(rows.Filter(static row => row.Forms).GroupBy(static row => row.Material, row => row.Enough(allowance)))
                .Choose(alike => Contents.Live<DesignMaterial>(doc, alike.Key).Map(material =>
                    (Material: material, Needed: int.Min(allowance.Most, alike.Max(static size => int.Max(size.Width, size.Height))))))
                .Traverse(row => row.Material.Binding.Read().Map(finish =>
                    (row.Material, Finish: finish, Texels: DesignMaterial.Forming.IsSucc ? int.Max(finish.Texels, row.Needed) : finish.Texels))).As()).OnMainThread
           let finer = held.Filter(static row => row.Texels > row.Finish.Texels).Strict()
           from formed in finer.MapM(row => MaterialBake.Of(row.Finish with { Texels = row.Texels }, Some(doc)))
           from written in unless(finer.IsEmpty, Commits.Commit(doc, LocalText.Of("Form finer maps").Local, finer.IterM(static row =>
               row.Material.Binding.Change(finish => finish with { Texels = row.Texels }).Map(static _ => unit)))).As()
           from placed in held.IterM(static row => row.Material.Prepare())
           let sides = held.ToFrozenDictionary(static row => row.Material.Id, static row => row.Texels)
           select rows.Map(row => sides.TryGetValue(row.Material, out int side) ? row with { Held = new Size(side, side) } : row).Strict();
}

// --- [MATERIALS] -----------------------------------------------------------------------

file sealed record WornMap(Guid Material, string Name, Size Held, TextureProjectionMode Projection, int Channel, Transform Local) {
    internal Seq<string> Pictures { get; init; }
    internal Option<Guid> Design { get; init; }
}

file sealed record WornMaterial(Guid Id, bool IsClear, Seq<WornMap> Maps) {
    internal static IO<WornMaterial> Read(RhinoDoc doc, RenderMaterial material) {
        return (material switch {
            DesignMaterial design => (
                from finish in IO.lift(design.Binding.Read)
                from placed in use(() => new SimulatedTexture(doc))
                from laid in IO.lift(() => finish.Projected(finish.Formed).Place(placed, LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters)))
                select Seq(new WornMap(material.Id, material.Name, new Size(finish.Texels, finish.Texels),
                    placed.ProjectionMode.ToTextureProjectionMode(), finish.MappingChannel, placed.LocalMappingTransform))).Bracket(),
            FormedMaterial formed =>
                from surface in IO.lift(formed.Binding.Read)
                from extents in formed.Shown.ToSeq().MapM(static bake => bake.Extent)
                select extents.Somes().Map(held => new WornMap(material.Id, material.Name, new Size(held.Width, held.Height), TextureProjectionMode.MappingChannel, surface.Channel, Transform.Identity) {
                    Design = Some(surface.Design),
                }).Strict(),
            _ => IO.lift(() => toSeq(toSeq(LanguageExt.List.unfold(Optional(material.FirstChild), static child => child.Map(static held => (held, Optional(held.NextSibling)))))
                .Choose(static slot => Optional(slot as RenderTexture))
                .Filter(slot => material.ChildSlotOn(slot.ChildSlotName)
                    && slot.GetProjectionMode() is TextureProjectionMode.MappingChannel or TextureProjectionMode.Wcs or TextureProjectionMode.WcsBox)
                .Bind(slot => Contents.Tree(slot).Choose(static content => Optional(content as RenderTexture)).Filter(static image => image.IsImageBased())
                    .Choose(image => image.PixelSize2 is ( > 0 and var width, > 0 and var height, _)
                        ? Some((Map: new WornMap(material.Id, material.Name, new Size(width, height), slot.GetProjectionMode(), slot.GetMappingChannel(), image.LocalMappingTransform),
                            Picture: Conversions.Present(image.Filename).IfNone(image.Name)))
                        : None))
                .GroupBy(static row => row.Map, static row => row.Picture))
                .Map(static alike => alike.Key with { Pictures = toSeq(alike.Distinct()).Strict() }).Strict()),
        }).Map(maps => new WornMaterial(material.Id, IsClear(), maps));

        bool IsClear() {
            using Material simulated = material.ToMaterial(RenderTexture.TextureGeneration.Skip);
            return simulated.Transparency > 0d || simulated is { IsPhysicallyBased: true, PhysicallyBased: { Opacity: < 1d } or { Alpha: < 1d } }
                || Seq(TextureType.Opacity, TextureType.PBR_Alpha).Map(role => material.TypeId == ContentUuids.PhysicallyBasedMaterialType
                    ? PhysicallyBased.FromTextureType(role) : material.TextureChildSlotName(RenderMaterial.SlotFromTextureType(role)))
                    .Exists(slot => material.FindChild(slot) is not null && material.ChildSlotOn(slot));
        }
    }
}

// --- [SURFACES] ------------------------------------------------------------------------

file readonly record struct Triangle(Point3d A, Point3d B, Point3d C) {
    internal Vector3d Normal => Vector3d.CrossProduct(B - A, C - A);

    public static Triangle operator *(Transform motion, Triangle at) => new(motion * at.A, motion * at.B, motion * at.C);
}

file sealed record ShownSurface(Mesh Shape, Guid Front, Guid Back, Func<WornMap, Func<int, Triangle, Triangle>> Chart) {
    internal bool IsMirrored { get; init; }

    internal static BoundingBox Extent(PlacedObject piece) {
        BoundingBox box = piece.Object.Geometry.GetBoundingBox(accurate: false);
        return box.Transform(piece.Placement) ? box : BoundingBox.Empty;
    }

    internal static IO<Seq<ShownSurface>> Of(PlacedObject piece) {
        return from laid in TexturePlacement.Read(piece.Object)
               from meshes in IO.lift(() => {
                   RhinoObject item = piece.Object;
                   using MeshingParameters meshing = item.GetRenderMeshParameters() ?? MeshingParameters.Default;
                   _ = item.MeshCount(MeshType.Render, parameters: null) is 0 && item.CreateMeshes(MeshType.Render, meshing, ignoreCustomParameters: false) > 0;
                   return item.Geometry switch {
                       Brep brep => toSeq(brep.Faces).Choose(static face => Optional(face.GetMesh(MeshType.Render)).Map(mesh => (Mesh: mesh, Face: face.ComponentIndex()))).Strict(),
                       _ => Conversions.Rows(item.GetMeshes(MeshType.Render)).Map(static mesh => (Mesh: mesh, Face: ComponentIndex.Unset)).Strict(),
                   };
               })
               from surfaces in meshes.MapM(row =>
                   from source in Scopes.Acquired(Calls.Copied(row.Mesh, static mesh => {
                       _ = mesh.Faces.ConvertQuadsToTriangles();
                       _ = mesh.Faces.CullDegenerateFaces();
                   }))
                   from shape in piece.Placement.IsIdentity ? IO.pure(source) : Scopes.Acquired(Calls.Copied(source, mesh => _ = mesh.Transform(piece.Placement)))
                   let worn = Worn(row.Face)
                   select new ShownSurface(shape, worn.Front, worn.Back, Charts(source, laid)) { IsMirrored = piece.Placement.Determinant < 0d })
               select surfaces.Filter(static surface => surface.Shape.Faces.Count > 0).Strict();

        (Guid Front, Guid Back) Worn(ComponentIndex face) {
            RhinoObject wearer = piece.Within.Rev().Fold(piece.Object, static (held, outer) => held.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromParent ? outer : held);
            bool own = Conversions.Rows(piece.Object.SubobjectMaterialComponents).Exists(part => part == face);
            Option<RenderMaterial> front = Optional(own ? piece.Object.GetRenderMaterial(face) : wearer.GetRenderMaterial(ComponentIndex.Unset));
            Option<RenderMaterial> back = own ? front : Optional(wearer.GetRenderMaterial(frontMaterial: false)) || front;
            return (Conversions.Unset(front.Map(static material => material.Id)), Conversions.Unset(back.Map(static material => material.Id)));
        }

        static Func<WornMap, Func<int, Triangle, Triangle>> Charts(Mesh source, Seq<TexturePlacement> laid) {
            Transform frame = laid.Find(static row => row.Channel == ObjectAttributes.OCSMappingChannelId).Map(static row =>
                row.Mapping.PrimitiveTransform * (row.Local.IfNone(Transform.Identity).TryGetInverse(out Transform back) ? back : Transform.Identity)).IfNone(Transform.Identity);
            Func<int, Func<int, Triangle, Triangle>> unwrapped = memoUnsafe((int channel) => Unwrapped(source, laid.Find(row => row.Channel == channel)));
            return map => map.Projection switch {
                TextureProjectionMode.MappingChannel => unwrapped(map.Channel),
                TextureProjectionMode.WcsBox => (_, place) => Boxed(frame * place),
                _ => (_, place) => frame * place,
            };
        }

        static Triangle Boxed(Triangle at) => new(
            RenderTexture.GetWcsBoxMapping(at.A, at.Normal), RenderTexture.GetWcsBoxMapping(at.B, at.Normal), RenderTexture.GetWcsBoxMapping(at.C, at.Normal));

        static Func<int, Triangle, Triangle> Unwrapped(Mesh source, Option<TexturePlacement> laid) {
            using Mesh copy = source.DuplicateMesh();
            using TextureMapping parameters = TextureMapping.CreateSurfaceParameterMapping();
            copy.SetTextureCoordinates(laid.Map(static row => row.Mapping).IfNone(parameters), laid.Bind(static row => row.Local).IfNone(Transform.Identity), lazy: false, seamCheck: true);
            (int[] corners, float[] coordinates) = (copy.Faces.ToIntArray(asTriangles: true), copy.TextureCoordinates.ToFloatArray());
            return coordinates.Length is 0 ? static (_, _) => default : (index, _) => new(At(3 * index), At(3 * index + 1), At(3 * index + 2));

            Point3d At(int corner) => new(coordinates[2 * corners[corner]], coordinates[2 * corners[corner] + 1], 0d);
        }
    }

    internal static IO<Option<ShownSurface>> Ground(RhinoDoc doc, ViewportInfo projection) {
        return from found in RenderSettingsSource.Read(doc, static settings => settings.GroundPlane, Level)
               from sheet in found.Traverse(level => {
                   double reach = 10d * (projection.FrustumFar + projection.FrustumWidth);
                   Interval side = new(-reach, reach);
                   Plane plane = new(projection.CameraLocation with { Z = level.Height }, Vector3d.ZAxis);
                   return Scopes.Acquired(Calls.Of(() => Mesh.CreateFromPlane(plane, side, side, 1, 1))).Map(mesh => {
                       _ = mesh.Faces.ConvertQuadsToTriangles();
                       return new ShownSurface(mesh, level.Material, level.Material, _ => (_, place) => level.Frame * place);
                   });
               }).As()
               select sheet;

        Fin<Option<(Guid Material, double Height, Transform Frame)>> Level(GroundPlane ground) {
            Point3d datum = new(0d, 0d, ground.Altitude);
            bool above = (projection.IsParallelProjection ? projection.CameraZ.Z : projection.CameraLocation.Z - datum.Z) > 0d;
            Transform laid = Transform.Translation(ground.TextureOffset.X, ground.TextureOffset.Y, 0d)
                * Transform.Rotation(double.DegreesToRadians(ground.TextureRotation), datum)
                * Transform.Scale(new Plane(datum, Vector3d.ZAxis), ground.TextureSize.X, ground.TextureSize.Y, 1d);
            return ground is { Enabled: true, ShadowOnly: false } && (above || ground.ShowUnderside) && laid.TryGetInverse(out Transform frame)
                ? Some((ground.MaterialInstanceId, datum.Z, frame))
                : Option<(Guid Material, double Height, Transform Frame)>.None;
        }
    }
}

// --- [PICTURE] -------------------------------------------------------------------------

file sealed record PictureLayer(ReadOnlyMemory2D<double> Depths, ReadOnlyMemory2D<uint> Ids, ReadOnlyMemory2D<uint> Triangles);

file sealed record ShownScene(ViewportInfo Projection, Size Pixels, double Meters, Seq<Plane> Cuts, Seq<(uint Number, ShownSurface Surface)> Surfaces, FrozenDictionary<Guid, WornMaterial> Worn) {
    private const int Samples = 1 << 20;
    private const int Steps = 16;
    private const double Nearest = 1e-4;
    private const double Stretched = 256d;

    internal static IO<ShownScene> Of(RhinoDoc doc, SceneView view)
        => (from projection in Scopes.Acquired(IO.lift(() => view.Camera.In(doc.ModelUnits).Projection()))
            from placed in Instances.Placed(SceneMember.Placed(doc).Filter(static item => item.Attributes.Space is ActiveSpace.ModelSpace).Strict(), piece =>
                piece.Shows(view.Viewport) && (piece.Object is InstanceObject || ((piece.Object.ObjectType & SurfaceTarget.Shapes) is not ObjectType.None
                    && projection.GetBoundingBoxDepth(ShownSurface.Extent(piece), out double _, out double _))) ? BlockEntry.Open : BlockEntry.Skip)
            from ranged in IO.lift(() => {
                BoundingBox extent = placed.Fold(BoundingBox.Empty, static (held, piece) => BoundingBox.Union(held, ShownSurface.Extent(piece)));
                bool found = projection.GetBoundingBoxDepth(extent, out double nearest, out double deepest);
                double back = found && projection.IsParallelProjection ? projection.FrustumWidth + deepest - 2d * nearest : 0d;
                double far = 2d * (found ? deepest + back : projection.FrustumFar);
                _ = projection.SetCameraLocation(projection.CameraLocation + back * projection.CameraZ);
                return Fault.Unless(projection.SetFrustumNearFar(Nearest * far, far), RhinoReason.Declined, far);
            })
            from shown in placed.MapM(static piece => ShownSurface.Of(piece))
            from ground in ShownSurface.Ground(doc, projection)
            let surfaces = (shown.Flatten() + ground.ToSeq()).Map(static (surface, index) => (Number: (uint)index + 1u, Surface: surface)).Strict()
            from worn in surfaces.Bind(static row => Seq(row.Surface.Front, row.Surface.Back)).Distinct().Choose(id => Contents.Live<RenderMaterial>(doc, id)).Strict()
                .MapM(material => WornMaterial.Read(doc, material))
            from cuts in IO.lift(() => view.Viewport.Bind(id => Viewports.With(Some(doc), id, row =>
                    Some(Conversions.Rows(doc.Objects.FindClippingPlanesForViewport(row.Viewport, includeHidden: true))))).IfNone([])
                .Filter(static cut => !cut.ClippingPlaneGeometry.ParticipationListsEnabled).Bind(static cut => DrawingSubject.ClipsOf(cut.ClippingPlaneGeometry))
                .Map(static side => new Plane(side.Origin, side.YAxis, side.XAxis)).Strict())
            select new ShownScene(projection, view.Camera.Pixels, LengthUnit.Scale(doc.ModelUnits, in LengthUnit.Meters), cuts, surfaces, worn.ToFrozenDictionary(static row => row.Id))).OnMainThread;

    internal IO<Seq<MaterialResolution>> Read() {
        double spacing = double.Max(1d, double.Sqrt((double)Pixels.Width * Pixels.Height / Samples));
        Size grid = new(int.CreateChecked(double.Ceiling(Pixels.Width / spacing)), int.CreateChecked(double.Ceiling(Pixels.Height / spacing)));
        Transform screen = Projection.GetXform(CoordinateSystem.World, CoordinateSystem.Screen);
        (bool parallel, Point3d eye, Vector3d back) = (Projection.IsParallelProjection, Projection.CameraLocation, Projection.CameraZ);
        FrozenSet<uint> clear = Surfaces.Filter(row => Worn.GetValueOrDefault(row.Surface.Front) is { IsClear: true }).Map(static row => row.Number).ToFrozenSet();

        return from first in Layer(Surfaces)
               from behind in clear.Count is 0 ? IO.pure(Seq<PictureLayer>()) : Layer(Surfaces.Filter(row => !clear.Contains(row.Number)).Strict()).Map(static layer => Seq(layer))
               let layers = first.Cons(behind)
               from seen in MaterialBake.InBackground(IO.lift(environment => toSeq(Merged(ParallelEnumerable.Range(0, layers.Count * grid.Height)
                   .WithCancellation(environment.Token).SelectMany(at => Merged(Row(at / grid.Height, at % grid.Height, layers))))).Strict()))
               select toSeq(seen.GroupBy(static row => row.Key.Map, static row => row.Value)).Map(static rows => new MaterialResolution(rows.Key.Material, rows.Key.Name, rows.Key.Held) {
                   Pictures = rows.Key.Pictures,
                   Design = rows.Key.Design,
                   Views = [toSeq(rows).Strict()],
               }).Strict();

        IO<PictureLayer> Layer(Seq<(uint Number, ShownSurface Surface)> drawn)
            => DepthReading.Read(new DepthSource.Computed(Projection, drawn.Map(static row => new DepthObject(row.Number, row.Surface.Shape)).Strict(), grid) {
                InwardClippingRegions = Conversions.Present(!Cuts.IsEmpty, Cuts).ToSeq(),
                IncludeTriangles = true,
            }, static reading => from depths in reading.Depths
                                 from ids in reading.Ids
                                 from triangles in reading.Triangles
                                 select new PictureLayer(depths, ids.IfNone(default(ReadOnlyMemory2D<uint>)), triangles.IfNone(default(ReadOnlyMemory2D<uint>))));

        static IEnumerable<KeyValuePair<(WornMap Map, int Across, int Up), ShownRepeat>> Merged(IEnumerable<KeyValuePair<(WornMap Map, int Across, int Up), ShownRepeat>> rows)
            => rows.AggregateBy(static row => row.Key, default(ShownRepeat), static (held, row) => held + row.Value);

        IEnumerable<KeyValuePair<(WornMap Map, int Across, int Up), ShownRepeat>> Row(int depth, int row, Seq<PictureLayer> layers)
            => Enumerable.Range(0, grid.Width).Where(column => layers[depth].Ids.Span[row, column] is not 0u && (depth is 0 || clear.Contains(layers[0].Ids.Span[row, column])))
                .GroupBy(column => (Number: (int)layers[depth].Ids.Span[row, column], Triangle: (int)layers[depth].Triangles.Span[row, column]))
                .SelectMany(hits => Laid(Surfaces[hits.Key.Number - 1].Surface, hits.Key.Triangle).AsEnumerable().SelectMany(laid => hits.Select(column => {
                    (double x, double y) = ((column + 0.5d) * Pixels.Width / grid.Width, (row + 0.5d) * Pixels.Height / grid.Height);
                    double away = parallel ? 1d : layers[depth].Depths.Span[row, column];
                    double across = double.Hypot(laid.Across.X - x * laid.Across.Z, laid.Across.Y - y * laid.Across.Z) / away;
                    double up = double.Hypot(laid.Up.X - x * laid.Up.Z, laid.Up.Y - y * laid.Up.Z) / away;
                    return KeyValuePair.Create((laid.Map, Step(across), Step(up)), new ShownRepeat(across, up, laid.Meters, 1d / ((double)grid.Width * grid.Height)));
                })));

        static int Step(double pixels) => int.CreateSaturating(double.Round(Steps * double.Log2(pixels)));

        Seq<(WornMap Map, Vector3d Across, Vector3d Up, double Meters)> Laid(ShownSurface surface, int index) {
            MeshFace face = surface.Shape.Faces[index];
            Triangle place = new(surface.Shape.Vertices.Point3dAt(face.A), surface.Shape.Vertices.Point3dAt(face.B), surface.Shape.Vertices.Point3dAt(face.C));
            (Vector3d first, Vector3d second) = (place.B - place.A, place.C - place.A);
            bool front = (place.Normal * (parallel ? back : eye - place.A) > 0d) != surface.IsMirrored;
            return Optional(Worn.GetValueOrDefault(front ? surface.Front : surface.Back)).ToSeq().Bind(static worn => worn.Maps).Choose(map => {
                Triangle sheet = map.Local * surface.Chart(map)(index, place);
                (Vector3d along, Vector3d beside) = (sheet.B - sheet.A, sheet.C - sheet.A);
                double turn = along.X * beside.Y - beside.X * along.Y;
                (Vector3d across, Vector3d up) = ((first * beside.Y - second * along.Y) / turn, (second * along.X - first * beside.X) / turn);
                return Conversions.Present(double.Max(across.SquareLength, up.SquareLength) <= Stretched * Vector3d.CrossProduct(across, up).Length,
                    (Map: map, Across: Moved(across), Up: Moved(up), Meters: across.Length * Meters));
            }).Strict();
        }

        Vector3d Moved(Vector3d way) => new(
            screen.M00 * way.X + screen.M01 * way.Y + screen.M02 * way.Z,
            screen.M10 * way.X + screen.M11 * way.Y + screen.M12 * way.Z,
            screen.M30 * way.X + screen.M31 * way.Y + screen.M32 * way.Z);
    }
}
