using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Metal.Encoding;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Retained(HashMap<UInt128, IMTLTexture> Passes, HashMap<(Type Kind, UInt128 Digest), IMTLTexture> Contents) {
    internal static Retained Empty { get; } = new([], []);

    internal Retained Kept(UInt128 pass, IMTLTexture texture) => this with { Passes = Passes.AddOrUpdate(pass, texture) };

    internal Retained Kept((Type Kind, UInt128 Digest) key, IMTLTexture texture) => this with { Contents = Contents.AddOrUpdate(key, texture) };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Textures(IMTLDevice device) {
    private const int MaximumExtent = 16_384;
    private const MTLTextureUsage Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget;

    private readonly Atom<Retained> retained = Atom(Retained.Empty);

    // --- [CACHE]

    internal Option<IMTLTexture> Constant(UInt128 digest) => retained.Value.Passes.Find(digest);

    internal Option<IMTLTexture> Content((Type Kind, UInt128 Digest) key) => retained.Value.Contents.Find(key);

    internal Unit Retain(Retained used) => ignore(retained.Swap(_ => (ulong)device.CurrentAllocatedSize > device.RecommendedMaxWorkingSetSize ? Retained.Empty : used));

    // --- [ALLOCATION]

    internal static Fin<PixelExtent> Bounded(PixelExtent extent) =>
        Fault.Unless(extent.Width <= MaximumExtent && extent.Height <= MaximumExtent, MetalReason.Oversize, (extent.Width, extent.Height)).Map(_ => extent);

    internal static MPSTemporaryImage Temporary(MPSCommandBuffer buffer, PixelExtent extent, int readers) {
        MPSTemporaryImage image = MPSTemporaryImage.GetTemporaryImage(
            buffer, MPSImageDescriptor.GetImageDescriptor(MPSImageFeatureChannelFormat.Float32, (nuint)extent.Width, (nuint)extent.Height, 4, 1, Usage));
        image.ReadCount = (nuint)readers;
        return image;
    }

    internal Fin<IMTLTexture> Persistent(PixelExtent extent) => Created(extent.Width, extent.Height, MTLStorageMode.Private);

    private Fin<IMTLTexture> Created(int width, int height, MTLStorageMode storage) =>
        PixelExtent.Validated(width, height).Bind(Bounded).Bind(extent => Optional(device.CreateTexture(new MTLTextureDescriptor {
            TextureType = MTLTextureType.k2D, PixelFormat = MTLPixelFormat.RGBA32Float, Width = (nuint)extent.Width, Height = (nuint)extent.Height, Usage = Usage, StorageMode = storage,
        })).ToFin(Fault.Of(MetalReason.Refused, (width, height))));

    // --- [UPLOADS]

    internal Fin<IMTLTexture> Uploaded(PixelFrame frame) => Written(MemoryMarshal.Cast<float, Vector4>(frame.Block), frame.Size.Width, frame.Size.Height);

    internal Fin<IMTLTexture> Associated(PixelFrame frame) {
        using SpanOwner<Vector4> associated = SpanOwner<Vector4>.Allocate(frame.Size.Width * frame.Size.Height);
        ReadOnlySpan<Vector4> straight = MemoryMarshal.Cast<float, Vector4>(frame.Block);
        Span<Vector4> pixels = associated.Span;
        for (int x = 0; x < pixels.Length; x++)
            pixels[x] = straight[x].Premultiplied();
        return Written(pixels, frame.Size.Width, frame.Size.Height);
    }

    internal Fin<IMTLTexture> Uploaded(Table.Texels table) => Written(table.Values.AsSpan(), table.Width, table.Values.Length / table.Width);

    internal Fin<IMTLTexture> Uploaded(Table.Lattice table) {
        int nodes = table.Values.Size * table.Values.Size * table.Values.Size;
        using SpanOwner<Vector4> lattice = SpanOwner<Vector4>.Allocate(nodes);
        Span2D<float> channels = MemoryMarshal.Cast<Vector4, float>(lattice.Span).AsSpan2D(nodes, 4);
        table.Values.Data.AsSpan2D(nodes, 3).CopyTo(channels[.., ..3]);
        channels.GetColumn(3).Fill(1f);
        return Written(lattice.Span, table.Values.Size, table.Values.Size * table.Values.Size);
    }

    internal Fin<IMTLTexture> Uploaded(Table.Curve table) {
        (int width, int height) = (int.Min(table.Values.Length, MaximumExtent), (table.Values.Length + MaximumExtent - 1) / MaximumExtent);
        using SpanOwner<Vector4> entries = SpanOwner<Vector4>.Allocate(width * height, AllocationMode.Clear);
        Span2D<float> channels = MemoryMarshal.Cast<Vector4, float>(entries.Span).AsSpan2D(width * height, 4);
        for (int channel = 0; channel < 3; channel++)
            table.Values.Channel(channel).CopyTo(channels.GetColumn(channel));
        return Written(entries.Span, width, height);
    }

    private unsafe Fin<IMTLTexture> Written(ReadOnlySpan<Vector4> texels, int width, int height) {
        Fin<IMTLTexture> created = Created(width, height, MTLStorageMode.Shared);
        if (created.Case is IMTLTexture texture) {
            fixed (Vector4* start = texels)
                texture.ReplaceRegion(MTLRegion.Create2D(0, 0, width, height), 0, (nint)start, (nuint)(width * sizeof(Vector4)));
        }
        return created;
    }

    // --- [DIGESTS]

    internal static UInt128 Digest(PixelFrame frame) =>
        Memoized(frame, static frame => Hashed(static (digest, held) => digest.Integer(held.Size.Width).Integer(held.Size.Height).Bytes(MemoryMarshal.AsBytes(held.Block)), frame));

    internal static UInt128 Digest(ImageSource.File file, DateTime written) =>
        Hashed(static (digest, held) => digest.Text(held.File.Path).Text(held.File.Layer.IfNone(string.Empty)).Integer(held.Written.Ticks), (File: file, Written: written));

    internal static UInt128 Digest(Table.Texels table) => Hashed(static (digest, table) => digest.Integer(table.Width).Bytes(MemoryMarshal.AsBytes(table.Values.AsSpan())), table);

    internal static UInt128 Digest(Table.Lattice table) =>
        Memoized(table.Values, static values => Hashed(static (digest, held) => digest.Integer(held.Size).Floats(held.DomainMinimum).Floats(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)), values));

    internal static UInt128 Digest(Table.Curve table) =>
        Memoized(table.Values, static values => Hashed(static (digest, held) => digest.Integer(held.Length).Flag(held.HalfDomain).Floats(held.DomainMinimum).Floats(held.DomainMaximum)
            .Bytes(MemoryMarshal.AsBytes(held.Channel(0))).Bytes(MemoryMarshal.AsBytes(held.Channel(1))).Bytes(MemoryMarshal.AsBytes(held.Channel(2))), values));

    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> Memo = new();

    private static UInt128 Memoized<T>(T value, Func<T, UInt128> digest) where T : class => Memo.GetValue(value, held => new StrongBox<UInt128>(digest((T)held))).Value;

    private static UInt128 Hashed<T>(Func<XxHash128, T, XxHash128> fields, T value) => fields(new XxHash128(), value).GetCurrentHashAsUInt128();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Association {
    extension(Vector4 color) {
        internal Vector4 Premultiplied() => color.W is > 0f and < 1f ? new Vector4(color.AsVector3() * color.W, color.W) : color;

        internal Vector4 Unpremultiplied() => color.W is > 0f and < 1f ? new Vector4(color.AsVector3() / color.W, color.W) : color;
    }
}

internal static class Canonical {
    extension(XxHash128 digest) {
        internal XxHash128 Integer<T>(T value) where T : unmanaged, IBinaryInteger<T> {
            Span<byte> field = stackalloc byte[value.GetByteCount()];
            _ = value.WriteLittleEndian(field);
            digest.Append(field);
            return digest;
        }

        internal XxHash128 Flag(bool value) => digest.Integer(value ? 1 : 0);

        internal XxHash128 Bytes(ReadOnlySpan<byte> value) {
            digest.Integer(value.Length).Append(value);
            return digest;
        }

        internal XxHash128 Floats(Vector3 value) => digest.Bytes(MemoryMarshal.AsBytes(new ReadOnlySpan<Vector3>(in value)));

        internal XxHash128 Text(string value) => digest.Bytes(System.Text.Encoding.UTF8.GetBytes(value));
    }
}
