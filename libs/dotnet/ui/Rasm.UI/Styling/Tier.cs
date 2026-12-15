using Rasm.UI.Editing.Values;
using Rasm.UI.Media;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Tier {
    public static readonly Tier Panel = new(StyleRole.Panel),
        Card = new(StyleRole.Card),
        Strip = new(StyleRole.Strip),
        Tag = new(StyleRole.Tag),
        Menu = new(StyleRole.Menu),
        Modal = new(StyleRole.Dialog),
        Body = new(StyleRole.Body);

    public StyleRole Role { get; }
}

public sealed record TierStyle(Backdrop Backdrop, Gap Inset) {
    private static readonly Backdrop.Blur s_frost = new(Gap.Margin) { Saturation = 1.8d };

    public static HashMap<Tier, TierStyle> Standard { get; } = [
        (Tier.Panel, new TierStyle(new Backdrop.Solid(), Gap.Inset)),
        (Tier.Card, new TierStyle(s_frost, Gap.Inset) { Elevation = 1f }),
        (Tier.Strip, new TierStyle(s_frost, Gap.Row) { Elevation = 1f }),
        (Tier.Tag, new TierStyle(s_frost with { Radius = Gap.Float }, Gap.Inner) { Elevation = 0.5f }),
        (Tier.Menu, new TierStyle(s_frost, Gap.Row) { Elevation = 1f }),
        (Tier.Modal, new TierStyle(s_frost, Gap.Inset) { Elevation = 1.5f }),
        (Tier.Body, new TierStyle(new Backdrop.Solid(), Gap.Cell)),
    ];

    public float Elevation { get; init; }
    public Fraction Least { get; init; }
}

public closed record Backdrop {
    public sealed record Solid : Backdrop;

    public sealed record Blur(Measure Radius) : Backdrop {
        public double Saturation { get; init; } = 1d;
        public Seq<Filter> Filters { get; init; }
    }

    public sealed record Glass(GlassStyle Style) : Backdrop {
        public Measure Spacing { get; init; } = Gap.Float;
        public Option<float> Refraction { get; init; }
        public Seq<Filter> Filters { get; init; }
    }
}

[SmartEnum]
public sealed partial class GlassStyle {
    public static readonly GlassStyle Regular = new(), Clear = new();
}
