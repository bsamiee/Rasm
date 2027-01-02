using System.Buffers;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using DotNext.IO;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RadianceFiles {
    private sealed record Header(Seq<(string Key, string Value)> Variables, (char Name, bool Ascends, int Count) Lines, (char Name, bool Ascends, int Count) Samples) {
        public FileMetadata Metadata {
            get {
                Option<TimeSpan> offset =
                    from local in Find(Captured).Bind(FileMetadata.Local)
                    from universal in Find(Universal).Bind(FileMetadata.Local)
                    select local - universal;
                return FileMetadata.Of(Find(Software), Seq((Find(Captured), offset)), None, Variables.Filter(static row => !Reserved(row.Key)));
            }
        }

        public Fin<Gamut> Chromaticities
            => Find(Primaries).Match(
                Some: static text => LutText.Numbers(text).Bind(static held => Gamut.Of(toSeq(held).Map(static at => (double)at)).ToOption())
                    .ToFin(Fault.Of(ImagingReason.Malformed, (Primaries, text))),
                None: static () => Gamut.StandardRgb);

        public Fin<Vector3> Gain
            => Variables.Filter(static row => row.Key is Exposure or Correction)
                .Traverse(static row => LutText.Numbers(row.Value).Bind(static held => held switch {
                    [> 0f and var one] => Some(new Vector3(one)),
                    [> 0f and var red, > 0f and var green, > 0f and var blue] => Some(new Vector3(red, green, blue)),
                    _ => None,
                }).ToFin(Fault.Of(ImagingReason.Malformed, row))).As()
                .Map(static gains => Vector3.One / gains.Fold(Vector3.One, static (total, gain) => total * gain));

        public Option<string> Find(string key) => Variables.Find(row => string.Equals(row.Key, key, StringComparison.Ordinal)).Map(static row => row.Value);
    }

    private sealed class Scanlines(Stream stream, Header header) {
        private readonly Lock _gate = new();
        private readonly long[] _starts = [stream.Position, .. new long[header.Lines.Count]];
        private int _known;

        internal Option<PixelDamage> Fill(Rectangle region, Matrix4x4 light, Memory2D<Vector4> canvas, CancellationToken token) {
            (int low, int high, int start, int end) = header.Lines.Name is 'X'
                ? (region.Left, region.Right, region.Top, region.Bottom) : (region.Top, region.Bottom, region.Left, region.Right);
            int first = header.Lines.Ascends ? low : header.Lines.Count - high;
            int width = header.Samples.Count;
            using MemoryOwner<byte> owner = MemoryOwner<byte>.Allocate(checked(4 * width));
            Span2D<Vector4> pixels = canvas.Span;
            pixels.Clear();
            for (int line = first; line < first + high - low; line++) {
                token.ThrowIfCancellationRequested();
                if (!Read(line, owner.Span)) return new PixelDamage(region, Fault.Of(ImagingReason.Malformed, line));

                ReadOnlySpan<byte> coded = owner.Span;
                int across = header.Lines.Ascends ? line : header.Lines.Count - 1 - line;
                for (int along = start; along < end; along++) {
                    int sample = header.Samples.Ascends ? along : width - 1 - along;
                    (int y, int x) = header.Lines.Name is 'X' ? (along, across) : (across, along);
                    byte exponent = coded[3 * width + sample];
                    Vector3 stored = new Vector3(coded[sample] + 0.5f, coded[width + sample] + 0.5f, coded[2 * width + sample] + 0.5f) * (exponent is 0 ? 0f : float.ScaleB(1f, exponent - 136));
                    pixels[y - region.Top, x - region.Left] = new Vector4(Vector3.Transform(stored, light), 1f);
                }
            }

            return None;
        }

        private bool Read(int line, Span<byte> planes) {
            lock (_gate) {
                int next = int.Min(_known, line);
                do {
                    stream.Position = _starts[next];
                    if (!Scanline(stream, planes, header.Samples.Count)) return false;

                    _starts[++next] = stream.Position;
                    _known = int.Max(_known, next);
                } while (next <= line);

                return true;
            }
        }
    }

    private const string Signature = "#?RADIANCE\n";
    private const string Format = "FORMAT";
    private const string Rgbe = "32-bit_rle_rgbe";
    private const string Xyze = "32-bit_rle_xyze";
    private const string Software = "SOFTWARE";
    private const string Captured = "CAPDATE";
    private const string Universal = "GMT";
    private const string Exposure = "EXPOSURE";
    private const string Correction = "COLORCORR";
    private const string Primaries = "PRIMARIES";
    private const int LongestLiteral = 128;

    private static readonly SearchValues<char> s_breaks = SearchValues.Create("\0\r\n");

    private static bool Reserved(string key) => key is Format or Software or Captured or Universal or Exposure or Correction or Primaries;

    // --- [READING]

    internal static IO<OpenedImage> Image(ImageBytes bytes, string path)
        => from stream in use(bytes.Open)
           from header in IO.lift(() => Opened(stream, path))
           let lines = new Scanlines(stream, header)
           select OpenedImage.Of(header.Metadata, reading => IO.lift(Pixels(lines, header, path, reading)));

    private static Fin<PixelReader> Pixels(Scanlines lines, Header header, string path, ImageReading reading)
        => from gamut in header.Chromaticities
           from gain in header.Gain
           from space in header.Find(Format).IfNone(Rgbe) switch {
               Rgbe => Fin.Succ(Matrix4x4.Identity),
               Xyze => gamut.FromXyz,
               var other => Fault.Of(ImagingReason.Unsupported, (path, other)),
           }
           from extent in header.Lines.Name is 'X'
               ? PixelExtent.Validated(header.Lines.Count, header.Samples.Count) : PixelExtent.Validated(header.Samples.Count, header.Lines.Count)
           let light = space * Matrix4x4.CreateScale(gain)
           let content = reading.Values ? (PixelContent)new PixelContent.Values() : new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Linear(gamut))
           select PixelReader.Decoded(extent, content, path, reading.Partial, (region, canvas, token) => lines.Fill(region, light, canvas, token).AsEnumerable());

    private static Fin<Header> Opened(Stream stream, string path) {
        Seq<(string Key, string Value)> variables = toSeq(Enumerable.InfiniteSequence(0, 1).Select(_ => Line()).TakeWhile(static line => line.Length > 0))
            .Filter(static line => line[0] is not '#')
            .Choose(static line => line.Split('=', 2) is [{ Length: > 0 } key, var value] ? Some((Key: key.Trim(), Value: value.Trim())) : None).Strict();
        string resolution = Line();
        string[] parts = resolution.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        return from first in Axis(0)
               from second in Axis(2)
               from crossed in Fault.Unless(first.Name != second.Name, ImagingReason.Malformed, resolution)
               select new Header(variables, first, second);

        string Line() => Encoding.UTF8.GetString([.. Enumerable.InfiniteSequence(0, 1).Select(_ => stream.ReadByte())
            .TakeWhile(static next => next is not ('\n' or -1)).Select(static next => (byte)next)]).TrimEnd('\r');

        Fin<(char Name, bool Ascends, int Count)> Axis(int at)
            => parts.Length is 4 && parts[at] is [('+' or '-') and var sign, ('X' or 'Y') and var name]
                && int.TryParse(parts[at + 1], NumberStyles.None, CultureInfo.InvariantCulture, out int count) && count > 0
                    ? (name, (sign is '+') == (name is 'X'), count)
                    : Fault.Of(ImagingReason.Malformed, (path, resolution));
    }

    private static bool Scanline(Stream stream, Span<byte> planes, int width) {
        Span<byte> opening = stackalloc byte[4];
        return stream.ReadAtLeast(opening, opening.Length, throwOnEndOfStream: false) == opening.Length
            && (opening is [2, 2, < 128, _] && width is >= 8 and <= short.MaxValue
                ? (opening[2] << 8 | opening[3]) == width && Components(stream, planes, width)
                : Pixels(stream, planes, width, opening));
    }

    private static bool Components(Stream stream, Span<byte> planes, int width) {
        for (int component = 0; component < 4; component++) {
            Span<byte> plane = planes.Slice(component * width, width);
            while (!plane.IsEmpty) {
                int code = stream.ReadByte();
                int count = code > LongestLiteral ? code - LongestLiteral : code;
                if (count < 1 || count > plane.Length) return false;

                if (code <= LongestLiteral) {
                    if (stream.ReadAtLeast(plane[..count], count, throwOnEndOfStream: false) < count) return false;
                } else if (stream.ReadByte() is >= 0 and var value) plane[..count].Fill((byte)value);
                else return false;

                plane = plane[count..];
            }
        }

        return true;
    }

    private static bool Pixels(Stream stream, Span<byte> planes, int width, Span<byte> pixel) {
        int shift = 0;
        for (int at = 0; at < width;) {
            bool repeats = pixel is [1, 1, 1, _];
            long count = repeats ? (long)pixel[3] << shift : 1;
            if (count > width - at || (repeats && (at is 0 || shift > 24))) return false;

            for (int component = 0; component < 4; component++) {
                Span<byte> plane = planes.Slice(component * width, width);
                plane.Slice(at, (int)count).Fill(repeats ? plane[at - 1] : pixel[component]);
            }

            shift = repeats ? shift + 8 : 0;
            at += (int)count;
            if (at < width && stream.ReadAtLeast(pixel, pixel.Length, throwOnEndOfStream: false) < pixel.Length) return false;
        }

        return true;
    }

    // --- [WRITING]

    internal static IO<Unit> Written(PictureFile.Raster file, FileMetadata metadata, Stream stream)
        => (from linear in IO.lift(Fault.Unless(file.Pixels.Content.Encoding.ForAll(static encoding => encoding.Transfer is Transfer.Linear), ImagingReason.Unsupported, file.Pixels.Content))
            from valid in IO.lift(metadata.Fields.ToSeq().Find(static field => field.Key.Length is 0 || field.Key[0] is '#' || field.Key.Contains('=', StringComparison.Ordinal)
                    || Reserved(field.Key) || field.Key.AsSpan().ContainsAny(s_breaks) || field.Value.AsSpan().ContainsAny(s_breaks))
                .Match<Fin<Unit>>(Some: static field => Fault.Of(ImagingReason.Malformed, field.Key), None: static () => unit))
            let universal = metadata with { Created = metadata.Created.Map(static created => created.ToUniversalTime()) }
            from opened in PictureFile.Sent(stream, Encoding.UTF8.GetBytes(Signature + string.Concat(Seq(
                    Stated(Software, metadata.Software), Stated(Captured, metadata.Stamp), Stated(Universal, universal.Stamp),
                    metadata.Fields.ToSeq().Map(static field => $"{field.Key}={field.Value}"),
                    Stated(Primaries, file.Pixels.Content.Encoding.Map(static encoding => string.Join(' ', encoding.Gamut.Coordinates.Map(static at => ((float)at).ToString(CultureInfo.InvariantCulture))))))
                .Flatten().Map(static line => $"{line}\n"))))
            from body in use(() => {
                bool header = true;
                return Stream.CreateWritable((bytes, destination) => {
                    int end = header ? bytes.IndexOf((byte)'\n') : -1;
                    header = header && end < 0;
                    if (!header) destination.Write(bytes[(end + 1)..]);
                }, stream, static destination => destination.Flush(), static (destination, token) => destination.FlushAsync(token));
            })
            from written in RasterFiles.Written(file, FileMetadata.Empty, body)
            select written).Bracket();

    private static Seq<string> Stated(string key, Option<string> value) => value.Map(held => $"{key}={held}").ToSeq();
}
