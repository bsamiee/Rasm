namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct RiseLimit(double Rise, Option<MasonryReason> Refusal = default) {
    public static implicit operator RiseLimit(double rise) => new(rise);
}

public sealed record RiseRange(RiseLimit Low, RiseLimit High) {
    public Seq<(double Rise, string Name)> Proportions { get; init; }

    public bool Varies => Low.Rise < High.Rise;

    public bool Holds(double rise) => Low.Rise <= rise && rise <= High.Rise;

    public double Nearest(double rise) => double.Clamp(rise, Low.Rise, High.Rise);
}
