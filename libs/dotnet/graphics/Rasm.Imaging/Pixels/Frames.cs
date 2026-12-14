using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class PixelExtent {
    public int Width { get; }
    public int Height { get; }
    public int ShortSide => int.Min(Width, Height);
    public PixelExtent Transposed => new(Height, Width);

    public Vector2 Point(Vector2 position) => position * new Vector2(Width, Height);

    public PixelExtent Fitted(PixelExtent bound)
        => (long)bound.Width * Height <= (long)bound.Height * Width
            ? bound.Width < Width ? new(bound.Width, (int)((((long)Height * bound.Width) + Width - 1) / Width)) : this
            : bound.Height < Height ? new((int)((((long)Width * bound.Height) + Height - 1) / Height), bound.Height) : this;

    public static Fin<PixelExtent> Validated(int width, int height)
        => Fault.Unless(width >= 1 && height >= 1 && width <= System.Array.MaxLength / 4 / height, ImagingReason.Range, (width, height)).Map(_ => new PixelExtent(width, height));
}

[ValueObject<float>(ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ShortSideLength {
    public double Pixels(PixelExtent extent) => (double)_value * extent.ShortSide;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref float value)
        => validationError = value > 0f && float.IsFinite(value) ? null : Fault.Of(ImagingReason.Range, value);
}

[SmartEnum<string>]
public sealed partial class WrapMode {
    public static readonly WrapMode Black = new("black");
    public static readonly WrapMode Clamp = new("clamp");
    public static readonly WrapMode Periodic = new("periodic");
    public static readonly WrapMode Mirror = new("mirror");
}

[SmartEnum<string>]
public abstract partial class PixelLayout {
    public static readonly PixelLayout Bgra32 = new Layout<Bgra32>("bgra32");
    public static readonly PixelLayout Rgba32 = new Layout<Rgba32>("rgba32");
    public static readonly PixelLayout Argb32 = new Layout<Argb32>("argb32");
    public static readonly PixelLayout Bgr24 = new Layout<Bgr24>("bgr24");
    public static readonly PixelLayout Rgb24 = new Layout<Rgb24>("rgb24");
    public static readonly PixelLayout Rgb48 = new Layout<Rgb48>("rgb48");
    public static readonly PixelLayout Rgba64 = new Layout<Rgba64>("rgba64");
    public static readonly PixelLayout HalfVector4 = new Layout<HalfVector4>("half-vector4");
    public static readonly PixelLayout RgbaVector = new Layout<RgbaVector>("rgba-vector");

    public abstract int Bytes { get; }

    internal abstract void Read(nint address, int stride, Memory2D<Vector4> target);

    private sealed class Layout<TPixel>(string key) : PixelLayout(key) where TPixel : unmanaged, IPixel<TPixel> {
        private const int PixelsPerThread = 1 << 16;

        public override int Bytes => Unsafe.SizeOf<TPixel>();

        internal override void Read(nint address, int stride, Memory2D<Vector4> target)
            => ParallelHelper.For(0, target.Height, new Expansion(address, stride, target), 1 + (PixelsPerThread / target.Width));

        private readonly unsafe struct Expansion(nint address, int stride, Memory2D<Vector4> target) : IAction {
            public void Invoke(int i)
                => PixelOperations<TPixel>.Instance.ToVector4(
                    SixLabors.ImageSharp.Configuration.Default, new ReadOnlySpan<TPixel>((void*)(address + ((nint)i * stride)), target.Width), target.Span.GetRowSpan(i));
        }
    }
}

public sealed class PixelFrame {
    private readonly Vector4[] _pixels;

    public PixelFrame(Point origin, PixelExtent size, PixelExtent extent, Action<Span<float>> fill) : this(origin, size, extent)
        => fill(MemoryMarshal.Cast<Vector4, float>(_pixels.AsSpan()));

    private PixelFrame(Point origin, PixelExtent size, PixelExtent extent) : this(origin, size, extent, GC.AllocateUninitializedArray<Vector4>(size.Width * size.Height)) { }

    private PixelFrame(Point origin, PixelExtent size, PixelExtent extent, Vector4[] pixels) => (Origin, Size, Extent, _pixels) = (origin, size, extent, pixels);

    public Point Origin { get; }
    public PixelExtent Size { get; }
    public PixelExtent Extent { get; }
    public ReadOnlySpan<float> Block => MemoryMarshal.Cast<Vector4, float>(_pixels.AsSpan());
    public ReadOnlyMemory2D<Vector4> View => new(_pixels, Size.Height, Size.Width);
    public Rectangle Window => new(Origin, new Size(Size.Width, Size.Height));

    public static Fin<PixelFrame> Row(ReadOnlySpan<Vector4> texels)
        => texels.ToArray() switch { var row => PixelExtent.Validated(row.Length, 1).Map(extent => new PixelFrame(default, extent, extent, row)) };

    public static PixelFrame From(nint address, int stride, Point origin, PixelExtent size, PixelExtent extent, PixelLayout layout) {
        PixelFrame frame = new(origin, size, extent);
        layout.Read(address, stride, new(frame._pixels, size.Height, size.Width));
        return frame;
    }

    internal static IO<PixelFrame> Filled(PixelExtent extent, Func<Memory2D<Vector4>, IO<Unit>> fill)
        => from frame in IO.lift(() => new PixelFrame(default, extent, extent))
           from filled in fill(new(frame._pixels, extent.Height, extent.Width))
           select frame;

    internal void Scanline<TResult, TKernel>(int y, Span<TResult> line, TKernel kernel) where TResult : unmanaged where TKernel : struct, IKernel<Vector4, TResult> {
        Rectangle visible = Rectangle.Intersect(Window, new Rectangle(0, y, Extent.Width, 1));
        line[..visible.Left].Clear();
        line[visible.Right..].Clear();
        (visible.IsEmpty ? [] : View.Span.GetRowSpan(y - Origin.Y).Slice(visible.Left - Origin.X, visible.Width)).Into(line[visible.Left..visible.Right], kernel);
    }
}
