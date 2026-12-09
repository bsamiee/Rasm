using System.Numerics;
using System.Numerics.Tensors;
using System.Text;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Tone;
using TinyEXR;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class Lut1D {
    private readonly ReadOnlyMemory2D<float> _planes;
    private readonly float[] _data;

    private Lut1D(ReadOnlySpan<float> rows, Vector3 domainMinimum, Vector3 domainMaximum, bool halfDomain) {
        float[] planar = GC.AllocateUninitializedArray<float>(rows.Length);
        new ReadOnlyTensorSpan<float>(rows, [3, rows.Length / 3], [1, 3]).FlattenTo(planar);
        (_planes, _data, DomainMinimum, DomainMaximum, HalfDomain) = (new ReadOnlyMemory2D<float>(planar, 3, rows.Length / 3), rows.ToArray(), domainMinimum, domainMaximum, halfDomain);
    }

    public int Length => _planes.Width;
    public ReadOnlySpan<float> Data => _data;
    public Vector3 DomainMinimum { get; }
    public Vector3 DomainMaximum { get; }
    public bool HalfDomain { get; }

    public static Fin<Lut1D> From(ReadOnlyMemory<float> rows, Vector3 domainMinimum, Vector3 domainMaximum, bool halfDomain = false) =>
        (Fault.Unless(rows.Length % 3 is 0 && (halfDomain ? rows.Length == 3 * (ushort.MaxValue + 1) : rows.Length >= 6), ImagingReason.Miscounted, rows.Length),
         halfDomain ? unit : Luts.Checked(rows.Span, domainMinimum, domainMaximum))
            .Apply((_, _) => new Lut1D(rows.Span, domainMinimum, domainMaximum, halfDomain)).As();

    public ReadOnlySpan<float> Channel(int channel) => _planes.Span.GetRowSpan(channel);
}

public sealed record MonotonicSpan(bool Rising, int Start, int End);

public sealed record CurveInversion {
    private CurveInversion(Seq<MonotonicSpan> channels) => Channels = channels;

    public Seq<MonotonicSpan> Channels { get; }

    public static Fin<CurveInversion> Of(Lut1D table) =>
        Fault.Unless(!table.HalfDomain, ImagingReason.Unsupported, nameof(table.HalfDomain))
            .Bind(_ => Seq(0, 1, 2).Traverse(channel => Monotonic(table.Channel(channel), channel)).As())
            .Map(static channels => new CurveInversion(channels));

    private static Fin<MonotonicSpan> Monotonic(ReadOnlySpan<float> entries, int channel) {
        ReadOnlyTensorSpan<float> preceding = new(entries[..^1]);
        ReadOnlyTensorSpan<float> following = new(entries[1..]);
        bool rising = Tensor.LessThanOrEqualAll(in preceding, in following);
        return rising != Tensor.GreaterThanOrEqualAll(in preceding, in following)
            ? new MonotonicSpan(rising, entries.IndexOfAnyExcept(entries[0]) - 1, entries.LastIndexOfAnyExcept(entries[^1]) + 1)
            : Fault.Of(ImagingReason.NoInverse, (entries[0], entries[^1]), channel);
    }
}

public sealed record LogCurve(float Base, Vector3 LogSideSlope, Vector3 LogSideOffset, Vector3 LinSideSlope, Vector3 LinSideOffset, Option<(Vector3 LinSideBreak, Vector3 LinearSlope)> Camera = default) {
    public static LogCurve Allocation(float minimum, float maximum, float offset) =>
        new(2f, new(1f / (maximum - minimum)), new(-minimum / (maximum - minimum)), Vector3.One, new(offset));

    public static LogCurve Of(float logBase, Vector3 logSideSlope, Vector3 logSideOffset, Vector3 linSideSlope, Vector3 linSideOffset, Vector3 linSideBreak, Option<Vector3> linearSlope = default) =>
        new(logBase, logSideSlope, logSideOffset, linSideSlope, linSideOffset,
            Some((linSideBreak, linearSlope.IfNone(() => logSideSlope * linSideSlope / (((linSideSlope * linSideBreak) + linSideOffset) * float.Log(logBase))))));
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

    internal ExponentStyle Inverse => Items.First(item => (item.MonCurve, item.Mirror, item.PassThru, item.Forward) == (MonCurve, Mirror, PassThru, !Forward));

    public static (Vector3 Knee, Vector3 Slope) Joint(Vector3 power, Vector3 offset) =>
        (offset / (power - Vector3.One)) switch { var knee => (knee, Vector3.Exp(power * Vector3.Log(knee * power / (Vector3.One + offset))) / knee) };
}

[SmartEnum<string>]
public sealed partial class CdlStyle {
    public static readonly CdlStyle Fwd = new("Fwd", "v1.2_Fwd", forward: true, clamps: true);
    public static readonly CdlStyle FwdNoClamp = new("FwdNoClamp", "noClampFwd", forward: true, clamps: false);
    public static readonly CdlStyle Rev = new("Rev", "v1.2_Rev", forward: false, clamps: true);
    public static readonly CdlStyle RevNoClamp = new("RevNoClamp", "noClampRev", forward: false, clamps: false);

    public static Vector3 Luma { get; } = new((float)YbrConfiguration.Rec709.Kr, (float)YbrConfiguration.Rec709.Kg, (float)YbrConfiguration.Rec709.Kb);

    public string Clf2Name { get; }
    public bool Forward { get; }
    public bool Clamps { get; }

    internal CdlStyle Inverse => Items.First(item => (item.Forward, item.Clamps) == (!Forward, Clamps));
}

[SmartEnum]
public sealed partial class FrameStatistic {
    public const float Floor = 1e-5f;

    public static readonly FrameStatistic White = new(quantile: Some(0.99995f), logarithmic: false, perChannel: false);
    public static readonly FrameStatistic LogMean = new(quantile: None, logarithmic: true, perChannel: false);
    public static readonly FrameStatistic LogMaximum = new(quantile: Some(1f), logarithmic: true, perChannel: false);
    public static readonly FrameStatistic LogMinimum = new(quantile: Some(0f), logarithmic: true, perChannel: false);
    public static readonly FrameStatistic MeanColor = new(quantile: None, logarithmic: false, perChannel: true);

    public Option<float> Quantile { get; }
    public bool Logarithmic { get; }
    public bool PerChannel { get; }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record WhiteLevel {
    public virtual Seq<FrameStatistic> Statistics => [];

    public sealed record Fixed(float Value) : WhiteLevel;

    public sealed record Measured(FrameStatistic Statistic, Gamut Working) : WhiteLevel {
        public override Seq<FrameStatistic> Statistics => [Statistic];
    }
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record ColorTransform {
    public virtual Seq<ColorTransform> Steps => [this];
    public virtual Seq<FrameStatistic> Statistics => [];

    protected virtual bool PrintMembers(StringBuilder builder) => false;

    public virtual Fin<ColorTransform> Inverse() => Fault.Of(ImagingReason.NoInverse, this);

    public static ColorTransform Of(Seq<ColorTransform> steps) => steps.Bind(static step => step.Steps) switch {
        [var step] => step,
        var flat => new Sequence(flat),
    };

    public sealed record Cube(Lut3D Lattice, LutInterpolation Interpolation) : ColorTransform;

    public sealed record ChannelCurve(Lut1D Table, bool HueAdjust = false) : ColorTransform {
        public Lut1D Table { get; } = Table;
        public Option<CurveInversion> Inversion { get; private init; }

        public override Fin<ColorTransform> Inverse() =>
            Inversion.IsSome
                ? this with { Inversion = None }
                : CurveInversion.Of(Table).Map(inversion => (ColorTransform)(this with { Inversion = inversion }));
    }

    public sealed record Affine(Matrix4x4 Matrix) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => Matrix4x4.Invert(Matrix, out Matrix4x4 inverse) ? new Affine(inverse) : Fault.Of(ImagingReason.NoInverse, Matrix);
    }

    public sealed record Range(Option<(float In, float Out)> Minimum, Option<(float In, float Out)> Maximum, bool Clamps = true) : ColorTransform {
        public override Fin<ColorTransform> Inverse() =>
            Fault.Unless((from bottom in Minimum from top in Maximum select bottom.Out != top.Out).ForAll(identity), ImagingReason.NoInverse, (Minimum, Maximum))
                .Map(_ => (ColorTransform)new Range(Minimum.Map(static bound => (bound.Out, bound.In)), Maximum.Map(static bound => (bound.Out, bound.In)), Clamps));
    }

    public sealed record Log(LogCurve Curve, bool Inverted = false) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => this with { Inverted = !Inverted };
    }

    public sealed record Exponent(ExponentStyle Style, Vector3 Power, Vector3 Offset) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => this with { Style = Style.Inverse };
    }

    public sealed record Cdl(CdlStyle Style, Vector3 Slope, Vector3 Offset, Vector3 Power, float Saturation) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => this with { Style = Style.Inverse };
    }

    public sealed record Transfer(Color.Transfer Function, bool Inverted = false) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => this with { Inverted = !Inverted };
    }

    public sealed record GamutCompression(Color.GamutCompression Compression, bool Inverted = false) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => this with { Inverted = !Inverted };
    }

    public sealed record Primary(PrimaryCorrection Correction, Gamut Working) : ColorTransform;

    public sealed record Tone(GradingStyle Style, Seq<ToneZone> Zones) : ColorTransform;

    public sealed record RgbCurve(GradingStyle Style, CurveKnots Red, CurveKnots Green, CurveKnots Blue, CurveKnots Master, float PreserveHue) : ColorTransform;

    public sealed record HueCurve(GradingStyle Style, Gamut Working, HashMap<HueCurveKind, CurveKnots> Curves) : ColorTransform;

    public sealed record HueRange(Grade.HueRange Qualifier, GradingStyle Style, Gamut Working, float Shift, float Saturation, float Gain, bool Isolated) : ColorTransform;

    public sealed record Wheels(GradingWheels Controls, Gamut Working) : ColorTransform;

    public sealed record Ramp(ColorRamp Colors, Gamut Working, ColorTransform TableEncoding) : ColorTransform;

    public sealed record ToneCurve(ToneCurveShape Shape, float PreserveHue) : ColorTransform {
        public override Seq<FrameStatistic> Statistics => Shape.Statistics;
    }

    public sealed record Aces(AcesRendering Rendering, bool Inverted = false) : ColorTransform {
        public override Fin<ColorTransform> Inverse() => this with { Inverted = !Inverted };
    }

    public sealed record Eetf(Luminance Source, Luminance Peak, float Black, float KneeOffset, Color.Transfer.Pq Signal) : ColorTransform;

    public sealed record NegativeDesaturation : ColorTransform;

    public sealed record PbrNeutral : ColorTransform;

    public sealed record Photoreceptor(float Intensity, Option<float> Contrast, float Light, float Chromatic, Gamut Working) : ColorTransform {
        public override Seq<FrameStatistic> Statistics =>
            Contrast.IsSome ? [FrameStatistic.MeanColor] : [FrameStatistic.LogMean, FrameStatistic.LogMaximum, FrameStatistic.LogMinimum, FrameStatistic.MeanColor];
    }

    public sealed record Film(FilmStock Stock, Matrix4x4 Extension, Matrix4x4 Back) : ColorTransform;

    public sealed record Sequence : ColorTransform {
        internal Sequence(Seq<ColorTransform> steps) => Steps = steps;

        public override Seq<ColorTransform> Steps { get; }
        public override Seq<FrameStatistic> Statistics => Steps.Bind(static step => step.Statistics).Distinct();

        public override Fin<ColorTransform> Inverse() => Steps.Rev().Traverse(static step => step.Inverse()).As().Map(Of);
    }
}

public sealed record SignalLight(Vector4 Linear, ColorTransform Encoding);

public sealed record LutSpace(ColorEncoding Encoding, ColorTransform Into, ColorTransform Back) {
    public static LutSpace Filmic { get; } = Of(Gamut.StandardRgb, LogCurve.Allocation(float.Log2(Metering.MiddleGray) - 10f, float.Log2(Metering.MiddleGray) + 15f, 0f));

    public static LutSpace Of(ColorEncoding signal) => new(signal, ColorTransform.Of([]), ColorTransform.Of([]));

    public static LutSpace Of(Gamut gamut, LogCurve allocation) => new(new(gamut, new Transfer.Linear()), new ColorTransform.Log(allocation), new ColorTransform.Log(allocation, Inverted: true));

    public static LutSpace Rational(Gamut gamut) {
        ColorTransform into = ColorTransform.Of([
            new ColorTransform.Log(new LogCurve(2f, Vector3.One, Vector3.Zero, Vector3.One, Vector3.One)),
            new ColorTransform.Log(new LogCurve(2f, -Vector3.One, Vector3.Zero, -Vector3.One, Vector3.One), Inverted: true)]);
        return new(new(gamut, new Transfer.Linear()), into, ColorTransform.Of([into.Inverse().ThrowIfFail(), new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue)))]));
    }

    public static LutSpace AgX(Lut3D compensation) {
        Gamut inset = Gamut.Rec2020.Inset(new(0.32965205f, 0.28051336f, 0.12475368f), Vector3.DegreesToRadians(new(2.13976149f, -1.22827335f, -3.05174246f))).ThrowIfFail();
        ColorTransform formed = ColorTransform.Of([new ColorTransform.Affine(Gamut.EGamut.MatrixTo(Gamut.Rec2020) * inset.MatrixTo(Gamut.Rec2020)), Filmic.Into]);
        return new(
            new(Gamut.EGamut, new Transfer.Linear()),
            ColorTransform.Of([Filmic.Into, new ColorTransform.Cube(compensation, LutInterpolation.Tetrahedral), Filmic.Back, formed]),
            formed.Inverse().ThrowIfFail());
    }

    public ColorTransform Around(ColorEncoding working, ColorTransform step) => ColorTransform.Of([working.To(Encoding), Into, step, Back, Encoding.To(working)]);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Luts {
    extension(Lut3D) {
        public static Fin<Lut3D> From(int size, ReadOnlyMemory<float> samples, Vector3 domainMinimum, Vector3 domainMaximum) =>
            Checked(samples.Span, domainMinimum, domainMaximum).Bind(_ => Try.lift(() => new Lut3D(size, samples.Span, domainMinimum, domainMaximum)).Run()
                .MapFail(cause => Fault.Of(ImagingReason.Refused, size, inner: cause)));
    }

    internal static Fin<Unit> Checked(ReadOnlySpan<float> samples, Vector3 domainMinimum, Vector3 domainMaximum) =>
        (Fault.Unless(TensorPrimitives.IsFiniteAll(samples), ImagingReason.Range, samples.Length),
         Fault.Unless(Vector3.AllWhereAllBitsSet(Vector3.LessThan(domainMinimum, domainMaximum) & Vector3.IsFinite(domainMaximum - domainMinimum)), ImagingReason.Degenerate, (domainMinimum, domainMaximum)))
            .Apply(static (_, _) => unit).As();
}
