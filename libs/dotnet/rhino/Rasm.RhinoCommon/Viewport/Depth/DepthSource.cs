using System.Drawing;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Depth;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DepthObject(uint Id, GeometryBase Geometry, Option<MeshingParameters> Mesh = default);

public closed record DepthSource {
    public sealed record Drawn(ViewportTarget Viewport, Option<Size> Size = default, Option<Rectangle> Region = default) : DepthSource;

    public sealed record Captured(ViewportTarget Viewport, Seq<Step<ZBufferCapture>> Steps) : DepthSource;

    public sealed record Computed(ViewportInfo Projection, Seq<DepthObject> Objects, Size Size) : DepthSource {
        public Seq<Plane> InwardClippingPlanes { get; init; }

        public Option<int> Workers { get; init; }

        public int BandsPerWorker { get; init; } = 4;
    }

    // --- [CAPTURE]

    internal IO<DepthReading> Open(RhinoDoc doc)
        => this switch {
            Drawn { Viewport: var target, Size: var size, Region: var region } => (
                from valid in IO.lift(Fault.Unless(size.ForAll(Fits), RhinoReason.OutOfRange, size))
                from row in Viewports.Resolve(doc, target)
                from color in size.Traverse(pixels => Scopes.Acquired(Calls.Of(() => row.View.CaptureToBitmap(pixels, grid: false, worldAxes: false, cplaneAxes: false)))).As()
                from pipeline in IO.lift(Conversions.Required(row.View.DisplayPipeline, subject: row.View.ActiveViewportID))
                let extent = color.Map(static bitmap => bitmap.Size).IfNone(() => pipeline.FrameSize)
                let area = region.IfNone(new Rectangle(System.Drawing.Point.Empty, extent))
                from inside in IO.lift(Fault.Unless(
                    area is { X: >= 0, Y: >= 0 } && Fits(area.Size)
                        && (long)area.X + area.Width <= extent.Width && (long)area.Y + area.Height <= extent.Height,
                    RhinoReason.OutOfRange, (extent, area)))
                from projection in use(() => new ViewportInfo(row.Viewport) { FrustumAspect = (double)extent.Width / extent.Height })
                from placed in Calls.Accepted(() => projection.SetScreenPort(new Rectangle(System.Drawing.Point.Empty, extent), 0, 1))
                let world = projection.GetXform(CoordinateSystem.Screen, CoordinateSystem.World)
                from mapped in IO.lift(Fault.Unless(world.IsValid, RhinoReason.Invalid, extent))
                from read in IO.lift(() => Read(row.Viewport.Id, pipeline, extent, area))
                select new DepthReading(area, read.Depths, static depth => depth is >= 0d and < 1d,
                    (pixel, depth) => world * new Point3d(pixel.X + 0.5d, pixel.Y + 0.5d, depth), color: color, limits: Some(read.Limits)))
                .OnMainThread,
            Captured { Viewport: var target, Steps: var steps } => (
                from row in Viewports.Resolve(doc, target)
                let size = row.Viewport.Size
                from valid in IO.lift(Fault.Unless(Fits(size), RhinoReason.OutOfRange, size))
                from risky in use(static () => new RiskyAction(nameof(ZBufferCapture)))
                from capture in use(() => new ZBufferCapture(row.Viewport))
                from staged in EditStage.InPlace<ZBufferCapture>().Apply(capture, steps)
                select new DepthReading(staged, size)).OnMainThread,
            Computed computed =>
                from valid in IO.lift(Fault.Unless(Fits(computed.Size) && computed.Workers.ForAll(static count => count > 0) && computed.BandsPerWorker > 0,
                    RhinoReason.OutOfRange, (computed.Size, computed.Workers, computed.BandsPerWorker)))
                from projection in use(IO.lift(() => new ViewportInfo(computed.Projection)).OnMainThread)
                let area = new Rectangle(System.Drawing.Point.Empty, computed.Size)
                from placed in Calls.Accepted(() => projection.SetScreenPort(area, 0, 1))
                let distances = new Interval(projection.FrustumNear, projection.FrustumFar)
                from rendered in Rendered(computed, projection)
                select new DepthReading(area, rendered.Depths, double.IsFinite,
                    (pixel, depth) => projection.GetFrustumLine(pixel.X + 0.5d, pixel.Y + 0.5d).PointAt(distances.NormalizedParameterAt(depth)),
                    ids: Some(new ReadOnlyMemory2D<uint>(rendered.Ids, area.Height, area.Width))),
        };

    private static bool Fits(Size size) => size is { Width: > 0, Height: > 0 } && (long)size.Width * size.Height <= System.Array.MaxLength;

    private static unsafe Fin<(double[] Depths, (double Near, double Far) Limits)> Read(Guid viewport, DisplayPipeline pipeline, Size extent, Rectangle area) {
        float[] buffer = GC.AllocateUninitializedArray<float>(area.Width * area.Height);
        return Native.Value<(float Near, float Far)>(viewport, extremes => {
            fixed (float* pixels = buffer)
                return HostNative.rhino_depth_read((void*)Interop.NativeNonConstPointer(pipeline), extent.Height, area, pixels,
                    (nuint)buffer.Length, &extremes->Near, &extremes->Far);
        }, pipeline).Map(extremes => (System.Array.ConvertAll(buffer, static depth => (double)depth), ((double)extremes.Near, (double)extremes.Far)));
    }

    // --- [SCENES]

    private static unsafe Fin<nint> Created(Computed computed, ViewportInfo projection)
        => Native.Value<nint>(typeof(Computed), scene => {
            fixed (rhino_mesh_parameters* meshing = computed.Objects.Map(static entry => entry.Mesh.Map(Native.Meshing).IfNone(default(rhino_mesh_parameters))).ToArray()) {
                nint fields = (nint)meshing;
                fixed (rhino_depth_object* objects = computed.Objects.Select((entry, index) => new rhino_depth_object {
                    geometry = (void*)Interop.NativeGeometryConstPointer(entry.Geometry),
                    mesh_parameters = entry.Mesh.IsSome ? (rhino_mesh_parameters*)fields + index : null,
                    id = entry.Id,
                }).ToArray())
                fixed (Plane* planes = computed.InwardClippingPlanes.AsSpan())
                    return HostNative.rhino_depth_scene_create(
                        (void*)Interop.NativeNonConstPointer(projection), (uint)computed.Size.Width, (uint)computed.Size.Height,
                        objects, (nuint)computed.Objects.Count, planes, (nuint)computed.InwardClippingPlanes.Count, (rhino_depth_scene**)scene);
            }
        }, computed, projection);

    private static unsafe IO<(double[] Depths, uint[] Ids)> Rendered(Computed computed, ViewportInfo projection)
        => Scopes.Acquired(IO.lift(() => Created(computed, projection)).OnMainThread,
            static scene => IO.lift(() => HostNative.rhino_depth_scene_destroy((rhino_depth_scene*)scene)))
            .Bind(scene => Bands(scene, computed))
            .Bracket();

    private static IO<(double[] Depths, uint[] Ids)> Bands(nint scene, Computed computed)
        => IO.liftVAsync(async environment => {
            Size size = computed.Size;
            int workers = int.Min(computed.Workers.IfNone(System.Environment.ProcessorCount), size.Height);
            int bands = workers is 1 ? 1 : (int)long.Min((long)workers * computed.BandsPerWorker, size.Height);
            double[] depths = GC.AllocateUninitializedArray<double>(size.Width * size.Height);
            uint[] ids = GC.AllocateUninitializedArray<uint>(depths.Length);
            Fin<Unit>[] outcomes = new Fin<Unit>[bands];
            await Parallel.ForAsync(0, bands, new ParallelOptions { CancellationToken = environment.Token, MaxDegreeOfParallelism = workers }, (band, token) => {
                token.ThrowIfCancellationRequested();
                int top = (int)((long)size.Height * band / bands);
                int bottom = (int)((long)size.Height * (band + 1) / bands);
                outcomes[band] = Band(scene, size, top, bottom - top, depths, ids);
                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
            return toSeq(outcomes).Traverse(identity).As().Map(_ => (Depths: depths, Ids: ids));
        }).Bind(static result => IO.lift(result));

    private static unsafe Fin<Unit> Band(nint scene, Size size, int top, int rows, double[] depths, uint[] ids)
        => Native.Value<Unit>((size, top, rows), _ => {
            fixed (double* depth = depths.AsSpan(size.Width * top, size.Width * rows))
            fixed (uint* hits = ids.AsSpan(size.Width * top, size.Width * rows))
                return HostNative.rhino_depth_scene_render((rhino_depth_scene*)scene, (uint)top, (uint)rows, depth, hits, (nuint)size.Width * (nuint)rows);
        });
}
