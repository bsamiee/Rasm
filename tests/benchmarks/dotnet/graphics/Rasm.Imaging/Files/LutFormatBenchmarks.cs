using System.Buffers;
using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LutCase(LutFormat Format, int Edge) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{Format.Key}-{Edge}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Files")]
public class LutFormatBenchmarks {
    private readonly RecyclableMemoryStream _stream = ProceduralFixtures.Streams.GetStream();
    private ColorTransform? _transform;
    private byte[] _source = [];
    private (ulong Decoded, ulong Encoded) _expected;

    [ParamsSource(nameof(Cases))]
    public LutCase Case { get; init; } = Cases().First();

    public static IEnumerable<LutCase> Cases()
        => [
            .. from format in Seq(LutFormat.Cube, LutFormat.Spi3d, LutFormat.Autodesk, LutFormat.Clf) from edge in Seq(17, 33, 65) select new LutCase(format, edge),
            .. from edge in Seq(16, 36, 64) select new LutCase(LutFormat.Hald, edge),
        ];

    [GlobalSetup]
    public void Prepare() {
        _transform = LutFormat.Cube.Decode(ProceduralFixtures.CreateCubeLutBytes(Case.Edge)).ThrowIfFail();
        Encode();
        _source = _stream.GetReadOnlySequence().ToArray();
        _expected = Digests();
    }

    [Benchmark]
    public ColorTransform Decode() => Case.Format.Decode(_source).ThrowIfFail();

    [Benchmark]
    public long Encode() => _stream.Rewritten(Case.Format.Encode(ProceduralFixtures.Required(_transform), Case.ToString(), FilesFixtures.Metadata).ThrowIfFail());

    [GlobalCleanup]
    public void Verify() {
        using RecyclableMemoryStream released = _stream;
        DigestValidator.RequireEqual(Case.ToString(), _expected, Digests());
    }

    private (ulong Decoded, ulong Encoded) Digests() {
        Encode();
        return (
            DigestValidator.RequireNonZeroDigest(Case.ToString(), Decode().Steps.OfType<ColorTransform.Cube>().Aggregate(0UL, static (digest, cube) => ulong.RotateLeft(digest, 7) ^ DigestValidator.HashSpan(cube.Lattice.Data))),
            _stream.Digest(Case.ToString()));
    }
}
