using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Capture;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class ViewTileImaging {
    extension(ViewTile tile) {
        public IO<(PixelFrame Frame, CapturedTone Tone)> Frame(Gamut gamut)
            => from size in IO.lift(PixelExtent.Validated(tile.Area.Width, tile.Area.Height))
               from extent in IO.lift(PixelExtent.Validated(tile.FrameSize.Width, tile.FrameSize.Height))
               from read in tile.Light(static (light, tone) => (Samples: light.ToArray(), Tone: tone))
               let alpha = read.Tone.BitDepth is 32 ? AlphaConvention.Associated : AlphaConvention.Straight
               select (new PixelFrame(tile.Area.Location, size, extent, new PixelContent.Colors(alpha, ColorEncoding.Linear(gamut)),
                   block => read.Samples.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))), read.Tone);
    }
}
