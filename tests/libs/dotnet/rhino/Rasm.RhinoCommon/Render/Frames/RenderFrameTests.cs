#if !WINDOWS
using System.Drawing;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Frames;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class RenderFrameTests(Fixtures fixtures) {
    [Fact]
    public async Task ADeferredReadCannotReachAnOwnedWindowAfterItsScopeCloses() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        IO<Size> read = await RhinoHost.RunAsync(RhinoHost.Native(
            from camera in new CameraSource.Port(new ViewportTarget.Active()).Read(doc)
            from frame in RenderFrame.Create(doc, camera)
            let pending = frame.Size
            from size in pending
            from live in IO.lift(() => Assert.Equal(camera.Pixels, size))
            select pending));

        Fault<RhinoReason> closed = await Expect.FailReasonAsync(read, RhinoReason.Unavailable);
        Assert.Equal(typeof(RenderFrame), closed.Subject);
    }
}
#endif
