using System.ComponentModel;
using System.IO.Hashing;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Models {

    // --- [SURFACES]

    [Description("Every surface of a model or a terrain in one drawing, whose planes stand in the order of their roles")]
    internal static Fin<Work> Encode(SurfacePlane plane, PixelExtent extent)
        => plane.Source switch {
            Model model => Sectioned(model).Map(_ => Planes((Model: model, plane.Camera), extent, MTLTextureUsage.RenderTarget, static (scope, seen) => ModelRows.Of(scope.Renderer, seen.Model)
                .Map(scope.Stream.Resources.Hold).Map(rows => Modeled(seen.Model, seen.Camera, rows)))),
            Terrain terrain => Planes((Terrain: terrain, plane.Camera), extent, MTLTextureUsage.ShaderWrite, static (scope, seen) => scope.Stands(seen.Terrain.Heights)
                .Map(cells => PlannedOperation.Of(nameof(Planners.viewport_terrain_plan), _ => Stated(seen.Terrain, seen.Terrain.Place, seen.Camera, cells),
                    Seq(viewport_terrain_role.positions, viewport_terrain_role.normals, viewport_terrain_role.identities), [(viewport_terrain_role.heights, seen.Terrain.Heights)]))),
        };

    internal static Fin<Unit> Sectioned(Model model) => Sectioned(model.Section);

    internal static Fin<Unit> Sectioned(Option<ModelSection> cut)
        => Fault.Unless(cut.ForAll(static section => section.Planes.Count <= InternalMetalTypes.viewport_section_most_planes), ImagingReason.Miscounted, cut);

    private static Work Planes<T>(T state, PixelExtent extent, MTLTextureUsage usage, Func<CommandScope, T, Fin<PlannedOperation>> stated)
        => new Work.Render(hash => hash.Appended((new XxHash128(), []), (state, extent)), (scope, _) =>
            from operation in IO.lift(() => stated(scope, state))
            from planes in operation.Written.Map(static (_, place) => (SurfaceRole)place).MapM(role => IO.lift(() => scope.Renderer.Textures.Leased(new TextureShape(extent, role switch {
                SurfaceRole.Positions => MTLPixelFormat.RGBA32Float,
                SurfaceRole.Normals or SurfaceRole.Colors => MTLPixelFormat.RGBA16Float,
                SurfaceRole.Identities => MTLPixelFormat.RG32Uint,
            }, usage | MTLTextureUsage.ShaderRead)).Map(scope.Stream.Resources.Hold)))
            from drawn in scope.Record(operation, extent, planes.Map(static plane => new PlannedSource(Some(plane.Texture))).Strict())
            select new Made(planes.Map(static plane => new RunOutput(plane)).Strict()), CacheOutput: false);

    private static unsafe PlannedOperation Modeled(Model model, Camera camera, ModelRows rows)
        => PlannedOperation.Of(nameof(Planners.viewport_model_plan), pins => Stated(model, camera, rows, pins), toSeq(Range(0, model.Tinted ? 4 : 3))
            .Map(static plane => (SurfaceRole)plane is SurfaceRole.Colors ? viewport_model_role.colors : (viewport_model_role)plane).Strict(), Placed(rows)) with { Reached = rows.Reached };

    private static Seq<(viewport_model_role Role, PlannedSource Source)> Placed(ModelRows rows) => [(viewport_model_role.bodies, new PlannedSource(KernelRows.Of<viewport_body>(rows.Bodies)))];

    [Description("Bodies of like size draw together, the largest first, as a draw takes as many triangles as the largest of its bodies has")]
    private static unsafe viewport_model Stated(Model model, Camera camera, ModelRows rows, PinnedMemory pins) {
        Seq<(int Size, Seq<uint> Bodies)> sizes = toSeq(rows.Bodies.Index().Where(static row => row.Item.count > 0u).GroupBy(static row => (int)uint.Log2(row.Item.count), static row => (uint)row.Index)
            .OrderByDescending(static size => size.Key)).Map(static size => (size.Key, toSeq(size).Strict())).Strict();
        viewport_batch[] batches = [.. sizes.Zip(sizes.Scan(0u, static (first, size) => first + (uint)size.Bodies.Count)).Map(row => {
            Seq<viewport_body> bodies = row.First.Bodies.Map(at => rows.Bodies[at]).Strict();
            return new viewport_batch {
                first = row.Second, count = (uint)bodies.Count, triangles = bodies.Map(static body => body.count).Max(0u),
                work = bodies.Fold(viewport_batch_flags.faces, static (work, body) => work | body.fill switch {
                    viewport_fill.solid => viewport_batch_flags.solids,
                    viewport_fill.enclosed or viewport_fill.below => viewport_batch_flags.curves,
                    _ => viewport_batch_flags.none,
                }),
            };
        })];
        uint[] shown = [.. sizes.Bind(static size => size.Bodies)];
        return new() {
            section = Cut(model, camera), bodies = (uint)rows.Bodies.Length, shown = pins.Of<uint>(shown), shown_count = (uint)shown.Length,
            batches = pins.Of<viewport_batch>(batches), batch_count = (uint)batches.Length,
        };
    }

    internal static viewport_section Cut(Model model, Camera camera)
        => new() {
            camera = camera.Metric() with { depth = DepthRange.Around(camera, model.Bounds.IfNone((-Vector3.One, Vector3.One))).Parameters(camera.Lens) },
            tolerance = model.Section.Map(static section => (float)section.Tolerance.Meters).IfNone(0f), cut = Cut(model.Section, model.Place),
        };

    internal static viewport_cut Cut(Option<ModelSection> section, (double X, double Y, double Z) origin) {
        Seq<ScenePlane> planes = section.Map(static held => held.Planes).IfNone([]);
        viewport_cut cut = new() { count = (uint)planes.Count, notched = section.Exists(static held => held.Notched).Flag };
        planes.Map(plane => Surfaces.Placed(plane, origin)).ToArray().CopyTo(cut.planes);
        return cut;
    }

    // --- [LAYERS]

    [Description("Lays a see-through model over a picture, which the library draws on in place")]
    internal static Fin<Work> Layered(SurfacePicture drawn, ModelLayers layers, PixelExtent extent)
        => from scene in drawn.Scene.ToFin(Fault.Of(ImagingReason.Missing, nameof(SurfacePicture.Scene)))
           from sectioned in Sectioned(layers.Model)
           select Work.Transform(scene, (drawn.View, Layers: layers, Extent: extent), static (scope, held, source, destination) =>
               from copied in scope.Copy(source, destination)
               from operation in IO.lift(() => Laid(scope, held.View, held.Layers))
               from laid in scope.Record(operation, held.Extent, destination)
               select unit, static (held, _) => held.Extent);

    private static unsafe Fin<PlannedOperation> Laid(CommandScope scope, ViewSurface view, ModelLayers layers) {
        Model model = layers.Model with { Origin = Some(view.Origin) };
        return ModelRows.Of(scope.Renderer, model).Map(scope.Stream.Resources.Hold).Map(rows => PlannedOperation.Of(nameof(Planners.viewport_model_plan), pins => Stated(model, view.Camera, rows, pins) with {
            layers = pins.Of<viewport_layers>(new[] { Stated(layers, view) }),
            colors = pins.Of<Vector4>(model.Colors.Map(view.Working.Linear).ToArray()),
        }, viewport_model_role.picture, Placed(rows).Add((viewport_model_role.nearest, layers.Nearest))) with { Reached = rows.Reached });
    }

    private static viewport_layers Stated(ModelLayers layers, ViewSurface view)
        => new() {
            tint = view.Working.Linear(layers.Tint), facing = layers.Facing, rim = layers.Rim, focus = layers.Focus.Map(static focus => focus.First).IfNone(0u),
            focused = layers.Focus.Map(static focus => focus.Count).IfNone(uint.MaxValue), others = layers.Others, hidden = layers.Hidden, fade = Meters(layers.Fade), bias = layers.Bias,
            stain = Meters(layers.Stain), ordered = (uint)layers.Ordered, falloff = layers.Falloff, rest = layers.Rest, colors = (uint)layers.Model.Colors.Count,
        };

    private static float Meters(Option<UnitsNet.Length> length) => length.Map(static held => (float)held.Meters).IfNone(float.PositiveInfinity);

    // --- [TERRAIN]

    [Description("Sun and sky that reach a view past a terrain")]
    internal static unsafe viewport_terrain_view Exposed(ViewSurface view, SurfaceReading.Exposure exposure, IMTLTexture cells, PinnedMemory pins)
        => Stated(exposure.Ground, view.Origin, view.Camera, cells) with {
            suns = pins.Of<viewport_sun>(exposure.Suns.Map(static sun => new viewport_sun { direction = Vector3.Normalize(sun.Toward), light = sun.Light }).ToArray()),
            exposure = new viewport_exposure {
                camera = view.Camera.Metric(), up = Vector3.Normalize(exposure.Up), suns = (uint)exposure.Suns.Count, rim = float.Cos((float)exposure.Radius.Radians), falloff = exposure.Falloff,
                reading = exposure.Share switch {
                    ExposureShare.Received => viewport_exposure_reading.received,
                    ExposureShare.Arrived => viewport_exposure_reading.share,
                    ExposureShare.Shaded => viewport_exposure_reading.shade,
                },
                rays = (uint)exposure.Rays, contrast = exposure.Contrast, lift = (float)exposure.Lift.Meters, reach = (float)exposure.Reach.Meters, mask = byte.MaxValue,
            },
        };

    private static viewport_terrain_view Stated(Terrain terrain, (double X, double Y, double Z) origin, Camera camera, IMTLTexture cells)
        => new() {
            terrain = new viewport_terrain {
                camera = camera.Metric(), plane = Surfaces.Placed(terrain.Plane, origin), cell = new Vector2((float)terrain.Width.Meters / cells.Width, (float)terrain.Length.Meters / cells.Height),
                rise = (float)terrain.Rise.Meters, steps = (uint)terrain.Steps, identity = new viewport_identity { @object = terrain.Object, material = terrain.Material },
            },
            columns = (uint)cells.Width, rows = (uint)cells.Height, mapped = terrain.Mapped ? 1u : 0u,
        };
}
