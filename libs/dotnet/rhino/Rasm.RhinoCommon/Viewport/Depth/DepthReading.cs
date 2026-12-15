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
                Enumerable.Range(0, size.Height).SelectMany(row => Enumerable.Range(0, size.Width).Select(column => (double)capture.ZValueAt(column, row))).ToArray(),
                size.Height,
                size.Width)),
        };

    public IO<Option<ReadOnlyMemory2D<uint>>> Ids
        => _content switch {
            DepthContent.Grid { Ids: var ids } => IO.pure(ids),
            DepthContent.Buffer => IO.pure(Option<ReadOnlyMemory2D<uint>>.None),
        };

    public IO<Option<Bitmap>> Color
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
                Size: new Size(grid.Depths.Width, grid.Depths.Height),
                Depth: (Func<System.Drawing.Point, double>)(pixel => grid.Depths.Span[pixel.Y, pixel.X]),
                World: (Func<System.Drawing.Point, double, Point3d>)((pixel, depth) => toWorld * new Point3d(pixel.X, pixel.Y, depth)))),
            DepthContent.Buffer { Capture: var capture, Size: var size } => IO.pure((
                Size: size,
                Depth: (Func<System.Drawing.Point, double>)(pixel => capture.ZValueAt(pixel.X, pixel.Y)),
                World: (Func<System.Drawing.Point, double, Point3d>)((pixel, _) => capture.WorldPointAt(pixel.X, pixel.Y)))),
        })
            .Bind(probe => IO.lift(() => Products.Each(pixels, (pixel, index) => Fault.Unless(new Rectangle(System.Drawing.Point.Empty, probe.Size).Contains(pixel), RhinoReason.OutOfRange, pixel, index)
                .Map(_ => probe.Depth(pixel))
                .Map(depth => (Pixel: pixel, Depth: depth, World: probe.World(pixel, depth))))));

    public static IO<T> Read<T>(RhinoDoc doc, DepthSource source, Func<DepthReading, IO<T>> body) => source.Open(doc).Bind(body).Bracket();

    private static Bitmap Shaded(DepthContent.Grid grid) {
        int[] argb = [.. grid.Depths.ToArray().Cast<double>().Select(depth => grid.Range
            .Filter(_ => depth is < 1d and > double.NegativeInfinity)
            .Map(range => (range.Far - range.Near) switch {
                > 0d and var span => double.Clamp((range.Far - depth) / span, 0d, 1d),
                _ => 1d,
            })
            .Map(static share => (int)double.Round(share * byte.MaxValue))
            .Map(static gray => System.Drawing.Color.FromArgb(gray, gray, gray))
            .IfNone(System.Drawing.Color.Black)
            .ToArgb())];
        Bitmap bitmap = new(grid.Depths.Width, grid.Depths.Height, PixelFormat.Format32bppArgb);
        BitmapData data = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, bitmap.Size), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        Marshal.Copy(argb, 0, data.Scan0, argb.Length);
        bitmap.UnlockBits(data);
        return bitmap;
    }
}
