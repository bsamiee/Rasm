using System.Drawing;
using System.Drawing.Imaging;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Depth;

public enum DepthCoordinates { Buffer, CameraDistance }

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DepthReading {
    private readonly Func<Seq<System.Drawing.Point>, IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>>> _samples;

    public Rectangle Area { get; }
    public Size FrameSize { get; }
    public DepthCoordinates Coordinates { get; }
    public IO<Option<(int Hits, double Near, double Far)>> Range { get; }
    public IO<ReadOnlyMemory2D<double>> Depths { get; }
    public IO<Option<ReadOnlyMemory2D<uint>>> Ids { get; }
    public IO<Option<Bitmap>> Picture { get; }
    public IO<Bitmap> Grayscale { get; }

    // --- [SOURCES]

    internal DepthReading(ZBufferCapture capture, Size frame, Rectangle area) {
        (Area, FrameSize, Coordinates) = (area, frame, DepthCoordinates.Buffer);
        _samples = pixels => Sampled(pixels, pixel => capture.ZValueAt(pixel.X, pixel.Y), DrawnHit, (pixel, _) => capture.WorldPointAt(pixel.X, pixel.Y)).OnMainThread;
        Lazy<double[]> depths = new(() =>
            [.. Enumerable.Range(0, area.Width * area.Height).Select(pixel => (double)capture.ZValueAt(area.X + pixel % area.Width, area.Y + pixel / area.Width))]);
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(() => area.Size != frame ? Measure(depths.Value, DrawnHit) : capture.HitCount() switch {
            > 0 and var hits => Some((hits, (double)capture.MinZ(), (double)capture.MaxZ())),
            _ => None,
        });
        Depths = IO.lift(() => new ReadOnlyMemory2D<double>(depths.Value, area.Height, area.Width)).OnMainThread;
        Range = IO.lift(() => range.Value).OnMainThread;
        Ids = IO.pure(Option<ReadOnlyMemory2D<uint>>.None);
        Picture = IO.pure(Option<Bitmap>.None);
        Grayscale = Depths.Bind(grid => Shade(grid, Range, DrawnHit));
    }

    internal DepthReading(
        Rectangle area, Size frame, DepthCoordinates coordinates, double[] depths, Func<double, bool> hit, Func<System.Drawing.Point, double, Point3d> world,
        Option<ReadOnlyMemory2D<uint>> ids = default, Option<Bitmap> color = default) {
        (Area, FrameSize, Coordinates) = (area, frame, coordinates);
        ReadOnlyMemory2D<double> grid = new(depths, area.Height, area.Width);
        _samples = pixels => Sampled(pixels, pixel => grid.Span[pixel.Y - area.Y, pixel.X - area.X], hit, world);
        Depths = IO.pure(grid);
        Ids = IO.pure(ids);
        Picture = IO.pure(color);
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(() => Measure(depths, hit));
        Range = IO.lift(() => range.Value);
        Grayscale = Shade(grid, Range, hit);
    }

    private static Option<(int Hits, double Near, double Far)> Measure(double[] depths, Func<double, bool> hit)
        => depths.Aggregate((Hits: 0, Near: double.PositiveInfinity, Far: double.NegativeInfinity),
                (held, depth) => hit(depth) ? (held.Hits + 1, double.Min(held.Near, depth), double.Max(held.Far, depth)) : held) switch {
                    { Hits: 0 } => None,
                    var found => Some(found),
                };

    private static IO<Bitmap> Shade(ReadOnlyMemory2D<double> grid, IO<Option<(int Hits, double Near, double Far)>> range, Func<double, bool> hit)
        => range.Bind(found => {
            (double far, double span) = found.Map(static row => (row.Far, row.Far - row.Near)).IfNone((0d, 0d));
            return Scopes.Transfer(() => new Bitmap(grid.Width, grid.Height, PixelFormat.Format32bppArgb), bitmap =>
                (from data in use(() => bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat), bitmap.UnlockBits)
                 from copied in IO.lift(() => ParallelHelper.For2D(..grid.Height, ..grid.Width, new Shading(grid, data.Scan0, data.Stride, hit, far, span)))
                 select bitmap).Bracket());
        });

    private readonly unsafe struct Shading(ReadOnlyMemory2D<double> grid, nint pixels, int stride, Func<double, bool> hit, double far, double span) : IAction2D {
        public void Invoke(int i, int j) {
            double depth = grid.Span[i, j];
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

    public static unsafe IO<Option<double>> AtClient(RhinoViewport viewport, System.Drawing.Point pixel)
        => IO.lift(() => Native.Value<float>(pixel,
            depth => HostNative.rhino_depth_client_read((void*)Interop.NativeNonConstPointer(viewport), pixel, depth), viewport)
            .Map(static depth => Conversions.Present(DrawnHit(depth), (double)depth))).OnMainThread;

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
