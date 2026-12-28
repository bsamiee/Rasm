using System.Numerics;
using System.Text;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Vectors;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SvgFileTests {
    private static IO<VectorDrawing> Read(string content)
        => SvgFile.Read(Encoding.UTF8.GetBytes($"""<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">{content}</svg>"""), "drawing.svg");

    private static async Task<(VectorDrawing.Shape Shape, Matrix3x2 Placement, Seq<VectorMask> Masks)> OnlyAsync(string content) {
        return Assert.Single(Shapes(await Read(content).RunAsync(TestContext.Current.CancellationToken), Matrix3x2.Identity, []));

        static Seq<(VectorDrawing.Shape Shape, Matrix3x2 Placement, Seq<VectorMask> Masks)> Shapes(VectorDrawing drawing, Matrix3x2 around, Seq<VectorMask> masks) {
            Matrix3x2 placement = drawing.Transform * around;
            Seq<VectorMask> through = masks + drawing.Mask.ToSeq();
            return drawing switch {
                VectorDrawing.Shape shape => [(shape, placement, through)],
                VectorDrawing.Group group => group.Drawings.Bind(inner => Shapes(inner, placement, through)),
            };
        }
    }

    private static UnitsNet.Length Pixels(double count) => UnitsNet.Length.FromInches(count / 96d);

    [Fact]
    public async Task AGroupPlacesAClippedShapeWithItsGradient() {
        (VectorDrawing.Shape shape, Matrix3x2 placement, Seq<VectorMask> masks) = await OnlyAsync("""
            <linearGradient id="g" gradientUnits="userSpaceOnUse" x1="1" x2="9" spreadMethod="reflect"><stop stop-color="#f00"/><stop offset=".25" stop-color="#00f" stop-opacity=".2"/></linearGradient>
            <clipPath id="c"><circle cx="5" cy="4" r="3"/></clipPath>
            <g transform="translate(20 30) scale(2)"><path d="M0 0H10V10Z" fill="url(#g)" fill-rule="evenodd" clip-path="url(#c)"/></g>
            """);

        Expect.Close(new Vector2(40f, 50f), Vector2.Transform(new Vector2(10f), placement), 1e-4d);
        VectorInk.Fill fill = Assert.IsType<VectorInk.Fill>(Assert.Single(shape.Inks));
        VectorPaint.Linear linear = Assert.IsType<VectorPaint.Linear>(fill.Paint);
        Assert.Equal((VectorFillRule.EvenOdd, WrapMode.Mirror), (fill.Rule, linear.Wrap));
        Assert.Equal((new Complex(1d, 0d), new Complex(9d, 0d)), (linear.Start, linear.End));
        Expect.Close([0f, 0.25f], [.. linear.Ramp.Stops.Map(static stop => (float)stop.At)], 1e-6f);
        Expect.Close([1f, 0.2f], [.. linear.Ramp.Stops.Map(static stop => (float)stop.Color.Alpha.A)], 1e-6f);
        (Complex low, Complex high) = Assert.IsType<VectorDrawing.Shape>(Assert.Single(Assert.IsType<VectorDrawing.Group>(masks[^1].Drawing).Drawings)).Path.Bounds.IfNone(default((Complex, Complex)));
        Expect.Close(new Complex(2d, 1d), low, 1e-5d);
        Expect.Close(new Complex(8d, 7d), high, 1e-5d);
    }

    [Theory]
    [InlineData("", VectorMeasure.Drawing)]
    [InlineData("vector-effect=\"non-scaling-stroke\"", VectorMeasure.Sheet)]
    public async Task AnOddDashListRunsTwiceAndKeepsItsMeasure(string effect, VectorMeasure measure) {
        VectorInk.Stroke stroke = Assert.IsType<VectorInk.Stroke>(Assert.Single(
            (await OnlyAsync($"""<path d="M0 0H50" fill="none" stroke="#000" stroke-width="2" stroke-dasharray="4 1 3" {effect}/>""")).Shape.Inks));

        Assert.Equal(measure, stroke.Measure);
        Expect.Close([2f, 4f, -1f, 3f, -4f, 1f, -3f], [.. stroke.Width.Cons(stroke.Dashes).Map(static length => (float)(length / Pixels(1d)).ToDouble())], 1e-4f);
    }

    [Fact]
    public async Task OpacityOfAGroupHoldsForItsShapesTogether() {
        VectorDrawing drawing = await Read("""<g opacity=".5"><path d="M0 0H9V9Z"/><path d="M0 0H9V9Z"/></g>""").RunAsync(TestContext.Current.CancellationToken);

        VectorDrawing.Group faded = Assert.Single(Groups(drawing).Filter(static group => group.Opacity < 1f));
        Assert.True(faded.Isolated);
        Assert.Equal(2, faded.Drawings.Count);

        static Seq<VectorDrawing.Group> Groups(VectorDrawing drawing) => drawing is VectorDrawing.Group group ? group.Cons(group.Drawings.Bind(Groups)) : [];
    }

    [Fact]
    public async Task LiveTextIsRefusedByNameInPlaceOfLeftOut()
        => Assert.Contains("title", (await Expect.FailReasonAsync(Read("""<text id="title" x="5" y="20">Aa</text>"""), ImagingReason.Unsupported)).Message, StringComparison.Ordinal);
}
