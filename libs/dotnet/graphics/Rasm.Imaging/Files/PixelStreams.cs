using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelStreams {
    private readonly struct Averaging(PixelFrame source, PixelExtent size, Rectangle region, Memory2D<Vector4> pixels) : IAction {
        public void Invoke(int i) {
            PixelExtent full = source.Extent;
            Action<ReadOnlySpan<Vector4>, Span<Vector4>> associate = source.Content.To(Blended(source.Content));
            Span<Vector4> line = pixels.Span.GetRowSpan(i);
            using SpanOwner<Vector4> owner = SpanOwner<Vector4>.Allocate(source.Size.Width);
            Span<Vector4> row = owner.Span;
            (long top, long bottom) = ((long)(region.Y + i) * full.Height, (long)(region.Y + i + 1) * full.Height);
            line.Clear();
            for (long y = top / size.Height; y * size.Height < bottom; y++) {
                float down = long.Min(bottom, (y + 1) * size.Height) - long.Max(top, y * size.Height);
                associate(source.View.Span.GetRowSpan((int)y - source.Origin.Y), row);
                for (int x = 0; x < line.Length; x++) {
                    (long left, long right) = ((long)(region.X + x) * full.Width, (long)(region.X + x + 1) * full.Width);
                    Vector4 across = Vector4.Zero;
                    for (long column = left / size.Width; column * size.Width < right; column++)
                        across += row[(int)column - source.Origin.X] * (long.Min(right, (column + 1) * size.Width) - long.Max(left, column * size.Width));
                    line[x] += across * down;
                }
            }
            foreach (ref Vector4 pixel in line)
                pixel /= (float)full.Width * full.Height;
        }
    }

    private readonly struct Picking(PixelFrame source, PixelExtent size, Rectangle region, Memory2D<Vector4> pixels) : IAction {
        public void Invoke(int i) {
            ReadOnlySpan<Vector4> row = source.View.Span.GetRowSpan(Middle(region.Y + i, source.Extent.Height, size.Height) - source.Origin.Y);
            Span<Vector4> line = pixels.Span.GetRowSpan(i);
            for (int x = 0; x < line.Length; x++)
                line[x] = row[Middle(region.X + x, source.Extent.Width, size.Width) - source.Origin.X];
        }

        private static int Middle(int at, int full, int size) => (int)((2L * at + 1L) * full / (2L * size));
    }

    private static AlphaConvention Blended(PixelContent content)
        => content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque ? alpha : AlphaConvention.Associated;

    extension(PixelStream stream) {
        [Description("The part of the picture its window holds, as a picture of its own")]
        public Fin<PixelStream> Rebased() {
            Rectangle window = stream.Window;
            return window == new Rectangle(Point.Empty, new Size(stream.Extent.Width, stream.Extent.Height)) ? stream :
                PixelExtent.Validated(window.Width, window.Height).Map(extent => PixelStream.Declared(extent, stream.Content) with {
                    Integers = stream.Integers,
                    Read = region => stream.Read(region with { X = region.X + window.X, Y = region.Y + window.Y }).Bind(frame => {
                        Point origin = new(frame.Origin.X - window.X, frame.Origin.Y - window.Y);
                        return IO.lift(frame.UInt32Samples.Match(
                            Some: samples => PixelFrame.Integers(samples, extent, origin),
                            None: Fin<PixelFrame> () => new PixelFrame(origin, frame.Size, extent, frame.Content, block => frame.Block.CopyTo(block))));
                    }),
                });
        }

        [Description("The same picture at a smaller size, read a strip at a time. A pixel is the mean of what it covers, or the one in its middle where values must not mix")]
        public Fin<PixelStream> Reduced(PixelExtent size, bool averaged = true) {
            PixelExtent full = stream.Extent;
            return stream.Extent == size ? stream :
                from whole in Fault.Unless(stream.Window == new Rectangle(Point.Empty, new Size(full.Width, full.Height)) && !stream.Integers, ImagingReason.Unsupported, (stream.Window, stream.Integers))
                from smaller in Fault.Unless(size.Width <= full.Width && size.Height <= full.Height, ImagingReason.Range, (full, size))
                let content = averaged ? stream.Content.WithAlpha(Blended(stream.Content)) : stream.Content
                select PixelStream.Declared(size, content) with {
                    Read = region => IO.lift(PixelExtent.Validated(region.Width, region.Height)).Bind(extent => PixelFrame.Filled(region.Location, extent, size, content, Filled(region))),
                };

            Func<Memory2D<Vector4>, IO<Unit>> Filled(Rectangle region) {
                int rows = (int)long.Max(1L, (long)PixelStream.Rows(full.Width, 1, 1) * size.Height / full.Height);
                return pixels => Enumerable.Sequence(0, region.Height - 1, rows).IterM(top => {
                    Rectangle strip = new(region.X, region.Y + top, region.Width, int.Min(rows, region.Height - top));
                    Memory2D<Vector4> target = pixels[top..(top + strip.Height), ..];
                    return stream.Covering(Source(strip)).Bind(read => IO.lift(() => {
                        if (averaged) ParallelHelper.For(0, strip.Height, new Averaging(read, size, strip, target));
                        else ParallelHelper.For(0, strip.Height, new Picking(read, size, strip, target));
                    }));
                });
            }

            Rectangle Source(Rectangle strip)
                => Rectangle.FromLTRB((int)((long)strip.Left * full.Width / size.Width), (int)((long)strip.Top * full.Height / size.Height),
                    (int)(((long)strip.Right * full.Width + size.Width - 1L) / size.Width), (int)(((long)strip.Bottom * full.Height + size.Height - 1L) / size.Height));
        }
    }
}
