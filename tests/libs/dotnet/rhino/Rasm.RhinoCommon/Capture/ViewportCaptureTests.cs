#if !WINDOWS
using System.Drawing;
using System.Numerics;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Capture;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Capture;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class ViewportCaptureTests(Fixtures fixtures) {
    private static readonly Point3d s_front = new(3, 2, 4);
    private static readonly Point3d s_back = new(-3, -2, 1);

    [Fact]
    public async Task DepthReadInTilesIsTheDistanceFromTheCameraToEachSurface() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(460, 320))
            let capture = new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.ShadedId) { Tiles = new PictureTiles(new Size(150, 110)) { Border = 8 } }
            from tiles in capture.Read(doc, static tile => tile.Depth(depths => (tile.Area, Depths: depths.ToArray())))
            from measured in IO.lift(() => {
                Assert.All([s_front, s_back], point => {
                    System.Drawing.Point pixel = Pixel(staged.Camera, point);
                    (Rectangle area, float[,] depths) = Assert.Single(tiles, tile => tile.Area.Contains(pixel));
                    Assert.Equal(staged.Camera.Pose.Frame.Origin.Z - point.Z, depths[pixel.Y - area.Y, pixel.X - area.X], doc.ModelAbsoluteTolerance);
                });
                Assert.Equal(float.PositiveInfinity, tiles[0].Depths[0, 0]);
            })
            select unit));
    }

    [Fact]
    public async Task LinearLightStaysTheSameWhenTheViewIsShownWithAnotherGamma() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(230, 160))
            let pixel = Pixel(staged.Camera, s_front)
            from read in Seq(1.4f, 2.2f).MapM(gamma => new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.RenderedId) { Style = Some<CaptureStyle>(Shown(gamma)) }
                .Whole(doc, tile =>
                    from code in tile.Picture((picture, tone) => (Code: picture.Row(pixel.Y)[pixel.X * 4 + 1], tone.Gamma))
                    from light in tile.Light((samples, tone) => (Sample: samples[pixel.Y, pixel.X], Tone: tone))
                    select (code.Code, code.Gamma, Green: light.Sample.Y, Alpha: light.Sample.W, light.Tone)))
            from compared in IO.lift(() => {
                Assert.All(read, (row, index) => {
                    Assert.Equal(index is 0 ? 1.4d : 2.2d, Assert.Single(row.Gamma.ToSeq()), 5);
                    Assert.Equal(new CapturedTone(8) { Gamma = Some(1d), Exposure = Some(1d) }, row.Tone);
                    Assert.InRange(row.Green, 0.02f, 0.98f);
                    Assert.Equal(1f, row.Alpha);
                });
                Assert.NotEqual(read[0].Code, read[1].Code);
                Assert.Equal(read[0].Green, read[1].Green, 2.2f / byte.MaxValue);
            })
            select unit));

        static CaptureStyle Shown(float gamma)
            => new CaptureStyle.Defined(new DisplayModeDefinition(nameof(ViewportCaptureTests), DisplayModeDescription.RenderedId) {
                Style = new ViewportStyle {
                    Workflow = new ViewportWorkflow {
                        Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, Colors = true, Textures = true, InputGamma = 2.2f, FrameBuffer = true, OutputGamma = gamma,
                    },
                },
            });
    }

    [Fact]
    public async Task ARayTracedCaptureRendersTheSamplesAskedForAndGivesTheViewItsOwnModeBack() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from staged in Staged(doc, new Size(120, 80))
            from read in Seq(1, 64).MapM(samples => new ViewportCapture(staged.Target, staged.Camera, DisplayModeDescription.RaytracedId) { Samples = Some(samples) }
                .Whole(doc, static tile => tile.Light(static (light, tone) => (Variation: Variation(light.ToArray()), Tone: tone))))
            from compared in IO.lift(() => {
                Assert.Equal(Seq(1, 64).Map(static samples => new CapturedTone(32) { Gamma = Some(1d), Exposure = Some(1d), Samples = Some(samples) }), read.Map(static row => row.Tone));
                Assert.True(read[0].Variation > read[1].Variation, $"One sample varies by {read[0].Variation}, 64 samples by {read[1].Variation}");
                Assert.Equal(Some(DisplayModeDescription.ShadedId), Viewports.Mode(staged.View.ActiveViewport));
            }).OnMainThread
            select unit));

        static double Variation(Vector4[,] light)
            => Enumerable.Range(0, light.GetLength(0)).Sum(y => Enumerable.Range(1, light.GetLength(1) - 1).Sum(x => (double)float.Abs(light[y, x].Y - light[y, x - 1].Y)));
    }

    // --- [FIXTURES]

    private static System.Drawing.Point Pixel(CameraView camera, Point3d point) {
        Point2d at = camera.Project(point).ThrowIfFail().Normalized;
        return new System.Drawing.Point((int)(at.X * camera.Pixels.Width), (int)(at.Y * camera.Pixels.Height));
    }

    private static IO<(RhinoView View, ViewportTarget Target, CameraView Camera)> Staged(RhinoDoc doc, Size size)
        => from block in use(static () => Brep.CreateFromBox(new BoundingBox(new Point3d(1, 1, 2), new Point3d(5, 3, 4))))
           from slab in use(static () => Brep.CreateFromBox(new BoundingBox(new Point3d(-8, -6, 0), new Point3d(8, 6, 1))))
           from clay in use(static () => new Material { DiffuseColor = Color.FromArgb(110, 110, 110) })
           from view in RhinoHost.View(doc, nameof(ViewportCaptureTests), DefinedViewportProjection.Top, size)
           let port = view.ActiveViewport
           from shaded in use(Calls.Of(static () => DisplayModeDescription.GetDisplayMode(DisplayModeDescription.ShadedId)))
           from drawn in IO.lift(() => {
               using ObjectAttributes painted = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject, MaterialIndex = doc.Materials.Add(clay) };
               Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(block, painted));
               Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(slab, painted));
               port.DisplayMode = shaded;
               port.ConstructionGridVisible = false;
               port.ConstructionAxesVisible = false;
               port.WorldAxesVisible = false;
               Assert.True(port.ZoomBoundingBox(new BoundingBox(new Point3d(-8, -6, 0), new Point3d(8, 6, 4))));
               view.Redraw();
           })
           from settled in MainLoop.Turn
           let target = (ViewportTarget)new ViewportTarget.Serial(view.RuntimeSerialNumber)
           from camera in new CameraSource.Port(target).Read(doc)
           from sized in IO.lift(camera.Sized(size))
           select (view, target, sized);
}

#endif
