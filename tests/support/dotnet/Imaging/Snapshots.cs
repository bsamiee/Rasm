using SkiaSharp;
using Xunit.Sdk;

namespace Rasm.Testing;

internal static class Snapshots {
    extension(SKSurface surface) {
        public SKImage Captured()
            => surface.Snapshot() is { } image ? image : throw FailException.ForFailure($"{nameof(SKSurface)}.{nameof(SKSurface.Snapshot)} returned no image");
    }
}
