using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using UnitsNet;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorDifference {
    [Description("0 for the same colors, 1 for two unrelated materials")]
    public required float Distance { get; init; }

    [Description("Light the comparison assumed on the second picture over the first, in stops")]
    public required float Stops { get; init; }

    [Description("What that light adds for long, medium and short waves beside its stops")]
    public required Vector3 Tint { get; init; }

    [Description("Which colors went together, by falling share of the picture")]
    public required Seq<(PaletteColor First, PaletteColor Second, float Share)> Matches { get; init; }
}

public sealed record TextureDifference {
    [Description("0 for the same pattern at the same size, 1 for two unrelated materials")]
    public required float Distance { get; init; }

    [Description("Size of the second pattern over the first, 2 for twice as coarse. None unless both widths are known")]
    public required Option<float> Coarseness { get; init; }

    [Description("Width at which the first picture would match the second, when only the second width is known")]
    public required Option<UnitsNet.Length> ImpliedWidth { get; init; }

    [Description("Turn that brings the first pattern onto the second")]
    public required Angle Turn { get; init; }

    [Description("Contrast of the second picture over the first")]
    public required float Contrast { get; init; }

    [Description("Variation of color of the second picture over the first")]
    public required float Chroma { get; init; }

    [Description("Difference in how sharp and how one-sided the marks are, 1 for two unrelated materials")]
    public required float Edges { get; init; }

    [Description("Difference in how the pattern runs after the turn, 1 for two unrelated materials")]
    public required float Direction { get; init; }

    [Description("Above 0 when the second pattern repeats more evenly")]
    public required float Regularity { get; init; }
}

[Description("How far the second appearance is from the first, and why")]
public sealed record AppearanceDifference {
    [Description("Color and texture together at the weights of the search, infinite where neither can be compared")]
    public required float Distance { get; init; }

    public required ColorDifference Color { get; init; }

    [Description("None when either side has no texture")]
    public required Option<TextureDifference> Texture { get; init; }
}
