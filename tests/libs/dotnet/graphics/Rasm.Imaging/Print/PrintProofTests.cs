using Rasm.Imaging.Print;
using UnitsNet;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintProofTests {
    private static readonly PrintProof s_offset = PrintProof.Offset;

    [Fact]
    public void NewInksTakeTheScreensInPlaceAndOnlyTheInkThatPrintedNeutralsKeepsThatWork() {
        PrintPlate black = s_offset.Plates[0];
        PrintProof inked = s_offset.Inked(PrintInk.RisographFluorescentPink, black.Ink);

        Assert.True(black.Neutral > 0f);
        Assert.Equal<(string, Angle, float)>([("Risograph fluorescent pink", black.Screen.Angle, 0f), ("Offset black", s_offset.Plates[1].Screen.Angle, black.Neutral)],
            inked.Named().Map(static row => (row.Name, row.Plate.Screen.Angle, row.Plate.Neutral)));
    }

    [Fact]
    public void PlatesAlongAFormShareTheirRowsAndKeepTheRosetteOfRationalTangents() {
        double[] degrees = [45d, 75d, 105d, 90d];
        PrintProof turned = s_offset with {
            Plates = s_offset.Plates.Map((plate, index) => plate with { Screen = plate.Screen with { Angle = Angle.FromDegrees(degrees[index]) } }).Strict(),
        };
        Seq<PrintScreen> screens = turned.AlongForm().Plates.Map(static plate => plate.Screen).Strict();

        Assert.Equal<(int, int)>([(3, 0), (3, 1), (1, 3), (2, 2)], screens.Map(static screen => (screen.Run, screen.Rise)));
        Assert.All(screens, static screen => Assert.Equal(0, screen.Field));
        Assert.All(screens.Zip(turned.Plates), static row => Assert.InRange(row.First.Ruling / row.Second.Screen.Ruling, 0.94f, 1.06f));
    }

    [Fact]
    public void AColorInPlaceOfAnInkLeavesTheOtherPlatesAloneAndGivesOffNoLight() {
        PrintProof colored = PrintProof.Risograph.Colored([Css.Red, Css.Blue]);

        Assert.True(PrintProof.Risograph.Plates[1].Ink.Fluorescence.Efficiency > 0f);
        Assert.Equal(0f, colored.Plates[1].Ink.Fluorescence.Efficiency);
        Assert.Equal(PrintProof.Risograph.Plates[2], colored.Plates[2]);
    }
}
