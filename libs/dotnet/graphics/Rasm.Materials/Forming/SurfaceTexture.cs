using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class SurfaceTexture : IDisposable {
    public PixelExtent Extent { get; }

    private protected SurfaceTexture(PixelExtent extent) => Extent = extent;

    public abstract Span2D<T> Texels<T>() where T : unmanaged;

    public abstract Option<SurfaceTexture> Retain();

    internal abstract Unit Detached();

    private protected abstract void Release();

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            Release();
    }
}

public sealed unsafe class MemoryTexture : SurfaceTexture {
    private readonly Vector4[]? _own;

    public shading_texture_memory Memory { get; }

    private MemoryTexture(PixelExtent extent, shading_texture_memory memory, Vector4[]? own) : base(extent) => (Memory, _own) = (memory, own);

    private static int Bytes(TextureScalar scalar) => scalar switch {
        TextureScalar.Float32 or TextureScalar.Uint32 or TextureScalar.Int32 => sizeof(float),
        TextureScalar.Float16 or TextureScalar.Uint16 or TextureScalar.Int16 or TextureScalar.Unorm16 => sizeof(short),
        TextureScalar.Uint8 or TextureScalar.Int8 or TextureScalar.Unorm8 => sizeof(byte),
    };

    // --- [CREATION]

    private static ulong Packed(shading_texture_memory texels) => (ulong)texels.width * texels.lanes * (ulong)Bytes(texels.scalar);

    public static Fin<MemoryTexture> Lent(shading_texture_memory texels)
        => from placed in Fault.Unless(texels.first is not null && texels.lanes is >= 1u and <= 4u && texels.width <= int.MaxValue && texels.height <= int.MaxValue,
               MaterialReason.Invalid, nameof(shading_texture_memory))
           from extent in PixelExtent.Validated((int)texels.width, (int)texels.height)
           let packed = Packed(texels)
           let stride = texels.row is 0 ? packed : texels.row
           from fits in Fault.Unless(stride >= packed && stride % (ulong)Bytes(texels.scalar) is 0, MaterialReason.Invalid, (packed, stride))
           select new MemoryTexture(extent, texels with { row = stride }, own: null);

    internal static long RowBytes(int width, int lanes, TextureScalar scalar)
        => ((long)width * lanes * Bytes(scalar) + sizeof(Vector4) - 1) / sizeof(Vector4) * sizeof(Vector4);

    internal static Fin<SurfaceTexture> Of(PixelExtent extent, int lanes, TextureScalar scalar, Func<MemoryTexture, Fin<Unit>>? fill = null) {
        long row = RowBytes(extent.Width, lanes, scalar);
        long across = row / sizeof(Vector4);
        return Fault.Unless(across <= System.Array.MaxLength / extent.Height, MaterialReason.OutOfMemory, (extent, lanes, scalar)).Bind(_ => {
            Vector4[] own = GC.AllocateUninitializedArray<Vector4>((int)across * extent.Height, pinned: true);
            MemoryTexture texture = new(extent, new shading_texture_memory {
                first = Unsafe.AsPointer(ref MemoryMarshal.GetArrayDataReference(own)), row = (ulong)row,
                width = (uint)extent.Width, height = (uint)extent.Height, lanes = (uint)lanes, scalar = scalar,
            }, own);
            return fill is null ? texture : Try.lift(() => fill(texture)).Run()
                .Map<SurfaceTexture>(_ => texture).MapFail(error => fun(texture.Dispose)().Return(error));
        });
    }

    // --- [TEXELS]

    public override Span2D<T> Texels<T>() {
        (ulong packed, ulong size) = (Packed(Memory), (ulong)sizeof(T));
        int width = packed % size is 0 && Memory.row % size is 0 ? int.CreateChecked(packed / size)
            : throw Fault.Of(MaterialReason.Invalid, (packed, Memory.row, typeof(T))).ToErrorException();
        int pitch = int.CreateChecked(Memory.row / size) - width;
        return _own is null ? new(Memory.first, Extent.Height, width, pitch)
            : Span2D<T>.DangerousCreate(ref Unsafe.As<Vector4, T>(ref MemoryMarshal.GetArrayDataReference(_own)), Extent.Height, width, pitch);
    }

    public override Option<SurfaceTexture> Retain() => Some<SurfaceTexture>(this);
    internal override Unit Detached() => unit;
    private protected override void Release() => GC.KeepAlive(_own);
}
