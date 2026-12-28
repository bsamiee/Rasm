using System.ComponentModel;
using System.Drawing;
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
    public sealed record Drawn(ViewportTarget Viewport, Option<Size> Size = default, Option<Rectangle> Region = default) : DepthSource {
        private readonly bool? _includeColor;

        public bool IncludeColor {
            get => _includeColor ?? Size.IsSome;
            init => _includeColor = value;
        }

        public bool CropColor { get; init; }
    }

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

        internal IO<DepthReading> Render()
            => from area in IO.lift(Area(Size, Region))
               from workers in IO.lift(Fault.Unless(Workers.ForAll(static count => count > 0) && BandsPerWorker > 0, RhinoReason.OutOfRange, (Workers, BandsPerWorker)))
               from projection in Scopes.Acquired(IO.lift(() => new ViewportInfo(Projection)).OnMainThread)
               from project in IO.lift(() => Unproject(projection, Size)).OnMainThread
               from staged in Objects.MapM(Detached).OnMainThread
               from rendered in Rendered(this with { Objects = staged }, projection, area)
               let registration = new DepthRegistration(DepthProducer.Scene, DepthCoordinates.CameraDistance, Size, area) { Projection = Some<DepthProjection>(project) }
               select DepthReading.Computed(registration, new ReadOnlyMemory2D<double>(rendered.Depths, area.Height, area.Width), project,
                   Grid(rendered.Ids, area), Grid(rendered.Triangles, area));

        private static Option<ReadOnlyMemory2D<uint>> Grid(uint[]? values, Rectangle area)
            => Optional(values).Map(held => new ReadOnlyMemory2D<uint>(held, area.Height, area.Width));

        private static IO<DepthObject> Detached(DepthObject entry)
            => entry.Geometry.IsDocumentControlled
                ? Scopes.Acquired(Calls.Of(entry.Geometry.Duplicate)).Map(copy => entry with { Geometry = copy })
                : IO.pure(entry);
    }

    // --- [CAPTURE]

    internal IO<DepthReading> Open(RhinoDoc doc)
        => this switch {
            Drawn drawn => (
                from valid in IO.lift(Fault.Unless(Fits(drawn.Size, drawn.Region), RhinoReason.OutOfRange, (drawn.Size, drawn.Region)))
                from row in Viewports.Resolve(doc, drawn.Viewport)
                from read in Scopes.Acquired(IO.lift(() => Read(doc.RuntimeSerialNumber, row.Id, drawn)),
                    static reading => reading.Picture.Bind(static color => color.Match(Some: bitmap => IO.lift(bitmap.Dispose), None: () => unitIO)))
                select read)
                .OnMainThread,
            Captured { Viewport: var target, Steps: var steps, Region: var region } => (
                from row in Viewports.Resolve(doc, target)
                let size = row.Viewport.Size
                from area in IO.lift(Area(size, region))
                from risky in Scopes.Acquired(IO.lift(static () => new RiskyAction(nameof(ZBufferCapture))), static action => IO.lift(action.Dispose).OnMainThread)
                from capture in Scopes.Acquired(IO.lift(() => new ZBufferCapture(row.Viewport)), static buffer => IO.lift(buffer.Dispose).OnMainThread)
                from staged in EditStage.InPlace<ZBufferCapture>().Apply(capture, steps)
                select DepthReading.Captured(new DepthRegistration(DepthProducer.ZBufferCapture, DepthCoordinates.Buffer, size, area) {
                    Viewport = Some((doc.RuntimeSerialNumber, row.Id)),
                }, staged)).OnMainThread,
            Computed computed => computed.Render(),
        };

    private static Fin<DepthProjection.Distance> Unproject(ViewportInfo projection, Size frame)
        => from placed in Fault.Unless(projection.SetScreenPort(new Rectangle(System.Drawing.Point.Empty, frame), 0, 1), RhinoReason.Invalid, frame)
           let camera = projection.GetXform(CoordinateSystem.Screen, CoordinateSystem.Camera)
           let world = projection.GetXform(CoordinateSystem.Camera, CoordinateSystem.World)
           from valid in Fault.Unless(camera.IsValid && world.IsValid, RhinoReason.Invalid, frame)
           select new DepthProjection.Distance(camera, world, projection.IsPerspectiveProjection);

    private static bool Fits(Size size) => size is { Width: > 0, Height: > 0 } && (long)size.Width * size.Height <= System.Array.MaxLength;

    private static bool Fits(Option<Size> size, Option<Rectangle> region)
        => size.ForAll(Fits) && region.ForAll(area => Fits(area.Size) && Viewports.Fits(area, size.IfNone(new Size(int.MaxValue, int.MaxValue))));

    private static Fin<Rectangle> Area(Size frame, Option<Rectangle> requested)
        => Fault.Unless(Fits(Some(frame), requested), RhinoReason.OutOfRange, (frame, requested)).Map(_ => requested.IfNone(new Rectangle(System.Drawing.Point.Empty, frame)));

    private static unsafe Fin<DepthReading> Read(uint document, Guid viewport, Drawn drawn)
        => Native.Sent(drawn.Region, area => Native.Rows<rhino_depth_snapshot, Fin<DepthReading>>(
            viewport, snapshot => Decoded(snapshot, drawn), sink => {
                Size size = drawn.Size.IfNone(Size.Empty);
                rhino_depth_view request = new() { region = area, width = size.Width, height = size.Height, color = drawn.IncludeColor, crops_color = drawn.CropColor };
                return HostNative.rhino_depth_view_sample(document, viewport, &request, *sink);
            })).Bind(rows => rows.Head.ToFin(Fault.Of(RhinoReason.Missing, viewport))).Bind(identity);

    private static unsafe Fin<DepthReading> Decoded(rhino_depth_snapshot snapshot, Drawn drawn) {
        Rectangle area = snapshot.area;
        Transform world = snapshot.pixel_to_world;
        rhino_frame_pass pass = snapshot.pass;
        Size extent = new(pass.frame_width, pass.frame_height);
        DepthProjection.Buffer project = new(world);
        DepthRegistration registration = new(drawn.Size.IsSome ? DepthProducer.ViewCapture : DepthProducer.Drawn, DepthCoordinates.Buffer, extent, area) {
            Viewport = Some((snapshot.document, (Guid)pass.viewport)),
            Pass = Some(new DepthPass(snapshot.serial, pass.channel, pass.render_pass, pass.nest_level, pass.viewport_port) {
                ScreenPort = FrameScreenPort.Read(pass.screen_port), FramebufferOrigin = pass.framebuffer_origin,
                FramebufferSize = new Size(pass.framebuffer_width, pass.framebuffer_height), DpiScale = pass.dpi_scale,
            }),
            Projection = Some<DepthProjection>(project),
            ColorArea = snapshot.color is null ? None : Some(snapshot.color->region),
        };
        return from valid in Fault.Unless(Fits(area.Size) && world.IsValid && snapshot.bottom_up is not null, RhinoReason.Invalid, area)
               let depths = Copied(snapshot.bottom_up, area.Size)
               from bitmap in snapshot.color is null ? Option<Bitmap>.None : PixelView.Read(*snapshot.color, static source => source.ToBitmap()).Bind(identity).Map(Some)
               select DepthReading.Buffered(registration, depths, project, bitmap);
    }

    private static unsafe ReadOnlyMemory2D<float> Copied(float* source, Size size) {
        float[] pixels = GC.AllocateUninitializedArray<float>(size.Width * size.Height);
        for (int y = 0; y < size.Height; y++)
            new ReadOnlySpan<float>(source + (size.Height - 1 - y) * size.Width, size.Width).CopyTo(pixels.AsSpan(y * size.Width, size.Width));
        return new ReadOnlyMemory2D<float>(pixels, size.Height, size.Width);
    }

    // --- [SCENES]

    private static unsafe Fin<nint> Created(Computed computed, ViewportInfo projection)
        => Native.Value<nint>(computed.Size, scene => {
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

    private static unsafe IO<(double[] Depths, uint[]? Ids, uint[]? Triangles)> Rendered(Computed computed, ViewportInfo projection, Rectangle area)
        => Scopes.Acquired(IO.liftAsync(environment => Task.Run(() => Created(computed, projection), environment.Token))
                .Bind(static created => IO.lift(created)),
            static scene => IO.lift(() => HostNative.rhino_depth_scene_destroy((rhino_depth_scene*)scene)))
            .Bind(scene => IO.liftAsync(environment => Task.Run(() => {
                Fin<(double[] Depths, uint[]? Ids, uint[]? Triangles)> sampled = Native.Cancelable(stop => Sampled(scene, computed, area, stop), environment.Token);
                environment.Token.ThrowIfCancellationRequested();
                return sampled;
            }, environment.Token)).Bind(static sampled => IO.lift(sampled)))
            .Bracket();

    private static unsafe Fin<(double[] Depths, uint[]? Ids, uint[]? Triangles)> Sampled(nint scene, Computed computed, Rectangle area, rhino_cancellation stop) {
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
