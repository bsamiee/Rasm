using Rasm.Skia.Layout;
using Rasm.Skia.Plotting;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CaptionPlace {
    public static readonly CaptionPlace Within = new(None, leads: false);
    public static readonly CaptionPlace Hidden = new(None, leads: false);
    public static readonly CaptionPlace Above = new(PhysicalAxis.Vertical, leads: true);
    public static readonly CaptionPlace Below = new(PhysicalAxis.Vertical, leads: false);
    public static readonly CaptionPlace Leading = new(PhysicalAxis.Horizontal, leads: true);
    public static readonly CaptionPlace Trailing = new(PhysicalAxis.Horizontal, leads: false);

    internal Option<PhysicalAxis> Beside { get; }
    internal bool Leads { get; }

    public bool ShowsName => Beside == Some(PhysicalAxis.Vertical);
}

public sealed record SliderStyle : Monoid<SliderStyle> {
    public static SliderStyle Empty { get; } = new();

    public Option<CaptionPlace> Caption { get; init; }
    public Option<bool> MarksDefault { get; init; }
    public Option<bool> ShowsArrows { get; init; }
    public Option<AxisRange> Band { get; init; }
    public Option<BoxSizing> Thumb { get; init; }

    public SliderStyle Combine(SliderStyle rhs)
        => new() {
            Caption = rhs.Caption | Caption,
            MarksDefault = rhs.MarksDefault | MarksDefault,
            ShowsArrows = rhs.ShowsArrows | ShowsArrows,
            Band = rhs.Band | Band,
            Thumb = rhs.Thumb | Thumb,
        };
}
