using CommunityToolkit.HighPerformance;
using DotNext.IO;
using Rasm.S3.Objects;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.S3.Transfers;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record UploadBody(long Length) {
    internal sealed record Local(long Length, Func<long, IO<Stream>> Open, Option<string> Path = default) : UploadBody(Length);

    internal sealed record Stored(ObjectMetadata Source) : UploadBody(Source.Blob.ByteCount);

    internal static Local Of(ReadOnlyMemory<byte> data)
        => new(data.Length, offset => useAsync(() => data[(int)offset..].AsStream()));

    private static Local Of(string path, long length)
        => new(length, offset => useAsync(Stream () => new FileStream(path, new FileStreamOptions {
            Mode = FileMode.Open, Access = FileAccess.Read, Share = FileShare.Read,
            Options = FileOptions.Asynchronous | FileOptions.SequentialScan,
        }) { Position = offset }), Some(path));

    internal static IO<T> Encode<T>(int threshold, DigestKind kind, Func<Stream, IO<Unit>> encode, Func<Local, ContentDigest, IO<T>> upload) {
        return IO.lift(() => Directory.CreateTempSubdirectory()).Using(
            folder => Buffered(Path.Join(folder.FullName, Path.GetRandomFileName())).Flatten(),
            static folder => IO.lift(() => folder.Delete(recursive: true)));

        IO<IO<T>> Buffered(string path)
            => threshold switch {
                0 => IO.lift(() => new FileStream(path, new FileStreamOptions {
                    Mode = FileMode.CreateNew, Access = FileAccess.ReadWrite, Share = FileShare.None,
                    BufferSize = 0, Options = FileOptions.Asynchronous | FileOptions.RandomAccess,
                })).Using(file => Written(file).Map(digest => upload(Of(path, file.Length), digest))),
                _ => IO.lift(() => new FileBufferingWriter(new FileBufferingWriter.Options { FileName = path, MemoryThreshold = threshold }))
                    .Using(writer => Written(writer).Bind(digest => writer.TryGetWrittenContent(out ReadOnlyMemory<byte> data, out string? spill)
                        ? upload(Of(data), digest).Map(IO.pure)
                        : IO.pure(upload(Of(spill, writer.Length), digest)))),
            };

        IO<ContentDigest> Written(Stream writer)
            => IO.lift(() => new DigestStream(writer, kind, leaveOpen: true)).Using(hashing => encode(hashing).Bind(_ => hashing.Finish()));
    }
}
