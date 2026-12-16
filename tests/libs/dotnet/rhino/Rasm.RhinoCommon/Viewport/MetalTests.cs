#if !WINDOWS
using System.Drawing;
using System.Globalization;
using System.Runtime.Versioning;
using Metal;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Depth;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class MetalTests(Fixtures fixtures) {

    // --- [CAPTURE]

    [Fact]
    public async Task TheNearMeshOccludesTheFarMeshInColorAndDepth() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(IO.lift(() => {
            RhinoView view = Assert.IsType<RhinoView>(doc.Views.Add(nameof(MetalTests), DefinedViewportProjection.Top, new Rectangle(0, 0, 240, 180), floating: true));
            using RhinoViewport port = view.MainViewport;
            using Mesh near = Colored(new Interval(0, 4), new Interval(0, 4), 2, Color.Red);
            using Mesh far = Colored(new Interval(-4, 4), new Interval(-4, 4), 0, Color.Blue);
            BoundingBox bounds = new(new Point3d(-5, -5, -1), new Point3d(5, 5, 3));
            Assert.True(port.ZoomBoundingBox(bounds));
            EventHandler<CalculateBoundingBoxEventArgs> include = (_, args) =>
                Conversions.Present(args.RhinoDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, args).Iter(held => held.IncludeBoundingBox(bounds));
            DisplayPipeline.CalculateBoundingBox += include;
            try {
                Rectangle region = new(70, 25, 120, 110);
                ((Color Top, Color Left, Color Bottom) colors, (double Top, double Left, double Bottom, double Min, double Max) depths) = Capture(doc, view, near, far, region, new Size(240, 180));
                Assert.True(colors.Top.R > colors.Top.B && colors.Left.B > colors.Left.R && colors.Bottom.B > colors.Bottom.R, $"First capture colors {colors}");
                Assert.InRange(depths.Top, 0d, 1d);
                Assert.InRange(depths.Left, 0d, 1d);
                Assert.True(depths.Top < depths.Left, string.Create(CultureInfo.InvariantCulture, $"First capture top depth {depths.Top}, left {depths.Left}, bottom {depths.Bottom}"));
                Assert.Equal(depths.Left, depths.Bottom, precision: 5);
                Assert.Equal(depths.Top, depths.Min, precision: 5);
                Assert.Equal(depths.Left, depths.Max, precision: 5);

                Assert.True(near.Transform(Transform.Translation(0, -4, 1)));
                Assert.True(far.Transform(Transform.Translation(0, 0, -1)));
                (colors, depths) = Capture(doc, view, near, far, region, new Size(260, 200));
                Assert.True(colors.Top.B > colors.Top.R && colors.Left.B > colors.Left.R && colors.Bottom.R > colors.Bottom.B, $"Second capture colors {colors}");
                Assert.True(depths.Bottom < depths.Left, string.Create(CultureInfo.InvariantCulture, $"Second capture top depth {depths.Top}, left {depths.Left}, bottom {depths.Bottom}"));
                Assert.Equal(depths.Left, depths.Top, precision: 5);
                Assert.Equal(depths.Bottom, depths.Min, precision: 5);
                Assert.Equal(depths.Left, depths.Max, precision: 5);
            } finally {
                DisplayPipeline.CalculateBoundingBox -= include;
            }
        })));
    }

    private static ((Color Top, Color Left, Color Bottom) Colors, (double Top, double Left, double Bottom, double Min, double Max) Depths) Capture(RhinoDoc doc, RhinoView view, Mesh near, Mesh far, Rectangle region, Size pixels) {
        Atom<Option<Rectangle>> samples = Atom(Option<Rectangle>.None);
        EventHandler<DrawEventArgs> draw = (_, raised) => {
            Option<Rectangle> drawn = Conversions.Present(raised.RhinoDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber && raised.Display.FrameSize == pixels, raised).Map(args => {
                using IMTLCommandQueue queue = Session.Run(MetalFrame.Read(args.Display, doc.ModelAbsoluteTolerance).Map(static frame => frame.Queue)).ThrowIfFail().IfNone(static () => throw new InvalidOperationException("Rhino did not expose a Metal command queue"));
                args.Display.PushDepthTesting(enable: false);
                args.Display.PushDepthWriting(enable: false);
                try {
                    DrawState.Around([new DrawState.Testing(Enabled: true), new DrawState.Writing(Enabled: true)], pipeline => {
                        pipeline.DrawMeshFalseColors(near);
                        pipeline.DrawMeshFalseColors(far);
                    })(args.Display);
                } finally {
                    args.Display.PopDepthWriting();
                    args.Display.PopDepthTesting();
                }

                using RhinoViewport viewport = args.Viewport;
                return Samples(viewport);
            });
            _ = samples.Swap(held => drawn | held);
        };
        DisplayPipeline.PostDrawObjects += draw;
        try {
            return Session.Run(DepthReading.Read(doc, new DepthSource.Drawn(new ViewportTarget.Serial(view.RuntimeSerialNumber), Some(pixels), Some(region)), reading =>
                from color in reading.Picture
                from depths in reading.Depths
                from range in reading.Range
                from read in IO.lift(() => {
                    Bitmap bitmap = color.IfNone(static () => throw new InvalidOperationException("The drawn depth reading holds no color"));
                    (int _, double near, double far) = range.IfNone(static () => throw new InvalidOperationException("The drawn depth reading holds no hit"));
                    Rectangle drawn = Assert.Single(samples.Value.ToSeq());
                    Assert.Equal(pixels, bitmap.Size);
                    Assert.Equal((region.Width, region.Height), (depths.Width, depths.Height));
                    Assert.True(!drawn.IsEmpty && region.Contains(drawn), $"Samples {drawn} must lie within depth region {region}");
                    int top = drawn.Top - region.Top;
                    int bottom = drawn.Bottom - 1 - region.Top;
                    int left = drawn.Left - region.Left;
                    int right = drawn.Right - 1 - region.Left;
                    return ((bitmap.GetPixel(drawn.Right - 1, drawn.Top), bitmap.GetPixel(drawn.Left, drawn.Top), bitmap.GetPixel(drawn.Right - 1, drawn.Bottom - 1)),
                            (depths.Span[top, right], depths.Span[top, left], depths.Span[bottom, right], near, far));
                })
                select read)).ThrowIfFail();
        } finally {
            DisplayPipeline.PostDrawObjects -= draw;
        }
    }

    // --- [INPUTS]

    private static Rectangle Samples(RhinoViewport viewport) {
        Point2d nearPixel = viewport.WorldToClient(new Point3d(0.25, 1, 2));
        Point2d leftPixel = viewport.WorldToClient(new Point3d(-2, 1, 0));
        Point2d bottomPixel = viewport.WorldToClient(new Point3d(0.25, -1, 0));
        return Rectangle.FromLTRB((int)leftPixel.X, (int)nearPixel.Y, (int)nearPixel.X + 1, (int)bottomPixel.Y + 1);
    }

    private static Mesh Colored(Interval horizontal, Interval vertical, double depth, Color color) {
        Plane plane = new(new Point3d(0, 0, depth), Vector3d.ZAxis);
        Mesh mesh = Mesh.CreateFromPlane(plane, horizontal, vertical, 1, 1);
        mesh.VertexColors.CreateMonotoneMesh(color);
        return mesh;
    }
}
#endif
