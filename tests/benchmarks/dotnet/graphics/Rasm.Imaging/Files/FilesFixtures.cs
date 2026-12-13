using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Microsoft.IO;
using Rasm.Benchmarking;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Benchmarks.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FilesFixtures {

    // --- [INPUTS]

    private static readonly Seq<(Option<string> Name, ExrChannels Channels)> s_aovs = [
        (None, ExrChannels.Rgba), ("albedo", ExrChannels.Rgb), ("normal", ExrChannels.Xyz), ("depth", ExrChannels.Z), ("position", ExrChannels.Xyz),
    ];

    internal static FileMetadata Metadata { get; } = new("Rasm.Imaging.Benchmarks", DateTimeOffset.UnixEpoch, 72d, default);

    internal static PixelExtent Extent(int lines) => PixelExtent.Validated(lines * 16 / 9, lines).ThrowIfFail();

    internal static PixelFrame Frame(PixelExtent extent, uint seed) =>
        new(Point.Empty, extent, extent, block => ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed).CopyTo(MemoryMarshal.Cast<float, Vector4>(block)));

    internal static Seq<ExrLayer<PixelFrame>> Render(PixelExtent extent, int aovs) =>
        s_aovs.Take(aovs).Map((aov, index) => new ExrLayer<PixelFrame>(aov.Name, Frame(extent, (uint)(301 + index)), aov.Channels)).Strict();

    // --- [STREAMS]

    extension(RecyclableMemoryStream stream) {
        internal long Rewritten(Func<Stream, IO<Unit>> write) {
            stream.Position = 0L;
            stream.SetLength(0L);
            write(stream).Run();
            return stream.Length;
        }

        internal ulong Digest(string label) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan<byte>(stream.GetBuffer().AsSpan(0, (int)stream.Length)));
    }
}
