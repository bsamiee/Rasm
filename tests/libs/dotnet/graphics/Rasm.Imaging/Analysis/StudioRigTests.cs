using Rasm.Imaging.Analysis;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StudioRigTests {
    [Fact]
    public void AGlossRigKeepsTheShapeAndFadeOfItsStripsAndItsNarrowCards() {
        StudioRig gloss = StudioRig.Presets.Find(static preset => preset.Key is "gloss").Map(static preset => preset.Value).ValueUnsafe();

        Assert.All(gloss.Lamps, static lamp => Assert.Equal((StudioEmitter.Rectangle, 0.25f, 0.5f, 0.5f), (lamp.Emitter, lamp.Aspect, lamp.Edge, lamp.Fade)));
        Assert.All(gloss.Cards, static card => Assert.Equal(0.25f, card.Aspect));
    }

    [Theory]
    [InlineData(60d, 0.084f, 86_655d, 15_224d)]
    [InlineData(5d, 0.084f, 1_276d, 5_376d)]
    [InlineData(40d, 0.45f, 33_496d, 33_232d)]
    public void ADayBringsLevelGroundTheLuxEveryHostGivesIt(double elevation, float haze, double sun, double sky) {
        StudioRig rig = new StudioDay { Elevation = UnitsNet.Angle.FromDegrees(elevation), Haze = haze }.Rig;

        double facing = (double)rig.Illuminance.Lux;
        Assert.Equal(sun, facing * double.Sin(double.DegreesToRadians(elevation)), 0.001d * sun);
        Assert.Equal(sky, facing * rig.Sky.Level, 0.001d * sky);
    }
}
