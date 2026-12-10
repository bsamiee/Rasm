using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Files;
using Wacton.Unicolour;

namespace Rasm.Core.Benchmarks.Imaging;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Imaging", "Color")]
public class ColorAndQuantizationBenchmarks {

    // --- [FIXTURES]

    private static readonly byte[] s_cube33 = ProceduralFixtures.CreateCubeLutBytes(33);
    private static readonly byte[] s_cube65 = ProceduralFixtures.CreateCubeLutBytes(65);
    private static readonly byte[] s_spi1d = ProceduralFixtures.CreateSpi1dLutBytes(4_096);
    private static readonly ImmutableArray<Unicolour> s_swatchesEasy = BuildSwatches(256, seed: 81u);
    private static readonly ImmutableArray<Unicolour> s_swatchesHard = BuildSwatches(16_384, seed: 83u);
    private static readonly ChartSamples s_chartSource = ChartSamples.Reference(ColorChart.ColorCheckerClassic, Gamut.StandardRgb);
    private static readonly ChartSamples s_chartTarget = ChartSamples.Reference(ColorChart.ColorCheckerClassic, Gamut.Acescg);
    private static readonly Matrix4x4 s_acesToP3 = Gamut.Acescg.ToXyz * InvertMatrix(Gamut.DisplayP3.ToXyz);

    private Vector4[] _pixelsL2 = [];
    private Vector4[] _pixelsL3 = [];
    private Vector4[] _pixelsDram = [];
    private Vector4[] _workL2 = [];
    private Vector4[] _workL3 = [];
    private Vector4[] _workDram = [];
    private byte[] _packedL2 = [];
    private byte[] _packedL3 = [];
    private byte[] _packedDram = [];

    [GlobalSetup]
    public void PrepareBuffers() {
        _pixelsL2 = ProceduralFixtures.CreateHdrPlate(256, 256, seed: 91u);
        _pixelsL3 = ProceduralFixtures.CreateHdrPlate(1_920, 1_080, seed: 92u);
        _pixelsDram = ProceduralFixtures.CreateHdrPlate(3_840, 2_160, seed: 93u);
        _workL2 = new Vector4[_pixelsL2.Length];
        _workL3 = new Vector4[_pixelsL3.Length];
        _workDram = new Vector4[_pixelsDram.Length];
        _packedL2 = new byte[_pixelsL2.Length * 4];
        _packedL3 = new byte[_pixelsL3.Length * 4];
        _packedDram = new byte[_pixelsDram.Length * 4];

        DigestValidator.Require("Imaging.Lut.Cube33Vs65", DecodeCubeLut(edge: 65) > DecodeCubeLut(edge: 33));
        DigestValidator.Require("Imaging.Lut.Spi1d", DecodeSpi1dLut() is 4_096);
        DigestValidator.RequireFiniteInRange("Imaging.Unicolour.Easy", ConvertGamutBatch(hard: false), -1e9d, 1e9d);
        DigestValidator.RequireFiniteInRange("Imaging.ChartFit.Svd", SolveCalibrationChartFit(), 0.1d, 1_000d);

        ulong dL2 = SimdColorMatrixAndQuantize(tier: 0);
        ulong dL3 = SimdColorMatrixAndQuantize(tier: 1);
        ulong dDram = SimdColorMatrixAndQuantize(tier: 2);
        DigestValidator.RequireNonZeroDigest("Imaging.SimdQuantize.L2", dL2);
        DigestValidator.RequireNonZeroDigest("Imaging.SimdQuantize.L3", dL3);
        DigestValidator.RequireNonZeroDigest("Imaging.SimdQuantize.Dram", dDram);
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(33)]
    [Arguments(65)]
    public int DecodeCubeLut(int edge) {
        byte[] source = edge is 65 ? s_cube65 : s_cube33;
        ColorTransform transform = LutFormat.Cube.Decode(source).ThrowIfFail();
        return transform is ColorTransform.Cube cube ? cube.Lattice.Data.Length : 0;
    }

    [Benchmark]
    public int DecodeSpi1dLut() {
        ColorTransform transform = LutFormat.Spi1d.Decode(s_spi1d).ThrowIfFail();
        return transform is ColorTransform.ChannelCurve curve ? curve.Table.Length : 0;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double ConvertGamutBatch(bool hard) {
        ReadOnlySpan<Unicolour> swatches = (hard ? s_swatchesHard : s_swatchesEasy).AsSpan();
        double checksum = 0d;
        for (int index = 0; index < swatches.Length; index++) {
            Vector4 linear = Gamut.DisplayP3.Linear(swatches[index]);
            checksum += linear.X + linear.Y + linear.Z;
        }
        return checksum;
    }

    [Benchmark]
    public double SolveCalibrationChartFit() => ChartFit.Solve(s_chartSource, s_chartTarget).ThrowIfFail().Condition;

    [Benchmark]
    [Arguments(0)]
    [Arguments(1)]
    [Arguments(2)]
    public ulong SimdColorMatrixAndQuantize(int tier) {
        (Vector4[] source, Vector4[] scratch, byte[] packed) = tier switch {
            0 => (_pixelsL2, _workL2, _packedL2),
            1 => (_pixelsL3, _workL3, _packedL3),
            _ => (_pixelsDram, _workDram, _packedDram),
        };
        Matrix4x4 matrix = s_acesToP3;
        Vector128<float> row0 = Vector128.Create(matrix.M11, matrix.M12, matrix.M13, 0f);
        Vector128<float> row1 = Vector128.Create(matrix.M21, matrix.M22, matrix.M23, 0f);
        Vector128<float> row2 = Vector128.Create(matrix.M31, matrix.M32, matrix.M33, 0f);
        Vector128<float> alphaMask = Vector128.Create(0f, 0f, 0f, 1f);
        for (int index = 0; index < source.Length; index++) {
            Vector128<float> pixel = source[index].AsVector128();
            Vector128<float> r = Vector128.Shuffle(pixel, Vector128.Create(0));
            Vector128<float> g = Vector128.Shuffle(pixel, Vector128.Create(1));
            Vector128<float> b = Vector128.Shuffle(pixel, Vector128.Create(2));
            Vector128<float> rgb = (row0 * r) + (row1 * g) + (row2 * b);
            scratch[index] = (rgb + (pixel * alphaMask)).AsVector4();
        }
        Span<float> scalars = MemoryMarshal.Cast<Vector4, float>(scratch.AsSpan());
        TensorPrimitives.Clamp(scalars, 0f, 1f, scalars);
        TensorPrimitives.Multiply(scalars, 255f, scalars);
        TensorPrimitives.Round(scalars, MidpointRounding.AwayFromZero, scalars);
        TensorPrimitives.ConvertSaturating(scalars, packed.AsSpan());
        return DigestValidator.HashBytes(packed.AsSpan(0, int.Min(4_096, packed.Length)));
    }

    // --- [GENERATORS]

    private static Matrix4x4 InvertMatrix(Matrix4x4 source) =>
        Matrix4x4.Invert(source, out Matrix4x4 inverted) ? inverted : throw new InvalidOperationException("Singular gamut matrix.");

    private static ImmutableArray<Unicolour> BuildSwatches(int count, uint seed) {
        ImmutableArray<Unicolour>.Builder builder = ImmutableArray.CreateBuilder<Unicolour>(count);
        DeterministicRng rng = new(seed);
        for (int index = 0; index < count; index++) {
            (double r, rng) = rng.NextDouble();
            (double g, rng) = rng.NextDouble();
            (double b, rng) = rng.NextDouble();
            builder.Add(new Unicolour(Gamut.Acescg.Configuration, ColourSpace.RgbLinear, r * 1.5d, g * 1.5d, b * 1.5d));
        }
        return builder.MoveToImmutable();
    }
}
