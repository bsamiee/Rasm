using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stage(SKRect Bounds, float Scale) {
    public Option<(UnitPoint Edge, SKRect Frame)> Panel { get; init; }
    public Seq<StageRegion> Regions { get; init; }
    public HashMap<Key, SKPoint> Targets { get; init; }
    public bool Moving { get; init; }
    public bool Window { get; init; }
    public Activity Activity { get; init; } = Activity.Active;
}

public sealed record StageRegion(Key Key, SKRect Frame) {
    public Seq<SKRect> Occupied { get; init; }
    public Option<(Unicolour Darkest, Unicolour Lightest)> Beneath { get; init; }
}

[SmartEnum]
public sealed partial class Activity {
    public static readonly Activity Active = new();
    public static readonly Activity Inactive = new();
    public static readonly Activity Hidden = new();
}
