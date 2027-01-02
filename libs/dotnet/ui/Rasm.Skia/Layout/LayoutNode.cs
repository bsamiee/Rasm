using System.Collections.Concurrent;
using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<uint>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class NodeTrait {
    public static readonly NodeTrait Timed = new(1u << 0, static layout => layout.Timed);
    public static readonly NodeTrait Expiring = new(1u << 1, static layout => layout.View.Behavior.Expires.IsSome);
    public static readonly NodeTrait Pointing = new(1u << 2, static layout => layout.View is View.Plotted { Pointed.IsSome: true } or View.Plotted { Crosshair.IsSome: true });

    public static readonly NodeTrait Watching = new(1u << 3, static layout => layout.View is { Behavior.Interaction.IsSome: true }
        or View.Plotted { Hovered.IsSome: true } or View.Plotted { Pointed.IsSome: true });

    public static readonly NodeTrait Highlighted = new(1u << 4, static layout => layout.View.Style.States.Contains(StyleState.Highlighted));
    public static readonly NodeTrait Scrolling = new(1u << 5, static layout => layout.View is View.Scroll);

    public static readonly NodeTrait Shifting = new(1u << 6, static layout => layout.View is View.Scroll
        || layout.Children.Exists(static child => child.View.BoxSizing.Sticks.IsSome));

    public static readonly NodeTrait Listing = new(1u << 7, static layout => layout.View is View.List);
    public static readonly NodeTrait Hosting = new(1u << 8, static layout => layout.View is View.Native || (layout.View.Style.Role.IsSome && layout.Style.Backdrop.IsSome));
    public static readonly NodeTrait Transiting = new(1u << 9, static layout => layout.Style.Transition.Exists(static curve => curve.Animates));
    public static readonly NodeTrait Shortcut = new(1u << 10, static layout => layout.View.Accessibility.Shortcut.IsSome);
    public static readonly NodeTrait Blended = new(1u << 11, static layout => layout.Style.Cascaded.Blend.IsSome);

    public static readonly NodeTrait Extended = new(1u << 12, static layout => layout.View is View.Image image && ColorBoundary.Extended(image.Source.Info));

    public static readonly NodeTrait LivePicture = new(1u << 13, static layout => layout.View is Controls.Images.LivePicture);
    public static readonly NodeTrait Opening = new(1u << 14, static layout => layout.View is View.Opening || !layout.View.Behavior.Menu.IsEmpty);

    public static readonly NodeTrait Realigning = new(1u << 15, static layout => layout.View is View.Plotted plot && layout.Style.Transition.IsNone
        && plot.Plane.Dimensions.Exists(static dimension => !dimension.Axis.Stops.IsEmpty) && Tweens.Timed(layout).Move.Animates);

    public static readonly NodeTrait Headroom = new(1u << 16, static node => (node.View.Style.Role.IsSome && node.Style.Inputs.RequestsHeadroom)
        || node.View is View.Image { Rules.Scale.IsSome: true } || (node.View is View.Mark && node.Style.Cascaded.Scale.IsSome));
    public static readonly NodeTrait Image = new(1u << 17, static node => node.View is View.Image);

    [UseDelegateFromConstructor]
    internal partial bool Marks(LayoutNode layout);

    internal static uint Evaluate(LayoutNode layout) => Items.Aggregate(0u, (mask, trait) => trait.Marks(layout) ? mask | trait.Key : mask);
}

internal sealed record LayoutPass(HashMap<Seq<Key>, LayoutNode> Prior,
    HashMap<Seq<Key>, HashSet<StyleState>> Live, FontCatalog Fonts, QuantityFormat Format, Tier Tier, float Width) {
    internal HashMap<Seq<Key>, SKRect> Shown { get; init; }
    internal HashSet<Seq<Key>> Changed { get; init; }
    internal Option<Seq<Key>> Hovered { get; init; }
    internal Option<Bound<SessionLayout>> Layout { get; init; }
    internal HashMap<Key, HashMap<int, float>> SharedColumns { get; init; }
    internal bool Mirrors { get; init; } = Format.Culture.TextInfo.IsRightToLeft;
    internal float Height { get; init; } = float.PositiveInfinity;
    internal bool Adapts { get; init; } = true;

    internal LayoutPass Retained() => Prior.IsEmpty && Changed.IsEmpty && Shown.IsEmpty ? this : this with { Prior = [], Changed = [], Shown = [] };
}

internal sealed record AvailableSpace(LayoutPass Pass, LayoutNode Layout, PhysicalAxis Along) {
    internal float Start => Along.Of(Layout.ContentBox.Location);
    internal float Space => Along.Of(Layout.ContentBox.Size);
    internal float FittingSpace => float.Max(0f, MathF.BitIncrement(Along.End(Layout.Frame)) - Along.Of(Layout.Frame.Location) - 2f * Layout.Inset);
    internal (float Start, float Extent) Band => (Start, Space);

    internal float Flowed(float start, float extent) => Along == PhysicalAxis.Horizontal && Pass.Mirrors ? (float)(2d * Start + Space - start - extent) : start;
}

internal closed record LayoutNode(Cascade Inner) {
    internal sealed record Box(Cascade Inner) : LayoutNode(Inner);

    internal sealed record Text(Cascade Inner, View.Text Written, TextLayout Typeset, Inking Inking) : LayoutNode(Inner) {
        internal SKPoint Origin { get; init; }

        private protected override SKRect Ink(Option<PlotFrame> plot) {
            SKRect box = base.Ink(plot);
            return View is View.Mark { Figure: Figure.Label label }
                ? plot.Map(frame => {
                    using SKPath path = Outline.Built(builder => label.Along.Edges(builder, frame,
                        new Pen(Style[LengthProperty.Stroke], Style[LengthProperty.Spacing]) { Icon = Style[LengthProperty.Icon] }));
                    float outset = Typeset.PathOutset + float.Abs(label.Normal) + Overhang;
                    return path.IsEmpty ? box : Joined(box, SKRect.Inflate(path.Bounds, outset, outset));
                }).IfNone(box)
                : Joined(box, StraightInk());

            SKRect StraightInk() {
                SKRect painted = SKRect.Union(SKRect.Inflate(SKRect.Create(Typeset.Size), Overhang, Overhang), Typeset.Bounds);
                painted.Offset(Frame.Location + Origin);
                return painted;
            }
        }
    }

    private static readonly ConditionalWeakTable<LayoutNode, Lazy<float>> s_minimumWidths = [];
    private readonly object _structure = new();

    internal required Seq<Key> Path { get; init; }
    internal required View View { get; init { field = value; Settled = None; } }
    internal required Cascade Cascade { get; init; }
    public Cascade Inner { get; } = Inner;
    internal RoleStyle Style { get; } = Inner.Enclosing;
    internal HashSet<StyleState> Live { get; init; }
    internal HashMap<int, float> Columns { get; init { field = value; _structure = new(); } }
    internal Option<VirtualExtentIndex> Virtual { get; init; }
    internal bool Mirrors { get; init; }
    internal SKSize Offer { get; init; }
    internal Option<BuildContext.Measurement> Scope { get; init; }
    internal SKSize Intrinsic { get; init; }
    internal SKRect Frame { get; init { field = value; Settled = None; } }
    internal SKRect Data { get; init { field = value; Settled = None; } }
    internal Corners Corners { get; init; }
    internal Seq<LayoutNode> Children { get; init { field = value; Settled = None; } }
    internal Seq<LayoutNode> Members { get; init { field = value; HasSharedMembers = value.Exists(static member => member.HasSharedColumns); Settled = None; } }
    internal Seq<int> Ordinals { get; init; }
    private bool HasSharedMembers { get; init; }

    private Option<(Option<PlotFrame> Plot, Option<float> Rounded, SKRect Ink, SKRect Reach,
        SKRect Touch, uint Self, uint Subtree, HashMap<LayoutNode, float> StickyLimits)> Settled { get; init; }

    internal bool HasSharedColumns => HasSharedMembers || View is View.Grid { Columns.Shared.IsSome: true };

    public virtual bool Equals([NotNullWhen(true)] LayoutNode? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [MEASUREMENT]

    internal Lazy<float> Least => s_minimumWidths.GetValue(this, static node => new(
        () => Layouts.Measure(node, PhysicalAxis.Horizontal, float.PositiveInfinity, minimum: true)));

    internal float MinimumWidth {
        get {
            Sizing sizing = Sized(PhysicalAxis.Horizontal);
            return sizing.Definite(Cascade.Theme).IfNone(() => sizing.Clamped(Least.Value, Cascade.Theme));
        }
    }

    internal Option<float> Aspect
        => (View.BoxSizing.Aspect || View.Style.Role.Bind(_ => Style.Cascaded.Aspect)
                || View.Case<View.Plotted>().Bind(static plotted => plotted.Plane.Aspect)).Map(static ratio => (float)ratio)
            || View.Case<View.Image>().Map(static image => image.Rules.NaturalSize(image.Source.Info.Size))
                .Map(static size => size.Width / size.Height).Filter(static ratio => ratio is > 0f and < float.PositiveInfinity);

    internal float Gap
        => View.Case<View.Flex>()
            .Filter(_ => !(View.Style.Role.IsSome && Style.Cascaded.Lengths.ContainsKey(LengthProperty.Gap)))
            .Map(stack => Cascade.Theme.Points(stack.Gap))
            .IfNone(() => Style[LengthProperty.Gap]);

    internal float Basis(PhysicalAxis along, float space) => Sized(along).Based(along.Of(Intrinsic), space, Cascade.Theme);

    internal float Occupied(PhysicalAxis along, float space) {
        (float basis, float most, float weight, float least, _) = Sized(along).Track(along.Of(Intrinsic), space, Cascade.Theme);
        return float.Min(most, float.MaxNumber(least, weight > 0f ? space : float.Min(basis, space)));
    }

    // --- [BOUNDS]

    internal SKRect ContentBox {
        get {
            float inset = Inset;
            return SKRect.Create(inset, inset, float.Max(0f, Frame.Width - 2f * inset), float.Max(0f, Frame.Height - 2f * inset));
        }
    }

    internal float Inset => View.Style.Role.IsSome ? Style[LengthProperty.Inset] : 0f;
    internal Seq<FilterEffect> Filters => View.Style.Role.IsSome ? Style.Filters : [];
    internal SKRect Painted => FilterEffect.Expand(Filters, InkBounds);
    internal SKRect SubtreeBounds => FilterEffect.Expand(Filters, LayerBounds);
    internal SKRect Touch => Settled.Map(static held => held.Touch).IfNone(InkBounds);
    internal SKRect LocalSubtreeBounds => NodePlace.Absolute(SubtreeBounds, SKPoint.Empty - Frame.Location);
    internal SKRect LocalLayerBounds => NodePlace.Absolute(LayerBounds, SKPoint.Empty - Frame.Location);

    private float Overhang => View.Style.Role.IsSome || View.Traced.IsSome ? Style.Overhang : 0f;
    private SKRect InkBounds => Settled.Map(static held => held.Ink).IfNone(() => Ink(None));
    private SKRect LayerBounds => Settled.Map(static held => held.Reach).IfNone(InkBounds);

    private protected virtual SKRect Ink(Option<PlotFrame> plot) => SKRect.Inflate(Frame, Overhang, Overhang);

    // --- [PLACEMENT]

    internal Option<SKMatrix> Transform => View.Style.Transform.Map(turn => Turned(turn, SKPoint.Empty));

    internal Sizing Sized(PhysicalAxis along) => along.Map(horizontal: View.Width, vertical: View.Height);

    internal SKSize Room(LayoutPass pass, SKSize offer)
        => new(float.MaxNumber(0f, (float.IsFinite(offer.Width) ? offer.Width : pass.Width) - 2f * Inset), float.MaxNumber(0f, offer.Height - 2f * Inset));

    internal bool Adapts(LayoutPass pass, SKSize offer) => Scope.Exists(scope => scope.Adapts(Room(pass, offer)));

    internal SKMatrix Turned(SKMatrix turn, SKPoint origin) {
        SKPoint pivot = new(origin.X + Frame.Width / 2f, origin.Y + Frame.Height / 2f);
        return SKMatrix.CreateTranslation(-pivot.X, -pivot.Y).PostConcat(turn).PostConcat(SKMatrix.CreateTranslation(pivot.X, pivot.Y));
    }

    internal Option<PlotFrame> Plotted(SKPoint origin) => View.Case<View.Plotted>().Map(plotted => plotted.Plane.In(Data).Translated(origin));
    internal SKRect Pictured(View.Image image) => image.Rules.Fitted(ContentBox, image.Source.Info.Size);

    internal SKRect Flowed(SKRect rect, bool mirrors) {
        double across = double.Max(Frame.Width, 2d * Inset);
        return mirrors ? new SKRect((float)(across - rect.Right), rect.Top, (float)(across - rect.Left), rect.Bottom) : rect;
    }

    internal SKPoint Stuck(LayoutNode child, SKPoint origin, SKRect clip)
        => child.View.BoxSizing.Sticks.Map(axis => {
            bool reversed = Mirrors && axis == PhysicalAxis.Horizontal;
            float direction = reversed ? -1f : 1f;
            float start = direction * (axis.Of(origin) + (reversed ? child.Frame.Right : axis.Of(child.Frame.Location)));
            float edge = direction * (reversed ? clip.Right : axis.Of(clip.Location));
            float limit = Settled.Map(static held => held.StickyLimits).IfNone(() => StickyLimitsOf(Children)).Find(child)
                .IfNone(() => reversed ? ContentBox.Left : axis.End(ContentBox));
            float end = direction * (axis.Of(origin) + limit) - axis.Of(child.Frame.Size);
            return (SKPoint)axis.With(Vector2.Zero, direction * (float.Clamp(edge, start, float.Max(start, end)) - start));
        }).IfNone(SKPoint.Empty);

    // --- [STYLING]

    internal float Alpha => (float)View.Style.Opacity * (ReferenceEquals(Style, Cascade.Enclosing) ? 1f : Style.Opacity);
    internal bool Visible => Alpha > 0f;
    internal bool Enabled => !Style.Phase.Has(StyleState.Disabled);
    internal Option<Drop> Drop => View.Behavior.Drop.Filter(_ => Enabled);
    internal bool HasBackground => View.Style.Role.IsSome && View.AcceptsBackground && (!Style.Fills.IsEmpty || !Style.Strokes.IsEmpty);
    internal bool ClipsContent => View.Style.Role.IsSome && Style.Cascaded.Clips.IfNone(noneValue: false);
    internal Option<OutlineKey> ClipShape
        => Style.Shape is Shape.Rounded or Shape.Capsule && Corners.Largest is 0f && Style.Cascaded.Turn.IfNone(0f) is 0f
            ? None : OutlineKey.Of(Style.Shape, this, SKRect.Create(Frame.Size), 0f);

    internal Seq<Icon.Art> Artwork
        => (View.Case<View.Glyph>().Map(static glyph => glyph.Icon).ToSeq()
            + (View.Style.Role.IsSome || View.Traced.IsSome ? Style.Inputs.Arts : [])
            + View.Traced.ToSeq().Bind(static figure => figure.Art).Map(static marker => marker.Icon))
            .Choose(static icon => Optional(icon as Icon.Art));

    internal bool Timed
        => (View.Style.Role.IsSome && Style.Inputs.Timed) || View is View.Image { Source: ImageSource.Encoded { Animated: true } }
            || Artwork.Exists(art => art.AnimatedIn(Inner.Background));

    internal bool Clips(View child) => View.Clips(child) || ClipsContent;
    internal RoleStyle Styled(StyleRole role) => Cascade.Resolve(role, States);
    internal RoleStyle Within(StyleRole role) => Inner.Resolve(role, States);

    private HashSet<StyleState> States => View.Style.States.Union(Live);

    // --- [STRUCTURE]

    internal Seq<LayoutNode> Preorder => toSeq(SuperEnumerable.TraverseDepthFirst(this, static held => held.Children));
    internal bool IsHandle => Path.Last == Some(View.Handle);
    internal Option<Text> TextNode => this is Text text ? Some(text) : None;
    internal Option<Seq<Key>> Lead => View.Behavior.Interaction.Bind(part => part.Revealed(this));

    internal bool SameStructure(LayoutNode other) => ReferenceEquals(_structure, other._structure);
    internal Option<LayoutNode> Reused(HashMap<Seq<Key>, LayoutNode> prior)
        => prior.Find(Path).Filter(held => held.Settled.IsSome && SameStructure(held));

    // --- [TRAITS]

    private uint SelfTraits => Settled.Map(static held => held.Self).IfNone(() => NodeTrait.Evaluate(this));
    private uint SubtreeTraits => Settled.Map(static held => held.Subtree).IfNone(() => SelfTraits);

    internal bool HasTrait(NodeTrait trait) => (SubtreeTraits & trait.Key) is not 0u;

    internal Seq<LayoutNode> Bearing(NodeTrait trait) => HasTrait(trait)
        ? toSeq(SuperEnumerable.TraverseDepthFirst(this, node => node.Children.Filter(child => child.HasTrait(trait))))
            .Filter(node => (node.SelfTraits & trait.Key) is not 0u)
        : [];

    // --- [SETTLING]

    internal LayoutNode Cornered(Option<PlotFrame> plot = default)
        => Settled.Filter(held => held.Plot == plot).Map(_ => this).IfNone(() => {
            Option<PlotFrame> inner = Plotted(SKPoint.Empty) || plot.Map(held => held.Translated(SKPoint.Empty - Frame.Location));
            Seq<LayoutNode> children = Children.Map(child => child.Cornered(inner)).Strict();
            SKRect ink = Ink(plot);
            float touch = Style[LengthProperty.Reach] + Style.HalfStroke;
            uint self = NodeTrait.Evaluate(this);
            (SKRect reach, SKRect hit, uint traits, Option<float> inside) = children.Fold(
                (Reach: ink, Touch: SKRect.Inflate(ink, touch, touch), Traits: self, Rounded: Option<float>.None), (held, child) => {
                    (SKRect Reach, SKRect Touch, uint Traits, Option<float> Rounded) bounds = held with {
                        Traits = held.Traits | child.SubtreeTraits,
                        Rounded = child.Settled.Bind(static settled => settled.Rounded).Fold(held.Rounded, static (prior, next) => Some(prior.Fold(next, float.Max))),
                    };
                    Option<SKMatrix> transform = child.View.Style.Transform.Map(turn => child.Turned(turn, child.Frame.Location));
                    SKRect Projected(SKRect box) => NodePlace.Absolute(transform.Map(matrix => matrix.MapRect(box)).IfNone(box), Frame.Location);
                    return Clips(child.View) ? bounds : bounds with {
                        Reach = Joined(held.Reach, Projected(child.SubtreeBounds)),
                        Touch = Joined(held.Touch, Projected(child.Touch)),
                    };
                });
            Rounding rounding = Cascade.Theme.Theme.Rounding;
            Option<float> standing = SolvedTheme.IsGround(View) ? children.Head.Filter(static child => child.View.Style.Role.IsSome).Map(static child => child.Corners.Largest) : None;
            float radius = standing.IfNone(() => (View.Style.Role.IsSome, Style.Shape, Style.Cascaded.Lengths.ContainsKey(LengthProperty.Radius)) switch {
                (false, _, _) => 0f,
                (true, Shape.Capsule, _) => float.Min(Frame.Width, Frame.Height) / 2f,
                (true, _, true) => Style[LengthProperty.Radius],
                (true, _, false) => rounding.Most.Map(Cascade.Theme.Points)
                    .Fold(inside.Map(value => value + Inset).IfNone(() => rounding.Share * Cascade.Theme.Control), float.Min),
            });
            Corners corners = new Corners(new Vector4(radius)).Fitted(Frame.Size);
            return WithChildren(children) with {
                Corners = corners,
                Settled = (plot, HasBackground ? Some(corners.Largest) : inside, ink, reach, hit, self, traits,
                    (self & NodeTrait.Shifting.Key) is 0u ? [] : StickyLimitsOf(children)),
            };
        });

    internal LayoutNode Moved(PhysicalAxis along, float start)
        => along.Of(Frame.Location).CompareTo(start) is 0 ? this : this with { Frame = along.Spanned(Frame, start, along.Of(Frame.Size)) };

    internal LayoutNode Shown(Seq<LayoutNode> placed) {
        Seq<LayoutNode> members = placed.Strict();
        return this with { Members = members, Children = members };
    }

    internal LayoutNode WithChildren(Seq<LayoutNode> children)
        => Children == children ? this : this with { Children = children, Members = Corresponding(Members, Children, children) };

    internal LayoutNode WithMembers(Seq<LayoutNode> members)
        => Members == members ? this : this with { Members = members, Children = Corresponding(Children, Members, members) };

    private HashMap<LayoutNode, float> StickyLimitsOf(Seq<LayoutNode> children) {
        SKRect box = ContentBox;
        return children.FoldBack((Limits: HashMap<LayoutNode, float>(), Next: new Vector2(Mirrors ? box.Left : box.Right, box.Bottom)),
            (state, child) => child.View.BoxSizing.Sticks.Map(axis => (
                Limits: state.Limits.AddOrUpdate(child, axis.Of(state.Next)),
                Next: axis.With(state.Next, Mirrors && axis == PhysicalAxis.Horizontal ? child.Frame.Right : axis.Of(child.Frame.Location)))).IfNone(state)).Limits;
    }

    private static Seq<LayoutNode> Corresponding(Seq<LayoutNode> nodes, Seq<LayoutNode> before, Seq<LayoutNode> after) {
        return nodes == before ? after : nodes.IsEmpty || after.IsEmpty ? nodes : Replace();

        Seq<LayoutNode> Replace() {
            HashMap<Seq<Key>, LayoutNode> replacements = toHashMap(after.Map(static node => (node.Path, node)));
            return nodes.Map(node => replacements.Find(node.Path).IfNone(node)).Strict();
        }
    }

    private static SKRect Joined(SKRect reach, SKRect other)
        => other is { Width: > 0f, Height: > 0f }
            ? reach is { Width: > 0f, Height: > 0f } ? SKRect.Union(reach, other) : other
            : reach;
}

internal sealed record NodePlace(SKPoint Origin, SKRect Clip, Option<PlotFrame> Plot) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);
    private SKRect Window { get; init; }
    private Seq<(Option<SKMatrix> Inverse, SKRect Frame, Option<OutlineKey> Shape)> Clips { get; init; }
    internal SKMatrix Transform { get; private init { field = value; _inverse = value.Inverse; } } = SKMatrix.Identity;

    internal static NodePlace Root(LayoutNode layout, SKRect window) => new NodePlace(SKPoint.Empty, window, None) { Window = window }.Turned(layout);
    internal static SKRect Absolute(SKRect frame, SKPoint origin) => new(frame.Left + origin.X, frame.Top + origin.Y, frame.Right + origin.X, frame.Bottom + origin.Y);
    internal Option<SKPoint> Local(SKPoint at) => _inverse.Map(held => held.MapPoint(at));
    internal Option<PlotFrame> Plotted(LayoutNode layout) => layout.Plotted(Absolute(layout.Frame, Origin).Location) | Plot;

    internal bool Unclipped(SKPoint at, bool inclusive = false, Option<ResourceCache<HitShape, Outline>> outlines = default) {
        return Contains(Window, at) && Clips.ForAll(clip => clip.Inverse.Exists(inverse => inverse.MapPoint(at) is var point
            && Contains(clip.Frame, point) && clip.Shape.ForAll(key => Outline.Covers(key, point - clip.Frame.Location, outlines))));

        bool Contains(SKRect rect, SKPoint point)
            => inclusive ? rect.IntersectsWithInclusive(SKRect.Create(point, SKSize.Empty)) : rect.Contains(point);
    }

    internal NodePlace Within(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets) {
        SKRect frame = Absolute(parent.Frame, Origin);
        SKPoint origin = frame.Location + Scroller.Of(parent, child.IsHandle ? Some(child) : None, offsets)
            .Map(scroller => (SKPoint)scroller.Axis.With(Vector2.Zero, child.IsHandle ? scroller.Thumb : -scroller.Value)).IfNone(SKPoint.Empty);
        bool clips = parent.Clips(child.View);
        SKRect clip = clips ? SKRect.Intersect(Clip, frame) : Clip;
        return (this with {
            Origin = origin + parent.Stuck(child, origin, clip),
            Clip = clip,
            Clips = clips ? Clips.Add((_inverse, frame, parent.ClipShape)) : Clips,
            Plot = Plotted(parent),
        }).Turned(child);
    }

    private NodePlace Turned(LayoutNode layout)
        => layout.View.Style.Transform.Map(turn => layout.Turned(turn, Absolute(layout.Frame, Origin).Location))
            .Map(turn => this with { Transform = Transform.PreConcat(turn), Clip = turn.Inverse.Map(matrix => matrix.MapRect(Clip)).IfNone(SKRect.Empty) }).IfNone(this);
}

internal sealed class Placements(HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, float> offsets, SKRect window) {
    private readonly ConcurrentDictionary<Seq<Key>, PlacedNode> _found = new();

    internal Option<PlacedNode> At(Seq<Key> path)
        => index.Find(path).Map(layout => _found.GetOrAdd(path, static (key, held) => held.Owner.At(key.Init)
            .Map(parent => parent.Within(held.Node, held.Offsets)).IfNone(() => new PlacedNode(held.Node, NodePlace.Root(held.Node, held.Window))),
            (Owner: this, Node: layout, Offsets: offsets, Window: window)));

    internal Option<NodePlace> Find(Seq<Key> path) => At(path).Map(static placed => placed.Place);
    internal Option<SKRect> Frame(Seq<Key> path) => At(path).Map(static placed => placed.Place.Transform.MapRect(placed.Frame));

    internal Seq<PlacedNode> PaintOrder(LayoutNode root)
        => At(root.Path).Filter(static placed => placed.Layout.Visible).ToSeq()
            .Bind(placed => toSeq(SuperEnumerable.TraverseDepthFirst(placed, parent => parent.Layout.PaintOrder
                .Filter(static child => child.Visible).Map(child => _found.GetOrAdd(child.Path, static (_, state) => state.Parent.Within(state.Child, state.Offsets),
                    (Parent: parent, Child: child, Offsets: offsets))))));
}

internal sealed record PlacedNode(LayoutNode Layout, NodePlace Place) {
    internal RoleStyle Style { get; init; } = Layout.Style;
    internal SKRect Frame { get; init; } = NodePlace.Absolute(Layout.Frame, Place.Origin);

    internal PlacedNode Within(LayoutNode child, HashMap<Seq<Key>, float> offsets)
        => new(child, Place.Within(Layout, child, offsets));
}
