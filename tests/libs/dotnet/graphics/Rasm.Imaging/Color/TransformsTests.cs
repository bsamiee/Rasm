using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Telemetry.Api;
using Xunit;

namespace Rasm.Imaging.Tests.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class TransformsTests {

    // --- [SEQUENCES]

    private static readonly ColorTransform Doubled = new ColorTransform.Affine(Matrix4x4.CreateScale(2f));
    private static readonly ColorTransform Shifted = new ColorTransform.Affine(Matrix4x4.CreateTranslation(1f, 3f, 5f));

    [Fact]
    public void OneStepStaysItselfAndNoStepIsAnEmptySequence() {
        Assert.Same(Doubled, ColorTransform.Of([Doubled]));
        Assert.True(ColorTransform.Of([]).Steps.IsEmpty);
    }

    [Fact]
    public void NestedSequencesFlattenInOrder() =>
        Assert.Equal(Seq(Doubled, Shifted, Doubled), ColorTransform.Of([ColorTransform.Of([Doubled, Shifted]), ColorTransform.Of([]), Doubled]).Steps);

    [Fact]
    public void InverseOfASequenceInvertsEachStepInReverseOrder() {
        Seq<ColorTransform> steps = ColorTransform.Of([Doubled, Shifted]).Inverse().ThrowIfFail().Steps;
        Vector3 point = new(7f, 11f, 13f);
        Vector3 forward = Vector3.Transform(Vector3.Transform(point, Matrix4x4.CreateScale(2f)), Matrix4x4.CreateTranslation(1f, 3f, 5f));
        Assert.Equal(point, steps.Fold(forward, static (held, step) => Vector3.Transform(held, Assert.IsType<ColorTransform.Affine>(step).Matrix)));
    }

    [Fact]
    public void SequenceHoldingAStepWithNoInverseHasNone() =>
        Assert.Equal(Some(ImagingReason.NoInverse), Reason(ColorTransform.Of([Doubled, new ColorTransform.PbrNeutral()]).Inverse()));

    // --- [INVERSES]

    [Fact]
    public void SingularMatrixHasNoInverse() =>
        Assert.Equal(Some(ImagingReason.NoInverse), Reason(new ColorTransform.Affine(default).Inverse()));

    [Fact]
    public void RangeInverseExchangesInputAndOutputOfEachBound() {
        ColorTransform inverse = new ColorTransform.Range(Some((0.25f, 1f)), Some((0.75f, 9f)), Clamps: false).Inverse().ThrowIfFail();
        Assert.Equal(new ColorTransform.Range(Some((1f, 0.25f)), Some((9f, 0.75f)), Clamps: false), inverse);
    }

    [Fact]
    public void RangeMappingBothBoundsToOneOutputHasNoInverse() =>
        Assert.Equal(Some(ImagingReason.NoInverse), Reason(new ColorTransform.Range(Some((0.25f, 1f)), Some((0.75f, 1f))).Inverse()));

    // --- [CURVES]

    [Fact]
    public void MonCurveJointAtTheSrgbParametersIsThePublishedOne() {
        (Vector3 knee, Vector3 slope) = ExponentStyle.Joint(new Vector3(2.4f), new Vector3(0.055f));
        Assert.Equal(0.0392857f, knee.X, 1e-6f);
        Assert.Equal(1f / 12.9232102f, slope.X, 1e-6f);
    }

    [Fact]
    public void CameraLogSegmentMeetsTheLogarithmWithTheSameSlopeAtItsBreak() {
        LogCurve curve = LogCurve.Of(10f, new(0.25f), new(0.4f), new(5f), new(0.05f), new(0.01f));
        double slope = curve.Camera.Map(static camera => (double)camera.LinearSlope.X).IfNone(double.NaN);
        double step = 1e-6;
        double difference = (Logged(0.01 + step) - Logged(0.01 - step)) / (2 * step);
        Assert.Equal(difference, slope, 1e-3);
        static double Logged(double value) => (0.25 * double.Log10((5 * value) + 0.05)) + 0.4;
    }

    // --- [TABLES]

    private static Fin<Lut1D> Table(params ReadOnlySpan<float> samples) =>
        Lut1D.From(samples.ToArray().SelectMany(static sample => new[] { sample, sample + 10f, sample + 20f }).ToArray(), Vector3.Zero, Vector3.One);

    [Fact]
    public void TableKeepsEachChannelOfItsInterleavedRows() {
        Lut1D table = Table(1f, 2f, 4f).ThrowIfFail();
        Assert.Equal(3, table.Length);
        Assert.Equal([1f, 2f, 4f], table.Channel(0).ToArray());
        Assert.Equal([11f, 12f, 14f], table.Channel(1).ToArray());
        Assert.Equal([21f, 22f, 24f], table.Channel(2).ToArray());
    }

    [Theory]
    [InlineData(3)]
    [InlineData(5)]
    [InlineData(7)]
    public void TableRefusesASampleCountThatIsNotTwoOrMoreWholeRows(int count) =>
        Assert.Equal(Some(ImagingReason.Miscounted), Reason(Lut1D.From(new float[count], Vector3.Zero, Vector3.One)));

    [Theory]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void TableRefusesASampleThatIsNotFinite(float sample) => Assert.Equal(Some(ImagingReason.Range), Reason(Table(0f, sample)));

    [Fact]
    public void TableRefusesADomainEmptyAlongOneAxis() =>
        Assert.Equal(Some(ImagingReason.Degenerate), Reason(Lut1D.From(new float[6], Vector3.Zero, new Vector3(1f, 0f, 1f))));

    [Theory]
    [InlineData(new[] { 0f, 0f, 0.5f, 1f, 1f }, true, 1, 3)]
    [InlineData(new[] { 1f, 1f, 1f, 0.5f, 0f }, false, 2, 4)]
    [InlineData(new[] { 0f, 1f }, true, 0, 1)]
    public void InversionSpansTheSamplesBetweenTheFlatEndsOfATable(float[] samples, bool rising, int start, int end) {
        MonotonicSpan span = new(rising, start, end);
        Assert.Equal(Seq(span, span, span), CurveInversion.Of(Table(samples).ThrowIfFail()).ThrowIfFail().Channels);
    }

    [Theory]
    [InlineData(new[] { 0f, 1f, 0.5f, 2f })]
    [InlineData(new[] { 1f, 1f, 1f })]
    public void TableThatTurnsBackOrNeverMovesHasNoInversion(float[] samples) =>
        Assert.Equal(Some(ImagingReason.NoInverse), Reason(CurveInversion.Of(Table(samples).ThrowIfFail())));

    private static Option<ImagingReason> Reason<T>(Fin<T> result) =>
        result.Match(Succ: static _ => None, Fail: static error => Assert.IsType<Fault<ImagingReason>>(error).Reason);
}
