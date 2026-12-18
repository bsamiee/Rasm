using System.Collections.Concurrent;
using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading;
using BitFaster.Caching.Lru;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
internal enum NodeTraits : uint {
    None = 0u,
    Timed = 1u << 0,
    Expiring = 1u << 1,
    Pointing = 1u << 2,
    Watching = 1u << 3,
    Highlighted = 1u << 4,
    Scrolling = 1u << 5,
    Shifting = 1u << 6,
    Listing = 1u << 7,
    Drawing = 1u << 8,
    Hosting = 1u << 9,
    Transiting = 1u << 10,
    Shortcut = 1u << 11,
    Blended = 1u << 12,
    Extended = 1u << 13,
    LivePicture = 1u << 14,
    Opening = 1u << 15,
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class NodeTrait {
    public static readonly NodeTrait Timed = new(NodeTraits.Timed, static layout => layout.Timed);
    public static readonly NodeTrait Expiring = new(NodeTraits.Expiring, static layout => layout.View.Behavior.Expires.IsSome);
    public static readonly NodeTrait Pointing = new(NodeTraits.Pointing, static layout => layout.View is View.Plotted { Pointed.IsSome: true } or View.Plotted { Crosshair.IsSome: true });
    public static readonly NodeTrait Watching = new(NodeTraits.Watching, static layout => layout.View is { Behavior.Part.IsSome: true }
        or View.Plotted { Hovered.IsSome: true } or View.Plotted { Pointed.IsSome: true });
    public static readonly NodeTrait Highlighted = new(NodeTraits.Highlighted, static layout => layout.View.Style.States.Contains(StyleState.Highlighted));
    public static readonly NodeTrait Scrolling = new(NodeTraits.Scrolling, static layout => layout.View.Case<View.Scroll>().IsSome);
    public static readonly NodeTrait Shifting = new(NodeTraits.Shifting, static layout => layout.View is View.Scroll
        || layout.Children.Exists(static child => child.View.BoxSizing.Sticks.IsSome));
    public static readonly NodeTrait Listing = new(NodeTraits.Listing, static layout => layout.View is View.List);
    public static readonly NodeTrait Drawing = new(NodeTraits.Drawing, static layout => layout.View is View.Component);
    public static readonly NodeTrait Hosting = new(NodeTraits.Hosting, static layout => layout.View is View.Native || (layout.View.Style.Role.IsSome && layout.Style.Backdrop.IsSome));
    public static readonly NodeTrait Transiting = new(NodeTraits.Transiting, static layout => layout.Style.Transition.Exists(static curve => curve.Animates));
    public static readonly NodeTrait Shortcut = new(NodeTraits.Shortcut, static layout => layout.View.Spoken.Shortcut.IsSome);
    public static readonly NodeTrait Blended = new(NodeTraits.Blended, static layout => layout.Style.Cascaded.Blend.IsSome);
    public static readonly NodeTrait Extended = new(NodeTraits.Extended, static layout =>
        layout.View is View.Image { Source.Info: { ColorType: SKColorType.RgbaF16 or SKColorType.RgbaF32 } or { ColorSpace.IsSrgb: false } });
    public static readonly NodeTrait LivePicture = new(NodeTraits.LivePicture, static layout => layout.View is Controls.LivePicture);
    public static readonly NodeTrait Opening = new(NodeTraits.Opening, static layout => layout.View is View.Opening || !layout.View.Behavior.Menu.IsEmpty);

    internal NodeTraits Bit { get; }

    [UseDelegateFromConstructor]
    internal partial bool Marks(LayoutNode layout);

    internal static NodeTraits Evaluate(LayoutNode layout) => toSeq(Items).Fold(NodeTraits.None, (mask, trait) => trait.Marks(layout) ? mask | trait.Bit : mask);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record LayoutPass(HashMap<Seq<Key>, LayoutNode> Prior,
    HashMap<Seq<Key>, HashSet<StyleState>> Live, Shaping Shaping, QuantityFormat Format, Tier Tier, float Width) {
    internal HashMap<Seq<Key>, SKRect> Shown { get; init; }
    internal HashSet<Seq<Key>> Changed { get; init; }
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
    private static long s_nextStructure;

    internal static long NextStructureId() => Interlocked.Increment(ref s_nextStructure);

    public virtual bool Equals([NotNullWhen(true)] LayoutNode? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    // --- [FACTS]

    internal long StructureId { get; init; } = NextStructureId();
    internal required Seq<Key> Path { get; init; }
    internal required View View { get; init; }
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
        SKRect Touch, NodeTraits Self, NodeTraits Subtree)> Settled { get; init; }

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

    internal SKRect Painted => Settled.Map(static held => held.Ink).IfNone(() => Ink(None));

    internal SKRect SubtreeBounds => Settled.Map(static held => held.Reach).IfNone(Painted);

    internal SKRect Touch => Settled.Map(static held => held.Touch).IfNone(Painted);

    internal SKRect LocalSubtreeBounds => NodePlace.Absolute(SubtreeBounds, SKPoint.Empty - Frame.Location);

    internal Seq<LayoutNode> Preorder => toSeq(SuperEnumerable.TraverseDepthFirst(this, static held => held.Children));

    internal bool Timed => (View.Style.Role.IsSome && Style.Inputs.Timed) || View.Animated;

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

    internal NodeTraits SelfTraits => Settled.Map(static held => held.Self).IfNone(() => NodeTrait.Evaluate(this));

    internal NodeTraits SubtreeTraits => Settled.Map(static held => held.Subtree).IfNone(() => SelfTraits);

    internal bool HasTrait(NodeTrait trait) => (SubtreeTraits & trait.Bit) != 0;

    internal Seq<Seq<Key>> Bearing(NodeTrait trait) => HasTrait(trait)
        ? toSeq(SuperEnumerable.TraverseDepthFirst(this, node => node.Children.Filter(child => child.HasTrait(trait))))
            .Filter(node => (node.SelfTraits & trait.Bit) != 0).Map(static node => node.Path)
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
            Seq<(LayoutNode Was, LayoutNode Now)> children = Children.Map(child => (Was: child, Now: child.Cornered(inner))).Strict();
            Seq<float> inside = children.Choose(static child => child.Now.Rounded).Strict();
            Rounding rounding = Cascade.Theme.Theme.Rounding;
            Option<float> most = rounding.Most.Map(Cascade.Theme.Points);
            float radius = (View.Style.Role.IsSome, Style.Shape is Shape.Capsule, Style.Cascaded.Lengths.ContainsKey(StyleLength.Radius), inside.IsEmpty) switch {
                (false, _, _, _) => 0f,
                (true, true, _, _) => float.Min(Frame.Width, Frame.Height) / 2f,
                (true, false, true, _) => Style[StyleLength.Radius],
                (true, false, false, true) => most.Fold(rounding.Share * Cascade.Theme.Control, float.Min),
                (true, false, false, false) => most.Fold(inside.Max(0f) + Inset, float.Min),
            };
            Corners corners = new Corners(new Vector4(radius)).Fitted(Frame.Size);
            SKRect Projected(LayoutNode child, SKRect box)
                => NodePlace.Absolute(child.View.Style.Transform.Map(turn => child.Turned(turn, child.Frame.Location).MapRect(box)).IfNone(box), Frame.Location);

            SKRect ink = Ink(plot);
            float touch = Style[StyleLength.Reach] + Style.HalfStroke;
            (SKRect Reach, SKRect Touch) spilled = children.Map(static child => child.Now).Filter(child => !Clips(child.View))
                .Fold((Reach: ink, Touch: SKRect.Inflate(ink, touch, touch)), (held, child) => (
                Joined(held.Reach, Projected(child, child.SubtreeBounds)),
                Joined(held.Touch, Projected(child, child.Touch))));
            NodeTraits self = NodeTrait.Evaluate(this);
            NodeTraits subtree = children.Fold(self, static (mask, child) => mask | child.Now.SubtreeTraits);
            return this with {
                Corners = corners,
                Children = children.Map(static child => child.Now).Strict(),
                Members = Members.Map((member, index) => children.At(index)
                    .Filter(child => ReferenceEquals(child.Was, member)).Map(static child => child.Now).IfNone(member)).Strict(),
                Settled = (plot,
                    (HasBackground, inside.IsEmpty) switch {
                        (true, _) => Some(corners.Largest),
                        (false, true) => None,
                        (false, false) => Some(inside.Max(0f)),
                    },
                    ink, spilled.Reach,
                    spilled.Touch,
                    self,
                    subtree),
            };
        });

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

internal sealed record NodePlace(SKPoint Origin, SKRect Clip, Option<PlotFrame> Plot) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    internal SKMatrix Transform { get; init { field = value; _inverse = value.Inverse; } } = SKMatrix.Identity;

    internal static NodePlace Root(LayoutNode layout, SKRect window) => new NodePlace(SKPoint.Empty, window, None).Turned(layout);

    internal static SKRect Absolute(SKRect frame, SKPoint origin) => SKRect.Create(frame.Location + origin, frame.Size);

    internal static SKPoint Scrolled(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets)
        => Scroller.Of(parent, Some(child).Filter(static held => held.IsHandle), offsets)
            .Map(scroller => (SKPoint)scroller.Axis.With(Vector2.Zero, child.IsHandle ? scroller.Thumb : -scroller.Value)).IfNone(SKPoint.Empty);

    internal Option<SKPoint> Local(SKPoint at) => _inverse.Map(held => held.MapPoint(at));

    internal Option<PlotFrame> Plotted(LayoutNode layout) => layout.Plotted(Absolute(layout.Frame, Origin).Location) | Plot;

    internal NodePlace Within(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets) {
        SKRect frame = Absolute(parent.Frame, Origin);
        SKPoint origin = frame.Location + Scrolled(parent, child, offsets);
        SKPoint stuck = child.View.BoxSizing.Sticks.Map(axis => {
            float start = axis.Of(origin + child.Frame.Location);
            float limit = toSeq(parent.Children.SkipWhile(sibling => !ReferenceEquals(sibling, child)).Skip(1)).Find(sibling => sibling.View.BoxSizing.Sticks == Some(axis))
                .Map(next => axis.Of(origin + next.Frame.Location)).IfNone(() => axis.Of(origin) + axis.End(parent.ContentBox));
            return (SKPoint)axis.With(Vector2.Zero, float.Clamp(axis.Of(Clip.Location), start, float.Max(start, limit - axis.Of(child.Frame.Size))) - start);
        }).IfNone(SKPoint.Empty);
        return (this with { Origin = origin + stuck, Clip = parent.Clips(child.View) ? SKRect.Intersect(Clip, frame) : Clip, Plot = Plotted(parent) }).Turned(child);
    }

    private NodePlace Turned(LayoutNode layout)
        => layout.View.Style.Transform.Map(turn => this with { Transform = Transform.PreConcat(layout.Turned(turn, Absolute(layout.Frame, Origin).Location)) }).IfNone(this);
}

internal sealed class Placements(HashMap<Seq<Key>, LayoutNode> index, HashMap<Seq<Key>, float> offsets, SKRect window) {
    private readonly HashMap<Seq<Key>, float> _offsets = offsets;
    private readonly SKRect _window = window;
    private readonly ConcurrentDictionary<Seq<Key>, Option<NodePlace>> _found = new();

    internal HashMap<Seq<Key>, LayoutNode> Index { get; } = index;

    internal Option<NodePlace> Find(Seq<Key> path)
        => _found.GetOrAdd(path, static (key, self) => self.Index.Find(key).Bind(layout => self.Index.Find(key.Init)
            .Map(parent => self.Find(key.Init).Map(place => place.Within(parent, layout, self._offsets)))
            .IfNone(() => Some(NodePlace.Root(layout, self._window)))), this);

    internal Option<SKRect> Frame(Seq<Key> path) => from layout in Index.Find(path) from place in Find(path) select place.Transform.MapRect(NodePlace.Absolute(layout.Frame, place.Origin));
}

internal sealed record PlacedNode(LayoutNode Layout, NodePlace Place) {
    internal RoleStyle Style { get; init; } = Layout.Style;

    internal SKRect Frame { get; init; } = NodePlace.Absolute(Layout.Frame, Place.Origin);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {

    // --- [ARRANGEMENT]

    internal static LayoutNode Arrange(LayoutPass pass, Cascade root, Key pane, View node, SKSize size) {
        LayoutNode built = Built(pass, root, [pane], node, pass.Prior.Find([pane]));
        return Reused(built, pass.Prior).Exists(prior => prior.Frame == SKRect.Create(size))
            ? built : Framed(pass, Shared(built), SKRect.Create(size)).Cornered();
    }

    internal static LayoutNode Framed(LayoutPass pass, LayoutNode layout, SKRect frame)
        => Placed(pass, Placed(pass, layout, PhysicalAxis.Horizontal, frame.Left, frame.Width), PhysicalAxis.Vertical, frame.Top, frame.Height);

    internal static Fin<LayoutNode> Unique(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior) {
        if (Reused(layout, prior).IsSome) return layout;
        Seq<LayoutNode> fresh = toSeq(SuperEnumerable.TraverseDepthFirst(layout, held => held.Members.Filter(member => Reused(member, prior).IsNone)));
        Seq<Seq<Key>> repeated = fresh.Map(static held => held.Children).Filter(static siblings => siblings.Count > 1)
            .Bind(static siblings => toSeq(siblings.IndexBy(static member => member.Path))).Filter(static entry => entry.index > 0).Map(static entry => entry.item.Path).Strict();
        return repeated.IsEmpty ? layout : Error.Many(repeated.Map(static path => (Error)Fault.Of(UIReason.Repeated, path)));
    }

    internal static SKSize Preferred(LayoutPass pass, LayoutNode layout, SKSize offered) {
        LayoutNode shared = Shared(layout);
        LayoutNode wide = Placed(pass, shared, PhysicalAxis.Horizontal,
            0f, float.Min(Basis(shared, PhysicalAxis.Horizontal, offered.Width), offered.Width));
        return new SKSize(wide.Frame.Width, float.Min(Basis(wide, PhysicalAxis.Vertical, offered.Height), offered.Height));
    }

    private static Option<LayoutNode> Reused(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior)
        => prior.Find(layout.Path).Filter(held => ReferenceEquals(held, layout) || held.StructureId == layout.StructureId);

    internal static bool ActionallySame(View prior, View next) {
        if (ReferenceEquals(prior, next)) return true;
        if (!ReferenceEquals(prior.Behavior, next.Behavior)
            && !(ReferenceEquals(prior.Behavior, Behavior.None) && ReferenceEquals(next.Behavior, Behavior.None)))
            return false;
        if (prior.Spoken != next.Spoken) return false;
        return (prior, next) switch {
            (View.Component, View.Component) => false,
            (View.Text a, View.Text b) => a.Spans.Count == b.Spans.Count && a.Spans.Zip(b.Spans).ForAll(static pair => OptionRefEqual(pair.First.Part, pair.Second.Part)),
            (View.List a, View.List b) => ReferenceEquals(a.Element, b.Element) && OptionRefEqual(a.Estimate, b.Estimate),
            (View.Overflowing a, View.Overflowing b) => ReferenceEquals(a.Rest, b.Rest),
            (View.Opening a, View.Opening b) => ReferenceEquals(a.Opened, b.Opened) && OptionRefEqual(a.Dismissed, b.Dismissed),
            (View.Plotted a, View.Plotted b) => OptionRefEqual(a.Hovered, b.Hovered) && OptionRefEqual(a.Pointed, b.Pointed) && OptionRefEqual(a.Crosshair, b.Crosshair),
            _ => true,
        };
    }

    internal static bool VisuallySame(View prior, View next) {
        if (ReferenceEquals(prior, next)) return true;
        if (prior.GetType() != next.GetType()) return false;
        if (prior.BoxSizing != next.BoxSizing || prior.Style != next.Style || prior.Entrance != next.Entrance) return false;
        return (prior, next) switch {
            (View.Text a, View.Text b) => a.Spans == b.Spans && a.Role == b.Role && a.MaxLines == b.MaxLines && a.MaxHeight == b.MaxHeight
                && a.Truncation == b.Truncation && a.Alignment == b.Alignment && a.VerticalAlignment == b.VerticalAlignment && a.Placeholder == b.Placeholder,
            (View.Glyph a, View.Glyph b) => a.Icon == b.Icon,
            (View.Image a, View.Image b) => a.Source == b.Source && a.Rules == b.Rules,
            (View.Mark a, View.Mark b) => a.Figure == b.Figure && a.Inspect == b.Inspect,
            (View.Native a, View.Native b) => a.Control == b.Control,
            (View.Flex a, View.Flex b) => a.Axis == b.Axis && a.Gap == b.Gap && a.Align == b.Align && a.Wraps == b.Wraps && a.Baseline == b.Baseline && a.Views.Count == b.Views.Count,
            (View.Grid a, View.Grid b) => a.Columns == b.Columns && a.Align == b.Align && a.Rows.Count == b.Rows.Count
                && a.Rows.Zip(b.Rows).ForAll(static pair => pair.First.Count == pair.Second.Count),
            (View.List a, View.List b) => a.Axis == b.Axis && a.Keys == b.Keys && a.Extent == b.Extent && a.Across == b.Across
                && a.Align == b.Align && ReferenceEquals(a.Rows, b.Rows) && a.VariableExtent == b.VariableExtent && a.Anchor == b.Anchor
                && ReferenceEquals(a.Element, b.Element) && OptionRefEqual(a.Estimate, b.Estimate),
            (View.Scroll a, View.Scroll b) => a.Axis == b.Axis && a.Snap == b.Snap && a.Follows == b.Follows && a.KeepsEnd == b.KeepsEnd,
            (View.Layers a, View.Layers b) => a.Align == b.Align && a.Views.Count == b.Views.Count,
            (View.Fitted a, View.Fitted b) => a.Along == b.Along && a.Others.Count == b.Others.Count,
            (View.Overflowing a, View.Overflowing b) => a.Axis == b.Axis && a.From == b.From && a.Align == b.Align && a.Kept == b.Kept
                && a.Views.Count == b.Views.Count && ReferenceEquals(a.Rest, b.Rest),
            (View.Opening a, View.Opening b) => a.Trigger == b.Trigger && a.Tier == b.Tier && a.Side == b.Side && a.Gap == b.Gap && a.Flips == b.Flips,
            (View.Plotted a, View.Plotted b) => a.Plane == b.Plane && a.Guides == b.Guides && a.Views.Count == b.Views.Count
                && a.Views.Zip(b.Views).ForAll(static pair => pair.First.At == pair.Second.At && pair.First.Span == pair.Second.Span && pair.First.Align == pair.Second.Align),
            (View.Component, View.Component) => false,
            _ => false,
        };
    }

    private static bool OptionRefEqual<T>(Option<T> left, Option<T> right) where T : class
        => (left.Case, right.Case) switch {
            (null, null) => true,
            (T first, T second) => ReferenceEquals(first, second),
            _ => false,
        };

    private static Option<Factor> Aspect(LayoutNode layout)
        => layout.View.BoxSizing.Aspect
            | layout.View.Style.Role.Bind(_ => layout.Style.Cascaded.Aspect)
            | layout.View.Case<View.Plotted>().Bind(static plotted => plotted.Plane.Aspect)
            | layout.View.Case<View.Image>().Bind(static image => Factor.Validated(image.Source.Info.Width / (float)image.Source.Info.Height).ToOption());

    // --- [BUILD]

    internal static LayoutNode Built(LayoutPass pass, Cascade cascade, Seq<Key> path, View node, Option<LayoutNode> prior) {
        HashSet<StyleState> live = pass.Live.Find(path).IfNone(HashSet<StyleState>());
        Option<LayoutNode> reusable = prior.Filter(kept => !pass.Changed.Contains(path) && kept.Mirrors == pass.Mirrors
            && kept.Cascade.Equals(cascade) && Listed(pass, kept));

        if (reusable.Filter(kept => ActionallySame(kept.View, node) && kept.View.Equals(node)).Case is LayoutNode exact)
            return exact;

        if (reusable.Filter(kept => VisuallySame(kept.View, node)).Case is LayoutNode kept) {
            if (node is View.Mark or View.Text or View.Glyph or View.Image or View.Native) {
                LayoutNode refreshed = (kept, node) switch {
                    (LayoutNode.Text textNode, View.Text textView) => textNode with { View = node, Written = textView },
                    _ => kept with { View = node },
                };
                return NodeTrait.Evaluate(refreshed) == kept.SelfTraits ? refreshed : refreshed.Cornered();
            }

            Option<Seq<(Key Segment, View View, int Ordinal)>> childViews = node switch {
                View.Flex { Views: var views } => Some(Segments(views)),
                View.Grid { Rows: var rows } => Some(Segments(rows.Flatten())),
                View.Scroll { Content: var content } => Some(Segments([content])
                    .Add((Key.Slot.Handle, new View.Layers { Key = Key.Slot.Handle, Style = new(StyleRole.Scrollbar) }, 1))),
                View.Layers { Views: var views } => Some(Segments(views)),
                View.Fitted { First: var first, Others: var others } => Some(Segments(first.Cons(others))),
                View.Opening { Owner: var owner } => Some(Segments([owner])),
                View.Plotted { Views: var views } => Some(Segments(views.Map(static pinned => pinned.View))),
                _ => None,
            };

            if (childViews.Case is Seq<(Key Segment, View View, int Ordinal)> rawSegments) {
                Seq<(Key Segment, View View, int Ordinal)> segments = rawSegments.Strict();
                if (segments.Count == kept.Members.Count) {
                    LayoutPass descendants = node is View.Plotted && pass.Mirrors ? pass with { Mirrors = false } : pass;
                    Seq<LayoutNode> refreshedMembers = segments.Zip(kept.Members)
                        .Map(pair => Built(descendants, kept.Inner, path.Add(pair.First.Segment), pair.First.View, Some(pair.Second)))
                        .Strict();
                    if (refreshedMembers.Zip(kept.Members).ForAll(static pair => pair.First.StructureId == pair.Second.StructureId)) {
                        Seq<LayoutNode> refreshedChildren = kept.Children.Map(child =>
                            refreshedMembers.Find(member => member.Path == child.Path).IfNone(child)).Strict();
                        LayoutNode updated = kept with {
                            View = node,
                            Members = refreshedMembers,
                            Children = refreshedChildren,
                        };
                        return updated.Cornered();
                    }
                }
            }
        }

        Cascade inner = cascade.Entered(node with { Style = node.Style with { States = node.Style.States.Union(live) } });
        LayoutNode shell = node.Written.Match(
            Some: text => {
                (Passage passage, Inking inking) = Typesetting.Composed(pass.Shaping, inner, text,
                    node.Behavior.Part.Bind(static Option<TextSelection> (part) => part switch {
                        Part.Select { Selection.Value: var selection } => selection,
                        Part.Enter { Selection: var selection } => selection.Bind(static bound => bound.Value),
                        Part.Press or Part.Choose or Part.Drag or Part.Navigate or Part.Trace or Part.Chord or Part.Browse => None,
                    }), pass.Format.Culture);
                Paragraph paragraph = prior.Bind(static held => held.TextNode).Map(static held => held.Typeset.Paragraph)
                    .Filter(held => held.Passage == passage).IfNone(() => new Paragraph(passage));
                return (LayoutNode)new LayoutNode.Text(text, paragraph.Natural, inking) {
                    Path = path,
                    View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Live = live,
                };
            },
            None: () => new LayoutNode.Box { Path = path, View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Live = live });
        if (node is View.List variableList && variableList.UsesVariableExtent) {
            HashSet<Key> activeKeys = toHashSet(variableList.Keys);
            HashMap<Key, float> carried = prior.Map(held => held.MeasuredExtents.Filter((key, _) => activeKeys.Contains(key))).IfNone([]);
            shell = shell with { MeasuredExtents = carried };
        }
        HashMap<Seq<Key>, LayoutNode> earlier = prior.Map(static held => HashMap<Seq<Key>, LayoutNode>()
            .AddOrUpdateRange(held.Members.Map(static child => (child.Path, child)))).IfNone([]);
        LayoutPass descendantsPass = node is View.Plotted && pass.Mirrors ? pass with { Mirrors = false } : pass;
        Seq<(LayoutNode Layout, int Ordinal)> built = (node switch {
            View.Flex { Views: var views } => Segments(views),
            View.Grid { Rows: var rows } => Segments(rows.Flatten()),
            View.List list => Visible(pass, prior.IfNone(shell), list)
                .Map(held => (held.Key, Element: list.Element(held.Key), held.Index))
                .Map(held => (Segment: held.Key, View: held.Element with {
                    Style = held.Element.Style
                    with { Role = held.Element.Style.Role | Some(list.Rows) },
                }, Ordinal: held.Index)),
            View.Scroll { Content: var content } => Segments([content])
                .Add((Key.Slot.Handle, new View.Layers { Key = Key.Slot.Handle, Style = new(StyleRole.Scrollbar) }, 1)),
            View.Layers { Views: var views } => Segments(views),
            View.Fitted { First: var first, Others: var others } => Segments(first.Cons(others)),
            View.Overflowing overflowing => Collapsible(overflowing),
            View.Opening { Owner: var owner } => Segments([owner]),
            View.Plotted { Views: var views } => Segments(views.Map(static pinned => pinned.View)),
            View.Component component => Segments([component.Drawn(new Context(cascade.Theme, inner.Enclosing.Phase, pass.Tier, pass.Format, pass.Width) { Enclosing = inner })]),
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Map(member => (Member: member, At: path.Add(member.Segment)))
            .Map(held => (Layout: Built(descendantsPass, inner, held.At, held.Member.View, pass.Prior.Find(held.At) || earlier.Find(held.At)), held.Member.Ordinal))
            .Strict();
        Seq<LayoutNode> members = built.Map(static member => member.Layout).Strict();
        LayoutNode layout = shell with {
            Mirrors = pass.Mirrors,
            Members = members,
            Children = members.Take((node.Case<View.Overflowing>().Map(static overflowing => overflowing.Views.Count)
                | node.Case<View.Fitted>().Map(static _ => 1)).IfNone(members.Count)).Strict(),
            Ordinals = built.Map(static member => member.Ordinal).Strict(),
        };
        return Measured(layout);
    }

    private static LayoutNode Measured(LayoutNode layout) {
        float width = (from aspect in Aspect(layout)
                       from height in layout.Sized(PhysicalAxis.Vertical).Definite(layout.Cascade.Theme)
                       select height * (float)aspect).IfNone(() => IntrinsicSize.MaxContent.Boxed(layout, PhysicalAxis.Horizontal, float.PositiveInfinity));
        return layout with {
            Intrinsic = new SKSize(width, IntrinsicHeight(layout, width)),
            Least = new Lazy<float>(() => IntrinsicSize.MinContent.Boxed(layout, PhysicalAxis.Horizontal, float.PositiveInfinity)),
        };
    }

    private static LayoutNode Shared(LayoutNode root) {
        HashMap<Key, HashMap<int, float>> groups = Lattice.Columns(root);
        return groups.IsEmpty ? root : Resized(root);

        LayoutNode Resized(LayoutNode node) {
            HashMap<int, float> widths = node.View.Case<View.Grid>().Bind(static grid => grid.Columns.Shared).Bind(groups.Find).IfNone([]);
            Seq<LayoutNode> members = node.Members.Map(Resized).Strict();
            return members == node.Members && widths == node.Columns ? node : Measured(node with {
                Columns = widths,
                Members = members,
                Children = node.Children == node.Members ? members
                    : node.Children.Map(child => members.Find(member => member.Path == child.Path).IfNone(child)).Strict(),
            });
        }
    }

    private static Seq<(Key Segment, View View, int Ordinal)> Segments(Seq<View> nodes)
        => nodes.Map(static (node, index) => (Segment: node.Key.IfNone(() => new Key.Position((uint)index)), View: node, Ordinal: index));

    // --- [FITS]

    [SmartEnum]
    internal sealed partial class IntrinsicSize {
        public static readonly IntrinsicSize MinContent = new(Tight);
        public static readonly IntrinsicSize MaxContent = new(static (child, along) => Basis(child, along, float.PositiveInfinity));

        private static float Tight(LayoutNode child, PhysicalAxis along) {
            Sizing sizing = child.Sized(along);
            return sizing.Limits.Clamped(sizing.Definite(child.Cascade.Theme).IfNone(() => along == PhysicalAxis.Horizontal
                ? child.Least.Value : MinContent.Boxed(child, along, child.Frame.Width)), child.Cascade.Theme);
        }

        [UseDelegateFromConstructor]
        public partial float Reach(LayoutNode child, PhysicalAxis along);

        public float Widest(Seq<LayoutNode> children, PhysicalAxis along) => children.Map(child => Reach(child, along)).Max(0f);

        public float Boxed(LayoutNode layout, PhysicalAxis along, float measure)
            => layout.CachedMeasurement(this == MinContent, along, measure, held => ComputeBoxed(held, along, measure));

        private float ComputeBoxed(LayoutNode layout, PhysicalAxis along, float measure) {
            float boxed = 2f * layout.Inset + (this == MinContent && layout.View.Shrinks, layout) switch {
                (true, _) => 0f,
                (false, LayoutNode.Text text) when this == MinContent && along == PhysicalAxis.Horizontal => text.Typeset.Paragraph.MinContent,
                (false, LayoutNode.Text text) => along.Of(text.Typeset.Size),
                (false, LayoutNode.Box { View: View.Flex stack } box) when stack.Axis == along && (!stack.Wraps || this == MaxContent)
                    => Summed(box.Children.Map(child => Reach(child, along)), Gap(box)),
                (false, LayoutNode.Box { View: View.Flex { Wraps: true } stack } box)
                    => Summed(Broken(box.Children, stack.Axis, measure, 2f * box.Inset, Gap(box)).Map(line => Widest(line, along)), Gap(box)),
                (false, LayoutNode.Box { View: View.Flex } box) => Summed([Widest(box.Children, along)], Gap(box)),
                (false, LayoutNode.Box { View: View.Overflowing overflowing } box) => Extent(this, box, overflowing, along),
                (false, LayoutNode.Box { View: View.Grid grid } box) => Lattice.Of(box, grid).Extent(along),
                (false, LayoutNode.Box { View: View.List list } box) => Listed(box, list).Extent(along),
                (false, LayoutNode.Box { View: View.Layers or View.Component } box) => Widest(box.Children, along),
                (false, LayoutNode.Box { View: View.Fitted fitted } box) => Widest((box.Members.Last.Filter(_ => this == MinContent)
                    | box.Members.Head.Filter(_ => along == fitted.Along.IfNone(PhysicalAxis.Horizontal) || along == PhysicalAxis.Horizontal) | box.Children.Head).ToSeq(), along),
                (false, LayoutNode.Box { View: View.Scroll } box) => Widest(Scroller.Panes(box), along),
                (false, LayoutNode.Box { View: View.Opening } box) => Widest(box.Children, along),
                (false, LayoutNode.Box { View: View.Glyph } box) => box.Style[StyleLength.Icon],
                (false, LayoutNode.Box { View: View.Image image }) => along.Of(Points(image)),
                (false, LayoutNode.Box { View: View.Plotted or View.Mark or View.Text or View.Native }) => 0f,
            };
            return layout.View.Style.Role.IsNone ? boxed
                : float.Max(layout.Style[StyleLength.Extent],
                    along == PhysicalAxis.Horizontal ? layout.Style.Resolved(StyleLength.Measure).Fold(boxed, float.Min) : boxed);
        }
    }

    internal static SKSize Points(View.Image image) => new(image.Source.Info.Width / (float)image.Rules.Density, image.Source.Info.Height / (float)image.Rules.Density);

    private static float IntrinsicHeight(LayoutNode layout, float width)
        => Aspect(layout).Map(aspect => width / (float)aspect).IfNone(() => IntrinsicSize.MaxContent.Boxed(layout, PhysicalAxis.Vertical, width));

    internal static float Basis(LayoutNode layout, PhysicalAxis along, float space) => layout.Sized(along).Based(along.Of(layout.Intrinsic), space, layout.Cascade.Theme);

    private static float Cross(LayoutNode layout, PhysicalAxis along, float space) {
        Sizing sizing = layout.Sized(along);
        return sizing.Limits.Clamped(sizing.Stretches ? space : float.Min(Basis(layout, along, space), space), layout.Cascade.Theme);
    }

    internal static float Gap(LayoutNode layout)
        => layout.View.Case<View.Flex>()
            .Filter(_ => !(layout.View.Style.Role.IsSome && layout.Style.Cascaded.Lengths.ContainsKey(StyleLength.Gap)))
            .Map(stack => layout.Cascade.Theme.Points(stack.Gap))
            .IfNone(() => layout.Style[StyleLength.Gap]);

    // --- [PLACEMENT]

    internal static LayoutNode Placed(LayoutPass pass, LayoutNode layout, PhysicalAxis along, float start, float extent)
        => Reused(layout, pass.Prior).Filter(held => along.Of(held.Frame.Size).CompareTo(extent) is 0).Map(_ => Moved(layout, along, start)).IfNone(() => {
            LayoutNode framed = layout with { Frame = along.Spanned(layout.Frame, start, extent) };
            AvailableSpace available = new(pass, framed, along);
            LayoutNode arranged = framed.View switch {
                View.Flex stack => Stacked(available, stack),
                View.Grid grid => Shown(framed, Lattice.Of(framed, grid).Guttered(available)),
                View.List list => ArrangedList(available, framed, list),
                View.Scroll scroll => Scroller.Arranged(available, scroll),
                View.Layers layers => Shown(framed, (framed.Members.Take(1).Map(first => Filled(available, first))
                    + Across(available, framed.Members.Tail, None, along.Of(layers.Align), available.Band)).Strict()),
                View.Fitted fitted => Chosen(available, fitted),
                View.Overflowing overflowing when along == overflowing.Axis
                    => framed.Members.At(overflowing.Views.Count)
                        .Map(rest => Fitted(available, overflowing, framed.Members.Take(overflowing.Views.Count).Strict(), rest)).IfNone(framed),
                View.Overflowing overflowing when along == PhysicalAxis.Horizontal
                    && Across(available, framed.Members, None, along.Of(overflowing.Align), available.Band) is var placed
                    => framed with { Members = placed, Children = placed.Take(overflowing.Views.Count).Strict() },
                View.Overflowing overflowing => framed with { Children = Across(available, framed.Children, None, along.Of(overflowing.Align), available.Band) },
                View.Plotted plotted => Gutter.Plot(available, plotted),
                View.Component or View.Opening or View.Mark or View.Text or View.Glyph or View.Image or View.Native
                    => Shown(framed, framed.Members.Map(member => Filled(available, member)).Strict()),
            };
            return along.Switch(
                (Room: available, Layout: arranged),
                horizontal: static held => Settled(Wrapped(held.Room, held.Layout)),
                vertical: static held => held.Layout switch {
                    LayoutNode.Text { ContentBox: var box } text => text with {
                        Origin = new SKPoint(box.Left, box.Top
                        + float.Max(0f, box.Height - text.Typeset.Size.Height) * (float)text.Written.VerticalAlignment),
                    },
                    LayoutNode.Box box => box,
                });
        });

    private static LayoutNode ArrangedList(AvailableSpace available, LayoutNode framed, View.List list) {
        if (!list.UsesVariableExtent || available.Along != list.Axis)
            return Shown(framed, Listed(framed, list).Arranged(available));

        HashMap<Key, float> measured = framed.Members.Fold(framed.MeasuredExtents, (held, member) =>
            member.Path.Last.Map(key => {
                float value = Basis(member, list.Axis, float.PositiveInfinity);
                return float.IsFinite(value) && value > 0f ? held.AddOrUpdate(key, value) : held;
            }).IfNone(held));
        LayoutNode updated = framed with { MeasuredExtents = measured };
        Lattice lattice = Listed(updated, list);
        LayoutNode withIndex = updated with { Virtual = lattice.Variable };
        return Shown(withIndex, lattice.Arranged(available with { Layout = withIndex }));
    }

    private static LayoutNode Settled(LayoutNode layout) => layout with { Intrinsic = new SKSize(layout.Intrinsic.Width, IntrinsicHeight(layout, layout.Frame.Width)) };

    private static LayoutNode Wrapped(AvailableSpace available, LayoutNode layout)
        => layout switch {
            LayoutNode.Text wrapped when wrapped.Typeset.Width.CompareTo(available.Space) is not 0 => wrapped with {
                Typeset = available.Pass.Prior.Find(wrapped.Path)
                    .Bind(static held => held.TextNode)
                    .Map(static held => held.Typeset)
                    .Filter(held => held.Width.CompareTo(available.Space) is 0 && ReferenceEquals(held.Paragraph, wrapped.Typeset.Paragraph))
                    .IfNone(() => wrapped.Typeset.Paragraph.At(available.Space)),
            },
            LayoutNode.Text or LayoutNode.Box => layout,
        };

    private static LayoutNode Moved(LayoutNode layout, PhysicalAxis along, float start)
        => along.Of(layout.Frame.Location).CompareTo(start) is 0
            ? layout
            : layout with { Frame = along.Spanned(layout.Frame, start, along.Of(layout.Frame.Size)) };

    private static LayoutNode Shown(LayoutNode layout, Seq<LayoutNode> placed) => layout with { Members = placed, Children = placed };

    internal static LayoutNode Filled(AvailableSpace available, LayoutNode child) => Placed(available.Pass, child, available.Along, available.Start, available.Space);

    internal static LayoutNode Aligned(AvailableSpace available, LayoutNode child, float start, float space, float align) {
        float extent = Cross(child, available.Along, space);
        return Placed(available.Pass, child, available.Along, available.Flowed(start + (space - extent) * align, extent), extent);
    }
}
