using System.Drawing;
using System.Drawing.Imaging;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Depth;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DepthObject(uint Id, GeometryBase Geometry, Option<MeshingParameters> Mesh = default);

public closed record DepthSource {
    public sealed record Drawn(ViewportTarget Viewport, Option<Size> Size = default, Option<Rectangle> Region = default) : DepthSource {
        private readonly bool? _includeColor;

        public bool IncludeColor {
            get => _includeColor ?? Size.IsSome;
            init => _includeColor = value;
        }
    }

    public sealed record Captured(ViewportTarget Viewport, Seq<Step<ZBufferCapture>> Steps, Option<Rectangle> Region = default) : DepthSource;

    public sealed record Computed(ViewportInfo Projection, Seq<DepthObject> Objects, Size Size) : DepthSource {
        /// <summary>Convex regions, each bounded by inward-facing planes. Geometry can fall inside any region.</summary>
        public Seq<Seq<Plane>> InwardClippingRegions { get; init; }

        public Option<int> Workers { get; init; }

        public int BandsPerWorker { get; init; } = 4;
    }

    // --- [CAPTURE]

    internal IO<DepthReading> Open(RhinoDoc doc)
        => this switch {
            Drawn { Viewport: var target, Size: var size, Region: var region, IncludeColor: var color } => (
                from valid in IO.lift(Fault.Unless(size.ForAll(Fits) && region.ForAll(area => Fits(area.Size)
                    && area.X >= 0 && area.Y >= 0 && Viewports.ContainsPixels(area)
                    && size.ForAll(extent => new Rectangle(System.Drawing.Point.Empty, extent).Contains(area))), RhinoReason.OutOfRange, (size, region)))
                from row in Viewports.Resolve(doc, target)
                from read in Scopes.Acquired(IO.lift(() => Read(doc.RuntimeSerialNumber, row.Id, region, size, color)),
                    static reading => reading.Picture.Bind(static color => color.Match(Some: bitmap => IO.lift(bitmap.Dispose), None: () => unitIO)))
                select read)
                .OnMainThread,
            Captured { Viewport: var target, Steps: var steps, Region: var region } => (
                from row in Viewports.Resolve(doc, target)
                let size = row.Viewport.Size
                let frame = new Rectangle(System.Drawing.Point.Empty, size)
                let area = region.IfNone(frame)
                from valid in IO.lift(Fault.Unless(Fits(size) && Fits(area.Size) && Viewports.ContainsPixels(area) && frame.Contains(area),
                    RhinoReason.OutOfRange, (size, area)))
                from risky in use(static () => new RiskyAction(nameof(ZBufferCapture)))
                from capture in use(() => new ZBufferCapture(row.Viewport))
                from staged in EditStage.InPlace<ZBufferCapture>().Apply(capture, steps)
                select new DepthReading(staged, size, area)).OnMainThread,
            Computed computed =>
                from valid in IO.lift(Fault.Unless(Fits(computed.Size) && computed.Workers.ForAll(static count => count > 0) && computed.BandsPerWorker > 0,
                    RhinoReason.OutOfRange, (computed.Size, computed.Workers, computed.BandsPerWorker)))
                from projection in use(IO.lift(() => new ViewportInfo(computed.Projection)).OnMainThread)
                let area = new Rectangle(System.Drawing.Point.Empty, computed.Size)
                from unproject in IO.lift(() => Unproject(projection, area)).OnMainThread
                from held in computed.Objects.MapM(entry => entry.Geometry.IsDocumentControlled
                    ? Scopes.Acquired(Calls.Of<GeometryBase>(entry.Geometry.Duplicate)).Map(copy => entry with { Geometry = copy })
                    : IO.pure(entry)).OnMainThread
                from rendered in Rendered(computed with { Objects = held }, projection)
                select new DepthReading(area, computed.Size, DepthCoordinates.CameraDistance, rendered.Depths, double.IsFinite, unproject,
                    ids: Some(new ReadOnlyMemory2D<uint>(rendered.Ids, area.Height, area.Width))),
        };

    private static Fin<Func<System.Drawing.Point, double, Point3d>> Unproject(ViewportInfo projection, Rectangle area)
        => from placed in Fault.Unless(projection.SetScreenPort(area, 0, 1), RhinoReason.Invalid, area)
           let world = projection.GetXform(CoordinateSystem.Screen, CoordinateSystem.World)
           let near = projection.FrustumNear
           from valid in Fault.Unless(world.IsValid && near is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, area)
           let eye = projection.CameraLocation
           let forward = -projection.CameraZ
           let perspective = projection.IsPerspectiveProjection
           select (Func<System.Drawing.Point, double, Point3d>)((pixel, depth) => {
               Point3d point = world * new Point3d(pixel.X + 0.5d, pixel.Y + 0.5d, 0d);
               return perspective ? eye + (point - eye) * (depth / near) : point + forward * (depth - near);
           });

    private static bool Fits(Size size) => size is { Width: > 0, Height: > 0 } && (long)size.Width * size.Height <= System.Array.MaxLength;

    private static unsafe Fin<DepthReading> Read(uint document, Guid viewport, Option<Rectangle> region, Option<Size> size, bool color)
        => Native.Sent(region, area => Native.Rows<rhino_depth_frame, Fin<DepthReading>>(
            viewport, frame => Decoded(frame, size, color), sink => HostNative.rhino_depth_view_read(document, viewport, area, color, *sink)))
            .Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, viewport)))
            .Bind(static sample => sample);

    private static unsafe Fin<DepthReading> Decoded(rhino_depth_frame frame, Option<Size> size, bool color) {
        Rectangle area = frame.area;
        Transform world = frame.pixel_to_world;
        Size extent = new(frame.frame_width, frame.frame_height);
        return from valid in Fault.Unless(Fits(area.Size) && world.IsValid && frame.bottom_up is not null, RhinoReason.Invalid, area)
               from matched in Fault.Unless(size.ForAll(expected => expected == extent) && color == (frame.color is not null), RhinoReason.Mismatched, extent)
               let depths = Copied(frame.bottom_up, area.Width, area.Height)
               from bitmap in frame.color is null ? Option<Bitmap>.None : PixelView.Read(*frame.color, ColorBitmap).Map(Some)
               select new DepthReading(area, extent, DepthCoordinates.Buffer, depths, DepthReading.DrawnHit,
                   (pixel, depth) => world * new Point3d(pixel.X + 0.5d, pixel.Y + 0.5d, depth), color: bitmap);
    }

    private static unsafe Bitmap ColorBitmap(PixelView source) {
        Bitmap bitmap = new(source.Size.Width, source.Size.Height, PixelFormat.Format32bppArgb);
        try {
            BitmapData locked = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, source.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat);
            try {
                foreach (int y in Enumerable.Range(0, source.Size.Height)) {
                    ReadOnlySpan<byte> row = source.Row(y);
                    row.CopyTo(new Span<byte>((void*)(locked.Scan0 + (nint)y * locked.Stride), row.Length));
                }
            } finally {
                bitmap.UnlockBits(locked);
            }

            return bitmap;
        } catch {
            bitmap.Dispose();
            throw;
        }
    }

    private static unsafe double[] Copied(float* source, int width, int height) {
        double[] depths = GC.AllocateUninitializedArray<double>(width * height);
        for (int row = 0; row < height; row++) {
            ReadOnlySpan<float> input = new(source + (height - 1 - row) * width, width);
            Span<double> output = depths.AsSpan(row * width, width);
            for (int column = 0; column < width; column++)
                output[column] = input[column];
        }

        return depths;
    }

    // --- [SCENES]

    private static unsafe Fin<nint> Created(Computed computed, ViewportInfo projection)
        => Native.Value<nint>(typeof(Computed), scene => {
            Seq<Seq<Plane>> regions = computed.InwardClippingRegions;
            Plane[] sides = [.. regions.Bind(static region => region)];
            fixed (Plane* planes = sides)
            fixed (rhino_mesh_parameters* meshing = computed.Objects.Map(static entry => entry.Mesh.Map(Native.Meshing).IfNone(default(rhino_mesh_parameters))).ToArray()) {
                nint fields = (nint)meshing;
                Seq<nint> offsets = regions.Scan((nint)planes, static (start, region) => start + (nint)region.Count * sizeof(Plane));
                rhino_depth_region[] clipping = [.. regions.Zip(offsets, static (region, start) => new rhino_depth_region {
                    planes = (Plane*)start,
                    plane_count = (nuint)region.Count,
                })];
                fixed (rhino_depth_object* objects = computed.Objects.Select((entry, index) => new rhino_depth_object {
                    geometry = (void*)Interop.NativeGeometryConstPointer(entry.Geometry),
                    mesh_parameters = entry.Mesh.IsSome ? (rhino_mesh_parameters*)fields + index : null,
                    id = entry.Id,
                }).ToArray())
                fixed (rhino_depth_region* clips = clipping) {
                    return HostNative.rhino_depth_scene_create(
                        (void*)Interop.NativeNonConstPointer(projection), (uint)computed.Size.Width, (uint)computed.Size.Height,
                        objects, (nuint)computed.Objects.Count, clips, (nuint)clipping.Length, (rhino_depth_scene**)scene);
                }
            }
        }, computed, projection);

    private static unsafe IO<(double[] Depths, uint[] Ids)> Rendered(Computed computed, ViewportInfo projection)
        => Scopes.Acquired(IO.liftAsync(environment => Task.Run(() => Created(computed, projection), environment.Token))
                .Bind(static created => IO.lift(created)),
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
                outcomes[band] = Band(scene, size, top, bottom - top, depths, ids, token);
                token.ThrowIfCancellationRequested();
                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
            return toSeq(outcomes).Traverse(identity).As().Map(_ => (Depths: depths, Ids: ids));
        }).Bind(static result => IO.lift(result));

    private static unsafe Fin<Unit> Band(nint scene, Size size, int top, int rows, double[] depths, uint[] ids, CancellationToken token)
        => Native.Cancelable(cancellation => Native.Value<Unit>((size, top, rows), _ => {
            fixed (double* depth = depths.AsSpan(size.Width * top, size.Width * rows))
            fixed (uint* hits = ids.AsSpan(size.Width * top, size.Width * rows))
                return HostNative.rhino_depth_scene_render_interruptible((rhino_depth_scene*)scene, (uint)top, (uint)rows, depth, hits, (nuint)size.Width * (nuint)rows, cancellation);
        }), token);
}
