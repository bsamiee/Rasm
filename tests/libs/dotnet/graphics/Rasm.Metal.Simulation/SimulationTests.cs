using System.Numerics;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Simulation.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SimulationTests(TestHost host) {
    // --- [SOLVERS]

    [Fact]
    public async Task ADrawnMaskFeedsThePartOfTheBoxItCoversWithItsTopUp() {
        CancellationToken token = TestContext.Current.CancellationToken;
        PixelExtent drawn = PixelExtent.Validated(8, 16).ThrowIfFail();
        Vector4[] mask = PixelSamples.Create(drawn.Width, drawn.Height, static p => p.X < 4 && p.Y < 4 ? Vector4.One : Vector4.UnitW);
        SimulationDomain sheet = new(new Vector3(0.32f, 0.64f, 0.005f)) { Origin = new Vector3(3f, -2f, 1f) };
        FluidScene scene = new() {
            Gravity = Vector3.Zero,
            Sources = [
                new FluidSource(new SimulationShape.Filled(new FieldSource.Picture(TextureSamples.Pass(mask, drawn))) { Center = sheet.Origin + sheet.Size / 2f, Extent = sheet.Size / 2f }) {
                    Supply = new FluidSupply.Toward(new FluidMatter { Smoke = Density.FromKilogramsPerCubicMeter(1e-2) }, FluidRates.Alike(Frequency.FromPerSecond(200))),
                },
            ],
        };

        using FluidSimulation fluid = await host.Renderer.Fluid(sheet, new FluidResolution(UnitsNet.Length.FromCentimeters(1)), scene).RunAsync(token);
        _ = await fluid.Advance(NodaTime.Duration.FromSeconds(0.25)).RunAsync(token);
        SolvedVolume solved = await fluid.Solved(FluidQuantity.Smoke).RunAsync(token);
        float[] smoke = host.Channel(solved.Texture, (int)solved.Reading.first);

        Assert.Equal(sheet.Origin, solved.Reading.place.origin);
        Assert.Equal(32 * 64, smoke.Length);
        Assert.True(smoke[60 * 32 + 4] > 5e-3f);
        Assert.All(Enumerable.Range(0, smoke.Length).Where(static at => at / 32 < 44 || at % 32 >= 20), at => Assert.InRange(smoke[at], 0f, 1e-4f));
    }

    [Fact]
    public void ARefusedSolverNamesItsReasonAndKeepsTheNativeCause() {
        Fin<FluidSimulation> refused = host.Renderer.Fluid(new SimulationDomain(Vector3.One), new FluidResolution(UnitsNet.Length.Zero), new FluidScene()).RunSafe();

        Assert.NotEmpty(Expect.FailedReason(refused, MetalReason.Invalid).Inner.Map(static cause => cause.Message).IfNone(""));
    }

    // --- [PICTURES]

    [Fact]
    public async Task TheSlopesOfABumpRiseBackIntoItsHeightInMeters() {
        const int Side = 64;
        const float Pixel = 0.002f;
        const float Reach = 24f;
        const float Peak = 0.01f;
        PixelExtent extent = PixelExtent.Validated(Side, Side).ThrowIfFail();
        Vector4[] slopes = PixelSamples.Create(Side, Side, static p => {
            Vector2 away = new(p.X - Side / 2f, p.Y - Side / 2f);
            float distance = away.Length();
            float fall = distance is > 0f and < Reach ? -Peak * float.Pi / (2f * Reach * Pixel) * float.Sin(float.Pi * distance / Reach) / distance : 0f;
            return new Vector4(away * fall, 0f, 0f);
        });
        IMTLTexture given = TextureSamples.Texture(host.Renderer.Device, extent, slopes);
        IMTLTexture heights = TextureSamples.Allocate(host.Renderer.Device, extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite);

        _ = await host.Renderer.Solve(new GradientPicture(heights) { Slopes = Some(given), Pixel = UnitsNet.Length.FromMeters(Pixel), Edge = DomainSide.Open })
            .RunAsync(TestContext.Current.CancellationToken);
        Vector4[] risen = TextureSamples.Read(heights);

        Assert.Equal(Peak, risen[Side / 2 * Side + Side / 2].X, Peak * 0.03f);
        Assert.Equal(Peak / 2f, risen[Side / 2 * Side + Side / 2 + (int)Reach / 2].X, Peak * 0.03f);
        Assert.Equal(0f, risen[2 * Side + 2].X, Peak * 0.03f);
    }
}
