using System.Buffers;
using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Quantization;
using TinyEXR;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class LutFormatBenchmarks {
    private RecyclableMemoryStream? _stream;
    private ColorTransform? _transform;
    private ReadOnlyMemory<byte> _source;
    private ulong _encoded;
    private ulong _decoded;

    [Params(17, 33, 65)]
    public int Edge { get; init; }

    [ParamsSource(nameof(Formats))]
    public LutFormat Format { get; init; } = LutFormat.Cube;

    public static IEnumerable<LutFormat> Formats => [LutFormat.Cube, LutFormat.Autodesk, LutFormat.Clf, LutFormat.DirectDrawSurface];

    [GlobalSetup]
    public void Prepare() {
        int count = checked(Edge * Edge * Edge);
        float scale = 1f / (Edge - 1);
        float[] samples = [.. Enumerable.Range(0, count).SelectMany(IEnumerable<float> (index) => {
            (int b, int plane) = int.DivRem(index, Edge * Edge);
            (int g, int r) = int.DivRem(plane, Edge);
            (float fr, float fg, float fb) = (r * scale, g * scale, b * scale);
            return [
                float.Clamp(fr * 0.92f + fg * 0.06f + fb * 0.02f, 0f, 1f),
                float.Clamp(fr * 0.03f + fg * 0.94f + fb * 0.03f, 0f, 1f),
                float.Clamp(fr * 0.02f + fg * 0.05f + fb * 0.93f, 0f, 1f),
            ];
        })];
        Lut3D source = Lut3D.From(Edge, samples, Vector3.Zero, Vector3.One).ThrowIfFail();
        _transform = new ColorTransform.Cube(source, LutInterpolation.Tetrahedral);
        _stream = EncodedStreams.Streams.GetStream();
        try {
            DigestValidator.Require(nameof(Encode), Encode() > 0L);
            _encoded = _stream.Digest(nameof(Encode));
            _source = _stream.GetReadOnlySequence().ToArray();
            Lut3D cube = Decode().Steps.OfType<ColorTransform.Cube>().Single().Lattice;
            DigestValidator.RequireEqual(nameof(Edge), Edge, cube.Size);
            float maximum = OutputDepth.UInt12.Levels.IfNone(static () => throw new InvalidOperationException(nameof(OutputDepth.UInt12))).MaxCode;
            DigestValidator.Require(nameof(Decode), Format == LutFormat.Autodesk
                ? Enumerable.Range(0, samples.Length).All(index =>
                    cube.Data[index] == float.Round(samples[index] * maximum, MidpointRounding.AwayFromZero) * (1f / maximum))
                : Format == LutFormat.DirectDrawSurface
                ? Enumerable.Range(0, count).All(index => {
                    int start = 3 * index;
                    float peak = float.Max(samples[start], float.Max(samples[start + 1], samples[start + 2]));
                    int exponent = Enumerable.Range(-24, 32).First(power => float.Floor(float.ScaleB(peak, -power) + 0.5f) < 1 << 9);
                    return Enumerable.Range(start, 3).All(at => cube.Data[at] == float.ScaleB(float.Floor(float.ScaleB(samples[at], -exponent) + 0.5f), exponent));
                })
                : cube.Data.SequenceEqual(samples));
            _decoded = DigestValidator.RequireNonZeroDigest(nameof(Decode), DigestValidator.HashSpan(cube.Data));
        } catch {
            _stream.Dispose();
            throw;
        }
    }

    [Benchmark]
    public ColorTransform Decode() => Format.Decode(_source).ThrowIfFail();

    [Benchmark]
    public long Encode() => DigestValidator.Required(_stream).Rewritten(Format.Encode(DigestValidator.Required(_transform), Format.Key, EncodedStreams.Metadata).ThrowIfFail());

    [GlobalCleanup]
    public void Verify() {
        using RecyclableMemoryStream stream = DigestValidator.Required(_stream);
        DigestValidator.RequireEqual(nameof(Encode), _encoded, stream.Digest(nameof(Encode)));
        DigestValidator.RequireEqual(
            nameof(Decode),
            _decoded,
            DigestValidator.HashSpan(Decode().Steps.OfType<ColorTransform.Cube>().Single().Lattice.Data));
    }
}
