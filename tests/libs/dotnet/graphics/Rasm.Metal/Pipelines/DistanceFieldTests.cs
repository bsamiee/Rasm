using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Tests.Pipelines;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DistanceFieldTests {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(48, 32).ThrowIfFail();
    private static readonly FieldPlacement s_place = new(new UnitPoint(Fraction.Clamped(20.3f / 48f), Fraction.Clamped(14.6f / 32f)), Angle.FromDegrees(25d));
    private static readonly Matrix3x2 s_frame = s_place.Frame(s_extent);

    private static DistanceField Disc(Vector2 center, float radius)
        => new DistanceField.Placed(new DistanceField.Shape(ShapePrimitive.Default with { Kind = ShapeKind.Ellipse }, new Vector2(radius)), center, Angle.Zero);

    private static Vector2 Home(Vector2 point, Vector2 along, Vector2 up, Vector2 middle)
        => point - Enumerable.Range(-12, 25).SelectMany(column => Enumerable.Range(-12, 25).Select(row => column * along + row * up)).MinBy(step => Vector2.Distance(point, middle + step));

    private static void Shows(DistanceField field, Func<Vector2, float> expected) {
        PixelFrame drawn = TestHost.Renderer.Rendered(field.Drawn(s_place, s_extent).ThrowIfFail().Measured(s_extent)).Run();

        Expect.Close([.. Enumerable.Range(0, s_extent.Width * s_extent.Height)
                .Select(index => expected(Vector2.Transform(new Vector2((index % s_extent.Width) + 0.5f, (index / s_extent.Width) + 0.5f), s_frame)))],
            [.. drawn.View.Span.ToArray().Select(static pixel => pixel.X)], 1e-3f);
    }

    [Fact]
    public void AnOutlineOfRepeatedDiscsReadsTheNearestCopyInATurnedFrame() {
        (Vector2 along, Vector2 up, Vector2 middle) = (new(0.5f, 0.03f), new(0.21f, 0.47f), new(0.061f, -0.087f));

        Shows(new DistanceField.Outlined(new DistanceField.Repeated(Disc(middle, 0.11f), along, up, middle), 0.04f),
            point => float.Abs(Vector2.Distance(Home(point, along, up, middle), middle) - 0.11f) - 0.02f);
    }

    [Fact]
    public void ACopyHoldsRepeatedMarksAndAShapeOfItsOwn() {
        (Vector2 along, Vector2 up) = (new(0.72f, 0.05f), new(-0.11f, 0.64f));
        (Vector2 across, Vector2 row, Vector2 badge) = (new(0.17f, 0.013f), Vector2.Zero, new(0.09f, 0.16f));
        DistanceField marks = new DistanceField.Repeated(Disc(Vector2.Zero, 0.03f), across, row);

        Shows(new DistanceField.Repeated(new DistanceField.Joined(marks, Disc(badge, 0.08f), ShapeOperation.Union, 0f), along, up), point => {
            Vector2 own = Home(point, along, up, Vector2.Zero);
            return float.Min(Home(own, across, row, Vector2.Zero).Length() - 0.03f, Vector2.Distance(own, badge) - 0.08f);
        });
    }

    [Fact]
    public void AFieldThatOutgrowsTheStackOfItsKernelIsRefused() {
        DistanceField leaf = DistanceField.Shape.Box(new(0.25f, 0.25f));
        DistanceField field = Enumerable.Range(0, 80).Aggregate(leaf, (current, _) => new DistanceField.Joined(leaf, current, ShapeOperation.Difference, 0.01f));

        _ = Expect.FailedReason(field.Drawn(s_place, s_extent), ImagingReason.Oversize);
    }
}
