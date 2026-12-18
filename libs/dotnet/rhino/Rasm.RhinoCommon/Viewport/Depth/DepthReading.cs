using System.Drawing;
using System.Drawing.Imaging;
using CommunityToolkit.HighPerformance;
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
        _samples = pixels => IO.lift(() => pixels.Map(pixel => {
            double depth = capture.ZValueAt(pixel.X, pixel.Y);
            return (Pixel: pixel, Depth: depth, World: DrawnHit(depth) ? capture.WorldPointAt(pixel.X, pixel.Y) : Point3d.Unset);
        }).Strict()).OnMainThread;
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(() => capture.HitCount() switch {
            > 0 and var hits => Some((hits, (double)capture.MinZ(), (double)capture.MaxZ())),
            _ => None,
        });
        Lazy<double[]> depths = new(() =>
            [.. Enumerable.Range(0, area.Width * area.Height).Select(pixel => (double)capture.ZValueAt(area.X + pixel % area.Width, area.Y + pixel / area.Width))]);
        Lazy<Option<(int Hits, double Near, double Far)>> cropped = new(() => Measure(depths.Value, DrawnHit));
        Depths = IO.lift(() => new ReadOnlyMemory2D<double>(depths.Value, area.Height, area.Width)).OnMainThread;
        Range = IO.lift(() => (area.Size == frame ? range : cropped).Value).OnMainThread;
        Ids = IO.pure(Option<ReadOnlyMemory2D<uint>>.None);
        Picture = IO.pure(Option<Bitmap>.None);
        Grayscale = area.Size == frame ? Calls.Of(capture.GrayscaleDib).OnMainThread : Depths.Bind(grid => Shade(grid, Range, DrawnHit));
    }

    internal DepthReading(
        Rectangle area, Size frame, DepthCoordinates coordinates, double[] depths, Func<double, bool> hit, Func<System.Drawing.Point, double, Point3d> world,
        Option<ReadOnlyMemory2D<uint>> ids = default, Option<Bitmap> color = default) {
        (Area, FrameSize, Coordinates) = (area, frame, coordinates);
        ReadOnlyMemory2D<double> grid = new(depths, area.Height, area.Width);
        _samples = pixels => IO.lift(() => pixels.Map(pixel => {
            double depth = grid.Span[pixel.Y - area.Y, pixel.X - area.X];
            return (Pixel: pixel, Depth: depth, World: hit(depth) ? world(pixel, depth) : Point3d.Unset);
        }).Strict());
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
                 from copied in IO.lift(() => Shades(grid.Span, data, hit, far, span))
                 select bitmap).Bracket());
        });

    private static unsafe void Shades(ReadOnlySpan2D<double> grid, BitmapData data, Func<double, bool> hit, double far, double span) {
        for (int y = 0; y < grid.Height; y++) {
            ReadOnlySpan<double> depths = grid.GetRowSpan(y);
            Span<int> shades = new((void*)(data.Scan0 + (nint)y * data.Stride), depths.Length);
            for (int x = 0; x < depths.Length; x++) {
                double depth = depths[x];
                double share = !hit(depth) ? 0d : span is > 0d ? double.Clamp((far - depth) / span, 0d, 1d) : 1d;
                int gray = (int)double.Round(share * byte.MaxValue, MidpointRounding.AwayFromZero);
                shades[x] = Color.FromArgb(gray, gray, gray).ToArgb();
            }
        }
    }

    // --- [READS]

    public static IO<T> Read<T>(RhinoDoc doc, DepthSource source, Func<DepthReading, IO<T>> body) => source.Open(doc).Bind(body).Bracket();

    public static unsafe IO<Option<double>> AtClient(RhinoViewport viewport, System.Drawing.Point pixel)
        => IO.lift(() => Native.Value<float>(pixel,
            depth => HostNative.rhino_depth_client_read((void*)Interop.NativeNonConstPointer(viewport), pixel, depth), viewport)
            .Map(static depth => Conversions.Present(DrawnHit(depth), (double)depth))).OnMainThread;

    internal static bool DrawnHit(double depth) => depth is >= 0d and < 1d;

    public IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>> Samples(Seq<System.Drawing.Point> pixels)
        => IO.lift(() => pixels.Map((pixel, index) => (Pixel: pixel, Index: index))
                .TraverseM(row => Fault.Unless(Area.Contains(row.Pixel), RhinoReason.OutOfRange, row.Pixel, row.Index).Map(_ => row.Pixel)).As())
            .Bind(_samples);
}
