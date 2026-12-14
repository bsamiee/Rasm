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
    private Option<(Option<(Corners Corners, SKRect Frame)> Background, SKRect Reach, SKRect Touch, bool Layered)> Settled { get; init; }

    internal SKRect ContentBox {
        get {
            float inset = Inset;
            return SKRect.Create(inset, inset, float.Max(0f, Frame.Width - (2f * inset)), float.Max(0f, Frame.Height - (2f * inset)));
        }
    }

    internal virtual SKRect Painted => SKRect.Inflate(Frame, Overhang, Overhang);

    internal SKRect SubtreeBounds => Settled.Map(static held => held.Reach).IfNone(Painted);

    internal SKRect Touch => Settled.Map(static held => held.Touch).IfNone(Painted);

    internal bool Layered => Settled.Exists(static held => held.Layered);

    internal SKRect LocalSubtreeBounds {
        get {
            SKRect reach = SubtreeBounds;
            return SKRect.Create(reach.Location - Frame.Location, reach.Size);
        }
    }

    internal Seq<LayoutNode> Preorder => toSeq(SuperEnumerable.TraverseDepthFirst(this, static held => held.Children));

    internal bool Timed => (View.Role.IsSome && Style.Timed) || View.Animated;

    internal Option<Matrix4x4> Transform => View.Transform.Map(turn => Turned(turn, Vector2.Zero));

    internal float Inset => View.Role.IsSome ? Style.Metrics[Metric.Inset] : 0f;

    internal float Smoothing => View.Role.IsSome ? Style.Metrics[Metric.Smoothing] : 0f;

    internal Option<Material.Glass> Glass => View.Role.Bind(_ => Style.Glass);

    internal bool HasBackground => View.Role.IsSome && View.AcceptsBackground && (!Style.Fills.IsEmpty || !Style.Strokes.IsEmpty);

    internal bool IsHandle => Path.Last.Exists(static last => last is Key.Handle);

    internal Option<Text> TextNode => Optional(this as Text);

    internal float Alpha(SKColorSpace target) => (float)View.Opacity * (ReferenceEquals(Style, Cascade.Enclosing) ? 1f : target.GammaIsLinear ? Style.Opacity.Linear : Style.Opacity.Encoded);

    internal Option<Seq<Key>> Lead => View.Part.Bind(part => part.Revealed(this));

    internal Option<PlotFrame> Plotted(SKPoint origin) => View.Plotted.Map(plane => plane.In(Data).Translated(origin));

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
            : (Style.Shape.SwitchPartially(
                (Layout: this, Background: background),
                @default: static (held, _) => held.Background.Filter(_ => !held.Layout.Style.Cascaded.Metrics.ContainsKey(Metric.Radius)).Map(outer => outer.Corners.Within(outer.Frame, held.Layout.Frame))
                    .IfNone(() => Corners.Round(held.Layout.Style.Metrics[Metric.Radius])),
                capsule: static (held, _) => Corners.Round(float.Min(held.Layout.Frame.Width, held.Layout.Frame.Height) / 2f))).Fitted(Frame.Size);
        Option<(Corners Corners, SKRect Frame)> inner = (HasBackground ? Some((Corners: corners, Frame)) : background).Map(held => (held.Corners, Frame: Place.Absolute(held.Frame, SKPoint.Empty - Frame.Location)));
        Seq<(LayoutNode Was, LayoutNode Now)> children = Children.Map(child => (Was: child, Now: child.Within(inner))).Strict();
        Seq<LayoutNode> spilling = children.Map(static child => child.Now).Filter(child => !View.Clips(child.View)).Strict();
        float reach = Style.Metrics[Metric.Reach] + Style.HalfStroke;
        return this with {
            Corners = corners,
            Children = children.Map(static child => child.Now).Strict(),
            Members = Members.Map((member, index) => children.At(index).Filter(child => ReferenceEquals(child.Was, member)).Map(static child => child.Now).IfNone(member)).Strict(),
            Settled = (background,
                spilling.Fold(Painted, (held, child) => Joined(held, Place.Absolute(child.SubtreeBounds, Frame.Location))),
                spilling.Fold(SKRect.Inflate(Painted, reach, reach), (held, child) => Joined(held, Place.Absolute(child.View.Transform.Map(turn => ((SKMatrix44)child.Turned(turn, child.Frame.Location)).Matrix.MapRect(child.Touch)).IfNone(child.Touch), Frame.Location))),
                !Layers.IsEmpty || children.Exists(static child => child.Now.Layered)),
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

    internal sealed record Text(Typeset Typeset) : LayoutNode {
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

    internal static HashMap<Seq<Key>, Place> Placing(LayoutNode layout, Place place, HashMap<Seq<Key>, float> offsets, HashMap<Seq<Key>, Place> placed)
        => SuperEnumerable.TraverseDepthFirst((Layout: layout, Place: place), held => held.Layout.Children.Map(child => (Layout: child, Place: held.Place.Within(held.Layout, child, offsets))))
            .Aggregate(placed, static (index, held) => index.AddOrUpdate(held.Layout.Path, held.Place));

    internal static SKRect Absolute(SKRect frame, SKPoint origin) => SKRect.Create(frame.Location + origin, frame.Size);

    internal static SKPoint Scrolled(LayoutNode parent, LayoutNode child, HashMap<Seq<Key>, float> offsets)
        => (from scroller in Scroller.Of(parent, None, offsets)
            where !child.IsHandle
            select (SKPoint)scroller.Axis.With(Vector2.Zero, -scroller.Value)).IfNone(SKPoint.Empty);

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

internal sealed record PlacedNode(LayoutNode Layout, Place Place) {
    internal RoleStyle Style { get; init; } = Layout.Style;

    internal SKRect Frame { get; init; } = Place.Absolute(Layout.Frame, Place.Origin);
}
