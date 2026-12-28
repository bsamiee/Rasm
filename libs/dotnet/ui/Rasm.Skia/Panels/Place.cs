using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Panels;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Place {
    public sealed record Panel : Place;

    public sealed record Beside(Option<Key> Source = default) : Place {
        public Option<UnitPoint> Side { get; init; }
        public StyleLength Gap { get; init; } = Styling.Gap.Row;
        public bool Flips { get; init; } = true;
    }

    public sealed record Floating(params Seq<UnitPoint> At) : Place {
        public Region Region { get; init; } = Region.Stage;
        public bool Overlaps { get; init; }
        public bool Movable { get; init; }
    }

    public sealed record Pointer : Place {
        public Option<StyleLength> Offset { get; init; }
        internal Option<Spot> Anchor { get; init; }
    }

    public sealed record Modal : Place;

    public Place Anchored(Option<Spot> spot) => this is Pointer pointer ? pointer with { Anchor = spot || pointer.Anchor } : this;
}

[SmartEnum]
public sealed partial class Region {
    public static readonly Region Stage = new();
    public static readonly Region Active = new();
    public static readonly Region Each = new();
}
