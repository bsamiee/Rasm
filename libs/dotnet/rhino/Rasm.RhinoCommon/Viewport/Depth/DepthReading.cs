using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;

namespace Rasm.RhinoCommon.Viewport.Depth;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DepthReading {
    private readonly Rectangle _area;
    private readonly Func<Seq<System.Drawing.Point>, IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>>> _samples;

    public IO<Option<(int Hits, double Near, double Far)>> Range { get; }
    public IO<ReadOnlyMemory2D<double>> Depths { get; }
    public IO<Option<ReadOnlyMemory2D<uint>>> Ids { get; }
    public IO<Option<Bitmap>> Picture { get; }
    public IO<Bitmap> Grayscale { get; }

    // --- [SOURCES]

    internal DepthReading(ZBufferCapture capture, Size size) {
        _area = new Rectangle(System.Drawing.Point.Empty, size);
        _samples = pixels => IO.lift(() => pixels.Map(pixel =>
            (Pixel: pixel, Depth: (double)capture.ZValueAt(pixel.X, pixel.Y), World: capture.WorldPointAt(pixel.X, pixel.Y))).Strict()).OnMainThread;
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(() => capture.HitCount() switch {
            > 0 and var hits => Some((hits, (double)capture.MinZ(), (double)capture.MaxZ())),
            _ => None,
        });
        Lazy<ReadOnlyMemory2D<double>> depths = new(() => new ReadOnlyMemory2D<double>(
            [.. Enumerable.Range(0, size.Height).SelectMany(row => Enumerable.Range(0, size.Width).Select(column => (double)capture.ZValueAt(column, row)))],
            size.Height, size.Width));
        Depths = IO.lift(() => depths.Value).OnMainThread;
        Range = IO.lift(() => range.Value).OnMainThread;
        Ids = IO.pure(Option<ReadOnlyMemory2D<uint>>.None);
        Picture = IO.pure(Option<Bitmap>.None);
        Grayscale = Calls.Of(capture.GrayscaleDib).OnMainThread;
    }

    internal DepthReading(
        Rectangle area, double[] depths, Func<double, bool> hit, Func<System.Drawing.Point, double, Point3d> world,
        Option<ReadOnlyMemory2D<uint>> ids = default, Option<Bitmap> color = default, Option<(double Near, double Far)> limits = default) {
        _area = area;
        ReadOnlyMemory2D<double> grid = new(depths, area.Height, area.Width);
        _samples = pixels => IO.lift(() => pixels.Map(pixel => {
            double depth = grid.Span[pixel.Y - area.Y, pixel.X - area.X];
            return (Pixel: pixel, Depth: depth, World: hit(depth) ? world(pixel, depth) : Point3d.Unset);
        }).Strict());
        Depths = IO.pure(grid);
        Ids = IO.pure(ids);
        Picture = IO.pure(color);
        Lazy<Option<(int Hits, double Near, double Far)>> range = new(() => limits.Match(
            Some: bounds => depths.Count(hit) switch {
                0 => Option<(int Hits, double Near, double Far)>.None,
                var hits => Some((hits, bounds.Near, bounds.Far)),
            },
            None: () => depths.Where(hit).Aggregate(
                (Hits: 0, Near: double.PositiveInfinity, Far: double.NegativeInfinity),
                static (held, depth) => (held.Hits + 1, double.Min(held.Near, depth), double.Max(held.Far, depth))) switch {
                    { Hits: 0 } => None,
                    var found => Some(found),
                }));
        Range = IO.lift(() => range.Value);
        Grayscale = Range.Bind(found => {
            (double far, double span) = found.Map(static row => (row.Far, row.Far - row.Near)).IfNone((0d, 0d));
            return Scopes.Transfer(() => new Bitmap(area.Width, area.Height, PixelFormat.Format32bppArgb), bitmap =>
                (from data in use(() => bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, area.Size), ImageLockMode.WriteOnly, bitmap.PixelFormat), bitmap.UnlockBits)
                 from copied in IO.lift(() => {
                     int[] shades = GC.AllocateUninitializedArray<int>(grid.Width);
                     Enumerable.Range(0, grid.Height).Iter(y => {
                         Enumerable.Range(0, shades.Length).Iter(x => {
                             double depth = grid.Span[y, x];
                             double share = !hit(depth) ? 0d : span > 0d ? double.Clamp((far - depth) / span, 0d, 1d) : 1d;
                             int gray = (int)double.Round(share * byte.MaxValue, MidpointRounding.AwayFromZero);
                             shades[x] = Color.FromArgb(gray, gray, gray).ToArgb();
                         });
                         Marshal.Copy(shades, 0, data.Scan0 + (nint)y * data.Stride, shades.Length);
                     });
                 })
                 select bitmap).Bracket());
        });
    }

    // --- [READS]

    public static IO<T> Read<T>(RhinoDoc doc, DepthSource source, Func<DepthReading, IO<T>> body) => source.Open(doc).Bind(body).Bracket();

    public IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>> Samples(Seq<System.Drawing.Point> pixels)
        => IO.lift(() => pixels.Map((pixel, index) => (Pixel: pixel, Index: index))
                .TraverseM(row => Fault.Unless(_area.Contains(row.Pixel), RhinoReason.OutOfRange, row.Pixel, row.Index).Map(_ => row.Pixel)).As())
            .Bind(_samples);
}
