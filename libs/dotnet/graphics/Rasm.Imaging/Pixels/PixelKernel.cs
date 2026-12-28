using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class PixelTable {
    public ImmutableArray<Vector4> Texels { get; }
    public int Width { get; }

    private PixelTable(ImmutableArray<Vector4> texels, int width) => (Texels, Width) = (texels, width);

    public static Fin<PixelTable> Row(ReadOnlySpan<Vector4> texels) => Validated([.. texels], texels.Length);

    [MethodShape]
    public static Fin<PixelTable> Validated(ImmutableArray<Vector4> texels, int width)
        => (Width: width, Count: texels.AsSpan().Length) switch {
            ( > 0, > 0 and var count) when count % width is 0 => new PixelTable(texels, width),
            var held => Fault.Of(ImagingReason.Miscounted, held),
        };
}

public record PixelKernel {
    private static readonly ConditionalWeakTable<Type, string> s_entries = [];
    private readonly ReadOnlyMemory<byte> _parameters;
    private readonly ReadOnlyMemory<byte> _companion;

    public Assembly Library { get; init; }
    public string Entry { get; init; }
    public ReadOnlyMemory<byte> Parameters { get => _parameters; init => _parameters = value.ToArray(); }
    public ReadOnlyMemory<byte> Companion { get => _companion; init => _companion = value.ToArray(); }
    public Seq<(int Offset, PixelPass Plane)> Planes { get; init; } = [];
    public Seq<PixelTable> Tables { get; init; } = [];
    public Seq<(int Index, uint Value)> Constants { get; init; } = [];
    public long Taps { get; init; } = 1L;
    public Option<PixelExtent> Block { get; init; }
    public Option<PixelExtent> Group { get; init; }
    public bool SupportsRegions { get; init; }

    public PixelKernel(Assembly library, string entry, long taps, ReadOnlyMemory<byte> parameters = default) : this(library, entry, parameters.ToArray()) => Taps = taps;

    private protected PixelKernel(Assembly library, string entry, byte[] parameters)
        => (Library, Entry, _parameters) = (library, entry, parameters);

    public static string DefaultEntry<TParameters>() where TParameters : unmanaged => DefaultEntry(typeof(TParameters));

    public static string DefaultEntry(Type operation) => s_entries.GetValue(operation, static type => JsonNamingPolicy.SnakeCaseLower.ConvertName(type.Name));
}

public sealed record PixelKernel<TParameters> : PixelKernel where TParameters : unmanaged {
    public PixelKernel(TParameters values, long taps = 1L)
        : base(typeof(TParameters).Assembly, DefaultEntry<TParameters>(), MemoryMarshal.AsBytes(new ReadOnlySpan<TParameters>(in values)).ToArray()) => Taps = taps;
}
