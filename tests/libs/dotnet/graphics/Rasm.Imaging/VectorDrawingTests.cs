using System.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorDrawingTests {
    [Fact]
    public void ADrawingInMillimetersLandsByTheUnitsOfTheGroupAroundIt() {
        VectorDrawing rosette = new VectorDrawing.Group() { Unit = UnitsNet.Length.FromMillimeters(1), Transform = Matrix3x2.CreateTranslation(1.5f, 0.5f) };

        (Matrix3x2 placement, UnitsNet.Length unit) = rosette.Placed(UnitsNet.Length.FromMeters(1));

        Assert.Equal(UnitsNet.Length.FromMillimeters(1), unit);
        Expect.Close(new Vector2(1.75f, 0.5f), Vector2.Transform(new Vector2(250f, 0f), placement), 1e-6d);
    }

    [Fact]
    public void AScaleShrinksABandAndLeavesAPen() {
        VectorView view = new(PixelExtent.Reference) {
            Pixel = UnitsNet.Length.FromMillimeters(0.1d), Scale = 0.05d, Origin = (UnitsNet.Length.FromMillimeters(20), UnitsNet.Length.Zero),
        };

        Assert.Equal(30d, view.Pixels(UnitsNet.Length.FromMillimeters(60), VectorMeasure.Drawing), 1e-9d);
        Assert.Equal(3.5d, view.Pixels(UnitsNet.Length.FromMillimeters(0.35d), VectorMeasure.Sheet), 1e-9d);
        Vector4 placed = Vector4.Transform(new Vector4(0.06f, 0f, 0f, 1f), view.Placement(UnitsNet.Length.FromMeters(1)));
        Expect.Close(new Vector2(230f, 0f), new Vector2(placed.X, placed.Y) / placed.W, 1e-3d);
    }

    [Fact]
    public void AStemMeetsTheRoundOfALetterInACornerSoThatAToolCutsItStraight() {
        UnitsNet.Length tolerance = UnitsNet.Length.FromMillimeters(0.01d);
        VectorDrawing letter = new VectorDrawing.Shape(
            VectorPath.From("M2 0H48A2 2 0 0 1 50 2V6A2 2 0 0 1 48 8H2A2 2 0 0 1 0 6V2A2 2 0 0 1 2 0Z").ThrowIfFail(),
            new VectorInk.Fill(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d))) { Unit = UnitsNet.Length.FromMillimeters(1) };

        field_waypoint[] places = [.. letter.Waypoints(tolerance, fills: true).ThrowIfFail()];
        (field_waypoint From, field_waypoint To)[] sides = [.. places.Zip(places.Skip(1))];

        Assert.Equal(places[0].position, places[^1].position);
        (field_waypoint From, field_waypoint To)[] stems = [.. sides.Where(static side => Vector3.Distance(side.From.position, side.To.position) > 0.0039f)];
        Assert.Equal(4, stems.Length);
        Assert.All(stems, static stem => Assert.Equal((0f, 0f), (stem.From.smoothness, stem.To.smoothness)));
        Assert.Contains(places, static place => place.smoothness is 1f);
        _ = Expect.FailedReason(letter.Waypoints(tolerance), ImagingReason.Missing);
    }
}
