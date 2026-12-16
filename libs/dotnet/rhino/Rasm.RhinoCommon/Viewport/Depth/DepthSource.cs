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

public readonly record struct DepthObject(uint Id, GeometryBase Geometry, Option<MeshingParameters> Mesh = default);

public closed record DepthSource {
    public sealed record Drawn(ViewportTarget Viewport, Option<Size> Size = default, Option<Rectangle> Region = default) : DepthSource;

    public sealed record Captured(ViewportTarget Viewport, Seq<Step<ZBufferCapture>> Steps) : DepthSource;

    public sealed record Computed(ViewportInfo Projection, Seq<DepthObject> Objects, Size Size) : DepthSource {
        public Seq<Plane> InwardClippingPlanes { get; init; }

        public Option<int> Workers { get; init; }

        public int BandsPerWorker { get; init; } = 4;
    }

    // --- [CAPTURE]

    internal unsafe IO<DepthReading> Open(RhinoDoc doc)
        => this switch {
            Drawn { Viewport: var target, Size: var size, Region: var region } => (
                from sized in IO.lift(Fault.Unless(size.ForAll(static pixels => pixels is { Width: > 0, Height: > 0 }), RhinoReason.OutOfRange, size))
                from row in Viewports.Resolve(doc, target)
                from color in size.Traverse(pixels => Products.Acquired(Products.Of(() => row.View.CaptureToBitmap(pixels, grid: false, worldAxes: false, cplaneAxes: false)))).As()
                from pipeline in IO.lift(Conversions.Required(row.View.DisplayPipeline, subject: row.View.ActiveViewportID))
                let extent = color.Map(static bitmap => bitmap.Size).IfNone(pipeline.FrameSize)
                let area = region.IfNone(new Rectangle(System.Drawing.Point.Empty, extent))
                from fits in IO.lift(Fault.Unless(
                    area is { X: >= 0, Y: >= 0, Width: > 0, Height: > 0 }
                    && area.Width <= extent.Width - area.X
                    && area.Height <= extent.Height - area.Y
                    && (long)area.Width * area.Height <= System.Array.MaxLength, RhinoReason.OutOfRange, (extent, area)))
                from read in IO.lift(Read(row.View.ActiveViewportID, pipeline, extent, area))
                from projection in Products.Acquired(IO.lift(() => new ViewportInfo(row.Viewport) {
                    ScreenPort = new Rectangle(System.Drawing.Point.Empty, extent),
                    FrustumAspect = (double)extent.Width / extent.Height,
                }))
                select new DepthReading(new DepthContent.Grid(new ReadOnlyMemory2D<double>(read.Depths, area.Height, area.Width), None, color, projection) {
                    Origin = area.Location,
                    Range = read.Range,
                }))
                .OnMainThread,
            Captured { Viewport: var target, Steps: var steps } => (
                from row in Viewports.Resolve(doc, target)
                from risky in use(static () => new RiskyAction(nameof(ZBufferCapture)))
                from capture in use(() => new ZBufferCapture(row.Viewport))
                from staged in EditStage.InPlace<ZBufferCapture>().Apply(capture, steps)
                select new DepthReading(new DepthContent.Buffer(capture, row.Viewport.Size)))
                .OnMainThread,
            Computed computed =>
                from valid in IO.lift(Fault.Unless(
                    computed.Size is { Width: > 0, Height: > 0 }
                    && (long)computed.Size.Width * computed.Size.Height <= System.Array.MaxLength
                    && computed.Workers.ForAll(static count => count > 0)
                    && computed.BandsPerWorker > 0, RhinoReason.OutOfRange, (computed.Size, computed.Workers, computed.BandsPerWorker)))
                from scene in Products.Acquired(IO.lift(() => Created(computed)).OnMainThread, static held => IO.lift(() => HostNative.rasm_rhino_depth_scene_destroy((rasm_rhino_depth_scene*)held)))
                from grid in Rendered(scene, computed)
                select new DepthReading(grid),
        };

    private static unsafe Fin<(double[] Depths, Option<(int Hits, double Near, double Far)> Range)> Read(Guid viewport, DisplayPipeline pipeline, Size extent, Rectangle area) {
        float[] buffer = GC.AllocateUninitializedArray<float>(area.Width * area.Height);
        return Native.Value<(float Near, float Far)>(viewport, extremes => {
            fixed (float* pixels = buffer)
                return HostNative.rasm_rhino_depth_read((void*)Interop.NativeNonConstPointer(pipeline), extent.Height, area, pixels, (nuint)buffer.Length, &extremes->Near, &extremes->Far);
        }, pipeline)
            .Map(extremes => (Extremes: extremes, Depths: System.Array.ConvertAll(buffer, static depth => (double)depth)))
            .Map(static held => (held.Depths, Ranged(held.Depths, Some(((double)held.Extremes.Near, (double)held.Extremes.Far)))));
    }

    private static unsafe Fin<nint> Created(Computed computed)
        => Native.Value<nint>(typeof(Computed), scene => {
            fixed (rasm_rhino_mesh_parameters* meshing = computed.Objects.Map(static entry => entry.Mesh.Map(Native.Meshing).IfNone(default(rasm_rhino_mesh_parameters))).ToArray()) {
                nint fields = (nint)meshing;
                fixed (rasm_rhino_depth_object* objects = computed.Objects.Select((entry, index) => new rasm_rhino_depth_object {
                    geometry = (void*)Interop.NativeGeometryConstPointer(entry.Geometry),
                    mesh_parameters = entry.Mesh.IsSome ? (rasm_rhino_mesh_parameters*)fields + index : null,
                    id = entry.Id,
                }).ToArray())
                fixed (Plane* planes = computed.InwardClippingPlanes.AsSpan())
                    return HostNative.rasm_rhino_depth_scene_create(
                        (void*)Interop.NativeNonConstPointer(computed.Projection), (uint)computed.Size.Width, (uint)computed.Size.Height,
                        objects, (nuint)computed.Objects.Count, planes, (nuint)computed.InwardClippingPlanes.Count, (rasm_rhino_depth_scene**)scene);
            }
        }, computed);

    private static IO<DepthContent> Rendered(nint scene, Computed computed)
        => IO.liftVAsync(async environment => {
            int workers = computed.Workers.IfNone(System.Environment.ProcessorCount);
            int bands = workers is 1 ? 1 : (int)long.Min((long)workers * computed.BandsPerWorker, computed.Size.Height);
            double[] depths = GC.AllocateUninitializedArray<double>(computed.Size.Width * computed.Size.Height);
            uint[] ids = GC.AllocateUninitializedArray<uint>(depths.Length);
            await Parallel.ForEachAsync(Enumerable.Range(0, bands), new ParallelOptions { CancellationToken = environment.Token, MaxDegreeOfParallelism = workers }, (band, token) => {
                token.ThrowIfCancellationRequested();
                int top = (int)((long)computed.Size.Height * band / bands);
                int bottom = (int)((long)computed.Size.Height * (band + 1) / bands);
                Band(scene, computed.Size, top, bottom - top, depths, ids).ThrowIfFail();
                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
            return (DepthContent)new DepthContent.Grid(
                new ReadOnlyMemory2D<double>(depths, computed.Size.Height, computed.Size.Width),
                Some(new ReadOnlyMemory2D<uint>(ids, computed.Size.Height, computed.Size.Width)),
                None,
                computed.Projection) { Range = Ranged(depths, None) };
        });

    private static unsafe Fin<Unit> Band(nint scene, Size size, int top, int rows, double[] depths, uint[] ids)
        => Native.Value<Unit>((size, top, rows), _ => {
            fixed (double* depth = depths.AsSpan(size.Width * top, size.Width * rows))
            fixed (uint* hits = ids.AsSpan(size.Width * top, size.Width * rows))
                return HostNative.rasm_rhino_depth_scene_render((rasm_rhino_depth_scene*)scene, (uint)top, (uint)rows, depth, hits, (nuint)size.Width * (nuint)rows);
        });

    private static Option<(int Hits, double Near, double Far)> Ranged(double[] depths, Option<(double Near, double Far)> stored)
        => depths.Aggregate(
                (Hits: 0, Near: double.PositiveInfinity, Far: double.NegativeInfinity),
                static (held, depth) => depth switch {
                    < 1d and > double.NegativeInfinity => (held.Hits + 1, double.Min(held.Near, depth), double.Max(held.Far, depth)),
                    _ => held,
                }) switch {
            { Hits: 0 } => None,
                    var (hits, near, far) => Some((hits, stored.Map(static extremes => extremes.Near).IfNone(near), stored.Map(static extremes => extremes.Far).IfNone(far))),
                };
}
