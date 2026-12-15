using System.Globalization;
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

[SmartEnum]
public sealed partial class Side {
    public static readonly Side Near = new(PhysicalAxis.Horizontal);
    public static readonly Side Far = new(PhysicalAxis.Horizontal);
    public static readonly Side Top = new(PhysicalAxis.Vertical);
    public static readonly Side Bottom = new(PhysicalAxis.Vertical);

    public PhysicalAxis Axis { get; }

    public Side Opposite => Map(near: Far, far: Near, top: Bottom, bottom: Top);

    internal float Share(Stage stage, CultureInfo culture)
        => Switch(
            stage.Panel.Map(static panel => (float)panel.Edge.X).Filter(static edge => edge is 0f or 1f).IfNone(culture.TextInfo.IsRightToLeft ? 0f : 1f),
            near: static near => near,
            far: static near => 1f - near,
            top: static _ => 0f,
            bottom: static _ => 1f);
}
