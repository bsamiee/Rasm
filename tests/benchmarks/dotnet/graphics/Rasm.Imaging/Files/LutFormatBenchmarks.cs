using System.Buffers;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using TinyEXR;

namespace Rasm.Imaging.Benchmarks.Files;

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public class LutFormatBenchmarks {
    private RecyclableMemoryStream? _stream;
    private ColorTransform? _transform;
    private ReadOnlyMemory<byte> _source;
    private ulong _encoded;
    private ulong _decoded;

    [Params(33, 65)]
    public int Edge { get; init; }

    [ParamsSource(nameof(Formats))]
    public LutFormat Format { get; init; } = LutFormat.Cube;

    public static IEnumerable<LutFormat> Formats => [LutFormat.Cube, LutFormat.Clf, LutFormat.DirectDrawSurface];

    [GlobalSetup]
    public void Prepare() {
        _transform = LutFormat.Cube.Decode(CreateCubeLutBytes(Edge)).ThrowIfFail();
        _stream = FilesFixtures.Streams.GetStream();
        try {
            _ = Encode();
            _encoded = _stream.Digest(nameof(Encode));
            _source = _stream.GetReadOnlySequence().ToArray();
            Lut3D cube = Decode().Steps.OfType<ColorTransform.Cube>().Single().Lattice;
            Lut3D source = _transform.Steps.OfType<ColorTransform.Cube>().Single().Lattice;
            DigestValidator.RequireEqual(nameof(Edge), Edge, cube.Size);
            float tolerance = Format == LutFormat.DirectDrawSurface ? 1f / 512f : 1e-6f;
            DigestValidator.Require(nameof(Decode), Enumerable.Range(0, source.Data.Length).All(index => float.Abs(cube.Data[index] - source.Data[index]) <= tolerance));
            _decoded = DigestValidator.HashSpan(cube.Data);
        } catch {
            _stream.Dispose();
            throw;
        }
    }

    [Benchmark]
    public ColorTransform Decode() => Format.Decode(_source).ThrowIfFail();

    [Benchmark]
    public long Encode() => DigestValidator.Required(_stream).Rewritten(Format.Encode(DigestValidator.Required(_transform), Format.Key, FilesFixtures.Metadata).ThrowIfFail());

    [GlobalCleanup]
    public void Verify() {
        using RecyclableMemoryStream stream = DigestValidator.Required(_stream);
        DigestValidator.RequireEqual(nameof(Encode), _encoded, stream.Digest(nameof(Encode)));
        DigestValidator.RequireEqual(nameof(Decode), _decoded, DigestValidator.HashSpan(Decode().Steps.OfType<ColorTransform.Cube>().Single().Lattice.Data));
    }

    private static byte[] CreateCubeLutBytes(int edge) {
        ArgumentOutOfRangeException.ThrowIfLessThan(edge, 2);
        StringBuilder builder = new(checked(edge * edge * edge * 30));
        _ = builder.Append(CultureInfo.InvariantCulture, $"TITLE \"LUT_{edge}\"\nLUT_3D_SIZE {edge}\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n");
        float scale = 1f / (edge - 1);
        IEnumerable<string> rows = from b in Enumerable.Range(0, edge)
                                   let fb = b * scale
                                   from g in Enumerable.Range(0, edge)
                                   let fg = g * scale
                                   from r in Enumerable.Range(0, edge)
                                   let fr = r * scale
                                   let outR = float.Clamp(fr * 0.92f + fg * 0.06f + fb * 0.02f, 0f, 1f)
                                   let outG = float.Clamp(fr * 0.03f + fg * 0.94f + fb * 0.03f, 0f, 1f)
                                   let outB = float.Clamp(fr * 0.02f + fg * 0.05f + fb * 0.93f, 0f, 1f)
                                   select string.Create(CultureInfo.InvariantCulture, $"{outR:F6} {outG:F6} {outB:F6}\n");
        _ = builder.AppendJoin("", rows);
        return Encoding.UTF8.GetBytes(builder.ToString());
    }
}
