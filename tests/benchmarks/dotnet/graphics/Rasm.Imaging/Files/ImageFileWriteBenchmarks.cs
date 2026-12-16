using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Benchmarks.Files;

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public abstract class ImageFileWriteBenchmarks {
    private RecyclableMemoryStream? _stream;
    private Func<Stream, IO<Unit>>? _write;
    private ulong _expected;

    private protected abstract ImageFile Image { get; }

    [GlobalSetup(Target = nameof(EncodeImage))]
    public void PrepareWrite() {
        ImageFile image = Image;
        _write = stream => image.Write(FilesFixtures.Metadata, stream);
        _stream = FilesFixtures.Streams.GetStream();
        try {
            DigestValidator.Require(nameof(EncodeImage), EncodeImage() > 0);
            _expected = _stream.Digest(nameof(EncodeImage));
        } catch {
            _stream.Dispose();
            throw;
        }
    }

    [Benchmark]
    public long EncodeImage() => DigestValidator.Required(_stream).Rewritten(DigestValidator.Required(_write));

    [GlobalCleanup(Target = nameof(EncodeImage))]
    public void VerifyWrite() {
        using RecyclableMemoryStream stream = DigestValidator.Required(_stream);
        DigestValidator.RequireEqual(nameof(EncodeImage), _expected, stream.Digest(nameof(EncodeImage)));
    }
}
