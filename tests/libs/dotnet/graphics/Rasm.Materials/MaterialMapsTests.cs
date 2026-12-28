using System.Drawing;
using System.Numerics;
using System.Runtime.Intrinsics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialMapsTests {
    private static PixelFrame Row(params ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).ThrowIfFail();

    private static PixelFrame Photograph(Vector4 texel) => PixelFrame.Row([texel], new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)).ThrowIfFail();

    private static material_texel Sampled(MaterialMaps maps, int x) => maps.Sample(new(x, 0)).IfNone(static () => throw new InvalidOperationException(nameof(MaterialMaps.Sample)));

    [Theory]
    [InlineData(0f, 0d)]
    [InlineData(0.5f, 30d)]
    [InlineData(0.875f, -75d)]
    public void AuthoredAnisotropyAndTangentReturnFromTheirSlopeMoment(float anisotropy, double degrees) {
        RoughnessLobe lobe = (material_texel.Unformed.surface with {
            coat_roughness = 0.25f,
            coat_anisotropy = metal_surface_properties.SlopeMoment(anisotropy, Angle.FromDegrees(degrees)),
        }).CoatLobe;

        Expect.Close([0.25f, anisotropy], [lobe.Roughness, lobe.Anisotropy], 1e-5f);
        Assert.Equal(anisotropy > 0f, lobe.Tangent.IsSome);
        lobe.Tangent.Iter(tangent => Assert.Equal(degrees, tangent.Degrees, 1e-3));
    }

    [Theory]
    [InlineData(0f, 0.2f, 0.2f, 0.506088f)]
    [InlineData(0.5f, 0.15f, 0.1f, 0.458690f)]
    [InlineData(1f, 0.1f, 0f, 0.2f)]
    public void HazeFromInsideTheBodyTintsTheColorAndLeavesTheJoinedHighlight(float within, float green, float blue, float roughness) {
        material_texel texel = material_texel.Unformed.With(material_property.@base, [0.2f, 0.2f, 0.2f, 1f]).With(material_property.specular_roughness, [0.2f])
            .With(material_property.haze, [1f, 0.5f, 0f, 1f]).With(material_property.haze_roughness, [0.6f]).With(material_property.haze_within, [within]);

        Expect.Close(new(0.2f, green, blue, 1f), texel.Values(material_property.color), 1e-5f);
        Expect.Close([roughness], [texel.Values(material_property.joined_roughness).X], 1e-5f);
    }

    [Fact]
    public void PicturesOfAColorBecomeLinearWhereMeasuredPropertiesKeepTheirSamples() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty, [
            PropertyPlane.Of(material_property.@base, Photograph(new(new Vector3(0.5f), 0.25f))), PropertyPlane.Of(material_property.specular_roughness, Photograph(new(0.5f))),
        ]).ThrowIfFail();
        metal_surface_properties surface = Sampled(maps, 0).surface;

        Expect.Close([0.21404114f, 0.21404114f, 0.21404114f, 0.25f, 0.5f], [surface.@base[0], surface.@base[1], surface.@base[2], surface.@base[3], surface.roughness], 1e-5f);
    }

    [Fact]
    public void APresetFillsEachFieldOfItsRecordAndLeavesTheOthersZero()
        => Assert.Equal(
            new material_texture { color = Vector128.Create(0.02f, 0.02f, 0.02f, 1f), roughness = 0.02f, ior = 1f, film = 0.42f, film_ior = 1.33f },
            MaterialPresets.material_texture_soap_film);

    [Fact]
    public void MapsOfDifferentExtentsAreRefused()
        => Expect.FailedReason(MaterialMaps.Of(MaterialValues.Empty, [
            PropertyPlane.Of(material_property.height, Row(Vector4.One)), PropertyPlane.Of(material_property.specular_roughness, Row(Vector4.One, Vector4.One)),
        ]), ImagingReason.Mismatch);

    // --- [WALLS]

    private static readonly PixelExtent s_wall = PixelExtent.Validated(4, 2).ThrowIfFail();
    private static readonly Seq<Rectangle> s_windows = [new(0, 0, 2, 1), new(2, 0, 2, 1), new(0, 1, 2, 1), new(2, 1, 2, 1)];

    private static PropertyPlane Mapped(material_property property, Rectangle window, float[] samples, Option<LaneRange> covered = default)
        => PropertyPlane.Of(property, s_wall, window, () => new ReadOnlySpan2D<float>(samples, window.Height, window.Width), covered).ThrowIfFail();

    private static float[] Read(MaterialMaps maps, material_property property) => [.. Enumerable.Range(0, maps.Window.Width * maps.Window.Height)
        .Select(index => maps.Sample(new(maps.Window.X + (index % maps.Window.Width), maps.Window.Y + (index / maps.Window.Width)), property).IfNone(new Vector4(float.NaN)).X)];

    private static (float Least, float Most) Ends(MaterialMaps maps, material_property property) => (maps.Range(property).Least.X, maps.Range(property).Most.X);

    [Fact]
    public void WindowsLaidOnABlankWallKeepTheirSamplesAndLeaveNothingOfTheBlank() {
        MaterialMaps blank = MaterialMaps.Of(s_wall, new(0, 0, 4, 2), new MapPlacement.Tile(), MaterialValues.Empty.With(material_property.oxide, [0.5f]), [material_property.age, material_property.moisture]).ThrowIfFail();
        MaterialMaps wall = s_windows.Fold(blank, static (held, window) => {
            float[] samples = [window.X + (10f * window.Y), window.X + 1f + (10f * window.Y)];
            MaterialMaps part = MaterialMaps.Of(MaterialValues.Empty.With(material_property.moisture, [window.Y is 0 ? 0.25f : 0.75f]).With(material_property.oxide, [0.5f]),
                [Mapped(material_property.age, window, samples)]).ThrowIfFail();
            samples.AsSpan().Fill(float.NaN);
            return held.With(part).ThrowIfFail();
        });

        Assert.Equal(Seq(material_property.moisture, material_property.age), wall.Planes.Select(static plane => plane.Channel.Property));
        Assert.Equal([0f, 1f, 2f, 3f, 10f, 11f, 12f, 13f], Read(wall, material_property.age));
        Assert.Equal([0.25f, 0.25f, 0.25f, 0.25f, 0.75f, 0.75f, 0.75f, 0.75f], Read(wall, material_property.moisture));
        Assert.Equal(((0f, 13f), (0.25f, 0.75f), (0.5f, 0.5f)), (Ends(wall, material_property.age), Ends(wall, material_property.moisture), Ends(wall, material_property.oxide)));
    }

    [Fact]
    public void ABrickSwappedTakesTheRangeItAloneHeldAndLeavesTheWallItWasLaidOn() {
        static MaterialMaps Brick(float oxide, params float[] heights) => MaterialMaps.Of(MaterialValues.Empty.With(material_property.oxide, [oxide]), [Mapped(material_property.height, new(1, 0, 2, 1), heights)]).ThrowIfFail();
        MaterialMaps wall = MaterialMaps.Of(MaterialValues.Empty.With(material_property.oxide, [0.5f]), [Mapped(material_property.height, new(0, 0, 4, 2), [1f, 9f, 3f, 4f, 5f, 6f, 2f, 8f])]).ThrowIfFail();
        MaterialMaps swapped = wall.With(Brick(0.75f, 7f, 2.5f)).ThrowIfFail();

        Assert.Equal([1f, 7f, 2.5f, 4f, 5f, 6f, 2f, 8f], Read(swapped, material_property.height));
        Assert.Equal([0.5f, 0.75f, 0.75f, 0.5f, 0.5f, 0.5f, 0.5f, 0.5f], Read(swapped, material_property.oxide));
        Assert.Equal(((1f, 8f), (1f, 9f)), (Ends(swapped, material_property.height), Ends(wall, material_property.height)));
        Assert.Equal([1f, 9f, 3f, 4f, 5f, 6f, 2f, 8f], Read(wall, material_property.height));
        Assert.Equal(material_property.height, Assert.Single(swapped.With(Brick(0.5f, 7f, 2.5f)).ThrowIfFail().Planes).Channel.Property);
    }

    [Fact]
    public void APartOutsideTheWindowOrOfAnotherPropertyIsRefused() {
        static MaterialMaps Part(material_property property, int window) => MaterialMaps.Of(MaterialValues.Empty, [Mapped(property, s_windows[window], [0f, 1f])]).ThrowIfFail();

        Expect.FailedReason(Part(material_property.height, 0).With(Part(material_property.height, 1)), ImagingReason.Range);
        Expect.FailedReason(Part(material_property.height, 0).With(Part(material_property.age, 0)), ImagingReason.Missing);
    }

    [Fact]
    public void FacesLaidApartKeepTheirTexelsAndTheGapTakesTheirMean() {
        static MaterialMaps Face(float age, float lot)
            => MaterialMaps.Of(MaterialValues.Empty.With(material_property.lot, [lot, 0f]), [PropertyPlane.Of(material_property.age, Row(new(age), new(age + 2f)))]).ThrowIfFail();
        MaterialMaps even = MaterialMaps.Of(MaterialValues.Empty.With(material_property.lot, [5f, 0f]).With(material_property.age, [6f])).ThrowIfFail();
        MaterialMaps wall = MaterialMaps.Laid(PixelExtent.Validated(8, 1).ThrowIfFail(), new MapPlacement.Unwrapped(),
            [(new(0, 0, 2, 1), Face(0f, 3f)), (new(3, 0, 2, 1), Face(10f, 4f)), (new(6, 0, 2, 1), even)]).ThrowIfFail();

        Assert.Equal([0f, 2f, 6f, 10f, 12f, 6f, 6f, 6f], Read(wall, material_property.age));
        Assert.Equal([3f, 3f, 0f, 4f, 4f, 0f, 5f, 5f], Read(wall, material_property.lot));
    }

    [Fact]
    public void TexelsOutsideEveryChartLeaveTheRangeOfTheCoveredOnes()
        => Assert.Equal((0.25f, 0.5f), Ends(MaterialMaps.Of(MaterialValues.Empty,
            [Mapped(material_property.height, s_windows[0], [0f, 0.5f], new LaneRange(new(0.25f), new(1f)))]).ThrowIfFail(), material_property.height));

    [Fact]
    public void AMetalnessMapAloneStatesNothingElseOfTheMetal() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty, [PropertyPlane.Of(material_property.base_metalness, Row(new(0f), new(1f)))]).ThrowIfFail();

        Assert.Equal((true, false, false), (maps.States(material_property.base_metalness), maps.States(material_property.conductor), maps.States(material_property.color)));
        Assert.Equal(1f, Sampled(maps, 1).surface.conductor[3]);
    }

    [Fact]
    public void ANormalMapBecomesTheSlopeItStates() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty, [PropertyPlane.Of(material_property.geometry_normal, Row(new(0.6f, 0f, 0.8f, 0f), new(0f, 0.6f, 0.8f, 0f)))]).ThrowIfFail();
        MaterialMaps stored = maps.Stored.ThrowIfFail();

        Expect.Close([-0.75f, 0f, 0f, 0.75f], [Sampled(stored, 0).slope.X, Sampled(stored, 0).slope.Y, Sampled(stored, 1).slope.X, Sampled(stored, 1).slope.Y], 1e-6f);
    }

    [Fact]
    public void MapsLaidAtTwiceTheirWidthKeepTheirSlopeAndDoubleTheirLengths() {
        MaterialMaps maps = MaterialMaps.Of(MaterialValues.Empty.With(material_property.contact, [float.MaxValue]).With(material_property.glint_density, [8f]), [
            PropertyPlane.Of(material_property.height, Row(new(-0.001f), new(0.002f))), PropertyPlane.Of(material_property.slope, Row(new(0.25f), new(0.5f))),
        ]).ThrowIfFail() with { Placement = new MapPlacement.Tile(UnitsNet.Length.FromMeters(1d)) };
        MaterialMaps laid = maps.At(UnitsNet.Length.FromMeters(2d)).ThrowIfFail();
        material_texel texel = Sampled(laid, 1);

        Assert.Equal((0.004f, 0.5f, float.MaxValue, 2f), (texel.height, texel.slope.X, texel.contact, texel.glint_density));
        Assert.Equal(Some(UnitsNet.Length.FromMeters(1d)), laid.Pitch);
    }
}
