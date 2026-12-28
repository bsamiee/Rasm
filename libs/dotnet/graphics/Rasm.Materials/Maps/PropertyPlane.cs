using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LaneRange(Vector4 Least, Vector4 Most) {
    public static LaneRange Of(material_property property, material_texel least, material_texel most) => new(least.Values(property), most.Values(property));

    public bool Varies(int lane) => Least[lane] != Most[lane];

    public Option<float> Constant(int lane) => Varies(lane) ? None : Some(Least[lane]);

    internal bool IsConstant => Least == Most;

    internal LaneRange Joined(LaneRange other) => new(Vector4.MinNumber(Least, other.Least), Vector4.MaxNumber(Most, other.Most));

    internal LaneRange Part(int first, int lanes) {
        return new(Lanes(Least), Lanes(Most));

        Vector4 Lanes(Vector4 whole) => MaterialTexels.Padded(MemoryMarshal.CreateReadOnlySpan(in whole.X, 4).Slice(first, lanes));
    }

    internal LaneRange Under(LaneRange part, int first, int lanes) {
        return new(Covered(Least, part.Least), Covered(Most, part.Most));

        Vector4 Covered(Vector4 whole, Vector4 above) {
            MemoryMarshal.CreateReadOnlySpan(in above.X, lanes).CopyTo(MemoryMarshal.CreateSpan(ref whole.X, 4)[first..]);
            return whole;
        }
    }

    // --- [MEASURING]

    internal static LaneRange Measured(int rows, Func<int, LaneRange> row) => ParallelEnumerable.Range(0, rows).Select(row).Aggregate(static (held, next) => held.Joined(next));

    internal static LaneRange Of(ReadOnlySpan<float> samples, int stride) {
        (Vector4 low, Vector4 high) = stride is 1
            ? (new Vector4(TensorPrimitives.MinNumber(samples)), new Vector4(TensorPrimitives.MaxNumber(samples)))
            : Extremes(MemoryMarshal.Cast<float, Vector4>(samples), samples.Length < 4 ? new Vector4(samples[0], samples[1], samples[0], samples[1]) : new Vector4(samples[^4..]));
        return stride is 2 ? new(Vector4.MinNumber(low, Halves(low)), Vector4.MaxNumber(high, Halves(high))) : new(low, high);

        static Vector4 Halves(Vector4 lanes) => new(lanes.Z, lanes.W, lanes.X, lanes.Y);
    }

    private static (Vector4 Low, Vector4 High) Extremes(ReadOnlySpan<Vector4> texels, Vector4 last) {
        (Vector4 low, Vector4 high) = (last, last);
        foreach (ref readonly Vector4 texel in texels)
            (low, high) = (Vector4.MinNumber(low, texel), Vector4.MaxNumber(high, texel));
        return (low, high);
    }
}

public sealed class PropertyPlane {
    private readonly struct Copying(PropertyPlane source, Memory2D<float> target, int stride, Rectangle region, Point at) : IAction {
        public void Invoke(int i) => source.Copy(
            region.Y - source.Window.Y + i, region.X - source.Window.X, region.Width, target.Span.GetRowSpan(at.Y + i).Slice(at.X * stride, region.Width * stride), stride);
    }

    private readonly struct Forming(PropertyPlane target, Action<int, Span<Vector4>> row) : IAction {
        public void Invoke(int i) {
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(target.Window.Width);
            row(i, line.Span);
            target.Write(i, 0, line.Span);
        }
    }

    private readonly Func<int, ReadOnlySpan<float>> _rows;
    private readonly int _stride;
    private readonly int _first;

    public MaterialChannel Channel { get; }
    public PixelExtent Extent { get; }
    public Rectangle Window { get; }
    public LaneRange Range { get; }
    internal Memory2D<float> Storage { get; }

    private PropertyPlane(MaterialChannel channel, PixelExtent extent, Rectangle window, Func<int, ReadOnlySpan<float>> rows, int stride, int first, LaneRange range,
        Memory2D<float> storage = default)
        => (Channel, Extent, Window, _rows, _stride, _first, Range, Storage) = (channel, extent, window, rows, stride, first, range, storage);

    // --- [CREATION]

    public static PropertyPlane Of(material_property property, PixelFrame picture, Option<ColorEncoding> unstated = default) {
        PixelFrame values = MaterialMaps.Measured(picture, property.Channel.Color, unstated);
        return Over(property.Channel, values.Extent, values.Window, row => MemoryMarshal.Cast<Vector4, float>(values.View.Span.GetRowSpan(row)), 4, None).Kept;
    }

    public static Fin<PropertyPlane> Of(material_property property, PixelExtent extent, Rectangle window, Func<ReadOnlySpan2D<float>> samples, Option<LaneRange> range = default) {
        (int width, int height) = (samples().Width, samples().Height);
        int stride = width / int.Max(1, window.Width);
        return Fault.Unless(window is { Width: > 0, Height: > 0 } && height >= window.Height && width == (long)stride * window.Width
                && (stride == Stride(property.Channel) || stride is 4), ImagingReason.Mismatch, (window, width, height))
            .Map(_ => Over(property.Channel, extent, window, row => samples().GetRowSpan(row), stride, range));
    }

    public static PropertyPlane Of(material_property property, PixelExtent extent, Rectangle window, Func<int, Vector4> value)
        => Of(property.Channel, extent, window, (row, line) => {
            for (int column = 0; column < line.Length; column++)
                line[column] = value((row * window.Width) + column);
        });

    internal static PropertyPlane Of(MaterialChannel channel, PixelExtent extent, Rectangle window, Action<int, Span<Vector4>> row, Option<LaneRange> range = default) {
        PropertyPlane plane = Of(channel, extent, window, range.IfNone(() => LaneRange.Measured(window.Height, index => {
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(window.Width);
            row(index, line.Span);
            return LaneRange.Of(MemoryMarshal.Cast<Vector4, float>(line.Span), 4).Part(0, channel.Lanes);
        })));
        ParallelHelper.For(0, plane.Storage.Height, new Forming(plane, row));
        return plane;
    }

    internal static PropertyPlane Of(MaterialChannel channel, PixelExtent extent, Rectangle window, LaneRange range, Memory2D<float> held = default) {
        int stride = Stride(channel);
        return range.IsConstant ? Uniform() : Stored(held.IsEmpty ? Allocated(window, stride) : held);

        PropertyPlane Uniform() {
            float[] row = new float[window.Width * stride];
            for (int lane = 0; lane < stride; lane++)
                row.AsSpan().AsSpan2D(window.Width, stride).GetColumn(lane).Fill(range.Least[lane]);
            return new(channel, extent, window, _ => row, stride, 0, range);
        }

        PropertyPlane Stored(Memory2D<float> storage) => new(channel, extent, window, row => storage.Span.GetRowSpan(row), stride, 0, range, storage);
    }

    private static PropertyPlane Over(MaterialChannel channel, PixelExtent extent, Rectangle window, Func<int, ReadOnlySpan<float>> rows, int stride, Option<LaneRange> range)
        => new(channel, extent, window, rows, stride, 0,
            range.IfNone(() => LaneRange.Measured(window.Height, row => LaneRange.Of(rows(row)[..(window.Width * stride)], stride))).Part(0, channel.Lanes));

    private PropertyPlane Kept {
        get {
            if (_stride == Stride(Channel) && !Range.IsConstant)
                return this;
            PropertyPlane kept = Of(Channel, Extent, Window, Range);
            CopyTo(kept, Window);
            return kept;
        }
    }

    internal PropertyPlane At(PixelExtent extent, Point corner) => new(Channel, extent, new Rectangle(corner, Window.Size), _rows, _stride, _first, Range, Storage);

    internal PropertyPlane Seen(MaterialChannel channel, int first = 0)
        => new(channel, Extent, Window, _rows, _stride, _first + first, Range.Part(first, channel.Lanes), channel.Lanes == Channel.Lanes ? Storage : default);

    // --- [STORAGE]

    private static int Stride(MaterialChannel channel) => channel.Lanes is 3 ? 4 : channel.Lanes;

    private static Memory2D<float> Allocated(Rectangle window, int stride) {
        Vector4[] block = GC.AllocateUninitializedArray<Vector4>(checked((int)(((long)window.Width * stride * window.Height + 3L) / 4L)));
        return Memory2D<float>.DangerousCreate(block, ref Unsafe.As<Vector4, float>(ref MemoryMarshal.GetArrayDataReference(block)), window.Height, window.Width * stride, 0);
    }

    private static void Laned(ReadOnlySpan2D<float> source, int first, Span2D<float> target, int into, int lanes) {
        for (int lane = 0; lane < lanes; lane++)
            source.GetColumn(first + lane).CopyTo(target.GetColumn(into + lane));
    }

    private void Laned(int row, int left, int count, Span<float> target, int stride, int into = 0)
        => Laned(_rows(row).Slice(left * _stride, count * _stride).AsSpan2D(count, _stride), _first, target.AsSpan2D(count, stride), into, Channel.Lanes);

    private void Copy(int row, int left, int count, Span<float> target, int stride) {
        if ((_first, _stride) == (0, stride)) _rows(row).Slice(left * stride, count * stride).CopyTo(target);
        else Laned(row, left, count, target, stride);
    }

    internal void CopyTo(PropertyPlane target, Rectangle region) => ParallelHelper.For(0, target.Storage.IsEmpty ? 0 : region.Height,
        new Copying(this, target.Storage, target._stride, region, new Point(region.X - target.Window.X, region.Y - target.Window.Y)));

    internal void Write(int row, int left, ReadOnlySpan<Vector4> values) {
        if (!Storage.IsEmpty)
            Laned(MemoryMarshal.Cast<Vector4, float>(values).AsSpan2D(values.Length, 4), 0, Storage.Span.GetRowSpan(row).Slice(left * _stride, values.Length * _stride).AsSpan2D(values.Length, _stride), 0, _stride);
    }

    internal void Fill(Vector4 value) {
        using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(Window.Width);
        line.Span.Fill(value);
        for (int row = 0; row < Storage.Height; row++)
            Write(row, 0, line.Span);
    }

    internal PropertyPlane Mapped(Func<Vector4, Vector4> value) => Of(Channel, Extent, Window, (row, line) => {
        line.Clear();
        Read(row, 0, line);
        foreach (ref Vector4 texel in line)
            texel = value(texel);
    }, new LaneRange(value(Range.Least), value(Range.Most)));

    internal XxHash128 Digest(XxHash128 hash) => toSeq(Enumerable.Range(0, Window.Height)).Fold(hash, (held, row) => {
        held.Append(MemoryMarshal.AsBytes(_rows(row)[..(Window.Width * _stride)]));
        return held;
    });

    // --- [READING]

    public Vector4 this[int index] {
        get {
            (int row, int column) = int.DivRem(index, Window.Width);
            return MaterialTexels.Padded(_rows(row).Slice(column * _stride + _first, Channel.Lanes));
        }
    }

    public ReadOnlyMemory2D<float> Lane(int lane = 0) {
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(lane, Channel.Lanes);
        return Channel.Lanes is 1 && !Storage.IsEmpty ? Storage : Copied();

        Memory2D<float> Copied() {
            Memory2D<float> copied = Allocated(Window, 1);
            _ = Parallel.For(0, Window.Height, row => _rows(row)[..(Window.Width * _stride)].AsSpan2D(Window.Width, _stride).GetColumn(_first + lane).CopyTo(copied.Span.GetRowSpan(row)));
            return copied;
        }
    }

    public Vector4 Mean {
        get {
            Vector256<double> sum = ParallelEnumerable.Range(0, Window.Height).Select(Sum).Aggregate(static (held, next) => held + next) / ((double)Window.Width * Window.Height);
            return new((float)sum[0], (float)sum[1], (float)sum[2], (float)sum[3]);
        }
    }

    public PixelStream Stream => new(Extent, Window, new PixelContent.Values(), region => IO.lift(() => PixelExtent.Validated(region.Width, region.Height).Map(size =>
        new PixelFrame(region.Location, size, Extent, new PixelContent.Values(), block => Pictured(region, block)))));

    public bool Matches(PropertyPlane other)
        => (Window, Channel.Lanes) == (other.Window, other.Channel.Lanes) && Range == other.Range
            && ((ReferenceEquals(_rows, other._rows) && _first == other._first) || ParallelEnumerable.Range(0, Window.Height).All(row => Same(other, row)));

    internal void Scatter(int row, int left, Span<material_texel> texels)
        => Laned(row, left, texels.Length, MemoryMarshal.Cast<material_texel, float>(texels), Unsafe.SizeOf<material_texel>() / sizeof(float), (int)Channel.Property);

    internal void Read(int row, int left, Span<Vector4> values, int into = 0) => Laned(row, left, values.Length, MemoryMarshal.Cast<Vector4, float>(values), 4, into);

    private Vector256<double> Sum(int row) {
        ReadOnlySpan<float> samples = _rows(row);
        Vector256<double> sum = Vector256<double>.Zero;
        for (int column = 0; column < Window.Width; column++)
            sum += Vector256.WidenLower(MaterialTexels.Padded(samples.Slice(column * _stride + _first, Channel.Lanes)).AsVector128().ToVector256Unsafe());
        return sum;
    }

    private bool Same(PropertyPlane other, int row) {
        using SpanOwner<Vector4> own = SpanOwner<Vector4>.Allocate(Window.Width, AllocationMode.Clear);
        using SpanOwner<Vector4> second = SpanOwner<Vector4>.Allocate(Window.Width, AllocationMode.Clear);
        Read(row, 0, own.Span);
        other.Read(row, 0, second.Span);
        return own.Span.SequenceEqual(second.Span);
    }

    private void Pictured(Rectangle region, Span<float> block) {
        Span<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(block);
        pixels.Fill(Vector4.UnitW);
        for (int row = 0; row < region.Height; row++)
            Laned(region.Y - Window.Y + row, region.X - Window.X, region.Width, block.Slice(4 * row * region.Width, 4 * region.Width), 4);
    }
}
