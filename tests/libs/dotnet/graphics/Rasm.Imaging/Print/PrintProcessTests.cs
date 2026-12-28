using Rasm.Imaging.Media;
using Rasm.Imaging.Print;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintProcessTests {
    private static readonly PrintProcess s_offset = PrintProcess.Offset;

    [Fact]
    public void EachPlateCarriesTheNameOfItsInkInPrintOrder()
        => Assert.Equal<string>(["Offset Black", "Offset Cyan", "Offset Magenta", "Offset Yellow"], s_offset.Plates.Map(static plate => plate.Name));

    [Fact]
    public void TheInkThatPrintsNeutralsKeepsThatWorkInAnyOrder() {
        PrintProcess reversed = s_offset.Inked(s_offset.Plates.Rev().Map(static plate => new SpotInk(plate.Name, plate.Settings.ink)));
        float neutral = s_offset.Plates[0].Settings.neutral;

        Assert.True(neutral > 0f);
        Assert.Equal<(string, float)>([("Offset Yellow", 0f), ("Offset Magenta", 0f), ("Offset Cyan", 0f), ("Offset Black", neutral)],
            reversed.Plates.Map(static plate => (plate.Name, plate.Settings.neutral)));
    }

    [Fact]
    public void InksOfAnotherSetTakeTheScreensInPlaceAndLeaveNoPlateForNeutrals() {
        PrintProcess spots = s_offset.Inked(new SpotInk("Pink", MediaTypes.ink_risograph_fluorescent_pink), new SpotInk("Blue", MediaTypes.ink_risograph_blue));

        Assert.Equal<(string, float, float)>([("Pink", s_offset.Plates[0].Settings.screen.angle, 0f), ("Blue", s_offset.Plates[1].Settings.screen.angle, 0f)],
            spots.Plates.Map(static plate => (plate.Name, plate.Settings.screen.angle, plate.Settings.neutral)));
    }

    [Fact]
    public void AColorInPlaceOfAnInkLeavesTheOtherPlatesAloneAndGivesOffNoLight() {
        PrintProcess colored = PrintProcess.Risograph.Colored([Css.Red, Css.Blue]);

        Assert.True(PrintProcess.Risograph.Plates[1].Settings.ink.fluorescence.efficiency > 0f);
        Assert.Equal(0f, colored.Plates[1].Settings.ink.fluorescence.efficiency);
        Assert.Equal(PrintProcess.Risograph.Plates[2], colored.Plates[2]);
    }
}
