using Rasm.Masonry.Arches;

namespace Arches.Placement;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RingProportions(ArchRing Share) {
    public Option<double> Deepest { get; init; }

    private double LeastCrown { get; init; }

    public static RingProportions Of(ArchType type)
        => type.HasSkewback
            ? new(new ArchRing(0.1, 0.25)) { Deepest = Some(0.8), LeastCrown = 0.22 }
            : new(new ArchRing(1d / 12d, 0.25)) { Deepest = Some(0.8) };

    public ArchRing Sized(double span, double metres)
        => Share with {
            Crown = double.Max(Share.Crown * span, LeastCrown / metres),
            Joint = Share.Joint / metres,
            Step = Share.Step / metres,
            Depth = Deepest.Map(deepest => double.Min(Share.Depth * span, deepest / metres)).IfNone(Share.Depth * span),
        };

    public RingProportions Taking(ArchType type) {
        RingProportions next = Of(type);
        return this with { Share = Share with { Crown = next.Share.Crown }, LeastCrown = next.LeastCrown };
    }

    public RingProportions Remembered(ArchRing ring, double span, double metres, bool walled, bool typed) {
        ArchRing share = ring with { Crown = ring.Crown / span, Joint = ring.Joint * metres, Step = ring.Step * metres, Depth = ring.Depth / span };
        return walled || (!typed && Deepest.IsSome && ring.Depth.Equals(Sized(span, metres).Depth))
            ? this with { Share = share with { Depth = Share.Depth }, LeastCrown = 0d }
            : new(share);
    }
}
