#if !WINDOWS
using System.Runtime.Versioning;
using Metal;
using ObjCRuntime;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Widgets;
using SkiaSharp;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Widgets;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class CameraFrameTests {

    [Fact]
    public Task ARetainedFrameKeepsItsTextureOutOfThePoolUntilItsLastCopyReleases()
        => RhinoHost.RunAsync(RhinoHost.Native(IO.lift(() => {
            TexturePool pool = PassEncoder.Default.Run().Textures;
            TextureShape shape = new(PixelExtent.Validated(23, 13).ThrowIfFail(), MTLPixelFormat.RGBA8Unorm, MTLTextureUsage.ShaderRead);
            using SKColorSpace colors = SKColorSpace.CreateSrgb();
            CameraFrame frame = new(pool.Mapped(shape).ThrowIfFail()) { ColorSpace = Some(colors) };
            NativeHandle allocation = frame.Texture.Texture.Handle;
            Option<CameraFrame> kept = frame.Retain();
            frame.Dispose();
            Assert.True(frame.Retain().IsNone);
            Assert.True(kept.Exists(copy => copy.Texture.Texture.Handle == allocation && copy.ColorSpace == frame.ColorSpace && !ReferenceEquals(copy.Texture, frame.Texture)));
            using TextureLease meanwhile = pool.Mapped(shape).ThrowIfFail();
            Assert.NotEqual(allocation, meanwhile.Texture.Handle);
            kept.Iter(static copy => copy.Dispose());
            Assert.True(kept.Bind(static copy => copy.Retain()).IsNone);
            using TextureLease reused = pool.Mapped(shape).ThrowIfFail();
            Assert.Equal(allocation, reused.Texture.Handle);
        })));
}
#endif
