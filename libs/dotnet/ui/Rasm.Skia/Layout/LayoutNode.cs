using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Runtime.CompilerServices;
using BitFaster.Caching.Lru;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<uint>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class NodeTrait {
    public static readonly NodeTrait Timed = new(1u << 0, static layout => layout.Timed);
    public static readonly NodeTrait Expiring = new(1u << 1, static layout => layout.View.Behavior.Expires.IsSome);
    public static readonly NodeTrait Pointing = new(1u << 2, static layout => layout.View is View.Plotted { Pointed.IsSome: true } or View.Plotted { Crosshair.IsSome: true });
    public static readonly NodeTrait Watching = new(1u << 3, static layout => layout.View is { Behavior.Part.IsSome: true }
        or View.Plotted { Hovered.IsSome: true } or View.Plotted { Pointed.IsSome: true });
    public static readonly NodeTrait Highlighted = new(1u << 4, static layout => layout.View.Style.States.Contains(StyleState.Highlighted));
    public static readonly NodeTrait Scrolling = new(1u << 5, static layout => layout.View.Case<View.Scroll>().IsSome);
    public static readonly NodeTrait Shifting = new(1u << 6, static layout => layout.View is View.Scroll
        || layout.Children.Exists(static child => child.View.BoxSizing.Sticks.IsSome));
    public static readonly NodeTrait Listing = new(1u << 7, static layout => layout.View is View.List);
    public static readonly NodeTrait Drawing = new(1u << 8, static layout => layout.View is View.Component);
    public static readonly NodeTrait Hosting = new(1u << 9, static layout => layout.View is View.Native || (layout.View.Style.Role.IsSome && layout.Style.Backdrop.IsSome));
    public static readonly NodeTrait Transiting = new(1u << 10, static layout => layout.Style.Transition.Exists(static curve => curve.Animates));
    public static readonly NodeTrait Shortcut = new(1u << 11, static layout => layout.View.Spoken.Shortcut.IsSome);
    public static readonly NodeTrait Blended = new(1u << 12, static layout => layout.Style.Cascaded.Blend.IsSome);
    public static readonly NodeTrait Extended = new(1u << 13, static layout =>
        layout.View is View.Image { Source.Info: { ColorType: SKColorType.RgbaF16 or SKColorType.RgbaF32 } or { ColorSpace.IsSrgb: false } });
    public static readonly NodeTrait LivePicture = new(1u << 14, static layout => layout.View is Controls.Images.LivePicture);
    public static readonly NodeTrait Opening = new(1u << 15, static layout => layout.View is View.Opening || !layout.View.Behavior.Menu.IsEmpty);

    [UseDelegateFromConstructor]
    internal partial bool Marks(LayoutNode layout);

    internal static uint Evaluate(LayoutNode layout) => toSeq(Items).Fold(0u, (mask, trait) => trait.Marks(layout) ? mask | trait.Key : mask);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record LayoutPass(HashMap<Seq<Key>, LayoutNode> Prior,
    HashMap<Seq<Key>, HashSet<StyleState>> Live, Shaping Shaping, QuantityFormat Format, Tier Tier, float Width) {
    internal HashMap<Seq<Key>, SKRect> Shown { get; init; }
    internal HashSet<Seq<Key>> Changed { get; init; }
    internal Option<Seq<Key>> Hovered { get; init; }
    internal bool Mirrors { get; init; } = Format.Culture.TextInfo.IsRightToLeft;
}

internal sealed record AvailableSpace(LayoutPass Pass, LayoutNode Layout, PhysicalAxis Along) {
    internal float Start => Along.Of(Layout.ContentBox.Location);
    internal float Space => Along.Of(Layout.ContentBox.Size);
    internal float FittingSpace => float.Max(0f, MathF.BitIncrement(Along.End(Layout.Frame)) - Along.Of(Layout.Frame.Location) - 2f * Layout.Inset);
    internal (float Start, float Extent) Band => (Start, Space);

    internal float Flowed(float start, float extent) => Along == PhysicalAxis.Horizontal && Pass.Mirrors ? 2f * Start + Space - start - extent : start;
}

internal closed record LayoutNode {
    private static readonly Lazy<float> s_nothing = new(0f);
    private static readonly ConditionalWeakTable<LayoutNode, FastConcurrentLru<(bool Min, PhysicalAxis Along, int ProposalBits), float>> s_measurements = [];
    private readonly object _structure = new();

    public virtual bool Equals([NotNullWhen(true)] LayoutNode? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [FACTS]

    internal required Seq<Key> Path { get; init; }
    internal required View View { get; init { field = value; Settled = None; } }
    internal required Cascade Cascade { get; init; }
    internal required Cascade Inner { get; init; }
    internal required RoleStyle Style { get; init; }
    internal HashSet<StyleState> Live { get; init; }
    internal HashMap<int, float> Columns { get; init; }
    internal HashMap<Key, float> MeasuredExtents { get; init; }
    internal Option<VirtualExtentIndex> Virtual { get; init; }
    internal bool Mirrors { get; init; }
    internal SKSize Intrinsic { get; init; }
    internal Lazy<float> Least { get; init; } = s_nothing;
    internal SKRect Frame { get; init { field = value; Settled = None; } }
    internal SKRect Data { get; init; }
    internal Corners Corners { get; init; }
    internal Seq<LayoutNode> Children { get; init { field = value; Settled = None; } }
    internal Seq<LayoutNode> Members { get; init { field = value; Settled = None; } }
    internal Seq<int> Ordinals { get; init; }
    private Option<(Option<PlotFrame> Plot, Option<float> Rounded, SKRect Ink, SKRect Reach,
        SKRect Touch, uint Self, uint Subtree)> Settled { get; init; }

    internal float CachedMeasurement(bool min, PhysicalAxis along, float proposal, Func<LayoutNode, float> compute)
        => s_measurements.GetValue(this, static _ => new FastConcurrentLru<(bool, PhysicalAxis, int), float>(capacity: 16))
            .GetOrAdd((min, along, BitConverter.SingleToInt32Bits(proposal)), static (_, state) => state.Compute(state.Node), (Node: this, Compute: compute));

    // --- [PROJECTIONS]

    internal SKRect ContentBox {
        get {
            float inset = Inset;
            return SKRect.Create(inset, inset, float.Max(0f, Frame.Width - 2f * inset), float.Max(0f, Frame.Height - 2f * inset));
        }
    }

    private SKRect InkBounds => Settled.Map(static held => held.Ink).IfNone(() => Ink(None));

    private SKRect LayerBounds => Settled.Map(static held => held.Reach).IfNone(InkBounds);

    internal Seq<Filter> Filters => View.Style.Role.IsSome ? Style.Filters : [];

    internal SKRect Painted => Filter.Expand(Filters, InkBounds);

    internal SKRect SubtreeBounds => Filter.Expand(Filters, LayerBounds);

    internal SKRect Touch => Settled.Map(static held => held.Touch).IfNone(InkBounds);

    internal SKRect LocalSubtreeBounds => NodePlace.Absolute(SubtreeBounds, SKPoint.Empty - Frame.Location);

    internal SKRect LocalLayerBounds => NodePlace.Absolute(LayerBounds, SKPoint.Empty - Frame.Location);

    internal Seq<LayoutNode> Preorder => toSeq(SuperEnumerable.TraverseDepthFirst(this, static held => held.Children));

    internal Seq<Icon.Art> Artwork
        => (View.Case<View.Glyph>().Map(static glyph => glyph.Icon).ToSeq()
            + (View.Style.Role.IsSome || View.Traced.IsSome ? Style.Inputs.Arts : [])
            + View.Traced.ToSeq().Bind(static figure => figure.Art).Map(static marker => marker.Icon))
            .Choose(static icon => Optional(icon as Icon.Art));

    internal bool Timed
        => (View.Style.Role.IsSome && Style.Inputs.Timed) || View is View.Image { Source: ImageSource.Encoded { Animated: true } }
            || Artwork.Exists(art => art.AnimatedIn(Inner.Background));

    internal bool Visible => Alpha > 0f;

    internal Option<SKMatrix> Transform => View.Style.Transform.Map(turn => Turned(turn, SKPoint.Empty));

    internal float Inset => View.Style.Role.IsSome ? Style[StyleLength.Inset] : 0f;

    internal bool HasBackground => View.Style.Role.IsSome && View.AcceptsBackground && (!Style.Fills.IsEmpty || !Style.Strokes.IsEmpty);

    internal bool ClipsContent => View.Style.Role.IsSome && Style.Cascaded.Clip.Exists(static clip => clip is Clipping.Content);
    internal bool Clips(View child) => View.Clips(child) || ClipsContent;

    internal bool IsHandle => Path.Last == Some(Key.Slot.Handle);

    internal Option<Text> TextNode
        => this switch {
            Text text => text,
            Box => None,
        };

    internal float Alpha => (float)View.Style.Opacity * (ReferenceEquals(Style, Cascade.Enclosing) ? 1f : Style.Opacity);

    internal Option<Seq<Key>> Lead => View.Behavior.Part.Bind(part => part.Revealed(this));

    private HashSet<StyleState> States => View.Style.States.Union(Live);

    private float Overhang => View.Style.Role.IsSome || View.Traced.IsSome ? Style.Overhang : 0f;

    private protected virtual SKRect Ink(Option<PlotFrame> plot) => SKRect.Inflate(Frame, Overhang, Overhang);

    private Option<float> Rounded => Settled.Bind(static held => held.Rounded);

    internal Option<PlotFrame> Plotted(SKPoint origin) => View.Case<View.Plotted>().Map(plotted => plotted.Plane.In(Data).Translated(origin));

    private uint SelfTraits => Settled.Map(static held => held.Self).IfNone(() => NodeTrait.Evaluate(this));

    private uint SubtreeTraits => Settled.Map(static held => held.Subtree).IfNone(() => SelfTraits);

    internal bool HasTrait(NodeTrait trait) => (SubtreeTraits & trait.Key) is not 0u;

    internal bool SameStructure(LayoutNode other) => ReferenceEquals(_structure, other._structure);

    internal Seq<LayoutNode> Bearing(NodeTrait trait) => HasTrait(trait)
        ? toSeq(SuperEnumerable.TraverseDepthFirst(this, node => node.Children.Filter(child => child.HasTrait(trait))))
            .Filter(node => (node.SelfTraits & trait.Key) is not 0u)
        : [];

    internal Sizing Sized(PhysicalAxis along) => along.Map(horizontal: View.BoxSizing.Width, vertical: View.BoxSizing.Height);

    internal RoleStyle Styled(StyleRole role) => Cascade.Resolve(role, States);

    internal RoleStyle Within(StyleRole role) => Inner.Resolve(role, States);

    internal SKRect Pictured(View.Image image) => image.Rules.Fit.Fitted(ContentBox, Layouts.Points(image));

    internal SKRect Flowed(SKRect rect, bool mirrors) => mirrors ? SKRect.Create(2f * ContentBox.MidX - rect.Right, rect.Top, rect.Width, rect.Height) : rect;

    internal SKMatrix Turned(SKMatrix turn, SKPoint origin) {
        SKPoint pivot = new(origin.X + Frame.Width / 2f, origin.Y + Frame.Height / 2f);
        return SKMatrix.CreateTranslation(-pivot.X, -pivot.Y).PostConcat(turn).PostConcat(SKMatrix.CreateTranslation(pivot.X, pivot.Y));
    }

    // --- [SETTLING]

    internal LayoutNode Cornered(Option<PlotFrame> plot = default)
        => Settled.Filter(held => held.Plot == plot).Map(_ => this).IfNone(() => {
            Option<PlotFrame> inner = Plotted(SKPoint.Empty) || plot.Map(held => held.Translated(SKPoint.Empty - Frame.Location));
            Seq<LayoutNode> children = Children.Map(child => child.Cornered(inner)).Strict();
            Seq<float> inside = children.Choose(static child => child.Rounded).Strict();
            float innerRadius = inside.Max(0f);
            Rounding rounding = Cascade.Theme.Theme.Rounding;
            Option<float> most = rounding.Most.Map(Cascade.Theme.Points);
            float radius = (View.Style.Role.IsSome, Style.Shape is Shape.Capsule, Style.Cascaded.Lengths.ContainsKey(StyleLength.Radius), inside.IsEmpty) switch {
                (false, _, _, _) => 0f,
                (true, true, _, _) => float.Min(Frame.Width, Frame.Height) / 2f,
                (true, false, true, _) => Style[StyleLength.Radius],
                (true, false, false, true) => most.Fold(rounding.Share * Cascade.Theme.Control, float.Min),
                (true, false, false, false) => most.Fold(innerRadius + Inset, float.Min),
            };
            Corners corners = new Corners(new Vector4(radius)).Fitted(Frame.Size);
            SKRect Projected(LayoutNode child, SKRect box)
                => NodePlace.Absolute(child.View.Style.Transform.Map(turn => child.Turned(turn, child.Frame.Location).MapRect(box)).IfNone(box), Frame.Location);

            SKRect ink = Ink(plot);
            float touch = Style[StyleLength.Reach] + Style.HalfStroke;
            (SKRect Reach, SKRect Touch) spilled = children.Filter(child => !Clips(child.View))
                .Fold((Reach: ink, Touch: SKRect.Inflate(ink, touch, touch)), (held, child) => (
                Joined(held.Reach, Projected(child, child.SubtreeBounds)),
                Joined(held.Touch, Projected(child, child.Touch))));
            uint self = NodeTrait.Evaluate(this);
            uint subtree = children.Fold(self, static (mask, child) => mask | child.SubtreeTraits);
            return WithChildren(children) with {
                Corners = corners,
                Settled = (plot,
                    (HasBackground, inside.IsEmpty) switch {
                        (true, _) => Some(corners.Largest),
                        (false, true) => None,
                        (false, false) => Some(innerRadius),
                    },
                    ink, spilled.Reach,
                    spilled.Touch,
                    self,
                    subtree),
            };
        });

    internal LayoutNode WithChildren(Seq<LayoutNode> children)
        => Children == children ? this : this with { Children = children, Members = Corresponding(Members, Children, children) };

    internal LayoutNode WithMembers(Seq<LayoutNode> members)
        => Members == members ? this : this with { Members = members, Children = Corresponding(Children, Members, members) };

    private static Seq<LayoutNode> Corresponding(Seq<LayoutNode> nodes, Seq<LayoutNode> before, Seq<LayoutNode> after)
        => nodes == before ? after : Rebound(nodes, after);

    private static Seq<LayoutNode> Rebound(Seq<LayoutNode> nodes, Seq<LayoutNode> after) {
        HashMap<Seq<Key>, LayoutNode> replacements = toHashMap(after.Map(static node => (node.Path, node)));
        return nodes.Map(node => replacements.Find(node.Path).IfNone(node)).Strict();
    }

    private static SKRect Joined(SKRect reach, SKRect other)
        => (reach.IsEmpty, other.IsEmpty) switch {
            (_, true) => reach,
            (true, false) => other,
            (false, false) => SKRect.Union(reach, other),
        };

    // --- [CASES]

    internal sealed record Box : LayoutNode;

    internal sealed record Text(View.Text Written, Typeset Typeset, Inking Inking) : LayoutNode {
        internal SKPoint Origin { get; init; }

        private protected override SKRect Ink(Option<PlotFrame> plot) {
            SKRect box = base.Ink(plot);
            return View is View.Mark { Figure: Figure.Label label }
                ? plot.Map(frame => {
                    using SKPath path = Outline.Built(builder => label.Along.Edges(builder, frame,
                        new Pen(Style[StyleLength.Stroke], Style[StyleLength.Spacing]) { Icon = Style[StyleLength.Icon] }));
                    float outset = Typeset.PathOutset + Overhang;
                    return path.IsEmpty ? box : Joined(box, SKRect.Inflate(path.Bounds, outset, outset));
                }).IfNone(box)
                : Joined(box, StraightInk());

            SKRect StraightInk() {
                SKRect set = SKRect.Create(Frame.Location + Origin, Typeset.Size);
                SKRect painted = Typeset.Overhang;
                return new SKRect(set.Left - float.Max(Overhang, painted.Left), set.Top - float.Max(Overhang, painted.Top),
                    set.Right + float.Max(Overhang, painted.Right), set.Bottom + float.Max(Overhang, painted.Bottom));
            }
        }
    }
}
