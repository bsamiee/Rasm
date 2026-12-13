using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public abstract class ImageFileWriteBenchmarks {
    private readonly RecyclableMemoryStream _stream = ProceduralFixtures.Streams.GetStream();
    private Func<Stream, IO<Unit>>? _write;
    private ulong _expected;

    private protected abstract ImageFile Built();

    [GlobalSetup]
    public void Prepare() {
        ImageFile file = Built();
        _write = stream => file.Write(FilesFixtures.Metadata, stream);
        _expected = Encoded();
    }

    [Benchmark]
    public long Write() => _stream.Rewritten(ProceduralFixtures.Required(_write));

    [GlobalCleanup]
    public void Verify() {
        using RecyclableMemoryStream released = _stream;
        DigestValidator.RequireEqual(GetType().Name, _expected, Encoded());
    }

    private ulong Encoded() {
        Write();
        return _stream.Digest(GetType().Name);
    }
}
