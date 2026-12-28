using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PixelReader(PixelExtent Extent, Rectangle Window, PixelContent Content, Func<Rectangle, IO<PixelFrame>> Read) {
    private const long HeldBytes = 1L << 28;

    public bool Integers { get; init; }

    private bool Fills => Window == new Rectangle(0, 0, Extent.Width, Extent.Height);

    // --- [CREATION]

    public static implicit operator PixelReader(PixelFrame frame)
        => new(frame.Extent, frame.Window, frame.Content, _ => IO.pure(frame)) { Integers = frame.UInt32Samples.IsSome };

    public static PixelReader Declared(PixelExtent extent, PixelContent content)
        => new(extent, new Rectangle(0, 0, extent.Width, extent.Height), content, static region => IO.fail<PixelFrame>(Fault.Of(ImagingReason.NoSamples, region)));

    [Description("Pixels a file decodes into place, a region at a time, with the areas it could not fill")]
    internal static PixelReader Decoded(PixelExtent extent, PixelContent content, string path, bool partial, Func<Rectangle, Memory2D<Vector4>, CancellationToken, IEnumerable<PixelDamage>> fill)
        => Declared(extent, content) with {
            Read = region => IO.lift(Fin<PixelFrame> (environment) => PixelExtent.Validated(region.Width, region.Height).Bind(size => {
                (PixelFrame frame, Memory2D<Vector4> canvas) = PixelFrame.Blank(region.Location, size, extent, content);
                return frame.Checked(path, partial, fill(region, canvas, environment.Token));
            })),
        };

    public static PixelReader Mapped(PixelExtent extent, PixelContent content, Func<ReadOnlySpan2D<float>> samples)
        => Declared(extent, content) with {
            Read = region => IO.lift(() => PixelExtent.Validated(region.Width, region.Height).Bind(size => {
                ReadOnlySpan2D<float> source = samples();
                int lanes = source.Width / extent.Width;
                return Fault.Unless(source.Height >= extent.Height && lanes is >= 1 and <= 4, ImagingReason.Mismatch, (source.Width, source.Height, extent))
                    .Map(_ => new PixelFrame(region.Location, size, extent, content, block => Lanes(samples(), lanes, region, block)));
            })),
        };

    private static void Lanes(ReadOnlySpan2D<float> source, int lanes, Rectangle region, Span<float> block) {
        MemoryMarshal.Cast<float, Vector4>(block).Fill(Vector4.UnitW);
        for (int row = 0; row < region.Height; row++)
            source.GetRowSpan(region.Y + row).Slice(region.X * lanes, region.Width * lanes).AsSpan2D(region.Width, lanes)
                .CopyTo(block.Slice(4 * row * region.Width, 4 * region.Width).AsSpan2D(region.Width, 4)[.., ..lanes]);
    }

    public static Seq<PixelReader> Together(PixelExtent extent, Rectangle window, Seq<PixelContent> contents, Func<Rectangle, IO<Seq<PixelFrame>>> read) {
        Atom<Option<(Rectangle Region, Seq<PixelFrame> Frames)>> latest = Atom(Option<(Rectangle Region, Seq<PixelFrame> Frames)>.None);
        return contents.Map((content, index) => new PixelReader(extent, window, content, region =>
            from held in IO.lift(() => latest.Value.Filter(row => row.Region == region))
            from frames in held.Match(Some: static row => IO.pure(row.Frames), None: () => read(region).Map(rendered => {
                _ = latest.Swap(_ => Some((region, rendered)));
                return rendered;
            }))
            from frame in IO.lift(Fault.Unless(frames.Count == contents.Count, ImagingReason.Miscounted, (frames.Count, contents.Count)).Map(_ => frames[index]))
            select frame)).Strict();
    }

    internal PixelReader As(PixelContent content) => this with { Content = content, Read = region => Read(region).Map(frame => frame.As(content)) };

    [Description("A picture whose first region reads all of it, kept for the regions after")]
    internal static PixelReader Whole(PixelExtent extent, Rectangle window, PixelContent content, IO<PixelFrame> read) {
        Atom<Option<PixelFrame>> kept = Atom(Option<PixelFrame>.None);
        return new(extent, window, content, _ => kept.ValueIO.Bind(held => held.Match(
            Some: IO.pure, None: () => read.Bind(frame => kept.SwapIO(_ => Some(frame)).Map(_ => frame)))));
    }

    [Description("The picture upright, from the orientation its file states. One stored turned is read whole")]
    internal PixelReader Turned(int orientation) {
        PixelExtent upright = orientation >= 5 ? Extent.Transposed : Extent;
        return orientation is < 2 or > 8 ? this
            : Whole(upright, new Rectangle(0, 0, upright.Width, upright.Height), Content, Read(Window).Map(frame => frame.Turned(orientation)));
    }

    [Description("The same picture in another encoding, each part converted as it is read")]
    public PixelReader Converted(ColorEncoding target)
        => Content.Encoding == Some(target) ? this : this with { Content = Content.Converted(target), Read = region => Read(region).Bind(frame => IO.lift(() => frame.Converted(target))) };

    // --- [REGIONS]

    [Description("The pixels of one region, or of the whole window")]
    public IO<PixelFrame> Cut(Option<Rectangle> region = default)
        => region.Map(asked => Rectangle.Intersect(Window, asked)).IfNone(Window) switch {
            { Width: > 0, Height: > 0 } held => Read(held).Bind(frame => IO.lift(frame.Cut(held))),
            _ => IO.fail<PixelFrame>(Fault.Of(ImagingReason.NoSamples, region)),
        };

    [Description("The part of the picture its window holds, as a picture of its own")]
    public Fin<PixelReader> Rebased()
        => Fills ? this : PixelExtent.Validated(Window.Width, Window.Height).Map(extent => Declared(extent, Content) with {
            Integers = Integers,
            Read = region => Read(region with { X = region.X + Window.X, Y = region.Y + Window.Y }).Map(frame =>
                frame.Placed(new Point(frame.Origin.X - Window.X, frame.Origin.Y - Window.Y), extent)),
        });

    [Description("The same picture at a smaller size, read a strip at a time. A pixel is the mean of what it covers, or the one in its middle where values must not mix")]
    public Fin<PixelReader> Reduced(PixelExtent size, bool averaged = true) {
        return Extent == size ? this :
            from whole in Fault.Unless(Fills && !Integers, ImagingReason.Unsupported, (Window, Integers))
            from smaller in Fault.Unless(size.Width <= Extent.Width && size.Height <= Extent.Height, ImagingReason.Range, (Extent, size))
            let content = averaged ? Content.WithAlpha(Averaging.Blended(Content)) : Content
            select Declared(size, content) with {
                Read = region => IO.lift(PixelExtent.Validated(region.Width, region.Height)).Bind(extent => PixelFrame.Filled(region.Location, extent, size, content, Filled(region))),
            };

        Func<Memory2D<Vector4>, IO<Unit>> Filled(Rectangle region) {
            int rows = (int)long.Max(1L, (long)Rows(Extent.Width, 1, 1) * size.Height / Extent.Height);
            return pixels => Enumerable.Sequence(0, region.Height - 1, rows).IterM(top => {
                Rectangle strip = new(region.X, region.Y + top, region.Width, int.Min(rows, region.Height - top));
                Memory2D<Vector4> target = pixels[top..(top + strip.Height), ..];
                return Covering(Source(strip)).Bind(read => IO.lift(() => {
                    if (averaged) ParallelHelper.For(0, strip.Height, new Averaging(read, size, strip, target));
                    else ParallelHelper.For(0, strip.Height, new Picking(read, size, strip, target));
                }));
            });
        }

        Rectangle Source(Rectangle strip)
            => Rectangle.FromLTRB((int)((long)strip.Left * Extent.Width / size.Width), (int)((long)strip.Top * Extent.Height / size.Height),
                (int)(((long)strip.Right * Extent.Width + size.Width - 1L) / size.Width), (int)(((long)strip.Bottom * Extent.Height + size.Height - 1L) / size.Height));
    }

    [Description("Squares of the picture at its own size, spread evenly and laid side by side, for what looks at single pixels of a picture too large to hold. There are no more of them across or down than stated")]
    public IO<PixelFrame> Sampled(int side, int most) {
        int held = int.Clamp(side, 1, Extent.ShortSide);
        (int columns, int rows) = (int.Clamp(most, 1, Extent.Width / held), int.Clamp(most, 1, Extent.Height / held));
        return from whole in IO.lift(Fault.Unless(Fills && !Integers, ImagingReason.Unsupported, (Window, Integers)))
               from sheet in IO.lift(PixelExtent.Validated(columns * held, rows * held))
               from drawn in PixelFrame.Filled(sheet, Content, pixels => toSeq(Enumerable.Range(0, columns * rows)).IterM(cell =>
                   Cut(new Rectangle(Place(cell % columns, columns, Extent.Width), Place(cell / columns, rows, Extent.Height), held, held)).Bind(square => IO.lift(() =>
                       square.View.Span.CopyTo(pixels.Span.Slice(cell / columns * held, cell % columns * held, held, held))))))
               select drawn;

        int Place(int at, int count, int length) => (int)((2L * at + 1L) * (length - held) / (2L * count));
    }

    private readonly struct Averaging(PixelFrame source, PixelExtent size, Rectangle region, Memory2D<Vector4> pixels) : IAction {
        internal static AlphaConvention Blended(PixelContent content)
            => content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Opaque ? alpha : AlphaConvention.Associated;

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

    [Description("The same picture, and what its file states once each row has been read, with the light levels of those rows where PQ or HLG leaves them out")]
    internal (PixelReader Pixels, IO<FileMetadata> Metadata) Metered(FileMetadata stated) {
        return Content.Encoding.Map(static encoding => encoding.Transfer)
            .Filter(transfer => transfer is Transfer.Pq or Transfer.Hlg && (stated.Peak.IsNone || stated.Average.IsNone))
            .Map(static transfer => transfer.Range.WhiteLuminance).Match(
                Some: white => {
                    LightMeter light = new();
                    return (this with { Read = region => Read(region).Bind(frame => light.Measured(frame, region)) },
                        light.Levels.ValueIO.Map(level => stated.Levelled(
                            UnitsNet.Luminance.FromNits(level.Most * white), UnitsNet.Luminance.FromNits(level.Sum * white / ((double)Extent.Width * Extent.Height)))));
                },
                None: () => (this, IO.pure(stated)));
    }

    private sealed class LightMeter {
        internal Atom<(float Most, double Sum)> Levels { get; } = Atom((Most: 0f, Sum: 0d));

        internal IO<PixelFrame> Measured(PixelFrame frame, Rectangle region) {
            (float most, double sum) = frame.Light(region.Top, region.Bottom);
            return Levels.SwapIO(held => (Most: float.Max(held.Most, most), Sum: held.Sum + sum)).Map(_ => frame);
        }
    }

    // --- [BANDS]

    [Description("Hands over whole rows from the top, many at a time, with the index of the first. The next are read once these have been taken")]
    public IO<Unit> ReadRows(AlphaConvention alpha, Action<int, ReadOnlySpan<Vector4>> rows, Option<ColorEncoding> encoding = default)
        => Bands([this], 1, (_, band, frame) => IO.lift(() => frame.Read(band.Top, band.Bottom, alpha, rows, encoding)));

    internal IO<PixelFrame> Covering(Rectangle region)
        => Read(region).Bind(frame => IO.lift(Fault.Unless(
            frame.Window.Contains(region) && frame.Extent == Extent && frame.Content == Content && frame.UInt32Samples.IsSome == Integers,
            ImagingReason.Mismatch, (region, frame.Window, frame.Extent)).Map(_ => frame)));

    internal static int Rows(int width, int streams, int multiple)
        => multiple * (int)long.Max(1, HeldBytes / ((long)Unsafe.SizeOf<Vector4>() * width * int.Max(1, streams) * multiple));

    internal static IO<Unit> Bands(Seq<PixelReader> streams, int multiple, Func<int, (int Top, int Bottom), PixelFrame, IO<Unit>> step) {
        PixelExtent extent = streams[0].Extent;
        int rows = Rows(extent.Width, streams.Count, multiple);
        return Enumerable.Sequence(0, extent.Height - 1, rows).SelectMany(top => Enumerable.Range(0, streams.Count).Select(index => (Top: top, Index: index))).IterM(row => {
            int bottom = (int)long.Min(extent.Height, (long)row.Top + rows);
            PixelReader stream = streams[row.Index];
            return (Rectangle.Intersect(stream.Window, Rectangle.FromLTRB(0, row.Top, extent.Width, bottom)) switch {
                { Width: > 0, Height: > 0 } region => stream.Covering(region),
                _ => IO.lift(() => new PixelFrame(new Point(-1, -1), PixelExtent.Single, extent, stream.Content, static block => block.Clear())),
            }).Bind(frame => step(row.Index, (row.Top, bottom), frame));
        });
    }

    internal static IO<Unit> Strips(Seq<PixelReader> streams, int rows, Action<int, int, PixelFrame, ArrayPoolBufferWriter<byte>> encode,
        Func<int, int, ArrayPoolBufferWriter<byte>, CancellationToken, ValueTask<Fin<Unit>>> commit)
        => Bands(streams, rows, (stream, band, frame) => {
            int first = band.Top / rows;
            return Kernels.Ordered((int)(((long)band.Bottom - band.Top + rows - 1) / rows),
                (strip, coded) => encode(stream, first + strip, frame, coded),
                (strip, coded, token) => commit(stream, first + strip, coded, token));
        });

    internal static Fin<(PixelExtent Extent, Option<ColorEncoding> Encoding)> Canvas(Seq<PixelReader> streams)
        => from canvas in streams.Head.ToFin(Fault.Of(ImagingReason.NoSamples, streams.Count))
           from matched in streams.Map(static (stream, index) => (stream.Extent, Index: index))
               .Traverse(entry => Fault.Unless(entry.Extent == canvas.Extent, ImagingReason.Mismatch, entry.Extent, entry.Index)).As()
           from encoding in streams.Choose(static stream => stream.Content.Encoding).Distinct().Strict() switch {
               [] => Fin.Succ(Option<ColorEncoding>.None),
               [var one] => Some(one),
               var several => Fault.Of(ImagingReason.Mismatch, several),
           }
           select (canvas.Extent, encoding);

    // --- [PUBLICATION]

    internal ImageFacts Facts
        => (Content switch {
            PixelContent.Values => ImageFacts.Unbounded,
            PixelContent.Colors colors => (colors.Alpha == AlphaConvention.Opaque ? ImageFacts.None : ImageFacts.Alpha)
                | (colors.Stated.Exists(static stated => stated.Transfer is Transfer.Linear) ? ImageFacts.Unbounded : ImageFacts.None)
                | (colors.Stated.Exists(static stated => stated != ColorEncoding.Srgb) ? ImageFacts.Color : ImageFacts.None),
        })
        | (Integers ? ImageFacts.Integers : ImageFacts.None)
        | (Fills ? ImageFacts.None : ImageFacts.Window);

    public IO<Unit> Save(string path, OutputDepth depth, Option<FileMetadata> metadata = default)
        => IO.lift(PictureFile.Of(this, path, depth)).Bind(file => file.Save(path, metadata.IfNone(FileMetadata.Empty)));
}
