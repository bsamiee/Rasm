using System.Buffers.Binary;
using System.Collections.Generic;
using System.Drawing;
using System.IO.Hashing;
using System.IO.MemoryMappedFiles;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Enumerables;
using Microsoft.Win32.SafeHandles;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LaneRange(Vector4 Least, Vector4 Most) {
    internal bool IsConstant => Least == Most;

    public static LaneRange Of(MaterialProperty property, material_texel least, material_texel most) => new(least.Values(property), most.Values(property));

    internal static LaneRange Of(ReadOnlySpan<Vector4> texels) {
        (Vector4 least, Vector4 most) = (texels[0], texels[0]);
        foreach (Vector4 texel in texels)
            (least, most) = (Vector4.MinNumber(least, texel), Vector4.MaxNumber(most, texel));
        return new(least, most);
    }

    public bool Varies(int lane) => Least[lane] != Most[lane];
    public Option<float> Constant(int lane) => Varies(lane) ? None : Some(Least[lane]);
    internal LaneRange Joined(LaneRange other) => new(Vector4.MinNumber(Least, other.Least), Vector4.MaxNumber(Most, other.Most));
}

internal sealed record LaneSamples(int Lane, Point Corner, Seq<Rectangle> Seen, float Least, float Most, Func<int, ReadOnlySpan<float>> Rows) {
    internal float Gain { get; init; } = 1f;

    internal (float Least, float Most) Range => (Sized(Least), Sized(Most));

    internal static LaneSamples Even(int lane, Rectangle window, float value) {
        float[] row = new float[window.Width];
        row.AsSpan().Fill(value);
        return new(lane, window.Location, [window], value, value, _ => row);
    }

    internal static LaneSamples Of(int lane, Rectangle window, float[][] rows, (float Least, float Most) range)
        => range.Least == range.Most ? Even(lane, window, range.Least) : new(lane, window.Location, [window], range.Least, range.Most, row => rows[row]);

    private float Sized(float value) => float.Abs(value) is float.MaxValue ? value : value * Gain;

    // --- [READING]

    internal bool Crosses(int y) => Seen.Exists(part => y >= part.Top && y < part.Bottom);

    internal void Read<T>(int y, int x, Span<T> target, int column) where T : unmanaged {
        Span2D<float> texels = MemoryMarshal.Cast<T, float>(target).AsSpan2D(target.Length, Unsafe.SizeOf<T>() / sizeof(float));
        foreach (Rectangle part in Seen) {
            (int from, int until) = (int.Max(x, part.Left), int.Min(x + texels.Height, part.Right));
            if (y < part.Top || y >= part.Bottom || from >= until) continue;
            RefEnumerable<float> lane = texels[(from - x)..(until - x), ..].GetColumn(column);
            Rows(y - Corner.Y).Slice(from - Corner.X, until - from).CopyTo(lane);
            if (Gain is 1f) continue;
            foreach (ref float value in lane)
                value = Sized(value);
        }

        GC.KeepAlive(this);
    }

    // --- [CUTTING]

    internal LaneSamples Moved(Point by) => this with { Corner = new(Corner.X + by.X, Corner.Y + by.Y), Seen = Seen.Map(part => part with { X = part.X + by.X, Y = part.Y + by.Y }).Strict() };

    internal Option<LaneSamples> Without(Rectangle hole) {
        Seq<Rectangle> gone = Seen.Filter(hole.IntersectsWith).Map(part => Rectangle.Intersect(part, hole)).Strict();
        LaneSamples rest = this with { Seen = Seen.Bind(part => part.IntersectsWith(hole) ? Beside(part, Rectangle.Intersect(part, hole)) : Seq(part)).Strict() };
        return (gone.IsEmpty, rest.Seen.IsEmpty) switch {
            (true, _) => this,
            (_, true) => None,
            _ => Reached(gone) switch {
                var (least, most) when least > Least && most < Most => rest,
                _ => rest.Measured(),
            },
        };

        static Seq<Rectangle> Beside(Rectangle part, Rectangle gone) => Seq(
            Rectangle.FromLTRB(part.Left, part.Top, part.Right, gone.Top), Rectangle.FromLTRB(part.Left, gone.Top, gone.Left, gone.Bottom),
            Rectangle.FromLTRB(gone.Right, gone.Top, part.Right, gone.Bottom), Rectangle.FromLTRB(part.Left, gone.Bottom, part.Right, part.Bottom)
        ).Filter(static beside => beside is { Width: > 0, Height: > 0 });
    }

    internal LaneSamples Measured() => Reached(Seen) switch { var (least, most) => this with { Least = least, Most = most } };

    private (float Least, float Most) Reached(Seq<Rectangle> parts) {
        (float least, float most) = (float.PositiveInfinity, float.NegativeInfinity);
        foreach ((Rectangle part, int y) in parts.Bind(static part => toSeq(Enumerable.Range(part.Y, part.Height)).Map(y => (part, y)))) {
            if (least <= Least && most >= Most) break;
            ReadOnlySpan<float> samples = Rows(y - Corner.Y).Slice(part.X - Corner.X, part.Width);
            (least, most) = (float.MinNumber(least, TensorPrimitives.MinNumber(samples)), float.MaxNumber(most, TensorPrimitives.MaxNumber(samples)));
        }

        GC.KeepAlive(this);
        return (float.Max(least, Least), float.Min(most, Most));
    }
}

public sealed class PropertyPlane {
    internal const int BlockBytes = 64 * 1024;

    internal TexelChannel Channel { get; }
    public PixelExtent Extent { get; }
    public Rectangle Window { get; }
    public LaneRange Range { get; }
    internal ImmutableArray<LaneSamples> Samples { get; }

    internal PropertyPlane(TexelChannel channel, PixelExtent extent, Rectangle window, ImmutableArray<LaneSamples> samples) {
        (Channel, Extent, Window, Samples) = (channel, extent, window, samples);
        Range = new(Reached(static range => range.Least, float.MinNumber), Reached(static range => range.Most, float.MaxNumber));

        Vector4 Reached(Func<(float Least, float Most), float> end, Func<float, float, float> further)
            => samples.GroupBy(static held => held.Lane).Aggregate(Vector4.Zero, (held, lane) => held.WithElement(lane.Key, lane.Select(part => end(part.Range)).Aggregate(further)));
    }

    public MaterialProperty Property => Channel.Property;

    public static PropertyPlane Of(MaterialProperty property, PixelFrame picture, Option<ColorEncoding> unstated = default) {
        PixelFrame values = MaterialMaps.Measured(picture, property.Channel.Color, unstated);
        return Of([property.Channel], values.Extent, values.Window, (y, x, block)
            => values.View.Span.GetRowSpan(y - values.Origin.Y).Slice(x - values.Origin.X, block.Width).CopyTo(block.GetRowSpan(0)))[0];
    }

    public static Fin<PropertyPlane> Of(MaterialProperty property, PixelExtent extent, Rectangle window, Func<ReadOnlySpan2D<float>> samples, Option<LaneRange> covered = default) {
        (int width, int height) = (samples().Width, samples().Height);
        int stride = width / int.Max(1, window.Width);
        return Fault.Unless(window is { Width: > 0, Height: > 0 } && height >= window.Height && width == (long)stride * window.Width && stride >= property.Channel.Lanes && stride <= 4,
                ImagingReason.Mismatch, (window, width, height))
            .Map(_ => Of([property.Channel], extent, window, (y, x, block) => samples().GetRowSpan(y - window.Y).Slice((x - window.X) * stride, block.Width * stride).AsSpan2D(block.Width, stride)
                .CopyTo(MemoryMarshal.Cast<Vector4, float>(block.GetRowSpan(0)).AsSpan2D(block.Width, 4)[.., ..stride]))[0])
            .Map(plane => covered.Fold(plane, static (held, range) => held.Changed(lane => lane with {
                Least = float.Min(float.Max(lane.Least, range.Least[lane.Lane]), range.Most[lane.Lane]),
                Most = float.Max(float.Min(lane.Most, range.Most[lane.Lane]), range.Least[lane.Lane]),
            })));
    }

    public static PropertyPlane Of(MaterialProperty property, PixelExtent extent, Rectangle window, Func<int, Vector4> value)
        => Of([property.Channel], extent, window, (y, x, block) => {
            for (int at = 0; at < block.Width; at++)
                block[0, at] = value((y - window.Y) * window.Width + x - window.X + at);
        })[0];

    public static PropertyPlane Even(MaterialProperty property, PixelExtent extent, Rectangle window, Vector4 value)
        => new(property.Channel, extent, window, [.. Enumerable.Range(0, property.Channel.Lanes).Select(lane => LaneSamples.Even(lane, window, value[lane]))]);

    internal static Seq<PropertyPlane> Of(Seq<TexelChannel> channels, PixelExtent extent, Rectangle window, Action<int, int, Span2D<Vector4>> fill) {
        ImmutableArray<(int Channel, int Lane)> lanes = [.. channels.Map(static (channel, index) => (channel.Lanes, index)).Bind(static row => toSeq(Enumerable.Range(0, row.Lanes)).Map(lane => (row.index, lane)))];
        float[][][] rows = [.. lanes.Select(_ => new float[window.Height][])];
        (float Least, float Most)[] ranges = ParallelEnumerable.Range(0, window.Height).Select(Filled).Aggregate(static (held, next) =>
            [.. held.Zip(next, static (one, other) => (float.MinNumber(one.Least, other.Least), float.MaxNumber(one.Most, other.Most)))]);
        ILookup<int, LaneSamples> samples = Enumerable.Range(0, lanes.Length).ToLookup(at => lanes[at].Channel, at => LaneSamples.Of(lanes[at].Lane, window, rows[at], ranges[at]));
        return channels.Map((channel, index) => new PropertyPlane(channel, extent, window, [.. samples[index]])).Strict();

        (float Least, float Most)[] Filled(int row) {
            int width = int.Clamp(BlockBytes / Unsafe.SizeOf<Vector4>() / channels.Count, 1, window.Width);
            using SpanOwner<Vector4> texels = SpanOwner<Vector4>.Allocate(width * channels.Count, AllocationMode.Clear);
            for (int at = 0; at < lanes.Length; at++)
                rows[at][row] = GC.AllocateUninitializedArray<float>(window.Width);
            for (int left = 0; left < window.Width; left += width) {
                int count = int.Min(width, window.Width - left);
                Span2D<Vector4> block = texels.Span[..(channels.Count * count)].AsSpan2D(channels.Count, count);
                fill(window.Y + row, window.X + left, block);
                for (int at = 0; at < lanes.Length; at++)
                    MemoryMarshal.Cast<Vector4, float>(block.GetRowSpan(lanes[at].Channel)).AsSpan2D(count, Vector128<float>.Count).GetColumn(lanes[at].Lane).CopyTo(rows[at][row].AsSpan(left, count));
            }

            return [.. rows.Select(lane => (TensorPrimitives.MinNumber(lane[row]), TensorPrimitives.MaxNumber(lane[row])))];
        }
    }

    // --- [CHANGES]

    internal PropertyPlane Changed(Func<LaneSamples, LaneSamples> change) => new(Channel, Extent, Window, [.. Samples.Select(change)]);
    internal PropertyPlane With(PropertyPlane part) => new(Channel, Extent, Window, [.. Samples.SelectMany(held => held.Without(part.Window).ToSeq()), .. part.Samples]);

    internal PropertyPlane At(PixelExtent extent, Point corner) {
        Point by = new(corner.X - Window.X, corner.Y - Window.Y);
        return new(Channel, extent, new Rectangle(corner, Window.Size), [.. Samples.Select(held => held.Moved(by))]);
    }

    internal PropertyPlane Seen(TexelChannel channel, int first = 0)
        => new(channel, Extent, Window, [.. Samples.Where(held => held.Lane >= first && held.Lane < first + channel.Lanes).Select(held => held with { Lane = held.Lane - first })]);

    internal PropertyPlane Mapped(Func<Vector4, Vector4> value) => Of([Channel], Extent, Window, (y, x, block) => {
        Span<Vector4> texels = block.GetRowSpan(0);
        texels.Clear();
        Read(y, x, texels);
        foreach (ref Vector4 texel in texels)
            texel = value(texel);
    })[0];

    // --- [READING]

    public Vector4 this[int index] {
        get {
            (int row, int column) = int.DivRem(index, Window.Width);
            Span<Vector4> texel = [Vector4.Zero];
            Read(Window.Y + row, Window.X + column, texel);
            return texel[0];
        }
    }

    public Vector4 Mean {
        get {
            Vector256<double> mean = ParallelEnumerable.Range(Window.Y, Window.Height).Select(Sum).Aggregate(static (held, next) => held + next) / ((double)Window.Width * Window.Height);
            return new((float)mean[0], (float)mean[1], (float)mean[2], (float)mean[3]);

            Vector256<double> Sum(int y) {
                using SpanOwner<Vector4> line = Line(y);
                Vector256<double> sum = Vector256<double>.Zero;
                foreach (Vector4 texel in line.Span)
                    sum += Vector256.WidenLower(texel.AsVector128().ToVector256Unsafe());
                return sum;
            }
        }
    }

    public PixelReader Stream => new(Extent, Window, new PixelContent.Values(), region => IO.lift(() => PixelExtent.Validated(region.Width, region.Height).Map(size =>
        new PixelFrame(region.Location, size, Extent, new PixelContent.Values(), (y, x, pixels) => {
            pixels.Fill(Vector4.UnitW);
            Read(y, x, pixels);
        }))));

    internal void Read(int y, int x, Span<Vector4> texels) {
        foreach (LaneSamples held in Samples)
            held.Read(y, x, texels, held.Lane);
    }

    public void CopyTo(Span2D<Vector4> target, int first = 0) {
        foreach (LaneSamples held in Samples) {
            long column = (long)first + held.Lane;
            if (column < 0 || column >= Vector128<float>.Count) continue;
            for (int y = int.Max(0, Window.Top); y < int.Min(target.Height, Window.Bottom); y++)
                held.Read(y, 0, target.GetRowSpan(y), (int)column);
        }
    }

    private SpanOwner<Vector4> Line(int y) {
        SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(Window.Width, AllocationMode.Clear);
        Read(y, Window.X, line.Span);
        return line;
    }

    public ReadOnlyMemory2D<float> Lane(int lane = 0) {
        ArgumentOutOfRangeException.ThrowIfNegative(lane);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(lane, Channel.Lanes);
        ImmutableArray<LaneSamples> samples = Samples.RemoveAll(held => held.Lane != lane);
        Memory2D<float> copied = new(new float[checked(Window.Width * Window.Height)], Window.Height, Window.Width);
        _ = Parallel.For(0, Window.Height, row => {
            foreach (LaneSamples held in samples)
                held.Read(Window.Y + row, Window.X, copied.Span.GetRowSpan(row), 0);
        });
        return copied;
    }

    public bool Matches(PropertyPlane other) {
        return (Window, Channel.Lanes, Range) == (other.Window, other.Channel.Lanes, other.Range)
            && (Samples.SequenceEqual(other.Samples) || ParallelEnumerable.Range(Window.Y, Window.Height).All(Same));

        bool Same(int y) {
            using SpanOwner<Vector4> own = Line(y);
            using SpanOwner<Vector4> second = other.Line(y);
            return own.Span.SequenceEqual(second.Span);
        }
    }

    internal XxHash128 Digest(XxHash128 hash) => toSeq(Enumerable.Range(Window.Y, Window.Height)).Fold(hash, (held, y) => {
        using SpanOwner<Vector4> line = Line(y);
        held.Append(MemoryMarshal.AsBytes(line.Span));
        return held;
    });
}

internal sealed unsafe class MappedLanes {
    private readonly string _path;
    private readonly Option<FileStamp> _stamp;
    private readonly Map<string, string> _fields;
    private readonly Func<byte[], int> _offset;
    private readonly FrozenDictionary<(MaterialProperty Property, int Lane), (ImmutableArray<long> Starts, Func<int, ReadOnlySpan<float>> Rows)> _lanes;

    internal Point DisplayOrigin { get; }

    internal static Fin<MappedLanes> Opened(string path, Point displayOrigin, Map<string, string> fields, int width,
        Seq<(MaterialProperty Property, int Lane, ImmutableArray<long> Starts)> lanes) {
        Option<FileStamp> stamp = FileStamp.At(path);
        using MemoryMappedFile file = MemoryMappedFile.CreateFromFile(path, FileMode.Open, mapName: null, capacity: 0L, MemoryMappedFileAccess.Read);
        using MemoryMappedViewAccessor view = file.CreateViewAccessor(0L, 0L, MemoryMappedFileAccess.Read);
        return Try.lift(() => {
            SafeMemoryMappedViewHandle buffer = view.SafeMemoryMappedViewHandle;
            byte* pointer = null;
            buffer.AcquirePointer(ref pointer);
            return new NativeResource((nint)(pointer + view.PointerOffset), _ => buffer.ReleasePointer());
        }).Run().Transferring(mapped => Fin.Succ(new MappedLanes(path, stamp, displayOrigin, fields, width, lanes, mapped, view.Capacity)));
    }

    private MappedLanes(string path, Option<FileStamp> stamp, Point displayOrigin, Map<string, string> fields, int width,
        Seq<(MaterialProperty Property, int Lane, ImmutableArray<long> Starts)> lanes, NativeResource mapped, long capacity) {
        (_path, _stamp, DisplayOrigin, _fields) = (path, stamp, displayOrigin, fields);
        long first = lanes.Min(static lane => lane.Starts.Min());
        _offset = header => first is > 0 and <= int.MaxValue ? Bytes(0, (int)first).IndexOf(header) : -1;
        _lanes = lanes.ToFrozenDictionary(static lane => (lane.Property, lane.Lane), lane => (lane.Starts,
            (Func<int, ReadOnlySpan<float>>)(row => MemoryMarshal.Cast<byte, float>(Bytes(lane.Starts[row], checked(width * sizeof(float)))))));

        ReadOnlySpan<byte> Bytes(long start, int length)
            => start >= 0 && start <= capacity - length
                ? new ReadOnlySpan<byte>((byte*)mapped.DangerousGetHandle() + start, length)
                : throw new InvalidDataException(path);
    }

    internal static bool Reaches(string path) => !OperatingSystem.IsWindows() && new DriveInfo(path).DriveType is not DriveType.Network;

    internal PropertyPlane Plane(TexelChannel channel, PixelExtent extent, Rectangle window, Option<LaneRange> range)
        => new(channel, extent, window, [.. Enumerable.Range(0, channel.Lanes).Select(lane => range.Match(
            Some: held => new LaneSamples(lane, window.Location, [window], held.Least[lane], held.Most[lane], _lanes[(channel.Property, lane)].Rows),
            None: () => new LaneSamples(lane, window.Location, [window], float.NegativeInfinity, float.PositiveInfinity, _lanes[(channel.Property, lane)].Rows).Measured()))]);

    internal Option<BlobSource> Patched(Seq<PropertyPlane> planes, Map<string, string> fields, string name)
        => from held in _fields.Find(name)
           from next in fields.Find(name)
           where _fields.SetItem(name, next) == fields && _stamp.IsSome && FileStamp.At(_path) == _stamp
           let samples = planes.Bind(static plane => toSeq(plane.Samples).Map(lane => (Plane: plane, Lane: lane))).Strict()
           where samples.Map(static row => (row.Plane.Property, row.Lane.Lane)).ToFrozenSet().SetEquals(_lanes.Keys)
           let bytes = Encoding.UTF8.GetBytes(next)
           where bytes.Length == Encoding.UTF8.GetByteCount(held)
           let offset = Offset(name, held, bytes.Length)
           where offset >= 0
           select (BlobSource)new BlobSource.PathWriter(target => Save(target, samples, bytes, offset));

    private int Offset(string name, string held, int length) {
        byte[] header = [.. Encoding.UTF8.GetBytes($"{name}\0string\0"), .. new byte[sizeof(int)], .. Encoding.UTF8.GetBytes(held)];
        BinaryPrimitives.WriteInt32LittleEndian(header.AsSpan(header.Length - length - sizeof(int)), length);
        int start = _offset(header);
        GC.KeepAlive(this);
        return start < 0 ? start : start + header.Length - length;
    }

    private IO<Unit> Save(FilePath target, Seq<(PropertyPlane Plane, LaneSamples Lane)> lanes, byte[] header, int offset) => IO.lift(() => {
        File.Copy(_path, target.To(), overwrite: true);
        using SafeFileHandle file = File.OpenHandle(target.To(), FileMode.Open, FileAccess.ReadWrite);
        RandomAccess.Write(file, header, offset);
        foreach ((PropertyPlane plane, LaneSamples samples) in lanes) {
            (ImmutableArray<long> starts, Func<int, ReadOnlySpan<float>> rows) = _lanes[(plane.Property, samples.Lane)];
            foreach (Rectangle part in ReferenceEquals(samples.Rows, rows) && samples.Gain is 1f && samples.Corner == plane.Window.Location ? [] : samples.Seen) {
                _ = Parallel.For(part.Top, part.Bottom, y => {
                    using SpanOwner<float> line = SpanOwner<float>.Allocate(part.Width);
                    samples.Read(y, part.X, line.Span, 0);
                    RandomAccess.Write(file, MemoryMarshal.AsBytes(line.Span), starts[y - plane.Window.Y] + (long)sizeof(float) * (part.X - plane.Window.X));
                });
            }
        }

        GC.KeepAlive(this);
    });
}
