using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Display.Drawing;

namespace Rasm.RhinoCommon.Render.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class PixelUploads {
    extension(PixelView view) {
        public Fin<TextureLease> Upload(TexturePool textures)
            => textures.Leased(new TextureShape(PixelExtent.Validated(view.Size.Width, view.Size.Height).ThrowIfFail(), view.Format.Map(
                rgba32f: MTLPixelFormat.RGBA32Float, rgba16f: MTLPixelFormat.RGBA16Float,
                rgba8: MTLPixelFormat.RGBA8Unorm, bgra8: MTLPixelFormat.BGRA8Unorm), MTLTextureUsage.ShaderRead),
                view.Bytes.AsSpan2D(0, view.Size.Height, view.Size.Width * view.Format.Bytes, view.Stride - view.Size.Width * view.Format.Bytes), view.BottomUp);
    }
}
