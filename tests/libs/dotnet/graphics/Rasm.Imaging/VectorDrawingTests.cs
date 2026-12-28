using System.Numerics;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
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
}
