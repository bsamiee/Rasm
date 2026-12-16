using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.Imaging.Color;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ColorimetryAndGamutTests {
    private static readonly JsonSerializerOptions s_json = new(JsonSerializerDefaults.Web) {
        RespectNullableAnnotations = true,
        RespectRequiredConstructorParameters = true,
    };

    // --- [COLORIMETRY]

    [Fact]
    public void StandardObserverSuppliesDistinctIlluminantsMatchingFunctionsLocusAndThermalEmission() {
        Assert.NotEmpty(StandardObserver.Illuminants);
        Assert.Equal(StandardObserver.Illuminants.Count, StandardObserver.Illuminants.Map(static illuminant => illuminant.Name).Distinct().Count);

        Arr<(float Wavelength, Vector3 Matching)> matching = StandardObserver.Matching(Gamut.StandardRgb).ThrowIfFail();
        Assert.NotEmpty(matching);
        Assert.True(Enumerable.Range(0, matching.Count - 1).All(i => matching[i + 1].Wavelength > matching[i].Wavelength));
        Assert.True(matching.ForAll(static row => Vector3.AllWhereAllBitsSet(Vector3.IsFinite(row.Matching))));

        Arr<Vector2> locus = Observer.Degree2.Locus.ThrowIfFail();
        Assert.Equal(matching.Count, locus.Count);
        Assert.True(locus.ForAll(static point => point.X is >= 0f and <= 1f && point.Y is >= 0f and <= 1f && point.X + point.Y <= 1.001f));

        WhitePoint d65 = new Wacton.Unicolour.Temperature(6504d).WhitePoint;
        Assert.Equal(0.3127d, d65.Chromaticity.X, 4e-3d);
        Assert.Equal(0.3290d, d65.Chromaticity.Y, 6e-3d);

        Unicolour emission = new Wacton.Unicolour.Temperature(3200d).Emission(Gamut.StandardRgb);
        Assert.True(emission.RgbLinear.R > emission.RgbLinear.G && emission.RgbLinear.G > emission.RgbLinear.B && emission.RgbLinear.B >= -1e-5d);
        Assert.Equal(1d, emission.Xyz.Y, 1e-4d);
    }

    [Fact]
    public void MatchingTablesEqualUnicolourObserversAndRefuseAnObserverWithoutATable() {
        Assert.Equal(
            Rows(Observer.Degree2).Map(static row => (row.Wavelength, Vector3.Transform(row.Matching, Gamut.StandardRgb.FromXyz))),
            StandardObserver.Matching(Gamut.StandardRgb).ThrowIfFail());
        Assert.All(Seq(Observer.Degree2, Observer.Degree10), static observer => Assert.Equal(
            Rows(observer)
                .Map(static row => (row.Matching, Sum: Vector3.Dot(row.Matching, Vector3.One)))
                .Filter(static row => row.Sum > 0f)
                .Map(static row => new Vector2(row.Matching.X, row.Matching.Y) / row.Sum),
            observer.Locus.ThrowIfFail()));
        _ = Expect.FailedReason(new Observer(new Cmf(), "Untabulated").Locus, ImagingReason.Missing);
    }

    // --- [GAMUTS]

    [Fact]
    public void AllKnownGamutsHaveInvertibleXyzMatricesUnitLuminanceAndRoundTripConversions() {
        Assert.NotEmpty(Gamut.Known);
        Assert.All(Gamut.Known, static gamut => {
            AssertMatrixClose(Matrix4x4.Identity, gamut.ToXyz * gamut.FromXyz, 1e-4f);
            AssertMatrixClose(Matrix4x4.Identity, gamut.FromXyz * gamut.ToXyz, 1e-4f);
            Assert.Equal(1f, gamut.Luminance.X + gamut.Luminance.Y + gamut.Luminance.Z, 1e-4f);
            Assert.Equal(gamut, Gamut.Parse(gamut.ToValue(), CultureInfo.InvariantCulture));
            Assert.Equal(gamut, JsonSerializer.Deserialize<Gamut>(JsonSerializer.Serialize(gamut, s_json), s_json));
        });

        Assert.All(Seq(Gamut.StandardRgb, Gamut.DisplayP3, Gamut.Rec2020, Gamut.Acescg, Gamut.EGamut), static source =>
            Assert.All(Seq(Gamut.StandardRgb, Gamut.DisplayP3, Gamut.Rec2020, Gamut.Acescg, Gamut.EGamut), target => {
                Matrix4x4 forward = source.MatrixTo(target);
                Matrix4x4 reverse = target.MatrixTo(source);
                AssertMatrixClose(Matrix4x4.Identity, forward * reverse, 1e-4f);
                Vector3 white = Vector3.Transform(Vector3.One, forward);
                Assert.Equal(1f, white.X, 2e-7f);
                Assert.Equal(1f, white.Y, 2e-7f);
                Assert.Equal(1f, white.Z, 2e-7f);
            }));
    }

    [Fact]
    public void CustomGamutSnapsNearKnownRejectsDegenerateAndRoundTripsPrimariesText() {
        RgbConfiguration srgb = Gamut.StandardRgb.Configuration.Rgb;
        Gamut snapped = Gamut.Of(
            new(srgb.ChromaticityR.X + 1e-5d, srgb.ChromaticityR.Y),
            srgb.ChromaticityG,
            srgb.ChromaticityB,
            srgb.WhitePoint).ThrowIfFail();
        Assert.Equal(Gamut.StandardRgb, snapped);
        Assert.Equal("standard-rgb", snapped.ToValue());

        Gamut custom = Gamut.Of(new(0.65d, 0.32d), new(0.28d, 0.62d), new(0.14d, 0.05d), new(0.3127d, 0.3290d)).ThrowIfFail();
        Assert.StartsWith("primaries:", custom.ToValue(), StringComparison.Ordinal);
        Assert.Equal(custom, Gamut.Parse(custom.ToValue(), CultureInfo.InvariantCulture));
        Assert.Equal(custom, JsonSerializer.Deserialize<Gamut>(JsonSerializer.Serialize(custom, s_json), s_json));

        _ = Expect.FailedReason(Gamut.Of(new(0.3d, 0.3d), new(0.4d, 0.4d), new(0.5d, 0.5d), new(0.3127d, 0.3290d)), ImagingReason.Degenerate);
        _ = Expect.FailedReason(Gamut.Of(new(0.64d, 0.33d), new(0.64d, 0.33d), new(0.15d, 0.06d), new(0.3127d, 0.3290d)), ImagingReason.Degenerate);
        Assert.False(Gamut.TryParse("not-a-gamut", CultureInfo.InvariantCulture, out _));
        Assert.False(Gamut.TryParse("primaries:0.64:bad:0.3:0.6:0.15:0.06:0.31:0.33", CultureInfo.InvariantCulture, out _));
    }

    [Fact]
    public void GamutInsetAdaptingAndTemperaturePreserveInvariants() {
        Gamut inset = Gamut.Rec2020.Inset(new(0.2f, 0.2f, 0.15f), Vector3.Zero).ThrowIfFail();
        Assert.True(Vector3.Transform(Vector3.One, Gamut.Rec2020.MatrixTo(inset)) is var white && float.Abs(white.X - 1f) < 1e-4f && float.Abs(white.Y - 1f) < 1e-4f && float.Abs(white.Z - 1f) < 1e-4f);

        Matrix4x4 sameWhite = Gamut.StandardRgb.Adapting(Gamut.StandardRgb.Configuration.Xyz.WhitePoint);
        AssertMatrixClose(Matrix4x4.Identity, sameWhite, 1e-4f);

        Matrix4x4 d50ToD65 = Gamut.StandardRgb.Adapting(XyzConfiguration.D50.WhitePoint);
        Matrix4x4 d65ToD50 = Gamut.StandardRgb.Adapting(XyzConfiguration.D65.WhitePoint, XyzConfiguration.D50.WhitePoint);
        AssertMatrixClose(Matrix4x4.Identity, d50ToD65 * d65ToD50, 1e-4f);

        Wacton.Unicolour.Temperature daylight = Gamut.StandardRgb.Temperature(Vector3.One).ThrowIfFail();
        Assert.InRange(daylight.Cct, 6450d, 6560d);
        _ = Expect.FailedReason(Gamut.StandardRgb.Temperature(Vector3.Zero), ImagingReason.Range);
    }

    // --- [GAMUT_COMPRESSION]

    [Fact]
    public void GamutCompressionValidatesBoundsAndBuildsSymmetricWrapper() {
        Assert.True(GamutCompression.TryCreate(new(0.8f, 0.8f, 0.8f), new(1.2f, 1.2f, 1.2f), 1.2f, out GamutCompression? valid, out _));
        Assert.NotNull(valid);
        ColorTransform wrapped = valid.Within(Gamut.Acescg, Gamut.StandardRgb);
        Assert.Equal(3, wrapped.Steps.Count);
        Assert.Equal(new ColorTransform.GamutCompression(valid), wrapped.Steps[1]);
        Matrix4x4 toTarget = Assert.IsType<ColorTransform.Affine>(wrapped.Steps[0]).Matrix;
        Matrix4x4 toWorking = Assert.IsType<ColorTransform.Affine>(wrapped.Steps[2]).Matrix;
        AssertMatrixClose(Matrix4x4.Identity, toTarget * toWorking, 1e-4f);

        Seq<(Vector3 Threshold, Vector3 Limit, float Power)> rejected = [
            (new(-0.01f, 0.8f, 0.8f), new(1.2f, 1.2f, 1.2f), 1.2f),
            (new(0.8f, 1.0f, 0.8f), new(1.2f, 1.2f, 1.2f), 1.2f),
            (new(0.8f, 0.8f, 0.8f), new(1.2f, 1.0f, 1.2f), 1.2f),
            (new(0.8f, 0.8f, 0.8f), new(1.2f, 1.2f, float.PositiveInfinity), 1.2f),
            (new(0.8f, 0.8f, 0.8f), new(1.2f, 1.2f, 1.2f), 0f),
            (new(0.8f, 0.8f, 0.8f), new(1.2f, 1.2f, 1.2f), float.PositiveInfinity),
        ];
        Assert.All(rejected, static row => {
            Assert.False(GamutCompression.TryCreate(row.Threshold, row.Limit, row.Power, out _, out Fault<ImagingReason>? fault));
            Assert.Equal(ImagingReason.Range, Assert.IsType<Fault<ImagingReason>>(fault).Reason);
        });
    }

    // --- [FIXTURES]

    private static void AssertMatrixClose(Matrix4x4 expected, Matrix4x4 actual, float tolerance)
        => Assert.All(
            from row in Enumerable.Range(0, 4)
            from col in Enumerable.Range(0, 4)
            select (row, col),
            entry => Assert.Equal(expected[entry.row, entry.col], actual[entry.row, entry.col], tolerance));

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "cmf")]
    private static extern ref readonly Cmf Functions(Observer observer);

    private static Arr<(float Wavelength, Vector3 Matching)> Rows(Observer observer)
        => [.. Functions(observer).OrderBy(static row => row.Key)
            .Select(static row => (Wavelength: (float)row.Key, Matching: new Vector3((float)row.Value.x, (float)row.Value.y, (float)row.Value.z)))];
}
