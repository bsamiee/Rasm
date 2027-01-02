using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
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
using MathNet.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Storage.Digests;
using SixLabors.ImageSharp.PixelFormats;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class PixelExtent {
    public static PixelExtent Single { get; } = new(1, 1);
    public static PixelExtent Reference { get; } = new(1920, 1080);

    public int Width { get; }
    public int Height { get; }

    public int ShortSide => int.Min(Width, Height);
    public PixelExtent Transposed => new(Height, Width);
    internal Rectangle Turned(Rectangle area, int orientation) {
        int left = orientation is 2 or 3 or 7 or 8 ? Width - area.Right : area.Left;
        int top = orientation is 3 or 4 or 6 or 7 ? Height - area.Bottom : area.Top;
        return orientation is >= 5 and <= 8 ? new(top, left, area.Height, area.Width) : new(left, top, area.Width, area.Height);
    }
    internal long Count => (long)Width * Height;
    public Fin<int> FrameLength => Count <= MaximumPixels ? (int)Count : Fault.Of(ImagingReason.Oversize, (Width, Height));
    internal static int MaximumPixels => System.Array.MaxLength / (Unsafe.SizeOf<Vector4>() / sizeof(float));

    public PixelExtent Reduced(int factor) => factor <= 1 ? this : new((Width - 1) / factor + 1, (Height - 1) / factor + 1);

    public Vector2 Point(Vector2 position) => position * new Vector2(Width, Height);

    public Rectangle Pixels(UnitRect area, int least = 0) {
        Vector2 low = Vector2.Round(Point(area.Low.Vector), MidpointRounding.ToEven);
        Vector2 high = Vector2.Round(Point(area.High.Vector), MidpointRounding.ToEven);
        int left = int.Clamp((int)low.X, 0, int.Max(0, Width - least));
        int top = int.Clamp((int)low.Y, 0, int.Max(0, Height - least));
        return Rectangle.FromLTRB(left, top, int.Min(int.Max((int)high.X, left + least), Width), int.Min(int.Max((int)high.Y, top + least), Height));
    }

    public UnitRect Area(Rectangle pixels) {
        Vector2 whole = new(Width, Height);
        return new(UnitPoint.Clamped(new Vector2(pixels.Left, pixels.Top) / whole), UnitPoint.Clamped(new Vector2(pixels.Right, pixels.Bottom) / whole));
    }

    public Rectangle Around(UnitPoint center, Vector2 pixels) {
        Vector2 whole = new(Width, Height);
        Vector2 size = Vector2.Clamp(Vector2.Round(pixels * float.Min(1f, float.Min(Width / pixels.X, Height / pixels.Y)), MidpointRounding.AwayFromZero), Vector2.One, whole);
        Vector2 start = Vector2.Clamp(Vector2.Truncate(Point(center.Vector)) - Vector2.Truncate(size / 2f), Vector2.Zero, whole - size);
        return new((int)start.X, (int)start.Y, (int)size.X, (int)size.Y);
    }

    public float Share(double pixels) => (float)(pixels / ShortSide);
    public float Across(float share) => share * ((float)int.Max(Width, Height) / ShortSide);

    public Fin<PixelExtent> Fitted(int longSide) => Validated(int.Min(longSide, Width), int.Min(longSide, Height)).Map(Fitted);

    public PixelExtent Fitted(PixelExtent bound)
        => (Width <= bound.Width && Height <= bound.Height, (long)bound.Width * Height <= (long)bound.Height * Width) switch {
            (true, _) => this,
            (_, true) => new(bound.Width, (int)(((long)Height * bound.Width - 1) / Width + 1)),
            (_, false) => new((int)(((long)Width * bound.Height - 1) / Height + 1), bound.Height),
        };

    public Rectangle Scaled(Rectangle window, PixelExtent target)
        => Rectangle.FromLTRB(
            (int)((long)window.Left * target.Width / Width), (int)((long)window.Top * target.Height / Height),
            (int)(((long)window.Right * target.Width + Width - 1) / Width), (int)(((long)window.Bottom * target.Height + Height - 1) / Height));

    [MethodShape]
    public static Fin<PixelExtent> Validated(int width, int height)
        => Fault.Unless(width >= 1 && height >= 1, ImagingReason.Range, (width, height)).Map(_ => new PixelExtent(width, height));

    internal static int Center(int index, int count, int size) => (int)((2L * index + 1L) * size / (2L * count));
}

[ValueObject<float>(
    ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true,
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None,
    DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ShortSideLength {
    public static Fin<ShortSideLength> Of(double pixels, PixelExtent at) => Validated(at.Share(pixels));
    public static Fin<ShortSideLength> Across(float share, PixelExtent at) => Validated(at.Across(share));
    internal static Fin<ShortSideLength> Validated(float share) => TryCreate(share, out ShortSideLength? length, out Fault<ImagingReason>? fault) ? length : fault;

    public double Pixels(PixelExtent extent) => (double)_value * extent.ShortSide;

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref float value)
        => validationError = value is >= 0f and < float.PositiveInfinity ? null : Fault.Of(ImagingReason.Range, value);
}

[SmartEnum<string>]
public sealed partial class AlphaConvention {
    private readonly struct WithoutAlpha : IKernel<Vector4, Vector4> {
        public Vector4 Invoke(Vector4 source) => source with { W = 1f };
    }

    public static readonly AlphaConvention Straight = new(nameof(Straight), static (source, destination) => source.Into(destination, default(Unassociating)));
    public static readonly AlphaConvention Associated = new(nameof(Associated), static (source, destination) => source.Into(destination, default(Associating)));
    public static readonly AlphaConvention Opaque = new(nameof(Opaque), static (source, destination) => source.Into(destination, default(WithoutAlpha)));

    internal Action<ReadOnlySpan<Vector4>, Span<Vector4>> Convert { get; }
}

public closed record PixelContent {
    public sealed record Values : PixelContent {
        public bool Whole { get; init; }
    }

    public sealed record Colors(AlphaConvention Alpha, Option<ColorEncoding> Stated = default) : PixelContent {
        public float Headroom { get; init; } = 1f;
    }

    public Option<ColorEncoding> Encoding => this switch { Values => None, Colors colors => colors.Stated };

    public PixelContent Encoded(Option<ColorEncoding> encoding) => this switch { Values values => values, Colors colors => colors with { Stated = encoding } };

    internal PixelContent Converted(ColorEncoding target)
        => this is Colors { Headroom: > 1f } colors
            ? colors with { Stated = target, Headroom = float.Max(1f, colors.Headroom * colors.Stated.Map(stated => stated.RelativeWhite(target)).IfNone(1f)) }
            : Encoded(target);

    public XxHash128 AppendDigest(XxHash128 hash)
        => (this is Values { Whole: true } ? hash.Flag(value: true) : hash).Optional(this is Colors colors ? Some(colors) : None, static (digest, color) =>
            digest.Text(color.Alpha.Key).Single(color.Headroom).Optional(color.Stated, static (current, encoding) => encoding.AppendDigest(current)));

    internal PixelContent WithAlpha(AlphaConvention alpha)
        => this is Colors colors && colors.Alpha != alpha ? colors with { Alpha = alpha } : this;

    internal Action<ReadOnlySpan<Vector4>, Span<Vector4>> To(AlphaConvention alpha)
        => this switch {
            Colors colors when colors.Alpha == AlphaConvention.Opaque || alpha == AlphaConvention.Opaque => AlphaConvention.Opaque.Convert,
            Colors colors when colors.Alpha != alpha => alpha.Convert,
            Colors or Values => static (source, destination) => source.CopyTo(destination),
        };
}

public sealed record PixelDamage(Rectangle Area, Error Cause);

public sealed class PixelFrame {
    private readonly struct Sampling<T>(T[] pixels, Func<int, T> sample) : IAction {
        public void Invoke(int i) => pixels[i] = sample(i);
    }

    private readonly struct Replicating : IKernel<uint, Vector4> {
        public Vector4 Invoke(uint source) => new(new Vector3(source), 1f);
    }

    private readonly struct Encoding(ColorEncoding source, ColorEncoding target, bool associated) : IKernel<Vector4, Vector4> {
        private readonly Func<Vector4, Vector4> _convert = source.Transform(target);

        public Vector4 Invoke(Vector4 color) {
            float coverage = associated && color.W is not 0f ? color.W : 1f;
            return new(_convert(new Vector4(color.AsVector3() / coverage, color.W)).AsVector3() * coverage, color.W);
        }
    }

    private readonly struct Flattening((Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) curve) : IKernel<Vector4, Vector4> {
        public Vector4 Invoke(Vector4 source)
            => source.W is 0f or 1f
                ? new(source.AsVector3() * source.W, 1f)
                : new(curve.Signal(curve.Light(source.AsVector3()) * source.W), 1f);
    }

    private const int BandPixels = 1 << 21;

    private readonly Vector4[] _pixels;
    private readonly Lazy<UInt128> _digest;
    private readonly Lazy<bool> _complete;

    public Point Origin { get; }
    public PixelExtent Size { get; }
    public PixelExtent Extent { get; }
    public PixelContent Content { get; }
    public Option<ReadOnlyMemory2D<uint>> UInt32Samples { get; }

    public Seq<PixelDamage> Damage { get; init; }

    public PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Action<Span<float>> fill) : this(origin, size, extent, content)
        => fill(MemoryMarshal.Cast<Vector4, float>(_pixels.AsSpan()));

    public PixelFrame(Point origin, PixelExtent extent, PixelContent content, ReadOnlySpan2D<Vector4> pixels)
        : this(origin, PixelExtent.Validated(pixels.Width, pixels.Height).ThrowIfFail(), extent, content) => pixels.CopyTo(_pixels);

    public PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Action<int, int, Span<Vector4>> fill) : this(origin, size, extent, content)
        => Parallel.For(0, size.Height, row => fill(origin.Y + row, origin.X, _pixels.AsSpan(row * size.Width, size.Width)));

    public PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Func<int, Vector4> sample) : this(origin, size, extent, content)
        => ParallelHelper.For(0, _pixels.Length, new Sampling<Vector4>(_pixels, sample), 1 << 12);

    private PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Option<ReadOnlyMemory2D<uint>> uint32Samples = default)
        : this(origin, size, extent, content, GC.AllocateUninitializedArray<Vector4>(size.FrameLength.IfFail(static error => throw error.ToErrorException())), uint32Samples) { }

    internal PixelFrame(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Vector4[] pixels, Option<ReadOnlyMemory2D<uint>> uint32Samples = default)
        => (Origin, Size, Extent, Content, _pixels, UInt32Samples, _digest, _complete) = (origin, size, extent, content, pixels, uint32Samples, new Lazy<UInt128>(Digested),
            new Lazy<bool>(() => Size == Extent && !TensorPrimitives.IsNaNAny(Block)));

    public UInt128 Digest => _digest.Value;
    public bool Complete => _complete.Value;
    public ReadOnlySpan<float> Block => MemoryMarshal.Cast<Vector4, float>(_pixels.AsSpan());
    public Vector4 this[int index] => _pixels[index];
    public ReadOnlyMemory2D<Vector4> View => new(_pixels, Size.Height, Size.Width);
    public Rectangle Window => new(Origin, new Size(Size.Width, Size.Height));

    public (Vector4 Low, Vector4 High) Bounds
        => _pixels.Aggregate((Low: new Vector4(float.PositiveInfinity), High: new Vector4(float.NegativeInfinity)),
            static (bounds, sample) => (Vector4.MinNumber(bounds.Low, sample), Vector4.MaxNumber(bounds.High, sample)));

    public Vector4 Mean {
        get {
            Vector256<double> mean = _pixels.Aggregate(Vector256<double>.Zero,
                static (sum, sample) => sum + Vector256.WidenLower(sample.AsVector128().ToVector256Unsafe())) / _pixels.Length;
            return new((float)mean[0], (float)mean[1], (float)mean[2], (float)mean[3]);
        }
    }

    private UInt128 Digested() {
        XxHash128 digest = new XxHash128().Integer(Origin.X).Integer(Origin.Y).Integer(Size.Width).Integer(Size.Height).Integer(Extent.Width).Integer(Extent.Height);
        Content.AppendDigest(digest);
        for (int y = 0; y < Size.Height; y++)
            digest.Append(MemoryMarshal.AsBytes(View.Span.GetRowSpan(y)));
        ReadOnlyMemory2D<uint> samples = UInt32Samples.IfNone(default(ReadOnlyMemory2D<uint>));
        for (int y = 0; y < samples.Height; y++)
            digest.Append(MemoryMarshal.AsBytes(samples.Span.GetRowSpan(y)));
        return digest.GetCurrentHashAsUInt128();
    }

    // --- [CREATION]

    public PixelFrame Sampled(PixelContent content, Func<int, Vector4> sample) => new(Origin, Size, Extent, content, sample);

    public Func<int, Vector4> Resampled(PixelExtent size, (WrapMode Across, WrapMode Down) edges, bool blended = true,
        Option<(double X, double Y)> step = default, (int X, int Y) origin = default, int samples = 1) {
        (double dx, double dy) = step.IfNone(((double)Size.Width / size.Width, (double)Size.Height / size.Height));
        (Func<int, int> across, Func<int, int> down) = (Folded(edges.Across, Size.Width), Folded(edges.Down, Size.Height));
        double offset = blended ? 0.5d : 0d;
        return samples <= 1 && step.IsNone && origin == default && size == Size ? index => _pixels[index] : Sample;

        Vector4 Sample(int index) {
            (int row, int column) = int.DivRem(index, size.Width);
            (double x, double y) = ((double)column + origin.X, (double)row + origin.Y);
            if (samples <= 1) return At(x + 0.5d, y + 0.5d);
            Vector4 sum = Vector4.Zero;
            for (int v = 0; v < samples; v++)
                for (int u = 0; u < samples; u++)
                    sum += At(x + (u + 0.5d) / samples, y + (v + 0.5d) / samples);
            return sum / ((float)samples * samples);
        }

        Vector4 At(double x, double y) {
            (double u, double v) = (x * dx - offset, y * dy - offset);
            (int left, int top) = ((int)double.Floor(u), (int)double.Floor(v));
            (int west, int north) = (across(left), down(top));
            if (!blended) return Pixel(west, north);
            (int east, int south) = (across(left + 1), down(top + 1));
            float right = (float)(u - left);
            return Vector4.Lerp(Vector4.Lerp(Pixel(west, north), Pixel(east, north), right), Vector4.Lerp(Pixel(west, south), Pixel(east, south), right), (float)(v - top));
        }

        Vector4 Pixel(int x, int y) => x < 0 || y < 0 ? Vector4.Zero : _pixels[y * Size.Width + x];

        static Func<int, int> Folded(WrapMode mode, int length) => mode switch {
            WrapMode.TransparentBlack => at => at >= 0 && at < length ? at : -1,
            WrapMode.Clamp => at => int.Clamp(at, 0, length - 1),
            WrapMode.Periodic => at => Euclid.Modulus(at, length),
            WrapMode.Mirror => at => {
                int turn = Euclid.Modulus(at, 2 * length);
                return int.Min(turn, 2 * length - 1 - turn);
            },
        };
    }

    public static Fin<PixelFrame> Row(ReadOnlySpan<Vector4> texels, PixelContent content, Option<int> width = default)
        => From(ImmutableArray.Create(texels), content, width);

    public static Fin<PixelFrame> From(ImmutableArray<Vector4> texels, PixelContent content, Option<int> width = default) {
        Vector4[] held = ImmutableCollectionsMarshal.AsArray(texels) ?? [];
        int across = width.IfNone(held.Length);
        return Fault.Unless(across > 0 && held.Length > 0 && held.Length % across is 0, ImagingReason.Miscounted, (across, held.Length))
            .Bind(_ => PixelExtent.Validated(across, held.Length / across))
            .Bind(extent => extent.FrameLength.Map(_ => new PixelFrame(default, extent, extent, content, held)));
    }

    public static PixelFrame From<TPixel>(ReadOnlySpan<byte> bytes, int stride, PixelExtent size, PixelContent content)
        where TPixel : unmanaged, IPixel<TPixel> {
        long offset = (size.Height - 1L) * long.Abs(stride);
        ArgumentOutOfRangeException.ThrowIfLessThan(bytes.Length, offset + (long)Unsafe.SizeOf<TPixel>() * size.Width, nameof(bytes));
        unsafe {
            fixed (byte* start = bytes)
                return From<TPixel>((nint)start + (stride < 0 ? (nint)offset : 0), stride, default, size, size, content);
        }
    }

    public static PixelFrame From<TPixel>(nint address, int stride, Point origin, PixelExtent size, PixelExtent extent, PixelContent content)
        where TPixel : unmanaged, IPixel<TPixel> {
        ArgumentOutOfRangeException.ThrowIfZero(address);
        ArgumentOutOfRangeException.ThrowIfLessThan(long.Abs(stride), size.Height is 1 ? 0L : (long)Unsafe.SizeOf<TPixel>() * size.Width, nameof(stride));
        (PixelFrame frame, Memory2D<Vector4> target) = Blank(origin, size, extent, content);
        SixLabors.ImageSharp.Configuration configuration = SixLabors.ImageSharp.Configuration.Default;
        PixelOperations<TPixel> operations = PixelOperations<TPixel>.Instance;
        _ = Parallel.For(0, target.Height, y => {
            unsafe {
                operations.ToVector4(configuration, new ReadOnlySpan<TPixel>((void*)(address + (nint)y * stride), target.Width), target.Span.GetRowSpan(y));
            }
        });
        return frame;
    }

    public static Fin<PixelFrame> Integers(ReadOnlyMemory2D<uint> samples, PixelExtent extent, Point origin = default)
        => PixelExtent.Validated(samples.Width, samples.Height).Bind(size => Try.lift(() => {
            PixelFrame frame = new(origin, size, extent, new PixelContent.Values { Whole = true }, Some(samples));
            for (int y = 0; y < size.Height; y++)
                samples.Span.GetRowSpan(y).Into(frame._pixels.AsSpan(y * size.Width, size.Width), default(Replicating));
            return frame;
        }).Run());

    internal static IO<PixelFrame> Filled(PixelExtent extent, PixelContent content, Func<Memory2D<Vector4>, IO<Unit>> fill) => Filled(default, extent, extent, content, fill);

    internal static IO<PixelFrame> Filled(Point origin, PixelExtent size, PixelExtent extent, PixelContent content, Func<Memory2D<Vector4>, IO<Unit>> fill)
        => from blank in IO.lift(() => Blank(origin, size, extent, content))
           from filled in fill(blank.Pixels)
           select blank.Frame;

    internal static (PixelFrame Frame, Memory2D<Vector4> Pixels) Blank(Point origin, PixelExtent size, PixelExtent extent, PixelContent content) {
        PixelFrame frame = new(origin, size, extent, content);
        return (frame, new(frame._pixels, size.Height, size.Width));
    }

    // --- [CONVERSIONS]

    public PixelFrame As(PixelContent content) => new(Origin, Size, Extent, content, _pixels, UInt32Samples) { Damage = Damage };
    public PixelFrame Rebased() => Origin.IsEmpty && Size == Extent ? this : Placed(default, Size);

    internal PixelFrame Turned(int orientation) {
        if (orientation is < 2 or > 8) return this;
        (bool transposed, bool mirrored, bool inverted) = (orientation >= 5, orientation is 2 or 3 or 7 or 8, orientation is 3 or 4 or 6 or 7);
        PixelExtent size = transposed ? Size.Transposed : Size;
        return new(Extent.Turned(Window, orientation).Location, size, transposed ? Extent.Transposed : Extent, Content, Upright(View),
            UInt32Samples.Map(samples => new ReadOnlyMemory2D<uint>(Upright(samples), size.Height, size.Width))) {
            Damage = Damage.Map(held => held with { Area = Extent.Turned(held.Area, orientation) }).Strict(),
        };

        T[] Upright<T>(ReadOnlyMemory2D<T> source) where T : unmanaged {
            T[] values = GC.AllocateUninitializedArray<T>(_pixels.Length);
            ParallelHelper.For(0, values.Length, new Sampling<T>(values, at => {
                (int column, int row) = transposed ? (at / size.Width, at % size.Width) : (at % size.Width, at / size.Width);
                return source.Span[inverted ? Size.Height - 1 - row : row, mirrored ? Size.Width - 1 - column : column];
            }), 1 << 12);
            return values;
        }
    }

    internal PixelFrame Placed(Point origin, PixelExtent extent) => new(origin, Size, extent, Content, _pixels, UInt32Samples) {
        Damage = Damage.Map(held => held with { Area = held.Area with { X = held.Area.X - Origin.X + origin.X, Y = held.Area.Y - Origin.Y + origin.Y } }),
    };

    public Fin<PixelFrame> Cut(Rectangle region)
        => Rectangle.Intersect(Window, region) switch {
            var held when held == Window => this,
            var held => PixelExtent.Validated(held.Width, held.Height).MapFail(_ => Fault.Of(ImagingReason.NoSamples, region)).Map(size => {
                (int row, int column) = (held.Y - Origin.Y, held.X - Origin.X);
                PixelFrame frame = new(held.Location, size, Extent, Content, UInt32Samples.Map(samples => samples.Slice(row, column, held.Height, held.Width))) {
                    Damage = Damage.Filter(part => part.Area.IntersectsWith(held)).Strict(),
                };
                View.Span.Slice(row, column, held.Height, held.Width).CopyTo(frame._pixels);
                return frame;
            }),
        };

    internal Fin<PixelFrame> Checked(string path, bool partial, IEnumerable<PixelDamage> damage)
        => partial ? Marked(toSeq(damage)) : toSeq(damage.Take(1)).Head.Match(
            Some: Fin<PixelFrame> (first) => Fault.Of(ImagingReason.Damaged, (path, first.Area), inner: first.Cause),
            None: () => this);

    internal PixelFrame Marked(Seq<PixelDamage> damage) => new(Origin, Size, Extent, Content, _pixels, UInt32Samples) { Damage = damage.Strict() };

    public PixelFrame Straight => Unassociated(AlphaConvention.Straight);
    public PixelFrame Flattened => Unassociated(AlphaConvention.Opaque);

    private PixelFrame Unassociated(AlphaConvention alpha)
        => Content is PixelContent.Colors colors && colors.Alpha != alpha
            ? new PixelFrame(Origin, Size, Extent, colors with { Alpha = alpha }, block => {
                Span<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(block);
                Content.To(AlphaConvention.Straight)(_pixels, pixels);
                if (alpha == AlphaConvention.Opaque) pixels.Into(pixels, new Flattening(Response));
            }) { Damage = Damage }
            : this;

    public PixelFrame Map(PixelContent content, Func<Vector4, Vector4> transform) => new(Origin, Size, Extent, content, index => transform(_pixels[index])) { Damage = Damage };

    public Fin<PixelFrame> Converted(ColorEncoding target)
        => Content.Encoding.ToFin(Fault.Of(ImagingReason.Missing, Content)).Map(stated => stated == target ? this
            : new PixelFrame(Origin, Size, Extent, Content.Converted(target), block => ((ReadOnlySpan<Vector4>)_pixels).Into(MemoryMarshal.Cast<float, Vector4>(block),
                new Encoding(stated, target, Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated))) { Damage = Damage });

    // --- [COPIES]

    public IO<Unit> Save(string path, OutputDepth depth, Option<FileMetadata> metadata = default) => ((PixelReader)this).Save(path, depth, metadata);

    public Fin<Unit> CopyTo(Span2D<uint> canvas) {
        if ((canvas.Width, canvas.Height) != (Extent.Width, Extent.Height))
            return Fault.Of(ImagingReason.Range, (canvas.Width, canvas.Height, Extent));
        ReadOnlyMemory2D<uint> samples = UInt32Samples.IfNone(default(ReadOnlyMemory2D<uint>));
        if (samples.IsEmpty) return Fault.Of(ImagingReason.Missing, nameof(UInt32Samples));

        int left = int.Clamp(Origin.X, 0, canvas.Width);
        int top = int.Clamp(Origin.Y, 0, canvas.Height);
        int width = (int)long.Clamp((long)Origin.X + Size.Width - left, 0, canvas.Width - left);
        int height = (int)long.Clamp((long)Origin.Y + Size.Height - top, 0, canvas.Height - top);
        if (width != canvas.Width || height != canvas.Height) canvas.Clear();
        if (width > 0 && height > 0)
            samples.Span.Slice(top - Origin.Y, left - Origin.X, height, width).CopyTo(canvas.Slice(top, left, height, width));
        return unit;
    }

    public void CopyTo(Memory<Vector4> canvas, AlphaConvention alpha) => CopyRows(0, canvas[..int.CreateChecked(Extent.Count)], alpha);

    public void CopyTo<TPixel>(Span<byte> bytes, int stride, AlphaConvention alpha) where TPixel : unmanaged, IPixel<TPixel> {
        long offset = (Extent.Height - 1L) * long.Abs(stride);
        ArgumentOutOfRangeException.ThrowIfLessThan(bytes.Length, offset + (long)Unsafe.SizeOf<TPixel>() * Extent.Width, nameof(bytes));
        unsafe {
            fixed (byte* start = bytes)
                CopyTo<TPixel>((nint)start + (stride < 0 ? (nint)offset : 0), stride, alpha);
        }
    }

    public void CopyTo<TPixel>(nint address, int stride, AlphaConvention alpha) where TPixel : unmanaged, IPixel<TPixel> {
        ArgumentOutOfRangeException.ThrowIfZero(address);
        ArgumentOutOfRangeException.ThrowIfLessThan(long.Abs(stride), Extent.Height is 1 ? 0L : (long)Unsafe.SizeOf<TPixel>() * Extent.Width, nameof(stride));
        SixLabors.ImageSharp.Configuration configuration = SixLabors.ImageSharp.Configuration.Default;
        PixelOperations<TPixel> operations = PixelOperations<TPixel>.Instance;
        _ = Parallel.For(0, Extent.Height, y => {
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(Extent.Width);
            Scanline(y, line.Span, alpha);
            unsafe {
                operations.FromVector4Destructive(configuration, line.Span, new Span<TPixel>((void*)(address + (nint)y * stride), Extent.Width));
            }
        });
    }

    public Fin<Unit> CopyTo(Memory<Vector4> canvas, AlphaConvention alpha, ColorEncoding encoding)
        => Converting(alpha, encoding).Map(convert => CopyRows(0, canvas[..int.CreateChecked(Extent.Count)], alpha, convert.ValueUnsafe()));

    private Fin<Option<Action<Span<Vector4>>>> Converting(AlphaConvention alpha, Option<ColorEncoding> encoding)
        => encoding.Filter(target => Content.Encoding != Some(target)).Traverse(target =>
            Content.Encoding.ToFin(Fault.Of(ImagingReason.Missing, Content)).Map<Action<Span<Vector4>>>(stated => {
                Encoding convert = new(stated, target, alpha == AlphaConvention.Associated);
                return colors => colors.Into(colors, convert);
            })).As();

    private bool Holds(int top, int bottom, AlphaConvention alpha, Option<ColorEncoding> encoding)
        => Origin.X is 0 && Size.Width == Extent.Width && Origin.Y <= top && bottom <= (long)Origin.Y + Size.Height && Content switch {
            PixelContent.Values => encoding.IsNone,
            PixelContent.Colors colors => colors.Alpha == alpha && encoding.ForAll(stated => colors.Stated == Some(stated)),
        };

    public Fin<Unit> Read(AlphaConvention alpha, Action<int, ReadOnlySpan<Vector4>> rows, Option<ColorEncoding> encoding = default)
        => Read(0, Extent.Height, alpha, rows, encoding);

    internal Fin<Unit> Read(int top, int bottom, AlphaConvention alpha, Action<int, ReadOnlySpan<Vector4>> rows, Option<ColorEncoding> encoding) {
        return Holds(top, bottom, alpha, encoding)
            ? fun(() => rows(top, _pixels.AsSpan((top - Origin.Y) * Extent.Width, (bottom - top) * Extent.Width)))()
            : Converting(alpha, encoding).Map(convert => Banded(convert.ValueUnsafe()));

        Unit Banded(Action<Span<Vector4>>? convert) {
            int height = int.Clamp(BandPixels / Extent.Width, 1, bottom - top);
            using MemoryOwner<Vector4> band = MemoryOwner<Vector4>.Allocate(height * Extent.Width);
            for (int first = top; first < bottom; first += height) {
                Memory<Vector4> filled = band.Memory[..(int.Min(height, bottom - first) * Extent.Width)];
                ignore(CopyRows(first, filled, alpha, convert));
                rows(first, filled.Span);
            }

            return unit;
        }
    }

    public Fin<T> Read<T>(AlphaConvention alpha, Func<ReadOnlySpan<Vector4>, T> consume, Option<ColorEncoding> encoding = default)
        => Holds(0, Extent.Height, alpha, encoding)
            ? consume(_pixels.AsSpan(-Origin.Y * Extent.Width, Extent.Width * Extent.Height))
            : Extent.FrameLength.Bind(length => {
                using MemoryOwner<Vector4> canvas = MemoryOwner<Vector4>.Allocate(length);
                return Converting(alpha, encoding).Map(convert => CopyRows(0, canvas.Memory, alpha, convert.ValueUnsafe())).Map(_ => consume(canvas.Span));
            });

    private Unit CopyRows(int top, Memory<Vector4> rows, AlphaConvention alpha, Action<Span<Vector4>>? convert = null)
        => ignore(Parallel.For(0, rows.Length / Extent.Width, y => {
            Span<Vector4> colors = Scanline(top + y, rows.Slice(y * Extent.Width, Extent.Width).Span, alpha);
            convert?.Invoke(colors);
        }));

    private (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) Response
        => Content.Encoding.Map(static encoding => encoding.Transfer.Response(encoding.Gamut)).IfNone((static signal => signal, static light => light));

    internal (float Most, double Sum) Light(int top, int bottom) {
        (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) response = Response;
        (float Most, double Sum)[] rows = new (float, double)[bottom - top];
        _ = Parallel.For(top, bottom, y => {
            using SpanOwner<Vector4> samples = SpanOwner<Vector4>.Allocate(Extent.Width);
            Flatten(y, samples.Span, new Flattening(response));
            (float most, double sum) = (0f, 0d);
            foreach (Vector4 signal in samples.Span) {
                Vector3 color = response.Light(signal.AsVector3());
                float level = float.MaxNumber(0f, float.MaxNumber(color.X, float.MaxNumber(color.Y, color.Z)));
                (most, sum) = (float.Max(most, level), sum + level);
            }

            rows[y - top] = (most, sum);
        });
        return rows.Aggregate((Most: 0f, Sum: 0d), static (held, row) => (float.Max(held.Most, row.Most), held.Sum + row.Sum));
    }

    internal void Samples(int y, Span<float> samples, AlphaConvention? alpha = null) {
        if (samples.Length == 4 * Extent.Width) {
            Scanline(y, MemoryMarshal.Cast<float, Vector4>(samples), alpha ?? AlphaConvention.Straight);
            return;
        }

        using SpanOwner<Vector4> storage = SpanOwner<Vector4>.Allocate(Extent.Width);
        int channels = samples.Length / Extent.Width;
        if (channels is 2) _ = Scanline(y, storage.Span, alpha ?? AlphaConvention.Straight);
        else Flatten(y, storage.Span, new Flattening(Response));
        Span2D<float> row = samples.AsSpan2D(Extent.Width, channels);
        if (channels is 3) {
            MemoryMarshal.Cast<Vector4, float>(storage.Span).AsSpan2D(Extent.Width, 4)[.., ..3].CopyTo(row);
            return;
        }

        Vector3 weights = Content is PixelContent.Colors colored ? colored.Stated.IfNone(ColorEncoding.Srgb).Gamut.Luminance : Vector3.UnitX;
        for (int x = 0; x < Extent.Width; x++) {
            row[x, 0] = Vector3.Dot(storage.Span[x].AsVector3(), weights);
            if (channels is 2) row[x, 1] = storage.Span[x].W;
        }
    }

    private void Flatten(int y, Span<Vector4> line, Flattening flattening) {
        Scanline(y, line, AlphaConvention.Straight);
        Span<Vector4> colors = Content is PixelContent.Values ? [] : line;
        colors.Into(colors, flattening);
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
}

public closed record PixelSource {
    public sealed record Frame(PixelFrame Data) : PixelSource;
    public sealed record Held(IGpuResource Resource, PixelContent Content) : PixelSource;
    public sealed record Deferred(UInt128 Key, PixelContent Content, IO<PixelReader> Opened) : PixelSource;
}

public sealed record LevelRange(
    [property: Range(float.MinValue, float.MaxValue)] Option<float> Lower,
    [property: Range(float.MinValue, float.MaxValue)] Option<float> Upper) {
    public float Low => Lower.IfNone(float.NegativeInfinity);
    public float High => Upper.IfNone(float.PositiveInfinity);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ShortSideLengths {
    extension(Option<ShortSideLength> length) {
        public float Share => length.Map(static held => (float)held).IfNone(0f);

        public double Pixels(PixelExtent extent) => length.Map(held => held.Pixels(extent)).IfNone(0d);
    }
}
