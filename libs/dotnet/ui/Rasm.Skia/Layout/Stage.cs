using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("The area a host gives its panes, in points from its top left corner, with the pixels each point takes")]
public sealed record Stage(SKRect Bounds, float Scale) {
    [Description("The docked panel, by the edge of the area it stands at")]
    public Option<(UnitPoint Edge, SKRect Frame)> Panel { get; init; }
    [Description("The panel stands in another window than the views, so Tab goes round through both")]
    public bool PanelFloats { get; init; }
    [Description("The views of the application that panes float over")]
    public Seq<StageRegion> Regions { get; init; }
    public Option<Key> ActiveRegion { get; init; }
    [Description("Where things of the application stand that a pane can be placed beside")]
    public HashMap<Key, SKPoint> Targets { get; init; }
    [Description("The view below is being turned, moved or zoomed")]
    public bool Moving { get; init; }
    [Description("The application itself is dragging something, so panes that fade while something is held fade")]
    public bool Holding { get; init; }
    [Description("The panes have a window of their own. Elsewhere Escape gives the keyboard back to the application at last")]
    public bool Window { get; init; }
    public StagePhase Phase { get; init; } = StagePhase.Active;

    public Option<PhysicalAxis> PanelAxis => Panel.Map(static panel => panel.Edge == UnitPoint.Top || panel.Edge == UnitPoint.Bottom ? PhysicalAxis.Horizontal : PhysicalAxis.Vertical);

    public Option<UnitPoint> DockEdge => Panel.Map(static panel => panel.Edge).Filter(static edge => (edge.X == Fraction.Half) != (edge.Y == Fraction.Half));

    public Option<StageRegion> Active => ActiveRegion.Bind(key => Regions.Find(held => held.Key == key)) || Regions.Head;

    internal Stage Untoned => Regions.Exists(static region => region.Beneath.IsSome)
        ? this with { Regions = Regions.Map(static region => region with { Beneath = None }).Strict() } : this;

    public Option<SKRect> Detached(Option<Key> region) => region.Bind(key => Regions.Find(held => held.Key == key)).Bind(static held => held.Window);

    public static Option<(UnitPoint Edge, SKRect Frame)> Edged(SKRect covered, SKRect panel)
        => panel.IsEmpty || covered.IsEmpty ? None : Some(Seq(
                (Edge: UnitPoint.Trailing, Exposed: (panel.Right - covered.Right) / panel.Width),
                (Edge: UnitPoint.Leading, Exposed: (covered.Left - panel.Left) / panel.Width),
                (Edge: UnitPoint.Bottom, Exposed: (panel.Bottom - covered.Bottom) / panel.Height),
                (Edge: UnitPoint.Top, Exposed: (covered.Top - panel.Top) / panel.Height))
            .MaxBy(static side => float.Min(side.Exposed, 1f)))
            .Filter(static side => side.Exposed > 0f)
            .Map(side => (side.Edge, SKRect.Create(panel.Left - covered.Left, panel.Top - covered.Top, panel.Width, panel.Height)));
}

public sealed record StageRegion(Key Key, SKRect Frame) {
    public Option<SKRect> Available { get; init; }
    public Seq<SKRect> Occupied { get; init; }
    public Seq<SKRect> Subjects { get; init; }
    public Option<ToneField> Beneath { get; init; }
    public Option<SKRect> Window { get; init; }
}

[SmartEnum]
public sealed partial class StagePhase {
    public static readonly StagePhase Active = new();
    public static readonly StagePhase Inactive = new();
    public static readonly StagePhase Hidden = new();
}

[SmartEnum]
public sealed partial class Side {
    public static readonly Side Leading = new(PhysicalAxis.Horizontal);
    public static readonly Side Trailing = new(PhysicalAxis.Horizontal);
    public static readonly Side Top = new(PhysicalAxis.Vertical);
    public static readonly Side Bottom = new(PhysicalAxis.Vertical);

    public PhysicalAxis Axis { get; }

    public Side Opposite => Map(leading: Trailing, trailing: Leading, top: Bottom, bottom: Top);
}
