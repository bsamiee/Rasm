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

    protected virtual void Dispose(bool disposing) {
        if (disposing)
            Release();
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }
}

public sealed unsafe class MemoryTexture : SurfaceTexture {
    private readonly Array? _own;

    public shading_texture_memory Memory { get; }

    private static int Bytes(TextureScalar scalar) => scalar switch {
        TextureScalar.Float32 or TextureScalar.Uint32 or TextureScalar.Int32 => sizeof(float),
        TextureScalar.Float16 or TextureScalar.Uint16 or TextureScalar.Int16 or TextureScalar.Unorm16 => sizeof(short),
        TextureScalar.Uint8 or TextureScalar.Int8 or TextureScalar.Unorm8 => sizeof(byte),
    };

    private MemoryTexture(PixelExtent extent, shading_texture_memory memory, Array? own) : base(extent) => (Memory, _own) = (memory, own);

    // --- [CREATION]

    public static Fin<MemoryTexture> Lent(shading_texture_memory texels)
        => from placed in Fault.Unless(texels.first is not null && texels.lanes is >= 1u and <= 4u, MaterialReason.Invalid, nameof(shading_texture_memory))
           from extent in PixelExtent.Validated(checked((int)texels.width), checked((int)texels.height))
           select new MemoryTexture(extent, texels with { row = texels.row > 0 ? texels.row : (ulong)texels.width * texels.lanes * (ulong)Bytes(texels.scalar) }, own: null);

    internal static Fin<MemoryTexture> Of(PixelExtent extent, int lanes, TextureScalar scalar) {
        long across = ((long)extent.Width * lanes * Bytes(scalar) + sizeof(Vector4) - 1) / sizeof(Vector4);
        return Fault.Unless(across * extent.Height <= System.Array.MaxLength, MaterialReason.OutOfMemory, (extent, lanes, scalar)).Map(_ => {
            Vector4[] own = GC.AllocateUninitializedArray<Vector4>((int)across * extent.Height, pinned: true);
            return new MemoryTexture(extent, new shading_texture_memory {
                first = Unsafe.AsPointer(ref MemoryMarshal.GetArrayDataReference(own)), row = (ulong)across * (ulong)sizeof(Vector4),
                width = (uint)extent.Width, height = (uint)extent.Height, lanes = (uint)lanes, scalar = scalar,
            }, own);
        });
    }

    // --- [TEXELS]

    public override Span2D<T> Texels<T>() {
        int width = Extent.Width * (int)Memory.lanes * Bytes(Memory.scalar) / sizeof(T);
        return new(Memory.first, Extent.Height, width, (int)Memory.row / sizeof(T) - width);
    }

    public override Option<SurfaceTexture> Retain() => Some<SurfaceTexture>(this);

    internal override Unit Detached() => unit;

    private protected override void Release() => GC.KeepAlive(_own);
}
