using System.Collections.Generic;
using System.Numerics;
using System.Runtime.Intrinsics;
using Metal;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Maps;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialSceneTests : IDisposable {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(32, 32).ThrowIfFail();

    private readonly MaterialLibrary _library = MaterialLibrary.Open(Some(Assert.IsType<IMTLDevice>(MTLDevice.SystemDefault, exactMatch: false))).Run();

    public void Dispose() => _library.Dispose();

    // --- [LIGHT]

    [Fact]
    public async Task ADiffuseSphereInEvenLightSendsBackItsAlbedoAndTheSurroundingsShowWithoutCoverage() {
        PixelFrame picture = await Drawn(new MaterialScene(new SceneShape(new SceneForm.Sphere(), Surface(albedo: 0.5f, luminance: 0f))) { Light = Even(1f) }, samples: 256u)
            .RunAsync(TestContext.Current.CancellationToken);

        Expect.Close(new Vector4(0.5f, 0.5f, 0.5f, 1f), picture.View.Span[16, 16], 0.02);
        Expect.Close(new Vector4(1f, 1f, 1f, 0f), picture.View.Span[0, 0], 0.01);
    }

    [Fact]
    public async Task ALampAimedAtADiffuseSheetLightsItByItsSolidAngleAndSlant() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Vector3 slanted = new(float.Sqrt(3f), 0f, 1f);
        float covered = float.SinPi(1f / 9f) * float.SinPi(1f / 9f);
        SceneLamp[] lamps = [
            new SceneLamp(new LampShape.Distant(UnitsNet.Angle.FromDegrees(20)), new Vector3(4f / covered)) { Position = slanted }.Aimed(Vector3.Zero),
            new SceneLamp(new LampShape.Rectangle(0.1f, 0.2f), new Vector3(4f * float.Pi * 4f / 0.02f)) { Position = slanted }.Aimed(Vector3.Zero),
        ];

        PixelFrame[] pictures = await Task.WhenAll(lamps.Select(lamp => Drawn(
            new MaterialScene(Sheet(Surface(albedo: 0.5f, luminance: 0f), meters: 0.01)) { Light = Even(0f) with { Lamps = [lamp], Unit = UnitsNet.Length.FromMeters(1) } },
            samples: 64u).RunAsync(token).AsTask()));

        Assert.All(pictures, static picture => Expect.Close(Vector4.One, picture.View.Span[16, 16], 0.02));
    }

    [Fact]
    public async Task TheKeyOfANamedRigLightsACardThatFacesItToItsFullWhite() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Seq<SceneLamp> keys = StudioRig.Items.Filter(static rig => rig.Lamps[0].Size < UnitsNet.Angle.FromDegrees(40)).Map(static rig => SceneLighting.Of(rig).Lamps[0]).Strict();

        PixelFrame[] pictures = await Task.WhenAll(keys.Select(key => Drawn(
            new MaterialScene(Sheet(Surface(albedo: 0.5f, luminance: 0f), meters: 0.01)) {
                Light = Even(0f) with { Lamps = [(key with { Position = key.Position.Length() * Vector3.Normalize(new(1f, 0f, 1f)) }).Aimed(Vector3.Zero)], Unit = UnitsNet.Length.FromMeters(1) },
            }, samples: 64u).RunAsync(token).AsTask()));

        Assert.NotEmpty(pictures);
        Assert.All(pictures, static picture => Assert.Equal(0.5f * float.Sqrt(0.5f), Vector3.Dot(Gamut.StandardRgb.Luminance, picture.View.Span[16, 16].AsVector3()), 0.01f));
    }

    // --- [PICTURES]

    [Fact]
    public async Task PicturesAskedForTogetherEachShowTheirOwnMaterial() {
        CancellationToken token = TestContext.Current.CancellationToken;
        float[] luminances = [1f, 2f, 3f, 4f];

        PixelFrame[] pictures = await Task.WhenAll(luminances.Select(luminance => Drawn(Glowing(luminance), samples: 1u).RunAsync(token).AsTask()));

        Assert.All(pictures.Zip(luminances), static shown => Expect.Close(new Vector4(new Vector3(shown.Second), 1f), shown.First.View.Span[16, 16], 1e-3));
    }

    [Fact]
    public async Task SamplesGatherWhileMoreAreAskedForAndStartAnewWithAnotherMaterial() {
        CancellationToken token = TestContext.Current.CancellationToken;
        List<uint> seen = [];

        _ = await Followed(Glowing(1f), samples: 4u, seen.Add).RunAsync(token);
        _ = await Followed(Glowing(1f), samples: 8u, seen.Add).RunAsync(token);
        PixelFrame edited = await Followed(Glowing(2f), samples: 8u, seen.Add).RunAsync(token);

        Assert.Equal([1u, 2u, 4u, 8u, 1u, 2u, 4u, 8u], seen);
        Expect.Close(new Vector4(2f, 2f, 2f, 1f), edited.View.Span[16, 16], 1e-3);
    }

    [Fact]
    public async Task APictureLeftHalfWayGoesOnFromItsSamples() {
        CancellationToken token = TestContext.Current.CancellationToken;
        List<uint> seen = [];
        using CancellationTokenSource left = CancellationTokenSource.CreateLinkedTokenSource(token);

        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(async () => await Followed(Glowing(1f), samples: 8u, samples => {
            seen.Add(samples);
            left.Cancel();
        }).RunAsync(left.Token));
        _ = await Followed(Glowing(1f), samples: 8u, seen.Add).RunAsync(token);

        Assert.Equal([1u, 2u, 4u, 8u], seen);
    }

    // --- [FIXTURES]

    private IO<PixelFrame> Drawn(MaterialScene scene, uint samples)
        => use(_library.Scenes.Draw(scene with { Sampling = new() { Samples = samples } }, s_extent)).Bind(static frame => frame.Pixels).Bracket();

    private IO<PixelFrame> Followed(MaterialScene scene, uint samples, Action<uint> seen)
        => (from drawn in _library.Scenes.Follow(this, scene with { Sampling = new() { Samples = samples } }, s_extent, shown: frame => IO.lift(() => seen(frame.Samples)))
            from frame in use(IO.lift(drawn.ToFin(Errors.Cancelled)))
            from counted in IO.lift(() => seen(frame.Samples))
            from pixels in frame.Pixels
            select pixels).Bracket();

    private static SceneLighting Even(float radiance) => new(SceneSurroundings.Backdrop.Even(new Vector3(radiance)));

    private static MaterialScene Glowing(float luminance) => new(Sheet(Surface(albedo: 0f, luminance), meters: 1)) { Light = Even(0f) };

    private static SceneShape Sheet(SceneMaterial material, double meters)
        => new(new SceneForm.Plane(), material) { Size = Some((UnitsNet.Length.FromMeters(meters), UnitsNet.Length.FromMeters(meters))) };

    private static SceneMaterial.Even Surface(float albedo, float luminance) {
        material_texel unformed = material_texel.Unformed;
        return new(MaterialValues.Of(unformed with {
            surface = unformed.surface with {
                @base = Vector128.Create(albedo, albedo, albedo, 1f),
                specular = Vector128.Create(1f, 1f, 1f, 0f),
                emission = Vector128.Create(1f, 1f, 1f, luminance),
            },
        }));
    }
}
