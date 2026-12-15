using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Painting {
    internal Painting(LayoutNode root, Shaping shaping, NodaTime.Duration now) => (Root, Shaping, Now) = (root, shaping, now);

    public SKRect Bounds => Root.SubtreeBounds;

    public bool Extended
        => Root.Cascade.Theme.Host.Headroom > 1f
            || Root.Cascade.Theme.Theme.Palette.Gamut.Rgb != RgbConfiguration.StandardRgb
            || !Root.Bearing(NodeTrait.Extended).IsEmpty;

    internal LayoutNode Root { get; }
    internal Shaping Shaping { get; }
    internal NodaTime.Duration Now { get; }
    internal HashMap<Seq<Key>, SKPoint> Shifts { get; init; }
    internal HashMap<Seq<Key>, Scroller> Scrollers { get; init; }
    internal HashMap<Seq<Key>, Tweened> Tweens { get; init; }
    internal Seq<Departure> Leaving { get; init; }
    internal HashMap<Seq<Key>, (PlacedNode Plot, LayoutNode Overlay)> Overlays { get; init; }
    internal HashMap<Seq<Key>, HashMap<StyleState, float>> Tones { get; init; }
    internal Option<(PlacedNode Node, float Weight)> Ring { get; init; }
    internal Option<(Seq<Key> Path, SKPoint At)> Pointer { get; init; }
    internal HashSet<Seq<Key>> Backed { get; init; }
}

internal sealed record Tweened {
    internal SKPoint Shift { get; init; }
    internal Option<SKSize> Clip { get; init; }
    internal Option<float> Opacity { get; init; }
    internal Option<Matrix4x4> Transform { get; init; }
    internal Option<PlotPlane> Plane { get; init; }
    internal Option<Figure> Figure { get; init; }
}

internal sealed record Departure(LayoutNode Last, NodePlace Place, SKPoint At, float Opacity);
