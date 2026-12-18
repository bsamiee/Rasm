using BenchmarkDotNet.Attributes;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Files", CpuCounterDiagnoser.ProcessCounters)]
public abstract class CodecBenchmarks<TImage, TResult> : IDisposable where TImage : ImageFile where TResult : class {
    private RecyclableMemoryStream? _stream;
    private TemporaryFolder? _folder;
    private Func<Stream, IO<Unit>>? _write;
    private string? _path;
    private ulong _expected;

    private protected abstract TImage Image { get; }
    private protected string SavedPath => DigestValidator.Required(_path);
    public abstract TResult Read();
    private protected abstract void Validate(TImage image, TResult decoded);
    private protected abstract ulong Digest(TResult decoded);

    [GlobalSetup(Target = nameof(Write))]
    public void PrepareWrite() => Prepare(writing: true);

    [GlobalSetup(Target = nameof(Read))]
    public void PrepareRead() => Prepare(writing: false);

    private void Prepare(bool writing) {
        TImage image = Image;
        _write = stream => image.Write(EncodedStreams.Metadata, stream);
        _stream = EncodedStreams.Streams.GetStream();
        try {
            _folder = new TemporaryFolder(typeof(TImage).Name + "-");
            _path = Path.Join(_folder.FullName, nameof(ImageFile));
            DigestValidator.Require(nameof(Write), Write() > 0L);
            using (FileStream file = File.Create(_path))
                _stream.WriteTo(file);
            TResult decoded = Read();
            Validate(image, decoded);
            _expected = writing ? _stream.Digest(nameof(Write)) : Digest(decoded);
            using RecyclableMemoryStream? released = writing ? null : Interlocked.Exchange(ref _stream, value: null);
            _write = writing ? _write : null;
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public long Write() => DigestValidator.Required(_stream).Rewritten(DigestValidator.Required(_write));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(GetType().Name, _expected, _stream is { } stream ? stream.Digest(nameof(Write)) : Digest(Read()));
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using RecyclableMemoryStream? stream = disposing ? Interlocked.Exchange(ref _stream, value: null) : null;
        using TemporaryFolder? folder = disposing ? Interlocked.Exchange(ref _folder, value: null) : null;
    }

    private protected static bool Holds(PixelFrame source, PixelFrame decoded, OutputDepth depth, bool mask = false)
        => source.Window == decoded.Window && source.Extent == decoded.Extent
            && (depth == OutputDepth.Float32 && !mask
                ? source.Block.SequenceEqual(decoded.Block)
                : Enumerable.Range(0, source.Block.Length)
                    .Select(index => (Sample: mask && index % 4 is not 3 ? 0f : source.Block[index], Actual: decoded.Block[index]))
                    .All(pair => pair switch {
                        _ when depth == OutputDepth.UInt16 => float.Round(float.Clamp(pair.Sample, 0f, 1f) * ushort.MaxValue, MidpointRounding.AwayFromZero) is var code
                            && (pair.Actual == code / ushort.MaxValue || pair.Actual == code * (1f / ushort.MaxValue)),
                        _ when depth == OutputDepth.Float16 => pair.Actual == (float)(Half)pair.Sample,
                        _ => pair.Actual == pair.Sample,
                    }));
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
