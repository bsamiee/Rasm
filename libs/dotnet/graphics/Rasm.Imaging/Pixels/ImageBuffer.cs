using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class ImageBuffer : IDisposable {
    private MemoryOwner<byte>? _owner;

    private ImageBuffer(MemoryOwner<byte> owner, Point origin, PixelExtent size, PixelExtent extent, PixelFormat format, int byteStride, FrameRevision revision)
        => (_owner, Origin, Size, Extent, Format, ByteStride, Revision) = (owner, origin, size, extent, format, byteStride, revision);

    public Point Origin { get; }
    public PixelExtent Size { get; }
    public PixelExtent Extent { get; }
    public PixelFormat Format { get; }
    public int ByteStride { get; }
    public FrameRevision Revision { get; }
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
            .Map(_ => new ImageBuffer(
                MemoryOwner<byte>.Allocate((int)totalBytes, clear ? AllocationMode.Clear : AllocationMode.Default),
                origin, size, extent ?? size, format, byteStride, FrameRevision.Next()));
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

    public Span<byte> AsBytes() => Owner.Span[..ByteLength];

    public ReadOnlySpan<byte> AsReadOnlyBytes() => AsBytes();

    public Memory<byte> AsMemory() => Owner.Memory[..ByteLength];

    public ReadOnlyMemory<byte> AsReadOnlyMemory() => AsMemory();

    public Span<byte> RowBytes(int y) => Rows.GetRowSpan(y);

    public ReadOnlySpan<byte> ReadOnlyRowBytes(int y) => RowBytes(y);

    public Span<T> AsSpan<T>() where T : unmanaged => (IsTightlyPacked, ByteLength % Unsafe.SizeOf<T>()) switch {
        (false, _) => throw new InvalidOperationException("Flat span access requires a tightly packed buffer; use RowSpan or AsSpan2D for strided buffers."),
        (true, 0) => MemoryMarshal.Cast<byte, T>(AsBytes()),
        _ => throw new InvalidOperationException("Element size does not divide the buffer byte length."),
    };

    public ReadOnlySpan<T> AsReadOnlySpan<T>() where T : unmanaged => AsSpan<T>();

    public Span<T> RowSpan<T>(int y) where T : unmanaged
        => RowWidth % Unsafe.SizeOf<T>() is 0 ? MemoryMarshal.Cast<byte, T>(RowBytes(y)) : throw new InvalidOperationException("Element size does not divide the row byte width.");

    public ReadOnlySpan<T> ReadOnlyRowSpan<T>(int y) where T : unmanaged => RowSpan<T>(y);

    public Span2D<T> AsSpan2D<T>() where T : unmanaged
        => MemoryMarshal.Cast<byte, T>(AsBytes()).AsSpan2D(offset: 0, Size.Height, Size.Width, Span2DPitch<T>());

    public ReadOnlySpan2D<T> AsReadOnlySpan2D<T>() where T : unmanaged => AsSpan2D<T>();

    public Fin<ImageBuffer> Clone(int? rowAlignment = null) {
        _ = Owner;
        Fin<ImageBuffer> created = rowAlignment is { } alignment
            ? Create(Size, Format, alignment, Origin, Extent)
            : CreateWithStride(Size, Format, ByteStride, Origin, Extent);
        return created.Map(copy => copy.CopyFrom(Rows));
    }

    public PassDigest ContentDigest() {
        _ = Owner;
        return PassDigest.Of(hash => {
            hash.PointValue(Origin).ExtentValue(Size).ExtentValue(Extent);
            Format.AppendDigest(hash);
            hash.Rows(Rows);
        });
    }

    public void Dispose() => Interlocked.Exchange(ref _owner, value: null)?.Dispose();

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

    private int Span2DPitch<T>() where T : unmanaged {
        int elementSize = Unsafe.SizeOf<T>();
        return elementSize == Format.BytesPerPixel && ByteStride % elementSize is 0
            ? (ByteStride - RowWidth) / elementSize
            : throw new InvalidOperationException("Span2D element size must match BytesPerPixel and divide ByteStride.");
    }
}
