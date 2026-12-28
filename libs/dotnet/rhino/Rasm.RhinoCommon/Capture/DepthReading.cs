using System.ComponentModel;
using System.Drawing;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DepthObject(uint Id, GeometryBase Geometry, Option<MeshingParameters> Mesh = default);

public enum DepthComparison {
    Nearer = (int)rhino_depth_comparison.nearer,
    NearerOrEqual = (int)rhino_depth_comparison.nearer_or_equal,
    Farther = (int)rhino_depth_comparison.farther,
    FartherOrEqual = (int)rhino_depth_comparison.farther_or_equal,
    Always = (int)rhino_depth_comparison.always,
}

public enum DepthFacing {
    Both = (int)rhino_depth_facing.both,
    Front = (int)rhino_depth_facing.front,
    Back = (int)rhino_depth_facing.back,
}

public closed record DepthSource {
    [Description("What the view shows now, or the view drawn again in the same mode where a size is stated")]
    public sealed record Drawn(ViewportTarget Viewport, Option<Size> Size = default, Option<Rectangle> Region = default) : DepthSource {
        [Description("Reads the picture of the same frame with the depth, the whole frame unless cropped to the region")]
        public bool IncludeColor { get; init; }

        public bool CropColor { get; init; }
    }

    [Description("Rhino's own capture of the view, whose steps choose the kinds of objects drawn")]
    public sealed record Captured(ViewportTarget Viewport, Seq<Step<ZBufferCapture>> Steps, Option<Rectangle> Region = default) : DepthSource;

    public sealed record Computed(ViewportInfo Projection, Seq<DepthObject> Objects, Size Size) : DepthSource {
        public Seq<Seq<Plane>> InwardClippingRegions { get; init; }
        public Option<Rectangle> Region { get; init; }
        public DepthComparison Comparison { get; init; }
        public DepthFacing Facing { get; init; }
        public bool IncludeIds { get; init; } = true;

        [Description("Which triangle of a mesh each pixel shows, counted through its faces with two for a quad")]
        public bool IncludeTriangles { get; init; }

        public Option<int> Workers { get; init; }
        public int BandsPerWorker { get; init; } = 4;
    }
}

[Description("The drawing of a view a depth was read from, by the count Rhino keeps of them, and where its frame lies in the frame buffer")]
public sealed record DepthPass(uint Serial, uint Channel, int RenderPass, int NestLevel, double DpiScale, Rectangle ViewportPort, Option<FrameScreenPort> ScreenPort, Rectangle Framebuffer);

public sealed class DepthReading {
    private readonly Transform _pixelToWorld;
    private readonly Transform _pixelToCamera;

    private DepthReading(Size frame, Rectangle area, Transform pixelToWorld, Transform pixelToCamera, double[] depths)
        => (FrameSize, Area, _pixelToWorld, _pixelToCamera, Depths) = (frame, area, pixelToWorld, pixelToCamera, new ReadOnlyMemory2D<double>(depths, area.Height, area.Width));

    public Size FrameSize { get; }
    public Rectangle Area { get; }

    [Description("How far each surface lies in front of the camera, along the direction it looks. Infinite where nothing was hit")]
    public ReadOnlyMemory2D<double> Depths { get; }

    public Option<ReadOnlyMemory2D<uint>> Ids { get; private init; }
    public Option<ReadOnlyMemory2D<uint>> Triangles { get; private init; }
    public Option<Bitmap> Picture { get; private init; }

    [Description("Viewport the depth was read in, by its id where the source named it another way")]
    public Option<Guid> Viewport { get; private init; }

    public Option<DepthPass> Pass { get; private init; }

    // --- [VALUES]

    public Option<(double Near, double Far)> Range {
        get {
            (double near, double far) = (double.PositiveInfinity, double.NegativeInfinity);
            foreach (double depth in Depths.Span)
                (near, far) = double.IsFinite(depth) ? (double.Min(near, depth), double.Max(far, depth)) : (near, far);
            return Conversions.Present(near <= far, (near, far));
        }
    }

    public Point3d At(System.Drawing.Point pixel, double depth)
        => _pixelToWorld * new Point3d(pixel.X + 0.5d, pixel.Y + 0.5d,
            (_pixelToCamera.M23 + _pixelToCamera.M33 * depth) / -(_pixelToCamera.M32 * depth + _pixelToCamera.M22));

    [Description("What each pixel shows, in their order, none where nothing was hit")]
    public Fin<Seq<Option<(double Depth, Point3d World)>>> Samples(params Seq<System.Drawing.Point> pixels)
        => pixels.Map(static (pixel, index) => (Pixel: pixel, Index: index)).Find(row => !Area.Contains(row.Pixel)).Match<Fin<Seq<Option<(double Depth, Point3d World)>>>>(
            Some: static row => Fault.Of(RhinoReason.OutOfRange, row.Pixel, row.Index),
            None: () => pixels.Map(pixel => {
                double depth = Depths.Span[pixel.Y - Area.Y, pixel.X - Area.X];
                return Conversions.Present(double.IsFinite(depth), (depth, At(pixel, depth)));
            }).Strict());

    [Description("White at the nearest surface and black at the farthest, by distance. Black where nothing was hit")]
    public Fin<Bitmap> Grayscale() {
        (double near, double far) = Range.IfNone((0d, 0d));
        uint[] shades = GC.AllocateUninitializedArray<uint>(Area.Width * Area.Height);
        int index = 0;
        foreach (double depth in Depths.Span)
            shades[index++] = 0xff000000u + 0x010101u * (uint)double.Round(byte.MaxValue * (double.IsFinite(depth), far - near) switch {
                (false, _) => 0d,
                (true, > 0d and var span) => (far - depth) / span,
                (true, _) => 1d,
            });
        return new PixelView(Area.Size, Area.Width * sizeof(uint), DisplayPixelFormat.Bgra8, MemoryMarshal.AsBytes(shades.AsSpan())).ToBitmap();
    }

    // --- [READING]

    public static IO<T> Read<T>(RhinoDoc doc, DepthSource source, Func<DepthReading, IO<T>> body)
        => (source switch {
            DepthSource.Drawn { Viewport: var target, Size: var size, Region: var region } drawn => (
                from row in Viewports.Resolve(doc, target)
                let pixels = size.IfNone(Size.Empty)
                from reading in Scopes.Acquired(IO.lift(() => Shown(row.Viewport, row.Id, doc.RuntimeSerialNumber, region, new rhino_depth_view {
                    width = pixels.Width, height = pixels.Height, color = drawn.IncludeColor, crops_color = drawn.CropColor,
                })), static held => IO.lift(() => held.Picture.Iter(static picture => picture.Dispose())))
                select reading).OnMainThread,
            DepthSource.Captured captured => Buffered(doc, captured),
            DepthSource.Computed computed => Rendered(computed),
        }).Bind(body).Bracket();

    public static IO<T> Read<T>(DepthSource.Computed source, Func<DepthReading, IO<T>> body) => Rendered(source).Bind(body).Bracket();

    [Description("The surface shown under a pixel of the view's own area on screen, without drawing the view again")]
    public static IO<Option<(double Depth, Point3d World)>> Under(RhinoViewport viewport, System.Drawing.Point client)
        => IO.lift(() => Shown(viewport, viewport.Id, document: 0u, Some(new Rectangle(client, new Size(1, 1))), new rhino_depth_view { client_region = true })
            .Bind(static reading => reading.Samples(reading.Area.Location)).Map(static hits => hits[0])).OnMainThread;

    // --- [VIEWS]

    private static Fin<Rectangle> Within(Size frame, Option<Rectangle> region) {
        Rectangle area = region.IfNone(new Rectangle(System.Drawing.Point.Empty, frame));
        return Fault.Unless(Viewports.Fits(area, frame) && (long)area.Width * area.Height <= System.Array.MaxLength, RhinoReason.OutOfRange, (frame, region)).Map(_ => area);
    }

    private static Fin<(Transform ToWorld, Transform ToCamera)> Unprojected(Transform pixelToWorld, Transform worldToCamera)
        => Fault.Unless(pixelToWorld.IsValid && worldToCamera.IsValid, RhinoReason.Invalid, (pixelToWorld, worldToCamera)).Map(_ => (pixelToWorld, worldToCamera * pixelToWorld));

    private static Fin<(Transform ToWorld, Transform ToCamera)> Unprojected(ViewportInfo camera, Size frame)
        => Fault.Unless(camera.SetScreenPort(new Rectangle(System.Drawing.Point.Empty, frame), 0, 1), RhinoReason.Invalid, frame)
            .Bind(_ => Unprojected(camera.GetXform(CoordinateSystem.Screen, CoordinateSystem.World), camera.GetXform(CoordinateSystem.World, CoordinateSystem.Camera)));

    private static double[] Measured(Rectangle area, Func<int, int, double> depth) {
        double[] depths = GC.AllocateUninitializedArray<double>(area.Width * area.Height);
        for (int index = 0; index < depths.Length; index++)
            depths[index] = depth(index % area.Width, index / area.Width);
        return depths;
    }

    private static bool Drawn(float buffer) => buffer is >= 0f and < 1f;

    private static unsafe Fin<DepthReading> Shown(RhinoViewport viewport, Guid id, uint document, Option<Rectangle> region, rhino_depth_view view) {
        Transform camera = viewport.GetTransform(CoordinateSystem.World, CoordinateSystem.Camera);
        return Native.Sent(region, area => Native.Rows<rhino_depth_snapshot, Fin<DepthReading>>(id, snapshot => Decoded(snapshot, camera), rows => {
            rhino_depth_source source = new() { viewport = id, document = document };
            rhino_depth_view request = view with { region = area };
            return HostNative.rhino_depth_read(&source, &request, *rows);
        })).Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, id))).Bind(identity);
    }

    private static unsafe Fin<DepthReading> Decoded(rhino_depth_snapshot snapshot, Transform worldToCamera) {
        Rectangle area = snapshot.area;
        rhino_frame_pass pass = snapshot.pass;
        float* bottomUp = snapshot.bottom_up;
        return from maps in Unprojected(snapshot.pixel_to_world, worldToCamera)
               let depths = Measured(area, (x, y) => bottomUp[(area.Height - 1 - y) * area.Width + x] switch {
                   var buffer when Drawn(buffer) => -(maps.ToCamera.M22 * buffer + maps.ToCamera.M23) / (maps.ToCamera.M32 * buffer + maps.ToCamera.M33),
                   _ => double.PositiveInfinity,
               })
               from picture in snapshot.color is null ? Option<Bitmap>.None : PixelView.Read(*snapshot.color, static color => color.ToBitmap()).Bind(identity).Map(Some)
               select new DepthReading(new Size(pass.frame_width, pass.frame_height), area, maps.ToWorld, maps.ToCamera, depths) {
                   Picture = picture,
                   Viewport = Some((Guid)pass.viewport),
                   Pass = Some(new DepthPass(snapshot.serial, pass.channel, pass.render_pass, pass.nest_level, pass.dpi_scale, pass.viewport_port, FrameScreenPort.Read(pass.screen_port),
                       new Rectangle(pass.framebuffer_origin, new Size(pass.framebuffer_width, pass.framebuffer_height)))),
               };
    }

    private static IO<DepthReading> Buffered(RhinoDoc doc, DepthSource.Captured source)
        => (from row in Viewports.Resolve(doc, source.Viewport)
            let frame = row.Viewport.Size
            from area in IO.lift(() => Within(frame, source.Region))
            from risky in use(static () => new RiskyAction(nameof(ZBufferCapture)))
            from capture in use(() => new ZBufferCapture(row.Viewport))
            from staged in EditStage.InPlace<ZBufferCapture>().Apply(capture, source.Steps)
            from camera in use(() => new ViewportInfo(row.Viewport))
            from maps in IO.lift(() => Unprojected(camera, frame))
            from depths in IO.lift(() => {
                Transform toCamera = camera.GetXform(CoordinateSystem.World, CoordinateSystem.Camera);
                return Measured(area, (x, y) => Drawn(staged.ZValueAt(area.X + x, area.Y + y)) ? -(toCamera * staged.WorldPointAt(area.X + x, area.Y + y)).Z : double.PositiveInfinity);
            })
            select new DepthReading(frame, area, maps.ToWorld, maps.ToCamera, depths) { Viewport = Some(row.Id) }).Bracket().OnMainThread;

    // --- [SCENES]

    private static IO<T> InBackground<T>(Func<CancellationToken, Fin<T>> work)
        => IO.liftAsync(environment => Task.Run(() => work(environment.Token), environment.Token)).Bind(static made => IO.lift(made));

    private static unsafe IO<DepthReading> Rendered(DepthSource.Computed source)
        => (from area in IO.lift(() => Within(source.Size, source.Region))
            from workers in IO.lift(Fault.Unless(source.Workers.ForAll(static count => count > 0) && source.BandsPerWorker > 0, RhinoReason.OutOfRange, (source.Workers, source.BandsPerWorker)))
            from projection in Scopes.Acquired(IO.lift(() => new ViewportInfo(source.Projection)).OnMainThread)
            from maps in IO.lift(() => Unprojected(projection, source.Size)).OnMainThread
            from objects in source.Objects.MapM(static entry => entry.Geometry.IsDocumentControlled
                ? Scopes.Acquired(Calls.Of(entry.Geometry.Duplicate)).Map(copy => entry with { Geometry = copy })
                : IO.pure(entry)).OnMainThread
            from scene in Scopes.Acquired(InBackground(_ => Created(source with { Objects = objects }, projection)),
                static made => IO.lift(() => HostNative.rhino_depth_scene_destroy((rhino_depth_scene*)made)))
            from grids in InBackground(token => {
                Fin<(double[] Depths, uint[]? Ids, uint[]? Triangles)> sampled = Native.Cancelable(stop => Sampled(scene, source, area, stop), token);
                token.ThrowIfCancellationRequested();
                return sampled;
            })
            select new DepthReading(source.Size, area, maps.ToWorld, maps.ToCamera, grids.Depths) { Ids = Grid(grids.Ids, area), Triangles = Grid(grids.Triangles, area) }).Bracket();

    private static Option<ReadOnlyMemory2D<uint>> Grid(uint[]? values, Rectangle area)
        => Optional(values).Map(held => new ReadOnlyMemory2D<uint>(held, area.Height, area.Width));

    private static unsafe Fin<nint> Created(DepthSource.Computed computed, ViewportInfo projection)
        => Native.Value<nint>(computed.Size, scene => {
            Seq<Seq<Plane>> regions = computed.InwardClippingRegions;
            Plane[] sides = [.. regions.Bind(static region => region)];
            rhino_depth_object[] entries = [.. computed.Objects.Map(static entry => new rhino_depth_object {
                geometry = (ON_Geometry*)Interop.NativeGeometryConstPointer(entry.Geometry),
                mesh_parameters = (ON_MeshParameters*)entry.Mesh.Map(Native.ConstPointer).IfNone(nint.Zero),
                id = entry.Id,
            })];
            fixed (Plane* planes = sides)
            fixed (rhino_depth_object* objects = entries) {
                Seq<nint> offsets = regions.Scan((nint)planes, static (start, region) => start + (nint)region.Count * sizeof(Plane));
                rhino_depth_region[] clipping = [.. regions.Zip(offsets, static (region, start) => new rhino_depth_region {
                    planes = (Plane*)start,
                    plane_count = (nuint)region.Count,
                })];
                fixed (rhino_depth_region* clips = clipping) {
                    return HostNative.rhino_depth_scene_create(
                        (ON_Viewport*)Interop.NativeNonConstPointer(projection), (uint)computed.Size.Width, (uint)computed.Size.Height,
                        objects, (nuint)entries.Length, clips, (nuint)clipping.Length, (rhino_depth_scene**)scene);
                }
            }
        }, computed, projection);

    private static unsafe Fin<(double[] Depths, uint[]? Ids, uint[]? Triangles)> Sampled(nint scene, DepthSource.Computed computed, Rectangle area, rhino_cancellation stop) {
        double[] depths = GC.AllocateUninitializedArray<double>(area.Width * area.Height);
        uint[]? ids = computed.IncludeIds ? GC.AllocateUninitializedArray<uint>(depths.Length) : null;
        uint[]? triangles = computed.IncludeTriangles ? GC.AllocateUninitializedArray<uint>(depths.Length) : null;
        return Native.Value<Unit>(area, _ => {
            fixed (double* depth = depths)
            fixed (uint* hits = ids)
            fixed (uint* faces = triangles) {
                rhino_depth_request request = new() {
                    area = area, comparison = (rhino_depth_comparison)computed.Comparison, facing = (rhino_depth_facing)computed.Facing, depths = depth, ids = hits, triangles = faces,
                    count = (nuint)depths.Length, cancellation = stop, workers = (uint)computed.Workers.IfNone(0), bands_per_worker = (uint)computed.BandsPerWorker,
                };
                return HostNative.rhino_depth_scene_sample((rhino_depth_scene*)scene, &request);
            }
        }).Map(_ => (Depths: depths, Ids: ids, Triangles: triangles));
    }
}
