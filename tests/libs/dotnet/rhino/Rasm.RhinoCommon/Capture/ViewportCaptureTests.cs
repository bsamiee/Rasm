#if !WINDOWS
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class ViewportCaptureTests(Fixtures fixtures) {
    private static IO<(RhinoView View, ViewportTarget Target, CameraView Camera)> Staged(RhinoDoc doc, Size size)
        => from view in SteppedScene.Shown(doc, size)
           let target = (ViewportTarget)new ViewportTarget.Serial(view.RuntimeSerialNumber)
           from camera in new CameraSource.Port(target).Read(doc)
           from sized in IO.lift(camera.Sized(size))
           select (view, target, sized);

    private static System.Drawing.Point Pixel(CameraView camera, Point3d point) {
        Point2d at = camera.Project(point).ThrowIfFail().Normalized;
        return new System.Drawing.Point((int)(at.X * camera.Pixels.Width), (int)(at.Y * camera.Pixels.Height));
    }

    [Fact]
    public async Task DepthReadInTilesIsTheDistanceFromTheCameraToEachSurface() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(460, 320))
            let capture = new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.ShadedId) { Tiles = new PictureTiles(new Size(150, 110)) { Border = 8 } }
            from tiles in capture.Read(doc, static tile => tile.Depth(depths => (tile.Area, Depths: depths.ToArray())))
            from measured in IO.lift(() => {
                Assert.All([SteppedScene.OnBlock, SteppedScene.OnSlab], point => {
                    System.Drawing.Point pixel = Pixel(staged.Camera, point);
                    (Rectangle area, float[,] depths) = Assert.Single(tiles, tile => tile.Area.Contains(pixel));
                    Assert.Equal(staged.Camera.Pose.Frame.Origin.Z - point.Z, depths[pixel.Y - area.Y, pixel.X - area.X], doc.ModelAbsoluteTolerance);
                });
                Assert.Equal(float.PositiveInfinity, tiles[0].Depths[0, 0]);
            })
            select unit));
    }

    [Fact]
    public async Task LightPassesOneAndIsTheSameWhateverGammaTheViewIsShownWith() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(230, 160))
            from lamp in use(static () => new Light { LightStyle = LightStyle.WorldDirectional, Direction = -Vector3d.ZAxis, Diffuse = Color.White, Intensity = 50d })
            from lit in Calls.Accepted(() => doc.Lights.Add(lamp) >= 0)
            let pixel = Pixel(staged.Camera, SteppedScene.OnBlock)
            from greens in Seq(1.4f, 2.2f).MapM(gamma => new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.RenderedId) { Style = Some((Shown(gamma), Option<Guid>.None)) }
                .Whole(doc, tile => tile.Light((light, _) => light[pixel.Y, pixel.X].Y)))
            from compared in IO.lift(() => {
                Assert.True(greens[0] > 1f, $"The block sends {greens[0]}");
                Assert.Equal(greens[0], greens[1], 1e-3f * greens[0]);
            })
            select unit));

        static DisplayModeDefinition Shown(float gamma)
            => new(nameof(ViewportCaptureTests), DisplayModeDescription.RenderedId) {
                Style = new ViewportStyle {
                    Workflow = new ViewportWorkflow {
                        Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, Colors = true, Textures = true, InputGamma = 2.2f, FrameBuffer = true, OutputGamma = gamma,
                    },
                },
            };
    }

    [Fact]
    public async Task WorkWaitingOnTheMainLoopRunsBetweenTwoTilesAndItsEditEndsTheCapture() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await Expect.FailReasonAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(460, 320))
            from tiles in new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.ShadedId) { Tiles = new PictureTiles(new Size(230, 320)) { Border = 0 } }
                .Read(doc, _ => MainLoop.Post(IO.lift(() => ignore(doc.Objects.AddPoint(Point3d.Origin)))))
            select tiles), RhinoReason.Mismatched);
    }

    [Fact]
    public async Task ARayTracedCaptureRendersTheSamplesAskedForAndGivesTheViewItsOwnModeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(120, 80))
            from read in Seq(1, 64).MapM(samples => new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.RaytracedId) { Samples = Some(samples) }
                .Whole(doc, static tile => tile.Light(static (light, taken) => (Variation: Variation(light.ToArray()), Samples: taken))))
            from compared in IO.lift(() => {
                Assert.Equal(Seq(Some(1), Some(64)), read.Map(static row => row.Samples));
                Assert.True(read[0].Variation > read[1].Variation, $"One sample varies by {read[0].Variation}, 64 samples by {read[1].Variation}");
                Assert.Equal(Some(DisplayModeDescription.ShadedId), Viewports.Mode(staged.View.ActiveViewport));
            }).OnMainThread
            select unit));

        static double Variation(Vector4[,] light)
            => Enumerable.Range(0, light.GetLength(0)).Sum(y => Enumerable.Range(1, light.GetLength(1) - 1).Sum(x => (double)float.Abs(light[y, x].Y - light[y, x - 1].Y)));
    }
}
#endif
