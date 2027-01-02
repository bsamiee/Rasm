using System.Collections.Generic;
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

    private readonly struct Picking<T>(PixelFrame source, ReadOnlyMemory2D<T> view, PixelExtent size, Rectangle region, Memory2D<T> pixels) : IAction where T : unmanaged {
        public void Invoke(int i) {
            ReadOnlySpan<T> row = view.Span.GetRowSpan(PixelExtent.Center(region.Y + i, size.Height, source.Extent.Height) - source.Origin.Y);
            Span<T> line = pixels.Span.GetRowSpan(i);
            for (int x = 0; x < line.Length; x++)
                line[x] = row[PixelExtent.Center(region.X + x, size.Width, source.Extent.Width) - source.Origin.X];
        }
    }

    private const long HeldBytes = 1L << 28;

    public bool Integers { get; init; }

    private bool Fills => Window == new Rectangle(0, 0, Extent.Width, Extent.Height);

    internal ImageFacts Facts
        => (Content switch {
            PixelContent.Values => ImageFacts.Unbounded,
            PixelContent.Colors colors => (colors.Alpha == AlphaConvention.Opaque ? ImageFacts.None : ImageFacts.Alpha)
                | (colors.Stated.Exists(static stated => stated.Transfer is Transfer.Linear) ? ImageFacts.Unbounded : ImageFacts.None)
                | (colors.Stated.Exists(static stated => stated != ColorEncoding.Srgb) ? ImageFacts.Color : ImageFacts.None),
        })
        | (Integers ? ImageFacts.Integers : ImageFacts.None)
        | (Fills ? ImageFacts.None : ImageFacts.Window);

    public static implicit operator PixelReader(PixelFrame frame)
        => new(frame.Extent, frame.Window, frame.Content, _ => IO.pure(frame)) { Integers = frame.UInt32Samples.IsSome };

    public static PixelReader Declared(PixelExtent extent, PixelContent content)
        => new(extent, new Rectangle(0, 0, extent.Width, extent.Height), content, static region => IO.fail<PixelFrame>(Fault.Of(ImagingReason.NoSamples, region)));

    internal static PixelReader Decoded(PixelExtent extent, PixelContent content, string path, bool partial, Func<Rectangle, Memory2D<Vector4>, CancellationToken, IEnumerable<PixelDamage>> fill)
        => Declared(extent, content) with {
            Read = region => IO.lift(Fin<PixelFrame> (environment) => PixelExtent.Validated(region.Width, region.Height).Bind(size => {
                (PixelFrame frame, Memory2D<Vector4> canvas) = PixelFrame.Blank(region.Location, size, extent, content);
                return frame.Checked(path, partial, fill(region, canvas, environment.Token));
            })),
        };

    public static PixelReader Mapped(PixelExtent extent, PixelContent content, Func<ReadOnlySpan2D<float>> samples)
        => Declared(extent, content) with {
            Read = region => IO.lift(() => PixelExtent.Validated(region.Width, region.Height).Bind(Fin<PixelFrame> (size) => {
                ReadOnlySpan2D<float> source = samples();
                int lanes = source.Width / extent.Width;
                if (source.Height < extent.Height || lanes is < 1 or > 4)
                    return Fault.Of(ImagingReason.Mismatch, (source.Width, source.Height, extent));

                (PixelFrame frame, Memory2D<Vector4> pixels) = PixelFrame.Blank(region.Location, size, extent, content);
                pixels.Span.Fill(Vector4.UnitW);
                for (int row = 0; row < size.Height; row++)
                    source.GetRowSpan(region.Y + row).Slice(region.X * lanes, size.Width * lanes).AsSpan2D(size.Width, lanes)
                        .CopyTo(MemoryMarshal.Cast<Vector4, float>(pixels.Span.GetRowSpan(row)).AsSpan2D(size.Width, 4)[.., ..lanes]);
                return frame;
            })),
        };

    public static Seq<PixelReader> Together(PixelExtent extent, Rectangle window, Seq<PixelContent> contents, Func<Rectangle, IO<Seq<PixelFrame>>> read)
        => Together(extent, window, contents, 0, read);

    internal static Seq<PixelReader> Together(PixelExtent extent, Rectangle window, Seq<PixelContent> contents, int ahead, Func<Rectangle, IO<Seq<PixelFrame>>> read) {
        Atom<Option<(Rectangle Region, Seq<PixelFrame> Frames)>> latest = Atom(Option<(Rectangle Region, Seq<PixelFrame> Frames)>.None);
        return contents.Map((content, index) => new PixelReader(extent, window, content, region => Cached(region).Map(frames => frames[index]))).Strict();

        IO<Seq<PixelFrame>> Cached(Rectangle region)
            => latest.ValueIO.Bind(held => held.Filter(row => ahead > 0 ? row.Region.Contains(region) : row.Region == region).Match(
                Some: static row => IO.pure(row.Frames),
                None: () => Loaded(ahead > 0 ? region with { Height = int.Clamp(ahead, region.Height, window.Bottom - region.Y) } : region)));

        IO<Seq<PixelFrame>> Loaded(Rectangle region)
            => from frames in read(region)
               from matched in IO.lift(Fault.Unless(frames.Count == contents.Count, ImagingReason.Miscounted, (frames.Count, contents.Count)))
               from stored in latest.SwapIO(_ => Some((region, frames)))
               select frames;
    }

    internal PixelReader As(PixelContent content) => this with { Content = content, Read = region => Read(region).Map(frame => frame.As(content)) };

    internal static PixelReader Whole(PixelExtent extent, Rectangle window, PixelContent content, IO<PixelFrame> read) {
        Atom<Either<IO<PixelFrame>, PixelFrame>> kept = Atom(Left<IO<PixelFrame>, PixelFrame>(read));
        IO<PixelFrame> loaded = kept.ValueIO.Bind(held => held.Match(
            Left: open => open.Bind(frame => kept.SwapIO(_ => frame).Map(_ => frame)), Right: IO.pure));
        return new(extent, window, content, _ => loaded);
    }

    internal PixelReader Turned(int orientation) {
        PixelExtent upright = orientation >= 5 ? Extent.Transposed : Extent;
        return orientation is < 2 or > 8 ? this
            : Whole(upright, Extent.Turned(Window, orientation), Content, Read(Window).Map(frame => frame.Turned(orientation))) with { Integers = Integers };
    }

    public PixelReader Converted(ColorEncoding target)
        => Content.Encoding == Some(target) ? this : this with {
            Content = Content.Converted(target),
            Integers = false,
            Read = region => Read(region).Bind(frame => IO.lift(() => frame.Converted(target))),
        };

    // --- [REGIONS]

    public IO<PixelFrame> Cut(Option<Rectangle> region = default)
        => region.Map(asked => Rectangle.Intersect(Window, asked)).IfNone(Window) switch {
            { Width: > 0, Height: > 0 } held => Covering(held).Bind(frame => IO.lift(frame.Cut(held))),
            _ => IO.fail<PixelFrame>(Fault.Of(ImagingReason.NoSamples, region)),
        };

    public Fin<PixelReader> Rebased()
        => Fills ? this : PixelExtent.Validated(Window.Width, Window.Height).Map(extent => Declared(extent, Content) with {
            Integers = Integers,
            Read = region => Read(region with { X = region.X + Window.X, Y = region.Y + Window.Y }).Map(frame =>
                frame.Placed(new Point(frame.Origin.X - Window.X, frame.Origin.Y - Window.Y), extent)),
        });

    public Fin<PixelReader> Reduced(PixelExtent size, bool averaged = true) {
        return this switch {
            _ when Extent == size => this,
            { Fills: false } => Rebased().Bind(reader => reader.Reduced(size, averaged)),
            _ when averaged && Content.Encoding.ValueUnsafe() is ColorEncoding { Transfer: not Transfer.Linear } encoded =>
                Converted(ColorEncoding.Linear(encoded.Gamut)).Reduced(size).Map(reader => reader.Converted(encoded)),
            _ => from whole in Fault.Unless(!averaged || !Integers, ImagingReason.Unsupported, (Window, Integers))
                 from smaller in Fault.Unless(size.Width <= Extent.Width && size.Height <= Extent.Height, ImagingReason.Range, (Extent, size))
                 let content = averaged ? Content.WithAlpha(Averaging.Blended(Content)) : Content
                 select Declared(size, content) with {
                     Integers = Integers,
                     Read = region => IO.lift(PixelExtent.Validated(region.Width, region.Height)).Bind(extent => Integers
                         ? Picked(region, extent)
                         : PixelFrame.Filled(region.Location, extent, size, content, Filled(region))),
                 },
        };

        IO<PixelFrame> Picked(Rectangle region, PixelExtent extent)
            => from read in Covering(size.Scaled(region, Extent))
               from samples in IO.lift(read.UInt32Samples.ToFin(Fault.Of(ImagingReason.Missing, region)))
               from frame in IO.lift(Fin<PixelFrame> () => {
                   Memory2D<uint> integers = new(new uint[checked(extent.Width * extent.Height)], extent.Height, extent.Width);
                   ParallelHelper.For(0, extent.Height, new Picking<uint>(read, samples, size, region, integers));
                   return PixelFrame.Integers(integers, size, region.Location);
               })
               select frame.As(Content);

        Func<Memory2D<Vector4>, IO<Unit>> Filled(Rectangle region) {
            int rows = (int)long.Max(1L, (long)Rows(Extent.Width, 1, 1) * size.Height / Extent.Height);
            return pixels => Enumerable.Sequence(0, region.Height - 1, rows).IterM(top => {
                Rectangle strip = new(region.X, region.Y + top, region.Width, int.Min(rows, region.Height - top));
                Memory2D<Vector4> target = pixels[top..(top + strip.Height), ..];
                return Covering(size.Scaled(strip, Extent)).Bind(read => IO.lift(() => {
                    if (averaged) ParallelHelper.For(0, strip.Height, new Averaging(read, size, strip, target));
                    else ParallelHelper.For(0, strip.Height, new Picking<Vector4>(read, read.View, size, strip, target));
                }));
            });
        }
    }

    public IO<PixelFrame> Sampled(int side, int most) {
        int held = int.Clamp(side, 1, Extent.ShortSide);
        (int columns, int rows) = (int.Clamp(most, 1, Extent.Width / held), int.Clamp(most, 1, Extent.Height / held));
        return from whole in IO.lift(Fault.Unless(Fills && !Integers, ImagingReason.Unsupported, (Window, Integers)))
               from sheet in IO.lift(PixelExtent.Validated(columns * held, rows * held))
               from drawn in PixelFrame.Filled(sheet, Content, pixels => toSeq(Enumerable.Range(0, columns * rows)).IterM(cell => {
                   (int row, int column) = int.DivRem(cell, columns);
                   Rectangle area = new(PixelExtent.Center(column, columns, Extent.Width - held), PixelExtent.Center(row, rows, Extent.Height - held), held, held);
                   return Cut(area).Bind(square => IO.lift(() => square.View.Span.CopyTo(pixels.Span.Slice(row * held, column * held, held, held))));
               }))
               select drawn;
    }

    // --- [BANDS]

    public IO<Unit> ReadRows(AlphaConvention alpha, Action<int, ReadOnlySpan<Vector4>> rows, Option<ColorEncoding> encoding = default)
        => Bands([this], 1, (_, band, frame) => IO.lift(() => frame.Read(band.Top, band.Bottom, alpha, rows, encoding)));

    internal IO<PixelFrame> Covering(Rectangle region)
        => Read(region).Bind(frame => IO.lift(Fault.Unless(
            frame.Window.Contains(region) && frame.Extent == Extent && frame.Content == Content && frame.UInt32Samples.IsSome == Integers,
            ImagingReason.Mismatch, (region, frame.Window, frame.Extent)).Map(_ => frame)));

    internal static int Rows(int width, int streams, int multiple)
        => multiple * (int)long.Max(1, HeldBytes / ((long)Unsafe.SizeOf<Vector4>() * width * int.Max(1, streams) * multiple));

    internal static IO<Unit> Bands(Seq<PixelReader> streams, int multiple, Func<int, (int Top, int Bottom), PixelFrame, IO<Unit>> step)
        => Bands(streams, multiple, unit, (_, index, band, frame) => step(index, band, frame));

    internal IO<FileMetadata> Metered(FileMetadata stated, Option<double> white, Func<(int Top, int Bottom), PixelFrame, IO<Unit>> step)
        => Bands([this], 1, (Most: 0f, Sum: 0d), (light, _, band, frame) => {
            (float most, double sum) = white.IsSome ? frame.Light(band.Top, band.Bottom) : default;
            return step(band, frame).Map(_ => (Most: float.Max(light.Most, most), Sum: light.Sum + sum));
        }).Map(light => white.Fold(stated, (metadata, nits) => metadata.Levelled(
            UnitsNet.Luminance.FromNits(light.Most * nits), UnitsNet.Luminance.FromNits(light.Sum * nits / Extent.Count))));

    private static IO<T> Bands<T>(Seq<PixelReader> streams, int multiple, T initial, Func<T, int, (int Top, int Bottom), PixelFrame, IO<T>> step) {
        PixelExtent extent = streams[0].Extent;
        int rows = Rows(extent.Width, streams.Count, multiple);
        return Enumerable.Sequence(0, extent.Height - 1, rows).SelectMany(top => Enumerable.Range(0, streams.Count).Select(index => (Top: top, Index: index))).FoldM(initial, (state, row) => {
            int bottom = (int)long.Min(extent.Height, (long)row.Top + rows);
            PixelReader stream = streams[row.Index];
            return (Rectangle.Intersect(stream.Window, Rectangle.FromLTRB(0, row.Top, extent.Width, bottom)) switch {
                { Width: > 0, Height: > 0 } region => stream.Covering(region),
                _ => IO.lift(() => new PixelFrame(new Point(-1, -1), PixelExtent.Single, extent, stream.Content, static block => block.Clear())),
            }).Bind(frame => step(state, row.Index, (row.Top, bottom), frame));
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

    // --- [WRITING]

    public IO<Unit> Save(string path, OutputDepth depth, Option<FileMetadata> metadata = default, bool gainMap = false)
        => IO.lift(PictureFile.Of(this, path, depth, gainMap)).Bind(file => file.Save(path, metadata.IfNone(FileMetadata.Empty)));
}
