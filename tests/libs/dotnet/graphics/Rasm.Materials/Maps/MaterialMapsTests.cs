using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Maps;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialMapsTests {
    private static readonly PixelExtent s_wall = PixelExtent.Validated(4, 2).ThrowIfFail();

    private static PixelFrame Row(params ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).ThrowIfFail();

    private static PropertyPlane Mapped(material_property property, Rectangle window, params float[] samples)
        => PropertyPlane.Of(property, s_wall, window, () => new ReadOnlySpan2D<float>(samples, window.Height, window.Width)).ThrowIfFail();

    private static float[] Read(MaterialMaps maps, material_property property) => [.. Enumerable.Range(0, maps.Window.Width * maps.Window.Height)
        .Select(index => maps.Sample(new(maps.Window.X + (index % maps.Window.Width), maps.Window.Y + (index / maps.Window.Width)), property).IfNone(new Vector4(float.NaN)).X)];

    // --- [STATEMENTS]

    [Fact]
    public void ABaseAloneSaysTheColorUnlessTheHazeOverItWasFoundToVary() {
        static bool Colored(MaterialValues values) => MaterialMaps.Of(values).ThrowIfFail().States(material_property.color);
        MaterialValues plain = MaterialValues.Empty.With(material_property.@base, [0.5f, 0.5f, 0.5f, 1f]);

        Assert.Equal((true, false), (Colored(plain), Colored(plain.With(material_property.haze, new LaneRange(new(1f, 1f, 1f, 0f), new(1f, 1f, 1f, 0.5f))))));
    }

    // --- [PARTS]

    [Fact]
    public void ABrickSwappedTakesTheRangeItAloneHeldAndLeavesTheWallItWasLaidOn() {
        static MaterialMaps Brick(float oxide, params float[] heights) => MaterialMaps.Of(MaterialValues.Empty.With(material_property.oxide, [oxide]), [Mapped(material_property.height, new(1, 0, 2, 1), heights)]).ThrowIfFail();
        static (float Least, float Most) Ends(MaterialMaps maps) => (maps.Range(material_property.height).Least.X, maps.Range(material_property.height).Most.X);
        MaterialMaps wall = MaterialMaps.Of(MaterialValues.Empty.With(material_property.oxide, [0.5f]), [Mapped(material_property.height, new(0, 0, 4, 2), 1f, 9f, 3f, 4f, 5f, 6f, 2f, 8f)]).ThrowIfFail();
        MaterialMaps swapped = wall.With(Brick(0.75f, 7f, 2.5f)).ThrowIfFail();

        Assert.Equal([1f, 7f, 2.5f, 4f, 5f, 6f, 2f, 8f], Read(swapped, material_property.height));
        Assert.Equal([0.5f, 0.75f, 0.75f, 0.5f, 0.5f, 0.5f, 0.5f, 0.5f], Read(swapped, material_property.oxide));
        Assert.Equal(((1f, 8f), (1f, 9f)), (Ends(swapped), Ends(wall)));
        Assert.Equal([1f, 9f, 3f, 4f, 5f, 6f, 2f, 8f], Read(wall, material_property.height));
        Assert.Equal(material_property.height, Assert.Single(swapped.With(Brick(0.5f, 7f, 2.5f)).ThrowIfFail().Planes).Channel.Property);
    }

    [Fact]
    public void MapsThatDoNotCoverTheSameTexelsOrPropertiesAreRefused() {
        static MaterialMaps Part(material_property property, int left) => MaterialMaps.Of(MaterialValues.Empty, [Mapped(property, new(left, 0, 2, 1), 0f, 1f)]).ThrowIfFail();

        Expect.FailedReason(MaterialMaps.Of(MaterialValues.Empty, [Mapped(material_property.height, new(0, 0, 2, 1), 0f, 1f), Mapped(material_property.age, new(0, 0, 1, 1), 0f)]), ImagingReason.Mismatch);
        Expect.FailedReason(Part(material_property.height, 0).With(Part(material_property.height, 2)), ImagingReason.Range);
        Expect.FailedReason(Part(material_property.height, 0).With(Part(material_property.age, 0)), ImagingReason.Missing);
    }

    [Fact]
    public void FacesLaidApartKeepTheirTexelsAndTheGapTakesTheirMean() {
        static MaterialMaps Face(float age, float lot, float contact)
            => MaterialMaps.Of(MaterialValues.Empty.With(material_property.lot, [lot, 0f]).With(material_property.contact, [contact]), [PropertyPlane.Of(material_property.age, Row(new(age), new(age + 2f)))]).ThrowIfFail();
        MaterialMaps even = MaterialMaps.Of(MaterialValues.Empty.With(material_property.lot, [5f, 0f]).With(material_property.contact, [0.5f]).With(material_property.age, [6f])).ThrowIfFail();
        MaterialMaps wall = MaterialMaps.Laid(PixelExtent.Validated(8, 1).ThrowIfFail(), new MapPlacement.Unwrapped(),
            [(new(0, 0, 2, 1), Face(0f, 3f, 0.5f)), (new(3, 0, 2, 1), Face(10f, 4f, float.MaxValue)), (new(6, 0, 2, 1), even)]).ThrowIfFail();

        Assert.Equal([0f, 2f, 6f, 10f, 12f, 6f, 6f, 6f], Read(wall, material_property.age));
        Assert.Equal([3f, 3f, 0f, 4f, 4f, 0f, 5f, 5f], Read(wall, material_property.lot));
        Assert.Equal([0.5f, 0.5f, float.MaxValue, float.MaxValue, float.MaxValue, float.MaxValue, 0.5f, 0.5f], Read(wall, material_property.contact));
    }

    [Fact]
    public void FacesThatStateOnlyTheShareOfTheirMetalKeepIt() {
        static MaterialMaps Face(float metal) => MaterialMaps.Of(MaterialValues.Empty.With(material_property.base_metalness, [metal])).ThrowIfFail();

        Assert.Equal([0f, 1f], Read(MaterialMaps.Laid(PixelExtent.Validated(2, 1).ThrowIfFail(), new MapPlacement.Unwrapped(), [(new(0, 0, 1, 1), Face(0f)), (new(1, 0, 1, 1), Face(1f))]).ThrowIfFail(),
            material_property.base_metalness));
    }

    // --- [SIZE]

    [Fact]
    public void MapsLaidAtTwiceTheirWidthKeepTheirSlopeAndDoubleTheirLengths() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.contact, [float.MaxValue]).With(material_property.glint_density, [8f]), [
            PropertyPlane.Of(material_property.height, Row(new(-0.001f), new(0.002f))), PropertyPlane.Of(material_property.slope, Row(new(0.25f), new(0.5f))),
        ]).ThrowIfFail() with { Placement = new MapPlacement.Tile(UnitsNet.Length.FromMeters(1d)) };
        MaterialMaps laid = maps.At(UnitsNet.Length.FromMeters(2d)).ThrowIfFail();
        material_texel texel = laid.Sample(new(1, 0)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

        Assert.Equal((0.004f, 0.5f, float.MaxValue, 2f), (texel.height, texel.slope.X, texel.contact, texel.glint_density));
        Assert.Equal(Some(UnitsNet.Length.FromMeters(1d)), laid.Pitch);
    }
}
