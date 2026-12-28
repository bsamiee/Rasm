using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Maps;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialMapsTests {
    private static PixelFrame Row(params ReadOnlySpan<Vector4> texels) => PixelFrame.Row(texels, new PixelContent.Values()).ThrowIfFail();

    private static PixelFrame Photograph(Vector4 texel) => PixelFrame.Row([texel], new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb)).ThrowIfFail();

    // --- [STATEMENTS]

    [Theory]
    [InlineData(0f, 0d)]
    [InlineData(0.5f, 30d)]
    [InlineData(0.875f, -75d)]
    public void AuthoredAnisotropyAndTangentReturnFromTheirSlopeMoment(float anisotropy, double degrees) {
        RoughnessLobe lobe = (material_texel.Unformed.surface with {
            coat_roughness = 0.25f,
            coat_anisotropy = metal_surface_properties.SlopeMoment(anisotropy, UnitsNet.Angle.FromDegrees(degrees)),
        }).CoatLobe;

        Expect.Close([0.25f, anisotropy], [lobe.Roughness, lobe.Anisotropy], 1e-5f);
        Assert.Equal(anisotropy > 0f, lobe.Tangent.IsSome);
        lobe.Tangent.Iter(tangent => Assert.Equal(degrees, tangent.Degrees, 1e-3));
    }

    [Fact]
    public void PicturesOfAColorBecomeLinearWhereMeasuredPropertiesKeepTheirSamples() {
        metal_surface_properties surface = MaterialMaps.Of(MaterialValues.Empty, [
            PropertyPlane.Of(material_property.@base, Photograph(new(new Vector3(0.5f), 0.25f))), PropertyPlane.Of(material_property.specular_roughness, Photograph(new(0.5f))),
        ]).ThrowIfFail().Values.Texel.surface;

        Expect.Close([0.21404114f, 0.21404114f, 0.21404114f, 0.25f, 0.5f], [surface.@base[0], surface.@base[1], surface.@base[2], surface.@base[3], surface.roughness], 1e-5f);
    }

    [Fact]
    public void ABaseAloneSaysTheColorUnlessTheHazeOverItWasFoundToVary() {
        static bool Colored(MaterialValues values) => MaterialMaps.Of(values).ThrowIfFail().States(material_property.color);
        MaterialValues plain = MaterialValues.Empty.With(material_property.@base, [0.5f, 0.5f, 0.5f, 1f]);

        Assert.Equal((true, false), (Colored(plain), Colored(plain.With(material_property.haze, new LaneRange(new(1f, 1f, 1f, 0f), new(1f, 1f, 1f, 0.5f))))));
    }

    // --- [PARTS]

    [Fact]
    public void MapsOfDifferentExtentsAreRefused()
        => Expect.FailedReason(MaterialMaps.Of(MaterialValues.Empty, [
            PropertyPlane.Of(material_property.height, Row(Vector4.One)), PropertyPlane.Of(material_property.specular_roughness, Row(Vector4.One, Vector4.One)),
        ]), ImagingReason.Mismatch);

    [Fact]
    public void ADistanceWithoutAnEndStaysOneInTheGapBetweenFaces()
        => Assert.Equal([0.5f, 0.5f, float.MaxValue, float.MaxValue, float.MaxValue], Laid(5, material_property.contact, (0, 2, 0.5f), (3, 2, float.MaxValue)));

    [Fact]
    public void FacesThatStateOnlyTheShareOfTheirMetalKeepIt() => Assert.Equal([0f, 1f], Laid(2, material_property.base_metalness, (0, 1, 0f), (1, 1, 1f)));

    private static float[] Laid(int width, material_property property, params Seq<(int Left, int Width, float Value)> faces) {
        MaterialMaps wall = MaterialMaps.Laid(PixelExtent.Validated(width, 1).ThrowIfFail(), new MapPlacement.Unwrapped(), faces.Map(face =>
            (new System.Drawing.Rectangle(face.Left, 0, face.Width, 1), MaterialMaps.Of(MaterialValues.Empty.With(property, [face.Value])).ThrowIfFail())).Strict()).ThrowIfFail();
        return [.. Enumerable.Range(0, width).Select(at => wall.Sample(new(at, 0), property).IfNone(new Vector4(float.NaN)).X)];
    }
}
