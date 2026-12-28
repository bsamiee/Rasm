using System.Drawing;
using System.Drawing.Imaging;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DepthCoordinates { Buffer, CameraDistance }

public enum DepthProducer { Drawn, ViewCapture, ZBufferCapture, Scene }

public sealed record DepthPass(uint Serial, uint Channel, int RenderPass, int NestLevel, Rectangle ViewportPort) {
    public Option<FrameScreenPort> ScreenPort { get; init; }
    public System.Drawing.Point FramebufferOrigin { get; init; }
    public Size FramebufferSize { get; init; }
    public double DpiScale { get; init; }
}

public sealed record DepthRegistration(DepthProducer Producer, DepthCoordinates Coordinates, Size FrameSize, Rectangle Area) {
    public Option<(uint Document, Guid Viewport)> Viewport { get; init; }
    public Option<DepthPass> Pass { get; init; }
    public Option<DepthProjection> Projection { get; init; }
    public Option<Rectangle> ColorArea { get; init; }
}

public closed record DepthProjection {
    public sealed record Buffer(Transform PixelToWorld) : DepthProjection;
    public sealed record Distance(Transform PixelToCamera, Transform CameraToWorld, bool Perspective) : DepthProjection;

    public Point3d At(System.Drawing.Point pixel, double depth) {
        Point3d center = new(pixel.X + 0.5d, pixel.Y + 0.5d, 0d);
        return this switch {
            Buffer buffer => buffer.PixelToWorld * (center with { Z = depth }),
            Distance { Perspective: true } perspective => perspective.CameraToWorld * Along(perspective.PixelToCamera * center, depth),
            Distance parallel => parallel.CameraToWorld * ((parallel.PixelToCamera * center) with { Z = -depth }),
        };
    }

    private static Point3d Along(Point3d ray, double depth) => ray * (-depth / ray.Z);
}

public sealed class DepthReading {
    private readonly Func<Seq<System.Drawing.Point>, IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>>> _samples;

    public DepthRegistration Registration { get; }
    public Rectangle Area => Registration.Area;
    public Size FrameSize => Registration.FrameSize;
    public DepthCoordinates Coordinates => Registration.Coordinates;
    public IO<Option<(int Hits, double Near, double Far)>> Range { get; }
    public IO<Option<ReadOnlyMemory2D<float>>> BufferDepths { get; }
    public IO<ReadOnlyMemory2D<double>> Depths { get; }
    public IO<Option<ReadOnlyMemory2D<uint>>> Ids { get; }
    public IO<Option<ReadOnlyMemory2D<uint>>> Triangles { get; private init; } = IO.pure(Option<ReadOnlyMemory2D<uint>>.None);
    public IO<Option<Bitmap>> Picture { get; }
    public IO<Bitmap> Grayscale { get; }

    private DepthReading(DepthRegistration registration, IO<Option<ReadOnlyMemory2D<float>>> bufferDepths, IO<ReadOnlyMemory2D<double>> depths,
        IO<Option<(int Hits, double Near, double Far)>> range, IO<Bitmap> grayscale, Option<ReadOnlyMemory2D<uint>> ids, Option<Bitmap> picture,
        Func<Seq<System.Drawing.Point>, IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>>> sample) {
        Registration = registration;
        BufferDepths = bufferDepths;
        Depths = depths;
        Range = range;
        Grayscale = grayscale;
        Ids = IO.pure(ids);
        Picture = IO.pure(picture);
        _samples = sample;
    }

    // --- [SOURCES]

    internal static DepthReading Buffered(DepthRegistration registration, ReadOnlyMemory2D<float> pixels, DepthProjection project, Option<Bitmap> picture) {
        Rectangle area = registration.Area;
        return Normalized(registration, IO.pure(pixels), () => Measure(pixels, DrawnHit), picture,
            points => Sampled(points, pixel => pixels.Span[pixel.Y - area.Y, pixel.X - area.X], DrawnHit, project.At));
    }

    internal static DepthReading Captured(DepthRegistration registration, ZBufferCapture capture) {
        Rectangle area = registration.Area;
        Lazy<ReadOnlyMemory2D<float>> pixels = new(() => CapturedPixels(capture, area));
        return Normalized(registration, IO.lift(() => pixels.Value).OnMainThread,
            () => area.Size != registration.FrameSize ? Measure(pixels.Value, DrawnHit) : capture.HitCount() switch {
                > 0 and var count => Some((count, (double)capture.MinZ(), (double)capture.MaxZ())),
                _ => None,
            }, None,
            points => Sampled(points, pixel => capture.ZValueAt(pixel.X, pixel.Y), DrawnHit, (pixel, _) => capture.WorldPointAt(pixel.X, pixel.Y)).OnMainThread);
    }

    private static DepthReading Normalized(DepthRegistration registration, IO<ReadOnlyMemory2D<float>> grid, Func<Option<(int Hits, double Near, double Far)>> measure,
        Option<Bitmap> picture, Func<Seq<System.Drawing.Point>, IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>>> samples) {
        bool host = registration.Producer is DepthProducer.ZBufferCapture;
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(measure);
        IO<Option<(int Hits, double Near, double Far)>> measured = IO.lift(() => range.Value);
        IO<Option<(int Hits, double Near, double Far)>> extrema = host ? measured.OnMainThread : measured;
        Lazy<ReadOnlyMemory2D<double>>? expanded = null;
        IO<ReadOnlyMemory2D<double>> depths = grid.Map(pixels => LazyInitializer.EnsureInitialized(ref expanded, () => new Lazy<ReadOnlyMemory2D<double>>(() => Widened(pixels))).Value);
        return new DepthReading(registration, grid.Map(Some), depths, extrema, Shade(grid, extrema, DrawnHit), None, picture, samples);
    }

    internal static DepthReading Computed(DepthRegistration registration, ReadOnlyMemory2D<double> pixels, DepthProjection project, Option<ReadOnlyMemory2D<uint>> ids,
        Option<ReadOnlyMemory2D<uint>> triangles) {
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(() => Measure(pixels, double.IsFinite));
        IO<Option<(int Hits, double Near, double Far)>> extrema = IO.lift(() => range.Value);
        IO<ReadOnlyMemory2D<double>> grid = IO.pure(pixels);
        return new DepthReading(registration, IO.pure(Option<ReadOnlyMemory2D<float>>.None), grid, extrema, Shade(grid, extrema, double.IsFinite), ids, None,
            points => Sampled(points, pixel => pixels.Span[pixel.Y - registration.Area.Y, pixel.X - registration.Area.X], double.IsFinite, project.At)) { Triangles = IO.pure(triangles) };
    }

    private static ReadOnlyMemory2D<float> CapturedPixels(ZBufferCapture capture, Rectangle area) {
        float[] pixels = GC.AllocateUninitializedArray<float>(area.Width * area.Height);
        for (int y = 0; y < area.Height; y++)
            for (int x = 0; x < area.Width; x++)
                pixels[y * area.Width + x] = capture.ZValueAt(area.X + x, area.Y + y);
        return new ReadOnlyMemory2D<float>(pixels, area.Height, area.Width);
    }

    private static ReadOnlyMemory2D<double> Widened(ReadOnlyMemory2D<float> pixels) {
        double[] depths = GC.AllocateUninitializedArray<double>(pixels.Width * pixels.Height);
        int index = 0;
        foreach (float sample in pixels.Span)
            depths[index++] = sample;
        return new ReadOnlyMemory2D<double>(depths, pixels.Height, pixels.Width);
    }

    private static Option<(int Hits, double Near, double Far)> Measure<T>(ReadOnlyMemory2D<T> pixels, Func<double, bool> hit)
        where T : unmanaged, IFloatingPointIeee754<T> {
        (int Hits, double Near, double Far) range = (0, double.PositiveInfinity, double.NegativeInfinity);
        foreach (T sample in pixels.Span) {
            double depth = double.CreateChecked(sample);
            range = hit(depth) ? (range.Hits + 1, double.Min(range.Near, depth), double.Max(range.Far, depth)) : range;
        }

        return Conversions.Present(range.Hits > 0, range);
    }

    private static IO<Bitmap> Shade<T>(IO<ReadOnlyMemory2D<T>> grid, IO<Option<(int Hits, double Near, double Far)>> range, Func<double, bool> hit)
        where T : unmanaged, IFloatingPointIeee754<T>
        => from found in range
           from pixels in grid
           let ramp = found.Map(static row => (row.Far, Span: row.Far - row.Near)).IfNone((0d, 0d))
           from shade in Scopes.Transfer(() => new Bitmap(pixels.Width, pixels.Height, PixelFormat.Format32bppArgb), bitmap =>
                (from data in use(() => bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat), bitmap.UnlockBits)
                 from copied in IO.lift(() => ParallelHelper.For2D(..pixels.Height, ..pixels.Width, new Shading<T>(pixels, data.Scan0, data.Stride, hit, ramp.Far, ramp.Span)))
                 select bitmap).Bracket())
           select shade;

    private readonly unsafe struct Shading<T>(ReadOnlyMemory2D<T> grid, nint pixels, int stride, Func<double, bool> hit, double far, double span) : IAction2D
        where T : unmanaged, IFloatingPointIeee754<T> {
        public void Invoke(int i, int j) {
            double depth = double.CreateChecked(grid.Span[i, j]);
            double share = (hit(depth), span) switch {
                (false, _) => 0d,
                (_, > 0d) => double.Clamp((far - depth) / span, 0d, 1d),
                _ => 1d,
            };
            int gray = (int)double.Round(share * byte.MaxValue, MidpointRounding.AwayFromZero);
            ((int*)(pixels + (nint)i * stride))[j] = Color.FromArgb(gray, gray, gray).ToArgb();
        }
    }

    // --- [READS]

    public static IO<T> Read<T>(RhinoDoc doc, DepthSource source, Func<DepthReading, IO<T>> body) => source.Open(doc).Bind(body).Bracket();

    public static IO<T> Read<T>(DepthSource.Computed source, Func<DepthReading, IO<T>> body) => source.Render().Bind(body).Bracket();

    public static IO<Option<double>> AtClient(RhinoViewport viewport, System.Drawing.Point pixel) => Hit(viewport, pixel).Map(static hit => hit.Map(static found => found.Depth));

    public static IO<Option<Point3d>> PointAtClient(RhinoViewport viewport, System.Drawing.Point pixel) => Hit(viewport, pixel).Map(static hit => hit.Map(static found => found.World));

    private static unsafe IO<Option<(double Depth, Point3d World)>> Hit(RhinoViewport viewport, System.Drawing.Point pixel)
        => IO.lift(() => Native.Value<rhino_depth_hit>(pixel,
            hit => HostNative.rhino_depth_client_read((CRhinoViewport*)Interop.NativeNonConstPointer(viewport), pixel, hit), viewport)
            .Map(static hit => Conversions.Present(DrawnHit(hit.depth), (Depth: (double)hit.depth, World: hit.world)))).OnMainThread;

    internal static bool DrawnHit(double depth) => depth is >= 0d and < 1d;

    private static IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>> Sampled(
        Seq<System.Drawing.Point> pixels, Func<System.Drawing.Point, double> read, Func<double, bool> hit, Func<System.Drawing.Point, double, Point3d> world)
        => IO.lift(() => pixels.Map(pixel => {
            double depth = read(pixel);
            return (Pixel: pixel, Depth: depth, World: hit(depth) ? world(pixel, depth) : Point3d.Unset);
        }).Strict());

    public IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>> Samples(Seq<System.Drawing.Point> pixels)
        => IO.lift(() => pixels.Map((pixel, index) => (Pixel: pixel, Index: index)).Find(row => !Area.Contains(row.Pixel)).Match<Fin<Seq<System.Drawing.Point>>>(
            Some: row => Fault.Of(RhinoReason.OutOfRange, row.Pixel, row.Index), None: () => pixels)).Bind(_samples);
}
