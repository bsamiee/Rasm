using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PixelStream(PixelExtent Extent, Rectangle Window, PixelContent Content, Func<Rectangle, IO<PixelFrame>> Read) {
    private const long HeldBytes = 1L << 28;
    private static readonly PixelExtent s_single = PixelExtent.Validated(1, 1).ThrowIfFail();

    public bool Integers { get; init; }

    public static implicit operator PixelStream(PixelFrame frame)
        => new(frame.Extent, frame.Window, frame.Content, _ => IO.pure(frame)) { Integers = frame.UInt32Samples.IsSome };

    public static PixelStream Declared(PixelExtent extent, PixelContent content)
        => new(extent, new Rectangle(Point.Empty, new Size(extent.Width, extent.Height)), content, static region => IO.fail<PixelFrame>(Fault.Of(ImagingReason.NoSamples, region)));

    public static PixelStream Mapped(PixelExtent extent, PixelContent content, Func<ReadOnlySpan2D<float>> samples)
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

    public static Seq<PixelStream> Together(PixelExtent extent, Rectangle window, Seq<PixelContent> contents, Func<Rectangle, IO<Seq<PixelFrame>>> read) {
        Atom<Option<(Rectangle Region, Seq<PixelFrame> Frames)>> latest = Atom(Option<(Rectangle Region, Seq<PixelFrame> Frames)>.None);
        return contents.Map((content, index) => new PixelStream(extent, window, content, region =>
            from held in IO.lift(() => latest.Value.Filter(row => row.Region == region))
            from frames in held.Match(Some: static row => IO.pure(row.Frames), None: () => read(region).Map(rendered => {
                _ = latest.Swap(_ => Some((region, rendered)));
                return rendered;
            }))
            from frame in IO.lift(Fault.Unless(frames.Count == contents.Count, ImagingReason.Miscounted, (frames.Count, contents.Count)).Map(_ => frames[index]))
            select frame)).Strict();
    }

    internal ImageFacts Facts
        => (Content switch {
            PixelContent.Values => ImageFacts.Unbounded,
            PixelContent.Colors colors => (colors.Alpha == AlphaConvention.Opaque ? ImageFacts.None : ImageFacts.Alpha)
                | (colors.Stated.Exists(static stated => stated.Transfer is Transfer.Linear) ? ImageFacts.Unbounded : ImageFacts.None)
                | (colors.Stated.Exists(static stated => stated != ColorEncoding.Srgb) ? ImageFacts.Color : ImageFacts.None),
        })
        | (Integers ? ImageFacts.Integers : ImageFacts.None)
        | (Window == new Rectangle(Point.Empty, new Size(Extent.Width, Extent.Height)) ? ImageFacts.None : ImageFacts.Window);

    // --- [REGIONS]

    internal IO<PixelFrame> Covering(Rectangle region)
        => Read(region).Bind(frame => IO.lift(Fault.Unless(
            frame.Window.Contains(region) && frame.Extent == Extent && frame.Content == Content && frame.UInt32Samples.IsSome == Integers,
            ImagingReason.Mismatch, (region, frame.Window, frame.Extent)).Map(_ => frame)));

    internal static Fin<PixelFrame> Cropped(PixelFrame frame, Option<Rectangle> region)
        => region.Map(asked => Rectangle.Intersect(frame.Window, asked)).IfNone(frame.Window) switch { { Width: < 1 } or { Height: < 1 } => Fault.Of(ImagingReason.NoSamples, region),
            var held when held == frame.Window => frame,
            var held => PixelExtent.Validated(held.Width, held.Height).Map(size => new PixelFrame(held.Location, size, frame.Extent, frame.Content, block =>
                frame.View.Span.Slice(held.Y - frame.Origin.Y, held.X - frame.Origin.X, held.Height, held.Width).CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))),
        };

    internal static int Rows(int width, int streams, int multiple)
        => multiple * (int)long.Max(1, HeldBytes / ((long)Unsafe.SizeOf<Vector4>() * width * int.Max(1, streams) * multiple));

    internal static IO<Unit> Bands(Seq<PixelStream> streams, int multiple, Func<int, (int Top, int Bottom), PixelFrame, IO<Unit>> step, int above = 0) {
        PixelExtent extent = streams[0].Extent;
        int rows = Rows(extent.Width, streams.Count, multiple);
        return Enumerable.Sequence(0, extent.Height - 1, rows).SelectMany(top => Enumerable.Range(0, streams.Count).Select(index => (Top: top, Index: index))).IterM(row => {
            int bottom = (int)long.Min(extent.Height, (long)row.Top + rows);
            PixelStream stream = streams[row.Index];
            return (Rectangle.Intersect(stream.Window, Rectangle.FromLTRB(0, int.Max(0, row.Top - above), extent.Width, bottom)) switch {
                { Width: > 0, Height: > 0 } region => stream.Covering(region),
                _ => IO.lift(() => new PixelFrame(new Point(-1, -1), s_single, extent, stream.Content, static block => block.Clear())),
            }).Bind(frame => step(row.Index, (row.Top, bottom), frame));
        });
    }

    internal static IO<Unit> Strips(Seq<PixelStream> streams, int rows, Action<int, int, PixelFrame, ArrayPoolBufferWriter<byte>> encode,
        Func<int, int, ArrayPoolBufferWriter<byte>, CancellationToken, ValueTask<Fin<Unit>>> commit, int above = 0)
        => Bands(streams, rows, (stream, band, frame) => {
            int first = band.Top / rows;
            return Kernels.Ordered((int)(((long)band.Bottom - band.Top + rows - 1) / rows),
                (strip, coded) => encode(stream, first + strip, frame, coded),
                (strip, coded, token) => commit(stream, first + strip, coded, token));
        }, above);

    internal static Fin<(PixelExtent Extent, Option<ColorEncoding> Encoding)> Canvas(Seq<PixelStream> streams)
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

    public IO<Unit> Save(string path, OutputDepth depth, Option<FileMetadata> metadata = default)
        => from file in IO.lift(ImageFile.Of(this, path, depth))
           from target in IO.lift(FilePath.From(Path.GetFullPath(path)))
           from saved in FilePublication.Write(target, stream => file.Write(metadata.IfNone(FileMetadata.Empty), stream))
           select saved;
}
