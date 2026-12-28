#if !WINDOWS

using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class ViewportCaptureTests(Fixtures fixtures) {
    private static IO<(RhinoView View, ViewportTarget Target, CameraView Camera)> Staged(RhinoDoc doc, Size size)
        => from view in SteppedScene.Shown(doc, size)
           let target = ViewportTarget.Of(view)
           from camera in CameraView.Read(doc, target)
           from sized in IO.lift(camera.Sized(size))
           select (view, target, sized);

    private static System.Drawing.Point Pixel(CameraView camera, Point3d point) {
        Point2d at = camera.Project(point).ThrowIfFail().Normalized;
        return new System.Drawing.Point((int)(at.X * camera.Pixels.Width), (int)(at.Y * camera.Pixels.Height));
    }

    [Fact]
    public async Task LightPassesOneAndIsTheSameWhateverGammaTheViewIsShownWith() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(230, 160))
            from lamp in use(static () => new Light { LightStyle = LightStyle.WorldDirectional, Direction = -Vector3d.ZAxis, Diffuse = Color.White, Intensity = 50d })
            from lit in Calls.Accepted(() => doc.Lights.Add(lamp) >= 0)
            let pixel = Pixel(staged.Camera, SteppedScene.OnBlock)
            from greens in Seq(1.4f, 2.2f).MapM(gamma => new ViewportCapture(staged.Target) { Cameras = [staged.Camera], Style = Some((Shown(gamma), Option<Guid>.None)) }
                .Whole(doc, tile => tile.Light((light, _) => light[pixel.Y, pixel.X].Y)))
            from compared in IO.lift(() => {
                Assert.True(greens[0] > 1f, string.Create(CultureInfo.InvariantCulture, $"The block sends {greens[0]}"));
                Assert.Equal(greens[0], greens[1], 1e-3f * greens[0]);
            })
            select unit));

        static DisplayModeDefinition Shown(float gamma)
            => new(nameof(ViewportCaptureTests), DisplayModeDescription.RenderedId) {
                Style = new ViewportStyle {
                    LinearWorkflow = new ViewportLinearWorkflow {
                        Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, InputColors = true, InputTextures = true, InputGamma = 2.2f, OutputImage = true, OutputGamma = gamma,
                    },
                },
            };
    }

    [Fact]
    public async Task WorkWaitingOnTheMainLoopRunsBetweenTwoTilesAndItsEditEndsTheCapture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await Expect.FailReasonAsync(RhinoHost.Native(
            Staged(doc, new Size(460, 320))
                .Bind(staged => new ViewportCapture(staged.Target) { Cameras = [staged.Camera], Mode = DisplayModeDescription.ShadedId, Tiles = new PictureTiles(new Size(230, 320)) { Border = 0 } }
                .Read(doc, _ => MainLoop.Post(IO.lift(() => ignore(doc.Objects.AddPoint(Point3d.Origin))))))), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ARayTracedCaptureRendersTheSamplesAskedForWhileTheViewStaysShaded() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(120, 80))
            from read in Seq(1, 64).MapM(samples => new ViewportCapture(staged.Target) { Cameras = [staged.Camera], Mode = DisplayModeDescription.RaytracedId, Samples = Some(samples) }
                .Whole(doc, tile => tile.Light((light, taken) => (Variation: Variation(light.ToArray()), Samples: taken, Mode: Viewports.Mode(staged.View.ActiveViewport)))))
            from compared in IO.lift(() => {
                Assert.Equal(Seq(Some(1), Some(64)), read.Map(static row => row.Samples));
                Assert.True(read[0].Variation > read[1].Variation, string.Create(CultureInfo.InvariantCulture, $"One sample varies by {read[0].Variation}, 64 samples by {read[1].Variation}"));
                Assert.All(read, static row => Assert.Equal(Some(DisplayModeDescription.ShadedId), row.Mode));
            }).OnMainThread
            select unit));

        static double Variation(Vector4[,] light)
            => (from y in Enumerable.Range(0, light.GetLength(0)) from x in Enumerable.Range(1, light.GetLength(1) - 1) select (double)float.Abs(light[y, x].Y - light[y, x - 1].Y)).Sum();
    }
}
#endif
