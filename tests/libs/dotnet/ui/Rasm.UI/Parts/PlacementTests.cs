using Rasm.UI.Editing.Values;
using Rasm.UI.Parts;
using Xunit;

namespace Rasm.UI.Tests.Parts;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlacementTests {

    [Fact]
    public void AtSplitsUnitIntervalIntoTwoOrThreeBands()
        => Assert.All(Seq<(float Value, bool Nests, Placement Expected)>(
            (0.0f, false, Placement.Before),
            (0.49f, false, Placement.Before),
            (0.50f, false, Placement.After),
            (1.0f, false, Placement.After),
            (0.0f, true, Placement.Before),
            (0.32f, true, Placement.Before),
            (0.50f, true, Placement.Inside),
            (0.68f, true, Placement.After),
            (1.0f, true, Placement.After)),
            static row => Assert.Equal(row.Expected, Placement.At(Fraction.Validated(row.Value).ThrowIfFail(), row.Nests)));
}
