using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Enumerables;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class Lut1D {
    private readonly struct AtLeast(float target) : IComparable<float> {
        public int CompareTo(float other) => target <= other ? -1 : 1;
    }

    private readonly float[] _data;

    private Lut1D(float[] rows, Vector3 domainMinimum, Vector3 domainMaximum, bool halfDomain) => (_data, DomainMinimum, DomainMaximum, HalfDomain) = (rows, domainMinimum, domainMaximum, halfDomain);

    public int Length => _data.Length / 3;
    public ReadOnlySpan<float> Data => _data;
    public Vector3 DomainMinimum { get; }
    public Vector3 DomainMaximum { get; }
    public bool HalfDomain { get; }

    public static Fin<Lut1D> From(ReadOnlyMemory<float> rows, Vector3 domainMinimum, Vector3 domainMaximum, bool halfDomain = false)
        => (Fault.Unless(rows.Length % 3 is 0 && (halfDomain, rows.Length) is (true, 3 * (ushort.MaxValue + 1)) or (false, >= 6), ImagingReason.Miscounted, rows.Length),
         halfDomain ? unit : Checked(rows.Span, domainMinimum, domainMaximum))
            .Apply((_, _) => new Lut1D(rows.ToArray(), domainMinimum, domainMaximum, halfDomain)).As();

    internal static Fin<Unit> Checked(ReadOnlySpan<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => (Fault.Unless(TensorPrimitives.IsFiniteAll(samples), ImagingReason.Range, samples.Length),
         Fault.Unless(Vector3.AllWhereAllBitsSet(Vector3.LessThan(domainMinimum, domainMaximum) & Vector3.IsFinite(domainMaximum - domainMinimum)),
             ImagingReason.Degenerate, (domainMinimum, domainMaximum)))
            .Apply(static (_, _) => unit).As();

    internal ReadOnlyRefEnumerable<float> Channel(int channel) => new ReadOnlySpan2D<float>(_data, Length, 3).GetColumn(channel);

    private static readonly int[] s_ascending = [
        .. Enumerable.Range(0, BitConverter.HalfToUInt16Bits(Half.PositiveInfinity)).Select(static step => BitConverter.HalfToUInt16Bits(Half.MinValue) - step),
        .. Enumerable.Range(0, BitConverter.HalfToUInt16Bits(Half.PositiveInfinity)),
    ];
    private static readonly float[] s_halves = [
        .. Enumerable.Range(0, ushort.MaxValue + 1)
            .Select(static code => (float)BitConverter.UInt16BitsToHalf((ushort)code))
            .Select(static half => float.IsNaN(half) ? 0f : float.Clamp(half, (float)Half.MinValue, (float)Half.MaxValue)),
    ];

    internal Fin<Lut1D> Reversed()
        => Seq(0, 1, 2).Traverse(Solved).As().Map(solved => new Lut1D(
            [.. Enumerable.Range(0, _data.Length).Select(at => solved[at % 3](s_halves[at / 3]))], DomainMinimum, DomainMaximum, halfDomain: true));

    private Fin<Func<float, float>> Solved(int channel) {
        float[] entries = [.. s_ascending.Select(code => float.Clamp(_data[3 * code + channel], float.MinValue, float.MaxValue))];
        return Monotonic(entries, channel).Map(Func<float, float> (run) => {
            float sign = run.Rising ? 1f : -1f;
            Memory<float> samples = entries.AsMemory(run.Start, run.End - run.Start + 1);
            TensorPrimitives.Multiply(samples.Span, sign, samples.Span);
            return value => {
                ReadOnlySpan<float> held = samples.Span;
                float target = float.Clamp(sign * value, held[0], held[^1]);
                return ~held.BinarySearch(new AtLeast(target)) switch {
                    0 => s_halves[s_ascending[run.Start]],
                    var above => float.Lerp(
                        s_halves[s_ascending[run.Start + above - 1]], s_halves[s_ascending[run.Start + above]], (target - held[above - 1]) / (held[above] - held[above - 1])),
                };
            };
        });
    }

    internal Fin<Seq<(bool Rising, int Start, int End)>> Runs() => Seq(0, 1, 2).Traverse(channel => Monotonic(Channel(channel).ToArray(), channel)).As();

    private static Fin<(bool Rising, int Start, int End)> Monotonic(ReadOnlySpan<float> entries, int channel) {
        ReadOnlyTensorSpan<float> preceding = new(entries[..^1]);
        ReadOnlyTensorSpan<float> following = new(entries[1..]);
        bool rising = Tensor.LessThanOrEqualAll(in preceding, in following);
        return rising != Tensor.GreaterThanOrEqualAll(in preceding, in following)
            ? (rising, entries.IndexOfAnyExcept(entries[0]) - 1, entries.LastIndexOfAnyExcept(entries[^1]) + 1)
            : Fault.Of(ImagingReason.NoInverse, (entries[0], entries[^1]), channel);
    }
}

public sealed record LogCurve(
    float Base, Vector3 LogSideSlope, Vector3 LogSideOffset, Vector3 LinSideSlope, Vector3 LinSideOffset,
    Option<(Vector3 LinSideBreak, Vector3 LinearSlope)> Camera = default) {
    public static LogCurve Allocation(float minimum, float maximum, float offset) => new(2f, new(1f / (maximum - minimum)), new(-minimum / (maximum - minimum)), Vector3.One, new(offset));

    public static LogCurve Of(
        float logBase, Vector3 logSideSlope, Vector3 logSideOffset, Vector3 linSideSlope, Vector3 linSideOffset, Vector3 linSideBreak, Option<Vector3> linearSlope = default)
        => new(logBase, logSideSlope, logSideOffset, linSideSlope, linSideOffset,
            Some((linSideBreak, linearSlope.IfNone(() => logSideSlope * linSideSlope / ((linSideSlope * linSideBreak + linSideOffset) * float.Log(logBase))))));

    internal static LogCurve Default { get; } = Of(default(Log_curve_parameters));

    internal static LogCurve Of(Log_curve_parameters stated)
        => new(2f, stated.log2_slope, stated.log_side_offset, stated.linear_side_slope, stated.linear_side_offset,
            stated.has_camera is 0u ? None : Some((stated.linear_side_break, stated.linear_slope)));

    public Log_curve_parameters Parameters()
        => Camera.Fold(new Log_curve_parameters {
            log2_slope = LogSideSlope / float.Log2(Base), log_side_offset = LogSideOffset, linear_side_slope = LinSideSlope, linear_side_offset = LinSideOffset,
        }, static (parameters, camera) => parameters with { has_camera = 1u, linear_side_break = camera.LinSideBreak, linear_slope = camera.LinearSlope });
}

[SmartEnum<string>]
public sealed partial class ExponentStyle {
    public static readonly ExponentStyle Basic = new("basic", hasToe: false, mirror: false, passThru: false);
    public static readonly ExponentStyle BasicMirror = new("basicMirror", hasToe: false, mirror: true, passThru: false);
    public static readonly ExponentStyle BasicPassThru = new("basicPassThru", hasToe: false, mirror: false, passThru: true);
    public static readonly ExponentStyle MonCurve = new("monCurve", hasToe: true, mirror: false, passThru: false);
    public static readonly ExponentStyle MonCurveMirror = new("monCurveMirror", hasToe: true, mirror: true, passThru: false);

    public bool HasToe { get; }
    public bool Mirror { get; }
    public bool PassThru { get; }

    internal static (Vector3 Knee, Vector3 Slope) Joint(Vector3 power, Vector3 offset) {
        Vector3 knee = offset / (power - Vector3.One);
        return (knee, Vector3.Exp(power * Vector3.Log(knee * power / (Vector3.One + offset))) / knee);
    }
}

[SmartEnum<string>]
public sealed partial class FixedFunctionStyle {
    public static readonly FixedFunctionStyle AcesFitted = new(nameof(AcesFitted), hasInverse: true);
    public static readonly FixedFunctionStyle PbrNeutral = new(nameof(PbrNeutral), hasInverse: true);
    public static readonly FixedFunctionStyle GamutCheck = new(nameof(GamutCheck), hasInverse: false);
    public static readonly FixedFunctionStyle NegativeDesaturation = new(nameof(NegativeDesaturation), hasInverse: false);

    public bool HasInverse { get; }
}

[SmartEnum]
public sealed partial class FrameStatistic {
    public const float Floor = 1e-5f;

    public static readonly FrameStatistic White = new(quantile: Some(0.99995f), logarithmic: false, perChannel: false);
    public static readonly FrameStatistic Maximum = new(quantile: Some(1f), logarithmic: false, perChannel: false);
    public static readonly FrameStatistic LogMean = new(quantile: None, logarithmic: true, perChannel: false);
    public static readonly FrameStatistic LogMaximum = new(quantile: Some(1f), logarithmic: true, perChannel: false);
    public static readonly FrameStatistic LogMinimum = new(quantile: Some(0f), logarithmic: true, perChannel: false);
    public static readonly FrameStatistic MeanColor = new(quantile: None, logarithmic: false, perChannel: true);

    public Option<float> Quantile { get; }
    public bool Logarithmic { get; }
    public bool PerChannel { get; }
}

public readonly union WhiteLevel(float, FrameStatistic) {
    internal Seq<FrameStatistic> Statistics => this switch { float => [], FrameStatistic statistic => [statistic] };
}

public closed record ColorTransform {
    public sealed record Cube(Lut3D Lattice, LutInterpolation Interpolation = LutInterpolation.Tetrahedral) : ColorTransform {
        public float KeptTone { get; init; }
        public float KeptColor { get; init; }
        public bool Extended { get; init; }

        [Description("Colors at every node, red first")]
        public static Fin<Cube> From(
            int size, ReadOnlyMemory<float> samples, Vector3 domainMinimum, Vector3 domainMaximum, LutInterpolation interpolation = LutInterpolation.Tetrahedral)
            => Lut1D.Checked(samples.Span, domainMinimum, domainMaximum)
                .Bind(_ => Try.lift(() => size is 1
                        ? new Lut3D(2, [.. Enumerable.Repeat(samples.ToArray(), 8).SelectMany(static entry => entry)], domainMinimum, domainMaximum)
                        : new Lut3D(size, samples.Span, domainMinimum, domainMaximum)).Run()
                    .MapFail(cause => Fault.Of(ImagingReason.Refused, size, inner: cause)))
                .Map(lattice => new Cube(lattice, interpolation));
    }

    public sealed record ChannelCurve(Lut1D Table, bool HueAdjust = false) : ColorTransform {
        public Lut1D Table { get; } = Table;
        [Description("Entries each channel runs between without a flat end, and whether it rises, for a curve read backward")]
        public Option<Seq<(bool Rising, int Start, int End)>> Inversion { get; internal init; }
    }

    public sealed record Affine(Matrix4x4 Matrix) : ColorTransform {
        internal static Fin<Matrix4x4> Inverted(Matrix4x4 matrix)
            => Matrix4x4.Invert(matrix, out Matrix4x4 inverse) && TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in inverse)))
                ? inverse
                : Fault.Of(ImagingReason.NoInverse, matrix);
    }

    public sealed record Range(Option<(float In, float Out)> Minimum, Option<(float In, float Out)> Maximum, bool Clamps = true) : ColorTransform;

    public sealed record Log(LogCurve Curve, bool Inverted = false) : ColorTransform;

    public sealed record Exponent(ExponentStyle Style, Vector3 Power, Vector3 Offset = default, bool Inverted = false) : ColorTransform;

    public sealed record Cdl(Vector3 Slope, Vector3 Offset, Vector3 Power, float Saturation, bool Clamps = false, bool Inverted = false) : ColorTransform {
        public static Vector3 Luma { get; } = new((float)YbrConfiguration.Rec709.Kr, (float)YbrConfiguration.Rec709.Kg, (float)YbrConfiguration.Rec709.Kb);
    }

    public sealed record FixedFunction(FixedFunctionStyle Style) : ColorTransform {
        public bool Inverted { get; internal init; }
    }

    public sealed record Transfer(Color.Transfer Function, bool Inverted = false) : ColorTransform {
        public Gamut Working { get; init; } = Gamut.Rec2020;
    }

    public sealed record GamutCompression(Color.GamutCompression Compression, bool Inverted = false) : ColorTransform;

    public sealed record Primary(
        Vector3 Offset, float Anchor, Vector3 Scale, float Black, float White, Vector3 Power, float Saturation, float Vibrance, float ClampBlack, float ClampWhite, Gamut Working)
        : ColorTransform {
        [Description("Light added to black, which fades out toward 1")] public Vector3 Lift { get; init; }
        [Description("Share of the hue a power on each channel keeps")] public float PreserveHue { get; init; }
    }

    public sealed record Tone(GradingStyle Style, ToneZones Zones) : ColorTransform;

    [Description("Curves by their knots, each its place, its value and the slope there")]
    public sealed record RgbCurve(GradingStyle Style, Arr<Vector3> Red, Arr<Vector3> Green, Arr<Vector3> Blue, Arr<Vector3> Master, float PreserveHue) : ColorTransform;

    [Description("Curves by their knots, as those of the channels. One with a Period goes on past both ends")]
    public sealed record HueCurve(GradingStyle Style, Gamut Working, HashMap<HueCurveKind, Arr<Vector3>> Curves) : ColorTransform;

    [Description("Grades the colors of a range")]
    public sealed record HueRange(Color.Grading.HueRange Qualifier, GradingStyle Style, Gamut Working) : ColorTransform {
        [Description("Turns the hue moves")] public float Shift { get; init; }
        public float Saturation { get; init; } = 1f;
        public float Gain { get; init; } = 1f;
        [Description("Shows every other color in gray, and no change of the range")] public bool Isolated { get; init; }
        [Description("Light the range is mixed toward, with its share as the last component")] public Vector4 Tint { get; init; }
        [Description("Dye added to the color's own, 1 for twice as much and -1 for none")] public float Density { get; init; }
        [Description("Turns the hue and scales the chroma in Oklab, where a hue stays itself as chroma rises")] public bool Perceived { get; init; }
    }

    [Description("Oklab colors carried from one place to another, each with its reach in lightness, in chroma and across hue. A color carried to itself holds")]
    public sealed record Moves(Seq<(Vector3 From, Vector3 To, Vector3 Reach)> Colors, float Share = 1f) : ColorTransform;

    [Description("Conversion between primaries that shrinks chroma at constant Oklab hue, from the edge of the source to the edge of the target")]
    public sealed record GamutFit(Gamut Source, Gamut Target, float Onset = 0.8f, float Peak = 1f, bool Inverted = false) : ColorTransform;

    public sealed record SelectiveColor(InkFamilies Inks, Vector3 Response, float Monochrome, Gamut Working) : ColorTransform;

    public sealed record Wheels(ColorWheels Grade, Gamut Working) : ColorTransform;

    public sealed record Night(NightSight Sight, Gamut Working) : ColorTransform;

    public sealed record Ramp(RampTable Colors, Gamut Working, ColorTransform TableEncoding) : ColorTransform {
        [Description("Lightness, the cube root of luminance, at the first and last color")] public LevelRange Lightness { get; init; } = new(0f, 1f);
    }

    public sealed record ToneCurve(ToneCurveShape Shape, float PreserveHue, Gamut Working, bool Inverted = false) : ColorTransform;

    [Description("ACES 2 output transform for a display's peak and the gamut it shows")]
    public sealed record Aces(Luminance Peak, Gamut LimitingGamut, bool Inverted = false) : ColorTransform;

    [Description("BT.2390 roll-off of light mastered to one peak and shown at another, over the luminance of a level of 1")]
    public sealed record Eetf(Luminance Source, Luminance Peak, Luminance White, float Black, float KneeOffset) : ColorTransform;

    public sealed record Photoreceptor(float Intensity, Option<float> Contrast, float Light, float Chromatic, Gamut Working) : ColorTransform;

    public sealed record Film(Picture Table) : ColorTransform;

    public sealed record Sequence : ColorTransform {
        internal Sequence(Seq<ColorTransform> steps) => Steps = steps;

        public override Seq<ColorTransform> Steps { get; }
    }

    public virtual Seq<ColorTransform> Steps => [this];
    public Seq<FrameStatistic> Statistics
        => this switch {
            ToneCurve curve => curve.Shape.Statistics,
            Photoreceptor receptor => [
                .. receptor.Contrast.IsNone ? Seq(FrameStatistic.LogMean, FrameStatistic.LogMaximum, FrameStatistic.LogMinimum) : [],
                .. receptor.Light is 1f ? [] : Seq(FrameStatistic.MeanColor),
            ],
            Sequence sequence => sequence.Steps.Bind(static step => step.Statistics).Distinct(),
            Cube or ChannelCurve or Affine or Range or Log or Exponent or Cdl or FixedFunction or Transfer or GamutCompression or Primary or Tone
                or RgbCurve or HueCurve or HueRange or Moves or GamutFit or SelectiveColor or Wheels or Night or Ramp or Aces or Eetf or Film => [],
        };

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    private static bool Nonzero(Vector3 factors) => Vector3.None(factors, 0f) && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(factors));

    public Fin<ColorTransform> Inverse()
        => this switch {
            ChannelCurve curve => (curve.Inversion.IsSome, curve.Table.HalfDomain) switch {
                (true, _) => curve with { Inversion = None },
                (false, true) => curve.Table.Reversed().Map(ColorTransform (table) => new ChannelCurve(table, curve.HueAdjust)),
                (false, false) => curve.Table.Runs().Map(ColorTransform (runs) => curve with { Inversion = runs }),
            },
            Affine affine => Affine.Inverted(affine.Matrix).Map(static ColorTransform (inverse) => new Affine(inverse)),
            Range range => Fault.Unless(
                range.Minimum.ForAll(static bound => float.IsFinite(bound.In) && float.IsFinite(bound.Out))
                && range.Maximum.ForAll(static bound => float.IsFinite(bound.In) && float.IsFinite(bound.Out))
                && range.Minimum.ForAll(bottom => range.Maximum.ForAll(top => bottom.In != top.In && bottom.Out != top.Out)),
                ImagingReason.NoInverse, (range.Minimum, range.Maximum))
                .Map(_ => (ColorTransform)new Range(
                    range.Minimum.Map(static bound => (bound.Out, bound.In)), range.Maximum.Map(static bound => (bound.Out, bound.In)), range.Clamps)),
            Log { Curve: var curve } when curve.Base is not (> 0f and < float.PositiveInfinity and not 1f)
                || !Nonzero(curve.LogSideSlope) || !Nonzero(curve.LinSideSlope)
                || !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(curve.LogSideOffset) & Vector3.IsFinite(curve.LinSideOffset))
                || curve.Camera.Exists(static toe => !Nonzero(toe.LinearSlope) || !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(toe.LinSideBreak)))
                => Fault.Of(ImagingReason.NoInverse, curve),
            Log log => log with { Inverted = !log.Inverted },
            Exponent exponent when !Nonzero(exponent.Power) || !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(exponent.Offset))
                || (exponent.Style.HasToe && Vector3.Any(exponent.Power, 1f)) => Fault.Of(ImagingReason.NoInverse, exponent),
            Exponent exponent => exponent with { Inverted = !exponent.Inverted },
            Cdl cdl when !Nonzero(cdl.Slope) || !Nonzero(cdl.Power) || !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(cdl.Offset))
                || cdl.Saturation is 0f || !float.IsFinite(cdl.Saturation) => Fault.Of(ImagingReason.NoInverse, cdl),
            Cdl cdl => cdl with { Inverted = !cdl.Inverted },
            FixedFunction { Style.HasInverse: true } function => function with { Inverted = !function.Inverted },
            Transfer transfer => transfer with { Inverted = !transfer.Inverted },
            GamutCompression compression => compression with { Inverted = !compression.Inverted },
            GamutFit fit => fit with { Inverted = !fit.Inverted },
            Aces aces => aces with { Inverted = !aces.Inverted },
            ToneCurve { Statistics.IsEmpty: true } curve => curve with { Inverted = !curve.Inverted },
            Sequence sequence => sequence.Steps.Rev().Traverse(static step => step.Inverse()).As().Map(Of),
            Cube or FixedFunction or Primary or Tone or RgbCurve or HueCurve or HueRange or Moves or SelectiveColor or Wheels or Night or Ramp or ToneCurve or Eetf
                or Photoreceptor or Film => Fault.Of(ImagingReason.NoInverse, this),
        };

    private static readonly Sequence s_identity = new([]);

    public static ColorTransform Of(Seq<ColorTransform> steps)
        => steps.Bind(static step => step.Steps) switch {
            [] => s_identity,
            [var step] => step,
            var flat => new Sequence(flat),
        };
}

public readonly record struct InkChange(Vector3 Ink = default, float Black = 0f);

public sealed record InkFamilies(Seq<(float Center, InkChange Change)> Hues) {
    public InkChange Whites { get; init; }
    public InkChange Neutrals { get; init; }
    public InkChange Blacks { get; init; }
    public float Reach { get; init; } = 3f;
}

public sealed record SignalLight(Vector4 Linear, ColorTransform Encoding);
