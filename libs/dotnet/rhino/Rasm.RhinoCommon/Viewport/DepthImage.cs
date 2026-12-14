using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct DepthObject(uint Id, GeometryBase Geometry);

public sealed record DepthScene(ViewportInfo Projection, Seq<DepthObject> Objects) {
    public Seq<Plane> InwardClippingPlanes { get; init; }
}

public sealed record DepthImage(ReadOnlyMemory2D<double> Depth, ReadOnlyMemory2D<uint> Ids) {

    // --- [RENDERING]

    private const int BandsPerWorker = 4;

    [SupportedOSPlatform("macos")]
    public static IO<DepthImage> Render(DepthScene scene, Size extent, int? workers = null)
        => (from valid in IO.lift(() => Fault.Unless(extent is { Width: > 0, Height: > 0 }
             && (long)extent.Width * extent.Height <= System.Array.MaxLength && workers is null or > 0, RhinoReason.OutOfRange, (extent, workers)))
            from snapshot in Products.Acquired(IO.lift(() => Capture(scene, extent)).OnUiThread(), static held => IO.lift(() => Release(held)))
            from rendered in Rasterize(snapshot, extent, workers ?? System.Environment.ProcessorCount)
            select rendered).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<DepthImage> Rasterize(nint scene, Size extent, int workers)
        => IO.liftVAsync(async environment => {
            int bands = workers is 1 ? 1 : (int)long.Min((long)workers * BandsPerWorker, extent.Height);
            double[] depths = GC.AllocateUninitializedArray<double>(extent.Width * extent.Height);
            uint[] ids = GC.AllocateUninitializedArray<uint>(depths.Length);
            await Parallel.ForEachAsync(Enumerable.Range(0, bands), new ParallelOptions { CancellationToken = environment.Token, MaxDegreeOfParallelism = workers }, (band, token) => {
                token.ThrowIfCancellationRequested();
                int top = (int)((long)extent.Height * band / bands);
                int bottom = (int)((long)extent.Height * (band + 1) / bands);
                RenderBand(scene, extent, top, bottom - top, depths, ids).ThrowIfFail();
                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
            return new DepthImage(new(depths, extent.Height, extent.Width), new(ids, extent.Height, extent.Width));
        });

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<nint> Capture(DepthScene scene, Size extent) {
        rasm_rhino_depth_object[] objects = [.. scene.Objects.Map(static entry => new rasm_rhino_depth_object {
            geometry = (void*)Interop.NativeGeometryConstPointer(entry.Geometry),
            id = entry.Id,
        })];
        rasm_rhino_depth_scene* snapshot = null;
        fixed (rasm_rhino_depth_object* geometry = objects)
        fixed (Plane* planes = scene.InwardClippingPlanes.AsSpan()) {
            rasm_rhino_status status = NativeMethods.rasm_rhino_depth_scene_create((void*)Interop.NativeNonConstPointer(scene.Projection), (uint)extent.Width, (uint)extent.Height,
                geometry, (nuint)objects.Length, planes, (nuint)scene.InwardClippingPlanes.Count, &snapshot);
            GC.KeepAlive(scene);
            return status.ToFin(typeof(DepthScene), (nint)snapshot);
        }
    }

    [SupportedOSPlatform("macos")]
    private static unsafe void Release(nint scene) => NativeMethods.rasm_rhino_depth_scene_destroy((rasm_rhino_depth_scene*)scene);

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> RenderBand(nint scene, Size extent, int top, int rows, double[] depths, uint[] ids) {
        int start = extent.Width * top;
        int count = extent.Width * rows;
        fixed (double* depth = depths.AsSpan(start, count))
        fixed (uint* hits = ids.AsSpan(start, count))
            return NativeMethods.rasm_rhino_depth_image_render((rasm_rhino_depth_scene*)scene, (uint)top, (uint)rows, depth, hits, (nuint)count).ToFin((extent, top, rows), unit);
    }
}
