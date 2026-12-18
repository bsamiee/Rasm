using Rasm.Imaging.Files;

namespace Rasm.Testing;

internal static class MetadataSamples {
    public static FileMetadata Studio { get; } = new("Studio", DateTimeOffset.UnixEpoch, 72d, Empty);
}
