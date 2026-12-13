using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.Rhino.Viewport;

// --- [MODELS] --------------------------------------------------------------------------

/// <summary>Geometry to draw with a caller-supplied, nonzero pixel ID.</summary>
public readonly record struct DepthObject(uint Id, GeometryBase Geometry);

/// <summary>Offscreen geometry and projection. Supports meshes, Breps, extrusions, surfaces, SubDs, curves, points, and point clouds.</summary>
public sealed record DepthScene(ViewportInfo Projection, Seq<DepthObject> Objects) {
    /// <summary>Clipping planes whose normals point into the visible region.</summary>
    public Seq<Plane> InwardClippingPlanes { get; init; }
}

/// <summary>Camera-space depths in model units and object IDs, with row zero at the top. A missed pixel has ID zero and positive-infinite depth.</summary>
public sealed record DepthImage(ReadOnlyMemory2D<double> Depth, ReadOnlyMemory2D<uint> Ids) {

    // --- [RENDERING]

    /// <summary>Snapshots the supplied geometry on Rhino's UI thread, then rasterizes independent image bands.</summary>
    [SupportedOSPlatform("macos")]
    public static IO<DepthImage> Render(DepthScene scene, Size extent, int? workers = null) =>
        (from valid in IO.lift(() => Fault.Unless(extent is { Width: > 0, Height: > 0 }
             && (long)extent.Width * extent.Height <= System.Array.MaxLength && workers is null or > 0, RhinoReason.OutOfRange, (extent, workers)))
         from snapshot in Products.Acquired(IO.lift(() => Capture(scene)).OnUiThread(), static held => IO.lift(() => Release(held)))
         from rendered in Rasterize(snapshot, extent, int.Min(workers ?? System.Environment.ProcessorCount, extent.Height))
         select rendered).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<DepthImage> Rasterize(nint scene, Size extent, int bands) =>
        IO.liftVAsync(async environment => {
            double[] depths = GC.AllocateUninitializedArray<double>(extent.Width * extent.Height);
            uint[] ids = GC.AllocateUninitializedArray<uint>(depths.Length);
            await Parallel.ForEachAsync(Enumerable.Range(0, bands), new ParallelOptions { CancellationToken = environment.Token, MaxDegreeOfParallelism = bands }, (band, token) => {
                token.ThrowIfCancellationRequested();
                int top = (int)((long)extent.Height * band / bands);
                int bottom = (int)((long)extent.Height * (band + 1) / bands);
                RenderBand(scene, extent, top, bottom - top, depths, ids).ThrowIfFail();
                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
            return new DepthImage(new(depths, extent.Height, extent.Width), new(ids, extent.Height, extent.Width));
        });

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<nint> Capture(DepthScene scene) {
        DepthObject[] owners = [.. scene.Objects];
        rasm_rhino_depth_object[] objects = [.. owners.Select(static entry => new rasm_rhino_depth_object {
            geometry = (void*)Interop.NativeGeometryConstPointer(entry.Geometry),
            id = entry.Id,
        })];
        Plane[] clipping = [.. scene.InwardClippingPlanes];
        rasm_rhino_depth_scene* snapshot = null;
        fixed (rasm_rhino_depth_object* geometry = objects)
        fixed (Plane* planes = clipping) {
            rasm_rhino_status status = NativeMethods.rasm_rhino_depth_scene_create((void*)Interop.NativeNonConstPointer(scene.Projection), geometry, (nuint)objects.Length,
                planes, (nuint)clipping.Length, &snapshot);
            GC.KeepAlive(scene.Projection);
            GC.KeepAlive(owners);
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
            return NativeMethods.rasm_rhino_depth_image_render((rasm_rhino_depth_scene*)scene, (uint)extent.Width, (uint)extent.Height,
                (uint)top, (uint)rows, depth, hits, (nuint)count).ToFin((extent, top, rows), unit);
    }
}
