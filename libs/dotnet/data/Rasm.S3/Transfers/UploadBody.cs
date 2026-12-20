using CommunityToolkit.HighPerformance;
using DotNext.IO;
using Microsoft.Win32.SafeHandles;
using Rasm.S3.Objects;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.S3.Transfers;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record Local(long Length, Func<long, IO<Stream>> Open) : UploadBody(Length);

    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static Local Of(ReadOnlyMemory<byte> data)
        => new(data.Length, offset => useAsync(() => data[(int)offset..].AsStream()));

    internal static Local Of(SafeFileHandle file, long length)
        => new(length, offset => useAsync(Stream () => new FileWindow(file, offset, length - offset)));

    internal static IO<T> Encode<T>(int threshold, DigestKind kind, Func<Stream, IO<Unit>> encode, Func<Local, ContentDigest, IO<T>> upload) {
        return IO.lift(() => Directory.CreateTempSubdirectory()).Using(
            folder => Buffered(Path.Join(folder.FullName, Path.GetRandomFileName())),
            static folder => IO.lift(() => folder.Delete(recursive: true)));

        IO<T> Buffered(string path)
            => threshold switch {
                0 => IO.lift(() => new FileStream(path, new FileStreamOptions {
                    Mode = FileMode.CreateNew, Access = FileAccess.ReadWrite, Share = FileShare.None,
                    BufferSize = 0, Options = FileOptions.Asynchronous | FileOptions.RandomAccess,
                })).Using(file => Written(file).Bind(digest => FromFile(file.SafeFileHandle, file.Length, digest))),
                _ => IO.lift(() => new FileBufferingWriter(new FileBufferingWriter.Options { FileName = path, MemoryThreshold = threshold }))
                    .Using(writer => Written(writer).Bind(digest => FromBuffer(writer, digest))),
            };

        IO<ContentDigest> Written(Stream writer)
            => IO.lift(() => new DigestStream(writer, kind, leaveOpen: true)).Using(hashing => encode(hashing).Bind(_ => hashing.Finish()));

        IO<T> FromBuffer(FileBufferingWriter writer, ContentDigest digest)
            => writer.TryGetWrittenContent(out ReadOnlyMemory<byte> data, out string? path)
                ? upload(Of(data), digest)
                : IO.lift(() => File.OpenHandle(path, share: FileShare.ReadWrite | FileShare.Delete, options: FileOptions.Asynchronous | FileOptions.RandomAccess))
                    .Using(file => FromFile(file, writer.Length, digest), static file => IO.lift(file.Dispose));

        IO<T> FromFile(SafeFileHandle file, long length, ContentDigest digest) => upload(Of(file, length), digest);
    }
}

file sealed class FileWindow(SafeFileHandle file, long start, long length) : RandomAccessStream {
    public override bool CanRead => true;

    public override bool CanWrite => false;

    public override long Length => length;

    public override void Flush() => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    protected override int Read(Span<byte> buffer, long offset)
        => Available(offset, buffer.Length) is > 0 and var count ? RandomAccess.Read(file, buffer[..count], start + offset) : 0;

    protected override ValueTask<int> ReadAsync(Memory<byte> buffer, long offset, CancellationToken token)
        => (token.IsCancellationRequested, Available(offset, buffer.Length)) switch {
            (true, _) => ValueTask.FromCanceled<int>(token),
            (false, > 0 and var count) => RandomAccess.ReadAsync(file, buffer[..count], start + offset, token),
            (false, _) => ValueTask.FromResult(0),
        };

    protected override void Write(ReadOnlySpan<byte> buffer, long offset) => throw new NotSupportedException();

    protected override ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, long offset, CancellationToken token) => ValueTask.FromException(new NotSupportedException());

    private int Available(long position, int requested) => (int)long.Clamp(length - position, 0, requested);
}
