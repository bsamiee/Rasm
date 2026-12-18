using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;
using Rasm.Testing;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public abstract class CodecBenchmarks : IDisposable {
    private RecyclableMemoryStream? _stream;
    private TemporaryFolder? _folder;
    private Func<Stream, IO<Unit>>? _write;
    private string? _path;
    private ulong _expected;

    private protected abstract ImageFile Image { get; }

    private protected string SavedPath => DigestValidator.Required(_path);

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using RecyclableMemoryStream? stream = disposing ? Interlocked.Exchange(ref _stream, value: null) : null;
        using TemporaryFolder? folder = disposing ? Interlocked.Exchange(ref _folder, value: null) : null;
    }

    private protected void PrepareStream(string label) {
        ImageFile image = Image;
        _write = stream => image.Write(EncodedStreams.Metadata, stream);
        _stream = EncodedStreams.Streams.GetStream();
        try {
            DigestValidator.Require(label, WriteStream() > 0L);
            _expected = _stream.Digest(label);
        } catch {
            Dispose();
            throw;
        }
    }

    private protected long WriteStream() => DigestValidator.Required(_stream).Rewritten(DigestValidator.Required(_write));

    private protected void VerifyStream(string label) {
        try {
            DigestValidator.RequireEqual(label, _expected, DigestValidator.Required(_stream).Digest(label));
        } finally {
            Dispose();
        }
    }

    private protected void Save(ImageFile image, string name) {
        TemporaryFolder folder = new();
        _folder = folder;
        _path = Path.Join(folder.Root.FullName, name);
        using FileStream stream = File.Create(_path);
        image.Write(EncodedStreams.Metadata, stream).Run();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EncodedStreams {
    internal static FileMetadata Metadata { get; } = new(nameof(ImageFile), DateTimeOffset.UnixEpoch, 72d, default);

    internal static RecyclableMemoryStreamManager Streams { get; } = new();

    extension(RecyclableMemoryStream stream) {
        internal long Rewritten(Func<Stream, IO<Unit>> write) {
            stream.SetLength(0L);
            write(stream).Run();
            return stream.Length;
        }

        internal ulong Digest(string label) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSequence(stream.GetReadOnlySequence()));
    }
}
