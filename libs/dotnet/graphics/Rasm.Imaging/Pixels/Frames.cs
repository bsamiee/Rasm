using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class PixelExtent {
    public static PixelExtent Reference { get; } = new(1920, 1080);

    public int Width { get; }
    public int Height { get; }
    public int ShortSide => int.Min(Width, Height);
    public PixelExtent Transposed => new(Height, Width);

    public Vector2 Point(Vector2 position) => position * new Vector2(Width, Height);

    public float Share(double pixels) => (float)(pixels / ShortSide);

    public float Across(float share) => share * ((float)int.Max(Width, Height) / ShortSide);

    public PixelExtent Fitted(PixelExtent bound)
        => (Width <= bound.Width && Height <= bound.Height, (long)bound.Width * Height <= (long)bound.Height * Width) switch {
            (true, _) => this,
            (_, true) => new(bound.Width, (int)(((long)Height * bound.Width - 1) / Width + 1)),
            (_, false) => new((int)(((long)Width * bound.Height - 1) / Height + 1), bound.Height),
        };

    [MethodShape]
    public static Fin<PixelExtent> Validated(int width, int height)
        => Fault.Unless(width >= 1 && height >= 1 && width <= System.Array.MaxLength / 4 / height, ImagingReason.Range, (width, height)).Map(_ => new PixelExtent(width, height));
}

[ValueObject<float>(
    ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true,
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None,
    DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ShortSideLength {
    public static Fin<ShortSideLength> Of(double pixels, PixelExtent at) => Validated(at.Share(pixels));

    public static Fin<ShortSideLength> Across(float share, PixelExtent at) => Validated(at.Across(share));

    private static Fin<ShortSideLength> Validated(float share) => TryCreate(share, out ShortSideLength? length, out Fault<ImagingReason>? fault) ? length : fault;

    public double Pixels(PixelExtent extent) => (double)_value * extent.ShortSide;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref float value)
        => validationError = value is >= 0f and < float.PositiveInfinity ? null : Fault.Of(ImagingReason.Range, value);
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
        public override int Bytes => Unsafe.SizeOf<TPixel>();

        internal override unsafe void Read(nint address, int stride, Memory2D<Vector4> target)
            => _ = Parallel.For(0, target.Height, y => PixelOperations<TPixel>.Instance.ToVector4(
                SixLabors.ImageSharp.Configuration.Default, new ReadOnlySpan<TPixel>((void*)(address + (nint)y * stride), target.Width), target.Span.GetRowSpan(y)));
    }
}

[SmartEnum]
public sealed partial class AlphaConvention {
    public static readonly AlphaConvention Straight = new(static (source, destination) => source.Into(destination, default(Unassociating)));
    public static readonly AlphaConvention Associated = new(static (source, destination) => source.Into(destination, default(Associating)));

    internal Action<ReadOnlySpan<Vector4>, Span<Vector4>> Convert { get; }
}

public closed record PixelContent {
    public Option<ColorEncoding> Encoding => this switch { Values => None, Colors colors => colors.Stated };

    public sealed record Values : PixelContent;

    public sealed record Colors(AlphaConvention Alpha, Option<ColorEncoding> Stated = default) : PixelContent;

    public PixelContent Encoded(Option<ColorEncoding> encoding) => this switch { Values values => values, Colors colors => colors with { Stated = encoding } };

    internal Action<ReadOnlySpan<Vector4>, Span<Vector4>> To(AlphaConvention alpha)
        => this is Colors colors && colors.Alpha != alpha ? alpha.Convert : static (source, destination) => source.CopyTo(destination);
}

public sealed class PixelFrame {
    private readonly Vector4[] _pixels;

    public PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Action<Span<float>> fill) : this(origin, size, extent, content)
        => fill(MemoryMarshal.Cast<Vector4, float>(_pixels.AsSpan()));

    private PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content)
        : this(origin, size, extent, content, GC.AllocateUninitializedArray<Vector4>(size.Width * size.Height)) { }

    internal PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Vector4[] pixels)
        => (Origin, Size, Extent, Content, _pixels) = (origin, size, extent, content, pixels);

    public Point Origin { get; }
    public PixelExtent Size { get; }
    public PixelExtent Extent { get; }
    public PixelContent Content { get; }
    public ReadOnlySpan<float> Block => MemoryMarshal.Cast<Vector4, float>(_pixels.AsSpan());
    public ReadOnlyMemory2D<Vector4> View => new(_pixels, Size.Height, Size.Width);
    public Rectangle Window => new(Origin, new Size(Size.Width, Size.Height));

    public static Fin<PixelFrame> Row(ReadOnlySpan<Vector4> texels, PixelContent content) {
        Vector4[] row = texels.ToArray();
        return PixelExtent.Validated(row.Length, 1).Map(extent => new PixelFrame(default, extent, extent, content, row));
    }

    public static PixelFrame From(ReadOnlySpan<byte> bytes, int stride, PixelExtent size, PixelLayout layout, PixelContent content) {
        long offset = (size.Height - 1L) * long.Abs(stride);
        ArgumentOutOfRangeException.ThrowIfLessThan(bytes.Length, offset + (long)layout.Bytes * size.Width, nameof(bytes));
        unsafe {
            fixed (byte* start = bytes)
                return From((nint)start + (stride < 0 ? (nint)offset : 0), stride, default, size, size, layout, content);
        }
    }

    public static PixelFrame From(nint address, int stride, Point origin, PixelExtent size, PixelExtent extent, PixelLayout layout, PixelContent content) {
        ArgumentOutOfRangeException.ThrowIfZero(address);
        ArgumentOutOfRangeException.ThrowIfLessThan(long.Abs(stride), size.Height is 1 ? 0L : (long)layout.Bytes * size.Width, nameof(stride));
        PixelFrame frame = new(origin, size, extent, content);
        layout.Read(address, stride, new(frame._pixels, size.Height, size.Width));
        return frame;
    }

    internal static IO<PixelFrame> Filled(PixelExtent extent, PixelContent content, Func<Memory2D<Vector4>, IO<Unit>> fill) => Filled(default, extent, extent, content, fill);

    internal static IO<PixelFrame> Filled(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Func<Memory2D<Vector4>, IO<Unit>> fill)
        => from frame in IO.lift(() => new PixelFrame(origin, size, extent, content))
           from filled in fill(new(frame._pixels, size.Height, size.Width))
           select frame;

    public PixelFrame As(PixelContent content) => new(Origin, Size, Extent, content, _pixels);

    public PixelFrame Map(PixelContent content, Func<Vector4, Vector4> transform)
        => new(Origin, Size, Extent, content,
            block => ((ReadOnlySpan<Vector4>)_pixels).Into(MemoryMarshal.Cast<float, Vector4>(block), new Transforming(transform)));

    public void CopyTo(Memory<Vector4> canvas, AlphaConvention alpha) => CopyCanvas(canvas, alpha);

    public Fin<Unit> CopyStraightTo(Memory<Vector4> canvas, ColorEncoding encoding)
        => Content.Encoding.ToFin(Fault.Of(ImagingReason.Missing, Content)).Bind(Fin<Unit> (stated) => stated == encoding
            ? CopyCanvas(canvas, AlphaConvention.Straight)
            : stated.Transform(encoding).Map(convert => CopyCanvas(canvas, AlphaConvention.Straight, colors => colors.Into(colors, new Transforming(convert)))));

    private Unit CopyCanvas(Memory<Vector4> canvas, AlphaConvention alpha, Action<Span<Vector4>>? convert = null)
        => ignore(Parallel.For(0, Extent.Height, y => {
            Span<Vector4> colors = Scanline(y, canvas.Slice(y * Extent.Width, Extent.Width).Span, alpha);
            convert?.Invoke(colors);
        }));

    internal PixelFrame Straight
        => Content is PixelContent.Colors colors && colors.Alpha == AlphaConvention.Associated
            ? new PixelFrame(Origin, Size, Extent, colors with { Alpha = AlphaConvention.Straight },
                block => AlphaConvention.Straight.Convert(_pixels, MemoryMarshal.Cast<float, Vector4>(block)))
            : this;

    internal void Samples(int y, Span<float> samples) {
        if (samples.Length == 4 * Extent.Width) {
            Scanline(y, MemoryMarshal.Cast<float, Vector4>(samples), AlphaConvention.Straight);
            return;
        }

        ArgumentOutOfRangeException.ThrowIfNotEqual(samples.Length, 3 * Extent.Width, nameof(samples));
        using SpanOwner<Vector4> storage = SpanOwner<Vector4>.Allocate(Extent.Width);
        Scanline(y, storage.Span, AlphaConvention.Straight);
        Span<Vector4> colors = Content is PixelContent.Values ? [] : storage.Span;
        colors.Into(colors, new Flattening(Content.Encoding.Bind(static encoding => encoding.Transfer.Response)
            .IfNone((static signal => signal, static light => light))));
        MemoryMarshal.Cast<Vector4, float>(storage.Span).AsSpan2D(Extent.Width, 4)[.., ..3].CopyTo(samples.AsSpan2D(Extent.Width, 3));
    }

    private Span<Vector4> Scanline(int y, Span<Vector4> line, AlphaConvention alpha) {
        long row = (long)y - Origin.Y;
        int left = int.Clamp(Origin.X, 0, Extent.Width);
        int right = row >= 0 && row < Size.Height ? (int)long.Clamp((long)Origin.X + Size.Width, left, Extent.Width) : left;
        line[..left].Clear();
        line[right..].Clear();
        Span<Vector4> visible = line[left..right];
        Content.To(alpha)(visible.IsEmpty ? [] : View.Span.GetRowSpan((int)row).Slice(left - Origin.X, visible.Length), visible);
        return visible;
    }

    private readonly struct Transforming(Func<Vector4, Vector4> convert) : IKernel<Vector4, Vector4> {
        public Vector4 Invoke(Vector4 color) => convert(color);
    }

    private readonly struct Flattening((Func<float, float> Light, Func<float, float> Signal) curve) : IKernel<Vector4, Vector4> {
        public Vector4 Invoke(Vector4 source)
            => source.W is 0f or 1f
                ? new(source.AsVector3() * source.W, 1f)
                : new(curve.Signal(curve.Light(source.X) * source.W), curve.Signal(curve.Light(source.Y) * source.W), curve.Signal(curve.Light(source.Z) * source.W), 1f);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShortSideLengths {
    extension(Option<ShortSideLength> length) {
        public float Share => length.Map(static held => (float)held).IfNone(0f);

        public double Pixels(PixelExtent extent) => length.Map(held => held.Pixels(extent)).IfNone(0d);
    }
}
