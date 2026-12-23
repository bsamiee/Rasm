using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class ImageBuffer : IDisposable {
    private static readonly Atom<ulong> s_revision = Atom(0ul);
    private readonly Lock _gate = new();
    private MemoryOwner<byte>? _owner;

    public Point Origin { get; }
    public PixelExtent Size { get; }
    public PixelExtent Extent { get; }
    public PixelFormat Format { get; }
    public int ByteStride { get; }
    public ulong Revision { get; } = NextRevision();

    private ImageBuffer(MemoryOwner<byte> owner, Point origin, PixelExtent size, PixelExtent extent, PixelFormat format, int byteStride)
        => (_owner, Origin, Size, Extent, Format, ByteStride) = (owner, origin, size, extent, format, byteStride);

    public Rectangle Window => new(Origin, new Size(Size.Width, Size.Height));
    public int ByteLength => checked(ByteStride * Size.Height);
    public bool IsTightlyPacked => ByteStride == RowWidth;
    public bool IsDisposed => Volatile.Read(ref _owner) is null;

    private int RowWidth => Format.RowBytes(Size.Width);
    private MemoryOwner<byte> Owner => Volatile.Read(ref _owner) ?? throw new ObjectDisposedException(nameof(ImageBuffer));
    private Span2D<byte> Rows => AsBytes().AsSpan2D(offset: 0, Size.Height, RowWidth, ByteStride - RowWidth);

    public static Fin<ImageBuffer> Create(
        PixelExtent size, PixelFormat format, int rowAlignment = 16, Point origin = default, PixelExtent? extent = null, bool clear = false)
        => from alignment in Fault.Unless(int.IsPow2(rowAlignment), ImagingReason.Range, rowAlignment)
           let stride = format.AlignedRowBytes(size.Width, rowAlignment)
           from bounded in Fault.Unless(stride <= int.MaxValue, ImagingReason.Range, (size, format, rowAlignment))
           from created in CreateWithStride(size, format, (int)stride, origin, extent, clear)
           select created;

    public static Fin<ImageBuffer> CreateWithStride(
        PixelExtent size, PixelFormat format, int byteStride, Point origin = default, PixelExtent? extent = null, bool clear = false) {
        long rowBytes = (long)size.Width * format.BytesPerPixel;
        long totalBytes = (long)byteStride * size.Height;
        return Fault.Unless(byteStride >= rowBytes && totalBytes > 0L && totalBytes <= System.Array.MaxLength, ImagingReason.Range, (size, format, byteStride))
            .Bind(_ => Try.lift(() => new ImageBuffer(
                MemoryOwner<byte>.Allocate((int)totalBytes, clear ? AllocationMode.Clear : AllocationMode.Default),
                origin, size, extent ?? size, format, byteStride)).Run());
    }

    public static Fin<ImageBuffer> FromBytes(
        ReadOnlySpan<byte> source, int sourceByteStride, PixelExtent size, PixelFormat format, int rowAlignment = 16, Point origin = default, PixelExtent? extent = null) {
        long rowBytes = (long)size.Width * format.BytesPerPixel;
        long absStride = long.Abs(sourceByteStride);
        long needed = size.Height is 1 ? rowBytes : (size.Height - 1L) * absStride + rowBytes;
        return source.Length < needed || (size.Height > 1 && absStride < rowBytes)
            ? Fault.Of(ImagingReason.Range, (source.Length, sourceByteStride, size, format))
            : Create(size, format, rowAlignment, origin, extent) switch {
                Fin<ImageBuffer>.Succ { Value: var buffer } => (size.Height, sourceByteStride) switch {
                    (1, _) => buffer.CopyFrom(source[..buffer.RowWidth].AsSpan2D(height: 1, buffer.RowWidth)),
                    (_, >= 0) => buffer.CopyFrom(source.AsSpan2D(offset: 0, size.Height, buffer.RowWidth, sourceByteStride - buffer.RowWidth)),
                    _ => buffer.CopyReversed(source, -sourceByteStride),
                },
                var failure => failure,
            };
    }

    private ImageBuffer CopyFrom(ReadOnlySpan2D<byte> rows) {
        rows.CopyTo(Rows);
        return this;
    }

    private ImageBuffer CopyReversed(ReadOnlySpan<byte> source, int stride) {
        Span2D<byte> destination = Rows;
        ReadOnlySpan2D<byte> rows = source.AsSpan2D(offset: 0, Size.Height, RowWidth, stride - RowWidth);
        for (int row = 0; row < rows.Height; row++)
            rows.GetRowSpan(rows.Height - row - 1).CopyTo(destination.GetRowSpan(row));

        return this;
    }

    public Span<byte> AsBytes() => Owner.Span[..ByteLength];

    public Memory<byte> AsMemory() => Owner.Memory[..ByteLength];

    public Span<byte> RowBytes(int y) => Rows.GetRowSpan(y);

    public Span<T> AsSpan<T>() where T : unmanaged => (IsTightlyPacked, ByteLength % Unsafe.SizeOf<T>()) switch {
        (false, _) => throw new InvalidOperationException("Flat span access requires a tightly packed buffer; use RowSpan or AsSpan2D for strided buffers."),
        (true, 0) => MemoryMarshal.Cast<byte, T>(AsBytes()),
        _ => throw new InvalidOperationException("Element size does not divide the buffer byte length."),
    };

    public Span<T> RowSpan<T>(int y) where T : unmanaged
        => RowWidth % Unsafe.SizeOf<T>() is 0 ? MemoryMarshal.Cast<byte, T>(RowBytes(y)) : throw new InvalidOperationException("Element size does not divide the row byte width.");

    public Span2D<T> AsSpan2D<T>() where T : unmanaged
        => MemoryMarshal.Cast<byte, T>(AsBytes()).AsSpan2D(offset: 0, Size.Height, Size.Width, Span2DPitch<T>());

    private int Span2DPitch<T>() where T : unmanaged {
        int elementSize = Unsafe.SizeOf<T>();
        return elementSize == Format.BytesPerPixel && ByteStride % elementSize is 0
            ? (ByteStride - RowWidth) / elementSize
            : throw new InvalidOperationException("Span2D element size must match BytesPerPixel and divide ByteStride.");
    }

    internal static ulong NextRevision() => s_revision.Swap(static revision => unchecked(revision + 1ul));

    public Fin<ImageBuffer> Clone(int? rowAlignment = null) {
        lock (_gate) {
            Fin<ImageBuffer> created = (IsDisposed, rowAlignment) switch {
                (true, _) => Errors.Closed,
                (false, int alignment) => Create(Size, Format, alignment, Origin, Extent),
                (false, null) => CreateWithStride(Size, Format, ByteStride, Origin, Extent),
            };
            return created.Map(copy => copy.CopyFrom(Rows));
        }
    }

    public PassDigest ContentDigest() {
        lock (_gate) {
            return PassDigest.Of(hash => {
                hash.PointValue(Origin).ExtentValue(Size).ExtentValue(Extent);
                Format.AppendDigest(hash);
                hash.Rows(Rows);
            });
        }
    }

    public void Dispose() {
        lock (_gate)
            Interlocked.Exchange(ref _owner, value: null)?.Dispose();
    }
}
