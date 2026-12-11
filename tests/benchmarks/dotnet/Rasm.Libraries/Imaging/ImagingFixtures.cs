using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Libraries.Benchmarks.Imaging;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ImagingFixtures {
    internal static FileMetadata Metadata { get; } = new("Rasm.Libraries.Benchmarks", DateTimeOffset.UnixEpoch, 72d, Empty);

    internal static PixelFrame Frame(int width, int height, uint seed) {
        PixelExtent extent = PixelExtent.Validated(width, height).ThrowIfFail();
        Vector4[] plate = ProceduralFixtures.CreateHdrPlate(width, height, seed);
        plate[0] = new(0.75f, 0.5f, 1.25f, 0.5f);
        plate[^width] = new(-1f, 2f, 4f, 0f);
        plate[^1] = new(1.5f, -0.5f, 2f, 0.25f);
        return new PixelFrame(Point.Empty, extent, extent, block => plate.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));
    }
}
