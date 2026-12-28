using System.ComponentModel;
using UnitsNet;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Accumulation {
    public static Accumulation Default { get; } = new();

    [Description("Time in which the weight of a frame halves")]
    public NodaTime.Duration HalfLife { get; init; } = NodaTime.Duration.FromSeconds(0.5d);

    [Description("Time in which the short memory halves that tells a change of light from noise")]
    public NodaTime.Duration Response { get; init; } = NodaTime.Duration.FromSeconds(0.05d);

    [Description("Deviations history may lie from its neighborhood, infinite for no limit")]
    public float Clip { get; init; } = 1.25f;

    [Description("Standard errors that count as a change of light, infinite to keep history through any")]
    public float Certainty { get; init; } = 3f;

    [Description("Share of its distance a surface may be off and still be the same one")]
    public float Separation { get; init; } = 0.02f;

    [Description("Angle a surface may turn and still be the same one")]
    public Angle Turn { get; init; } = Angle.FromDegrees(25);

    public bool IsValid => Clip > 0f && Certainty > 0f && Separation > 0f && Turn > Angle.Zero;
}

public sealed record AccumulationFilter {
    public static AccumulationFilter Default { get; } = new();

    [Description("Passes that let a pixel borrow light from its own surface, each reaching twice as far as the one before")]
    public int Rounds { get; init; } = 4;

    [Description("Samples after which a pixel keeps its own light")]
    public float Settled { get; init; } = 32f;

    public bool IsValid => Rounds is > 0 and < 32 && Settled > 0f;
}
