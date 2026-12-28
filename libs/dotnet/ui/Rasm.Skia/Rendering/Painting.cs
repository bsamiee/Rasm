using Rasm.Editing;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Painting {
    internal LayoutNode Root { get; }
    internal FontCollection Fonts { get; }
    internal NodaTime.Duration Now { get; }
    internal Option<Placements> PlacementIndex { get; init; }
    internal HashMap<Seq<Key>, SKPoint> Shifts { get; init; }
    internal HashMap<Seq<Key>, Scroller> Scrollers { get; init; }
    internal HashSet<Seq<Key>> InFlight { get; init; }
    internal Option<(Seq<PlacedNode> Nodes, float Opacity)> Held { get; init; }
    internal Seq<Departure> Leaving { get; init; }
    internal HashMap<Seq<Key>, (PlacedNode Plot, LayoutNode Overlay)> Overlays { get; init; }
    internal HashMap<Seq<Key>, HashMap<StyleState, float>> Tones { get; init; }
    internal Option<(PlacedNode Node, float Weight)> Ring { get; init; }
    internal Option<(Seq<Key> Path, SKPoint At)> Pointer { get; init; }
    internal HashMap<Seq<Key>, BackdropShape> Backed { get; init; }
    internal Option<TextSession> Entering { get; init; }

    internal Painting(LayoutNode root, FontCollection fonts, NodaTime.Duration now) => (Root, Fonts, Now) = (root, fonts, now);

    public SKRect Bounds => Root.SubtreeBounds;

    public bool Extended
        => SkiaColors.ExceedsSrgb(Gamut)
            || Roots.Exists(static root => root.HasTrait(NodeTrait.Extended))
            || (Root.Cascade.Theme.Host.Headroom > 1f && Roots.Exists(static root =>
                root.Preorder.Exists(static node => (node.View.Style.Role.IsSome && node.Style.Inputs.RequestsHeadroom)
                    || node.View is View.Image { Rules.Scale.IsSome: true } || (node.View is View.Mark && node.Style.Cascaded.Scale.IsSome))));

    internal Configuration Gamut => Root.Cascade.Theme.Theme.ColorScheme.Gamut;

    internal bool Blends => Roots.Exists(static root => root.HasTrait(NodeTrait.Blended));

    internal Seq<LayoutNode> Roots => (Root.Cons(Leaving.Map(static left => left.Last)) + Overlays.Values.ToSeq().Map(static held => held.Overlay)).Strict();

    public Option<Seq<SKRect>> Placed(params Seq<Key> nodes) {
        Seq<LayoutNode> laid = Root.Preorder.Strict();
        Placements places = PlacementIndex.IfNone(() => new Placements(toHashMap(laid.Map(static held => (held.Path, held))), [], SKRect.Create(Root.Frame.Size)));
        return nodes.Traverse(node => laid.Find(held => node.Ends(held.Path)).Bind(held => places.Frame(held.Path))).As();
    }

    public ResourceLease Retain() {
        ResourceLease lease = new();
        Roots.Bind(static root => root.Preorder).Choose(static node => node.View.Case<View.Image>().Map(static image => image.Source))
            .Distinct().Choose(static source => source.Retain()).Iter(lease.Pin);
        return lease;
    }
}

internal sealed record Departure(LayoutNode Last, NodePlace Place, SKPoint At, float Opacity);
