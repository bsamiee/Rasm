using System.Drawing;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialInfluenceTests : IDisposable {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(256, 256).ThrowIfFail();
    private static readonly UnitsNet.Length s_width = UnitsNet.Length.FromMeters(0.5);

    private readonly MetalRenderer _renderer;
    private readonly MetalMaterials _library;
    private readonly MaterialDesign _wall;
    private readonly MaterialProgram _program;
    private readonly MaterialRaster _raster;

    public MaterialInfluenceTests() {
        IMTLDevice device = Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false);
        (_renderer, _library) = (MetalRenderer.For(device).Run(), MetalMaterials.Open(Some(device)).Run());
        _wall = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded, _library).Bind(static wall => wall.Edit(
            MaterialEdit.Add("pointing", MaterialPresets.material_pointing_cement),
            MaterialEdit.Set("pointing.smear", 0d),
            MaterialEdit.Set("pointing.mortar.sand.share", 0d))).ThrowIfFail();
        _program = _library.Compile(_wall).Run();
        _raster = _program.Raster(new MaterialDomain.Tile(s_extent) { Width = s_width }).Run();
    }

    public void Dispose() {
        _raster.Dispose();
        _program.Dispose();
        _library.Dispose();
        _renderer.Dispose();
    }

    [Fact]
    public async Task MortarColorMarksEveryJointAndNothingElse() {
        CancellationToken token = TestContext.Current.CancellationToken;
        double texel = s_width.Meters / s_extent.Width;

        using MaterialInfluence influence = await MaterialInfluence.Of(_raster, "pointing.mortar.body.color").RunAsync(token);
        MaterialMaps maps = await _raster.Maps([material_property.edge_distance]).RunAsync(token);
        Half[] steps = await Read(influence.Steps).RunAsync(token);
        Seq<(Point At, double Beyond, bool Marked)> texels = toSeq(Enumerable.Range(0, steps.Length)).Map(index => new Point(index % s_extent.Width, index / s_extent.Width))
            .Map(at => (at, maps.Sample(at, material_property.edge_distance).Map(static lanes => (double)lanes.X).IfNone(double.NaN), steps[at.Y * s_extent.Width + at.X] >= Half.One)).Strict();

        Assert.Empty(texels.Filter(held => held.Marked && held.Beyond < -texel));
        Assert.Empty(texels.Filter(held => !held.Marked && held.Beyond > texel));
        Assert.Contains(texels, static held => held.Marked);
    }

    [Fact]
    public async Task AControlOfSandThatIsNotThereAnswersEmptyAndLeavesTheDesign() {
        CancellationToken token = TestContext.Current.CancellationToken;

        using MaterialInfluence influence = await MaterialInfluence.Of(_raster, "pointing.mortar.sand.size").RunAsync(token);

        Assert.True(influence.IsEmpty);
        Assert.Equal(0d, influence.Greatest);
        Assert.Same(_wall, _raster.Design);
    }

    [Fact]
    public async Task ThePointerThatMovesOnIsAnsweredForTheControlItRestsOn() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using InfluenceProbe probe = new(_raster);

        Task<Option<MaterialInfluence>> passed = probe.Rest(_wall, "pointing.mortar.body.roughness", NodaTime.Duration.FromHours(1)).RunAsync(token).AsTask();
        Option<MaterialInfluence> rested = await probe.Rest(_wall, "pointing.mortar.body.color", NodaTime.Duration.Zero).RunAsync(token);
        Option<MaterialInfluence> kept = await probe.Rest(_wall, "pointing.mortar.body.color", NodaTime.Duration.FromHours(1)).RunAsync(token);

        Assert.True((await passed).IsNone);
        Assert.False(rested.ValueUnsafe()!.IsEmpty);
        Assert.Same(rested.ValueUnsafe()!.Steps.Texture, kept.ValueUnsafe()!.Steps.Texture);
        _ = (rested.ToSeq() + kept.ToSeq()).Iter(static influence => influence.Dispose());
    }

    [Fact]
    public async Task APlaceTheDesignLacksIsRefusedByItsName()
        => await Expect.FailReasonAsync(MaterialInfluence.Of(_raster, "wall.nothing.here"), MaterialReason.Absent);

    // --- [FIXTURES]

    private IO<Half[]> Read(TextureLease steps)
        => (from mapped in use(_renderer.Mapped(steps))
            from read in IO.lift(() => {
                Half[] texels = GC.AllocateArray<Half>(s_extent.Width * s_extent.Height, pinned: true);
                mapped.Texture.GetBytes(Marshal.UnsafeAddrOfPinnedArrayElement(texels, 0), (nuint)(s_extent.Width * 2), MTLRegion.Create2D(0, 0, s_extent.Width, s_extent.Height), 0);
                return texels;
            })
            select read).Bracket();
}
