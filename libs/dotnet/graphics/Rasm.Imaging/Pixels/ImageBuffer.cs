using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class ImageBuffer : IDisposable {
    private readonly MemoryOwner<byte> _owner;
    private int _disposed;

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
    public bool IsTightlyPacked => ByteStride == Format.RowBytes(Size.Width);
    public bool IsDisposed => Volatile.Read(ref _disposed) is not 0;

    public static Fin<ImageBuffer> Create(
        PixelExtent size, PixelFormat format, int rowAlignment = 16, Point origin = default, PixelExtent? extent = null, bool clear = false)
        => Fault.Unless(rowAlignment >= 1 && int.IsPow2(rowAlignment), ImagingReason.Range, rowAlignment)
            .Bind(_ => CreateWithStride(size, format, format.AlignedRowStride(size.Width, rowAlignment), origin, extent, clear));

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
        if (source.Length < needed || (size.Height > 1 && absStride < rowBytes))
            return Fault.Of(ImagingReason.Range, (source.Length, sourceByteStride, size, format));

        Fin<ImageBuffer> created = Create(size, format, rowAlignment, origin, extent);
        if (created.IsFail) return created;

        ImageBuffer buffer = created.ThrowIfFail();
        int widthBytes = (int)rowBytes;
        long baseOffset = sourceByteStride < 0 ? (size.Height - 1L) * absStride : 0L;
        for (int y = 0; y < size.Height; y++)
            source.Slice(checked((int)(baseOffset + (long)y * sourceByteStride)), widthBytes).CopyTo(buffer.RowBytes(y));
        return buffer;
    }

    public Span<byte> AsBytes() {
        ThrowIfDisposed();
        return _owner.Span[..ByteLength];
    }

    public ReadOnlySpan<byte> AsReadOnlyBytes() {
        ThrowIfDisposed();
        return _owner.Span[..ByteLength];
    }

    public Memory<byte> AsMemory() {
        ThrowIfDisposed();
        return _owner.Memory[..ByteLength];
    }

    public ReadOnlyMemory<byte> AsReadOnlyMemory() {
        ThrowIfDisposed();
        return _owner.Memory[..ByteLength];
    }

    public Span<byte> RowBytes(int y) {
        ThrowIfDisposed();
        ArgumentOutOfRangeException.ThrowIfNegative(y);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(y, Size.Height);
        return _owner.Span.Slice(checked(y * ByteStride), Format.RowBytes(Size.Width));
    }

    public ReadOnlySpan<byte> ReadOnlyRowBytes(int y) {
        ThrowIfDisposed();
        ArgumentOutOfRangeException.ThrowIfNegative(y);
        ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(y, Size.Height);
        return _owner.Span.Slice(checked(y * ByteStride), Format.RowBytes(Size.Width));
    }

    public Span<T> AsSpan<T>() where T : unmanaged {
        RequireTight<T>();
        return MemoryMarshal.Cast<byte, T>(AsBytes());
    }

    public ReadOnlySpan<T> AsReadOnlySpan<T>() where T : unmanaged {
        RequireTight<T>();
        return MemoryMarshal.Cast<byte, T>(AsReadOnlyBytes());
    }

    public Span<T> RowSpan<T>(int y) where T : unmanaged {
        RequireRowDivisible<T>();
        return MemoryMarshal.Cast<byte, T>(RowBytes(y));
    }

    public ReadOnlySpan<T> ReadOnlyRowSpan<T>(int y) where T : unmanaged {
        RequireRowDivisible<T>();
        return MemoryMarshal.Cast<byte, T>(ReadOnlyRowBytes(y));
    }

    public Span2D<T> AsSpan2D<T>() where T : unmanaged {
        int pitch = RequireSpan2DPitch<T>();
        return Span2D<T>.DangerousCreate(ref MemoryMarshal.GetReference(MemoryMarshal.Cast<byte, T>(AsBytes())), Size.Height, Size.Width, pitch);
    }

    public ReadOnlySpan2D<T> AsReadOnlySpan2D<T>() where T : unmanaged {
        int pitch = RequireSpan2DPitch<T>();
        return ReadOnlySpan2D<T>.DangerousCreate(in MemoryMarshal.GetReference(MemoryMarshal.Cast<byte, T>(AsReadOnlyBytes())), Size.Height, Size.Width, pitch);
    }

    public Fin<ImageBuffer> Clone(int? rowAlignment = null) {
        ThrowIfDisposed();
        Fin<ImageBuffer> created = rowAlignment is { } alignment
            ? Create(Size, Format, alignment, Origin, Extent)
            : CreateWithStride(Size, Format, ByteStride, Origin, Extent);
        return created.Map(copy => {
            int widthBytes = Format.RowBytes(Size.Width);
            for (int y = 0; y < Size.Height; y++)
                ReadOnlyRowBytes(y)[..widthBytes].CopyTo(copy.RowBytes(y));
            return copy;
        });
    }

    public PassDigest ContentDigest() {
        ThrowIfDisposed();
        return PassDigest.Of(hash => {
            hash.PointValue(Origin).ExtentValue(Size).ExtentValue(Extent);
            Format.AppendDigest(hash);
            for (int y = 0; y < Size.Height; y++) hash.Append(ReadOnlyRowBytes(y));
        });
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is 0) _owner.Dispose();
    }

    private void ThrowIfDisposed() => ObjectDisposedException.ThrowIf(IsDisposed, this);

    private void RequireTight<T>() where T : unmanaged {
        if (!IsTightlyPacked) throw new InvalidOperationException("Flat span access requires a tightly packed buffer; use RowSpan or AsSpan2D for strided buffers.");
        if (ByteLength % Unsafe.SizeOf<T>() is not 0) throw new InvalidOperationException("Element size does not divide the buffer byte length.");
    }

    private void RequireRowDivisible<T>() where T : unmanaged {
        if (Format.RowBytes(Size.Width) % Unsafe.SizeOf<T>() is not 0) throw new InvalidOperationException("Element size does not divide the row byte width.");
    }

    private int RequireSpan2DPitch<T>() where T : unmanaged {
        int elementSize = Unsafe.SizeOf<T>();
        return elementSize == Format.BytesPerPixel && ByteStride % elementSize is 0
            ? (ByteStride - Format.RowBytes(Size.Width)) / elementSize
            : throw new InvalidOperationException("Span2D element size must match BytesPerPixel and divide ByteStride.");
    }
}
