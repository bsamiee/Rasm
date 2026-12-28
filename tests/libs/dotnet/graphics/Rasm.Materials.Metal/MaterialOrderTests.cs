using System.Numerics;
using Metal;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialOrderTests : IDisposable {
    private readonly MaterialLibrary _library = MaterialLibrary.Open(Some(Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false))).Run();

    public void Dispose() => _library.Dispose();

    [Theory]
    [InlineData(0.83f, 24, 0, 24, 0.24)]
    [InlineData(0.725f, 18, 6, 21, 0.2085)]
    public async Task SixCoursesOfStackedBricksTakeEachHalfFromAWholeOne(float width, int whole, int cut, int bought, double area) {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialDesign design = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded, _library).Bind(static wall => wall.Edit(
            MaterialEdit.Preset("wall.units.cell", "stack"),
            MaterialEdit.Set("wall.units.size", 0.2, 0.05),
            MaterialEdit.Set("wall.units.joint", 0.01, 0.01))).ThrowIfFail();
        LayoutRequest request = new() {
            Instance = MaterialInstance.Of(new LayoutWall { High = new Vector3(width, 0.35f, 0.1f) }),
            Saw = UnitsNet.Length.FromMillimeters(5),
        };

        MaterialPieces listed = await MaterialPieces.Of(design, request).RunAsync(token);
        MaterialOrder order = await MaterialOrder.Of(design, request).RunAsync(token);

        Assert.Equal((whole, cut, bought), (order.Laid.Sum(static laid => laid.Whole), order.Laid.Sum(static laid => laid.Cut), order.Bought.Sum(static units => units.Count)));
        Assert.Equal(area, order.Laid.Sum(static laid => laid.Area.SquareMeters), 1e-6);
        Assert.Equal(order, listed.Order);
        Assert.Equal((whole, cut), (listed.Pieces.Count(static piece => !piece.IsCut), listed.Pieces.Count(static piece => piece.IsCut)));
        Expect.Close(new Complex(width, 0.35), listed.Drawing().Bounds.Map(static box => box.High).IfNone(Complex.Zero), 1e-6);
    }
}
