using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Depth;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record DepthContent {
    public sealed record Grid(ReadOnlyMemory2D<double> Depths, Option<ReadOnlyMemory2D<uint>> Ids, Option<Bitmap> Color, ViewportInfo Projection) : DepthContent {
        public System.Drawing.Point Origin { get; init; }

        public Option<(int Hits, double Near, double Far)> Range { get; init; }
    }

    public sealed record Buffer(ZBufferCapture Capture, Size Size) : DepthContent;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class DepthReading {
    private readonly DepthContent _content;

    internal DepthReading(DepthContent content) => _content = content;

    // --- [READS]

    public IO<Option<(int Hits, double Near, double Far)>> Range
        => _content switch {
            DepthContent.Grid { Range: var range } => IO.pure(range),
            DepthContent.Buffer { Capture: var capture } => IO.lift(() => capture.HitCount() switch {
                > 0 and var hits => Some((Hits: hits, Near: (double)capture.MinZ(), Far: (double)capture.MaxZ())),
                _ => None,
            }),
        };

    public IO<ReadOnlyMemory2D<double>> Depths
        => _content switch {
            DepthContent.Grid { Depths: var depths } => IO.pure(depths),
            DepthContent.Buffer { Capture: var capture, Size: var size } => IO.lift(() => new ReadOnlyMemory2D<double>(
                [.. Enumerable.Range(0, size.Height).SelectMany(row => Enumerable.Range(0, size.Width).Select(column => (double)capture.ZValueAt(column, row)))],
                size.Height,
                size.Width)),
        };

    public IO<Option<ReadOnlyMemory2D<uint>>> Ids
        => _content switch {
            DepthContent.Grid { Ids: var ids } => IO.pure(ids),
            DepthContent.Buffer => IO.pure(Option<ReadOnlyMemory2D<uint>>.None),
        };

    public IO<Option<Bitmap>> Picture
        => _content switch {
            DepthContent.Grid { Color: var color } => IO.pure(color),
            DepthContent.Buffer => IO.pure(Option<Bitmap>.None),
        };

    public IO<Bitmap> Grayscale
        => _content switch {
            DepthContent.Grid grid => Products.Of(() => Shaded(grid)),
            DepthContent.Buffer { Capture: var capture } => Products.Of(capture.GrayscaleDib),
        };

    public IO<Seq<(System.Drawing.Point Pixel, double Depth, Point3d World)>> Samples(Seq<System.Drawing.Point> pixels)
        => (_content switch {
            DepthContent.Grid grid => IO.lift(() => grid.Projection.GetXform(CoordinateSystem.Screen, CoordinateSystem.World)).Map(toWorld => (
                Area: new Rectangle(grid.Origin, new Size(grid.Depths.Width, grid.Depths.Height)),
                Depth: (Func<System.Drawing.Point, double>)(pixel => grid.Depths.Span[pixel.Y - grid.Origin.Y, pixel.X - grid.Origin.X]),
                World: (Func<System.Drawing.Point, double, Point3d>)((pixel, depth) => toWorld * new Point3d(pixel.X, pixel.Y, depth)))),
            DepthContent.Buffer { Capture: var capture, Size: var size } => IO.pure((
                Area: new Rectangle(System.Drawing.Point.Empty, size),
                Depth: (Func<System.Drawing.Point, double>)(pixel => capture.ZValueAt(pixel.X, pixel.Y)),
                World: (Func<System.Drawing.Point, double, Point3d>)((pixel, _) => capture.WorldPointAt(pixel.X, pixel.Y)))),
        })
            .Bind(probe => IO.lift(() => Products.Each(pixels, (pixel, index) => Fault.Unless(probe.Area.Contains(pixel), RhinoReason.OutOfRange, pixel, index)
                .Map(_ => probe.Depth(pixel))
                .Map(depth => (Pixel: pixel, Depth: depth, World: probe.World(pixel, depth))))));

    public static IO<T> Read<T>(RhinoDoc doc, DepthSource source, Func<DepthReading, IO<T>> body) => source.Open(doc).Bind(body).Bracket();

    private static Bitmap Shaded(DepthContent.Grid grid) {
        (double Far, double Span) scale = grid.Range.Map(static range => (range.Far, Span: range.Far - range.Near)).IfNone((0d, 0d));
        int[] argb = [.. grid.Depths.ToArray().Cast<double>()
            .Select(depth => (depth, scale.Span) switch {
                (< 1d and > double.NegativeInfinity, > 0d) => double.Clamp((scale.Far - depth) / scale.Span, 0d, 1d),
                (< 1d and > double.NegativeInfinity, _) => 1d,
                _ => 0d,
            })
            .Select(static share => (int)double.Round(share * byte.MaxValue, MidpointRounding.AwayFromZero))
            .Select(static gray => Color.FromArgb(gray, gray, gray).ToArgb())];
        Bitmap bitmap = new(grid.Depths.Width, grid.Depths.Height, PixelFormat.Format32bppArgb);
        BitmapData data = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        Marshal.Copy(argb, 0, data.Scan0, argb.Length);
        bitmap.UnlockBits(data);
        return bitmap;
    }
}
