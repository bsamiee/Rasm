using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilesFixtures {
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
