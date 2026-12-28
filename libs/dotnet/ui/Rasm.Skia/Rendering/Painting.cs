using Rasm.Editing;
using Rasm.Skia.Figures;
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

internal sealed record PaintContext(SKMatrix Device) {
    internal HashMap<StyleState, float> Tones { get; init; }
    internal Option<PlotFrame> Plot { get; init; }

    // --- [PLACEMENT]

    internal SKPoint Snapped(SKPoint shift)
        => Device switch {
            { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, ScaleX: not 0f and var x, ScaleY: not 0f and var y }
                => new SKPoint(MathF.Round(shift.X * x, MidpointRounding.ToEven) / x, MathF.Round(shift.Y * y, MidpointRounding.ToEven) / y),
            _ => shift,
        };

    internal SKMatrix Grid
        => Device is { Persp0: 0f, Persp1: 0f, Persp2: 1f } ? Device with { TransX = Subpixel(Device.TransX), TransY = Subpixel(Device.TransY) } : Device;

    internal PaintContext Translated(SKPoint at)
        => this with { Device = Device.PreConcat(SKMatrix.CreateTranslation(at.X, at.Y)), Plot = Plot.Map(plot => plot.Translated(new SKPoint(-at.X, -at.Y))) };

    internal Pen Pen(RoleStyle style) => new(style[LengthProperty.Stroke], style[LengthProperty.Spacing]) { Device = Grid, Icon = style[LengthProperty.Icon] };

    private static float Subpixel(float shift) => MathF.ScaleB(MathF.Round(MathF.ScaleB(shift - MathF.Floor(shift), 8), MidpointRounding.ToEven), -8);

    // --- [COLORS]

    internal Option<SKColorF> Color(ColorValue value, LayoutNode layout)
        => Tones.IsEmpty ? layout.Style.Color(value, Data(layout, layout.Style))
            : Pigment(value, layout).Map(pigment => pigment.Mapped(layout.Cascade.Theme.Theme.ColorScheme.Gamut));

    internal Option<Unicolour> Pigment(ColorValue value, LayoutNode layout)
        => Tones switch {
            { IsEmpty: true } => layout.Style.Pigment(value, Data(layout, layout.Style)),
            var tones => tones.AsIterable().ToSeq().Map(tone => (Style: Toned(layout, tone.Key), Weight: tone.Value))
                .Add((layout.Style, Weight: float.Max(0f, 1f - tones.Values.Sum(static tone => tone))))
                .Filter(static held => held.Weight > 0f)
                .Traverse(held => held.Style.Pigment(value, Data(layout, held.Style)).Map(color => (Color: color, held.Weight))).As()
                .Bind(static colors => colors.Head.Map(first => colors.Tail.Fold(first, static (sum, next) =>
                    (sum.Color.Mix(next.Color, ColourSpace.Oklab, next.Weight / (sum.Weight + next.Weight)), sum.Weight + next.Weight)).Color)),
        };

    internal Option<SKColorF> Lead(LayoutNode layout) => (layout.Style.Strokes.Head.Map(static stroke => stroke.Color) || layout.Style.Solid).Bind(value => Color(value, layout));

    private static RoleStyle Toned(LayoutNode layout, StyleState tone) {
        HashSet<StyleState> states = layout.Style.Phase.Marks.TryAdd(tone);
        return layout.View.Style.Role.IsSome
            ? layout.Cascade.Entered(layout.View with { Style = layout.View.Style with { States = states } }).Enclosing
            : layout.Inner.Resolve(layout.Style.Role, states);
    }

    private static Option<ColorValue> Data(LayoutNode layout, RoleStyle style) {
        return layout.View.Style.Series.Bind(series => series.Color
            || series.Value.Bind(at => style.Cascaded.Scale.Bind(ramp => ramp.At(at)).Map(static color => (ColorValue)new ColorValue.Fixed(color)))
            || style.Cascaded.Palette.Bind(palette => At(palette, series.Ordinal))
            || At(layout.Cascade.Theme.Categories, series.Ordinal).Map(static color => (ColorValue)new ColorValue.Fixed(color)));

        static Option<T> At<T>(Seq<T> palette, uint ordinal)
            => palette.IsEmpty ? None : palette.At((int)(ordinal % (uint)palette.Count));
    }
}

internal sealed record PaintPass(PaintCache Cache, ResourceLease Resources, Painting Painting, PaintAssets Assets) {
    internal Option<(Option<SKImage> Image, SKRect Frame, SKMatrix Device)> Backdrop { get; init; }
    internal Func<BackdropShape, Option<(SKImage Picture, SKRect Frame)>> Finished { get; init; } = static _ => None;
    internal Option<SKMatrix> RecordingDevice { get; init; }

    internal HashSet<Seq<Key>> Moving { get; } = Enclosing(Painting.Shifts.Keys.ToSeq());

    private HashSet<Seq<Key>> Changing { get; } = Enclosing(Painting.Shifts.Keys.ToSeq() + Painting.Tones.Keys.ToSeq() + Painting.Scrollers.Keys.ToSeq()
        + Painting.Overlays.Keys.ToSeq() + Painting.InFlight.ToSeq() + Painting.Backed.Keys.ToSeq());

    internal SKMatrix DeviceOf(SKCanvas canvas)
        => RecordingDevice.Fold(canvas.TotalMatrix, static (local, device) => device.PreConcat(local));

    internal NodaTime.Duration Time(LayoutNode layout) => layout.Style.Motion == MotionLevel.Full ? Painting.Now : NodaTime.Duration.Zero;

    internal Option<(ArtKey Key, LoadedArtwork Media)> Art(LayoutNode layout, Icon.Art icon) => Assets.Art.Find((layout, icon));

    internal Option<SKPicture> ArtFrame(LayoutNode layout, Icon.Art icon)
        => Art(layout, icon).Bind(entry => Cache.ArtFrame(Resources, Painting.Fonts, entry.Key, entry.Media, Time(layout)));

    internal Option<SKPoint> PointerAt(LayoutNode layout) => Painting.Pointer.Filter(held => held.Path == layout.Path).Map(static held => held.At);

    internal Option<TextSession> Entering(Seq<Key> path)
        => Painting.Entering.Filter(session => session.Field is Key.Path { Segments: var target } && Matched(target, path) == Some(target.Count));

    internal bool Changes(Seq<Key> path)
        => Changing.Contains(path) || Painting.Entering.Exists(session => session.Field is Key.Path { Segments: var target } && Matched(target, path).IsSome);

    internal Option<Outline> Outlined(LayoutNode layout, SKRect frame, float offset) => Outline.Keyed(Cache, Resources, OutlineKey.Of(layout.Style.Shape, layout, frame, offset));

    private static HashSet<Seq<Key>> Enclosing(Seq<Seq<Key>> paths) => toHashSet(paths.Bind(static path => path.Inits));

    private static Option<int> Matched(Seq<Key> target, Seq<Key> path)
        => path.Fold(Some(0), (position, segment) => position.Bind(at => segment switch {
            Key.Path nested => at + nested.Segments.Count <= target.Count && target.AsSpan().Slice(at, nested.Segments.Count).SequenceEqual(nested.Segments.AsSpan())
                ? Some(at + nested.Segments.Count)
                : None,
            Key.Named or Key.Ordinal or Key.Position or Key.Slot => at < target.Count && target[at] == segment ? Some(at + 1) : None,
        }));
}
