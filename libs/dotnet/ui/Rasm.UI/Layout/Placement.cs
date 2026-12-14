using System.Collections.Concurrent;
using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Runtime.CompilerServices;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class NodeTrait {
    public static readonly NodeTrait Timed = new(static layout => layout.Timed);
    public static readonly NodeTrait Expiring = new(static layout => layout.View.Expires.IsSome);
    public static readonly NodeTrait Pointing = new(static layout => layout.View is View.Plot { Pointed.IsSome: true } or View.Plot { Crosshair.IsSome: true });
    public static readonly NodeTrait Watching = new(static layout => layout.View is { Part.IsSome: true } or View.Plot { Hovered.IsSome: true } or View.Plot { Pointed.IsSome: true });
    public static readonly NodeTrait Highlighted = new(static layout => layout.View.States.Contains(StyleState.Highlighted));
    public static readonly NodeTrait Scrolling = new(static layout => layout.View.Scrolling.IsSome);
    public static readonly NodeTrait Hosting = new(static layout => layout.View.NativeSlot.IsSome || layout.Glass.IsSome);
    public static readonly NodeTrait Transiting = new(static layout => layout.Style.Transition.Animates);
    public static readonly NodeTrait Shortcut = new(static layout => layout.View.Accessible.Shortcut.IsSome);
    public static readonly NodeTrait Extended = new(static layout => layout.View is View.Image { Source.Info: { ColorType: SKColorType.RgbaF16 or SKColorType.RgbaF32 } or { ColorSpace.IsSrgb: false } });

    [UseDelegateFromConstructor]
    internal partial bool Marks(LayoutNode layout);
}

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record LayoutNode {
    public virtual bool Equals([NotNullWhen(true)] LayoutNode? other) => ReferenceEquals(this, other);

    public override int GetHashCode() => RuntimeHelpers.GetHashCode(this);

    internal required Seq<Key> Path { get; init; }
    private static readonly Lazy<float> s_nothing = new(0f);
    private readonly (Sizing Width, Sizing Height) _sized;

    internal required View View { get; init { field = value; _sized = Declared(value); } }
    internal required Cascade Cascade { get; init; }
    internal required Cascade Inner { get; init; }
    internal required RoleStyle Style { get; init; }
    internal SKSize Intrinsic { get; init; }
    internal Lazy<float> Least { get; init; } = s_nothing;
    internal SKRect Frame { get; init { field = value; Settled = None; } }
    internal SKRect Data { get; init; }
    internal Corners Corners { get; init; } = Corners.Square;
    internal Seq<LayoutNode> Children { get; init { field = value; Settled = None; } }
    internal Seq<LayoutNode> Members { get; init { field = value; Settled = None; } }
    internal Seq<LayoutNode> Layers { get; init { field = value; Settled = None; } }
    internal Seq<int> Ordinals { get; init; }
    private Option<(Option<(Corners Corners, SKRect Frame)> Background, SKRect Reach, SKRect Touch, bool Layered, bool Shifting, HashMap<NodeTrait, Seq<Seq<Key>>> Bearing)> Settled { get; init; }

    internal SKRect ContentBox {
        get {
            float inset = Inset;
            return SKRect.Create(inset, inset, float.Max(0f, Frame.Width - 2f * inset), float.Max(0f, Frame.Height - 2f * inset));
        }
    }

    internal virtual SKRect Painted => SKRect.Inflate(Frame, Overhang, Overhang);

    internal SKRect SubtreeBounds => Settled.Map(static held => held.Reach).IfNone(Painted);

    internal SKRect Touch => Settled.Map(static held => held.Touch).IfNone(Painted);

    internal bool Layered => Settled.Exists(static held => held.Layered);

    internal bool Shifting => Settled.Exists(static held => held.Shifting);

    internal SKRect LocalSubtreeBounds => Place.Absolute(SubtreeBounds, SKPoint.Empty - Frame.Location);

    internal Seq<LayoutNode> Preorder => toSeq(SuperEnumerable.TraverseDepthFirst(this, static held => held.Children));

    internal bool Timed => (View.Role.IsSome && Style.Inputs.Timed) || View.Animated;

    internal Option<Matrix4x4> Transform => View.Transform.Map(turn => Turned(turn, Vector2.Zero));

    internal float Inset => View.Role.IsSome ? Style.Metrics[Metric.Inset] : 0f;

    internal float Smoothing => View.Role.IsSome ? Style.Metrics[Metric.Smoothing] : 0f;

    internal Option<Material.Glass> Glass => View.Role.Bind(_ => Style.Glass);

    internal bool HasBackground => View.Role.IsSome && View.AcceptsBackground && (!Style.Fills.IsEmpty || !Style.Strokes.IsEmpty);

    internal bool IsHandle => Path.Last.Exists(static last => last is Key.Handle);

    internal Option<Text> TextNode => Optional(this as Text);

    internal float Alpha => (float)View.Opacity * (ReferenceEquals(Style, Cascade.Enclosing) ? 1f : Style.Opacity);

    internal Option<Seq<Key>> Lead => View.Part.Bind(part => part.Revealed(this));

    internal Option<PlotFrame> Plotted(SKPoint origin) => View.Plotted.Map(plane => plane.In(Data).Translated(origin));

    internal Seq<Seq<Key>> Bearing(NodeTrait trait) => Settled.Bind(held => held.Bearing.Find(trait)).IfNone([]);

    internal Sizing Sized(PhysicalAxis along) => along.Map(horizontal: _sized.Width, vertical: _sized.Height);

    internal RoleStyle Styled(StyleRole role) => Cascade.Resolve(role, Style.States);

    internal RoleStyle Within(StyleRole role) => Inner.Resolve(role, Style.States);

    private float Overhang => View.Role.IsSome || View.Traced.IsSome ? Style.Overhang : 0f;

    internal Matrix4x4 Turned(Matrix4x4 turn, Vector2 origin) {
        Vector3 pivot = new(origin + new Vector2(Frame.Width * (float)View.Align.X, Frame.Height * (float)View.Align.Y), 0f);
        return Matrix4x4.CreateTranslation(-pivot) * turn * Matrix4x4.CreateTranslation(pivot);
    }

    internal LayoutNode Within(Option<(Corners Corners, SKRect Frame)> background)
        => Settled.Exists(held => held.Background == background) ? this : Cornered(background);

    private LayoutNode Cornered(Option<(Corners Corners, SKRect Frame)> background) {
        Corners corners = View.Role.IsNone ? Corners.Square
            : Style.Shape.SwitchPartially(
                (Layout: this, Background: background),
                @default: static (held, _) => held.Background.Filter(_ => !held.Layout.Style.Cascaded.Metrics.ContainsKey(Metric.Radius)).Map(outer => outer.Corners.Within(outer.Frame, held.Layout.Frame))
                    .IfNone(() => Corners.Round(held.Layout.Style.Metrics[Metric.Radius])),
                capsule: static (held, _) => Corners.Round(float.Min(held.Layout.Frame.Width, held.Layout.Frame.Height) / 2f)).Fitted(Frame.Size);
        Option<(Corners Corners, SKRect Frame)> inner = (HasBackground ? Some((Corners: corners, Frame)) : background).Map(held => (held.Corners, Frame: Place.Absolute(held.Frame, SKPoint.Empty - Frame.Location)));
        Seq<(LayoutNode Was, LayoutNode Now)> children = Children.Map(child => (Was: child, Now: child.Within(inner))).Strict();
        float touch = Style.Metrics[Metric.Reach] + Style.HalfStroke;
        (SKRect Reach, SKRect Touch) spilled = children.Map(static child => child.Now).Filter(child => !View.Clips(child.View)).Fold((Reach: Painted, Touch: SKRect.Inflate(Painted, touch, touch)), (held, child) => (
            Joined(held.Reach, Place.Absolute(child.SubtreeBounds, Frame.Location)),
            Joined(held.Touch, Place.Absolute(child.View.Transform.Map(turn => ((SKMatrix44)child.Turned(turn, child.Frame.Location)).Matrix.MapRect(child.Touch)).IfNone(child.Touch), Frame.Location))));
        return this with {
            Corners = corners,
            Children = children.Map(static child => child.Now).Strict(),
            Members = Members.Map((member, index) => children.At(index).Filter(child => ReferenceEquals(child.Was, member)).Map(static child => child.Now).IfNone(member)).Strict(),
            Settled = (background, spilled.Reach, spilled.Touch, !Layers.IsEmpty || children.Exists(static child => child.Now.Layered),
                View.Scrolling.IsSome || children.Exists(static child => child.Now.View.Sticks.IsSome),
                toHashMap(toSeq(NodeTrait.Items).Map(trait => (trait, ((trait.Marks(this) ? Seq(Path) : []) + children.Bind(child => child.Now.Bearing(trait))).Strict())).Filter(static held => !held.Item2.IsEmpty))),
        };
    }

    private static SKRect Joined(SKRect reach, SKRect other)
        => (reach.IsEmpty, other.IsEmpty) switch {
            (_, true) => reach,
            (true, false) => other,
            (false, false) => SKRect.Union(reach, other),
        };

    private static (Sizing Width, Sizing Height) Declared(View node) {
        (Sizing width, Sizing height) = node.Inner.Map(Declared).IfNone((Sizing.Fit.Content, Sizing.Fit.Content));
        return (node.Width.IfNone(width), node.Height.IfNone(height));
    }

    internal sealed record Box : LayoutNode;

    internal sealed record Text(View.Text Written, Typeset Typeset, Inking Inking) : LayoutNode {
        internal SKPoint Origin { get; init; }

        internal override SKRect Painted {
            get {
                SKRect set = SKRect.Create(Frame.Location + Origin, Typeset.Size);
                SKRect painted = Typeset.Overhang;
                return SKRect.Union(base.Painted, new SKRect(set.Left - float.Max(Overhang, painted.Left), set.Top - float.Max(Overhang, painted.Top),
                    set.Right + float.Max(Overhang, painted.Right), set.Bottom + float.Max(Overhang, painted.Bottom)));
            }
        }
    }
}

internal sealed record Place(SKPoint Origin, SKRect Clip, Option<PlotFrame> Plot) {
    private readonly Option<SKMatrix> _inverse = Some(SKMatrix.Identity);

    internal SKMatrix Transform { get; init { field = value; _inverse = value.Inverse; } } = SKMatrix.Identity;

    internal static Place Root(LayoutNode layout, SKRect window) => new Place(SKPoint.Empty, window, None).Turned(layout);

    internal static SKRect Absolute(SKRect frame, SKPoint origin) => SKRect.Create(frame.Location + origin, frame.Size);

    internal static SKPoint Scrolled(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets)
        => Scroller.Of(parent, Some(child).Filter(static held => held.IsHandle), offsets)
            .Map(scroller => (SKPoint)scroller.Axis.With(Vector2.Zero, child.IsHandle ? scroller.Thumb : -scroller.Value)).IfNone(SKPoint.Empty);

    internal Option<SKPoint> Local(SKPoint at) => _inverse.Map(held => held.MapPoint(at));

    internal Option<PlotFrame> Plotted(LayoutNode layout) => layout.Plotted(Absolute(layout.Frame, Origin).Location) | Plot;

    internal Place Within(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets) {
        SKRect frame = Absolute(parent.Frame, Origin);
        SKPoint origin = frame.Location + Scrolled(parent, child, offsets);
        SKPoint stuck = child.View.Sticks.Map(axis => {
            float start = axis.Of(origin + child.Frame.Location);
            float limit = toSeq(parent.Children.SkipWhile(sibling => !ReferenceEquals(sibling, child)).Skip(1)).Find(sibling => sibling.View.Sticks == Some(axis))
                .Map(next => axis.Of(origin + next.Frame.Location)).IfNone(() => axis.Of(origin) + axis.End(parent.ContentBox));
            return (SKPoint)axis.With(Vector2.Zero, float.Clamp(axis.Of(Clip.Location), start, float.Max(start, limit - axis.Of(child.Frame.Size))) - start);
        }).IfNone(SKPoint.Empty);
        return (this with { Origin = origin + stuck, Clip = parent.View.Clips(child.View) ? SKRect.Intersect(Clip, frame) : Clip, Plot = Plotted(parent) }).Turned(child);
    }

    private Place Turned(LayoutNode layout)
        => layout.View.Transform.Map(turn => this with { Transform = Transform.PreConcat(((SKMatrix44)layout.Turned(turn, Absolute(layout.Frame, Origin).Location)).Matrix) }).IfNone(this);
}

internal sealed class Placements(HashMap<Seq<Key>, LayoutNode> index, HashSet<Seq<Key>> open, HashMap<Seq<Key>, float> offsets, SKRect window) {
    private readonly ConcurrentDictionary<Seq<Key>, Option<Place>> _found = new();

    internal HashMap<Seq<Key>, LayoutNode> Index => index;

    internal HashSet<Seq<Key>> Open => open;

    internal Option<Place> Find(Seq<Key> path) => _found.GetOrAdd(path, static (at, held) => held.Composed(at), this);

    internal Option<SKRect> Frame(Seq<Key> path) => from layout in index.Find(path) from place in Find(path) select place.Transform.MapRect(Place.Absolute(layout.Frame, place.Origin));

    internal Placements Raised(LayoutNode layer) => new(index.AddOrUpdateRange(layer.Preorder.Map(static node => (node.Path, node))), open.Add(layer.Path), offsets, window);

    private Option<Place> Composed(Seq<Key> path)
        => index.Find(path).Bind(layout => path.IsEmpty || layout.View is View.Layer
            ? Some(Place.Root(layout, window)).Filter(_ => path.IsEmpty || open.Contains(path))
            : from parent in index.Find(path.Init) from place in Find(path.Init) select place.Within(parent, layout, offsets));
}

internal sealed record PlacedNode(LayoutNode Layout, Place Place) {
    internal RoleStyle Style { get; init; } = Layout.Style;

    internal SKRect Frame { get; init; } = Place.Absolute(Layout.Frame, Place.Origin);
}
