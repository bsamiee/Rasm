using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Benchmarks.Harness;
using Rasm.Geometry;

namespace Rasm.Core.Benchmarks.Geometry;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StationCount { Stations128 = 0, Stations4096 = 1 }
public enum VolumeRegime { Cubic1000Queries = 0, Sextic12000Queries = 1 }
public enum FieldQueryCount { Queries1000 = 0, Queries20000 = 1 }
public enum PatchDegree { Cubic = 0, Degree11 = 1 }

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Geometry")]
public class GeometryBenchmarks {

    // --- [FIXTURES]

    private static readonly Seq<Vector3D<double>> s_easyStations = BuildStations(128, seed: 11u);
    private static readonly Seq<Vector3D<double>> s_hardStations = BuildStations(4_096, seed: 19u);
    private static readonly BezierVolume s_cubicVolume = BuildVolume(degree: 3, seed: 23u);
    private static readonly BezierVolume s_sexticVolume = BuildVolume(degree: 6, seed: 29u);
    private static readonly ImmutableArray<Vector3D<double>> s_unitQueriesEasy = BuildQueries(1_000, min: 0.05d, max: 0.95d, seed: 31u);
    private static readonly ImmutableArray<Vector3D<double>> s_unitQueriesHard = BuildQueries(12_000, min: 0.05d, max: 0.95d, seed: 37u);
    private static readonly ImmutableArray<Vector3D<double>> s_fieldQueriesEasy = BuildQueries(1_000, min: -4d, max: 4d, seed: 41u);
    private static readonly ImmutableArray<Vector3D<double>> s_fieldQueriesHard = BuildQueries(20_000, min: -4d, max: 4d, seed: 43u);
    private static readonly AnalyticCurve.Trochoid s_trochoid = AnalyticCurve.Trochoid.Validated(new Roll.Circle(13, 5, RollSide.Outside), 4d, 1.75d).ThrowIfFail();
    private static readonly AnalyticCurve.Harmonic s_harmonic = AnalyticCurve.Harmonic.Validated(BuildHarmonicTerms(8)).ThrowIfFail();
    private static readonly AnalyticCurve.Superformula s_superformula = AnalyticCurve.Superformula.Validated(7, 2, 0.45d, 1.8d, 1.35d, 1.2d, 0.9d).ThrowIfFail();
    private static readonly AnalyticCurve.Intrinsic s_intrinsic = new(new Polynomial([0.15d, -0.4d, 0.25d, -0.04d]), ParameterSpan.Validated(0d, 6d).ThrowIfFail());
    private static readonly ScalarField s_csgField = BuildCompositeField();
    private static readonly ScalarField.Level s_gyroidField = new(static p =>
        (DScalar3<double>.Sin(p.X) * DScalar3<double>.Cos(p.Y))
        + (DScalar3<double>.Sin(p.Y) * DScalar3<double>.Cos(p.Z))
        + (DScalar3<double>.Sin(p.Z) * DScalar3<double>.Cos(p.X)));
    private static readonly PolynomialPatch s_patchEasy = BuildPatch(degree: 3, seed: 53u);
    private static readonly PolynomialPatch s_patchHard = BuildPatch(degree: 11, seed: 59u);

    [GlobalSetup]
    public void VerifyOracles() {
        double easySpline = HermiteTcbLengthSum(StationCount.Stations128);
        double hardSpline = HermiteTcbLengthSum(StationCount.Stations4096);
        DigestValidator.Require("Geometry.HermiteTcb.Sensitivity", hardSpline > easySpline * 10d);

        double easyVol = BezierVolumeEvaluate(VolumeRegime.Cubic1000Queries);
        double hardVol = BezierVolumeEvaluate(VolumeRegime.Sextic12000Queries);
        DigestValidator.RequireFiniteInRange("Geometry.BezierVolume.Easy", easyVol, -1e9d, 1e9d);
        DigestValidator.RequireFiniteInRange("Geometry.BezierVolume.Hard", hardVol, -1e9d, 1e9d);

        double easyCurves = AnalyticCurvesSample(count: 256);
        double hardCurves = AnalyticCurvesSample(count: 4_096);
        DigestValidator.RequireFiniteInRange("Geometry.AnalyticCurves.Easy", easyCurves, -1e9d, 1e9d);
        DigestValidator.RequireFiniteInRange("Geometry.AnalyticCurves.Hard", hardCurves, -1e9d, 1e9d);

        Vector3D<double> probe = new(0.6d, -0.4d, 0.9d);
        double analytic = s_gyroidField.Distance(probe);
        const double Eps = 1e-6d;
        double f0 = GyroidRaw(probe);
        double gx = (GyroidRaw(probe + new Vector3D<double>(Eps, 0d, 0d)) - GyroidRaw(probe - new Vector3D<double>(Eps, 0d, 0d))) / (2d * Eps);
        double gy = (GyroidRaw(probe + new Vector3D<double>(0d, Eps, 0d)) - GyroidRaw(probe - new Vector3D<double>(0d, Eps, 0d))) / (2d * Eps);
        double gz = (GyroidRaw(probe + new Vector3D<double>(0d, 0d, Eps)) - GyroidRaw(probe - new Vector3D<double>(0d, 0d, Eps))) / (2d * Eps);
        double numeric = f0 / new Vector3D<double>(gx, gy, gz).Length();
        DigestValidator.Require("Geometry.HyperJet.FiniteDiffOracle", double.Abs(analytic - numeric) < 1e-6d);

        DigestValidator.RequireFiniteInRange("Geometry.HyperJetField.Easy", HyperJetAutodiffField(FieldQueryCount.Queries1000), -1e9d, 1e9d);
        DigestValidator.RequireFiniteInRange("Geometry.CompositeCsg.Easy", CompositeCsgField(FieldQueryCount.Queries1000), -1e9d, 1e9d);
        DigestValidator.Require("Geometry.BernsteinNet.Easy", BernsteinBasisConvert(PatchDegree.Cubic) is > 0d);
        DigestValidator.Require("Geometry.BernsteinNet.Hard", BernsteinBasisConvert(PatchDegree.Degree11) is > 0d);
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(StationCount.Stations128)]
    [Arguments(StationCount.Stations4096)]
    public double HermiteTcbLengthSum(StationCount regime) {
        Seq<Vector3D<double>> points = regime is StationCount.Stations4096 ? s_hardStations : s_easyStations;
        HermiteSpline spline = HermiteSpline.Tcb(points, tension: 0.15d, continuity: -0.1d, bias: 0.05d, closed: false).ThrowIfFail();
        return spline.Spans.Fold(0d, static (acc, span) => acc + (span.End - span.Start).Length());
    }

    [Benchmark]
    [Arguments(VolumeRegime.Cubic1000Queries)]
    [Arguments(VolumeRegime.Sextic12000Queries)]
    public double BezierVolumeEvaluate(VolumeRegime regime) {
        BezierVolume volume = regime is VolumeRegime.Sextic12000Queries ? s_sexticVolume : s_cubicVolume;
        ReadOnlySpan<Vector3D<double>> queries = (regime is VolumeRegime.Sextic12000Queries ? s_unitQueriesHard : s_unitQueriesEasy).AsSpan();
        double checksum = 0d;
        for (int index = 0; index < queries.Length; index++) {
            Vector3D<double> evaluated = volume.At(queries[index]);
            checksum += evaluated.X + evaluated.Y + evaluated.Z;
        }
        return checksum;
    }

    [Benchmark]
    [Arguments(256)]
    [Arguments(4_096)]
    public double AnalyticCurvesSample(int count) {
        double scale = 1d / count;
        double checksum = 0d;
        for (int index = 0; index < count; index++) {
            double t = (index + 0.5d) * scale;
            Vector3D<double> a = s_trochoid.At(t * double.Tau);
            Vector3D<double> b = s_harmonic.At(t * double.Tau);
            Vector3D<double> c = s_superformula.At(t * double.Tau);
            Vector3D<double> d = s_intrinsic.At(t * 6d);
            checksum += a.X + b.Y + c.X + d.Y;
        }
        return checksum;
    }

    [Benchmark]
    [Arguments(FieldQueryCount.Queries1000)]
    [Arguments(FieldQueryCount.Queries20000)]
    public double HyperJetAutodiffField(FieldQueryCount regime) {
        ReadOnlySpan<Vector3D<double>> queries = (regime is FieldQueryCount.Queries20000 ? s_fieldQueriesHard : s_fieldQueriesEasy).AsSpan();
        double checksum = 0d;
        for (int index = 0; index < queries.Length; index++)
            checksum += s_gyroidField.Distance(queries[index]);
        return checksum;
    }

    [Benchmark]
    [Arguments(FieldQueryCount.Queries1000)]
    [Arguments(FieldQueryCount.Queries20000)]
    public double CompositeCsgField(FieldQueryCount regime) {
        ReadOnlySpan<Vector3D<double>> queries = (regime is FieldQueryCount.Queries20000 ? s_fieldQueriesHard : s_fieldQueriesEasy).AsSpan();
        double checksum = 0d;
        for (int index = 0; index < queries.Length; index++)
            checksum += s_csgField.Distance(queries[index]);
        return checksum;
    }

    [Benchmark]
    [Arguments(PatchDegree.Cubic)]
    [Arguments(PatchDegree.Degree11)]
    public double BernsteinBasisConvert(PatchDegree regime) {
        HomogeneousGrid net = (regime is PatchDegree.Degree11 ? s_patchHard : s_patchEasy).Net;
        return net.X.FrobeniusNorm() + net.Y.FrobeniusNorm() + net.Z.FrobeniusNorm() + net.W.FrobeniusNorm();
    }

    // --- [GENERATORS]

    private static double GyroidRaw(Vector3D<double> p) =>
        (double.Sin(p.X) * double.Cos(p.Y)) + (double.Sin(p.Y) * double.Cos(p.Z)) + (double.Sin(p.Z) * double.Cos(p.X));

    private static Seq<Vector3D<double>> BuildStations(int count, uint seed) =>
        toSeq(new DeterministicLcg(seed).Generate(count, static (rng, index) => {
            (double jx, rng) = rng.NextRange(-0.2d, 0.2d);
            (double jy, rng) = rng.NextRange(-0.2d, 0.2d);
            (double jz, rng) = rng.NextRange(-0.2d, 0.2d);
            double t = index * 0.12d;
            return (new Vector3D<double>(t + jx, (double.Sin(t) * 2.5d) + jy, (double.Cos(t * 0.5d) * 1.5d) + jz), rng);
        }).Items).Strict();

    private static BezierVolume BuildVolume(int degree, uint seed) {
        int side = degree + 1;
        ImmutableArray<Vector3D<double>> controls = new DeterministicLcg(seed).Generate(side * side * side, (rng, index) => {
            (double jitter, rng) = rng.NextRange(-0.15d, 0.15d);
            (int u, int v, int w) = (index % side, index / side % side, index / (side * side));
            return (new Vector3D<double>(u + jitter, v - jitter, w + (jitter * 0.5d)), rng);
        }).Items;
        return BezierVolume.Validated(degree, degree, degree, toSeq(controls).Strict()).ThrowIfFail();
    }

    private static ImmutableArray<Vector3D<double>> BuildQueries(int count, double min, double max, uint seed) =>
        new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (double x, rng) = rng.NextRange(min, max);
            (double y, rng) = rng.NextRange(min, max);
            (double z, rng) = rng.NextRange(min, max);
            return (new Vector3D<double>(x, y, z), rng);
        }).Items;

    private static Seq<HarmonicTerm> BuildHarmonicTerms(int count) =>
        toSeq(Range(1, count)).Map(static k => new HarmonicTerm(k, new(1d / k, 0.5d / k, 0.25d / k), new(0.4d / k, -0.8d / k, 0.15d / k))).Strict();

    private static ScalarField.Moved BuildCompositeField() {
        ScalarField.Ball core = ScalarField.Ball.Validated(new(0d, 0d, 0d), 2.5d).ThrowIfFail();
        ScalarField.Box frame = new(Bounds.Validated(new(-2d, -2d, -2d), new(2d, 2d, 2d)).ThrowIfFail());
        ScalarField.Blend blended = ScalarField.Blend.Validated(core, frame, 0.35d).ThrowIfFail();
        ScalarField.HalfSpace cut = ScalarField.HalfSpace.Validated(new(0d, 0d, 1.2d), new(0.2d, 0.1d, 1d)).ThrowIfFail();
        ScalarField.Difference carved = new(blended, cut);
        ScalarField.Shell shell = new(carved, ScalarField.Uniform.Validated(0.25d).ThrowIfFail());
        AffineMap transform = AffineMap.Validated(new(1.1d, 0.1d, 0d), new(-0.1d, 1.1d, 0d), new(0d, 0d, 1.1d), new(0.25d, -0.3d, 0.15d)).ThrowIfFail();
        return ScalarField.Moved.Of(shell, transform, 0.25d).ThrowIfFail();
    }

    private static PolynomialPatch BuildPatch(int degree, uint seed) {
        int side = degree + 1;
        (Matrix<double> Value, DeterministicLcg Next) Make(double bias, DeterministicLcg rng) {
            (ImmutableArray<double> values, DeterministicLcg next) = rng.Generate(side * side, (current, index) => {
                (double delta, DeterministicLcg after) = current.NextRange(-0.2d, 0.2d);
                return (bias + (index / side * 0.1d) + (index % side * 0.15d) + delta, after);
            });
            return (Matrix<double>.Build.DenseOfRowMajor(side, side, values), next);
        }
        (Matrix<double> x, DeterministicLcg state) = Make(0d, new(seed));
        (Matrix<double> y, state) = Make(0.5d, state);
        (Matrix<double> z, state) = Make(-0.25d, state);
        (Matrix<double> w, _) = Make(1.5d, state);
        HomogeneousGrid grid = HomogeneousGrid.Validated(x, y, z, w).ThrowIfFail();
        return new PolynomialPatch(grid, ParameterSpan.Validated(0.1d, 0.9d).ThrowIfFail(), ParameterSpan.Validated(0.15d, 0.85d).ThrowIfFail());
    }
}
