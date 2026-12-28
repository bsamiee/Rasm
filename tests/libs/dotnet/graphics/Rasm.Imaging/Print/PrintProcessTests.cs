using Rasm.Imaging.Media;
using Rasm.Imaging.Print;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintProcessTests {
    private static readonly PrintProcess s_offset = PrintProcess.Offset;

    [Fact]
    public void NewInksTakeTheScreensInPlaceAndOnlyTheInkThatPrintedNeutralsKeepsThatWork() {
        Print_plate black = s_offset.Plates[0].Settings;
        PrintProcess inked = s_offset.Inked(new SpotInk("Pink", MediaTypes.ink_risograph_fluorescent_pink), new SpotInk("Offset Black", black.ink));

        Assert.True(black.neutral > 0f);
        Assert.Equal<(string, float, float)>([("Pink", black.screen.angle, 0f), ("Offset Black", s_offset.Plates[1].Settings.screen.angle, black.neutral)],
            inked.Plates.Map(static plate => (plate.Name, plate.Settings.screen.angle, plate.Settings.neutral)));
    }

    [Fact]
    public void PlatesAlongAFormShareTheirRowsAndKeepTheRosetteOfRationalTangents() {
        float[] degrees = [45f, 75f, 105f, 90f];
        PrintProcess turned = s_offset with {
            Plates = s_offset.Plates.Map((plate, index) => plate with { Settings = plate.Settings with { screen = plate.Settings.screen with { angle = float.DegreesToRadians(degrees[index]) } } }).Strict(),
        };
        Seq<Print_screen> screens = turned.AlongForm().Plates.Map(static plate => plate.Settings.screen).Strict();

        Assert.Equal<(int, int)>([(3, 0), (3, 1), (1, 3), (2, 2)], screens.Map(static screen => (screen.run, screen.rise)));
        Assert.All(screens, static screen => Assert.Equal(0u, screen.field));
        Assert.All(screens.Zip(turned.Plates), static row => Assert.InRange(row.First.ruling / row.Second.Settings.screen.ruling, 0.94f, 1.06f));
    }

    [Fact]
    public void AColorInPlaceOfAnInkLeavesTheOtherPlatesAloneAndGivesOffNoLight() {
        PrintProcess colored = PrintProcess.Risograph.Colored([Css.Red, Css.Blue]);

        Assert.True(PrintProcess.Risograph.Plates[1].Settings.ink.fluorescence.efficiency > 0f);
        Assert.Equal(0f, colored.Plates[1].Settings.ink.fluorescence.efficiency);
        Assert.Equal(PrintProcess.Risograph.Plates[2], colored.Plates[2]);
    }
}
