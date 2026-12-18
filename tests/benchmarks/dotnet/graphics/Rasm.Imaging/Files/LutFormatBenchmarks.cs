using System.Buffers;
using System.Collections.Generic;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using TinyEXR;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [SERVICES] ------------------------------------------------------------------------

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
            float tolerance = Format == LutFormat.DirectDrawSurface ? 1f / 512f : Format == LutFormat.Autodesk ? 1f / 4095f : 1e-6f;
            DigestValidator.Require(
                nameof(Decode),
                Enumerable.Range(0, source.Data.Length).All(index => float.Abs(cube.Data[index] - source.Data[index]) <= tolerance));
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
