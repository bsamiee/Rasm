using Rasm.Imaging.Media;
using Rasm.Imaging.Print;
using Rasm.Testing;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintProcessTests {
    private static readonly PrintProcess s_offset = MediaTypes.print_process_offset;

    [Fact]
    public void EachPlateCarriesTheNameOfItsInkInPrintOrder()
        => Assert.Equal<string>(["Offset Black", "Offset Cyan", "Offset Magenta", "Offset Yellow"], s_offset.Plates.Map(static plate => plate.Name));

    [Fact]
    public void TheInkThatPrintsNeutralsKeepsThatWorkInAnyOrder() {
        PrintProcess reversed = s_offset.Ordered(toSeq(s_offset.Plates.Reverse()));

        Assert.Equal((0u, 3u), (s_offset.Separation.key, reversed.Separation.key));
        Assert.Equal("Offset Black", reversed.Plates[3].Name);
    }

    [Fact]
    public void InksOfAnotherSetTakeTheScreensInPlaceAndLeaveNoPlateForNeutrals() {
        PrintProcess spots = s_offset.Inked(new SpotInk("Pink", MediaTypes.ink_risograph_fluorescent_pink), new SpotInk("Blue", MediaTypes.ink_risograph_blue));

        Assert.Equal<(string, float)>([("Pink", s_offset.Plates[0].Settings.screen.angle), ("Blue", s_offset.Plates[1].Settings.screen.angle)],
            spots.Plates.Map(static plate => (plate.Name, plate.Settings.screen.angle)));
        Assert.True(spots.Separation.key >= spots.Plates.Count);
    }

    [Fact]
    public void AColorInPlaceOfAnInkLeavesTheOtherPlatesAlone() {
        PrintProcess colored = s_offset.Colored([Css.Red]);

        Assert.NotEqual(s_offset.Plates[0], colored.Plates[0]);
        Assert.Equal(s_offset.Plates.Tail, colored.Plates.Tail);
    }
}
