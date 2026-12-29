#if !WINDOWS

using System.Runtime.Versioning;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Widgets.Pictures;
using SkiaSharp;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class CameraFrameTests {

    [Fact]
    public Task ARetainedFrameKeepsItsTextureAfterItsSourceReleases()
        => RhinoHost.RunAsync(RhinoHost.Native(
            from renderer in use(MetalRenderer.Default)
            from size in IO.lift(static () => PixelExtent.Validated(23, 13))
            let shape = new TextureShape(size, MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead)
            from colors in use(SKColorSpace.CreateSrgb)
            from texture in use(IO.lift(() => renderer.Textures.Leased(shape)))
            from frame in use(() => new CameraFrame(texture.Texture, texture) { ColorSpace = Some(colors) })
            let allocation = texture.Texture.Handle
            from copy in use(() => frame.Retain().IfNone(static () => throw new InvalidOperationException("The retained camera frame was unavailable.")))
            from released in IO.lift(frame.Dispose)
            from meanwhile in use(IO.lift(() => renderer.Textures.Leased(shape)))
            from verified in IO.lift(() => {
                Assert.True(frame.Retain().IsNone);
                Assert.Equal(allocation, copy.Texture.Handle);
                Assert.Equal(Some(colors), copy.ColorSpace);
                Assert.NotEqual(allocation, meanwhile.Texture.Handle);
                copy.Dispose();
                Assert.True(texture.Retain().IsNone);
            })
            select unit));
}
#endif
