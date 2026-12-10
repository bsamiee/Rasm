using System.Numerics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarks.Harness;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Core.Benchmarks.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SwatchScale { Swatches256 = 0, Swatches16384 = 1 }
public enum FrameTier { Square256 = 0, FullHd = 1, UltraHd = 2 }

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
    [GlobalSetup]
    public void VerifyOracles() {
        DigestValidator.Require("Imaging.Lut.Cube33Vs65", DecodeCubeLut(edge: 65) > DecodeCubeLut(edge: 33));
        DigestValidator.Require("Imaging.Lut.Spi1d", DecodeSpi1dLut() is 4_096);
        DigestValidator.RequireFiniteInRange("Imaging.Unicolour.Easy", ConvertGamutBatch(SwatchScale.Swatches256), -1e9d, 1e9d);
        DigestValidator.RequireFiniteInRange("Imaging.Unicolour.Hard", ConvertGamutBatch(SwatchScale.Swatches16384), -1e9d, 1e9d);
        DigestValidator.RequireFiniteInRange("Imaging.ChartFit.Svd", SolveCalibrationChartFit(), 0.1d, 1_000d);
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
    [Arguments(SwatchScale.Swatches256)]
    [Arguments(SwatchScale.Swatches16384)]
    public double ConvertGamutBatch(SwatchScale scale) {
        ReadOnlySpan<Unicolour> swatches = (scale is SwatchScale.Swatches16384 ? s_swatchesHard : s_swatchesEasy).AsSpan();
        double checksum = 0d;
        for (int index = 0; index < swatches.Length; index++) {
            Vector4 linear = Gamut.DisplayP3.Linear(swatches[index]);
            checksum += linear.X + linear.Y + linear.Z;
        }
        return checksum;
    }

    [Benchmark]
    public double SolveCalibrationChartFit() => ChartFit.Solve(s_chartSource, s_chartTarget).ThrowIfFail().Condition;

    // --- [GENERATORS]

    private static ImmutableArray<Unicolour> BuildSwatches(int count, uint seed) =>
        new DeterministicLcg(seed).Generate(count, static (rng, _) => {
            (double r, rng) = rng.NextUnit();
            (double g, rng) = rng.NextUnit();
            (double b, rng) = rng.NextUnit();
            return (new Unicolour(Gamut.Acescg.Configuration, ColourSpace.RgbLinear, r * 1.5d, g * 1.5d, b * 1.5d), rng);
        }).Items;
}

[BenchmarkCategory("Imaging", "Quantization")]
public class QuantizedTiffBenchmarks {

    // --- [FIXTURES]

    private readonly RecyclableMemoryStream _packed = ProceduralFixtures.Streams.GetStream(nameof(QuantizedTiffBenchmarks));
    private ImageFile.Tiff? _target;

    [Params(FrameTier.Square256, FrameTier.FullHd, FrameTier.UltraHd)]
    public FrameTier Tier { get; init; }

    [GlobalSetup]
    public void PrepareFrame() {
        (int width, int height, uint seed) = Tier switch {
            FrameTier.Square256 => (256, 256, 91u),
            FrameTier.FullHd => (1_920, 1_080, 92u),
            FrameTier.UltraHd => (3_840, 2_160, 93u),

        };
        _target = new(ImagingFixtures.Frame(width, height, seed), OutputDepth.UInt8, Some(ImageFile.ReadEncoding), Alpha: true);
        long size = WriteQuantizedTiffRows();
        ulong digest = DigestValidator.HashSpan<byte>(_packed.ToArray());
        DigestValidator.Require("Imaging.Quantize.TiffSize", size > 4_096L);
        DigestValidator.RequireNonZeroDigest(Tier.ToString(), digest);
        DigestValidator.RequireEqual(Tier.ToString(), size, WriteQuantizedTiffRows());
        DigestValidator.RequireEqual(Tier.ToString(), digest, DigestValidator.HashSpan<byte>(_packed.ToArray()));
        VerifyQuantizedPixels();
    }

    [GlobalCleanup]
    public void Cleanup() => _packed.Dispose();

    // --- [BENCHMARKS]

    [Benchmark]
    public long WriteQuantizedTiffRows() {
        _packed.Position = 0;
        _packed.SetLength(0);
        _ = ProceduralFixtures.Required(_target).Write(ImagingFixtures.Metadata, _packed).Run();
        return _packed.Length;
    }

    // --- [ORACLES]

    private void VerifyQuantizedPixels() {
        string path = Path.Combine(Path.GetTempPath(), $"rasm-quantization-benchmark-{Guid.NewGuid():N}.tiff");
        try {
            _packed.Position = 0;
            using (FileStream encoded = File.Create(path))
                _packed.CopyTo(encoded);
            PixelFrame decoded = ImageFile.Read(path).Run();
            DigestValidator.RequireEqual("Imaging.Quantization.Width", ProceduralFixtures.Required(_target).Frame.Extent.Width, decoded.Extent.Width);
            DigestValidator.RequireEqual("Imaging.Quantization.Height", ProceduralFixtures.Required(_target).Frame.Extent.Height, decoded.Extent.Height);
            ReadOnlySpan<Vector4> expected = MemoryMarshal.Cast<float, Vector4>(ProceduralFixtures.Required(_target).Frame.Block);
            ReadOnlySpan<Vector4> actual = MemoryMarshal.Cast<float, Vector4>(decoded.Block);
            for (int index = 0; index < actual.Length; index += int.Max(1, actual.Length / 257)) {
                Vector4 target = Vector4.Clamp(expected[index], Vector4.Zero, Vector4.One);
                DigestValidator.Require("Imaging.Quantization.ChannelSamples", Vector4.Distance(target, actual[index]) < 0.025f);
            }
        } finally {
            File.Delete(path);
        }
    }
}
