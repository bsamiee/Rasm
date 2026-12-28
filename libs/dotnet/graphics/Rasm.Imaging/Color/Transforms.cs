using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Enumerables;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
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
         halfDomain ? unit : Luts.Checked(rows.Span, domainMinimum, domainMaximum))
            .Apply((_, _) => new Lut1D(rows.ToArray(), domainMinimum, domainMaximum, halfDomain)).As();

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
        return CurveInversion.Monotonic(entries, channel).Map(Func<float, float> (run) => {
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
}

public sealed record CurveInversion {
    private CurveInversion(Seq<(bool Rising, int Start, int End)> channels) => Channels = channels;

    public Seq<(bool Rising, int Start, int End)> Channels { get; }

    internal static Fin<CurveInversion> Of(Lut1D table)
        => Seq(0, 1, 2).Traverse(channel => Monotonic(table.Channel(channel).ToArray(), channel)).As().Map(static channels => new CurveInversion(channels));

    internal static Fin<(bool Rising, int Start, int End)> Monotonic(ReadOnlySpan<float> entries, int channel) {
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
}

[SmartEnum<string>]
public sealed partial class ExponentStyle {
    public static readonly ExponentStyle BasicFwd = new("basicFwd", monCurve: false, mirror: false, passThru: false, forward: true);
    public static readonly ExponentStyle BasicRev = new("basicRev", monCurve: false, mirror: false, passThru: false, forward: false);
    public static readonly ExponentStyle BasicMirrorFwd = new("basicMirrorFwd", monCurve: false, mirror: true, passThru: false, forward: true);
    public static readonly ExponentStyle BasicMirrorRev = new("basicMirrorRev", monCurve: false, mirror: true, passThru: false, forward: false);
    public static readonly ExponentStyle BasicPassThruFwd = new("basicPassThruFwd", monCurve: false, mirror: false, passThru: true, forward: true);
    public static readonly ExponentStyle BasicPassThruRev = new("basicPassThruRev", monCurve: false, mirror: false, passThru: true, forward: false);
    public static readonly ExponentStyle MonCurveFwd = new("monCurveFwd", monCurve: true, mirror: false, passThru: false, forward: true);
    public static readonly ExponentStyle MonCurveRev = new("monCurveRev", monCurve: true, mirror: false, passThru: false, forward: false);
    public static readonly ExponentStyle MonCurveMirrorFwd = new("monCurveMirrorFwd", monCurve: true, mirror: true, passThru: false, forward: true);
    public static readonly ExponentStyle MonCurveMirrorRev = new("monCurveMirrorRev", monCurve: true, mirror: true, passThru: false, forward: false);

    public bool MonCurve { get; }
    public bool Mirror { get; }
    public bool PassThru { get; }
    public bool Forward { get; }

    internal ExponentStyle Inverse
        => Map(
            basicFwd: BasicRev, basicRev: BasicFwd, basicMirrorFwd: BasicMirrorRev, basicMirrorRev: BasicMirrorFwd,
            basicPassThruFwd: BasicPassThruRev, basicPassThruRev: BasicPassThruFwd,
            monCurveFwd: MonCurveRev, monCurveRev: MonCurveFwd, monCurveMirrorFwd: MonCurveMirrorRev, monCurveMirrorRev: MonCurveMirrorFwd);

    internal static (Vector3 Knee, Vector3 Slope) Joint(Vector3 power, Vector3 offset) {
        Vector3 knee = offset / (power - Vector3.One);
        return (knee, Vector3.Exp(power * Vector3.Log(knee * power / (Vector3.One + offset))) / knee);
    }
}

[SmartEnum<string>]
public sealed partial class CdlStyle {
    public static readonly CdlStyle Fwd = new("Fwd", "v1.2_Fwd", forward: true, clamps: true);
    public static readonly CdlStyle FwdNoClamp = new("FwdNoClamp", "noClampFwd", forward: true, clamps: false);
    public static readonly CdlStyle Rev = new("Rev", "v1.2_Rev", forward: false, clamps: true);
    public static readonly CdlStyle RevNoClamp = new("RevNoClamp", "noClampRev", forward: false, clamps: false);

    public static Vector3 Luma { get; } = new((float)YbrConfiguration.Rec709.Kr, (float)YbrConfiguration.Rec709.Kg, (float)YbrConfiguration.Rec709.Kb);

    internal string Clf2Name { get; }
    public bool Forward { get; }
    public bool Clamps { get; }

    internal CdlStyle Inverse => Map(fwd: Rev, fwdNoClamp: RevNoClamp, rev: Fwd, revNoClamp: FwdNoClamp);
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

public closed record WhiteLevel {
    public sealed record Fixed(float Value) : WhiteLevel;

    public sealed record Measured(FrameStatistic Statistic, Gamut Working) : WhiteLevel;

    public Seq<FrameStatistic> Statistics => this switch { Fixed => [], Measured level => [level.Statistic] };
}

public closed record ColorTransform {
    public sealed record Cube(Lut3D Lattice, LutInterpolation Interpolation) : ColorTransform {
        public float KeptTone { get; init; }
        public float KeptColor { get; init; }
        public bool Extended { get; init; }
    }

    public sealed record ChannelCurve(Lut1D Table, bool HueAdjust = false) : ColorTransform {
        public Lut1D Table { get; } = Table;
        public Option<CurveInversion> Inversion { get; internal init; }
    }

    public sealed record Affine(Matrix4x4 Matrix) : ColorTransform {
        internal static Fin<Matrix4x4> Inverted(Matrix4x4 matrix)
            => Matrix4x4.Invert(matrix, out Matrix4x4 inverse) && TensorPrimitives.IsFiniteAll(MemoryMarshal.Cast<Matrix4x4, float>(new ReadOnlySpan<Matrix4x4>(in inverse)))
                ? inverse
                : Fault.Of(ImagingReason.NoInverse, matrix);
    }

    public sealed record Range(Option<(float In, float Out)> Minimum, Option<(float In, float Out)> Maximum, bool Clamps = true) : ColorTransform;

    public sealed record Log(LogCurve Curve, bool Inverted = false) : ColorTransform;

    public sealed record Exponent(ExponentStyle Style, Vector3 Power, Vector3 Offset) : ColorTransform;

    public sealed record Cdl(CdlStyle Style, Vector3 Slope, Vector3 Offset, Vector3 Power, float Saturation) : ColorTransform;

    public sealed record Transfer(Color.Transfer Function, bool Inverted = false) : ColorTransform {
        public Gamut Working { get; init; } = Gamut.Rec2020;
    }

    public sealed record GamutCompression(Color.GamutCompression Compression, bool Inverted = false) : ColorTransform;

    public sealed record GamutCheck : ColorTransform;

    public sealed record Primary(PrimaryCorrection Correction, Gamut Working) : ColorTransform;

    public sealed record Tone(GradingStyle Style, Seq<ToneZone> Zones) : ColorTransform;

    public sealed record RgbCurve(GradingStyle Style, CurveKnots Red, CurveKnots Green, CurveKnots Blue, CurveKnots Master, float PreserveHue) : ColorTransform;

    public sealed record HueCurve(GradingStyle Style, Gamut Working, HashMap<HueCurveKind, CurveKnots> Curves) : ColorTransform;

    public sealed record HueRange(Grade.HueRange Qualifier, GradingStyle Style, Gamut Working, float Shift, float Saturation, float Gain, bool Isolated) : ColorTransform {
        [Description("Light the range is mixed toward, with its share as the last component")] public Vector4 Tint { get; init; }
        [Description("Dye added to the color's own, 1 for twice as much and -1 for none")] public float Density { get; init; }
        [Description("Turns the hue and scales the chroma in Oklab, where a hue stays itself as chroma rises")] public bool Perceived { get; init; }
    }

    [Description("Oklab colors carried from one place to another, each with its reach in lightness, in chroma and across hue. A color carried to itself holds")]
    public sealed record Moves(Seq<(Vector3 From, Vector3 To, Vector3 Reach)> Colors, float Share = 1f) : ColorTransform;

    [Description("Conversion between primaries that shrinks chroma at constant Oklab hue, from the edge of the source to the edge of the target")]
    public sealed record GamutFit(Gamut Source, Gamut Target, float Onset = 0.8f, float Peak = 1f, bool Inverted = false) : ColorTransform;

    public sealed record HueWeight(Grade.HueRange Qualifier, GradingStyle Style, Gamut Working) : ColorTransform;

    public sealed record SelectiveColor(InkFamilies Inks, Vector3 Response, float Monochrome, Gamut Working) : ColorTransform;

    public sealed record Wheels(GradingWheels Controls, Gamut Working) : ColorTransform;

    public sealed record Ramp(RampTable Colors, Gamut Working, ColorTransform TableEncoding) : ColorTransform {
        [Description("Lightness, the cube root of luminance, at the first and last color")] public LevelRange Lightness { get; init; } = new(0f, 1f);
    }

    public sealed record ToneCurve(ToneCurveShape Shape, float PreserveHue, bool Inverted = false) : ColorTransform;

    public sealed record Aces(AcesRendering Rendering, bool Inverted = false) : ColorTransform;

    public sealed record AcesFitted(bool Inverted = false) : ColorTransform;

    public sealed record Eetf(Luminance Source, Luminance Peak, float Black, float KneeOffset, Color.Transfer.Pq Signal) : ColorTransform;

    public sealed record NegativeDesaturation : ColorTransform;

    public sealed record PbrNeutral(bool Inverted = false) : ColorTransform;

    public sealed record Photoreceptor(float Intensity, Option<float> Contrast, float Light, float Chromatic, Gamut Working) : ColorTransform;

    public sealed record Film(PixelPass Table) : ColorTransform;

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
            Cube or ChannelCurve or Affine or Range or Log or Exponent or Cdl or Transfer or GamutCompression or GamutCheck or Primary or Tone
                or RgbCurve or HueCurve or HueRange or HueWeight or Moves or GamutFit or SelectiveColor or Wheels or Ramp or Aces or AcesFitted or Eetf or NegativeDesaturation or PbrNeutral or Film => [],
        };

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    private static bool Nonzero(Vector3 factors) => Vector3.None(factors, 0f) && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(factors));

    public Fin<ColorTransform> Inverse()
        => this switch {
            ChannelCurve curve => (curve.Inversion.IsSome, curve.Table.HalfDomain) switch {
                (true, _) => curve with { Inversion = None },
                (false, true) => curve.Table.Reversed().Map(ColorTransform (table) => new ChannelCurve(table, curve.HueAdjust)),
                (false, false) => CurveInversion.Of(curve.Table).Map(ColorTransform (inversion) => curve with { Inversion = inversion }),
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
                || (exponent.Style.MonCurve && Vector3.Any(exponent.Power, 1f)) => Fault.Of(ImagingReason.NoInverse, exponent),
            Exponent exponent => exponent with { Style = exponent.Style.Inverse },
            Cdl cdl when !Nonzero(cdl.Slope) || !Nonzero(cdl.Power) || !Vector3.AllWhereAllBitsSet(Vector3.IsFinite(cdl.Offset))
                || cdl.Saturation is 0f || !float.IsFinite(cdl.Saturation) => Fault.Of(ImagingReason.NoInverse, cdl),
            Cdl cdl => cdl with { Style = cdl.Style.Inverse },
            Transfer transfer => transfer with { Inverted = !transfer.Inverted },
            GamutCompression compression => compression with { Inverted = !compression.Inverted },
            GamutFit fit => fit with { Inverted = !fit.Inverted },
            Aces aces => aces with { Inverted = !aces.Inverted },
            AcesFitted fitted => fitted with { Inverted = !fitted.Inverted },
            PbrNeutral neutral => neutral with { Inverted = !neutral.Inverted },
            ToneCurve { Shape: not ToneCurveShape.Drago and not ToneCurveShape.Segmented } curve when curve.PreserveHue is 0f => curve with { Inverted = !curve.Inverted },
            Sequence sequence => sequence.Steps.Rev().Traverse(static step => step.Inverse()).As().Map(Of),
            Cube or GamutCheck or Primary or Tone or RgbCurve or HueCurve or HueRange or HueWeight or Moves or SelectiveColor or Wheels or Ramp or ToneCurve or Eetf or NegativeDesaturation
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

public sealed record LutSpace(ColorEncoding Encoding, ColorTransform Into, ColorTransform Back) {
    private static readonly LogCurve s_allocation = LogCurve.Allocation(float.Log2(Metering.MiddleGray) - 10f, float.Log2(Metering.MiddleGray) + 15f, 0f);

    public static LutSpace Filmic { get; } = Of(Gamut.StandardRgb, s_allocation);

    public static LutSpace AgXLog { get; } = Of(Gamut.StandardRgb, LogCurve.Of(
        s_allocation.Base, s_allocation.LogSideSlope, s_allocation.LogSideOffset, s_allocation.LinSideSlope, s_allocation.LinSideOffset,
        Vector3.Exp(-float.Log(2f) * s_allocation.LogSideOffset / s_allocation.LogSideSlope)));

    private static readonly ColorTransform s_formed = ColorTransform.Of([
        new ColorTransform.Affine(Gamut.EGamut.MatrixTo(Gamut.Rec2020) * Gamut.Rec2020
            .Inset(new(0.32965205f, 0.28051336f, 0.12475368f), Vector3.DegreesToRadians(new(2.13976149f, -1.22827335f, -3.05174246f))).ThrowIfFail().MatrixTo(Gamut.Rec2020)),
        Filmic.Into]);
    private static readonly ColorTransform s_unformed = s_formed.Inverse().ThrowIfFail();

    public static LutSpace Of(ColorEncoding signal) => new(signal, ColorTransform.Of([]), ColorTransform.Of([]));

    public static LutSpace Of(Gamut gamut, LogCurve allocation) => new(ColorEncoding.Linear(gamut), new ColorTransform.Log(allocation), new ColorTransform.Log(allocation, Inverted: true));

    public static LutSpace Rational(Gamut gamut) {
        LogCurve forward = new(2f, Vector3.One, Vector3.Zero, Vector3.One, Vector3.One);
        LogCurve reverse = new(2f, -Vector3.One, Vector3.Zero, -Vector3.One, Vector3.One);
        return new(
            ColorEncoding.Linear(gamut),
            ColorTransform.Of([new ColorTransform.Log(forward), new ColorTransform.Log(reverse, Inverted: true)]),
            ColorTransform.Of([
                new ColorTransform.Log(reverse),
                new ColorTransform.Log(forward, Inverted: true),
                new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue))),
            ]));
    }

    public static LutSpace AgX(Lut3D compensation)
        => new(
            ColorEncoding.Linear(Gamut.EGamut),
            ColorTransform.Of([Filmic.Into, new ColorTransform.Cube(compensation, LutInterpolation.Tetrahedral), Filmic.Back, s_formed]),
            s_unformed);

    public ColorTransform Around(ColorEncoding working, ColorTransform step) => ColorTransform.Of([working.To(Encoding), Into, step, Back, Encoding.To(working)]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Luts {
    extension(Lut3D) {
        public static Fin<Lut3D> From(int size, ReadOnlyMemory<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
            => Checked(samples.Span, domainMinimum, domainMaximum)
                .Bind(_ => Try.lift(() => size is 1
                        ? new Lut3D(2, [.. Enumerable.Repeat(samples.ToArray(), 8).SelectMany(static entry => entry)], domainMinimum, domainMaximum)
                        : new Lut3D(size, samples.Span, domainMinimum, domainMaximum)).Run()
                    .MapFail(cause => Fault.Of(ImagingReason.Refused, size, inner: cause)));
    }

    internal static Fin<Unit> Checked(ReadOnlySpan<float> samples, Vector3 domainMinimum, Vector3 domainMaximum)
        => (Fault.Unless(TensorPrimitives.IsFiniteAll(samples), ImagingReason.Range, samples.Length),
         Fault.Unless(Vector3.AllWhereAllBitsSet(Vector3.LessThan(domainMinimum, domainMaximum) & Vector3.IsFinite(domainMaximum - domainMinimum)),
             ImagingReason.Degenerate, (domainMinimum, domainMaximum)))
            .Apply(static (_, _) => unit).As();
}
